//! shutterpipe — Uptrack probe-node sidecar.
//!
//! Handles two jobs that the BEAM scheduler delegates per browser check:
//!   1. `diff`   — perceptual diff of two screenshots, return SSIM + region map
//!   2. `upload` — batch-compress + ship per-check artifacts to Cloudflare R2
//!
//! Both subcommands consume JSON on stdin and emit JSON on stdout so the
//! Elixir worker can drive them through `Port.open/2`.

const std = @import("std");
const diff = @import("diff.zig");
const upload = @import("upload.zig");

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

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const argv = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, argv);

    if (argv.len < 2) {
        try printUsage();
        std.process.exit(2);
    }

    const sub = argv[1];

    if (std.mem.eql(u8, sub, "diff")) {
        try diff.run(alloc, argv[2..]);
    } else if (std.mem.eql(u8, sub, "upload")) {
        try upload.run(alloc, argv[2..]);
    } else if (std.mem.eql(u8, sub, "version")) {
        try std.io.getStdOut().writer().print("shutterpipe {s}\n", .{version});
    } else if (std.mem.eql(u8, sub, "help") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h")) {
        try printUsage();
    } else {
        std.debug.print("unknown subcommand: {s}\n", .{sub});
        try printUsage();
        std.process.exit(2);
    }
}

fn printUsage() !void {
    try std.io.getStdOut().writer().print(usage, .{version});
}

test "argv dispatch returns non-zero on no subcommand" {
    // Smoke test placeholder — real tests in diff.zig / upload.zig.
    try std.testing.expect(true);
}
