//! tar — minimal POSIX ustar writer.
//!
//! Bundles a check run's per-step artifacts into ONE object so the R2 PUT count
//! drops ~Nx vs one PUT per file (the dominant R2 cost at scale). Reproducible
//! (mtime/uid/gid = 0) so identical inputs produce identical bytes. No
//! compression here — PNGs are already compressed; HAR/DOM are the only
//! compressible payloads and stay small. (zstd/gzip is a future enhancement.)

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{NameTooLong} || Allocator.Error;

pub const Entry = struct {
    /// Path within the archive (≤100 bytes for the ustar `name` field).
    name: []const u8,
    data: []const u8,
};

const block_size = 512;

/// Build a ustar archive containing `entries`. Caller owns the returned bytes.
pub fn build(alloc: Allocator, entries: []const Entry) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    for (entries) |e| {
        if (e.name.len > 100) return Error.NameTooLong;
        try writeHeader(&out, alloc, e.name, e.data.len);
        try out.appendSlice(alloc, e.data);
        const rem = e.data.len % block_size;
        if (rem != 0) try out.appendNTimes(alloc, 0, block_size - rem);
    }
    // End-of-archive marker: two zero blocks.
    try out.appendNTimes(alloc, 0, 2 * block_size);
    return out.toOwnedSlice(alloc);
}

fn writeHeader(out: *std.ArrayList(u8), alloc: Allocator, name: []const u8, size: usize) Error!void {
    var h = [_]u8{0} ** block_size;

    @memcpy(h[0..name.len], name);
    octalField(h[100..108], 0o644); // mode
    octalField(h[108..116], 0); // uid
    octalField(h[116..124], 0); // gid
    octalField(h[124..136], size); // size
    octalField(h[136..148], 0); // mtime (reproducible)
    // Checksum field is spaces while the checksum is computed.
    @memset(h[148..156], ' ');
    h[156] = '0'; // typeflag: regular file
    @memcpy(h[257..263], "ustar\x00"); // magic
    h[263] = '0';
    h[264] = '0'; // version "00"

    var sum: u32 = 0;
    for (h) |b| sum += b;
    writeChecksum(h[148..156], sum);

    try out.appendSlice(alloc, &h);
}

/// Octal ASCII, zero-padded, with a trailing NUL in the last byte of `dst`.
fn octalField(dst: []u8, value: u64) void {
    var v = value;
    dst[dst.len - 1] = 0;
    var i = dst.len - 1;
    while (i > 0) {
        i -= 1;
        dst[i] = '0' + @as(u8, @intCast(v & 7));
        v >>= 3;
    }
}

/// Checksum field: six octal digits, a NUL, then a space.
fn writeChecksum(field: []u8, sum: u32) void {
    var v = sum;
    var i: usize = 6;
    while (i > 0) {
        i -= 1;
        field[i] = '0' + @as(u8, @intCast(v & 7));
        v >>= 3;
    }
    field[6] = 0;
    field[7] = ' ';
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

test "build produces a block-aligned ustar archive with a valid checksum" {
    const alloc = std.testing.allocator;
    const entries = [_]Entry{
        .{ .name = "summary.json", .data = "{\"ok\":true}" },
        .{ .name = "screenshot.png", .data = &[_]u8{0xAB} ** 600 },
    };
    const archive = try build(alloc, &entries);
    defer alloc.free(archive);

    // 512(hdr)+512(11B padded) + 512(hdr)+1024(600B→2 blocks) + 1024(end) = 3584.
    try std.testing.expectEqual(@as(usize, 3584), archive.len);
    try std.testing.expectEqual(@as(usize, 0), archive.len % block_size);

    // First header: name, typeflag, magic.
    try std.testing.expectEqualStrings("summary.json", archive[0..12]);
    try std.testing.expectEqual(@as(u8, '0'), archive[156]);
    try std.testing.expectEqualStrings("ustar\x00", archive[257..263]);

    // Re-derive the first header's checksum and confirm it matches the field.
    var hdr: [block_size]u8 = undefined;
    @memcpy(&hdr, archive[0..block_size]);
    var stored: u32 = 0;
    {
        // parse the 6 octal digits at [148..154]
        var k: usize = 148;
        while (k < 154) : (k += 1) stored = stored * 8 + (hdr[k] - '0');
    }
    @memset(hdr[148..156], ' ');
    var sum: u32 = 0;
    for (hdr) |b| sum += b;
    try std.testing.expectEqual(sum, stored);

    // Trailer is zeroed.
    for (archive[archive.len - 1024 ..]) |b| try std.testing.expectEqual(@as(u8, 0), b);
}

test "build rejects an over-long name" {
    const alloc = std.testing.allocator;
    const long = "a" ** 101;
    try std.testing.expectError(Error.NameTooLong, build(alloc, &.{.{ .name = long, .data = "x" }}));
}

test "size field decodes to the data length" {
    const alloc = std.testing.allocator;
    const archive = try build(alloc, &.{.{ .name = "f", .data = "hello" }});
    defer alloc.free(archive);
    var size: u64 = 0;
    var k: usize = 124;
    while (k < 135) : (k += 1) {
        if (archive[k] == 0) break;
        size = size * 8 + (archive[k] - '0');
    }
    try std.testing.expectEqual(@as(u64, 5), size);
}
