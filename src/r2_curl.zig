//! r2_curl — HTTPS PUT helper backed by libcurl.
//!
//! Why libcurl (not std.crypto.tls / std.http.Client / z3): see openspec
//! `add-synthetic-browser-checks/design.md` § "Decision: TLS via libcurl".
//! Summary: open Zig stdlib TLS interop bugs make a high-volume R2 uploader
//! risky on std.crypto.tls today. libcurl is battle-tested at our PUT volumes.

const std = @import("std");

const c = @cImport({
    @cInclude("curl/curl.h");
});

pub const Error = error{
    CurlInitFailed,
    CurlPerformFailed,
    HttpNonSuccess,
    /// GET returned 404 — used as the "no baseline yet" signal (seed it).
    NotFound,
    ResponseTooLarge,
    HeaderTooLong,
    UrlTooLong,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const PutOptions = struct {
    url: []const u8,
    body: []const u8,
    headers: []const Header = &.{},
    /// Caller-owned buffer that captures the response body. R2 PUT responses
    /// are tiny (empty success, or a few-KB XML error doc); 8–64 KiB is plenty.
    response_buf: []u8,
    timeout_ms: c_long = 30_000,
    connect_timeout_ms: c_long = 5_000,
};

pub const PutResult = struct {
    status: c_long,
    /// Slice into `opts.response_buf` containing the response body.
    response: []const u8,
};

const max_url_bytes = 2048;
const max_header_line_bytes = 1024;

const ReadCtx = struct {
    data: []const u8,
    offset: usize,
};

const WriteCtx = struct {
    buf: []u8,
    written: usize,
    overflow: bool,
};

/// PUT `opts.body` to `opts.url`. Returns 2xx status + response body slice
/// (into `opts.response_buf`), or an Error.
///
/// Initializes/cleans up curl globals per call; safe for one-shot CLI use.
pub fn put(opts: PutOptions) Error!PutResult {
    if (opts.url.len + 1 > max_url_bytes) return Error.UrlTooLong;

    _ = c.curl_global_init(c.CURL_GLOBAL_DEFAULT);
    defer c.curl_global_cleanup();

    const handle = c.curl_easy_init() orelse return Error.CurlInitFailed;
    defer c.curl_easy_cleanup(handle);

    var url_buf: [max_url_bytes]u8 = undefined;
    const url_z = std.fmt.bufPrintZ(&url_buf, "{s}", .{opts.url}) catch
        return Error.UrlTooLong;

    var read_ctx = ReadCtx{ .data = opts.body, .offset = 0 };
    var write_ctx = WriteCtx{ .buf = opts.response_buf, .written = 0, .overflow = false };

    _ = c.curl_easy_setopt(handle, c.CURLOPT_URL, url_z.ptr);
    _ = c.curl_easy_setopt(handle, c.CURLOPT_UPLOAD, @as(c_long, 1));
    _ = c.curl_easy_setopt(handle, c.CURLOPT_READFUNCTION, readCb);
    _ = c.curl_easy_setopt(handle, c.CURLOPT_READDATA, &read_ctx);
    _ = c.curl_easy_setopt(
        handle,
        c.CURLOPT_INFILESIZE_LARGE,
        @as(c.curl_off_t, @intCast(opts.body.len)),
    );
    _ = c.curl_easy_setopt(handle, c.CURLOPT_WRITEFUNCTION, writeCb);
    _ = c.curl_easy_setopt(handle, c.CURLOPT_WRITEDATA, &write_ctx);
    _ = c.curl_easy_setopt(handle, c.CURLOPT_TIMEOUT_MS, opts.timeout_ms);
    _ = c.curl_easy_setopt(handle, c.CURLOPT_CONNECTTIMEOUT_MS, opts.connect_timeout_ms);
    // Always verify TLS. Cloudflare R2 has a valid chain; disabling these
    // would silently mask cert errors.
    _ = c.curl_easy_setopt(handle, c.CURLOPT_SSL_VERIFYPEER, @as(c_long, 1));
    _ = c.curl_easy_setopt(handle, c.CURLOPT_SSL_VERIFYHOST, @as(c_long, 2));
    // No redirects on PUT — R2 should never 3xx. Fail loud if it does.
    _ = c.curl_easy_setopt(handle, c.CURLOPT_FOLLOWLOCATION, @as(c_long, 0));

    // Headers: build a curl_slist of "Name: Value" lines.
    var slist: ?*c.curl_slist = null;
    defer if (slist != null) c.curl_slist_free_all(slist);
    var header_buf: [max_header_line_bytes]u8 = undefined;
    for (opts.headers) |h| {
        const line = std.fmt.bufPrintZ(&header_buf, "{s}: {s}", .{ h.name, h.value }) catch
            return Error.HeaderTooLong;
        slist = c.curl_slist_append(slist, line.ptr);
    }
    if (slist != null) {
        _ = c.curl_easy_setopt(handle, c.CURLOPT_HTTPHEADER, slist);
    }

    const rc = c.curl_easy_perform(handle);

    if (rc != c.CURLE_OK) {
        std.log.warn(
            "curl_easy_perform failed: rc={d} msg={s} url={s}",
            .{ rc, c.curl_easy_strerror(rc), opts.url },
        );
        return Error.CurlPerformFailed;
    }

    if (write_ctx.overflow) {
        std.log.warn("R2 PUT response exceeded buffer ({d} bytes)", .{opts.response_buf.len});
        return Error.ResponseTooLarge;
    }

    var status: c_long = 0;
    _ = c.curl_easy_getinfo(handle, c.CURLINFO_RESPONSE_CODE, &status);

    if (status < 200 or status >= 300) {
        std.log.warn(
            "R2 PUT non-2xx: status={d} url={s} body={s}",
            .{ status, opts.url, opts.response_buf[0..write_ctx.written] },
        );
        return Error.HttpNonSuccess;
    }

    return .{
        .status = status,
        .response = opts.response_buf[0..write_ctx.written],
    };
}

pub const GetOptions = struct {
    url: []const u8,
    headers: []const Header = &.{},
    /// Caller-owned buffer that captures the response body (e.g. a baseline PNG).
    /// Must be large enough for the object; `Error.ResponseTooLarge` otherwise.
    response_buf: []u8,
    timeout_ms: c_long = 30_000,
    connect_timeout_ms: c_long = 5_000,
};

/// GET `opts.url` into `opts.response_buf`. Returns 2xx status + body slice, or
/// `Error.NotFound` on 404 (the "no baseline" signal), `Error.HttpNonSuccess`
/// on other non-2xx. Mirrors `put`'s TLS-verify + no-redirect posture.
pub fn get(opts: GetOptions) Error!PutResult {
    if (opts.url.len + 1 > max_url_bytes) return Error.UrlTooLong;

    _ = c.curl_global_init(c.CURL_GLOBAL_DEFAULT);
    defer c.curl_global_cleanup();

    const handle = c.curl_easy_init() orelse return Error.CurlInitFailed;
    defer c.curl_easy_cleanup(handle);

    var url_buf: [max_url_bytes]u8 = undefined;
    const url_z = std.fmt.bufPrintZ(&url_buf, "{s}", .{opts.url}) catch
        return Error.UrlTooLong;

    var write_ctx = WriteCtx{ .buf = opts.response_buf, .written = 0, .overflow = false };

    _ = c.curl_easy_setopt(handle, c.CURLOPT_URL, url_z.ptr);
    _ = c.curl_easy_setopt(handle, c.CURLOPT_HTTPGET, @as(c_long, 1));
    _ = c.curl_easy_setopt(handle, c.CURLOPT_WRITEFUNCTION, writeCb);
    _ = c.curl_easy_setopt(handle, c.CURLOPT_WRITEDATA, &write_ctx);
    _ = c.curl_easy_setopt(handle, c.CURLOPT_TIMEOUT_MS, opts.timeout_ms);
    _ = c.curl_easy_setopt(handle, c.CURLOPT_CONNECTTIMEOUT_MS, opts.connect_timeout_ms);
    _ = c.curl_easy_setopt(handle, c.CURLOPT_SSL_VERIFYPEER, @as(c_long, 1));
    _ = c.curl_easy_setopt(handle, c.CURLOPT_SSL_VERIFYHOST, @as(c_long, 2));
    _ = c.curl_easy_setopt(handle, c.CURLOPT_FOLLOWLOCATION, @as(c_long, 0));

    var slist: ?*c.curl_slist = null;
    defer if (slist != null) c.curl_slist_free_all(slist);
    var header_buf: [max_header_line_bytes]u8 = undefined;
    for (opts.headers) |h| {
        const line = std.fmt.bufPrintZ(&header_buf, "{s}: {s}", .{ h.name, h.value }) catch
            return Error.HeaderTooLong;
        slist = c.curl_slist_append(slist, line.ptr);
    }
    if (slist != null) {
        _ = c.curl_easy_setopt(handle, c.CURLOPT_HTTPHEADER, slist);
    }

    const rc = c.curl_easy_perform(handle);
    if (rc != c.CURLE_OK) {
        std.log.warn(
            "curl_easy_perform (GET) failed: rc={d} msg={s} url={s}",
            .{ rc, c.curl_easy_strerror(rc), opts.url },
        );
        return Error.CurlPerformFailed;
    }

    var status: c_long = 0;
    _ = c.curl_easy_getinfo(handle, c.CURLINFO_RESPONSE_CODE, &status);

    if (status == 404) return Error.NotFound;

    if (write_ctx.overflow) {
        std.log.warn("R2 GET response exceeded buffer ({d} bytes)", .{opts.response_buf.len});
        return Error.ResponseTooLarge;
    }
    if (status < 200 or status >= 300) {
        std.log.warn("R2 GET non-2xx: status={d} url={s}", .{ status, opts.url });
        return Error.HttpNonSuccess;
    }

    return .{
        .status = status,
        .response = opts.response_buf[0..write_ctx.written],
    };
}

fn readCb(ptr: [*c]u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const ctx: *ReadCtx = @ptrCast(@alignCast(userdata.?));
    const want = size * nmemb;
    const remaining = ctx.data.len - ctx.offset;
    const n = @min(want, remaining);
    if (n == 0) return 0;
    @memcpy(ptr[0..n], ctx.data[ctx.offset..][0..n]);
    ctx.offset += n;
    return n;
}

fn writeCb(ptr: [*c]u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const total = size * nmemb;
    const ctx: *WriteCtx = @ptrCast(@alignCast(userdata.?));
    const remaining = ctx.buf.len - ctx.written;
    if (total > remaining) {
        ctx.overflow = true;
    }
    const n = @min(total, remaining);
    if (n > 0) {
        @memcpy(ctx.buf[ctx.written..][0..n], ptr[0..n]);
        ctx.written += n;
    }
    // Always tell curl we consumed everything — truncation is signalled via
    // ctx.overflow and surfaced as Error.ResponseTooLarge after perform returns.
    return total;
}

test "PutOptions defaults compile" {
    var resp: [128]u8 = undefined;
    const opts = PutOptions{
        .url = "https://example.r2.cloudflarestorage.com/bucket/key",
        .body = "hello",
        .response_buf = &resp,
    };
    try std.testing.expectEqual(@as(c_long, 30_000), opts.timeout_ms);
    try std.testing.expectEqual(@as(c_long, 5_000), opts.connect_timeout_ms);
    try std.testing.expectEqual(@as(usize, 0), opts.headers.len);
}

test "url too long is rejected" {
    var huge: [max_url_bytes + 10]u8 = undefined;
    @memset(&huge, 'a');
    var resp: [16]u8 = undefined;
    const result = put(.{
        .url = &huge,
        .body = "",
        .response_buf = &resp,
    });
    try std.testing.expectError(Error.UrlTooLong, result);
}

test "get: url too long is rejected" {
    // Also forces full analysis of get()'s body (Zig lazy-analyzes uncalled
    // pub fns; this test exercises the guard before any network call).
    var huge: [max_url_bytes + 10]u8 = undefined;
    @memset(&huge, 'a');
    var resp: [16]u8 = undefined;
    const result = get(.{
        .url = &huge,
        .response_buf = &resp,
    });
    try std.testing.expectError(Error.UrlTooLong, result);
}
