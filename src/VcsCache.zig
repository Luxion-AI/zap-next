//! Lightweight VCS commit cache (`~/.local/share/zap/vcs.json`) for `-git` / `-vcs` AUR packages.
//! Avoids re-downloading snapshots, re-prompting `Install? [Y/n]`, and re-running `makepkg --nobuild`
//! on every `zap -Syu` when upstream git HEAD commits have not changed (similar to paru/yay devel.json).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;

pub const Status = enum {
    unchanged,
    changed,
    unknown,
};

pub const GitSource = struct {
    key: []u8, // "<url>#<ref>"
    url: []u8,
    ref: []u8, // "HEAD" or "refs/heads/<branch>"

    pub fn deinit(self: *GitSource, allocator: Allocator) void {
        allocator.free(self.key);
        allocator.free(self.url);
        allocator.free(self.ref);
        self.* = undefined;
    }
};

const Entry = struct {
    refs: std.StringHashMapUnmanaged([]u8) = .empty,

    fn deinit(self: *Entry, allocator: Allocator) void {
        var it = self.refs.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            allocator.free(kv.value_ptr.*);
        }
        self.refs.deinit(allocator);
    }
};

const CacheMap = std.StringHashMapUnmanaged(Entry);

fn deinitMap(allocator: Allocator, map: *CacheMap) void {
    var it = map.iterator();
    while (it.next()) |kv| {
        allocator.free(kv.key_ptr.*);
        kv.value_ptr.deinit(allocator);
    }
    map.deinit(allocator);
}

fn isValidSha(s: []const u8) bool {
    if (s.len != 40 and s.len != 64) return false;
    for (s) |ch| {
        if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}

pub fn parseLsRemoteSha(output: []const u8) ?[]const u8 {
    var lines = mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const tab = mem.indexOfAny(u8, line, "\t ") orelse continue;
        const sha = line[0..tab];
        if (isValidSha(sha)) return sha;
    }
    return null;
}

pub fn parseGitSourcesFromSrcinfo(allocator: Allocator, srcinfo: []const u8) ![]GitSource {
    var out: std.ArrayList(GitSource) = .empty;
    errdefer {
        for (out.items) |*s| s.deinit(allocator);
        out.deinit(allocator);
    }

    var lines = mem.splitScalar(u8, srcinfo, '\n');
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        if (!mem.startsWith(u8, line, "source")) continue;
        const eq = mem.indexOfScalar(u8, line, '=') orelse continue;
        const lhs = mem.trimEnd(u8, line[0..eq], " \t");
        if (!mem.eql(u8, lhs, "source") and !mem.startsWith(u8, lhs, "source_")) continue;
        var rhs = mem.trim(u8, line[eq + 1 ..], " \t");
        if (mem.indexOf(u8, rhs, "::")) |sep| {
            rhs = rhs[sep + 2 ..];
        }
        if (!mem.startsWith(u8, rhs, "git+")) continue;
        const after_plus = rhs["git+".len..];
        // Allow only https:// and git:// (never ext:: or local file://).
        if (!mem.startsWith(u8, after_plus, "https://") and !mem.startsWith(u8, after_plus, "git://")) continue;

        var url_part = after_plus;
        var ref_buf: []const u8 = "HEAD";
        var allocated_ref: ?[]u8 = null;
        defer if (allocated_ref) |r| allocator.free(r);

        if (mem.indexOfScalar(u8, after_plus, '#')) |hash_idx| {
            url_part = after_plus[0..hash_idx];
            const frag = after_plus[hash_idx + 1 ..];
            if (mem.startsWith(u8, frag, "tag=") or mem.startsWith(u8, frag, "commit=")) {
                // Pinned revisions do not track a floating branch tip.
                continue;
            }
            if (mem.startsWith(u8, frag, "branch=")) {
                const br = frag["branch=".len..];
                if (br.len == 0 or mem.indexOfAny(u8, br, " \t\r\n") != null) continue;
                allocated_ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{br});
                ref_buf = allocated_ref.?;
            }
        }
        if (mem.indexOfScalar(u8, url_part, '?')) |q_idx| {
            url_part = url_part[0..q_idx];
        }
        if (url_part.len == 0) continue;

        const key = try std.fmt.allocPrint(allocator, "{s}#{s}", .{ url_part, ref_buf });
        var dup = false;
        for (out.items) |existing| {
            if (mem.eql(u8, existing.key, key)) {
                dup = true;
                break;
            }
        }
        if (dup) {
            allocator.free(key);
            continue;
        }
        errdefer allocator.free(key);
        try out.append(allocator, .{
            .key = key,
            .url = try allocator.dupe(u8, url_part),
            .ref = try allocator.dupe(u8, ref_buf),
        });
    }
    return try out.toOwnedSlice(allocator);
}

fn loadMap(allocator: Allocator, io: Io, cache_path: []const u8) !CacheMap {
    var map: CacheMap = .empty;
    errdefer deinitMap(allocator, &map);

    const bytes = Dir.cwd().readFileAlloc(io, cache_path, allocator, .limited(4 * 1024 * 1024)) catch return map;
    defer allocator.free(bytes);
    if (bytes.len == 0) return map;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return map;
    defer parsed.deinit();
    const root_obj = switch (parsed.value) {
        .object => |o| o,
        else => return map,
    };
    var rit = root_obj.iterator();
    while (rit.next()) |kv| {
        const inner = switch (kv.value_ptr.*) {
            .object => |o| o,
            else => continue,
        };
        var ent: Entry = .{};
        errdefer ent.deinit(allocator);
        var iit = inner.iterator();
        while (iit.next()) |rkv| {
            if (rkv.value_ptr.* != .string or !isValidSha(rkv.value_ptr.string)) continue;
            const rk = try allocator.dupe(u8, rkv.key_ptr.*);
            errdefer allocator.free(rk);
            const rv = try allocator.dupe(u8, rkv.value_ptr.string);
            errdefer allocator.free(rv);
            try ent.refs.put(allocator, rk, rv);
        }
        if (ent.refs.count() > 0) {
            const pk = try allocator.dupe(u8, kv.key_ptr.*);
            errdefer allocator.free(pk);
            try map.put(allocator, pk, ent);
        } else {
            ent.deinit(allocator);
        }
    }
    return map;
}

fn saveMap(allocator: Allocator, io: Io, cache_path: []const u8, map: *const CacheMap) !void {
    if (Dir.path.dirname(cache_path)) |parent| {
        try Dir.cwd().createDirPath(io, parent);
    }
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    var it = map.iterator();
    while (it.next()) |kv| {
        try jw.objectField(kv.key_ptr.*);
        try jw.beginObject();
        var rit = kv.value_ptr.refs.iterator();
        while (rit.next()) |rkv| {
            try jw.objectField(rkv.key_ptr.*);
            try jw.write(rkv.value_ptr.*);
        }
        try jw.endObject();
    }
    try jw.endObject();
    try out.writer.writeByte('\n');

    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}.{d}", .{ cache_path, std.c.getpid(), ts.nsec });
    defer {
        Dir.deleteFileAbsolute(io, tmp) catch {};
        allocator.free(tmp);
    }
    {
        var f = try Dir.createFileAbsolute(io, tmp, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, out.written());
    }
    try Dir.renameAbsolute(tmp, cache_path, io);
}

fn fetchRemoteSha(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    url: []const u8,
    ref: []const u8,
) ?[]u8 {
    var env_copy = environ_map.clone(allocator) catch return null;
    defer env_copy.deinit();
    env_copy.put("GIT_TERMINAL_PROMPT", "0") catch return null;

    const res = std.process.run(allocator, io, .{
        .argv = &.{
            "git",
            "-c",
            "protocol.allow=never",
            "-c",
            "protocol.https.allow=always",
            "-c",
            "protocol.git.allow=always",
            "-c",
            "http.lowSpeedLimit=1000",
            "-c",
            "http.lowSpeedTime=10",
            "ls-remote",
            "--",
            url,
            ref,
        },
        .environ_map = &env_copy,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return null;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return null;
    const sha = parseLsRemoteSha(res.stdout) orelse return null;
    return allocator.dupe(u8, sha) catch null;
}

/// Compare cached git HEAD SHAs for `pkgbase` against live upstream `git ls-remote`.
/// Returns `.unchanged` only when at least one floating git source is cached and every
/// cached source still resolves to the exact same commit SHA.
pub fn checkStatus(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cache_path: []const u8,
    pkgbase: []const u8,
) Status {
    var map = loadMap(allocator, io, cache_path) catch return .unknown;
    defer deinitMap(allocator, &map);
    const entry = map.getPtr(pkgbase) orelse return .unknown;
    if (entry.refs.count() == 0) return .unknown;

    var checked: usize = 0;
    var it = entry.refs.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const saved_sha = kv.value_ptr.*;
        const sep = mem.lastIndexOfScalar(u8, key, '#') orelse return .unknown;
        const url = key[0..sep];
        const ref = key[sep + 1 ..];
        const live_sha = fetchRemoteSha(allocator, io, environ_map, url, ref) orelse return .unknown;
        defer allocator.free(live_sha);
        if (!mem.eql(u8, live_sha, saved_sha)) return .changed;
        checked += 1;
    }
    return if (checked > 0) .unchanged else .unknown;
}

/// Record current upstream commit SHAs for all floating git sources in `srcinfo`.
pub fn recordFromSrcinfo(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cache_path: []const u8,
    pkgbase: []const u8,
    srcinfo: []const u8,
) void {
    const sources = parseGitSourcesFromSrcinfo(allocator, srcinfo) catch return;
    defer {
        for (sources) |*s| s.deinit(allocator);
        allocator.free(sources);
    }
    if (sources.len == 0) return;

    var map = loadMap(allocator, io, cache_path) catch return;
    defer deinitMap(allocator, &map);

    var new_entry: Entry = .{};
    errdefer new_entry.deinit(allocator);
    for (sources) |s| {
        const live_sha = fetchRemoteSha(allocator, io, environ_map, s.url, s.ref) orelse {
            new_entry.deinit(allocator);
            return;
        };
        const k = allocator.dupe(u8, s.key) catch {
            allocator.free(live_sha);
            new_entry.deinit(allocator);
            return;
        };
        new_entry.refs.put(allocator, k, live_sha) catch {
            allocator.free(k);
            allocator.free(live_sha);
            new_entry.deinit(allocator);
            return;
        };
    }

    if (map.getPtr(pkgbase)) |old| {
        old.deinit(allocator);
        old.* = new_entry;
    } else {
        const pk = allocator.dupe(u8, pkgbase) catch {
            new_entry.deinit(allocator);
            return;
        };
        map.put(allocator, pk, new_entry) catch {
            allocator.free(pk);
            new_entry.deinit(allocator);
            return;
        };
    }
    saveMap(allocator, io, cache_path, &map) catch {};
}

test "parseGitSourcesFromSrcinfo parses floating git sources and skips pinned or unsafe schemes" {
    const testing = std.testing;
    const sample =
        \\pkgbase = demo-git
        \\  source = vmaf::git+https://github.com/HomeOfVapourSynthEvolution/VapourSynth-VMAF.git
        \\  source = lib::git+https://github.com/Netflix/vmaf.git#branch=master
        \\  source = pinned::git+https://github.com/example/p.git#tag=v1.0
        \\  source = bad::git+ext::sh -c evil
        \\  source = local::git+file:///tmp/repo
        \\  source_x86_64 = extra::git+https://github.com/example/x64.git
        \\
    ;
    const srcs = try parseGitSourcesFromSrcinfo(testing.allocator, sample);
    defer {
        for (srcs) |*s| s.deinit(testing.allocator);
        testing.allocator.free(srcs);
    }
    try testing.expectEqual(@as(usize, 3), srcs.len);
    try testing.expectEqualStrings("https://github.com/HomeOfVapourSynthEvolution/VapourSynth-VMAF.git#HEAD", srcs[0].key);
    try testing.expectEqualStrings("refs/heads/master", srcs[1].ref);
    try testing.expectEqualStrings("https://github.com/example/x64.git#HEAD", srcs[2].key);
}

test "parseLsRemoteSha and save/load roundtrip" {
    const testing = std.testing;
    const sha = "07e0589abcdef0123456789abcdef0123456789a";
    try testing.expectEqualStrings(sha, parseLsRemoteSha(sha ++ "\tHEAD\n").?);
    try testing.expect(parseLsRemoteSha("not-a-sha\tHEAD\n") == null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [Dir.max_path_bytes]u8 = undefined;
    const root = pbuf[0..try tmp.dir.realPath(testing.io, &pbuf)];
    const path = try Dir.path.join(testing.allocator, &.{ root, "vcs.json" });
    defer testing.allocator.free(path);

    var map: CacheMap = .empty;
    defer deinitMap(testing.allocator, &map);
    var ent: Entry = .{};
    try ent.refs.put(testing.allocator, try testing.allocator.dupe(u8, "https://example.com/a.git#HEAD"), try testing.allocator.dupe(u8, sha));
    try map.put(testing.allocator, try testing.allocator.dupe(u8, "demo-git"), ent);
    try saveMap(testing.allocator, testing.io, path, &map);

    var loaded = try loadMap(testing.allocator, testing.io, path);
    defer deinitMap(testing.allocator, &loaded);
    try testing.expectEqualStrings(sha, loaded.get("demo-git").?.refs.get("https://example.com/a.git#HEAD").?);
}
