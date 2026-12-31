//! Persisted HTTP client used for AUR RPC and snapshot downloads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = @import("http.zig");
const log = std.log.scoped(.request);

const Request = @This();

io: Io,
allocator: Allocator,

pub const HttpError = error{
    HttpBadRequest,
    HttpUnauthorized,
    HttpForbidden,
    HttpNotFound,
    HttpRequestTimeout,
    HttpRateLimited,
    HttpInternalServerError,
    HttpBadGateway,
    HttpServiceUnavailable,
    HttpGatewayTimeout,
    HttpUnexpectedStatus,
    ResponseTooLarge,
    CurlFailed,
};
pub const Error = Allocator.Error || std.http.Client.FetchError || HttpError;

const max_retries = 2;
const retry_delays_ms = [max_retries]i64{ 100, 500 };
const max_response_bytes: usize = 32 * 1024 * 1024;
const request_timeout_secs: i64 = 30;

const ClientFetcher = struct {
    fn fetch(
        _: ClientFetcher,
        req: *Request,
        options: std.http.Client.FetchOptions,
    ) Error!std.http.Client.FetchResult {
        var resp = http.get(req.allocator, options.location.url, .{
            .user_agent = http.default_user_agent,
            .timeout_secs = request_timeout_secs,
            .max_bytes = max_response_bytes,
            .allow_http = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ResponseTooLarge => return error.ResponseTooLarge,
            error.Timeout => return error.Timeout,
            error.HttpNotFound => return error.HttpNotFound,
            else => return error.CurlFailed,
        };
        defer resp.deinit(req.allocator);
        if (resp.meta.status < 100 or resp.meta.status > 599) {
            return error.HttpUnexpectedStatus;
        }
        if (options.response_writer) |writer| {
            writer.writeAll(resp.body) catch return error.WriteFailed;
        }
        return .{ .status = @fromBackingInt(@intCast(resp.meta.status)) };
    }
};

// The writer interface erases allocation failures into WriteFailed. Record the
// cause here so response allocation failures cannot be retried as network errors.
const BodyWriter = struct {
    body: *Io.Writer.Allocating,
    max_bytes: usize = max_response_bytes,
    allocation_error: ?Error = null,
    writer: Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },

    fn drain(writer: *Io.Writer, slices: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *BodyWriter = @fieldParentPtr("writer", writer);
        var incoming: usize = 0;
        for (slices, 0..) |s, idx| {
            const mult: usize = if (idx + 1 == slices.len) splat else 1;
            const part = std.math.mul(usize, s.len, mult) catch {
                self.allocation_error = error.ResponseTooLarge;
                return error.WriteFailed;
            };
            incoming = std.math.add(usize, incoming, part) catch {
                self.allocation_error = error.ResponseTooLarge;
                return error.WriteFailed;
            };
        }
        if (incoming > self.max_bytes or self.body.written().len > self.max_bytes - incoming) {
            self.allocation_error = error.ResponseTooLarge;
            return error.WriteFailed;
        }
        return self.body.writer.writeSplat(slices, splat) catch {
            self.allocation_error = error.OutOfMemory;
            return error.WriteFailed;
        };
    }
};

/// Initialize a request helper backed by libcurl (HTTPS-only, bounded timeout & size).
pub fn init(allocator: Allocator, io: Io) Request {
    return .{ .io = io, .allocator = allocator };
}

/// Tear down the request helper.
pub fn deinit(self: *Request) void {
    self.* = undefined;
}

fn isRetryable(err: Error) bool {
    return switch (err) {
        // A server may close an idle keep-alive connection between requests.
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.HttpChunkTruncated,
        // GET is idempotent, so an interrupted transport can be attempted again.
        error.ReadFailed,
        error.WriteFailed,
        error.ConnectionResetByPeer,
        error.ConnectionRefused,
        error.NetworkDown,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.Timeout,
        error.NameServerFailure,
        error.NoAddressReturned,
        error.HttpRequestTimeout,
        error.HttpRateLimited,
        error.HttpInternalServerError,
        error.HttpBadGateway,
        error.HttpServiceUnavailable,
        error.HttpGatewayTimeout,
        => true,
        else => false,
    };
}

// Kept intentionally minimal: libcurl handles are created per call in http.zig.

/// GET `url` and return the response body. The caller owns the slice and
/// must free it with `self.allocator`.
pub fn get(self: *Request, url: []const u8) Error![]const u8 {
    return self.getWithFetcher(url, ClientFetcher{});
}

fn fetchBody(self: *Request, url: []const u8, fetcher: anytype) Error![]const u8 {
    var body: std.Io.Writer.Allocating = .init(self.allocator);
    defer body.deinit();
    var response_writer: BodyWriter = .{ .body = &body };

    log.debug("GET {s}", .{url});
    const result = fetcher.fetch(self, .{
        .location = .{ .url = url },
        .method = .GET,
        .headers = .{ .user_agent = .{ .override = http.default_user_agent } },
        .response_writer = &response_writer.writer,
    }) catch |err| return response_writer.allocation_error orelse err;
    switch (result.status) {
        .ok => {},
        .bad_request => return error.HttpBadRequest,
        .unauthorized => return error.HttpUnauthorized,
        .forbidden => return error.HttpForbidden,
        .not_found => return error.HttpNotFound,
        .request_timeout => return error.HttpRequestTimeout,
        .too_many_requests => return error.HttpRateLimited,
        .internal_server_error => return error.HttpInternalServerError,
        .bad_gateway => return error.HttpBadGateway,
        .service_unavailable => return error.HttpServiceUnavailable,
        .gateway_timeout => return error.HttpGatewayTimeout,
        else => {
            log.debug("GET {s} returned HTTP {d}", .{ url, @backingInt(result.status) });
            return error.HttpUnexpectedStatus;
        },
    }
    return try body.toOwnedSlice();
}

fn getWithFetcher(self: *Request, url: []const u8, fetcher: anytype) Error![]const u8 {
    var retries: usize = 0;
    while (true) {
        return self.fetchBody(url, fetcher) catch |err| {
            if (!isRetryable(err) or retries == max_retries) return err;

            retries += 1;
            log.debug("GET {s} failed with {}; retrying ({d}/{d})", .{
                url,
                err,
                retries,
                max_retries,
            });
            try Io.sleep(self.io, .fromMilliseconds(retry_delays_ms[retries - 1]), .awake);
            continue;
        };
    }
}

const FakeFetcher = struct {
    calls: usize = 0,
    failures_remaining: usize = 0,
    failure: std.http.Client.FetchError = error.HttpConnectionClosing,
    failed_body: []const u8 = "",
    response_body: []const u8 = "snapshot",
    response_status: std.http.Status = .ok,
    initial_statuses: []const std.http.Status = &.{},

    fn fetch(
        self: *FakeFetcher,
        _: *Request,
        options: std.http.Client.FetchOptions,
    ) std.http.Client.FetchError!std.http.Client.FetchResult {
        self.calls += 1;
        if (self.failures_remaining > 0) {
            self.failures_remaining -= 1;
            try options.response_writer.?.writeAll(self.failed_body);
            return self.failure;
        }
        try options.response_writer.?.writeAll(self.response_body);
        const status = if (self.calls <= self.initial_statuses.len)
            self.initial_statuses[self.calls - 1]
        else
            self.response_status;
        return .{ .status = status };
    }
};

test "get retries a closed keep-alive connection and discards the partial body" {
    var request = Request.init(std.testing.allocator, std.testing.io);
    defer request.deinit();
    var fetcher: FakeFetcher = .{
        .failures_remaining = 1,
        .failure = error.HttpConnectionClosing,
        .failed_body = "partial",
        .response_body = "complete",
    };

    const body = try request.getWithFetcher("https://example.test/snapshot", &fetcher);
    defer std.testing.allocator.free(body);

    try std.testing.expectEqual(@as(usize, 2), fetcher.calls);
    try std.testing.expectEqualStrings("complete", body);
}

test "get stops after the built-in retry limit" {
    var request = Request.init(std.testing.allocator, std.testing.io);
    defer request.deinit();
    var fetcher: FakeFetcher = .{
        .failures_remaining = max_retries + 1,
        .failure = error.ConnectionResetByPeer,
    };

    try std.testing.expectError(
        error.ConnectionResetByPeer,
        request.getWithFetcher("https://example.test/snapshot", &fetcher),
    );
    try std.testing.expectEqual(@as(usize, max_retries + 1), fetcher.calls);
}

test "get does not retry permanent HTTP errors" {
    var request = Request.init(std.testing.allocator, std.testing.io);
    defer request.deinit();
    var fetcher: FakeFetcher = .{ .failures_remaining = 1, .failure = error.HttpHeadersInvalid };

    try std.testing.expectError(
        error.HttpHeadersInvalid,
        request.getWithFetcher("https://example.test/snapshot", &fetcher),
    );
    try std.testing.expectEqual(@as(usize, 1), fetcher.calls);
}

test "get rejects HTTP service errors after bounded retries" {
    var request = Request.init(std.testing.allocator, std.testing.io);
    defer request.deinit();
    var fetcher: FakeFetcher = .{
        .response_status = .service_unavailable,
        .response_body = "temporarily unavailable",
    };
    try std.testing.expectError(
        error.HttpServiceUnavailable,
        request.getWithFetcher("https://example.test/snapshot", &fetcher),
    );
    try std.testing.expectEqual(@as(usize, 3), fetcher.calls);
}

test "get retries rate limits and discards each HTTP error body" {
    var request = Request.init(std.testing.allocator, std.testing.io);
    defer request.deinit();
    var fetcher: FakeFetcher = .{
        .initial_statuses = &.{ .too_many_requests, .bad_gateway },
        .response_body = "one body",
    };
    const body = try request.getWithFetcher("https://example.test/rpc", &fetcher);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("one body", body);
    try std.testing.expectEqual(@as(usize, 3), fetcher.calls);
}

test "get does not retry a missing HTTP resource" {
    var request = Request.init(std.testing.allocator, std.testing.io);
    defer request.deinit();
    var fetcher: FakeFetcher = .{ .response_status = .not_found };
    try std.testing.expectError(
        error.HttpNotFound,
        request.getWithFetcher("https://example.test/snapshot", &fetcher),
    );
    try std.testing.expectEqual(@as(usize, 1), fetcher.calls);
}

test "get propagates response allocation failure without retrying" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var request = Request.init(failing.allocator(), std.testing.io);
    defer request.deinit();
    var fetcher: FakeFetcher = .{};
    try std.testing.expectError(
        error.OutOfMemory,
        request.getWithFetcher("https://example.test/snapshot", &fetcher),
    );
    try std.testing.expectEqual(@as(usize, 1), fetcher.calls);
}
