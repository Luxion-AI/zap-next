//! Cached AppImageHub catalog (https://appimage.github.io/feed.json).
//! Fetched lazily with ETag conditional GET so regular `zap -Ss` stays instant.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const http = @import("../http.zig");

pub const feed_url = "https://appimage.github.io/feed.json";
const feed_filename = "appimage_hub.json";
const stamp_filename = "appimage_hub.stamp";

pub const HubItem = struct {
    name: []const u8,
    description: []const u8,
    github_repo: ?[]const u8 = null,
    download_url: ?[]const u8 = null,

    pub fn deinit(self: *HubItem, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        if (self.github_repo) |g| allocator.free(g);
        if (self.download_url) |u| allocator.free(u);
        self.* = undefined;
    }
};

pub fn hasCache(io: Io, allocator: Allocator, cache_dir: []const u8) bool {
    const path = Dir.path.join(allocator, &.{ cache_dir, feed_filename }) catch return false;
    defer allocator.free(path);
    Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

pub fn sync(allocator: Allocator, io: Io, cache_dir: []const u8) !enum { not_modified, updated } {
    try Dir.cwd().createDirPath(io, cache_dir);
    const feed_path = try Dir.path.join(allocator, &.{ cache_dir, feed_filename });
    defer allocator.free(feed_path);
    const stamp_path = try Dir.path.join(allocator, &.{ cache_dir, stamp_filename });
    defer allocator.free(stamp_path);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ feed_path, std.c.getpid() });
    defer allocator.free(tmp_path);
    defer Dir.deleteFileAbsolute(io, tmp_path) catch {};

    const has_existing = hasCache(io, allocator, cache_dir);
    var old_etag: []const u8 = "";
    var old_lm: []const u8 = "";
    defer if (old_etag.len > 0) allocator.free(old_etag);
    defer if (old_lm.len > 0) allocator.free(old_lm);
    if (has_existing) {
        if (Dir.cwd().readFileAlloc(io, stamp_path, allocator, .limited(2048))) |data| {
            defer allocator.free(data);
            var lines = mem.splitScalar(u8, data, '\n');
            if (lines.next()) |l| old_etag = allocator.dupe(u8, mem.trim(u8, l, " \r\t")) catch "";
            if (lines.next()) |l| old_lm = allocator.dupe(u8, mem.trim(u8, l, " \r\t")) catch "";
        } else |_| {}
    }

    var meta = try http.downloadFile(allocator, feed_url, tmp_path, .{
        .if_none_match = if (old_etag.len > 0) old_etag else null,
        .if_modified_since = if (old_lm.len > 0) old_lm else null,
        .timeout_secs = 90,
        .show_progress = true,
    });
    defer meta.deinit(allocator);

    if (meta.status == 304 and has_existing) return .not_modified;
    if (meta.status < 200 or meta.status >= 300) return error.HttpErrorStatus;

    try Dir.renameAbsolute(tmp_path, feed_path, io);
    const stamp_content = try std.fmt.allocPrint(allocator, "{s}\n{s}\n", .{ meta.etag, meta.last_modified });
    defer allocator.free(stamp_content);
    var sf = try Dir.createFileAbsolute(io, stamp_path, .{});
    defer sf.close(io);
    try sf.writeStreamingAll(io, stamp_content);
    return .updated;
}

pub fn search(
    allocator: Allocator,
    io: Io,
    cache_dir: []const u8,
    query: []const u8,
    limit: usize,
) ![]HubItem {
    const path = try Dir.path.join(allocator, &.{ cache_dir, feed_filename });
    defer allocator.free(path);
    const bytes = try Dir.cwd().readFileAlloc(io, path, allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(bytes);
    return try searchBytes(allocator, bytes, query, limit);
}

pub fn searchBytes(
    allocator: Allocator,
    bytes: []const u8,
    query: []const u8,
    limit: usize,
) ![]HubItem {
    const LinkJson = struct {
        type: ?[]const u8 = null,
        url: ?[]const u8 = null,
    };
    const ItemJson = struct {
        name: ?[]const u8 = null,
        description: ?[]const u8 = null,
        links: ?[]LinkJson = null,
    };
    const FeedJson = struct {
        items: []ItemJson = &.{},
    };

    const parsed = try std.json.parseFromSlice(FeedJson, allocator, bytes, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    var tok_list: std.ArrayList([]u8) = .empty;
    defer {
        for (tok_list.items) |t| allocator.free(t);
        tok_list.deinit(allocator);
    }
    var tok_it = mem.tokenizeAny(u8, query, " \t");
    while (tok_it.next()) |raw_tok| {
        const low = try allocator.alloc(u8, raw_tok.len);
        for (raw_tok, 0..) |ch, idx| low[idx] = std.ascii.toLower(ch);
        try tok_list.append(allocator, low);
    }

    var out: std.ArrayList(HubItem) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }

    items_loop: for (parsed.value.items) |it| {
        const name = it.name orelse continue;
        const desc = it.description orelse "";
        for (tok_list.items) |tok| {
            if (!containsIgnoreCase(name, tok) and !containsIgnoreCase(desc, tok)) {
                continue :items_loop;
            }
        }
        var gh_repo: ?[]const u8 = null;
        var dl_url: ?[]const u8 = null;
        if (it.links) |links| {
            for (links) |lnk| {
                const u = lnk.url orelse continue;
                const t = lnk.type orelse "";
                if (dl_url == null and std.ascii.eqlIgnoreCase(t, "Download")) {
                    dl_url = try allocator.dupe(u8, u);
                }
                if (gh_repo == null) {
                    if (extractGithubRepo(u)) |repo| {
                        gh_repo = try allocator.dupe(u8, repo);
                    }
                }
            }
        }
        try out.append(allocator, .{
            .name = try allocator.dupe(u8, name),
            .description = try allocator.dupe(u8, desc),
            .github_repo = gh_repo,
            .download_url = dl_url,
        });
        if (limit > 0 and out.items.len >= limit) break;
    }
    return try out.toOwnedSlice(allocator);
}

fn isValidRepoPart(part: []const u8) bool {
    if (part.len == 0 or part.len > 100) return false;
    if (mem.eql(u8, part, ".") or mem.eql(u8, part, "..")) return false;
    if (mem.indexOf(u8, part, "..") != null) return false;
    for (part) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.';
        if (!ok) return false;
    }
    return true;
}

pub fn isValidGithubRepo(spec: []const u8) bool {
    const slash = mem.indexOfScalar(u8, spec, '/') orelse return false;
    const owner = spec[0..slash];
    const repo = spec[slash + 1 ..];
    if (mem.indexOfScalar(u8, repo, '/') != null) return false;
    return isValidRepoPart(owner) and isValidRepoPart(repo);
}

pub fn extractGithubRepo(url: []const u8) ?[]const u8 {
    const prefix = "https://github.com/";
    if (!mem.startsWith(u8, url, prefix)) return null;
    const rest = url[prefix.len..];
    var it = mem.splitScalar(u8, rest, '/');
    const owner = it.next() orelse return null;
    const repo = it.next() orelse return null;
    const clean_repo = if (mem.endsWith(u8, repo, ".git")) repo[0 .. repo.len - 4] else repo;
    if (!isValidRepoPart(owner) or !isValidRepoPart(clean_repo)) return null;
    const end = prefix.len + owner.len + 1 + clean_repo.len;
    return url[prefix.len..end];
}

fn containsIgnoreCase(haystack: []const u8, needle_lower: []const u8) bool {
    if (needle_lower.len > haystack.len) return false;
    const limit = haystack.len - needle_lower.len + 1;
    var i: usize = 0;
    outer: while (i < limit) : (i += 1) {
        for (needle_lower, 0..) |ch, j| {
            if (std.ascii.toLower(haystack[i + j]) != ch) continue :outer;
        }
        return true;
    }
    return false;
}

test "HubIndex parses feed.json fixture and extracts GitHub repo links" {
    const testing = std.testing;
    const fixture =
        \\{"items":[
        \\  {"name":"Obsidian","description":"Knowledge base",
        \\   "links":[{"type":"GitHub","url":"https://github.com/obsidianmd/obsidian-releases"},
        \\            {"type":"Download","url":"https://github.com/obsidianmd/obsidian-releases/releases"}]}
        \\]}
    ;
    const items = try searchBytes(testing.allocator, fixture, "obsid", 10);
    defer {
        for (items) |*it| it.deinit(testing.allocator);
        testing.allocator.free(items);
    }
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings("Obsidian", items[0].name);
    try testing.expectEqualStrings("obsidianmd/obsidian-releases", items[0].github_repo.?);
}
