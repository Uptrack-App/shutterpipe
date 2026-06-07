//! diff — perceptual visual regression for browser-check screenshots.
//!
//! Request (JSON on stdin):
//!   {
//!     "baseline_path": "/tmp/run-123/step_03/screenshot.png",
//!     "new_path":      "/tmp/run-456/step_03/screenshot.png",
//!     "ignore_regions": [ { "x": 0, "y": 0, "w": 300, "h": 40 } ],  // optional
//!     "threshold_ssim": 0.97                                        // optional
//!   }
//!
//! Response (JSON on stdout, exit 0):
//!   {
//!     "ssim":            0.9923,
//!     "perceptual_hash": "e3a1b0c4...",     // 16 hex chars (aHash of new)
//!     "diff_count":      12,                // changed grid cells, 0..64
//!     "passed":          true,
//!     "diff_image_path": "...diff.png"      // null when passed / dims differ
//!   }
//!
//! The diff math is in src/pixels.zig; PNG codec in src/image.zig. `diffImages`
//! below is the pure core (no I/O) and is unit-tested with synthetic images;
//! `run` adds JSON + file I/O and is covered by the shell e2e in the build.

const std = @import("std");
const Allocator = std.mem.Allocator;
const stdio = @import("stdio.zig");
const image = @import("image.zig");
const pixels = @import("pixels.zig");
const datetime = @import("datetime.zig");
const r2 = @import("r2.zig");
const Image = image.Image;

const max_png_bytes: usize = 16 << 20; // 16 MiB screenshot cap
const region_threshold: f64 = 10.0; // mean luma diff per grid cell → "changed"
const overlay_threshold: f64 = 25.0; // per-pixel luma diff → painted red

const Region = struct { x: usize = 0, y: usize = 0, w: usize = 0, h: usize = 0 };

const Request = struct {
    /// Local baseline file. Optional when `baseline_r2_key` is given instead.
    baseline_path: ?[]const u8 = null,
    new_path: []const u8,
    ignore_regions: []const Region = &.{},
    threshold_ssim: f64 = 0.97,
    /// R2 baseline source (auto-seed + alert-on-drift flow). When set and the
    /// object is absent (404), the new screenshot SEEDS the baseline and the run
    /// passes (nothing to compare against yet). Creds come from env.
    baseline_r2_key: ?[]const u8 = null,
    r2_bucket: ?[]const u8 = null,
};

pub const Outcome = struct {
    ssim: f64,
    perceptual_hash: u64,
    diff_count: usize,
    passed: bool,
    /// Present iff the check failed and dimensions match; caller frees.
    overlay: ?Image,
};

/// Pure diff over two decoded images. The caller masks ignore-regions (mutating
/// both) before calling. No file or stdio I/O — unit-tested directly.
pub fn diffImages(alloc: Allocator, base: Image, new: Image, threshold_ssim: f64) !Outcome {
    const s = pixels.ssim(base, new);
    const hash = pixels.aHash(new);
    const regions = pixels.diffRegions(base, new, region_threshold);
    const passed = s >= threshold_ssim;

    var overlay: ?Image = null;
    if (!passed and base.w == new.w and base.h == new.h) {
        overlay = try pixels.renderOverlay(alloc, base, new, overlay_threshold);
    }
    return .{
        .ssim = s,
        .perceptual_hash = hash,
        .diff_count = regions,
        .passed = passed,
        .overlay = overlay,
    };
}

pub fn run(io: std.Io, alloc: Allocator, env: *std.process.Environ.Map) !void {
    const body = try stdio.readAll(io, alloc, 1 << 20);
    defer alloc.free(body);

    const parsed = std.json.parseFromSlice(Request, alloc, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try emitError(io, alloc, "invalid_request");
        std.process.exit(2);
    };
    defer parsed.deinit();
    const req = parsed.value;

    const dir = std.Io.Dir.cwd();
    const new_png = dir.readFileAlloc(io, req.new_path, alloc, .limited(max_png_bytes)) catch {
        try emitError(io, alloc, "new_unreadable");
        std.process.exit(1);
    };
    defer alloc.free(new_png);

    var new = image.decode(alloc, new_png) catch {
        try emitError(io, alloc, "new_decode_failed");
        std.process.exit(1);
    };
    defer new.deinit(alloc);

    // Resolve the baseline bytes from a local file or from R2. On an R2 miss
    // (404) we SEED the baseline with the new screenshot and report a pass —
    // the first successful run establishes the baseline (auto-seed flow).
    const base_png = resolveBaseline(io, alloc, env, dir, req, new_png) catch |e| {
        const code = switch (e) {
            error.NoBaselineSource => "no_baseline_source",
            error.R2NotConfigured => "r2_not_configured",
            error.BaselineFetchFailed => "baseline_fetch_failed",
            else => "baseline_unreadable",
        };
        try emitError(io, alloc, code);
        std.process.exit(1);
    };
    if (base_png == null) {
        // Seeded: nothing to compare yet. Report a passing, seeded outcome.
        const hash_hex = try std.fmt.allocPrint(alloc, "{x:0>16}", .{pixels.aHash(new)});
        try stdio.printOut(io, alloc,
            \\{{"ssim":1.000000,"perceptual_hash":"{s}","diff_count":0,"passed":true,"baseline_seeded":true,"diff_image_path":null}}
            \\
        , .{hash_hex});
        return;
    }
    const base_bytes = base_png.?;
    defer alloc.free(base_bytes);

    var base = image.decode(alloc, base_bytes) catch {
        try emitError(io, alloc, "baseline_decode_failed");
        std.process.exit(1);
    };
    defer base.deinit(alloc);

    // Neutralise ignore-regions in BOTH images before comparing.
    for (req.ignore_regions) |r| {
        pixels.maskRegion(base, r.x, r.y, r.w, r.h);
        pixels.maskRegion(new, r.x, r.y, r.w, r.h);
    }

    var outcome = try diffImages(alloc, base, new, req.threshold_ssim);
    defer if (outcome.overlay) |*ov| ov.deinit(alloc);

    var diff_path: ?[]const u8 = null;
    if (outcome.overlay) |ov| {
        const png = try image.encodePng(alloc, ov);
        defer alloc.free(png);
        const path = try diffPathFor(alloc, req.new_path);
        if (dir.writeFile(io, .{ .sub_path = path, .data = png })) |_| {
            diff_path = path;
        } else |_| {
            // Non-fatal: still report the numeric result, just no overlay file.
        }
    }

    const hash_hex = try std.fmt.allocPrint(alloc, "{x:0>16}", .{outcome.perceptual_hash});
    if (diff_path) |dp| {
        try stdio.printOut(io, alloc,
            \\{{"ssim":{d:.6},"perceptual_hash":"{s}","diff_count":{d},"passed":{},"diff_image_path":"{s}"}}
            \\
        , .{ outcome.ssim, hash_hex, outcome.diff_count, outcome.passed, dp });
    } else {
        try stdio.printOut(io, alloc,
            \\{{"ssim":{d:.6},"perceptual_hash":"{s}","diff_count":{d},"passed":{},"diff_image_path":null}}
            \\
        , .{ outcome.ssim, hash_hex, outcome.diff_count, outcome.passed });
    }
}

const BaselineError = error{
    NoBaselineSource,
    R2NotConfigured,
    BaselineFetchFailed,
    BaselineUnreadable,
};

/// Returns the baseline PNG bytes (caller frees), or `null` when an R2 baseline
/// was absent and has just been SEEDED from `new_png`. Sources, in order:
///   1. `baseline_path` — a local file (existing behavior; bytes are duped so
///      the caller's free is uniform).
///   2. `baseline_r2_key` + `r2_bucket` — fetched from R2 (creds from env). A
///      404 seeds the baseline with `new_png` and returns null.
fn resolveBaseline(
    io: std.Io,
    alloc: Allocator,
    env: *std.process.Environ.Map,
    dir: std.Io.Dir,
    req: Request,
    new_png: []const u8,
) (BaselineError || Allocator.Error)!?[]u8 {
    if (req.baseline_path) |p| {
        const bytes = dir.readFileAlloc(io, p, alloc, .limited(max_png_bytes)) catch
            return BaselineError.BaselineUnreadable;
        return bytes;
    }

    const key = req.baseline_r2_key orelse return BaselineError.NoBaselineSource;
    const bucket = req.r2_bucket orelse return BaselineError.NoBaselineSource;
    const creds = r2.readCreds(env) orelse return BaselineError.R2NotConfigured;

    const now_ts = std.Io.Clock.real.now(io);
    const epoch_secs: u64 = @intCast(@divFloor(now_ts.nanoseconds, std.time.ns_per_s));
    const stamp = datetime.amzStamp(epoch_secs);

    const buf = try alloc.alloc(u8, max_png_bytes);
    const fetched = r2.getObject(io, alloc, creds, bucket, key, buf, stamp) catch {
        alloc.free(buf);
        return BaselineError.BaselineFetchFailed;
    };
    if (fetched) |slice| {
        // Own the bytes independently of `buf` so the caller's free is uniform.
        const owned = try alloc.dupe(u8, slice);
        alloc.free(buf);
        return owned;
    }
    // 404 → seed the baseline with the current screenshot, then signal "seeded".
    alloc.free(buf);
    r2.putObject(io, alloc, creds, bucket, key, new_png, stamp) catch
        return BaselineError.BaselineFetchFailed;
    return null;
}

fn emitError(io: std.Io, alloc: Allocator, code: []const u8) !void {
    try stdio.printOut(io, alloc,
        \\{{"error":"{s}","subcommand":"diff"}}
        \\
    , .{code});
}

/// `foo/bar.png` → `foo/bar.diff.png`; anything else gets `.diff.png` appended.
fn diffPathFor(alloc: Allocator, new_path: []const u8) ![]u8 {
    const stem = if (std.mem.endsWith(u8, new_path, ".png"))
        new_path[0 .. new_path.len - ".png".len]
    else
        new_path;
    return std.fmt.allocPrint(alloc, "{s}.diff.png", .{stem});
}

// ---------------------------------------------------------------------------
// tests — the pure core; the file/JSON path is exercised by the shell e2e.
// ---------------------------------------------------------------------------

fn testSolid(alloc: Allocator, w: usize, h: usize, r: u8, g: u8, b: u8) !Image {
    const px = try alloc.alloc(u8, w * h * 4);
    var p: usize = 0;
    while (p < w * h) : (p += 1) {
        px[p * 4] = r;
        px[p * 4 + 1] = g;
        px[p * 4 + 2] = b;
        px[p * 4 + 3] = 255;
    }
    return .{ .w = w, .h = h, .pixels = px };
}

test "diffImages: identical → passed, ssim 1.0, no overlay" {
    const alloc = std.testing.allocator;
    var a = try testSolid(alloc, 32, 32, 100, 110, 120);
    defer a.deinit(alloc);
    var b = try testSolid(alloc, 32, 32, 100, 110, 120);
    defer b.deinit(alloc);

    var o = try diffImages(alloc, a, b, 0.97);
    defer if (o.overlay) |*ov| ov.deinit(alloc);
    try std.testing.expect(o.passed);
    try std.testing.expect(o.overlay == null);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), o.ssim, 1e-9);
    try std.testing.expectEqual(@as(usize, 0), o.diff_count);
}

test "diffImages: black vs white → failed, overlay present, many changed cells" {
    const alloc = std.testing.allocator;
    var a = try testSolid(alloc, 64, 64, 0, 0, 0);
    defer a.deinit(alloc);
    var b = try testSolid(alloc, 64, 64, 255, 255, 255);
    defer b.deinit(alloc);

    var o = try diffImages(alloc, a, b, 0.97);
    defer if (o.overlay) |*ov| ov.deinit(alloc);
    try std.testing.expect(!o.passed);
    try std.testing.expect(o.overlay != null);
    try std.testing.expectEqual(@as(usize, 64), o.diff_count);
    try std.testing.expect(o.ssim < 0.05);
}

test "diffImages: threshold gates a small change" {
    const alloc = std.testing.allocator;
    var a = try testSolid(alloc, 64, 64, 128, 128, 128);
    defer a.deinit(alloc);
    var b = try testSolid(alloc, 64, 64, 128, 128, 128);
    defer b.deinit(alloc);
    // One 8x8 corner changes — high SSIM, but a strict threshold should fail it.
    pixels.maskRegion(b, 0, 0, 8, 8);

    var lenient = try diffImages(alloc, a, b, 0.5);
    defer if (lenient.overlay) |*ov| ov.deinit(alloc);
    try std.testing.expect(lenient.passed);
    try std.testing.expect(lenient.overlay == null);

    var strict = try diffImages(alloc, a, b, 0.999);
    defer if (strict.overlay) |*ov| ov.deinit(alloc);
    try std.testing.expect(!strict.passed);
    try std.testing.expect(strict.overlay != null);
}

test "diffPathFor derives a sibling .diff.png" {
    const alloc = std.testing.allocator;
    const a = try diffPathFor(alloc, "/tmp/run/screenshot.png");
    defer alloc.free(a);
    try std.testing.expectEqualStrings("/tmp/run/screenshot.diff.png", a);
    const b = try diffPathFor(alloc, "/tmp/run/shot");
    defer alloc.free(b);
    try std.testing.expectEqualStrings("/tmp/run/shot.diff.png", b);
}
