//! stdio — thin helpers over the Zig 0.16 `std.Io.File` reader/writer.
//!
//! Zig 0.16's "Writergate" rework removed `std.io.getStdIn()/getStdOut()` and
//! the old `readAllAlloc`. Stdin/stdout are now `std.Io.File` handles whose
//! `.reader(io, buf)` / `.writer(io, buf)` need the process `Io` (handed to
//! `main` via `std.process.Init`). These wrap the new ceremony so the
//! subcommands stay readable.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Read all of stdin into a freshly-allocated, caller-owned slice (capped at
/// `max` bytes).
pub fn readAll(io: Io, alloc: Allocator, max: usize) ![]u8 {
    var buf: [4096]u8 = undefined;
    var fr = std.Io.File.stdin().reader(io, &buf);
    return fr.interface.allocRemaining(alloc, .limited(max));
}

/// Write `bytes` to stdout and flush.
pub fn writeAll(io: Io, bytes: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &buf);
    try fw.interface.writeAll(bytes);
    try fw.interface.flush();
}

/// `allocPrint` into a temporary then write to stdout. Convenient for the
/// formatted usage/version/JSON-error paths.
pub fn printOut(io: Io, alloc: Allocator, comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(alloc, fmt, args);
    try writeAll(io, s);
}

/// Write `bytes` to stderr and flush (diagnostics / non-JSON errors).
pub fn writeErr(io: Io, bytes: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stderr().writer(io, &buf);
    try fw.interface.writeAll(bytes);
    try fw.interface.flush();
}
