//! diff — perceptual visual regression for browser-check screenshots.
//!
//! Request (JSON on stdin):
//!   {
//!     "baseline_path": "/tmp/run-123/step_03/screenshot.png",
//!     "new_path":      "/tmp/run-456/step_03/screenshot.png",
//!     "ignore_regions": [                       // optional
//!       { "x": 0, "y": 0, "w": 300, "h": 40 }   // e.g. timestamp banner
//!     ],
//!     "threshold_ssim": 0.97                    // optional, default 0.97
//!   }
//!
//! Response (JSON on stdout):
//!   {
//!     "ssim":           0.9923,
//!     "perceptual_hash":"e3a1b...",
//!     "diff_count":     12,            // changed regions
//!     "passed":         true,
//!     "diff_image_path":"/tmp/run-456/step_03/diff.png"  // null if passed
//!   }

const std = @import("std");

pub fn run(alloc: std.mem.Allocator, args: [][:0]u8) !void {
    _ = args;

    // 1. Read JSON request from stdin.
    const stdin = std.io.getStdIn().reader();
    const body = try stdin.readAllAlloc(alloc, 1 << 20); // 1 MiB cap
    defer alloc.free(body);

    // TODO(diff): parse request via std.json
    // TODO(diff): load both PNG images via zignal
    // TODO(diff): mask ignore_regions
    // TODO(diff): compute SSIM via zignal
    // TODO(diff): compute perceptual hash via zignal
    // TODO(diff): when SSIM below threshold, render diff overlay PNG
    // TODO(diff): write JSON response to stdout

    const stdout = std.io.getStdOut().writer();
    try stdout.print(
        \\{{"error":"not_implemented","subcommand":"diff","received_bytes":{d}}}
        \\
    , .{body.len});
    std.process.exit(1);
}

test "diff placeholder" {
    try std.testing.expect(true);
}
