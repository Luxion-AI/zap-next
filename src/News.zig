//! Lightweight Arch Linux News RSS client (zero external dependencies, cached & offline-safe).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;

const Config = @import("Config.zig");
const AurIndex = @import("AurIndex.zig");
const http = @import("http.zig");
const ui = @import("ui.zig");

pub const feed_url = "https://archlinux.org/feeds/news/";
pub const cache_filename = "arch-news.xml";
pub const seen_filename = "arch-news.seen";
pub const default_ttl_secs: i64 = 3600;

pub const Item = struct {
    title: []const u8,
    link: []const u8,
    pub_date: []const u8,
    guid: []const u8,
    summary: []const u8,
    needs_attention: bool,

    pub fn deinit(self: *Item, allocator: Allocator) void {
        allocator.free(self.title);
        allocator.free(self.link);
        allocator.free(self.pub_date);
        allocator.free(self.guid);
        allocator.free(self.summary);
        self.* = undefined;
    }
};

fn containsTagValue(xml: []const u8, tag_open: []const u8, tag_close: []const u8) ?[]const u8 {
    const start_idx = mem.indexOf(u8, xml, tag_open) orelse return null;
    const after_open = xml[start_idx + tag_open.len ..];
    // Handle optional attributes on tags like <guid isPermaLink="false">
    const content_start = if (mem.endsWith(u8, tag_open, ">"))
        after_open
    else blk: {
        const gt = mem.indexOfScalar(u8, after_open, '>') orelse return null;
        break :blk after_open[gt + 1 ..];
    };
    const end_idx = mem.indexOf(u8, content_start, tag_close) orelse return null;
    return mem.trim(u8, content_start[0..end_idx], " \t\r\n");
}

fn decodeEntitiesPass(allocator: Allocator, raw: []const u8) ![]u8 {
    var decoded: std.ArrayList(u8) = .empty;
    errdefer decoded.deinit(allocator);

    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            if (mem.indexOfScalarPos(u8, raw, i + 1, ';')) |semi| {
                const ent = raw[i + 1 .. semi];
                if (semi - i <= 10) {
                    if (mem.eql(u8, ent, "amp")) {
                        try decoded.append(allocator, '&');
                        i = semi + 1;
                        continue;
                    } else if (mem.eql(u8, ent, "lt")) {
                        try decoded.append(allocator, '<');
                        i = semi + 1;
                        continue;
                    } else if (mem.eql(u8, ent, "gt")) {
                        try decoded.append(allocator, '>');
                        i = semi + 1;
                        continue;
                    } else if (mem.eql(u8, ent, "quot")) {
                        try decoded.append(allocator, '"');
                        i = semi + 1;
                        continue;
                    } else if (mem.eql(u8, ent, "apos") or mem.eql(u8, ent, "#39")) {
                        try decoded.append(allocator, '\'');
                        i = semi + 1;
                        continue;
                    } else if (mem.eql(u8, ent, "nbsp")) {
                        try decoded.append(allocator, ' ');
                        i = semi + 1;
                        continue;
                    } else if (mem.startsWith(u8, ent, "#x") or mem.startsWith(u8, ent, "#X")) {
                        if (std.fmt.parseInt(u21, ent[2..], 16) catch null) |cp| {
                            var ubuf: [4]u8 = undefined;
                            const n = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                            if (n > 0) {
                                try decoded.appendSlice(allocator, ubuf[0..n]);
                                i = semi + 1;
                                continue;
                            }
                        }
                    } else if (mem.startsWith(u8, ent, "#")) {
                        if (std.fmt.parseInt(u21, ent[1..], 10) catch null) |cp| {
                            var ubuf: [4]u8 = undefined;
                            const n = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                            if (n > 0) {
                                try decoded.appendSlice(allocator, ubuf[0..n]);
                                i = semi + 1;
                                continue;
                            }
                        }
                    }
                }
            }
        }
        try decoded.append(allocator, raw[i]);
        i += 1;
    }
    return try decoded.toOwnedSlice(allocator);
}

/// Decode XML/HTML entities (twice when `strip_html` is true to handle entity-escaped HTML in RSS `<description>`)
/// and collapse whitespace into a compact single-line string.
pub fn decodeAndStripHtml(allocator: Allocator, raw: []const u8, max_len: usize, strip_html: bool) ![]u8 {
    const xml_unescaped = try decodeEntitiesPass(allocator, raw);
    defer allocator.free(xml_unescaped);

    var stripped: std.ArrayList(u8) = .empty;
    defer stripped.deinit(allocator);
    if (strip_html) {
        var in_tag = false;
        var j: usize = 0;
        while (j < xml_unescaped.len) : (j += 1) {
            const ch = xml_unescaped[j];
            if (ch == '<' and !in_tag and j + 1 < xml_unescaped.len and
                (std.ascii.isAlphabetic(xml_unescaped[j + 1]) or xml_unescaped[j + 1] == '/' or xml_unescaped[j + 1] == '!'))
            {
                in_tag = true;
                try stripped.append(allocator, ' ');
                continue;
            }
            if (in_tag) {
                if (ch == '>') in_tag = false;
                continue;
            }
            try stripped.append(allocator, ch);
        }
    } else {
        try stripped.appendSlice(allocator, xml_unescaped);
    }

    const final_text = if (strip_html) try decodeEntitiesPass(allocator, stripped.items) else stripped.items;
    defer if (strip_html) allocator.free(final_text);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var prev_space = true;
    var truncated = false;
    for (final_text) |ch| {
        const is_ws = ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
        if (is_ws) {
            if (!prev_space and out.items.len > 0 and out.items.len < max_len) {
                try out.append(allocator, ' ');
                prev_space = true;
            }
            continue;
        }
        if (out.items.len >= max_len) {
            truncated = true;
            break;
        }
        try out.append(allocator, ch);
        prev_space = false;
    }
    if (truncated and out.items.len > 0) {
        var back: usize = out.items.len;
        while (back > 0 and (out.items[back - 1] & 0xC0) == 0x80) back -= 1;
        if (back > 0 and out.items[back - 1] >= 0xC0) {
            const need = std.unicode.utf8ByteSequenceLength(out.items[back - 1]) catch 1;
            if (out.items.len - (back - 1) < need) out.shrinkRetainingCapacity(back - 1);
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
    return try out.toOwnedSlice(allocator);
}

fn containsLower(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    const end = haystack.len - needle.len + 1;
    outer: while (i < end) : (i += 1) {
        for (needle, 0..) |ch, j| {
            if (std.ascii.toLower(haystack[i + j]) != ch) continue :outer;
        }
        return true;
    }
    return false;
}

pub fn detectNeedsAttention(title: []const u8, summary: []const u8) bool {
    const keywords = [_][]const u8{
        "manual intervention",
        "requires manual",
        "to be replaced by",
        "has been replaced",
        "immediately",
        "remote code execution",
        "man-in-the-middle",
        "cve-",
        "breaking change",
        "malicious",
    };
    for (keywords) |kw| {
        if (containsLower(title, kw) or containsLower(summary, kw)) return true;
    }
    return false;
}

/// Pure-Zig RSS parser extracting up to `max_items` `<item>` entries.
pub fn parseRss(allocator: Allocator, xml: []const u8, max_items: usize) ![]Item {
    var items: std.ArrayList(Item) = .empty;
    errdefer {
        for (items.items) |*it| it.deinit(allocator);
        items.deinit(allocator);
    }

    var cursor: usize = 0;
    while (items.items.len < max_items) {
        const start = mem.indexOfPos(u8, xml, cursor, "<item>") orelse break;
        const end = mem.indexOfPos(u8, xml, start, "</item>") orelse break;
        const chunk = xml[start + "<item>".len .. end];
        cursor = end + "</item>".len;

        const raw_title = containsTagValue(chunk, "<title>", "</title>") orelse continue;
        const raw_link = containsTagValue(chunk, "<link>", "</link>") orelse "";
        const raw_date = containsTagValue(chunk, "<pubDate>", "</pubDate>") orelse "";
        const raw_guid = containsTagValue(chunk, "<guid", "</guid>") orelse raw_link;
        const raw_desc = containsTagValue(chunk, "<description>", "</description>") orelse "";

        const title = try decodeAndStripHtml(allocator, raw_title, 200, false);
        errdefer allocator.free(title);
        const link = try allocator.dupe(u8, raw_link);
        errdefer allocator.free(link);
        const pub_date = try allocator.dupe(u8, raw_date);
        errdefer allocator.free(pub_date);
        const guid = try allocator.dupe(u8, raw_guid);
        errdefer allocator.free(guid);
        const summary = try decodeAndStripHtml(allocator, raw_desc, 220, true);
        errdefer allocator.free(summary);

        try items.append(allocator, .{
            .title = title,
            .link = link,
            .pub_date = pub_date,
            .guid = guid,
            .summary = summary,
            .needs_attention = detectNeedsAttention(title, summary),
        });
    }
    return try items.toOwnedSlice(allocator);
}

fn loadSeenGuid(allocator: Allocator, io: Io, cache_dir: []const u8) ?[]u8 {
    const p = Dir.path.join(allocator, &.{ cache_dir, seen_filename }) catch return null;
    defer allocator.free(p);
    const bytes = Dir.cwd().readFileAlloc(io, p, allocator, .limited(4096)) catch return null;
    defer allocator.free(bytes);
    const trimmed = mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return null;
    return allocator.dupe(u8, trimmed) catch null;
}

fn saveSeenGuid(allocator: Allocator, io: Io, cache_dir: []const u8, guid: []const u8) !void {
    try Dir.cwd().createDirPath(io, cache_dir);
    const p = try Dir.path.join(allocator, &.{ cache_dir, seen_filename });
    defer allocator.free(p);
    var f = try Dir.createFileAbsolute(io, p, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, guid);
    try f.writeStreamingAll(io, "\n");
}

fn fileAgeSecs(io: Io, path: []const u8) ?i64 {
    const st = Dir.cwd().statFile(io, path, .{}) catch return null;
    const now = AurIndex.nowUnix();
    const mtime_sec: i64 = @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_s));
    return @max(0, now - mtime_sec);
}

pub fn fetchOrLoadCached(
    allocator: Allocator,
    io: Io,
    cache_dir: []const u8,
    force_refresh: bool,
    max_items: usize,
) ![]Item {
    const cache_path = try Dir.path.join(allocator, &.{ cache_dir, cache_filename });
    defer allocator.free(cache_path);

    const age = fileAgeSecs(io, cache_path);
    const cache_fresh = !force_refresh and age != null and age.? < default_ttl_secs;

    if (!cache_fresh) {
        if (http.get(allocator, feed_url, .{
            .timeout_secs = 8,
            .max_bytes = 512 * 1024,
        })) |resp_val| {
            var resp = resp_val;
            defer resp.deinit(allocator);
            if (resp.meta.status >= 200 and resp.meta.status < 300 and resp.body.len > 0) {
                Dir.cwd().createDirPath(io, cache_dir) catch {};
                const tmp_path = std.fmt.allocPrint(allocator, "{s}.tmp", .{cache_path}) catch null;
                defer if (tmp_path) |t| allocator.free(t);
                if (tmp_path) |tp| {
                    if (Dir.createFileAbsolute(io, tp, .{})) |f_val| {
                        var f = f_val;
                        f.writeStreamingAll(io, resp.body) catch {};
                        f.close(io);
                        Dir.renameAbsolute(tp, cache_path, io) catch {};
                    } else |_| {}
                }
                return try parseRss(allocator, resp.body, max_items);
            }
        } else |_| {}
    }

    // Fallback to cached RSS XML (offline-safe).
    const xml = Dir.cwd().readFileAlloc(io, cache_path, allocator, .limited(512 * 1024)) catch
        return try allocator.alloc(Item, 0);
    defer allocator.free(xml);
    return try parseRss(allocator, xml, max_items);
}

fn filterUnread(items: []const Item, seen_guid: ?[]const u8) usize {
    const seen = seen_guid orelse return items.len;
    for (items, 0..) |it, idx| {
        if (mem.eql(u8, it.guid, seen)) return idx;
    }
    return items.len;
}

pub fn printUnreadBanner(
    allocator: Allocator,
    io: Io,
    cfg: *const Config,
    pal: ui.Palette,
    stderr: *Io.Writer,
) void {
    const items = fetchOrLoadCached(allocator, io, cfg.cache_dir, false, 10) catch return;
    defer {
        for (items) |*it| it.deinit(allocator);
        allocator.free(items);
    }
    if (items.len == 0) return;
    const seen = loadSeenGuid(allocator, io, cfg.cache_dir);
    defer if (seen) |s| allocator.free(s);
    const unread = filterUnread(items, seen);
    if (unread == 0) return;

    const show = @min(unread, 3);
    stderr.print("\n{s}::{s} {s}Arch News:{s} {d} unread item(s)\n", .{
        pal.yellow, pal.reset, pal.bold, pal.reset, unread,
    }) catch return;
    for (items[0..show]) |it| {
        const badge = if (it.needs_attention) " [ACTION]" else "";
        const bcol = if (it.needs_attention) pal.red else pal.dim;
        stderr.print("   • {s}", .{pal.bold}) catch return;
        ui.writeSanitized(stderr, it.title) catch return;
        stderr.print("{s}{s}{s}\n", .{ pal.reset, bcol, badge }) catch return;
        stderr.print("{s}", .{pal.reset}) catch return;
    }
    stderr.print("   {s}Run `zap news` to read details or `zap news --mark-read` to silence.{s}\n\n", .{ pal.dim, pal.reset }) catch {};
    stderr.flush() catch {};
}

fn writeJsonStr(w: *Io.Writer, s: []const u8) !void {
    try std.json.Stringify.value(s, .{}, w);
}

pub fn runNews(
    allocator: Allocator,
    io: Io,
    cfg: *const Config,
    show_all: bool,
    mark_read: bool,
    force_refresh: bool,
    as_json: bool,
    pal: ui.Palette,
    stdout: *Io.Writer,
) !void {
    const items = try fetchOrLoadCached(allocator, io, cfg.cache_dir, force_refresh, 20);
    defer {
        for (items) |*it| it.deinit(allocator);
        allocator.free(items);
    }

    const seen = loadSeenGuid(allocator, io, cfg.cache_dir);
    defer if (seen) |s| allocator.free(s);
    const unread_count = filterUnread(items, seen);
    const slice = if (show_all) items else items[0..unread_count];

    if (mark_read and items.len > 0) {
        try saveSeenGuid(allocator, io, cfg.cache_dir, items[0].guid);
    }

    if (as_json) {
        try stdout.writeByte('[');
        for (slice, 0..) |it, i| {
            if (i > 0) try stdout.writeByte(',');
            try stdout.writeAll("{\"title\":");
            try writeJsonStr(stdout, it.title);
            try stdout.writeAll(",\"link\":");
            try writeJsonStr(stdout, it.link);
            try stdout.writeAll(",\"pub_date\":");
            try writeJsonStr(stdout, it.pub_date);
            try stdout.writeAll(",\"summary\":");
            try writeJsonStr(stdout, it.summary);
            try stdout.print(",\"needs_attention\":{},\"unread\":{}}}", .{ it.needs_attention, i < unread_count });
        }
        try stdout.writeAll("]\n");
        return;
    }

    try ui.boxHeader(stdout, pal, "Arch Linux News", "https://archlinux.org/news/");
    if (slice.len == 0) {
        try stdout.print("  {s}✓ All caught up — no unread Arch News items.{s}\n", .{ pal.green, pal.reset });
        try stdout.print("  {s}Pass `--all` to browse recent announcements.{s}\n\n", .{ pal.dim, pal.reset });
        return;
    }

    for (slice, 0..) |it, idx| {
        const is_unread = idx < unread_count;
        const badge = if (it.needs_attention)
            " [ACTION]"
        else if (is_unread)
            " [NEW]"
        else
            "";
        const bcol = if (it.needs_attention) pal.red else pal.mint;
        try stdout.print("  {s}", .{pal.bold});
        try ui.writeSanitized(stdout, it.title);
        try stdout.print("{s}{s}{s}{s}\n", .{ pal.reset, bcol, badge, pal.reset });
        if (it.pub_date.len > 0) {
            const short_date = if (it.pub_date.len > 16) it.pub_date[0..16] else it.pub_date;
            try stdout.print("    {s}{s} · ", .{ pal.dim, short_date });
            try ui.writeSanitized(stdout, it.link);
            try stdout.print("{s}\n", .{pal.reset});
        }
        if (it.summary.len > 0) {
            try stdout.writeAll("    ");
            try ui.writeSanitized(stdout, it.summary);
            try stdout.writeByte('\n');
        }
        try stdout.writeByte('\n');
    }

    if (mark_read and items.len > 0) {
        try stdout.print("  {s}Marked {d} item(s) as read.{s}\n\n", .{ pal.green, items.len, pal.reset });
    } else if (unread_count > 0) {
        try stdout.print("  {s}Run `zap news --mark-read` after reading to silence alerts.{s}\n\n", .{ pal.dim, pal.reset });
    }
}

test "parseRss decodes entities, strips HTML, and detects attention items" {
    const testing = std.testing;
    const sample =
        \\<?xml version="1.0"?>
        \\<rss><channel>
        \\<item>
        \\<title>Mkinitcpio &gt;=42 requires manual intervention</title>
        \\<link>https://archlinux.org/news/mkinitcpio-42/</link>
        \\<description>&lt;p&gt;Check &lt;code&gt;TPM2&lt;/code&gt; &amp;amp; re-enroll.&lt;/p&gt;</description>
        \\<pubDate>Tue, 22 Sep 2026 09:09:27 +0000</pubDate>
        \\<guid isPermaLink="false">tag:archlinux.org,2026-09-22:/news/mkinitcpio-42/</guid>
        \\</item>
        \\<item>
        \\<title>Delays in onboarding</title>
        \\<link>https://archlinux.org/news/delays/</link>
        \\<description>&lt;p&gt;Just a status update.&lt;/p&gt;</description>
        \\<pubDate>Tue, 08 Dec 2026 15:42:33 +0000</pubDate>
        \\<guid isPermaLink="false">tag:archlinux.org,2026-12-08:/news/delays/</guid>
        \\</item>
        \\</channel></rss>
    ;
    const items = try parseRss(testing.allocator, sample, 10);
    defer {
        for (items) |*it| it.deinit(testing.allocator);
        testing.allocator.free(items);
    }
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("Mkinitcpio >=42 requires manual intervention", items[0].title);
    try testing.expectEqualStrings("Check TPM2 & re-enroll.", items[0].summary);
    try testing.expect(items[0].needs_attention);
    try testing.expect(!items[1].needs_attention);
    try testing.expectEqual(@as(usize, 1), filterUnread(items, "tag:archlinux.org,2026-12-08:/news/delays/"));
}
