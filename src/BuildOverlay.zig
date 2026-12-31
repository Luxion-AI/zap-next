//! Non-destructive scoped makepkg overlay and RAM-guarded tmpfs BUILDDIR selector.
//! Never modifies /etc/makepkg.conf or ~/.makepkg.conf.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const c = @import("c");
const Config = @import("Config.zig");

pub const Selection = struct {
    conf_path: []const u8,
    build_dir: ?[]const u8,
    used_tmpfs: bool,
    used_fast_pkg: bool,
    io: ?Io = null,

    pub fn deinit(self: *Selection, allocator: Allocator) void {
        if (self.io) |io_h| {
            Dir.deleteFileAbsolute(io_h, self.conf_path) catch {};
        }
        allocator.free(self.conf_path);
        if (self.build_dir) |b| allocator.free(b);
        self.* = undefined;
    }
};

pub fn isSafePkgbase(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (mem.eql(u8, name, ".") or mem.eql(u8, name, "..")) return false;
    if (mem.indexOf(u8, name, "..") != null) return false;
    for (name) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '+' or ch == '@';
        if (!ok) return false;
    }
    return true;
}

/// Read /proc/meminfo MemAvailable in MiB (streams because procfs reports st_size == 0).
pub fn memAvailableMiB(io: Io, allocator: Allocator) ?u64 {
    _ = allocator;
    var file = Dir.openFileAbsolute(io, "/proc/meminfo", .{}) catch return null;
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var total: usize = 0;
    while (total < buf.len) {
        const n = file.readStreaming(io, &.{buf[total..]}) catch break;
        if (n == 0) break;
        total += n;
    }
    const data = buf[0..total];
    var lines = mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (!mem.startsWith(u8, line, "MemAvailable:")) continue;
        var it = mem.tokenizeAny(u8, line["MemAvailable:".len..], " \t");
        const kb_str = it.next() orelse return null;
        const kb = std.fmt.parseInt(u64, kb_str, 10) catch return null;
        return kb / 1024;
    }
    return null;
}

/// Return free space in MiB for `path` via statvfs. Returns null on error.
pub fn fsFreeMiB(allocator: Allocator, path: []const u8) ?u64 {
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return null;
    defer allocator.free(path_z);
    var stat: c.struct_statvfs = undefined;
    if (c.statvfs(path_z.ptr, &stat) != 0) return null;
    const free_bytes: u128 = @as(u128, stat.f_bavail) * @as(u128, stat.f_frsize);
    return @intCast(free_bytes / (1024 * 1024));
}

pub fn shouldUseTmpfs(
    cfg: *const Config,
    pkgbase: []const u8,
    tmp_free_mib: ?u64,
    mem_avail_mib: ?u64,
) bool {
    if (!cfg.use_tmpfs) return false;
    if (cfg.isBlacklistedFromTmpfs(pkgbase)) return false;
    const tf = tmp_free_mib orelse return false;
    const ma = mem_avail_mib orelse return false;
    return tf >= cfg.tmpfs_min_free_mib and ma >= cfg.ram_min_avail_mib;
}

/// Return per-UID tmpfs build root (`/tmp/zap-build-<uid>`) to prevent multi-user /tmp symlink attacks.
pub fn tmpfsBuildRoot(buf: *[64]u8) []const u8 {
    return std.fmt.bufPrint(buf, "/tmp/zap-build-{d}", .{c.geteuid()}) catch "/tmp/zap-build";
}

/// Ensure the per-UID tmpfs root exists with mode 0700 and is a real directory owned by geteuid().
fn ensureSecureRoot(io: Io, root: []const u8) bool {
    if (root.len + 1 > 128) return false;
    var root_z_buf: [128]u8 = undefined;
    @memcpy(root_z_buf[0..root.len], root);
    root_z_buf[root.len] = 0;
    const root_z: [*:0]const u8 = @ptrCast(&root_z_buf);
    _ = c.mkdir(root_z, 0o700);
    const st = Dir.cwd().statFile(io, root, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .directory) return false;
    var cstat: c.struct_stat = undefined;
    if (c.lstat(root_z, &cstat) != 0) return false;
    if (cstat.st_uid != c.geteuid()) return false;
    _ = c.chmod(root_z, 0o700);
    return true;
}

/// Select a per-package tmpfs build dir only when RAM, /tmp free space, and blacklist guards pass.
pub fn selectBuildDir(
    allocator: Allocator,
    io: Io,
    cfg: *const Config,
    pkgbase: []const u8,
) ?[]const u8 {
    if (!isSafePkgbase(pkgbase)) return null;
    const use_tmpfs = shouldUseTmpfs(
        cfg,
        pkgbase,
        fsFreeMiB(allocator, "/tmp"),
        memAvailableMiB(io, allocator),
    );
    if (!use_tmpfs) return null;
    var root_buf: [64]u8 = undefined;
    const tmp_root = tmpfsBuildRoot(&root_buf);
    if (!ensureSecureRoot(io, tmp_root)) return null;
    const dir = std.fmt.allocPrint(allocator, "{s}/{s}", .{ tmp_root, pkgbase }) catch return null;
    Dir.cwd().createDirPath(io, dir) catch {
        allocator.free(dir);
        return null;
    };
    return dir;
}

pub fn writeOverlay(
    allocator: Allocator,
    io: Io,
    cfg: *const Config,
    pkgbase: []const u8,
) !Selection {
    return writeOverlayOpt(allocator, io, cfg, pkgbase);
}

pub fn writeOverlayOpt(
    allocator: Allocator,
    io: Io,
    cfg: *const Config,
    pkgbase: ?[]const u8,
) !Selection {
    try Dir.cwd().createDirPath(io, cfg.cache_dir);
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    const conf_name = try std.fmt.allocPrint(allocator, "makepkg.zap.{d}.{d}.conf", .{ std.c.getpid(), ts.nsec });
    defer allocator.free(conf_name);
    const conf_path = try Dir.path.join(allocator, &.{ cfg.cache_dir, conf_name });
    errdefer allocator.free(conf_path);

    const build_dir: ?[]const u8 = if (pkgbase) |base| selectBuildDir(allocator, io, cfg, base) else null;
    errdefer if (build_dir) |b| allocator.free(b);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator,
        \\# Auto-generated by zap. Safe scoped overlay — /etc/makepkg.conf is never modified.
        \\# Mirrors /usr/share/makepkg/util/config.sh loading order including /etc/makepkg.conf.d/*.conf.
        \\if [[ -r /etc/makepkg.conf ]]; then
        \\    source /etc/makepkg.conf
        \\    if [[ -d /etc/makepkg.conf.d ]]; then
        \\        shopt -s nullglob
        \\        for _zap_mc in /etc/makepkg.conf.d/*.conf; do
        \\            [[ -r "$_zap_mc" ]] && source "$_zap_mc"
        \\        done
        \\        shopt -u nullglob
        \\        unset _zap_mc
        \\    fi
        \\fi
        \\_zap_xdg_pacman="${XDG_CONFIG_HOME:-$HOME/.config}/pacman"
        \\if [[ -r "$_zap_xdg_pacman/makepkg.conf" ]]; then
        \\    source "$_zap_xdg_pacman/makepkg.conf"
        \\elif [[ -r "$HOME/.makepkg.conf" ]]; then
        \\    source "$HOME/.makepkg.conf"
        \\fi
        \\unset _zap_xdg_pacman
        \\
    );
    if (cfg.fast_pkg_ext) {
        try buf.appendSlice(allocator, "PKGEXT='.pkg.tar'\n");
    }
    if (cfg.use_ccache) {
        try buf.appendSlice(allocator, "BUILDENV+=(ccache)\n");
    }
    if (cfg.use_mold) {
        try buf.appendSlice(allocator, "LDFLAGS=\"${LDFLAGS} -fuse-ld=mold\"\n");
    }

    const tmp_conf = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}.{d}", .{ conf_path, std.c.getpid(), ts.nsec });
    defer allocator.free(tmp_conf);
    defer Dir.deleteFileAbsolute(io, tmp_conf) catch {};
    {
        var f = try Dir.createFileAbsolute(io, tmp_conf, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, buf.items);
    }
    try Dir.renameAbsolute(tmp_conf, conf_path, io);

    return .{
        .conf_path = conf_path,
        .build_dir = build_dir,
        .used_tmpfs = build_dir != null,
        .used_fast_pkg = cfg.fast_pkg_ext,
        .io = io,
    };
}

/// Count leftover package directories under the per-UID tmpfs build root (0 if absent).
pub fn countTmpfsEntries(io: Io) usize {
    var root_buf: [64]u8 = undefined;
    var dir = Dir.openDirAbsolute(io, tmpfsBuildRoot(&root_buf), .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (entry.name.len > 0) count += 1;
    }
    return count;
}

fn hasRecentActivity(io: Io, dir: Dir, now_sec: i64, min_age_secs: i64, depth: usize) bool {
    if (depth > 8) return false;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        const mtime_sec: i64 = @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_s));
        if (now_sec - mtime_sec < min_age_secs) return true;
        if (entry.kind == .directory and depth < 8) {
            var sub = dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            defer sub.close(io);
            if (hasRecentActivity(io, sub, now_sec, min_age_secs, depth + 1)) return true;
        }
    }
    return false;
}

/// Remove the temporary per-UID tmpfs build root only if no entry (recursively) was touched within `min_age_secs`.
/// Prevents `zap -Sc` from wiping an active concurrent AUR compile in another terminal.
pub fn cleanTmpfsBuildDirSafe(io: Io, min_age_secs: i64) bool {
    var root_buf: [64]u8 = undefined;
    const root = tmpfsBuildRoot(&root_buf);
    var dir = Dir.openDirAbsolute(io, root, .{ .iterate = true, .follow_symlinks = false }) catch return true;
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    const now_sec: i64 = @intCast(ts.sec);
    const active = hasRecentActivity(io, dir, now_sec, min_age_secs, 0);
    dir.close(io);
    if (active) return false;
    Dir.cwd().deleteTree(io, root) catch {};
    return true;
}

/// Remove the temporary per-UID tmpfs build root unconditionally.
pub fn cleanTmpfsBuildDir(io: Io) void {
    var root_buf: [64]u8 = undefined;
    Dir.cwd().deleteTree(io, tmpfsBuildRoot(&root_buf)) catch {};
}

test "shouldUseTmpfs enforces RAM, /tmp free space, and blacklist guards" {
    const testing = std.testing;
    var cfg: Config = .{
        .home = "",
        .cache_dir = "",
        .config_dir = "",
        .data_dir = "",
        .bin_dir = "",
        .apps_dir = "",
        .appimage_dir = "",
    };
    defer cfg.blacklist_disk_build.deinit(testing.allocator);

    try testing.expect(shouldUseTmpfs(&cfg, "yay", 5000, 8000));
    try testing.expect(!shouldUseTmpfs(&cfg, "yay", 1024, 8000));
    try testing.expect(!shouldUseTmpfs(&cfg, "yay", 5000, 2048));
    try testing.expect(!shouldUseTmpfs(&cfg, "chromium", 10000, 12000));
    try testing.expect(!shouldUseTmpfs(&cfg, "electron32-bin", 10000, 12000));
    cfg.use_tmpfs = false;
    try testing.expect(!shouldUseTmpfs(&cfg, "yay", 10000, 12000));
}

test "memAvailableMiB reads procfs /proc/meminfo despite st_size == 0" {
    const testing = std.testing;
    const avail = memAvailableMiB(testing.io, testing.allocator) orelse return error.SkipZigTest;
    try testing.expect(avail > 64);
}
