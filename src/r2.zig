//! r2 — shared Cloudflare R2 object helpers (SigV4 sign + libcurl transport).
//!
//! Credentials come from the probe node's environment (never a request):
//!   R2_ACCESS_KEY_ID / R2_SECRET_ACCESS_KEY / R2_ENDPOINT
//! Used by `upload` (PUT artifact bundles) and `diff` (GET/seed baselines).

const std = @import("std");
const Allocator = std.mem.Allocator;
const sigv4 = @import("sigv4.zig");
const datetime = @import("datetime.zig");
const r2_curl = @import("r2_curl.zig");

pub const max_attempts: usize = 3;

pub const Creds = struct {
    access_key: []const u8,
    secret_key: []const u8,
    host: []const u8, // <account>.r2.cloudflarestorage.com
};

/// Read R2 credentials from the environment, or null if any are unset/empty.
pub fn readCreds(env: *std.process.Environ.Map) ?Creds {
    const access = env.get("R2_ACCESS_KEY_ID") orelse return null;
    const secret = env.get("R2_SECRET_ACCESS_KEY") orelse return null;
    const host = env.get("R2_ENDPOINT") orelse return null;
    if (access.len == 0 or secret.len == 0 or host.len == 0) return null;
    return .{ .access_key = access, .secret_key = secret, .host = host };
}

/// Exponential-ish backoff (ms) BEFORE attempt N (0-based; attempt 0 immediate).
/// Kept tight so the sidecar stays within probe-rs's wall-clock timeout.
pub fn backoffMs(attempt: usize) u64 {
    return switch (attempt) {
        0 => 0,
        1 => 250,
        else => 1000,
    };
}

/// PUT `data` to `{bucket}/{key}`, signed, with bounded retry.
pub fn putObject(
    io: std.Io,
    alloc: Allocator,
    c: Creds,
    bucket: []const u8,
    key: []const u8,
    data: []const u8,
    stamp: [16]u8,
) !void {
    const path = try std.fmt.allocPrint(alloc, "/{s}/{s}", .{ bucket, key });
    const url = try std.fmt.allocPrint(alloc, "https://{s}{s}", .{ c.host, path });

    var auth = try sigv4.buildPutAuthorization(alloc, .{
        .access_key = c.access_key,
        .secret_key = c.secret_key,
        .host = c.host,
        .path = path,
        .payload = data,
        .amz_date = stamp[0..],
        .date_ymd = datetime.scopeDate(stamp)[0..],
    });
    defer auth.deinit(alloc);

    const headers = [_]r2_curl.Header{
        .{ .name = "Authorization", .value = auth.authorization },
        .{ .name = "x-amz-date", .value = stamp[0..] },
        .{ .name = "x-amz-content-sha256", .value = auth.content_sha256 },
    };

    var resp: [4096]u8 = undefined;
    var attempt: usize = 0;
    var last_err: anyerror = error.CurlPerformFailed;
    while (attempt < max_attempts) : (attempt += 1) {
        const ms = backoffMs(attempt);
        if (ms > 0) std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
        if (r2_curl.put(.{ .url = url, .body = data, .headers = &headers, .response_buf = &resp })) |_| {
            return;
        } else |err| {
            last_err = err;
        }
    }
    return last_err;
}

/// GET `{bucket}/{key}` into `buf`, signed. Returns the body slice (into `buf`),
/// or `null` if the object does not exist (HTTP 404 — the "no baseline" signal).
/// Other transport/HTTP errors propagate.
pub fn getObject(
    io: std.Io,
    alloc: Allocator,
    c: Creds,
    bucket: []const u8,
    key: []const u8,
    buf: []u8,
    stamp: [16]u8,
) !?[]const u8 {
    _ = io; // GET has no retry/sleep for now; one shot.
    const path = try std.fmt.allocPrint(alloc, "/{s}/{s}", .{ bucket, key });
    const url = try std.fmt.allocPrint(alloc, "https://{s}{s}", .{ c.host, path });

    var auth = try sigv4.buildGetAuthorization(alloc, .{
        .access_key = c.access_key,
        .secret_key = c.secret_key,
        .host = c.host,
        .path = path,
        .payload = "",
        .amz_date = stamp[0..],
        .date_ymd = datetime.scopeDate(stamp)[0..],
    });
    defer auth.deinit(alloc);

    const headers = [_]r2_curl.Header{
        .{ .name = "Authorization", .value = auth.authorization },
        .{ .name = "x-amz-date", .value = stamp[0..] },
        .{ .name = "x-amz-content-sha256", .value = auth.content_sha256 },
    };

    if (r2_curl.get(.{ .url = url, .headers = &headers, .response_buf = buf })) |res| {
        return res.response;
    } else |err| {
        if (err == r2_curl.Error.NotFound) return null;
        return err;
    }
}

test "backoffMs schedule is tight and monotonic" {
    try std.testing.expectEqual(@as(u64, 0), backoffMs(0));
    try std.testing.expectEqual(@as(u64, 250), backoffMs(1));
    try std.testing.expectEqual(@as(u64, 1000), backoffMs(2));
    try std.testing.expectEqual(@as(u64, 1000), backoffMs(9));
}
