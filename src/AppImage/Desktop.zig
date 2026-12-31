//! Safe desktop entry, icon, and ~/.local/bin symlink integration for AppImages.
//! Prefers `unsquashfs` at the parsed SquashFS offset (no execution of AppImage runtime).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const Config = @import("../Config.zig");

pub const Integration = struct {
    symlink_path: []const u8,
    desktop_path: []const u8,
    icon_path: []const u8,
    desktop_name: []const u8,

    pub fn deinit(self: *Integration, allocator: Allocator) void {
        allocator.free(self.symlink_path);
        allocator.free(self.desktop_path);
        if (self.icon_path.len > 0) allocator.free(self.icon_path);
        allocator.free(self.desktop_name);
        self.* = undefined;
    }
};

pub fn rewriteDesktop(
    allocator: Allocator,
    src_desktop: []const u8,
    appimage_path: []const u8,
    icon_value: []const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var wrote_exec = false;
    var wrote_try_exec = false;
    var wrote_icon = false;
    var in_entry = false;

    const escaped_exec = try std.fmt.allocPrint(allocator, "\"{s}\" %U", .{appimage_path});
    defer allocator.free(escaped_exec);

    var lines = mem.splitScalar(u8, src_desktop, '\n');
    while (lines.next()) |raw| {
        const line = mem.trimEnd(u8, raw, "\r");
        if (mem.startsWith(u8, line, "[")) {
            if (in_entry) {
                if (!wrote_exec) try appendKv(allocator, &out, "Exec", escaped_exec);
                if (!wrote_try_exec) try appendKv(allocator, &out, "TryExec", appimage_path);
                if (!wrote_icon and icon_value.len > 0) try appendKv(allocator, &out, "Icon", icon_value);
                try appendKv(allocator, &out, "X-Zap-Managed", "true");
                wrote_exec = true;
                wrote_try_exec = true;
                wrote_icon = true;
            }
            in_entry = mem.eql(u8, mem.trim(u8, line, " \t"), "[Desktop Entry]");
            try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
            continue;
        }
        if (in_entry and mem.startsWith(u8, line, "Exec=")) {
            if (!wrote_exec) {
                try appendKv(allocator, &out, "Exec", escaped_exec);
                wrote_exec = true;
            }
            continue;
        }
        if (in_entry and mem.startsWith(u8, line, "TryExec=")) {
            if (!wrote_try_exec) {
                try appendKv(allocator, &out, "TryExec", appimage_path);
                wrote_try_exec = true;
            }
            continue;
        }
        if (in_entry and mem.startsWith(u8, line, "Icon=")) {
            if (!wrote_icon and icon_value.len > 0) {
                try appendKv(allocator, &out, "Icon", icon_value);
                wrote_icon = true;
            }
            continue;
        }
        if (in_entry and mem.startsWith(u8, line, "X-Zap-Managed=")) continue;
        try out.appendSlice(allocator, line);
        try out.append(allocator, '\n');
    }
    if (in_entry) {
        if (!wrote_exec) try appendKv(allocator, &out, "Exec", escaped_exec);
        if (!wrote_try_exec) try appendKv(allocator, &out, "TryExec", appimage_path);
        if (!wrote_icon and icon_value.len > 0) try appendKv(allocator, &out, "Icon", icon_value);
        try appendKv(allocator, &out, "X-Zap-Managed", "true");
    }
    return try out.toOwnedSlice(allocator);
}

fn appendKv(allocator: Allocator, out: *std.ArrayList(u8), key: []const u8, val: []const u8) !void {
    try out.appendSlice(allocator, key);
    try out.append(allocator, '=');
    try out.appendSlice(allocator, val);
    try out.append(allocator, '\n');
}

pub fn integrate(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    id: []const u8,
    display_name: []const u8,
    appimage_path: []const u8,
    squashfs_offset: u64,
    allow_runtime_extract: bool,
    stderr: *Io.Writer,
) !Integration {
    try Dir.cwd().createDirPath(io, cfg.bin_dir);
    try Dir.cwd().createDirPath(io, cfg.apps_dir);
    const icons_dir = try Dir.path.join(allocator, &.{ cfg.data_dir, "icons" });
    defer allocator.free(icons_dir);
    try Dir.cwd().createDirPath(io, icons_dir);

    // 1. Symlink into ~/.local/bin/<id>
    const symlink_path = try Dir.path.join(allocator, &.{ cfg.bin_dir, id });
    errdefer allocator.free(symlink_path);
    Dir.deleteFileAbsolute(io, symlink_path) catch {};
    try Dir.symLinkAbsolute(io, appimage_path, symlink_path, .{});

    // 2. Safely extract .desktop and icon into isolated temp dir.
    const tmp_root = try std.fmt.allocPrint(allocator, "{s}/extract-{s}", .{ cfg.cache_dir, id });
    defer allocator.free(tmp_root);
    defer Dir.cwd().deleteTree(io, tmp_root) catch {};
    Dir.cwd().deleteTree(io, tmp_root) catch {};
    try Dir.cwd().createDirPath(io, tmp_root);

    const extracted = extractMetadata(
        allocator,
        io,
        environ_map,
        appimage_path,
        squashfs_offset,
        tmp_root,
        allow_runtime_extract,
        stderr,
    );

    var desktop_text: ?[]u8 = null;
    defer if (desktop_text) |d| allocator.free(d);
    var saved_icon_path: []const u8 = "";
    errdefer if (saved_icon_path.len > 0) allocator.free(saved_icon_path);
    var parsed_name: ?[]u8 = null;
    defer if (parsed_name) |n| allocator.free(n);

    if (extracted) {
        if (findFileWithExt(allocator, io, tmp_root, ".desktop")) |desk_src| {
            defer allocator.free(desk_src);
            if (Dir.cwd().readFileAlloc(io, desk_src, allocator, .limited(256 * 1024))) |raw| {
                defer allocator.free(raw);
                // Grab Name= if present
                var lines = mem.splitScalar(u8, raw, '\n');
                while (lines.next()) |line| {
                    if (mem.startsWith(u8, line, "Name=")) {
                        const val = mem.trim(u8, line["Name=".len..], " \t\r");
                        if (val.len > 0) {
                            parsed_name = try allocator.dupe(u8, val);
                            break;
                        }
                    }
                }
                desktop_text = try allocator.dupe(u8, raw);
            } else |_| {}
        }

        const icon_src = findFileWithExt(allocator, io, tmp_root, ".svg") orelse
            findFileWithExt(allocator, io, tmp_root, ".png") orelse
            findExactFile(allocator, io, tmp_root, ".DirIcon");
        if (icon_src) |src| {
            defer allocator.free(src);
            const ext = if (mem.endsWith(u8, src, ".svg")) ".svg" else ".png";
            const dst = try std.fmt.allocPrint(allocator, "{s}/{s}{s}", .{ icons_dir, id, ext });
            errdefer allocator.free(dst);
            if (Dir.cwd().readFileAlloc(io, src, allocator, .limited(4 * 1024 * 1024))) |icon_bytes| {
                defer allocator.free(icon_bytes);
                var f = try Dir.createFileAbsolute(io, dst, .{});
                defer f.close(io);
                try f.writeStreamingAll(io, icon_bytes);
                saved_icon_path = dst;
            } else |_| {
                allocator.free(dst);
            }
        }
    }

    const final_desktop_name = parsed_name orelse display_name;
    const base_desktop = desktop_text orelse try std.fmt.allocPrint(
        allocator,
        "[Desktop Entry]\nType=Application\nName={s}\nCategories=Utility;\nTerminal=false\n",
        .{final_desktop_name},
    );
    defer if (desktop_text == null) allocator.free(base_desktop);

    const rewritten = try rewriteDesktop(allocator, base_desktop, appimage_path, saved_icon_path);
    defer allocator.free(rewritten);

    const desktop_path = try std.fmt.allocPrint(allocator, "{s}/zap-{s}.desktop", .{ cfg.apps_dir, id });
    errdefer allocator.free(desktop_path);
    {
        var f = try Dir.createFileAbsolute(io, desktop_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, rewritten);
    }

    // Best-effort refresh desktop database if tool exists (never fail install).
    if (std.process.run(allocator, io, .{
        .argv = &.{ "update-desktop-database", cfg.apps_dir },
        .environ_map = environ_map,
    })) |res| {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    } else |_| {}

    return .{
        .symlink_path = symlink_path,
        .desktop_path = desktop_path,
        .icon_path = saved_icon_path,
        .desktop_name = try allocator.dupe(u8, final_desktop_name),
    };
}

fn extractMetadata(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    appimage_path: []const u8,
    squashfs_offset: u64,
    dest_dir: []const u8,
    allow_runtime_extract: bool,
    stderr: *Io.Writer,
) bool {
    // Prefer unsquashfs (never runs the untrusted AppImage runtime).
    if (squashfs_offset > 0) {
        const off_str = std.fmt.allocPrint(allocator, "{d}", .{squashfs_offset}) catch return false;
        defer allocator.free(off_str);
        if (std.process.run(allocator, io, .{
            .argv = &.{ "unsquashfs", "-no-progress", "-o", off_str, "-d", dest_dir, appimage_path, "*.desktop", "*.svg", "*.png", ".DirIcon" },
            .environ_map = environ_map,
            .stdout_limit = .limited(256 * 1024),
            .stderr_limit = .limited(256 * 1024),
        })) |res| {
            defer allocator.free(res.stdout);
            defer allocator.free(res.stderr);
            if (res.term == .exited and res.term.exited == 0) return true;
        } else |_| {}
    }

    if (!allow_runtime_extract) return false;
    stderr.writeAll("note: unsquashfs unavailable; extracting .desktop/icon via --appimage-extract\n") catch {};
    stderr.flush() catch {};

    const res = std.process.run(allocator, io, .{
        .argv = &.{ appimage_path, "--appimage-extract", "*.desktop" },
        .cwd = .{ .path = dest_dir },
        .environ_map = environ_map,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch return false;
    allocator.free(res.stdout);
    allocator.free(res.stderr);
    const res2 = std.process.run(allocator, io, .{
        .argv = &.{ appimage_path, "--appimage-extract", ".DirIcon" },
        .cwd = .{ .path = dest_dir },
        .environ_map = environ_map,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch return false;
    allocator.free(res2.stdout);
    allocator.free(res2.stderr);
    return res.term == .exited and res.term.exited == 0;
}

fn findFileWithExt(allocator: Allocator, io: Io, root: []const u8, ext: []const u8) ?[]u8 {
    // Check root and squashfs-root subdir.
    const candidates = [_][]const u8{ root, "" };
    for (candidates, 0..) |sub, idx| {
        const dir_path = if (idx == 0)
            allocator.dupe(u8, sub) catch return null
        else
            Dir.path.join(allocator, &.{ root, "squashfs-root" }) catch return null;
        defer allocator.free(dir_path);

        var dir = Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (std.ascii.endsWithIgnoreCase(entry.name, ext)) {
                return Dir.path.join(allocator, &.{ dir_path, entry.name }) catch return null;
            }
        }
    }
    return null;
}

fn findExactFile(allocator: Allocator, io: Io, root: []const u8, name: []const u8) ?[]u8 {
    const p1 = Dir.path.join(allocator, &.{ root, name }) catch return null;
    if (Dir.accessAbsolute(io, p1, .{})) |_| return p1 else |_| allocator.free(p1);
    const p2 = Dir.path.join(allocator, &.{ root, "squashfs-root", name }) catch return null;
    if (Dir.accessAbsolute(io, p2, .{})) |_| return p2 else |_| allocator.free(p2);
    return null;
}

pub fn removeFiles(io: Io, file_path: []const u8, symlink_path: []const u8, desktop_path: []const u8, icon_path: []const u8) void {
    if (file_path.len > 0) Dir.deleteFileAbsolute(io, file_path) catch {};
    if (symlink_path.len > 0) Dir.deleteFileAbsolute(io, symlink_path) catch {};
    if (desktop_path.len > 0) Dir.deleteFileAbsolute(io, desktop_path) catch {};
    if (icon_path.len > 0) Dir.deleteFileAbsolute(io, icon_path) catch {};
}

test "rewriteDesktop replaces Exec, TryExec, Icon and tags X-Zap-Managed" {
    const testing = std.testing;
    const src =
        \\[Desktop Entry]
        \\Name=Sample App
        \\Exec=sample %F
        \\Icon=sample
        \\Type=Application
        \\
    ;
    const out = try rewriteDesktop(testing.allocator, src, "/home/u/.local/share/zap/appimages/sample.AppImage", "/home/u/.local/share/zap/icons/sample.png");
    defer testing.allocator.free(out);
    try testing.expect(mem.indexOf(u8, out, "Exec=\"/home/u/.local/share/zap/appimages/sample.AppImage\" %U") != null);
    try testing.expect(mem.indexOf(u8, out, "TryExec=/home/u/.local/share/zap/appimages/sample.AppImage") != null);
    try testing.expect(mem.indexOf(u8, out, "Icon=/home/u/.local/share/zap/icons/sample.png") != null);
    try testing.expect(mem.indexOf(u8, out, "X-Zap-Managed=true") != null);
}
