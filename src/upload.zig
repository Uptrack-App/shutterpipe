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
const sigv4 = @import("sigv4.zig");
const datetime = @import("datetime.zig");
const r2_curl = @import("r2_curl.zig");

const max_artifact_bytes: usize = 32 << 20; // 32 MiB per artifact
const max_attempts: usize = 3;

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
};

const Creds = struct {
    access_key: []const u8,
    secret_key: []const u8,
    host: []const u8, // <account>.r2.cloudflarestorage.com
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

    const creds = readCreds(env);
    var uploaded = false;
    var reason: ?[]const u8 = null;
    if (creds) |c| {
        const now_ts = std.Io.Clock.real.now(io);
        const epoch_secs: u64 = @intCast(@divFloor(now_ts.nanoseconds, std.time.ns_per_s));
        const stamp = datetime.amzStamp(epoch_secs);
        putObject(io, alloc, c, req.r2_bucket, tarball_key, archive, stamp) catch {
            reason = "tarball_put_failed";
        };
        if (reason == null) {
            putObject(io, alloc, c, req.r2_bucket, summary_key, summary, stamp) catch {
                reason = "summary_put_failed";
            };
        }
        uploaded = reason == null;
    } else {
        reason = "r2_not_configured";
    }

    const t1 = std.Io.Clock.awake.now(io);
    const duration_ms = t0.durationTo(t1).toMilliseconds();

    if (reason) |r| {
        try stdio.printOut(io, alloc,
            \\{{"uploaded":{},"reason":"{s}","tarball_key":"{s}","summary_key":"{s}","bytes":{d},"duration_ms":{d}}}
            \\
        , .{ uploaded, r, tarball_key, summary_key, archive.len, duration_ms });
    } else {
        try stdio.printOut(io, alloc,
            \\{{"uploaded":{},"tarball_key":"{s}","summary_key":"{s}","bytes":{d},"duration_ms":{d}}}
            \\
        , .{ uploaded, tarball_key, summary_key, archive.len, duration_ms });
    }
    if (!uploaded) std.process.exit(1);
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

fn readCreds(env: *std.process.Environ.Map) ?Creds {
    const access = env.get("R2_ACCESS_KEY_ID") orelse return null;
    const secret = env.get("R2_SECRET_ACCESS_KEY") orelse return null;
    const host = env.get("R2_ENDPOINT") orelse return null;
    if (access.len == 0 or secret.len == 0 or host.len == 0) return null;
    return .{ .access_key = access, .secret_key = secret, .host = host };
}

/// Exponential-ish backoff (ms) BEFORE attempt N (0-based; attempt 0 immediate).
/// Kept tight so the sidecar stays within probe-rs's wall-clock timeout.
fn backoffMs(attempt: usize) u64 {
    return switch (attempt) {
        0 => 0,
        1 => 250,
        else => 1000,
    };
}

fn putObject(
    io: std.Io,
    alloc: Allocator,
    c: Creds,
    bucket: []const u8,
    key: []const u8,
    data: []const u8,
    stamp: [16]u8,
) !void {
    const path = try std.fmt.allocPrint(alloc, "/{s}/{s}", .{ bucket, key });
    const url = try std.fmt.allocPrint(alloc, "https://{s}{s}", .{ c.host, path });

    var auth = try sigv4.buildPutAuthorization(alloc, .{
        .access_key = c.access_key,
        .secret_key = c.secret_key,
        .host = c.host,
        .path = path,
        .payload = data,
        .amz_date = stamp[0..],
        .date_ymd = datetime.scopeDate(stamp)[0..],
    });
    defer auth.deinit(alloc);

    const headers = [_]r2_curl.Header{
        .{ .name = "Authorization", .value = auth.authorization },
        .{ .name = "x-amz-date", .value = stamp[0..] },
        .{ .name = "x-amz-content-sha256", .value = auth.content_sha256 },
    };

    var resp: [4096]u8 = undefined;
    var attempt: usize = 0;
    var last_err: anyerror = error.CurlPerformFailed;
    while (attempt < max_attempts) : (attempt += 1) {
        const ms = backoffMs(attempt);
        if (ms > 0) std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
        if (r2_curl.put(.{ .url = url, .body = data, .headers = &headers, .response_buf = &resp })) |_| {
            return;
        } else |err| {
            last_err = err;
        }
    }
    return last_err;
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

test "backoffMs schedule is tight and monotonic" {
    try std.testing.expectEqual(@as(u64, 0), backoffMs(0));
    try std.testing.expectEqual(@as(u64, 250), backoffMs(1));
    try std.testing.expectEqual(@as(u64, 1000), backoffMs(2));
    try std.testing.expectEqual(@as(u64, 1000), backoffMs(9));
}
