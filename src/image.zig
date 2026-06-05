//! image — PNG decode/encode via the vendored stb single-headers.
//!
//! Pure in-memory: decode takes PNG bytes (read by the caller), encode returns
//! PNG bytes (written by the caller). File I/O stays in Zig (src/diff.zig) so
//! this module is hermetically testable with no temp files. The diff math lives
//! in src/pixels.zig and operates on the `Image` RGBA buffers produced here.

const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @cImport({
    @cInclude("stb_image.h");
    @cInclude("stb_image_write.h");
});

pub const Error = error{ DecodeFailed, EncodeFailed };

/// An 8-bit RGBA image, row-major, 4 bytes/pixel. `pixels` is owned by `alloc`.
pub const Image = struct {
    w: usize,
    h: usize,
    pixels: []u8,

    pub fn deinit(self: *Image, alloc: Allocator) void {
        alloc.free(self.pixels);
        self.* = undefined;
    }

    pub fn pixelCount(self: Image) usize {
        return self.w * self.h;
    }
};

/// Decode PNG `bytes` into an RGBA `Image`. The stb buffer is copied into an
/// `alloc`-owned slice and the stb allocation freed before returning.
pub fn decode(alloc: Allocator, bytes: []const u8) !Image {
    var w: c_int = 0;
    var h: c_int = 0;
    var channels: c_int = 0;
    const data = c.stbi_load_from_memory(
        bytes.ptr,
        @intCast(bytes.len),
        &w,
        &h,
        &channels,
        4, // force RGBA
    );
    if (data == null) return Error.DecodeFailed;
    defer c.stbi_image_free(data);
    if (w <= 0 or h <= 0) return Error.DecodeFailed;

    const len = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
    const pixels = try alloc.dupe(u8, data[0..len]);
    return .{ .w = @intCast(w), .h = @intCast(h), .pixels = pixels };
}

const EncodeCtx = struct {
    list: *std.ArrayList(u8),
    alloc: Allocator,
    ok: bool,
};

fn encodeCb(context: ?*anyopaque, data: ?*anyopaque, size: c_int) callconv(.c) void {
    const ctx: *EncodeCtx = @ptrCast(@alignCast(context.?));
    if (size <= 0) return;
    const bytes = @as([*]const u8, @ptrCast(data.?))[0..@intCast(size)];
    ctx.list.appendSlice(ctx.alloc, bytes) catch {
        ctx.ok = false;
    };
}

/// Encode `img` to PNG bytes (caller owns the returned slice).
pub fn encodePng(alloc: Allocator, img: Image) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var ctx = EncodeCtx{ .list = &list, .alloc = alloc, .ok = true };

    const stride: c_int = @intCast(img.w * 4);
    const rc = c.stbi_write_png_to_func(
        encodeCb,
        &ctx,
        @intCast(img.w),
        @intCast(img.h),
        4,
        img.pixels.ptr,
        stride,
    );
    if (rc == 0 or !ctx.ok) return Error.EncodeFailed;
    return list.toOwnedSlice(alloc);
}

test "encode/decode round-trips a known RGBA buffer" {
    const alloc = std.testing.allocator;
    // 2x2 image: red, green / blue, opaque-white.
    var pixels = [_]u8{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 255,
    };
    const src = Image{ .w = 2, .h = 2, .pixels = &pixels };

    const png = try encodePng(alloc, src);
    defer alloc.free(png);
    try std.testing.expect(png.len > 8);
    // PNG magic.
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G' }, png[0..4]);

    var decoded = try decode(alloc, png);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), decoded.w);
    try std.testing.expectEqual(@as(usize, 2), decoded.h);
    try std.testing.expectEqualSlices(u8, &pixels, decoded.pixels);
}

test "decode rejects non-PNG garbage" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(Error.DecodeFailed, decode(alloc, "not a png"));
}
