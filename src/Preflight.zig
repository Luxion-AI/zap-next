//! Pre-flight safety checks before system transactions and large downloads:
//! pacman db.lck detection, statvfs disk-space guards, and btrfs snapshot prompts for [CORE] upgrades.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const c = @import("c");

const BuildOverlay = @import("BuildOverlay.zig");
const ui = @import("ui.zig");

pub const pacman_lock_path = "/var/lib/pacman/db.lck";

pub fn isPacmanLocked(io: Io) bool {
    if (Dir.accessAbsolute(io, pacman_lock_path, .{})) |_| return true else |_| return false;
}

/// Abort cleanly with actionable guidance if pacman's transaction lock exists.
pub fn warnIfPacmanLocked(io: Io, pal: ui.Palette, stderr: *Io.Writer) bool {
    if (!isPacmanLocked(io)) return false;
    stderr.print(
        \\{s}WARNING:{s} `{s}` exists — another pacman/zap transaction may be running!
        \\         Wait for it to finish. If you are CERTAIN no package manager is active,
        \\         remove the stale lock manually with: sudo rm {s}
        \\
    , .{ pal.red, pal.reset, pacman_lock_path, pacman_lock_path }) catch {};
    stderr.flush() catch {};
    return true;
}

/// Return true if `path` has at least `min_mib` free (returns true if statvfs fails so non-Linux/odd FS doesn't block).
pub fn hasFreeMiB(allocator: Allocator, path: []const u8, min_mib: u64) bool {
    const free_mib = BuildOverlay.fsFreeMiB(allocator, path) orelse return true;
    return free_mib >= min_mib;
}

pub fn checkDiskSpace(
    allocator: Allocator,
    path: []const u8,
    min_mib: u64,
    pal: ui.Palette,
    stderr: *Io.Writer,
) bool {
    const free_mib = BuildOverlay.fsFreeMiB(allocator, path) orelse return true;
    if (free_mib >= min_mib) return true;
    stderr.print(
        "{s}WARNING:{s} low disk space on `{s}`: {d} MiB free (recommended >= {d} MiB).\n",
        .{ pal.yellow, pal.reset, path, free_mib, min_mib },
    ) catch {};
    stderr.flush() catch {};
    return false;
}

fn hasInPath(allocator: Allocator, io: Io, environ_map: *const std.process.Environ.Map, cmd: []const u8) bool {
    const path_env = environ_map.get("PATH") orelse return false;
    var it = mem.splitScalar(u8, path_env, ':');
    while (it.next()) |d| {
        if (d.len == 0) continue;
        const cand = Dir.path.join(allocator, &.{ d, cmd }) catch continue;
        defer allocator.free(cand);
        if (Dir.accessAbsolute(io, cand, .{})) |_| return true else |_| {}
    }
    return false;
}

pub fn detectSnapshotTool(allocator: Allocator, io: Io, environ_map: *const std.process.Environ.Map) ?[]const u8 {
    if (hasInPath(allocator, io, environ_map, "snapper")) return "snapper";
    if (hasInPath(allocator, io, environ_map, "timeshift")) return "timeshift";
    return null;
}

pub fn isRootBtrfs(io: Io) bool {
    const mounts = Dir.cwd().openFile(io, "/proc/mounts", .{}) catch return false;
    defer mounts.close(io);
    var buf: [16 * 1024]u8 = undefined;
    var total: usize = 0;
    while (total < buf.len) {
        const n = mounts.readStreaming(io, &.{buf[total..]}) catch break;
        if (n == 0) break;
        total += n;
    }
    var lines = mem.splitScalar(u8, buf[0..total], '\n');
    while (lines.next()) |line| {
        var it = mem.tokenizeScalar(u8, line, ' ');
        _ = it.next() orelse continue; // dev
        const mnt = it.next() orelse continue;
        const fstype = it.next() orelse continue;
        if (mem.eql(u8, mnt, "/") and mem.eql(u8, fstype, "btrfs")) return true;
    }
    return false;
}

/// Before a full upgrade touching [CORE] packages, advise (or prompt to create) a btrfs snapshot.
pub fn preUpgradeSnapshotNotice(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    sudo_bin: []const u8,
    core_count: usize,
    noconfirm: bool,
    pal: ui.Palette,
    stderr: *Io.Writer,
) void {
    if (core_count == 0) return;
    const tool = detectSnapshotTool(allocator, io, environ_map);
    const btrfs = isRootBtrfs(io);
    if (tool) |t| {
        stderr.print("{s}::{s} {d} [CORE] package(s) pending upgrade (detected `{s}`{s}).\n", .{
            pal.yellow, pal.reset, core_count, t, if (btrfs) " on btrfs" else "",
        }) catch {};
        if (!noconfirm and c.isatty(std.posix.STDIN_FILENO) != 0) {
            stderr.print("   Create pre-upgrade snapshot with `{s}` now? [y/N]: ", .{t}) catch {};
            stderr.flush() catch {};
            var buf: [32]u8 = undefined;
            var r = Io.File.stdin().reader(io, &buf);
            const ans = mem.trim(u8, (r.interface.takeDelimiter('\n') catch null) orelse "", " \t\r\n");
            if (std.ascii.eqlIgnoreCase(ans, "y") or std.ascii.eqlIgnoreCase(ans, "yes")) {
                const snap_argv: []const []const u8 = if (mem.eql(u8, t, "snapper"))
                    &.{ sudo_bin, "snapper", "create", "--type", "single", "--description", "zap pre-Syu" }
                else
                    &.{ sudo_bin, "timeshift", "--create", "--comments", "zap pre-Syu" };
                var child = std.process.spawn(io, .{
                    .argv = snap_argv,
                    .environ_map = environ_map,
                    .stdin = .inherit,
                    .stdout = .inherit,
                    .stderr = .inherit,
                }) catch return;
                _ = child.wait(io) catch {};
            }
        }
    } else if (btrfs) {
        stderr.print(
            "{s}::{s} {d} [CORE] package(s) pending on btrfs root (tip: install `snapper` or `timeshift` for rollback snapshots).\n",
            .{ pal.yellow, pal.reset, core_count },
        ) catch {};
    }
    stderr.flush() catch {};
}

test "isRootBtrfs runs safely without failing on procfs" {
    const testing = std.testing;
    _ = isRootBtrfs(testing.io);
}

test "hasFreeMiB succeeds for tiny threshold on /tmp" {
    const testing = std.testing;
    try testing.expect(hasFreeMiB(testing.allocator, "/tmp", 1));
}
