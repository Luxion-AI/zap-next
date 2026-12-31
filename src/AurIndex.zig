//! Memory-mapped binary AUR package index built from packages-meta-ext-v1.json.gz.
//! Provides O(1) exact lookup and millisecond offline substring search without RPC round-trips.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const posix = std.posix;
const c = @import("c");
const http = @import("http.zig");

const AurIndex = @This();

pub const dump_url = "https://aur.archlinux.org/packages-meta-ext-v1.json.gz";
const index_filename = "aur.idx";
const stamp_filename = "aur.idx.stamp";
const magic = "ZAPIDX01";
const format_version: u32 = 1;
const empty_slot: u32 = std.math.maxInt(u32);

pub const Slice = extern struct {
    off: u32,
    len: u32,
};

pub const ListSlice = extern struct {
    off: u32,
    count: u32,
};

pub const Header = extern struct {
    magic_bytes: [8]u8,
    version: u32,
    pkg_count: u32,
    hash_cap: u32,
    list_count: u32,
    strings_len: u32,
    reserved0: u32,
    generated_unix: i64,
    records_off: u64,
    hash_off: u64,
    lists_off: u64,
    strings_off: u64,
    total_len: u64,
};

pub const Record = extern struct {
    id: u32,
    pkgbase_id: u32,
    num_votes: u32,
    popularity: f32,
    first_submitted: i64,
    last_modified: i64,
    out_of_date: i64, // -1 when not flagged
    name: Slice,
    pkgbase: Slice,
    version: Slice,
    desc: Slice,
    url: Slice,
    maintainer: Slice,
    url_path: Slice,
    name_lower: Slice,
    desc_lower: Slice,
    depends: ListSlice,
    make_depends: ListSlice,
    check_depends: ListSlice,
    opt_depends: ListSlice,
    provides: ListSlice,
    conflicts: ListSlice,
    replaces: ListSlice,
    license: ListSlice,
};

pub const HashEntry = extern struct {
    hash: u64,
    rec_idx: u32,
    reserved: u32,
};

pub const PackageView = struct {
    index: *const AurIndex,
    rec: *const Record,

    pub fn name(self: PackageView) []const u8 {
        return self.index.getStr(self.rec.name);
    }
    pub fn pkgbase(self: PackageView) []const u8 {
        return self.index.getStr(self.rec.pkgbase);
    }
    pub fn version(self: PackageView) []const u8 {
        return self.index.getStr(self.rec.version);
    }
    pub fn description(self: PackageView) []const u8 {
        return self.index.getStr(self.rec.desc);
    }
    pub fn url(self: PackageView) []const u8 {
        return self.index.getStr(self.rec.url);
    }
    pub fn maintainer(self: PackageView) []const u8 {
        return self.index.getStr(self.rec.maintainer);
    }
    pub fn urlPath(self: PackageView) []const u8 {
        return self.index.getStr(self.rec.url_path);
    }
    pub fn listSlice(self: PackageView, ls: ListSlice, idx: usize) []const u8 {
        const pos = std.math.add(usize, ls.off, idx) catch return "";
        if (pos >= self.index.lists.len) return "";
        return self.index.getStr(self.index.lists[pos]);
    }
};

pub const SearchHit = struct {
    pkg: PackageView,
    score: u32,
};

pub const SortMode = enum {
    relevance,
    votes,
    pop,
    name,
    recent,

    pub fn parse(raw: []const u8) ?SortMode {
        if (std.ascii.eqlIgnoreCase(raw, "relevance") or std.ascii.eqlIgnoreCase(raw, "rel")) return .relevance;
        if (std.ascii.eqlIgnoreCase(raw, "votes") or std.ascii.eqlIgnoreCase(raw, "vote")) return .votes;
        if (std.ascii.eqlIgnoreCase(raw, "pop") or std.ascii.eqlIgnoreCase(raw, "popularity")) return .pop;
        if (std.ascii.eqlIgnoreCase(raw, "name") or std.ascii.eqlIgnoreCase(raw, "alpha")) return .name;
        if (std.ascii.eqlIgnoreCase(raw, "recent") or std.ascii.eqlIgnoreCase(raw, "updated") or std.ascii.eqlIgnoreCase(raw, "date")) return .recent;
        return null;
    }
};

pub const SyncStatus = enum {
    fresh,
    not_modified,
    updated,
};

pub const Stamp = struct {
    checked_unix: i64 = 0,
    etag: []const u8 = "",
    last_modified: []const u8 = "",

    pub fn deinit(self: *Stamp, allocator: Allocator) void {
        if (self.etag.len > 0) allocator.free(self.etag);
        if (self.last_modified.len > 0) allocator.free(self.last_modified);
        self.* = undefined;
    }
};

mapping: []align(std.heap.page_size_min) const u8,
header: *const Header,
records: []const Record,
hash_table: []const HashEntry,
lists: []const Slice,
strings: []const u8,

pub const OpenError = Allocator.Error || error{
    IndexMissing,
    InvalidIndex,
    MmapFailed,
};

pub fn open(io: Io, allocator: Allocator, cache_dir: []const u8) OpenError!AurIndex {
    const path = try Dir.path.join(allocator, &.{ cache_dir, index_filename });
    defer allocator.free(path);
    var file = Dir.openFileAbsolute(io, path, .{}) catch return error.IndexMissing;
    defer file.close(io);
    const stat = file.stat(io) catch return error.InvalidIndex;
    const size: usize = std.math.cast(usize, stat.size) orelse return error.InvalidIndex;
    if (size < @sizeOf(Header)) return error.InvalidIndex;

    const mapped = posix.mmap(
        null,
        size,
        .{ .READ = true },
        .{ .TYPE = .PRIVATE },
        file.handle,
        0,
    ) catch return error.MmapFailed;
    errdefer posix.munmap(mapped);

    return initFromMapped(mapped);
}

fn initFromMapped(mapped: []align(std.heap.page_size_min) const u8) OpenError!AurIndex {
    if (mapped.len < @sizeOf(Header)) return error.InvalidIndex;
    const header: *const Header = @ptrCast(@alignCast(mapped.ptr));
    if (!mem.eql(u8, &header.magic_bytes, magic)) return error.InvalidIndex;
    if (header.version != format_version) return error.InvalidIndex;
    if (header.total_len != mapped.len) return error.InvalidIndex;
    if (header.hash_cap == 0 or (header.hash_cap & (header.hash_cap - 1)) != 0) {
        return error.InvalidIndex;
    }

    const rec_bytes = std.math.mul(u64, @as(u64, header.pkg_count), @sizeOf(Record)) catch return error.InvalidIndex;
    const hash_bytes = std.math.mul(u64, @as(u64, header.hash_cap), @sizeOf(HashEntry)) catch return error.InvalidIndex;
    const list_bytes = std.math.mul(u64, @as(u64, header.list_count), @sizeOf(Slice)) catch return error.InvalidIndex;
    if (header.records_off % @alignOf(Record) != 0 or
        header.hash_off % @alignOf(HashEntry) != 0 or
        header.lists_off % @alignOf(Slice) != 0) return error.InvalidIndex;
    const rec_end = std.math.add(u64, header.records_off, rec_bytes) catch return error.InvalidIndex;
    const hash_end = std.math.add(u64, header.hash_off, hash_bytes) catch return error.InvalidIndex;
    const list_end = std.math.add(u64, header.lists_off, list_bytes) catch return error.InvalidIndex;
    const str_end = std.math.add(u64, header.strings_off, header.strings_len) catch return error.InvalidIndex;
    if (rec_end > mapped.len or hash_end > mapped.len or list_end > mapped.len or str_end > mapped.len) {
        return error.InvalidIndex;
    }

    const rec_ptr: [*]const Record = @ptrCast(@alignCast(mapped.ptr + header.records_off));
    const hash_ptr: [*]const HashEntry = @ptrCast(@alignCast(mapped.ptr + header.hash_off));
    const list_ptr: [*]const Slice = @ptrCast(@alignCast(mapped.ptr + header.lists_off));

    return .{
        .mapping = mapped,
        .header = header,
        .records = rec_ptr[0..header.pkg_count],
        .hash_table = hash_ptr[0..header.hash_cap],
        .lists = list_ptr[0..header.list_count],
        .strings = mapped[header.strings_off .. header.strings_off + header.strings_len],
    };
}

pub fn deinit(self: *AurIndex) void {
    posix.munmap(self.mapping);
    self.* = undefined;
}

pub fn getStr(self: *const AurIndex, s: Slice) []const u8 {
    if (s.len == 0) return "";
    const end = std.math.add(usize, s.off, s.len) catch return "";
    if (end > self.strings.len) return "";
    return self.strings[s.off..end];
}

pub fn get(self: *const AurIndex, pkg_name: []const u8) ?PackageView {
    const h = hashName(pkg_name);
    const mask = self.header.hash_cap - 1;
    var slot: usize = @intCast(h & mask);
    var probes: usize = 0;
    while (probes < self.header.hash_cap) : (probes += 1) {
        const entry = self.hash_table[slot];
        if (entry.rec_idx == empty_slot) return null;
        if (entry.rec_idx >= self.records.len) return null;
        if (entry.hash == h) {
            const rec = &self.records[entry.rec_idx];
            if (mem.eql(u8, self.getStr(rec.name), pkg_name)) {
                return .{ .index = self, .rec = rec };
            }
        }
        slot = (slot + 1) & mask;
    }
    return null;
}

pub fn search(
    self: *const AurIndex,
    allocator: Allocator,
    query: []const u8,
    limit: usize,
) Allocator.Error![]SearchHit {
    var tok_list: std.ArrayList([]const u8) = .empty;
    defer tok_list.deinit(allocator);
    var it = mem.tokenizeAny(u8, query, " \t");
    while (it.next()) |t| try tok_list.append(allocator, t);
    return self.searchTokens(allocator, tok_list.items, limit);
}

pub fn searchTokens(
    self: *const AurIndex,
    allocator: Allocator,
    tokens: []const []const u8,
    limit: usize,
) Allocator.Error![]SearchHit {
    return self.searchTokensSorted(allocator, tokens, limit, .relevance);
}

pub fn searchTokensSorted(
    self: *const AurIndex,
    allocator: Allocator,
    tokens: []const []const u8,
    limit: usize,
    sort_mode: SortMode,
) Allocator.Error![]SearchHit {
    if (tokens.len == 0) return try allocator.alloc(SearchHit, 0);

    var lowered = try allocator.alloc([]u8, tokens.len);
    var built: usize = 0;
    defer {
        for (lowered[0..built]) |s| allocator.free(s);
        allocator.free(lowered);
    }
    for (tokens, 0..) |tok, idx| {
        const l = try allocator.alloc(u8, tok.len);
        for (tok, 0..) |ch, j| l[j] = std.ascii.toLower(ch);
        lowered[idx] = l;
        built += 1;
    }

    const first_tok = lowered[0];
    var hits: std.ArrayList(SearchHit) = .empty;
    defer hits.deinit(allocator);

    records: for (self.records) |*rec| {
        const n_low = self.getStr(rec.name_lower);
        var d_low_cached: ?[]const u8 = null;
        var all_in_name = true;

        for (lowered) |tok| {
            if (containsFast(n_low, tok)) continue;
            all_in_name = false;
            const d_low = d_low_cached orelse blk: {
                const s = self.getStr(rec.desc_lower);
                d_low_cached = s;
                break :blk s;
            };
            if (!containsFast(d_low, tok)) continue :records;
        }

        const score: u32 = if (tokens.len == 1 and mem.eql(u8, n_low, first_tok))
            1000
        else if (all_in_name and mem.startsWith(u8, n_low, first_tok))
            500
        else if (all_in_name)
            200
        else
            50;

        try hits.append(allocator, .{
            .pkg = .{ .index = self, .rec = rec },
            .score = score,
        });
    }

    switch (sort_mode) {
        .relevance => std.mem.sort(SearchHit, hits.items, {}, struct {
            fn lessThan(_: void, a: SearchHit, b: SearchHit) bool {
                if (a.score != b.score) return a.score > b.score;
                if (a.pkg.rec.popularity != b.pkg.rec.popularity) {
                    return a.pkg.rec.popularity > b.pkg.rec.popularity;
                }
                if (a.pkg.rec.num_votes != b.pkg.rec.num_votes) {
                    return a.pkg.rec.num_votes > b.pkg.rec.num_votes;
                }
                return mem.lessThan(u8, a.pkg.name(), b.pkg.name());
            }
        }.lessThan),
        .votes => std.mem.sort(SearchHit, hits.items, {}, struct {
            fn lessThan(_: void, a: SearchHit, b: SearchHit) bool {
                if (a.pkg.rec.num_votes != b.pkg.rec.num_votes) {
                    return a.pkg.rec.num_votes > b.pkg.rec.num_votes;
                }
                return mem.lessThan(u8, a.pkg.name(), b.pkg.name());
            }
        }.lessThan),
        .pop => std.mem.sort(SearchHit, hits.items, {}, struct {
            fn lessThan(_: void, a: SearchHit, b: SearchHit) bool {
                if (a.pkg.rec.popularity != b.pkg.rec.popularity) {
                    return a.pkg.rec.popularity > b.pkg.rec.popularity;
                }
                return mem.lessThan(u8, a.pkg.name(), b.pkg.name());
            }
        }.lessThan),
        .name => std.mem.sort(SearchHit, hits.items, {}, struct {
            fn lessThan(_: void, a: SearchHit, b: SearchHit) bool {
                return mem.lessThan(u8, a.pkg.name(), b.pkg.name());
            }
        }.lessThan),
        .recent => std.mem.sort(SearchHit, hits.items, {}, struct {
            fn lessThan(_: void, a: SearchHit, b: SearchHit) bool {
                if (a.pkg.rec.last_modified != b.pkg.rec.last_modified) {
                    return a.pkg.rec.last_modified > b.pkg.rec.last_modified;
                }
                return mem.lessThan(u8, a.pkg.name(), b.pkg.name());
            }
        }.lessThan),
    }

    if (limit > 0 and hits.items.len > limit) {
        hits.shrinkRetainingCapacity(limit);
    }
    return try hits.toOwnedSlice(allocator);
}

inline fn containsFast(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    if (needle.len == 0) return true;
    const first = needle[0];
    if (haystack.len - needle.len >= 32) {
        const V = @Vector(32, u8);
        const needle_v: V = @splat(first);
        var i: usize = 0;
        const limit = haystack.len - needle.len + 1;
        while (i + 32 <= limit) : (i += 32) {
            const chunk: V = haystack[i..][0..32].*;
            const eq = chunk == needle_v;
            var mask: u32 = @bitCast(eq);
            while (mask != 0) {
                const bit = @ctz(mask);
                if (mem.eql(u8, haystack[i + bit ..][0..needle.len], needle)) return true;
                mask &= mask - 1;
            }
        }
        return mem.indexOf(u8, haystack[i..], needle) != null;
    }
    return mem.indexOf(u8, haystack, needle) != null;
}

pub fn hashName(name: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (name) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

pub fn nowUnix() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @intCast(ts.sec);
}

pub fn loadStamp(io: Io, allocator: Allocator, cache_dir: []const u8) Stamp {
    const path = Dir.path.join(allocator, &.{ cache_dir, stamp_filename }) catch return .{};
    defer allocator.free(path);
    const data = Dir.cwd().readFileAlloc(io, path, allocator, .limited(4096)) catch return .{};
    defer allocator.free(data);

    var stamp: Stamp = .{};
    var lines = mem.splitScalar(u8, data, '\n');
    if (lines.next()) |line| {
        stamp.checked_unix = std.fmt.parseInt(i64, mem.trim(u8, line, " \r\t"), 10) catch 0;
    }
    if (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \r\t");
        if (trimmed.len > 0) stamp.etag = allocator.dupe(u8, trimmed) catch "";
    }
    if (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \r\t");
        if (trimmed.len > 0) stamp.last_modified = allocator.dupe(u8, trimmed) catch "";
    }
    return stamp;
}

fn saveStamp(
    io: Io,
    allocator: Allocator,
    cache_dir: []const u8,
    checked_unix: i64,
    etag: []const u8,
    last_modified: []const u8,
) !void {
    const path = try Dir.path.join(allocator, &.{ cache_dir, stamp_filename });
    defer allocator.free(path);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ path, std.c.getpid() });
    defer allocator.free(tmp_path);
    defer Dir.deleteFileAbsolute(io, tmp_path) catch {};
    const content = try std.fmt.allocPrint(
        allocator,
        "{d}\n{s}\n{s}\n",
        .{ checked_unix, etag, last_modified },
    );
    defer allocator.free(content);
    var file = try Dir.createFileAbsolute(io, tmp_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content);
    try Dir.renameAbsolute(tmp_path, path, io);
}

pub fn sync(
    allocator: Allocator,
    io: Io,
    cache_dir: []const u8,
    force: bool,
    ttl_secs: i64,
) !SyncStatus {
    try Dir.cwd().createDirPath(io, cache_dir);
    const lock_path = try Dir.path.join(allocator, &.{ cache_dir, "aur.idx.lock" });
    defer allocator.free(lock_path);
    var lock_file = try Dir.createFileAbsolute(io, lock_path, .{});
    defer lock_file.close(io);
    if (c.flock(lock_file.handle, c.LOCK_EX) != 0) return error.LockFailed;
    return syncAssumingLocked(allocator, io, cache_dir, force, ttl_secs);
}

pub fn syncAssumingLocked(
    allocator: Allocator,
    io: Io,
    cache_dir: []const u8,
    force: bool,
    ttl_secs: i64,
) !SyncStatus {
    try Dir.cwd().createDirPath(io, cache_dir);
    const idx_path = try Dir.path.join(allocator, &.{ cache_dir, index_filename });
    defer allocator.free(idx_path);
    const has_index = blk: {
        Dir.accessAbsolute(io, idx_path, .{}) catch break :blk false;
        break :blk true;
    };

    var stamp = loadStamp(io, allocator, cache_dir);
    defer stamp.deinit(allocator);
    const now = nowUnix();
    if (!force and has_index and stamp.checked_unix > 0 and now - stamp.checked_unix < ttl_secs) {
        return .fresh;
    }

    const gz_name = try std.fmt.allocPrint(allocator, "packages-meta-ext-v1.json.gz.tmp.{d}", .{std.c.getpid()});
    defer allocator.free(gz_name);
    const gz_tmp = try Dir.path.join(allocator, &.{ cache_dir, gz_name });
    defer allocator.free(gz_tmp);
    defer Dir.deleteFileAbsolute(io, gz_tmp) catch {};

    var meta = try http.downloadFile(allocator, dump_url, gz_tmp, .{
        .if_none_match = if (has_index and stamp.etag.len > 0) stamp.etag else null,
        .if_modified_since = if (has_index and stamp.last_modified.len > 0) stamp.last_modified else null,
        .timeout_secs = 120,
        .show_progress = false,
    });
    defer meta.deinit(allocator);

    if (meta.status == 304 and has_index) {
        try saveStamp(
            io,
            allocator,
            cache_dir,
            now,
            if (meta.etag.len > 0) meta.etag else stamp.etag,
            if (meta.last_modified.len > 0) meta.last_modified else stamp.last_modified,
        );
        return .not_modified;
    }
    if (meta.status < 200 or meta.status >= 300) {
        return error.HttpErrorStatus;
    }

    const json_bytes = try decompressGzipFile(allocator, gz_tmp);
    defer allocator.free(json_bytes);

    const idx_tmp = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ idx_path, std.c.getpid() });
    defer allocator.free(idx_tmp);
    defer Dir.deleteFileAbsolute(io, idx_tmp) catch {};
    const built = try buildFromJson(allocator, json_bytes, now);
    defer allocator.free(built);

    {
        var out_file = try Dir.createFileAbsolute(io, idx_tmp, .{});
        defer out_file.close(io);
        try out_file.writeStreamingAll(io, built);
    }
    try Dir.renameAbsolute(idx_tmp, idx_path, io);
    try saveStamp(io, allocator, cache_dir, now, meta.etag, meta.last_modified);
    return .updated;
}

const max_aur_json_bytes: usize = 512 * 1024 * 1024;

fn decompressGzipFile(allocator: Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const gz = c.gzopen(path_z.ptr, "rb") orelse return error.GzipOpenFailed;
    defer _ = c.gzclose(gz);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [128 * 1024]u8 = undefined;
    while (true) {
        const n = c.gzread(gz, &chunk, chunk.len);
        if (n < 0) return error.GzipReadFailed;
        if (n == 0) break;
        const got: usize = @intCast(n);
        if (got > max_aur_json_bytes or out.items.len > max_aur_json_bytes - got) {
            return error.IndexTooLarge;
        }
        try out.appendSlice(allocator, chunk[0..got]);
    }
    return try out.toOwnedSlice(allocator);
}

const Builder = struct {
    allocator: Allocator,
    records: std.ArrayList(Record) = .empty,
    lists: std.ArrayList(Slice) = .empty,
    strings: std.ArrayList(u8) = .empty,

    fn deinit(self: *Builder) void {
        self.records.deinit(self.allocator);
        self.lists.deinit(self.allocator);
        self.strings.deinit(self.allocator);
    }

    fn addStr(self: *Builder, s: []const u8) !Slice {
        if (s.len == 0) return .{ .off = 0, .len = 0 };
        const off: u32 = std.math.cast(u32, self.strings.items.len) orelse return error.IndexTooLarge;
        const len: u32 = std.math.cast(u32, s.len) orelse return error.IndexTooLarge;
        try self.strings.appendSlice(self.allocator, s);
        return .{ .off = off, .len = len };
    }

    fn addStrLower(self: *Builder, s: []const u8) !Slice {
        if (s.len == 0) return .{ .off = 0, .len = 0 };
        const off: u32 = std.math.cast(u32, self.strings.items.len) orelse return error.IndexTooLarge;
        const len: u32 = std.math.cast(u32, s.len) orelse return error.IndexTooLarge;
        try self.strings.ensureUnusedCapacity(self.allocator, s.len);
        for (s) |ch| self.strings.appendAssumeCapacity(std.ascii.toLower(ch));
        return .{ .off = off, .len = len };
    }

    fn addList(self: *Builder, items: []const []const u8) !ListSlice {
        if (items.len == 0) return .{ .off = 0, .count = 0 };
        const off: u32 = std.math.cast(u32, self.lists.items.len) orelse return error.IndexTooLarge;
        const count: u32 = std.math.cast(u32, items.len) orelse return error.IndexTooLarge;
        try self.lists.ensureUnusedCapacity(self.allocator, items.len);
        for (items) |item| {
            const sl = try self.addStr(item);
            self.lists.appendAssumeCapacity(sl);
        }
        return .{ .off = off, .count = count };
    }
};

fn alignUp(val: u64, alignment: u64) u64 {
    return (val + alignment - 1) & ~(alignment - 1);
}

fn nextPow2(n: usize) u32 {
    var v: usize = 8;
    while (v < n) v <<= 1;
    return @intCast(v);
}

pub fn buildFromJson(allocator: Allocator, json_bytes: []const u8, generated_unix: i64) ![]u8 {
    var builder: Builder = .{ .allocator = allocator };
    defer builder.deinit();

    // Pre-size modestly to avoid early realloc churn on the full AUR dump.
    if (json_bytes.len > 1024 * 1024) {
        try builder.records.ensureTotalCapacity(allocator, 100_000);
        try builder.strings.ensureTotalCapacity(allocator, json_bytes.len / 2);
    }

    var scanner: std.json.Scanner = .initCompleteInput(allocator, json_bytes);
    defer scanner.deinit();

    const first = try scanner.next();
    if (first != .array_begin) return error.InvalidAurDump;

    var tmp_list: std.ArrayList([]const u8) = .empty;
    defer tmp_list.deinit(allocator);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);

    // Arena reused per record for unescaped JSON strings so we never leak or accumulate.
    var rec_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer rec_arena_state.deinit();

    while (true) {
        const tok = try scanner.next();
        if (tok == .array_end) break;
        if (tok != .object_begin) return error.InvalidAurDump;

        _ = rec_arena_state.reset(.retain_capacity);
        const ra = rec_arena_state.allocator();

        var rec: Record = .{
            .id = 0,
            .pkgbase_id = 0,
            .num_votes = 0,
            .popularity = 0,
            .first_submitted = 0,
            .last_modified = 0,
            .out_of_date = -1,
            .name = .{ .off = 0, .len = 0 },
            .pkgbase = .{ .off = 0, .len = 0 },
            .version = .{ .off = 0, .len = 0 },
            .desc = .{ .off = 0, .len = 0 },
            .url = .{ .off = 0, .len = 0 },
            .maintainer = .{ .off = 0, .len = 0 },
            .url_path = .{ .off = 0, .len = 0 },
            .name_lower = .{ .off = 0, .len = 0 },
            .desc_lower = .{ .off = 0, .len = 0 },
            .depends = .{ .off = 0, .count = 0 },
            .make_depends = .{ .off = 0, .count = 0 },
            .check_depends = .{ .off = 0, .count = 0 },
            .opt_depends = .{ .off = 0, .count = 0 },
            .provides = .{ .off = 0, .count = 0 },
            .conflicts = .{ .off = 0, .count = 0 },
            .replaces = .{ .off = 0, .count = 0 },
            .license = .{ .off = 0, .count = 0 },
        };

        while (true) {
            const key_tok = try scanner.nextAlloc(ra, .alloc_if_needed);
            const key = switch (key_tok) {
                .object_end => break,
                .string, .allocated_string => |s| s,
                else => return error.InvalidAurDump,
            };

            if (mem.eql(u8, key, "ID")) {
                rec.id = try readU32(&scanner);
            } else if (mem.eql(u8, key, "PackageBaseID")) {
                rec.pkgbase_id = try readU32(&scanner);
            } else if (mem.eql(u8, key, "NumVotes")) {
                rec.num_votes = try readU32(&scanner);
            } else if (mem.eql(u8, key, "Popularity")) {
                rec.popularity = try readF32(&scanner);
            } else if (mem.eql(u8, key, "FirstSubmitted")) {
                rec.first_submitted = try readI64(&scanner, 0);
            } else if (mem.eql(u8, key, "LastModified")) {
                rec.last_modified = try readI64(&scanner, 0);
            } else if (mem.eql(u8, key, "OutOfDate")) {
                rec.out_of_date = try readI64(&scanner, -1);
            } else if (mem.eql(u8, key, "Name")) {
                const s = try readOptString(&scanner, ra);
                rec.name = try builder.addStr(s);
                rec.name_lower = try builder.addStrLower(s);
            } else if (mem.eql(u8, key, "PackageBase")) {
                rec.pkgbase = try builder.addStr(try readOptString(&scanner, ra));
            } else if (mem.eql(u8, key, "Version")) {
                rec.version = try builder.addStr(try readOptString(&scanner, ra));
            } else if (mem.eql(u8, key, "Description")) {
                const s = try readOptString(&scanner, ra);
                rec.desc = try builder.addStr(s);
                rec.desc_lower = try builder.addStrLower(s);
            } else if (mem.eql(u8, key, "URL")) {
                rec.url = try builder.addStr(try readOptString(&scanner, ra));
            } else if (mem.eql(u8, key, "Maintainer")) {
                rec.maintainer = try builder.addStr(try readOptString(&scanner, ra));
            } else if (mem.eql(u8, key, "URLPath")) {
                rec.url_path = try builder.addStr(try readOptString(&scanner, ra));
            } else if (mem.eql(u8, key, "Depends")) {
                rec.depends = try readStringList(&scanner, ra, &builder, &tmp_list);
            } else if (mem.eql(u8, key, "MakeDepends")) {
                rec.make_depends = try readStringList(&scanner, ra, &builder, &tmp_list);
            } else if (mem.eql(u8, key, "CheckDepends")) {
                rec.check_depends = try readStringList(&scanner, ra, &builder, &tmp_list);
            } else if (mem.eql(u8, key, "OptDepends")) {
                rec.opt_depends = try readStringList(&scanner, ra, &builder, &tmp_list);
            } else if (mem.eql(u8, key, "Provides")) {
                rec.provides = try readStringList(&scanner, ra, &builder, &tmp_list);
            } else if (mem.eql(u8, key, "Conflicts")) {
                rec.conflicts = try readStringList(&scanner, ra, &builder, &tmp_list);
            } else if (mem.eql(u8, key, "Replaces")) {
                rec.replaces = try readStringList(&scanner, ra, &builder, &tmp_list);
            } else if (mem.eql(u8, key, "License")) {
                rec.license = try readStringList(&scanner, ra, &builder, &tmp_list);
            } else {
                try scanner.skipValue();
            }
        }
        if (rec.name.len > 0) {
            try builder.records.append(allocator, rec);
        }
    }

    const pkg_count: u32 = std.math.cast(u32, builder.records.items.len) orelse return error.IndexTooLarge;
    const hash_cap: u32 = nextPow2(builder.records.items.len * 2 + 1);
    const list_count: u32 = std.math.cast(u32, builder.lists.items.len) orelse return error.IndexTooLarge;
    const strings_len: u32 = std.math.cast(u32, builder.strings.items.len) orelse return error.IndexTooLarge;

    const records_off = alignUp(@sizeOf(Header), @alignOf(Record));
    const hash_off = alignUp(records_off + @as(u64, pkg_count) * @sizeOf(Record), @alignOf(HashEntry));
    const lists_off = alignUp(hash_off + @as(u64, hash_cap) * @sizeOf(HashEntry), @alignOf(Slice));
    const strings_off = lists_off + @as(u64, list_count) * @sizeOf(Slice);
    const total_len = strings_off + strings_len;

    const buf = try allocator.alloc(u8, @intCast(total_len));
    @memset(buf, 0);

    const header: *Header = @ptrCast(@alignCast(buf.ptr));
    header.* = .{
        .magic_bytes = magic.*,
        .version = format_version,
        .pkg_count = pkg_count,
        .hash_cap = hash_cap,
        .list_count = list_count,
        .strings_len = strings_len,
        .reserved0 = 0,
        .generated_unix = generated_unix,
        .records_off = records_off,
        .hash_off = hash_off,
        .lists_off = lists_off,
        .strings_off = strings_off,
        .total_len = total_len,
    };

    if (pkg_count > 0) {
        const dst_recs: [*]Record = @ptrCast(@alignCast(buf.ptr + records_off));
        @memcpy(dst_recs[0..pkg_count], builder.records.items);
    }
    if (list_count > 0) {
        const dst_lists: [*]Slice = @ptrCast(@alignCast(buf.ptr + lists_off));
        @memcpy(dst_lists[0..list_count], builder.lists.items);
    }
    if (strings_len > 0) {
        @memcpy(buf[strings_off .. strings_off + strings_len], builder.strings.items);
    }

    const hash_entries: [*]HashEntry = @ptrCast(@alignCast(buf.ptr + hash_off));
    for (0..hash_cap) |i| {
        hash_entries[i] = .{ .hash = 0, .rec_idx = empty_slot, .reserved = 0 };
    }
    const mask = hash_cap - 1;
    const strs = buf[strings_off .. strings_off + strings_len];
    for (builder.records.items, 0..) |rec, idx| {
        const name = strs[rec.name.off .. rec.name.off + rec.name.len];
        const h = hashName(name);
        var slot: usize = @intCast(h & mask);
        while (hash_entries[slot].rec_idx != empty_slot) {
            slot = (slot + 1) & mask;
        }
        hash_entries[slot] = .{ .hash = h, .rec_idx = @intCast(idx), .reserved = 0 };
    }

    return buf;
}

fn readU32(scanner: *std.json.Scanner) !u32 {
    return switch (try scanner.next()) {
        .number => |n| std.fmt.parseInt(u32, n, 10) catch 0,
        .null => 0,
        else => error.InvalidAurDump,
    };
}

fn readI64(scanner: *std.json.Scanner, null_val: i64) !i64 {
    return switch (try scanner.next()) {
        .number => |n| std.fmt.parseInt(i64, n, 10) catch null_val,
        .null => null_val,
        else => error.InvalidAurDump,
    };
}

fn readF32(scanner: *std.json.Scanner) !f32 {
    return switch (try scanner.next()) {
        .number => |n| std.fmt.parseFloat(f32, n) catch 0,
        .null => 0,
        else => error.InvalidAurDump,
    };
}

fn readOptString(scanner: *std.json.Scanner, ra: Allocator) ![]const u8 {
    return switch (try scanner.nextAlloc(ra, .alloc_if_needed)) {
        .string, .allocated_string => |s| s,
        .null => "",
        else => error.InvalidAurDump,
    };
}

fn readStringList(
    scanner: *std.json.Scanner,
    ra: Allocator,
    builder: *Builder,
    tmp_list: *std.ArrayList([]const u8),
) !ListSlice {
    tmp_list.clearRetainingCapacity();
    const start = try scanner.next();
    if (start == .null) return .{ .off = 0, .count = 0 };
    if (start != .array_begin) return error.InvalidAurDump;
    while (true) {
        const tok = try scanner.nextAlloc(ra, .alloc_if_needed);
        switch (tok) {
            .array_end => break,
            .string, .allocated_string => |s| try tmp_list.append(builder.allocator, s),
            else => return error.InvalidAurDump,
        }
    }
    return try builder.addList(tmp_list.items);
}

test "AurIndex builds, reloads via mmap, looks up O(1) and searches case-insensitively" {
    const testing = std.testing;
    const fixture =
        \\[
        \\  {
        \\    "ID": 1, "Name": "yay", "PackageBaseID": 10, "PackageBase": "yay",
        \\    "Version": "12.5.0-1", "Description": "Yet another yogurt AUR helper",
        \\    "URL": "https://github.com/Jguer/yay", "NumVotes": 2500, "Popularity": 15.2,
        \\    "OutOfDate": null, "Maintainer": "jguer", "FirstSubmitted": 100, "LastModified": 200,
        \\    "URLPath": "/cgit/aur.git/snapshot/yay.tar.gz",
        \\    "Depends": ["pacman>=6.1", "git"], "MakeDepends": ["go>=1.21"],
        \\    "Provides": ["aur-helper"]
        \\  },
        \\  {
        \\    "ID": 2, "Name": "paru-bin", "PackageBaseID": 20, "PackageBase": "paru-bin",
        \\    "Version": "2.2.1-1", "Description": "Feature packed AUR helper (binary)",
        \\    "URL": "https://github.com/Morganamilo/paru", "NumVotes": 1200, "Popularity": 20.5,
        \\    "OutOfDate": null, "Maintainer": "morganamilo", "FirstSubmitted": 100, "LastModified": 300,
        \\    "URLPath": "/cgit/aur.git/snapshot/paru-bin.tar.gz"
        \\  }
        \\]
    ;

    const bytes = try buildFromJson(testing.allocator, fixture, 12345);
    defer testing.allocator.free(bytes);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = index_filename, .data = bytes });
    var path_buf: [Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)];

    var idx = try AurIndex.open(testing.io, testing.allocator, dir_path);
    defer idx.deinit();

    const yay = idx.get("yay").?;
    try testing.expectEqualStrings("12.5.0-1", yay.version());
    try testing.expectEqual(@as(u32, 2500), yay.rec.num_votes);
    try testing.expectEqual(@as(u32, 2), yay.rec.depends.count);
    try testing.expectEqualStrings("pacman>=6.1", yay.listSlice(yay.rec.depends, 0));
    try testing.expect(idx.get("does-not-exist") == null);

    const hits = try idx.search(testing.allocator, "HELPER", 10);
    defer testing.allocator.free(hits);
    try testing.expectEqual(@as(usize, 2), hits.len);
    // Both match desc (score 50); paru-bin has higher popularity (20.5 > 15.2).
    try testing.expectEqualStrings("paru-bin", hits[0].pkg.name());
    try testing.expectEqualStrings("yay", hits[1].pkg.name());

    // Multi-word AND search: "feature binary" matches only paru-bin (non-adjacent words!).
    const mw = try idx.search(testing.allocator, "feature binary", 10);
    defer testing.allocator.free(mw);
    try testing.expectEqual(@as(usize, 1), mw.len);
    try testing.expectEqualStrings("paru-bin", mw[0].pkg.name());
}
