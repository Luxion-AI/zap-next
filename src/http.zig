//! libcurl-backed HTTP/2 client with conditional GET, Range resume, and multi-fetch.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const default_user_agent = "zap/0.1.0";

extern fn zap_curl_global_init() c_int;
extern fn zap_curl_global_cleanup() void;
extern fn zap_curl_free(ptr: ?*anyopaque) void;
extern fn zap_curl_get(
    url: [*:0]const u8,
    user_agent: ?[*:0]const u8,
    if_none_match: ?[*:0]const u8,
    if_modified_since: ?[*:0]const u8,
    extra_header: ?[*:0]const u8,
    timeout_secs: c_long,
    max_bytes: usize,
    https_only: c_int,
    out_data: *?[*]u8,
    out_len: *usize,
    out_status: *c_long,
    out_etag: [*]u8,
    etag_cap: usize,
    out_last_mod: [*]u8,
    last_mod_cap: usize,
) c_int;
extern fn zap_curl_download(
    url: [*:0]const u8,
    dest_path: [*:0]const u8,
    user_agent: ?[*:0]const u8,
    if_none_match: ?[*:0]const u8,
    if_modified_since: ?[*:0]const u8,
    extra_header: ?[*:0]const u8,
    resume_from: i64,
    timeout_secs: c_long,
    max_bytes: usize,
    show_progress: c_int,
    https_only: c_int,
    out_status: *c_long,
    out_etag: [*]u8,
    etag_cap: usize,
    out_last_mod: [*]u8,
    last_mod_cap: usize,
) c_int;
extern fn zap_curl_head(
    url: [*:0]const u8,
    user_agent: ?[*:0]const u8,
    if_none_match: ?[*:0]const u8,
    if_modified_since: ?[*:0]const u8,
    extra_header: ?[*:0]const u8,
    timeout_secs: c_long,
    https_only: c_int,
    out_status: *c_long,
    out_etag: [*]u8,
    etag_cap: usize,
    out_last_mod: [*]u8,
    last_mod_cap: usize,
    out_content_len: *i64,
) c_int;
extern fn zap_curl_fetch_many(
    urls: [*]const [*:0]const u8,
    count: usize,
    max_concurrency: usize,
    user_agent: ?[*:0]const u8,
    timeout_secs: c_long,
    max_bytes_each: usize,
    out_data: [*]?[*]u8,
    out_len: [*]usize,
    out_status: [*]c_long,
    out_rc: [*]c_int,
) c_int;

var init_state: std.atomic.Value(u8) = .init(0);

pub fn ensureInit() void {
    if (init_state.load(.acquire) == 2) return;
    if (init_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        _ = zap_curl_global_init();
        init_state.store(2, .release);
        return;
    }
    while (init_state.load(.acquire) != 2) {
        std.atomic.spinLoopHint();
    }
}

pub const Error = Allocator.Error || error{
    CurlFailed,
    Timeout,
    ResponseTooLarge,
    FileOpenFailed,
    HttpNotFound,
    HttpErrorStatus,
};

pub const Meta = struct {
    status: i64,
    etag: []const u8,
    last_modified: []const u8,
    content_length: i64 = -1,

    pub fn deinit(self: *Meta, allocator: Allocator) void {
        allocator.free(self.etag);
        allocator.free(self.last_modified);
        self.* = undefined;
    }
};

pub const Response = struct {
    meta: Meta,
    body: []u8,

    pub fn deinit(self: *Response, allocator: Allocator) void {
        self.meta.deinit(allocator);
        allocator.free(self.body);
        self.* = undefined;
    }
};

pub const Options = struct {
    user_agent: []const u8 = default_user_agent,
    if_none_match: ?[]const u8 = null,
    if_modified_since: ?[]const u8 = null,
    extra_header: ?[]const u8 = null,
    timeout_secs: i64 = 30,
    max_bytes: usize = 64 * 1024 * 1024,
    resume_from: i64 = 0,
    show_progress: bool = false,
    allow_http: bool = false,
};

fn dupeOptZ(allocator: Allocator, opt: ?[]const u8) Allocator.Error!?[:0]u8 {
    const s = opt orelse return null;
    if (s.len == 0) return null;
    return try allocator.dupeSentinel(u8, s, 0);
}

fn optPtr(opt: ?[:0]u8) ?[*:0]const u8 {
    return if (opt) |s| s.ptr else null;
}

pub fn get(allocator: Allocator, url: []const u8, opts: Options) Error!Response {
    ensureInit();
    const url_z = try allocator.dupeSentinel(u8, url, 0);
    defer allocator.free(url_z);
    const ua_z = try allocator.dupeSentinel(u8, opts.user_agent, 0);
    defer allocator.free(ua_z);
    const etag_in = try dupeOptZ(allocator, opts.if_none_match);
    defer if (etag_in) |s| allocator.free(s);
    const lm_in = try dupeOptZ(allocator, opts.if_modified_since);
    defer if (lm_in) |s| allocator.free(s);
    const extra_in = try dupeOptZ(allocator, opts.extra_header);
    defer if (extra_in) |s| allocator.free(s);

    var out_data: ?[*]u8 = null;
    var out_len: usize = 0;
    var out_status: c_long = 0;
    var etag_buf: [256]u8 = @splat(0);
    var lm_buf: [128]u8 = @splat(0);

    const rc = zap_curl_get(
        url_z.ptr,
        ua_z.ptr,
        optPtr(etag_in),
        optPtr(lm_in),
        optPtr(extra_in),
        @intCast(opts.timeout_secs),
        opts.max_bytes,
        if (opts.allow_http) 0 else 1,
        &out_data,
        &out_len,
        &out_status,
        &etag_buf,
        etag_buf.len,
        &lm_buf,
        lm_buf.len,
    );
    defer if (out_data) |ptr| zap_curl_free(ptr);
    if (rc == -2) return error.ResponseTooLarge;
    if (rc == -4) return error.Timeout;
    if (rc != 0) return error.CurlFailed;

    const body = if (out_data) |ptr|
        try allocator.dupe(u8, ptr[0..out_len])
    else
        try allocator.alloc(u8, 0);
    errdefer allocator.free(body);

    const etag = try allocator.dupe(u8, std.mem.sliceTo(&etag_buf, 0));
    errdefer allocator.free(etag);
    const lm = try allocator.dupe(u8, std.mem.sliceTo(&lm_buf, 0));

    return .{
        .meta = .{
            .status = @intCast(out_status),
            .etag = etag,
            .last_modified = lm,
        },
        .body = body,
    };
}

pub fn downloadFile(
    allocator: Allocator,
    url: []const u8,
    dest_path: []const u8,
    opts: Options,
) Error!Meta {
    ensureInit();
    const url_z = try allocator.dupeSentinel(u8, url, 0);
    defer allocator.free(url_z);
    const dest_z = try allocator.dupeSentinel(u8, dest_path, 0);
    defer allocator.free(dest_z);
    const ua_z = try allocator.dupeSentinel(u8, opts.user_agent, 0);
    defer allocator.free(ua_z);
    const etag_in = try dupeOptZ(allocator, opts.if_none_match);
    defer if (etag_in) |s| allocator.free(s);
    const lm_in = try dupeOptZ(allocator, opts.if_modified_since);
    defer if (lm_in) |s| allocator.free(s);
    const extra_in = try dupeOptZ(allocator, opts.extra_header);
    defer if (extra_in) |s| allocator.free(s);

    var out_status: c_long = 0;
    var etag_buf: [256]u8 = @splat(0);
    var lm_buf: [128]u8 = @splat(0);

    const rc = zap_curl_download(
        url_z.ptr,
        dest_z.ptr,
        ua_z.ptr,
        optPtr(etag_in),
        optPtr(lm_in),
        optPtr(extra_in),
        opts.resume_from,
        @intCast(opts.timeout_secs),
        opts.max_bytes,
        if (opts.show_progress) 1 else 0,
        if (opts.allow_http) 0 else 1,
        &out_status,
        &etag_buf,
        etag_buf.len,
        &lm_buf,
        lm_buf.len,
    );
    if (rc == -2) return error.ResponseTooLarge;
    if (rc == -3) return error.FileOpenFailed;
    if (rc != 0) return error.CurlFailed;

    const etag = try allocator.dupe(u8, std.mem.sliceTo(&etag_buf, 0));
    errdefer allocator.free(etag);
    const lm = try allocator.dupe(u8, std.mem.sliceTo(&lm_buf, 0));

    return .{
        .status = @intCast(out_status),
        .etag = etag,
        .last_modified = lm,
    };
}

pub fn head(allocator: Allocator, url: []const u8, opts: Options) Error!Meta {
    ensureInit();
    const url_z = try allocator.dupeSentinel(u8, url, 0);
    defer allocator.free(url_z);
    const ua_z = try allocator.dupeSentinel(u8, opts.user_agent, 0);
    defer allocator.free(ua_z);
    const etag_in = try dupeOptZ(allocator, opts.if_none_match);
    defer if (etag_in) |s| allocator.free(s);
    const lm_in = try dupeOptZ(allocator, opts.if_modified_since);
    defer if (lm_in) |s| allocator.free(s);
    const extra_in = try dupeOptZ(allocator, opts.extra_header);
    defer if (extra_in) |s| allocator.free(s);

    var out_status: c_long = 0;
    var content_len: i64 = -1;
    var etag_buf: [256]u8 = @splat(0);
    var lm_buf: [128]u8 = @splat(0);

    const rc = zap_curl_head(
        url_z.ptr,
        ua_z.ptr,
        optPtr(etag_in),
        optPtr(lm_in),
        optPtr(extra_in),
        @intCast(opts.timeout_secs),
        if (opts.allow_http) 0 else 1,
        &out_status,
        &etag_buf,
        etag_buf.len,
        &lm_buf,
        lm_buf.len,
        &content_len,
    );
    if (rc != 0) return error.CurlFailed;

    const etag = try allocator.dupe(u8, std.mem.sliceTo(&etag_buf, 0));
    errdefer allocator.free(etag);
    const lm = try allocator.dupe(u8, std.mem.sliceTo(&lm_buf, 0));

    return .{
        .status = @intCast(out_status),
        .etag = etag,
        .last_modified = lm,
        .content_length = content_len,
    };
}

pub const MultiResult = struct {
    status: i64,
    ok: bool,
    body: []u8,
};

pub fn fetchMany(
    allocator: Allocator,
    urls: []const []const u8,
    max_concurrency: usize,
    timeout_secs: i64,
    max_bytes_each: usize,
) Error![]MultiResult {
    ensureInit();
    const out = try allocator.alloc(MultiResult, urls.len);
    errdefer allocator.free(out);
    if (urls.len == 0) return out;

    const url_z_list = try allocator.alloc([:0]u8, urls.len);
    var z_built: usize = 0;
    defer {
        for (url_z_list[0..z_built]) |s| allocator.free(s);
        allocator.free(url_z_list);
    }
    const url_ptrs = try allocator.alloc([*:0]const u8, urls.len);
    defer allocator.free(url_ptrs);

    for (urls, 0..) |u, i| {
        url_z_list[i] = try allocator.dupeSentinel(u8, u, 0);
        url_ptrs[i] = url_z_list[i].ptr;
        z_built += 1;
    }

    const raw_data = try allocator.alloc(?[*]u8, urls.len);
    defer allocator.free(raw_data);
    const raw_len = try allocator.alloc(usize, urls.len);
    defer allocator.free(raw_len);
    const raw_status = try allocator.alloc(c_long, urls.len);
    defer allocator.free(raw_status);
    const raw_rc = try allocator.alloc(c_int, urls.len);
    defer allocator.free(raw_rc);
    @memset(raw_data, null);
    @memset(raw_len, 0);
    @memset(raw_status, 0);
    @memset(raw_rc, -1);

    const rc = zap_curl_fetch_many(
        url_ptrs.ptr,
        urls.len,
        max_concurrency,
        default_user_agent,
        @intCast(timeout_secs),
        max_bytes_each,
        raw_data.ptr,
        raw_len.ptr,
        raw_status.ptr,
        raw_rc.ptr,
    );
    defer {
        for (raw_data) |ptr| {
            if (ptr) |p| zap_curl_free(p);
        }
    }
    if (rc != 0) return error.CurlFailed;

    var built: usize = 0;
    errdefer {
        for (out[0..built]) |r| allocator.free(r.body);
    }
    for (0..urls.len) |i| {
        const body = if (raw_data[i]) |p|
            try allocator.dupe(u8, p[0..raw_len[i]])
        else
            try allocator.alloc(u8, 0);
        out[i] = .{
            .status = @intCast(raw_status[i]),
            .ok = raw_rc[i] == 0 and raw_status[i] >= 200 and raw_status[i] < 300,
            .body = body,
        };
        built += 1;
    }
    return out;
}

test "http.Options default user agent is custom for AUR" {
    const opts: Options = .{};
    try std.testing.expectEqualStrings("zap/0.1.0", opts.user_agent);
}
