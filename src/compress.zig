//! compress — gzip the artifact tarball before the R2 PUT.
//!
//! Bundling already collapses N artifacts into one object; gzip shrinks the
//! highly-compressible text artifacts (HAR/DOM/console JSON, which often dwarf
//! the already-compressed PNG) so R2 storage + egress drop further. std's zstd
//! is decompress-only, so we use flate/gzip (pure Zig, no C dependency).

const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

// level_6 (balanced) deflate parameters.
const level_6: flate.Compress.Options = .{ .good = 8, .nice = 128, .lazy = 16, .chain = 128 };

/// gzip `data` into a fresh, caller-owned slice.
pub fn gzip(alloc: Allocator, data: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, @max(128, data.len / 3));
    errdefer out.deinit();

    var window: [flate.max_window_len]u8 = undefined;
    var comp = try flate.Compress.init(&out.writer, &window, .gzip, level_6);
    try comp.writer.writeAll(data);
    try comp.finish();

    var list = out.toArrayList();
    return list.toOwnedSlice(alloc);
}

test "gzip emits a valid gzip stream that round-trips" {
    const alloc = std.testing.allocator;
    // Repetitive, highly compressible input.
    const original = "the quick brown fox jumps over the lazy dog. " ** 50;

    const gz = try gzip(alloc, original);
    defer alloc.free(gz);

    // gzip magic + deflate method.
    try std.testing.expectEqual(@as(u8, 0x1f), gz[0]);
    try std.testing.expectEqual(@as(u8, 0x8b), gz[1]);
    try std.testing.expectEqual(@as(u8, 0x08), gz[2]);
    // Compressible input should shrink.
    try std.testing.expect(gz.len < original.len);

    // Round-trip via std's gzip decompressor.
    var in: std.Io.Reader = .fixed(gz);
    var dbuf: [flate.max_window_len]u8 = undefined;
    var dec = flate.Decompress.init(&in, .gzip, &dbuf);
    const round = try dec.reader.allocRemaining(alloc, .limited(1 << 20));
    defer alloc.free(round);
    try std.testing.expectEqualStrings(original, round);
}
