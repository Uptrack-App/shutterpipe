//! upload — bundle a check run's artifacts into one tarball and ship it to R2.
//!
//! Request (JSON on stdin):
//!   {
//!     "monitor_id":   "mon_abc",
//!     "check_run_id": "run_xyz",
//!     "r2_bucket":    "uptrack-browser-artifacts-prod",
//!     "r2_prefix":    "mon_abc/run_xyz/",
//!     "expires_at":   "2026-06-23T00:00:00Z",
//!     "steps": [ { "index": 0, "screenshot": "...", "console": "...",
//!                  "har": "...", "dom": "..." }, ... ]
//!   }
//!
//! Response (JSON on stdout):
//!   { "uploaded": true, "tarball_key": "...", "summary_key": "...",
//!     "bytes": 214592, "duration_ms": 182 }
//!
//! Bundling (src/tar.zig) collapses N artifacts into one PUT — the dominant R2
//! cost at scale. The PUT is SigV4-signed (src/sigv4.zig) over libcurl
//! (src/r2_curl.zig) with bounded retry. Credentials come from the probe node's
//! env (never the request). With no creds configured the run still bundles and
//! reports the keys/size (uploaded:false) so the pipeline is exercisable
//! locally; the live PUT is deploy-gated.

const std = @import("std");
const Allocator = std.mem.Allocator;
const stdio = @import("stdio.zig");
const tar = @import("tar.zig");
const compress = @import("compress.zig");
const datetime = @import("datetime.zig");
const r2 = @import("r2.zig");

const max_artifact_bytes: usize = 32 << 20; // 32 MiB per artifact

const Step = struct {
    index: usize = 0,
    screenshot: ?[]const u8 = null,
    console: ?[]const u8 = null,
    har: ?[]const u8 = null,
    dom: ?[]const u8 = null,
};

const Request = struct {
    monitor_id: []const u8,
    check_run_id: []const u8,
    r2_bucket: []const u8,
    r2_prefix: []const u8,
    expires_at: ?[]const u8 = null,
    steps: []const Step = &.{},
    /// Final-state screenshot path. When set, it's ALSO stored as a standalone
    /// R2 object at `{r2_prefix}screenshot.png` (in addition to being in the
    /// tarball) so the run-list UI can show a thumbnail via one signed GET.
    final_screenshot: ?[]const u8 = null,
    /// Visual-regression overlay path (`screenshot.diff.png`). When set, stored
    /// standalone at `{r2_prefix}screenshot.diff.png` for the diff viewer.
    final_diff: ?[]const u8 = null,
    /// Playwright trace path (`trace.zip`). When set, stored standalone at
    /// `{r2_prefix}trace.zip` so the FE can offer a direct trace download
    /// (opens in the Playwright trace viewer).
    final_trace: ?[]const u8 = null,
    /// Failure video path (`video.webm`). Present only on a failed run; stored
    /// standalone at `{r2_prefix}video.webm`.
    final_video: ?[]const u8 = null,
};

// run() uses the process arena (freed at exit), so intermediate allocations
// are intentionally not individually freed here.
pub fn run(io: std.Io, alloc: Allocator, env: *std.process.Environ.Map) !void {
    const t0 = std.Io.Clock.awake.now(io);

    const body = try stdio.readAll(io, alloc, 1 << 20);
    const parsed = std.json.parseFromSlice(Request, alloc, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try emitError(io, alloc, "invalid_request");
        std.process.exit(2);
    };
    const req = parsed.value;

    // Collect artifacts into tar entries (best-effort: skip unreadable files).
    const dir = std.Io.Dir.cwd();
    var entries: std.ArrayList(tar.Entry) = .empty;
    var total_bytes: usize = 0;
    for (req.steps) |s| {
        try addArtifact(io, alloc, dir, &entries, s.index, "screenshot.png", s.screenshot, &total_bytes);
        try addArtifact(io, alloc, dir, &entries, s.index, "console.json", s.console, &total_bytes);
        try addArtifact(io, alloc, dir, &entries, s.index, "network.har", s.har, &total_bytes);
        try addArtifact(io, alloc, dir, &entries, s.index, "dom.html", s.dom, &total_bytes);
    }

    const summary = try buildSummary(alloc, req, entries.items.len, total_bytes);
    try entries.append(alloc, .{ .name = "summary.json", .data = summary });

    const tarball = try tar.build(alloc, entries.items);
    const archive = try compress.gzip(alloc, tarball); // artifacts.tar.gz

    // Debug/dry-run aid: dump the assembled .tar.gz locally for inspection
    // (e.g. `gunzip | tar tf`) without needing R2 credentials.
    if (env.get("SHUTTERPIPE_TAR_OUT")) |out_path| {
        dir.writeFile(io, .{ .sub_path = out_path, .data = archive }) catch {};
    }

    const tarball_key = try std.fmt.allocPrint(alloc, "{s}artifacts.tar.gz", .{req.r2_prefix});
    const summary_key = try std.fmt.allocPrint(alloc, "{s}summary.json", .{req.r2_prefix});
    const screenshot_key = try std.fmt.allocPrint(alloc, "{s}screenshot.png", .{req.r2_prefix});
    const diff_key = try std.fmt.allocPrint(alloc, "{s}screenshot.diff.png", .{req.r2_prefix});
    const trace_key = try std.fmt.allocPrint(alloc, "{s}trace.zip", .{req.r2_prefix});
    const video_key = try std.fmt.allocPrint(alloc, "{s}video.webm", .{req.r2_prefix});

    const creds = r2.readCreds(env);
    var uploaded = false;
    var reason: ?[]const u8 = null;
    var screenshot_ok = false;
    var diff_ok = false;
    var trace_ok = false;
    var video_ok = false;
    if (creds) |c| {
        const now_ts = std.Io.Clock.real.now(io);
        const epoch_secs: u64 = @intCast(@divFloor(now_ts.nanoseconds, std.time.ns_per_s));
        const stamp = datetime.amzStamp(epoch_secs);
        r2.putObject(io, alloc, c, req.r2_bucket, tarball_key, archive, stamp) catch {
            reason = "tarball_put_failed";
        };
        if (reason == null) {
            r2.putObject(io, alloc, c, req.r2_bucket, summary_key, summary, stamp) catch {
                reason = "summary_put_failed";
            };
        }
        // Best-effort standalone final screenshot (for run-list thumbnails). A
        // failure here does NOT fail the upload — the tarball still has it.
        if (reason == null) {
            if (req.final_screenshot) |sp| {
                if (sp.len > 0) {
                    if (dir.readFileAlloc(io, sp, alloc, .limited(max_artifact_bytes))) |png| {
                        if (r2.putObject(io, alloc, c, req.r2_bucket, screenshot_key, png, stamp)) |_| {
                            screenshot_ok = true;
                        } else |_| {}
                    } else |_| {}
                }
            }
            // Best-effort standalone diff overlay (visual-regression viewer).
            if (req.final_diff) |dp| {
                if (dp.len > 0) {
                    if (dir.readFileAlloc(io, dp, alloc, .limited(max_artifact_bytes))) |png| {
                        if (r2.putObject(io, alloc, c, req.r2_bucket, diff_key, png, stamp)) |_| {
                            diff_ok = true;
                        } else |_| {}
                    } else |_| {}
                }
            }
            // Best-effort standalone trace.zip (every run when capture_trace) and
            // video.webm (failure runs only). A failure here does NOT fail the
            // upload — the verdict + tarball still record; the caller maps an
            // empty key to NULL.
            trace_ok = putStandalone(io, alloc, c, dir, req.r2_bucket, trace_key, req.final_trace, stamp);
            video_ok = putStandalone(io, alloc, c, dir, req.r2_bucket, video_key, req.final_video, stamp);
        }
        uploaded = reason == null;
    } else {
        reason = "r2_not_configured";
    }

    const t1 = std.Io.Clock.awake.now(io);
    const duration_ms = t0.durationTo(t1).toMilliseconds();
    // Empty string = the standalone object wasn't stored (caller treats as absent).
    const shot_key: []const u8 = if (screenshot_ok) screenshot_key else "";
    const dkey: []const u8 = if (diff_ok) diff_key else "";
    const tkey: []const u8 = if (trace_ok) trace_key else "";
    const vkey: []const u8 = if (video_ok) video_key else "";

    if (reason) |r| {
        try stdio.printOut(io, alloc,
            \\{{"uploaded":{},"reason":"{s}","tarball_key":"{s}","summary_key":"{s}","screenshot_key":"{s}","diff_key":"{s}","trace_key":"{s}","video_key":"{s}","bytes":{d},"duration_ms":{d}}}
            \\
        , .{ uploaded, r, tarball_key, summary_key, shot_key, dkey, tkey, vkey, archive.len, duration_ms });
    } else {
        try stdio.printOut(io, alloc,
            \\{{"uploaded":{},"tarball_key":"{s}","summary_key":"{s}","screenshot_key":"{s}","diff_key":"{s}","trace_key":"{s}","video_key":"{s}","bytes":{d},"duration_ms":{d}}}
            \\
        , .{ uploaded, tarball_key, summary_key, shot_key, dkey, tkey, vkey, archive.len, duration_ms });
    }
    if (!uploaded) std.process.exit(1);
}

/// Best-effort standalone PUT of one artifact file. Reads `path` (when set &
/// non-empty), PUTs it at `key`, returns whether it was stored. Read/PUT
/// failures are swallowed — standalone objects are supplementary to the tarball,
/// so they never fail the upload.
fn putStandalone(
    io: std.Io,
    alloc: Allocator,
    c: r2.Creds,
    dir: std.Io.Dir,
    bucket: []const u8,
    key: []const u8,
    path: ?[]const u8,
    stamp: [16]u8,
) bool {
    const p = path orelse return false;
    if (p.len == 0) return false;
    const data = dir.readFileAlloc(io, p, alloc, .limited(max_artifact_bytes)) catch return false;
    r2.putObject(io, alloc, c, bucket, key, data, stamp) catch return false;
    return true;
}

fn addArtifact(
    io: std.Io,
    alloc: Allocator,
    dir: std.Io.Dir,
    entries: *std.ArrayList(tar.Entry),
    index: usize,
    label: []const u8,
    path: ?[]const u8,
    total: *usize,
) !void {
    const p = path orelse return;
    if (p.len == 0) return;
    const data = dir.readFileAlloc(io, p, alloc, .limited(max_artifact_bytes)) catch return;
    const name = try std.fmt.allocPrint(alloc, "step_{d}/{s}", .{ index, label });
    try entries.append(alloc, .{ .name = name, .data = data });
    total.* += data.len;
}

fn buildSummary(alloc: Allocator, req: Request, artifact_count: usize, total_bytes: usize) ![]u8 {
    const expires = req.expires_at orelse "null";
    // expires_at is emitted as a JSON string when present, bare null otherwise.
    if (req.expires_at != null) {
        return std.fmt.allocPrint(alloc,
            \\{{"monitor_id":"{s}","check_run_id":"{s}","steps":{d},"artifacts":{d},"artifact_bytes":{d},"expires_at":"{s}"}}
        , .{ req.monitor_id, req.check_run_id, req.steps.len, artifact_count, total_bytes, expires });
    }
    return std.fmt.allocPrint(alloc,
        \\{{"monitor_id":"{s}","check_run_id":"{s}","steps":{d},"artifacts":{d},"artifact_bytes":{d},"expires_at":null}}
    , .{ req.monitor_id, req.check_run_id, req.steps.len, artifact_count, total_bytes });
}

fn emitError(io: std.Io, alloc: Allocator, code: []const u8) !void {
    try stdio.printOut(io, alloc,
        \\{{"error":"{s}","subcommand":"upload"}}
        \\
    , .{code});
}

// ---------------------------------------------------------------------------
// tests — bundling/summary/backoff; the live PUT is deploy-gated.
// ---------------------------------------------------------------------------

test "buildSummary emits valid JSON with and without expires_at" {
    const alloc = std.testing.allocator;
    const req = Request{
        .monitor_id = "mon_abc",
        .check_run_id = "run_xyz",
        .r2_bucket = "b",
        .r2_prefix = "mon_abc/run_xyz/",
        .expires_at = "2026-06-23T00:00:00Z",
        .steps = &.{ .{ .index = 0 }, .{ .index = 1 } },
    };
    const s1 = try buildSummary(alloc, req, 3, 12345);
    defer alloc.free(s1);
    try std.testing.expect(std.mem.indexOf(u8, s1, "\"monitor_id\":\"mon_abc\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "\"steps\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "\"artifacts\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "\"artifact_bytes\":12345") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "\"expires_at\":\"2026-06-23T00:00:00Z\"") != null);

    var req2 = req;
    req2.expires_at = null;
    const s2 = try buildSummary(alloc, req2, 0, 0);
    defer alloc.free(s2);
    try std.testing.expect(std.mem.indexOf(u8, s2, "\"expires_at\":null") != null);
}

test "Request parses optional standalone trace + video paths" {
    const alloc = std.testing.allocator;
    const json =
        \\{"monitor_id":"m","check_run_id":"r","r2_bucket":"b","r2_prefix":"m/r/",
        \\ "final_trace":"/t/trace.zip","final_video":"/t/video.webm"}
    ;
    const parsed = try std.json.parseFromSlice(Request, alloc, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("/t/trace.zip", parsed.value.final_trace.?);
    try std.testing.expectEqualStrings("/t/video.webm", parsed.value.final_video.?);
    // Absent in a minimal request → null (failure-only video on a passing run).
    const min = try std.json.parseFromSlice(Request, alloc,
        \\{"monitor_id":"m","check_run_id":"r","r2_bucket":"b","r2_prefix":"m/r/"}
    , .{ .ignore_unknown_fields = true });
    defer min.deinit();
    try std.testing.expect(min.value.final_trace == null);
    try std.testing.expect(min.value.final_video == null);
}
