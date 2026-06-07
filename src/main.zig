//! shutterpipe — Uptrack probe-node sidecar.
//!
//! Handles two jobs that probe-rs delegates per browser check:
//!   1. `diff`   — perceptual diff of two screenshots, return SSIM + region map
//!   2. `upload` — batch-compress + ship per-check artifacts to Cloudflare R2
//!
//! Both subcommands consume JSON on stdin and emit JSON on stdout so probe-rs
//! can drive them through `tokio::process::Command`.

const std = @import("std");
const diff = @import("diff.zig");
const upload = @import("upload.zig");
const stdio = @import("stdio.zig");

const version = "0.1.0";

const usage =
    \\shutterpipe v{s} — Uptrack probe-node sidecar
    \\
    \\USAGE:
    \\  shutterpipe <subcommand> [options]
    \\
    \\SUBCOMMANDS:
    \\  diff     Compute perceptual diff between two screenshots
    \\  upload   Batch-compress and upload artifacts to Cloudflare R2
    \\  version  Print version and exit
    \\  help     Print this message
    \\
    \\Each subcommand reads its JSON request from stdin and writes its
    \\JSON response to stdout. Errors go to stderr with a non-zero exit code.
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.arena.allocator();

    // Zig 0.16: args come through `init.minimal.args`; the iterator yields
    // argv[0] first, so skip it before reading the subcommand.
    var args_it = std.process.Args.Iterator.init(init.minimal.args);
    _ = args_it.next();
    const sub = args_it.next() orelse {
        try printUsage(io, alloc);
        std.process.exit(2);
    };

    if (std.mem.eql(u8, sub, "diff")) {
        try diff.run(io, alloc, init.environ_map);
    } else if (std.mem.eql(u8, sub, "upload")) {
        try upload.run(io, alloc, init.environ_map);
    } else if (std.mem.eql(u8, sub, "version")) {
        try stdio.printOut(io, alloc, "shutterpipe {s}\n", .{version});
    } else if (std.mem.eql(u8, sub, "help") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h")) {
        try printUsage(io, alloc);
    } else {
        try stdio.printOut(io, alloc, "unknown subcommand: {s}\n", .{sub});
        try printUsage(io, alloc);
        std.process.exit(2);
    }
}

fn printUsage(io: std.Io, alloc: std.mem.Allocator) !void {
    try stdio.printOut(io, alloc, usage, .{version});
}

test {
    _ = @import("stdio.zig");
    _ = @import("diff.zig");
    _ = @import("upload.zig");
    _ = @import("image.zig");
    _ = @import("pixels.zig");
    _ = @import("sigv4.zig");
    _ = @import("tar.zig");
    _ = @import("datetime.zig");
    _ = @import("compress.zig");
    _ = @import("r2_curl.zig");
    _ = @import("r2.zig");
}
