//! pixels — pure visual-regression math over RGBA `Image` buffers.
//!
//! No I/O, no codec: src/image.zig decodes/encodes PNG, this computes the diff.
//! Kept separate so the algorithms are unit-tested with synthetic in-memory
//! images (no temp files, no browser).
//!
//!   - ssim()         mean structural similarity over 8x8 blocks (0..1)
//!   - aHash()        64-bit average perceptual hash
//!   - diffRegions()  count of changed cells on an 8x8 grid (0..64)
//!   - renderOverlay() RGBA image highlighting changed pixels in red
//!   - maskRegion()   neutralise an ignore-region in both images before compare

const std = @import("std");
const Allocator = std.mem.Allocator;
const Image = @import("image.zig").Image;

// SSIM stabilisers for 8-bit dynamic range L=255: C1=(0.01L)^2, C2=(0.03L)^2.
const C1: f64 = 6.5025;
const C2: f64 = 58.5225;
const block: usize = 8;

/// Rec.601 luma at (x,y).
inline fn grayAt(img: Image, x: usize, y: usize) f64 {
    return grayAtIdx(img, y * img.w + x);
}

inline fn grayAtIdx(img: Image, p: usize) f64 {
    const i = p * 4;
    const r: f64 = @floatFromInt(img.pixels[i]);
    const g: f64 = @floatFromInt(img.pixels[i + 1]);
    const b: f64 = @floatFromInt(img.pixels[i + 2]);
    return 0.299 * r + 0.587 * g + 0.114 * b;
}

fn sameDims(a: Image, b: Image) bool {
    return a.w == b.w and a.h == b.h and a.w != 0 and a.h != 0;
}

/// Mean SSIM over non-overlapping 8x8 blocks (edge blocks clamped). Returns
/// 1.0 for identical images, →0 as they diverge. 0 if dimensions differ.
pub fn ssim(a: Image, b: Image) f64 {
    if (!sameDims(a, b)) return 0;

    var total: f64 = 0;
    var nblocks: f64 = 0;

    var by: usize = 0;
    while (by < a.h) : (by += block) {
        const bh = @min(block, a.h - by);
        var bx: usize = 0;
        while (bx < a.w) : (bx += block) {
            const bw = @min(block, a.w - bx);
            const n: f64 = @as(f64, @floatFromInt(bw)) * @as(f64, @floatFromInt(bh));

            var sx: f64 = 0;
            var sy: f64 = 0;
            var sxx: f64 = 0;
            var syy: f64 = 0;
            var sxy: f64 = 0;
            var yy: usize = 0;
            while (yy < bh) : (yy += 1) {
                var xx: usize = 0;
                while (xx < bw) : (xx += 1) {
                    const xv = grayAt(a, bx + xx, by + yy);
                    const yv = grayAt(b, bx + xx, by + yy);
                    sx += xv;
                    sy += yv;
                    sxx += xv * xv;
                    syy += yv * yv;
                    sxy += xv * yv;
                }
            }
            const mx = sx / n;
            const my = sy / n;
            var vx = sxx / n - mx * mx;
            if (vx < 0) vx = 0;
            var vy = syy / n - my * my;
            if (vy < 0) vy = 0;
            const cov = sxy / n - mx * my;

            const s = ((2 * mx * my + C1) * (2 * cov + C2)) /
                ((mx * mx + my * my + C1) * (vx + vy + C2));
            total += s;
            nblocks += 1;
        }
    }
    if (nblocks == 0) return 0;
    return total / nblocks;
}

/// 64-bit average hash: downscale to 8x8 by cell-averaging luma, then set each
/// bit where the cell is at/above the overall mean. Two visually-similar images
/// share most bits (low Hamming distance).
pub fn aHash(img: Image) u64 {
    if (img.w == 0 or img.h == 0) return 0;
    var cells: [64]f64 = undefined;
    var sum: f64 = 0;
    var cy: usize = 0;
    while (cy < 8) : (cy += 1) {
        var cx: usize = 0;
        while (cx < 8) : (cx += 1) {
            cells[cy * 8 + cx] = cellMean(img, cx, cy);
            sum += cells[cy * 8 + cx];
        }
    }
    const mean = sum / 64.0;
    var bits: u64 = 0;
    for (cells, 0..) |v, i| {
        if (v >= mean) bits |= (@as(u64, 1) << @intCast(i));
    }
    return bits;
}

/// Mean luma of the grid cell (cx,cy) of an 8x8 grid over the image.
fn cellMean(img: Image, cx: usize, cy: usize) f64 {
    const x0 = img.w * cx / 8;
    const x1 = @max(x0 + 1, img.w * (cx + 1) / 8);
    const y0 = img.h * cy / 8;
    const y1 = @max(y0 + 1, img.h * (cy + 1) / 8);
    var s: f64 = 0;
    var n: f64 = 0;
    var y = y0;
    while (y < y1 and y < img.h) : (y += 1) {
        var x = x0;
        while (x < x1 and x < img.w) : (x += 1) {
            s += grayAt(img, x, y);
            n += 1;
        }
    }
    return if (n > 0) s / n else 0;
}

/// Number of changed cells on an 8x8 grid: a cell is "changed" when its mean
/// absolute luma difference exceeds `threshold`. Range 0..64. Returns 64 when
/// dimensions differ (treated as wholly changed).
pub fn diffRegions(a: Image, b: Image, threshold: f64) usize {
    if (!sameDims(a, b)) return 64;
    var changed: usize = 0;
    var cy: usize = 0;
    while (cy < 8) : (cy += 1) {
        var cx: usize = 0;
        while (cx < 8) : (cx += 1) {
            const x0 = a.w * cx / 8;
            const x1 = @max(x0 + 1, a.w * (cx + 1) / 8);
            const y0 = a.h * cy / 8;
            const y1 = @max(y0 + 1, a.h * (cy + 1) / 8);
            var s: f64 = 0;
            var n: f64 = 0;
            var y = y0;
            while (y < y1 and y < a.h) : (y += 1) {
                var x = x0;
                while (x < x1 and x < a.w) : (x += 1) {
                    s += @abs(grayAt(a, x, y) - grayAt(b, x, y));
                    n += 1;
                }
            }
            if (n > 0 and s / n > threshold) changed += 1;
        }
    }
    return changed;
}

/// Build an RGBA overlay from `new`: pixels whose luma differs from `base` by
/// more than `threshold` are painted red; unchanged pixels are dimmed to grey
/// so the changes pop. Caller owns the returned image. Requires equal dims.
pub fn renderOverlay(alloc: Allocator, base: Image, new: Image, threshold: f64) !Image {
    std.debug.assert(sameDims(base, new));
    const count = new.w * new.h;
    const pixels = try alloc.alloc(u8, count * 4);
    var p: usize = 0;
    while (p < count) : (p += 1) {
        const gn = grayAtIdx(new, p);
        const gb = grayAtIdx(base, p);
        const i = p * 4;
        if (@abs(gn - gb) > threshold) {
            pixels[i] = 255;
            pixels[i + 1] = 0;
            pixels[i + 2] = 0;
        } else {
            const v: u8 = @intFromFloat(@min(255.0, gn * 0.5));
            pixels[i] = v;
            pixels[i + 1] = v;
            pixels[i + 2] = v;
        }
        pixels[i + 3] = 255;
    }
    return .{ .w = new.w, .h = new.h, .pixels = pixels };
}

/// Neutralise a rectangular region (e.g. a timestamp banner) by zeroing it, so
/// it can't contribute to the diff. Apply to both images with the same rect.
pub fn maskRegion(img: Image, x: usize, y: usize, w: usize, h: usize) void {
    const ymax = @min(y + h, img.h);
    const xmax = @min(x + w, img.w);
    var yy = y;
    while (yy < ymax) : (yy += 1) {
        var xx = x;
        while (xx < xmax) : (xx += 1) {
            const i = (yy * img.w + xx) * 4;
            img.pixels[i] = 0;
            img.pixels[i + 1] = 0;
            img.pixels[i + 2] = 0;
            img.pixels[i + 3] = 255;
        }
    }
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

fn solid(alloc: Allocator, w: usize, h: usize, r: u8, g: u8, b: u8) !Image {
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

test "ssim of identical images is 1.0" {
    const alloc = std.testing.allocator;
    var a = try solid(alloc, 32, 24, 120, 130, 140);
    defer a.deinit(alloc);
    var b = try solid(alloc, 32, 24, 120, 130, 140);
    defer b.deinit(alloc);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), ssim(a, b), 1e-9);
}

test "ssim of black vs white is near zero" {
    const alloc = std.testing.allocator;
    var black = try solid(alloc, 32, 32, 0, 0, 0);
    defer black.deinit(alloc);
    var white = try solid(alloc, 32, 32, 255, 255, 255);
    defer white.deinit(alloc);
    try std.testing.expect(ssim(black, white) < 0.05);
}

test "ssim of dimension mismatch is 0" {
    const alloc = std.testing.allocator;
    var a = try solid(alloc, 32, 32, 10, 10, 10);
    defer a.deinit(alloc);
    var b = try solid(alloc, 16, 16, 10, 10, 10);
    defer b.deinit(alloc);
    try std.testing.expectEqual(@as(f64, 0), ssim(a, b));
}

test "ssim drops for a partly-changed image but stays high" {
    const alloc = std.testing.allocator;
    var a = try solid(alloc, 32, 32, 200, 200, 200);
    defer a.deinit(alloc);
    var b = try solid(alloc, 32, 32, 200, 200, 200);
    defer b.deinit(alloc);
    // Repaint the top-left 8x8 corner black.
    maskRegion(b, 0, 0, 8, 8);
    const s = ssim(a, b);
    try std.testing.expect(s < 1.0);
    try std.testing.expect(s > 0.8); // most of the frame is unchanged
}

test "aHash equal for identical, differs for a gradient" {
    const alloc = std.testing.allocator;
    var flat = try solid(alloc, 64, 64, 128, 128, 128);
    defer flat.deinit(alloc);
    var flat2 = try solid(alloc, 64, 64, 128, 128, 128);
    defer flat2.deinit(alloc);
    try std.testing.expectEqual(aHash(flat), aHash(flat2));

    // Left half black, right half white → a strong horizontal split.
    var split = try solid(alloc, 64, 64, 0, 0, 0);
    defer split.deinit(alloc);
    var x: usize = 32;
    while (x < 64) : (x += 1) {
        var y: usize = 0;
        while (y < 64) : (y += 1) {
            const i = (y * 64 + x) * 4;
            split.pixels[i] = 255;
            split.pixels[i + 1] = 255;
            split.pixels[i + 2] = 255;
        }
    }
    try std.testing.expect(aHash(split) != aHash(flat));
}

test "diffRegions counts changed cells and masking neutralises them" {
    const alloc = std.testing.allocator;
    var a = try solid(alloc, 64, 64, 100, 100, 100);
    defer a.deinit(alloc);
    var b = try solid(alloc, 64, 64, 100, 100, 100);
    defer b.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), diffRegions(a, b, 10));

    // Change the whole left half of b → ~32 of 64 grid cells flip.
    var x: usize = 0;
    while (x < 32) : (x += 1) {
        var y: usize = 0;
        while (y < 64) : (y += 1) {
            const i = (y * 64 + x) * 4;
            b.pixels[i] = 255;
            b.pixels[i + 1] = 255;
            b.pixels[i + 2] = 255;
        }
    }
    const changed = diffRegions(a, b, 10);
    try std.testing.expect(changed >= 24 and changed <= 40);

    // Masking the changed half in BOTH images removes the difference.
    maskRegion(a, 0, 0, 32, 64);
    maskRegion(b, 0, 0, 32, 64);
    try std.testing.expectEqual(@as(usize, 0), diffRegions(a, b, 10));
}

test "renderOverlay paints changed pixels red, dims the rest" {
    const alloc = std.testing.allocator;
    var a = try solid(alloc, 4, 1, 50, 50, 50);
    defer a.deinit(alloc);
    var b = try solid(alloc, 4, 1, 50, 50, 50);
    defer b.deinit(alloc);
    // Make pixel 0 of b bright (changed), rest identical.
    b.pixels[0] = 255;
    b.pixels[1] = 255;
    b.pixels[2] = 255;

    var ov = try renderOverlay(alloc, a, b, 25);
    defer ov.deinit(alloc);
    // pixel 0 -> red
    try std.testing.expectEqual(@as(u8, 255), ov.pixels[0]);
    try std.testing.expectEqual(@as(u8, 0), ov.pixels[1]);
    try std.testing.expectEqual(@as(u8, 0), ov.pixels[2]);
    // pixel 1 -> dimmed grey (not red)
    try std.testing.expect(ov.pixels[4] == ov.pixels[5] and ov.pixels[5] == ov.pixels[6]);
    try std.testing.expect(ov.pixels[4] < 50);
}
