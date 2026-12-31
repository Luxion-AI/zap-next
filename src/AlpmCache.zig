//! Coherent stat-fingerprinted binary mmap cache over libalpm sync & local databases.
//! Eliminates the ~170 ms sync `.db` tarball gunzip cost on `-Ss`, `-Si`, `-Sp`, `-Qu`, `-Qua`
//! while automatically invalidating the instant any pacman/paru/yay/zap transaction occurs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const posix = std.posix;
const alpm = @import("c");
const Alpm = @import("Alpm.zig");

const AlpmCache = @This();

const cache_filename = "alpm.idx";
const magic = "ZAPALPM1";
const format_version: u32 = 1;
const empty_slot: u32 = std.math.maxInt(u32);

pub const Slice = extern struct {
    off: u32,
    len: u32,
};

pub const Header = extern struct {
    magic_bytes: [8]u8,
    version: u32,
    sync_count: u32,
    local_count: u32,
    sync_hash_cap: u32,
    local_hash_cap: u32,
    strings_len: u32,
    fingerprint: u64,
    sync_off: u64,
    local_off: u64,
    sync_hash_off: u64,
    local_hash_off: u64,
    strings_off: u64,
    total_len: u64,
};

pub const SyncRecord = extern struct {
    repo: Slice,
    name: Slice,
    name_lower: Slice,
    version: Slice,
    desc: Slice,
    desc_lower: Slice,
    installed_version: Slice,
};

pub const flag_foreign: u32 = 1 << 0;
pub const flag_explicit: u32 = 1 << 1;

pub const LocalRecord = extern struct {
    name: Slice,
    version: Slice,
    sync_new_version: Slice,
    flags: u32,
    reserved: u32,
};

pub const HashEntry = extern struct {
    hash: u64,
    rec_idx: u32,
    reserved: u32,
};

pub const SyncView = struct {
    cache: *const AlpmCache,
    rec: *const SyncRecord,

    pub fn repo(self: SyncView) []const u8 {
        return self.cache.getStr(self.rec.repo);
    }
    pub fn name(self: SyncView) []const u8 {
        return self.cache.getStr(self.rec.name);
    }
    pub fn version(self: SyncView) []const u8 {
        return self.cache.getStr(self.rec.version);
    }
    pub fn description(self: SyncView) []const u8 {
        return self.cache.getStr(self.rec.desc);
    }
    pub fn installedVersion(self: SyncView) ?[]const u8 {
        if (self.rec.installed_version.len == 0) return null;
        return self.cache.getStr(self.rec.installed_version);
    }
};

pub const LocalView = struct {
    cache: *const AlpmCache,
    rec: *const LocalRecord,

    pub fn name(self: LocalView) []const u8 {
        return self.cache.getStr(self.rec.name);
    }
    pub fn version(self: LocalView) []const u8 {
        return self.cache.getStr(self.rec.version);
    }
    pub fn syncNewVersion(self: LocalView) ?[]const u8 {
        if (self.rec.sync_new_version.len == 0) return null;
        return self.cache.getStr(self.rec.sync_new_version);
    }
    pub fn isForeign(self: LocalView) bool {
        return (self.rec.flags & flag_foreign) != 0;
    }
    pub fn isExplicit(self: LocalView) bool {
        return (self.rec.flags & flag_explicit) != 0;
    }
};

mapping: []align(std.heap.page_size_min) const u8,
header: *const Header,
sync_records: []const SyncRecord,
local_records: []const LocalRecord,
sync_hash: []const HashEntry,
local_hash: []const HashEntry,
strings: []const u8,

pub fn computeFingerprint(
    allocator: Allocator,
    io: Io,
    db_path: []const u8,
    log_path: []const u8,
    repos: []const []const u8,
) !u64 {
    var h: u64 = 0xcbf29ce484222325;
    const mixU64 = struct {
        fn mix(acc: *u64, v: u64) void {
            var bytes: [8]u8 = undefined;
            mem.writeInt(u64, &bytes, v, .little);
            for (bytes) |b| {
                acc.* ^= b;
                acc.* *%= 0x100000001b3;
            }
        }
        fn mixBytes(acc: *u64, s: []const u8) void {
            for (s) |b| {
                acc.* ^= b;
                acc.* *%= 0x100000001b3;
            }
            acc.* ^= 0xff;
            acc.* *%= 0x100000001b3;
        }
    };

    const local_dir = try Dir.path.join(allocator, &.{ db_path, "local" });
    defer allocator.free(local_dir);
    const local_st = try Dir.cwd().statFile(io, local_dir, .{});
    mixU64.mix(&h, @bitCast(@as(i64, @truncate(local_st.mtime.nanoseconds))));
    mixU64.mix(&h, @bitCast(@as(i64, @truncate(local_st.ctime.nanoseconds))));
    mixU64.mix(&h, local_st.size);

    if (Dir.cwd().statFile(io, log_path, .{})) |log_st| {
        mixU64.mix(&h, @bitCast(@as(i64, @truncate(log_st.mtime.nanoseconds))));
        mixU64.mix(&h, log_st.size);
    } else |_| {
        mixU64.mix(&h, 0);
    }

    for (repos) |repo| {
        mixU64.mixBytes(&h, repo);
        const db_file = try std.fmt.allocPrint(allocator, "{s}/sync/{s}.db", .{
            mem.trimEnd(u8, db_path, "/"),
            repo,
        });
        defer allocator.free(db_file);
        if (Dir.cwd().statFile(io, db_file, .{})) |st| {
            mixU64.mix(&h, @bitCast(@as(i64, @truncate(st.mtime.nanoseconds))));
            mixU64.mix(&h, @bitCast(@as(i64, @truncate(st.ctime.nanoseconds))));
            mixU64.mix(&h, st.size);
        } else |_| {
            mixU64.mix(&h, 0xdeadbeef);
        }
    }
    return h;
}

pub fn openOrBuild(
    allocator: Allocator,
    io: Io,
    cache_dir: []const u8,
    repos: []const []const u8,
) !AlpmCache {
    return openOrBuildAt(allocator, io, cache_dir, "/var/lib/pacman", "/var/log/pacman.log", repos);
}

pub fn openOrBuildAt(
    allocator: Allocator,
    io: Io,
    cache_dir: []const u8,
    db_path: []const u8,
    log_path: []const u8,
    repos: []const []const u8,
) !AlpmCache {
    const fp = try computeFingerprint(allocator, io, db_path, log_path, repos);
    if (openValid(io, allocator, cache_dir, fp)) |cached| {
        return cached;
    } else |_| {}

    try Dir.cwd().createDirPath(io, cache_dir);
    const idx_path = try Dir.path.join(allocator, &.{ cache_dir, cache_filename });
    defer allocator.free(idx_path);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ idx_path, std.c.getpid() });
    defer allocator.free(tmp_path);
    errdefer Dir.deleteFileAbsolute(io, tmp_path) catch {};

    const bytes = try buildFromAlpm(allocator, db_path, repos, fp);
    defer allocator.free(bytes);

    {
        var f = try Dir.createFileAbsolute(io, tmp_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, bytes);
    }
    try Dir.renameAbsolute(tmp_path, idx_path, io);
    return try openValid(io, allocator, cache_dir, fp);
}

fn openValid(io: Io, allocator: Allocator, cache_dir: []const u8, expected_fp: u64) !AlpmCache {
    const path = try Dir.path.join(allocator, &.{ cache_dir, cache_filename });
    defer allocator.free(path);
    var file = try Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const st = try file.stat(io);
    const size: usize = std.math.cast(usize, st.size) orelse return error.InvalidCache;
    if (size < @sizeOf(Header)) return error.InvalidCache;

    const mapped = try posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0);
    errdefer posix.munmap(mapped);

    const hdr: *const Header = @ptrCast(@alignCast(mapped.ptr));
    if (!mem.eql(u8, &hdr.magic_bytes, magic)) return error.InvalidCache;
    if (hdr.version != format_version) return error.InvalidCache;
    if (hdr.fingerprint != expected_fp) return error.StaleCache;
    if (hdr.total_len != mapped.len) return error.InvalidCache;
    if (hdr.sync_hash_cap == 0 or (hdr.sync_hash_cap & (hdr.sync_hash_cap - 1)) != 0) return error.InvalidCache;
    if (hdr.local_hash_cap == 0 or (hdr.local_hash_cap & (hdr.local_hash_cap - 1)) != 0) return error.InvalidCache;

    const sync_bytes = std.math.mul(u64, @as(u64, hdr.sync_count), @sizeOf(SyncRecord)) catch return error.InvalidCache;
    const local_bytes = std.math.mul(u64, @as(u64, hdr.local_count), @sizeOf(LocalRecord)) catch return error.InvalidCache;
    const sh_bytes = std.math.mul(u64, @as(u64, hdr.sync_hash_cap), @sizeOf(HashEntry)) catch return error.InvalidCache;
    const lh_bytes = std.math.mul(u64, @as(u64, hdr.local_hash_cap), @sizeOf(HashEntry)) catch return error.InvalidCache;
    if (hdr.sync_off % @alignOf(SyncRecord) != 0 or
        hdr.local_off % @alignOf(LocalRecord) != 0 or
        hdr.sync_hash_off % @alignOf(HashEntry) != 0 or
        hdr.local_hash_off % @alignOf(HashEntry) != 0) return error.InvalidCache;
    const sync_end = std.math.add(u64, hdr.sync_off, sync_bytes) catch return error.InvalidCache;
    const local_end = std.math.add(u64, hdr.local_off, local_bytes) catch return error.InvalidCache;
    const sh_end = std.math.add(u64, hdr.sync_hash_off, sh_bytes) catch return error.InvalidCache;
    const lh_end = std.math.add(u64, hdr.local_hash_off, lh_bytes) catch return error.InvalidCache;
    const str_end = std.math.add(u64, hdr.strings_off, hdr.strings_len) catch return error.InvalidCache;
    if (sync_end > mapped.len or local_end > mapped.len or sh_end > mapped.len or lh_end > mapped.len or str_end > mapped.len) {
        return error.InvalidCache;
    }

    const sync_ptr: [*]const SyncRecord = @ptrCast(@alignCast(mapped.ptr + hdr.sync_off));
    const local_ptr: [*]const LocalRecord = @ptrCast(@alignCast(mapped.ptr + hdr.local_off));
    const sh_ptr: [*]const HashEntry = @ptrCast(@alignCast(mapped.ptr + hdr.sync_hash_off));
    const lh_ptr: [*]const HashEntry = @ptrCast(@alignCast(mapped.ptr + hdr.local_hash_off));

    return .{
        .mapping = mapped,
        .header = hdr,
        .sync_records = sync_ptr[0..hdr.sync_count],
        .local_records = local_ptr[0..hdr.local_count],
        .sync_hash = sh_ptr[0..hdr.sync_hash_cap],
        .local_hash = lh_ptr[0..hdr.local_hash_cap],
        .strings = mapped[hdr.strings_off .. hdr.strings_off + hdr.strings_len],
    };
}

pub fn deinit(self: *AlpmCache) void {
    posix.munmap(self.mapping);
    self.* = undefined;
}

pub fn getStr(self: *const AlpmCache, s: Slice) []const u8 {
    if (s.len == 0) return "";
    const end = std.math.add(usize, s.off, s.len) catch return "";
    if (end > self.strings.len) return "";
    return self.strings[s.off..end];
}

pub fn installedVersion(self: *const AlpmCache, pkg_name: []const u8) ?[]const u8 {
    const view = self.getLocal(pkg_name) orelse return null;
    return view.version();
}

pub fn getLocal(self: *const AlpmCache, pkg_name: []const u8) ?LocalView {
    const h = hashName(pkg_name);
    const mask = self.header.local_hash_cap - 1;
    var slot: usize = @intCast(h & mask);
    var probes: usize = 0;
    while (probes < self.header.local_hash_cap) : (probes += 1) {
        const entry = self.local_hash[slot];
        if (entry.rec_idx == empty_slot) return null;
        if (entry.rec_idx >= self.local_records.len) return null;
        if (entry.hash == h) {
            const rec = &self.local_records[entry.rec_idx];
            if (mem.eql(u8, self.getStr(rec.name), pkg_name)) {
                return .{ .cache = self, .rec = rec };
            }
        }
        slot = (slot + 1) & mask;
    }
    return null;
}

/// First sync-repo match in /etc/pacman.conf precedence order.
pub fn findSyncPkg(self: *const AlpmCache, pkg_name: []const u8) ?SyncView {
    const h = hashName(pkg_name);
    const mask = self.header.sync_hash_cap - 1;
    var slot: usize = @intCast(h & mask);
    var probes: usize = 0;
    while (probes < self.header.sync_hash_cap) : (probes += 1) {
        const entry = self.sync_hash[slot];
        if (entry.rec_idx == empty_slot) return null;
        if (entry.rec_idx >= self.sync_records.len) return null;
        if (entry.hash == h) {
            const rec = &self.sync_records[entry.rec_idx];
            if (mem.eql(u8, self.getStr(rec.name), pkg_name)) {
                return .{ .cache = self, .rec = rec };
            }
        }
        slot = (slot + 1) & mask;
    }
    return null;
}

pub fn findSyncPkgInRepo(self: *const AlpmCache, repo_name: []const u8, pkg_name: []const u8) ?SyncView {
    for (self.sync_records) |*rec| {
        if (mem.eql(u8, self.getStr(rec.repo), repo_name) and
            mem.eql(u8, self.getStr(rec.name), pkg_name))
        {
            return .{ .cache = self, .rec = rec };
        }
    }
    return null;
}

pub fn searchTokens(
    self: *const AlpmCache,
    allocator: Allocator,
    tokens: []const []const u8,
) Allocator.Error![]SyncView {
    if (tokens.len == 0) return try allocator.alloc(SyncView, 0);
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

    var hits: std.ArrayList(SyncView) = .empty;
    errdefer hits.deinit(allocator);

    records: for (self.sync_records) |*rec| {
        const n_low = self.getStr(rec.name_lower);
        var d_low_cached: ?[]const u8 = null;
        for (lowered) |tok| {
            if (containsFast(n_low, tok)) continue;
            const d_low = d_low_cached orelse blk: {
                const s = self.getStr(rec.desc_lower);
                d_low_cached = s;
                break :blk s;
            };
            if (!containsFast(d_low, tok)) continue :records;
        }
        try hits.append(allocator, .{ .cache = self, .rec = rec });
    }
    return try hits.toOwnedSlice(allocator);
}

fn buildFromAlpm(
    allocator: Allocator,
    db_path: []const u8,
    repos: []const []const u8,
    fingerprint: u64,
) ![]u8 {
    const db_path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(db_path_z);

    var db = try Alpm.init(allocator, .{ .db_path = db_path_z, .repos = repos });
    defer db.deinit();

    var sync_recs: std.ArrayList(SyncRecord) = .empty;
    defer sync_recs.deinit(allocator);
    var local_recs: std.ArrayList(LocalRecord) = .empty;
    defer local_recs.deinit(allocator);
    var strings: std.ArrayList(u8) = .empty;
    defer strings.deinit(allocator);

    try sync_recs.ensureTotalCapacity(allocator, 16_000);
    try local_recs.ensureTotalCapacity(allocator, 2_000);
    try strings.ensureTotalCapacity(allocator, 2 * 1024 * 1024);

    const addStr = struct {
        fn add(a: Allocator, pool: *std.ArrayList(u8), s: []const u8) !Slice {
            if (s.len == 0) return .{ .off = 0, .len = 0 };
            const off: u32 = std.math.cast(u32, pool.items.len) orelse return error.CacheTooLarge;
            const len: u32 = std.math.cast(u32, s.len) orelse return error.CacheTooLarge;
            try pool.appendSlice(a, s);
            return .{ .off = off, .len = len };
        }
        fn addLower(a: Allocator, pool: *std.ArrayList(u8), s: []const u8) !Slice {
            if (s.len == 0) return .{ .off = 0, .len = 0 };
            const off: u32 = std.math.cast(u32, pool.items.len) orelse return error.CacheTooLarge;
            const len: u32 = std.math.cast(u32, s.len) orelse return error.CacheTooLarge;
            try pool.ensureUnusedCapacity(a, s.len);
            for (s) |ch| pool.appendAssumeCapacity(std.ascii.toLower(ch));
            return .{ .off = off, .len = len };
        }
    };

    const sync_dbs = alpm.alpm_get_syncdbs(db.handle);
    var dbs_node = sync_dbs;
    while (dbs_node != null) : (dbs_node = dbs_node.*.next) {
        const sdb: *alpm.alpm_db_t = @ptrCast(dbs_node.*.data.?);
        const repo_name = mem.span(alpm.alpm_db_get_name(sdb));
        const repo_sl = try addStr.add(allocator, &strings, repo_name);
        var pkg_node = alpm.alpm_db_get_pkgcache(sdb);
        while (pkg_node != null) : (pkg_node = pkg_node.*.next) {
            const pkg: *alpm.alpm_pkg_t = @ptrCast(pkg_node.*.data.?);
            const name_c = alpm.alpm_pkg_get_name(pkg);
            const name = mem.span(name_c);
            const ver = mem.span(alpm.alpm_pkg_get_version(pkg));
            const desc_c = alpm.alpm_pkg_get_desc(pkg);
            const desc = if (desc_c != null) mem.span(desc_c) else "";
            const local_pkg = alpm.alpm_db_get_pkg(db.local_db, name_c);
            const inst_ver = if (local_pkg != null) mem.span(alpm.alpm_pkg_get_version(local_pkg)) else "";

            try sync_recs.append(allocator, .{
                .repo = repo_sl,
                .name = try addStr.add(allocator, &strings, name),
                .name_lower = try addStr.addLower(allocator, &strings, name),
                .version = try addStr.add(allocator, &strings, ver),
                .desc = try addStr.add(allocator, &strings, desc),
                .desc_lower = try addStr.addLower(allocator, &strings, desc),
                .installed_version = try addStr.add(allocator, &strings, inst_ver),
            });
        }
    }

    var local_node = alpm.alpm_db_get_pkgcache(db.local_db);
    while (local_node != null) : (local_node = local_node.*.next) {
        const pkg: *alpm.alpm_pkg_t = @ptrCast(local_node.*.data.?);
        const name_c = alpm.alpm_pkg_get_name(pkg);
        const name = mem.span(name_c);
        const ver = mem.span(alpm.alpm_pkg_get_version(pkg));

        var in_sync = false;
        var dn = sync_dbs;
        while (dn != null) : (dn = dn.*.next) {
            const sdb: *alpm.alpm_db_t = @ptrCast(dn.*.data.?);
            if (alpm.alpm_db_get_pkg(sdb, name_c) != null) {
                in_sync = true;
                break;
            }
        }

        const newer_pkg = if (in_sync) alpm.alpm_sync_get_new_version(pkg, sync_dbs) else null;
        const new_ver = if (newer_pkg != null) mem.span(alpm.alpm_pkg_get_version(newer_pkg)) else "";

        var flags: u32 = 0;
        if (!in_sync) flags |= flag_foreign;
        if (alpm.alpm_pkg_get_reason(pkg) == alpm.ALPM_PKG_REASON_EXPLICIT) flags |= flag_explicit;

        try local_recs.append(allocator, .{
            .name = try addStr.add(allocator, &strings, name),
            .version = try addStr.add(allocator, &strings, ver),
            .sync_new_version = try addStr.add(allocator, &strings, new_ver),
            .flags = flags,
            .reserved = 0,
        });
    }

    const sync_count: u32 = std.math.cast(u32, sync_recs.items.len) orelse return error.CacheTooLarge;
    const local_count: u32 = std.math.cast(u32, local_recs.items.len) orelse return error.CacheTooLarge;
    const sh_cap: u32 = nextPow2(sync_recs.items.len * 2 + 1);
    const lh_cap: u32 = nextPow2(local_recs.items.len * 2 + 1);
    const strings_len: u32 = std.math.cast(u32, strings.items.len) orelse return error.CacheTooLarge;

    const sync_off = alignUp(@sizeOf(Header), @alignOf(SyncRecord));
    const local_off = alignUp(sync_off + @as(u64, sync_count) * @sizeOf(SyncRecord), @alignOf(LocalRecord));
    const sh_off = alignUp(local_off + @as(u64, local_count) * @sizeOf(LocalRecord), @alignOf(HashEntry));
    const lh_off = alignUp(sh_off + @as(u64, sh_cap) * @sizeOf(HashEntry), @alignOf(HashEntry));
    const strings_off = lh_off + @as(u64, lh_cap) * @sizeOf(HashEntry);
    const total_len = strings_off + strings_len;

    const buf = try allocator.alloc(u8, @intCast(total_len));
    @memset(buf, 0);

    const hdr: *Header = @ptrCast(@alignCast(buf.ptr));
    hdr.* = .{
        .magic_bytes = magic.*,
        .version = format_version,
        .sync_count = sync_count,
        .local_count = local_count,
        .sync_hash_cap = sh_cap,
        .local_hash_cap = lh_cap,
        .strings_len = strings_len,
        .fingerprint = fingerprint,
        .sync_off = sync_off,
        .local_off = local_off,
        .sync_hash_off = sh_off,
        .local_hash_off = lh_off,
        .strings_off = strings_off,
        .total_len = total_len,
    };

    if (sync_count > 0) {
        const dst: [*]SyncRecord = @ptrCast(@alignCast(buf.ptr + sync_off));
        @memcpy(dst[0..sync_count], sync_recs.items);
    }
    if (local_count > 0) {
        const dst: [*]LocalRecord = @ptrCast(@alignCast(buf.ptr + local_off));
        @memcpy(dst[0..local_count], local_recs.items);
    }
    if (strings_len > 0) {
        @memcpy(buf[strings_off .. strings_off + strings_len], strings.items);
    }

    const sh_entries: [*]HashEntry = @ptrCast(@alignCast(buf.ptr + sh_off));
    for (0..sh_cap) |i| sh_entries[i] = .{ .hash = 0, .rec_idx = empty_slot, .reserved = 0 };
    const sh_mask = sh_cap - 1;
    const strs = buf[strings_off .. strings_off + strings_len];

    // Insert only the FIRST occurrence of each package name so repo precedence order wins.
    for (sync_recs.items, 0..) |rec, idx| {
        const name = strs[rec.name.off .. rec.name.off + rec.name.len];
        const h = hashName(name);
        var slot: usize = @intCast(h & sh_mask);
        var duplicate = false;
        while (sh_entries[slot].rec_idx != empty_slot) {
            if (sh_entries[slot].hash == h) {
                const existing = sync_recs.items[sh_entries[slot].rec_idx];
                const ex_name = strs[existing.name.off .. existing.name.off + existing.name.len];
                if (mem.eql(u8, ex_name, name)) {
                    duplicate = true;
                    break;
                }
            }
            slot = (slot + 1) & sh_mask;
        }
        if (!duplicate) {
            sh_entries[slot] = .{ .hash = h, .rec_idx = @intCast(idx), .reserved = 0 };
        }
    }

    const lh_entries: [*]HashEntry = @ptrCast(@alignCast(buf.ptr + lh_off));
    for (0..lh_cap) |i| lh_entries[i] = .{ .hash = 0, .rec_idx = empty_slot, .reserved = 0 };
    const lh_mask = lh_cap - 1;
    for (local_recs.items, 0..) |rec, idx| {
        const name = strs[rec.name.off .. rec.name.off + rec.name.len];
        const h = hashName(name);
        var slot: usize = @intCast(h & lh_mask);
        while (lh_entries[slot].rec_idx != empty_slot) {
            slot = (slot + 1) & lh_mask;
        }
        lh_entries[slot] = .{ .hash = h, .rec_idx = @intCast(idx), .reserved = 0 };
    }

    return buf;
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

fn hashName(name: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (name) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

fn alignUp(val: u64, alignment: u64) u64 {
    return (val + alignment - 1) & ~(alignment - 1);
}

fn nextPow2(n: usize) u32 {
    var v: usize = 8;
    while (v < n) v <<= 1;
    return @intCast(v);
}

test "AlpmCache fingerprint changes whenever tracked files change" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "local", .default_dir);
    try tmp.dir.createDir(testing.io, "sync", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sync/core.db", .data = "v1" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pacman.log", .data = "log1" });

    var pbuf: [Dir.max_path_bytes]u8 = undefined;
    const root = pbuf[0..try tmp.dir.realPath(testing.io, &pbuf)];
    const log_path = try Dir.path.join(testing.allocator, &.{ root, "pacman.log" });
    defer testing.allocator.free(log_path);

    const fp1 = try computeFingerprint(testing.allocator, testing.io, root, log_path, &.{"core"});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pacman.log", .data = "log1-appended" });
    const fp2 = try computeFingerprint(testing.allocator, testing.io, root, log_path, &.{"core"});
    try testing.expect(fp1 != fp2);
}
