//! upload — batch-compress + ship per-check artifacts to Cloudflare R2.
//!
//! Strategy:
//!   - Receive a manifest of per-step artifact paths (screenshots, console,
//!     HAR, DOM) for a single check run.
//!   - Compress: PNG -> WebP (~40% smaller), HAR/DOM -> zstd (~80% smaller).
//!   - Bundle the per-step artifacts into one tarball per check run so the
//!     R2 object-write count drops ~10x vs one PUT per artifact (the dominant
//!     R2 cost at scale).
//!   - PUT the tarball + a summary.json manifest under
//!     `{monitor_id}/{check_run_id}/`.
//!
//! Request (JSON on stdin):
//!   {
//!     "monitor_id":   "mon_abc",
//!     "check_run_id": "run_xyz",
//!     "r2_bucket":    "uptrack-browser-artifacts-prod",
//!     "r2_prefix":    "mon_abc/run_xyz/",
//!     "expires_at":   "2026-06-23T00:00:00Z",
//!     "steps": [
//!       { "index": 0, "screenshot": "...", "console": "...", "har": "...", "dom": "..." },
//!       ...
//!     ]
//!   }
//!
//! Response (JSON on stdout):
//!   {
//!     "uploaded":   true,
//!     "tarball_key":"mon_abc/run_xyz/artifacts.tar.zst",
//!     "summary_key":"mon_abc/run_xyz/summary.json",
//!     "bytes":      214592,
//!     "duration_ms":182
//!   }

const std = @import("std");
const r2_curl = @import("r2_curl.zig");

pub fn run(alloc: std.mem.Allocator, args: [][:0]u8) !void {
    _ = args;

    const stdin = std.io.getStdIn().reader();
    const body = try stdin.readAllAlloc(alloc, 1 << 24); // 16 MiB cap — manifests are small but artifact data is referenced by path
    defer alloc.free(body);

    // TODO(upload): parse request via std.json
    // TODO(upload): compress screenshots (PNG -> WebP via libwebp C binding)
    // TODO(upload): compress HAR + DOM with zstd
    // TODO(upload): assemble tar.zst bundle in /tmp
    // TODO(upload): PUT bundle + summary.json under r2_prefix via r2_curl.put
    //               (see src/r2_curl.zig; libcurl is used in place of
    //               std.crypto.tls / z3 per openspec design decision)
    // TODO(upload): on PUT failure, exponential backoff up to 3 retries
    //               (1s / 5s / 25s with jitter) — see synthetic-browser-monitoring
    //               spec § "R2 upload failure with retry"
    // TODO(upload): cleanup local tmpfs
    // TODO(upload): write JSON response to stdout

    const stdout = std.io.getStdOut().writer();
    try stdout.print(
        \\{{"error":"not_implemented","subcommand":"upload","received_bytes":{d}}}
        \\
    , .{body.len});
    std.process.exit(1);
}

test "upload placeholder" {
    try std.testing.expect(true);
}
