//! JSON registry for zap-managed AppImages (~/.local/share/zap/appimages.json).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;

const Registry = @This();

pub const SourceKind = enum {
    local,
    url,
    github,
    hub,
};

pub const Entry = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    source: SourceKind,
    source_ref: []const u8,
    asset_name: []const u8 = "",
    update_info: []const u8 = "",
    etag: []const u8 = "",
    last_modified: []const u8 = "",
    sha256: []const u8 = "",
    file_path: []const u8,
    symlink_path: []const u8 = "",
    desktop_path: []const u8 = "",
    icon_path: []const u8 = "",
    size_bytes: u64 = 0,
    installed_at: i64 = 0,
    prev_version: []const u8 = "",
    prev_sha256: []const u8 = "",
    prev_size_bytes: u64 = 0,
    backup_path: []const u8 = "",

    pub fn deinit(self: *Entry, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.version);
        allocator.free(self.source_ref);
        if (self.asset_name.len > 0) allocator.free(self.asset_name);
        if (self.update_info.len > 0) allocator.free(self.update_info);
        if (self.etag.len > 0) allocator.free(self.etag);
        if (self.last_modified.len > 0) allocator.free(self.last_modified);
        if (self.sha256.len > 0) allocator.free(self.sha256);
        allocator.free(self.file_path);
        if (self.symlink_path.len > 0) allocator.free(self.symlink_path);
        if (self.desktop_path.len > 0) allocator.free(self.desktop_path);
        if (self.icon_path.len > 0) allocator.free(self.icon_path);
        if (self.prev_version.len > 0) allocator.free(self.prev_version);
        if (self.prev_sha256.len > 0) allocator.free(self.prev_sha256);
        if (self.backup_path.len > 0) allocator.free(self.backup_path);
        self.* = undefined;
    }
};

entries: std.ArrayList(Entry) = .empty,
allocator: Allocator,

pub const registry_filename = "appimages.json";

pub fn init(allocator: Allocator) Registry {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Registry) void {
    for (self.entries.items) |*e| e.deinit(self.allocator);
    self.entries.deinit(self.allocator);
    self.* = undefined;
}

/// Strictly validate AppImage IDs so they can never escape managed directories.
pub fn isSafeId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    if (mem.eql(u8, id, ".") or mem.eql(u8, id, "..")) return false;
    if (mem.indexOf(u8, id, "..") != null) return false;
    for (id) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.';
        if (!ok) return false;
    }
    return true;
}

pub fn slugifyId(allocator: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var s = raw;
    if (std.ascii.endsWithIgnoreCase(s, ".appimage")) {
        s = s[0 .. s.len - ".appimage".len];
    }
    if (mem.lastIndexOfScalar(u8, s, '/')) |idx| s = s[idx + 1 ..];

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var prev_dash = false;
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_') {
            try out.append(allocator, std.ascii.toLower(ch));
            prev_dash = false;
        } else if (!prev_dash and out.items.len > 0) {
            try out.append(allocator, '-');
            prev_dash = true;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') {
        _ = out.pop();
    }
    if (out.items.len == 0) try out.appendSlice(allocator, "app");
    if (out.items.len > 64) out.shrinkRetainingCapacity(64);
    return try out.toOwnedSlice(allocator);
}

pub fn findIndex(self: *const Registry, id: []const u8) ?usize {
    for (self.entries.items, 0..) |e, i| {
        if (mem.eql(u8, e.id, id)) return i;
    }
    return null;
}

pub fn find(self: *const Registry, id: []const u8) ?*const Entry {
    const idx = self.findIndex(id) orelse return null;
    return &self.entries.items[idx];
}

pub fn upsert(self: *Registry, entry: Entry) Allocator.Error!void {
    if (self.findIndex(entry.id)) |idx| {
        self.entries.items[idx].deinit(self.allocator);
        self.entries.items[idx] = entry;
    } else {
        try self.entries.append(self.allocator, entry);
    }
}

pub fn remove(self: *Registry, id: []const u8) ?Entry {
    const idx = self.findIndex(id) orelse return null;
    return self.entries.orderedRemove(idx);
}

fn dupeOpt(allocator: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (s.len == 0) return "";
    return try allocator.dupe(u8, s);
}

pub fn load(allocator: Allocator, io: Io, data_dir: []const u8) !Registry {
    var reg = Registry.init(allocator);
    errdefer reg.deinit();

    const path = try Dir.path.join(allocator, &.{ data_dir, registry_filename });
    defer allocator.free(path);
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch return reg;
    defer allocator.free(bytes);
    if (bytes.len == 0) return reg;

    const JsonEntry = struct {
        id: []const u8,
        name: []const u8,
        version: []const u8,
        source: SourceKind,
        source_ref: []const u8,
        asset_name: []const u8 = "",
        update_info: []const u8 = "",
        etag: []const u8 = "",
        last_modified: []const u8 = "",
        sha256: []const u8 = "",
        file_path: []const u8,
        symlink_path: []const u8 = "",
        desktop_path: []const u8 = "",
        icon_path: []const u8 = "",
        size_bytes: u64 = 0,
        installed_at: i64 = 0,
        prev_version: []const u8 = "",
        prev_sha256: []const u8 = "",
        prev_size_bytes: u64 = 0,
        backup_path: []const u8 = "",
    };

    const parsed = try std.json.parseFromSlice([]JsonEntry, allocator, bytes, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    for (parsed.value) |je| {
        if (!isSafeId(je.id)) continue;
        try reg.entries.append(allocator, .{
            .id = try allocator.dupe(u8, je.id),
            .name = try allocator.dupe(u8, je.name),
            .version = try allocator.dupe(u8, je.version),
            .source = je.source,
            .source_ref = try allocator.dupe(u8, je.source_ref),
            .asset_name = try dupeOpt(allocator, je.asset_name),
            .update_info = try dupeOpt(allocator, je.update_info),
            .etag = try dupeOpt(allocator, je.etag),
            .last_modified = try dupeOpt(allocator, je.last_modified),
            .sha256 = try dupeOpt(allocator, je.sha256),
            .file_path = try allocator.dupe(u8, je.file_path),
            .symlink_path = try dupeOpt(allocator, je.symlink_path),
            .desktop_path = try dupeOpt(allocator, je.desktop_path),
            .icon_path = try dupeOpt(allocator, je.icon_path),
            .size_bytes = je.size_bytes,
            .installed_at = je.installed_at,
            .prev_version = try dupeOpt(allocator, je.prev_version),
            .prev_sha256 = try dupeOpt(allocator, je.prev_sha256),
            .prev_size_bytes = je.prev_size_bytes,
            .backup_path = try dupeOpt(allocator, je.backup_path),
        });
    }
    return reg;
}

pub fn save(self: *const Registry, io: Io, data_dir: []const u8) !void {
    try Dir.cwd().createDirPath(io, data_dir);
    const path = try Dir.path.join(self.allocator, &.{ data_dir, registry_filename });
    defer self.allocator.free(path);
    const tmp_path = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{path});
    defer self.allocator.free(tmp_path);

    var out: std.Io.Writer.Allocating = .init(self.allocator);
    defer out.deinit();
    try std.json.Stringify.value(self.entries.items, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');

    {
        var f = try Dir.createFileAbsolute(io, tmp_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, out.written());
    }
    try Dir.renameAbsolute(tmp_path, path, io);
}

test "Registry round-trips JSON atomically and rejects unsafe IDs" {
    const testing = std.testing;
    try testing.expect(isSafeId("obsidian-1.7"));
    try testing.expect(!isSafeId("../evil"));
    try testing.expect(!isSafeId("a/b"));
    try testing.expect(!isSafeId(""));

    const slug = try slugifyId(testing.allocator, "My Cool App_1.2.AppImage");
    defer testing.allocator.free(slug);
    try testing.expectEqualStrings("my-cool-app_1-2", slug);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [Dir.max_path_bytes]u8 = undefined;
    const dir = pbuf[0..try tmp.dir.realPath(testing.io, &pbuf)];

    var reg = Registry.init(testing.allocator);
    defer reg.deinit();
    try reg.upsert(.{
        .id = try testing.allocator.dupe(u8, "demo"),
        .name = try testing.allocator.dupe(u8, "Demo App"),
        .version = try testing.allocator.dupe(u8, "1.0.0"),
        .source = .github,
        .source_ref = try testing.allocator.dupe(u8, "owner/demo"),
        .file_path = try testing.allocator.dupe(u8, "/tmp/demo.AppImage"),
        .size_bytes = 42,
        .installed_at = 1000,
    });
    try reg.save(testing.io, dir);

    var loaded = try Registry.load(testing.allocator, testing.io, dir);
    defer loaded.deinit();
    const item = loaded.find("demo").?;
    try testing.expectEqualStrings("1.0.0", item.version);
    try testing.expectEqual(SourceKind.github, item.source);
    try testing.expectEqualStrings("owner/demo", item.source_ref);
}
