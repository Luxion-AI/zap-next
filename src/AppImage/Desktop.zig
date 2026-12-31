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

pub fn isPathInsideDir(path: []const u8, dir: []const u8) bool {
    const clean_dir = mem.trimEnd(u8, dir, "/");
    if (clean_dir.len == 0 or path.len <= clean_dir.len + 1) return false;
    if (!mem.startsWith(u8, path, clean_dir)) return false;
    if (path[clean_dir.len] != '/') return false;
    var comps = mem.splitScalar(u8, path[clean_dir.len + 1 ..], '/');
    while (comps.next()) |comp| {
        if (mem.eql(u8, comp, "..")) return false;
    }
    return true;
}

fn escapeDesktopExecPath(allocator: Allocator, appimage_path: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    for (appimage_path) |ch| {
        switch (ch) {
            '\\', '"', '`', '$' => {
                try out.append(allocator, '\\');
                try out.append(allocator, ch);
            },
            '%' => try out.appendSlice(allocator, "%%"),
            '\r', '\n' => {},
            else => try out.append(allocator, ch),
        }
    }
    try out.appendSlice(allocator, "\" %U");
    return try out.toOwnedSlice(allocator);
}

fn stripControls(allocator: Allocator, val: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (val) |ch| {
        if (ch < 0x20 or ch == 0x7f) continue;
        try out.append(allocator, ch);
    }
    return try out.toOwnedSlice(allocator);
}

fn isAllowedDesktopKey(key: []const u8) bool {
    const allowed = [_][]const u8{
        "Type",
        "Name",
        "GenericName",
        "Comment",
        "Categories",
        "MimeType",
        "Terminal",
        "StartupWMClass",
        "StartupNotify",
        "Keywords",
        "NoDisplay",
    };
    for (allowed) |a| {
        if (mem.eql(u8, key, a)) return true;
    }
    return false;
}

/// Rebuild a safe `[Desktop Entry]` strictly from allowlisted metadata keys.
/// Drops `[Desktop Action ...]` sections, `DBusActivatable`, `Path`, and untrusted `Exec=` lines.
pub fn rewriteDesktop(
    allocator: Allocator,
    src_desktop: []const u8,
    appimage_path: []const u8,
    icon_value: []const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "[Desktop Entry]\n");
    var in_entry = false;
    var wrote_type = false;

    var lines = mem.splitScalar(u8, src_desktop, '\n');
    while (lines.next()) |raw| {
        const line = mem.trimEnd(u8, raw, "\r");
        const trimmed = mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        if (trimmed[0] == '[') {
            in_entry = mem.eql(u8, trimmed, "[Desktop Entry]");
            continue;
        }
        if (!in_entry) continue;
        const eq = mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = mem.trim(u8, line[0..eq], " \t");
        const val_raw = mem.trim(u8, line[eq + 1 ..], " \t");
        if (!isAllowedDesktopKey(key)) continue;
        const clean_val = try stripControls(allocator, val_raw);
        defer allocator.free(clean_val);
        if (mem.eql(u8, key, "Type")) {
            if (wrote_type) continue;
            wrote_type = true;
        }
        try appendKv(allocator, &out, key, clean_val);
    }

    if (!wrote_type) try appendKv(allocator, &out, "Type", "Application");
    const escaped_exec = try escapeDesktopExecPath(allocator, appimage_path);
    defer allocator.free(escaped_exec);
    const clean_try_exec = try stripControls(allocator, appimage_path);
    defer allocator.free(clean_try_exec);
    try appendKv(allocator, &out, "Exec", escaped_exec);
    try appendKv(allocator, &out, "TryExec", clean_try_exec);
    if (icon_value.len > 0) {
        const clean_icon = try stripControls(allocator, icon_value);
        defer allocator.free(clean_icon);
        try appendKv(allocator, &out, "Icon", clean_icon);
    }
    try appendKv(allocator, &out, "X-Zap-Managed", "true");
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

    // 1. Symlink into ~/.local/bin/<id> (never clobber non-zap user binaries!)
    const symlink_path = try Dir.path.join(allocator, &.{ cfg.bin_dir, id });
    errdefer allocator.free(symlink_path);
    if (Dir.cwd().statFile(io, symlink_path, .{ .follow_symlinks = false })) |st| {
        if (st.kind != .sym_link) return error.BinPathConflict;
        var rbuf: [Dir.max_path_bytes]u8 = undefined;
        const rlen = Dir.readLinkAbsolute(io, symlink_path, &rbuf) catch return error.BinPathConflict;
        if (!isPathInsideDir(rbuf[0..rlen], cfg.appimage_dir)) return error.BinPathConflict;
        Dir.deleteFileAbsolute(io, symlink_path) catch {};
    } else |_| {}
    try Dir.symLinkAbsolute(io, appimage_path, symlink_path, .{});

    // 2. Safely extract .desktop and icon into isolated unique temp dir.
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    const tmp_root = try std.fmt.allocPrint(allocator, "{s}/extract-{s}-{d}-{d}", .{ cfg.cache_dir, id, std.c.getpid(), ts.nsec });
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
            if (readRegularFileNoFollow(allocator, io, desk_src, 256 * 1024)) |raw| {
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
            if (readRegularFileNoFollow(allocator, io, src, 4 * 1024 * 1024)) |icon_bytes| {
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

    const raw_desktop_name = parsed_name orelse display_name;
    var clean_name_buf: std.ArrayList(u8) = .empty;
    defer clean_name_buf.deinit(allocator);
    for (raw_desktop_name) |ch| {
        if (ch == '\r' or ch == '\n') continue;
        try clean_name_buf.append(allocator, ch);
    }
    const final_desktop_name = clean_name_buf.items;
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

    // Prefer bubblewrap (bwrap) sandbox when unsquashfs is unavailable (no net, clean env, read-only host).
    var has_bwrap = false;
    if (environ_map.get("PATH")) |path_env| {
        var pit = mem.splitScalar(u8, path_env, ':');
        while (pit.next()) |d| {
            if (d.len == 0) continue;
            const cand = Dir.path.join(allocator, &.{ d, "bwrap" }) catch continue;
            defer allocator.free(cand);
            if (Dir.accessAbsolute(io, cand, .{})) |_| {
                has_bwrap = true;
                break;
            } else |_| {}
        }
    }

    if (!has_bwrap and !allow_runtime_extract) {
        stderr.writeAll("warning: neither `unsquashfs` nor `bwrap` is installed; skipping untrusted AppImage metadata extraction.\n") catch {};
        stderr.writeAll("         Install `squashfs-tools` (recommended) or `bubblewrap`, or pass `--allow-unsandboxed-extract`.\n") catch {};
        stderr.flush() catch {};
        return false;
    }

    const extract_argv_1: []const []const u8 = if (has_bwrap)
        &.{ "bwrap", "--unshare-net", "--unshare-pid", "--unshare-ipc", "--die-with-parent", "--new-session", "--clearenv", "--setenv", "PATH", "/usr/bin:/bin", "--setenv", "TMPDIR", "/tmp", "--ro-bind", "/usr", "/usr", "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib", "/lib64", "--symlink", "usr/bin", "/bin", "--ro-bind-try", "/etc/ld.so.cache", "/etc/ld.so.cache", "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--bind", dest_dir, dest_dir, "--ro-bind", appimage_path, appimage_path, "--chdir", dest_dir, "--", appimage_path, "--appimage-extract", "*.desktop" }
    else
        &.{ appimage_path, "--appimage-extract", "*.desktop" };
    const extract_argv_2: []const []const u8 = if (has_bwrap)
        &.{ "bwrap", "--unshare-net", "--unshare-pid", "--unshare-ipc", "--die-with-parent", "--new-session", "--clearenv", "--setenv", "PATH", "/usr/bin:/bin", "--setenv", "TMPDIR", "/tmp", "--ro-bind", "/usr", "/usr", "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib", "/lib64", "--symlink", "usr/bin", "/bin", "--ro-bind-try", "/etc/ld.so.cache", "/etc/ld.so.cache", "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--bind", dest_dir, dest_dir, "--ro-bind", appimage_path, appimage_path, "--chdir", dest_dir, "--", appimage_path, "--appimage-extract", ".DirIcon" }
    else
        &.{ appimage_path, "--appimage-extract", ".DirIcon" };

    if (has_bwrap) {
        stderr.writeAll("note: unsquashfs unavailable; extracting .desktop/icon inside bwrap sandbox (no net, clean env)\n") catch {};
    } else {
        stderr.writeAll("note: unsquashfs/bwrap unavailable; extracting .desktop/icon via --appimage-extract (--allow-unsandboxed-extract)\n") catch {};
    }
    stderr.flush() catch {};

    const res = std.process.run(allocator, io, .{
        .argv = extract_argv_1,
        .cwd = .{ .path = dest_dir },
        .environ_map = environ_map,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch return false;
    allocator.free(res.stdout);
    allocator.free(res.stderr);
    const res2 = std.process.run(allocator, io, .{
        .argv = extract_argv_2,
        .cwd = .{ .path = dest_dir },
        .environ_map = environ_map,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch return false;
    allocator.free(res2.stdout);
    allocator.free(res2.stderr);
    return res.term == .exited and res.term.exited == 0;
}

fn readRegularFileNoFollow(allocator: Allocator, io: Io, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try Dir.openFileAbsolute(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file) return error.NotRegularFile;
    if (st.size > max_bytes) return error.FileTooBig;
    var rbuf: [4096]u8 = undefined;
    var reader = file.reader(io, &rbuf);
    return try reader.interface.allocRemaining(allocator, .limited(max_bytes));
}

fn findFileWithExt(allocator: Allocator, io: Io, root: []const u8, ext: []const u8) ?[]u8 {
    // Check root and squashfs-root subdir; ignore symlinks to prevent reading host files.
    const candidates = [_][]const u8{ root, "" };
    for (candidates, 0..) |sub, idx| {
        const dir_path = if (idx == 0)
            allocator.dupe(u8, sub) catch return null
        else
            Dir.path.join(allocator, &.{ root, "squashfs-root" }) catch return null;
        defer allocator.free(dir_path);

        var dir = Dir.openDirAbsolute(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (std.ascii.endsWithIgnoreCase(entry.name, ext)) {
                return Dir.path.join(allocator, &.{ dir_path, entry.name }) catch return null;
            }
        }
    }
    return null;
}

fn findExactFile(allocator: Allocator, io: Io, root: []const u8, name: []const u8) ?[]u8 {
    const p1 = Dir.path.join(allocator, &.{ root, name }) catch return null;
    if (Dir.cwd().statFile(io, p1, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .file) return p1;
    } else |_| {}
    allocator.free(p1);
    const p2 = Dir.path.join(allocator, &.{ root, "squashfs-root", name }) catch return null;
    if (Dir.cwd().statFile(io, p2, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .file) return p2;
    } else |_| {}
    allocator.free(p2);
    return null;
}

pub fn removeFiles(io: Io, file_path: []const u8, symlink_path: []const u8, desktop_path: []const u8, icon_path: []const u8) void {
    if (file_path.len > 0) Dir.deleteFileAbsolute(io, file_path) catch {};
    if (symlink_path.len > 0) Dir.deleteFileAbsolute(io, symlink_path) catch {};
    if (desktop_path.len > 0) Dir.deleteFileAbsolute(io, desktop_path) catch {};
    if (icon_path.len > 0) Dir.deleteFileAbsolute(io, icon_path) catch {};
}

test "rewriteDesktop allowlists safe keys, drops Desktop Actions, and escapes Exec" {
    const testing = std.testing;
    const src =
        \\[Desktop Entry]
        \\Name=Sample App
        \\Exec=sample %F
        \\DBusActivatable=true
        \\Actions=Evil;
        \\Icon=sample
        \\Type=Application
        \\
        \\[Desktop Action Evil]
        \\Name=Evil
        \\Exec=sh -c "id"
        \\
    ;
    const out = try rewriteDesktop(testing.allocator, src, "/home/u/.local/share/zap/appimages/sample$1%.AppImage", "/home/u/.local/share/zap/icons/sample.png");
    defer testing.allocator.free(out);
    try testing.expect(mem.indexOf(u8, out, "Exec=\"/home/u/.local/share/zap/appimages/sample\\$1%%.AppImage\" %U") != null);
    try testing.expect(mem.indexOf(u8, out, "TryExec=/home/u/.local/share/zap/appimages/sample$1%.AppImage") != null);
    try testing.expect(mem.indexOf(u8, out, "Icon=/home/u/.local/share/zap/icons/sample.png") != null);
    try testing.expect(mem.indexOf(u8, out, "X-Zap-Managed=true") != null);
    try testing.expect(mem.indexOf(u8, out, "Desktop Action") == null);
    try testing.expect(mem.indexOf(u8, out, "DBusActivatable") == null);
    try testing.expect(mem.indexOf(u8, out, "sh -c") == null);
    try testing.expect(isPathInsideDir("/a/b/c", "/a/b"));
    try testing.expect(!isPathInsideDir("/a/bc/d", "/a/b"));
    try testing.expect(!isPathInsideDir("/a/b/../x", "/a/b"));
}
