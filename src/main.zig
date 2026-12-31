//! zap: all-in-one Arch Linux package manager (official repos + AUR + AppImage) in Zig.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const c = @import("c");

const Args = @import("Args.zig");
const Config = @import("Config.zig");
const Alpm = @import("Alpm.zig");
const AlpmCache = @import("AlpmCache.zig");
const AurIndex = @import("AurIndex.zig");
const AurHotIndex = @import("AurHotIndex.zig");
const BuildOverlay = @import("BuildOverlay.zig");
const AppImage = @import("AppImage.zig");
const News = @import("News.zig");
const Downgrade = @import("Downgrade.zig");
const Audit = @import("Audit.zig");
const PkgbuildGuard = @import("PkgbuildGuard.zig");
const Preflight = @import("Preflight.zig");
const Skill = @import("Skill.zig");
const SudoLoop = @import("SudoLoop.zig");
const Pacman = @import("Pacman.zig");
const Snapshot = @import("Pacman/Snapshot.zig");
const Request = @import("Request.zig");
const aur = @import("aur.zig");
const http = @import("http.zig");
const ui = @import("ui.zig");
const commands = @import("commands.zig");

const build_version = @import("build_options").version;

pub const std_options: std.Options = .{ .log_level = .info };

pub const TargetSpec = struct {
    repo: ?[]const u8,
    name: []const u8,

    pub fn parse(raw: []const u8) TargetSpec {
        if (AppImage.looksLikeAppImageTarget(raw)) {
            return .{ .repo = null, .name = raw };
        }
        if (mem.indexOfScalar(u8, raw, '/')) |slash| {
            const prefix = raw[0..slash];
            const rest = raw[slash + 1 ..];
            if (prefix.len > 0 and rest.len > 0 and
                mem.indexOfScalar(u8, rest, '/') == null and
                !mem.eql(u8, prefix, "."))
            {
                return .{ .repo = prefix, .name = rest };
            }
        }
        return .{ .repo = null, .name = raw };
    }
};

/// Parse paru/yay-style interactive selection strings: `1 3 5`, ranges `2-4`, exclusions `^3`, or `a`/`all`.
pub fn parseSelection(
    allocator: std.mem.Allocator,
    input: []const u8,
    max_index: usize,
) std.mem.Allocator.Error![]usize {
    if (max_index == 0) return try allocator.alloc(usize, 0);
    const included = try allocator.alloc(bool, max_index + 1);
    defer allocator.free(included);
    @memset(included, false);

    var order: std.ArrayList(usize) = .empty;
    defer order.deinit(allocator);

    var it = mem.tokenizeAny(u8, input, " \t,");
    while (it.next()) |raw_tok| {
        if (std.ascii.eqlIgnoreCase(raw_tok, "a") or std.ascii.eqlIgnoreCase(raw_tok, "all")) {
            var n: usize = 1;
            while (n <= max_index) : (n += 1) {
                if (!included[n]) {
                    included[n] = true;
                    try order.append(allocator, n);
                }
            }
            continue;
        }
        const exclude = raw_tok.len > 1 and raw_tok[0] == '^';
        const tok = if (exclude) raw_tok[1..] else raw_tok;
        if (mem.indexOfScalar(u8, tok, '-')) |dash| {
            const a = std.fmt.parseInt(usize, tok[0..dash], 10) catch continue;
            const b = std.fmt.parseInt(usize, tok[dash + 1 ..], 10) catch continue;
            if (a == 0 or b == 0) continue;
            const lo = @min(a, b);
            const hi = @min(@max(a, b), max_index);
            if (lo > max_index) continue;
            var n = lo;
            while (n <= hi) : (n += 1) {
                if (exclude) {
                    included[n] = false;
                } else if (!included[n]) {
                    included[n] = true;
                    try order.append(allocator, n);
                }
            }
        } else {
            const n = std.fmt.parseInt(usize, tok, 10) catch continue;
            if (n == 0 or n > max_index) continue;
            if (exclude) {
                included[n] = false;
            } else if (!included[n]) {
                included[n] = true;
                try order.append(allocator, n);
            }
        }
    }

    var out: std.ArrayList(usize) = .empty;
    errdefer out.deinit(allocator);
    for (order.items) |n| {
        if (included[n]) try out.append(allocator, n);
    }
    return try out.toOwnedSlice(allocator);
}

const Timer = struct {
    start_ns: i128,
    enabled: bool,

    fn start(enabled: bool) Timer {
        return .{ .start_ns = nowNs(), .enabled = enabled };
    }

    fn report(self: Timer, stderr: *Io.Writer, label: []const u8) void {
        if (!self.enabled) return;
        const ms = @as(f64, @floatFromInt(nowNs() - self.start_ns)) / 1_000_000.0;
        stderr.print("[timing] {s}: {d:.2} ms\n", .{ label, ms }) catch {};
        stderr.flush() catch {};
    }
};

fn nowNs() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + @as(i128, ts.nsec);
}

fn useColor(environ_map: *const std.process.Environ.Map) bool {
    if (environ_map.get("NO_COLOR")) |v| {
        if (v.len > 0) return false;
    }
    return c.isatty(std.posix.STDOUT_FILENO) != 0;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const allocator = init.arena.allocator();

    var args = Args.init(allocator);
    defer args.deinit();
    try args.parse(init.minimal.args);

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    var stderr_buf: [2048]u8 = undefined;
    var stderr_writer = Io.File.stderr().writer(io, &stderr_buf);
    const stderr = &stderr_writer.interface;

    const pal = ui.Palette.init(useColor(init.environ_map));

    var exit_code: u8 = 0;
    switch (args.action) {
        .print_help => try commands.printHelp(stdout, pal, build_version),
        .print_version => try stdout.print("zap {s} (Zig all-in-one: pacman + AUR + AppImage)\n", .{build_version}),
        .invalid_flags => {
            try stderr.writeAll("zap: unrecognized option. Try `zap --help`.\n");
            exit_code = 1;
        },
        .bg_refresh_index => {
            var cfg = Config.init(allocator, io, init.environ_map) catch return 0;
            defer cfg.deinit(allocator);
            runBgRefreshIndex(allocator, io, &cfg);
            return 0;
        },
        .dump_browse => {
            var cfg = Config.init(allocator, io, init.environ_map) catch return 1;
            defer cfg.deinit(allocator);
            var idx = ensureAurIndex(allocator, io, init.environ_map, &cfg, false, false, stderr) catch return 1;
            defer idx.deinit();
            commands.runDumpBrowse(allocator, io, &cfg, &idx, &args, stdout) catch return 1;
        },
        .browse => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            const picks = commands.runBrowse(allocator, io, init.environ_map, &args, stderr) catch {
                try stderr.flush();
                return 1;
            };
            if (picks.len > 0) {
                var install_args = args;
                install_args.pkgs = .empty;
                for (picks) |p| try install_args.pkgs.append(allocator, p);
                install_args.filter_repo = false;
                install_args.filter_aur = false;
                install_args.filter_appimage = false;
                runInstall(allocator, io, init.environ_map, &cfg, &install_args, stdout, stderr) catch |err| {
                    if (err != error.PackageFailures) try printCaughtError(stderr, err);
                    exit_code = 1;
                };
            }
        },
        .stats => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            applyCliOverrides(&cfg, &args);
            commands.runStats(allocator, io, init.environ_map, &cfg, args.json, args.deep, pal, stdout) catch |err| {
                try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .doctor => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            applyCliOverrides(&cfg, &args);
            commands.runDoctor(allocator, io, init.environ_map, &cfg, pal, stdout) catch |err| {
                try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .show_config => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            applyCliOverrides(&cfg, &args);
            commands.runConfig(allocator, &cfg, pal, stdout) catch |err| {
                try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .foreign_status => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            var idx = ensureAurIndex(allocator, io, init.environ_map, &cfg, args.refresh_index, args.timings, stderr) catch |err| {
                try printCaughtError(stderr, err);
                try stderr.flush();
                return 1;
            };
            defer idx.deinit();
            commands.runForeignStatus(allocator, io, &cfg, &idx, args.json, args.quiet, pal, stdout) catch |err| {
                try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .build_local => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            applyCliOverrides(&cfg, &args);
            exit_code = commands.runBuildLocal(allocator, io, init.environ_map, &cfg, &args, pal, stderr) catch 1;
        },
        .open_pkg => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            var idx = ensureAurIndex(allocator, io, init.environ_map, &cfg, false, false, stderr) catch |err| {
                try printCaughtError(stderr, err);
                try stderr.flush();
                return 1;
            };
            defer idx.deinit();
            for (args.pkgs.items) |pkg| {
                commands.runOpenPkg(allocator, io, init.environ_map, &cfg, &idx, pkg, stdout, stderr) catch {
                    exit_code = 1;
                };
            }
        },
        .news => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            News.runNews(allocator, io, &cfg, args.show_all, args.mark_read, args.refresh_index, args.json, pal, stdout) catch |err| {
                try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .downgrade => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            exit_code = Downgrade.runDowngrade(allocator, io, init.environ_map, &cfg, args.pkgs.items[0], args.json, args.noconfirm, pal, stdout, stderr) catch |err| blk: {
                try printCaughtError(stderr, err);
                break :blk 1;
            };
        },
        .audit => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            exit_code = Audit.runAudit(allocator, io, &cfg, args.refresh_index, args.json, args.quiet, pal, stdout) catch |err| blk: {
                try printCaughtError(stderr, err);
                break :blk 1;
            };
        },
        .pacman_passthrough => {
            if (isPartialUpgrade(args.raw_args.items)) {
                try stderr.print("{s}WARNING:{s} Partial upgrade detected (`-Sy <pkg>`)! On Arch Linux this can break shared libraries.\n", .{ pal.red, pal.reset });
                try stderr.print("         Recommended: {s}zap -Syu <pkg>{s}\n", .{ pal.mint, pal.reset });
                try stderr.flush();
                if (!args.noconfirm) {
                    if (c.isatty(std.posix.STDIN_FILENO) != 0) {
                        try stderr.writeAll("         Continue anyway? [y/N]: ");
                        try stderr.flush();
                        var ans_buf: [32]u8 = undefined;
                        var ans_reader = Io.File.stdin().reader(io, &ans_buf);
                        const ans = mem.trim(u8, (ans_reader.interface.takeDelimiter('\n') catch null) orelse "", " \t\r\n");
                        if (!std.ascii.eqlIgnoreCase(ans, "y") and !std.ascii.eqlIgnoreCase(ans, "yes")) {
                            try stderr.writeAll("Aborted safely.\n");
                            try stderr.flush();
                            return 1;
                        }
                    } else {
                        try stderr.writeAll("         Refusing non-interactive partial upgrade (pass --noconfirm to override).\n");
                        try stderr.flush();
                        return 1;
                    }
                }
            }
            const sudo_prog = blk: {
                if (Config.init(allocator, io, init.environ_map)) |cfg_val| {
                    var cfg = cfg_val;
                    defer cfg.deinit(allocator);
                    break :blk try allocator.dupe(u8, cfg.sudoProgram());
                } else |_| break :blk "sudo";
            };
            exit_code = runPacman(allocator, io, init.environ_map, sudo_prog, args.raw_args.items, true) catch 1;
        },
        .app => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            runApp(allocator, io, init.environ_map, &cfg, &args, pal, stdout, stderr) catch |err| {
                try stderr.print("zap app error: {t}\n", .{err});
                exit_code = 1;
            };
        },
        .skill => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            exit_code = runSkill(allocator, io, init.environ_map, &cfg, &args, pal, stdout, stderr) catch |err| blk: {
                try stderr.print("zap skill error: {t}\n", .{err});
                break :blk 1;
            };
        },
        .search => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            applyCliOverrides(&cfg, &args);
            runSearch(allocator, io, init.environ_map, &cfg, &args, pal, args.pkgs.items, stdout, stderr) catch |err| {
                try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .interactive_search => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            applyCliOverrides(&cfg, &args);
            runInteractive(allocator, io, init.environ_map, &cfg, &args, pal, args.pkgs.items, stdout, stderr) catch |err| {
                try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .info => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            runInfo(allocator, io, init.environ_map, &cfg, &args, pal, stdout, stderr) catch |err| {
                try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .plan => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            runPlan(allocator, io, init.environ_map, &cfg, &args, pal, stdout, stderr) catch |err| {
                try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .list_updates => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            const count = runListUpdates(allocator, io, init.environ_map, &cfg, &args, pal, stdout, stderr) catch |err| {
                try printCaughtError(stderr, err);
                try stderr.flush();
                return 1;
            };
            if (count == 0 and !args.json) exit_code = 1;
        },
        .clean_cache => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            exit_code = runCleanCache(allocator, io, init.environ_map, &cfg, &args, stderr) catch 1;
        },
        .clean_orphans => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            exit_code = runCleanOrphans(allocator, io, init.environ_map, &cfg, &args, stderr) catch 1;
        },
        .get_pkgbuild => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            runGetPkgbuild(allocator, io, init.environ_map, &cfg, &args, pal, stdout, stderr) catch |err| {
                try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .install => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            applyCliOverrides(&cfg, &args);
            runInstall(allocator, io, init.environ_map, &cfg, &args, stdout, stderr) catch |err| {
                if (err != error.PackageFailures) try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .aur_upgrade => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            applyCliOverrides(&cfg, &args);
            if (args.use_chroot) {
                try stderr.writeAll("zap: --chroot is currently only supported with `zap -Bi [dir]`.\n");
                try stderr.flush();
                return 1;
            }
            if (args.dry_run) {
                var preview_args = args;
                preview_args.filter_aur = true;
                preview_args.filter_repo = false;
                try runUpgradePreview(allocator, io, init.environ_map, &cfg, &preview_args, pal, stdout, stderr);
            } else {
                if (c.geteuid() == 0) {
                    try stderr.writeAll("zap: refusing to build AUR packages as root.\n");
                    try stderr.flush();
                    return 1;
                }
                runAurInstallOrUpdate(allocator, io, init.environ_map, &cfg, &args, &.{}, pal, stderr) catch |err| {
                    if (err != error.PackageFailures) try printCaughtError(stderr, err);
                    exit_code = 1;
                };
            }
        },
        .sysupgrade => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            applyCliOverrides(&cfg, &args);
            if (args.use_chroot) {
                try stderr.writeAll("zap: --chroot is currently only supported with `zap -Bi [dir]`.\n");
                try stderr.flush();
                return 1;
            }
            if (args.dry_run) {
                try runUpgradePreview(allocator, io, init.environ_map, &cfg, &args, pal, stdout, stderr);
            } else {
                if (Preflight.warnIfPacmanLocked(io, pal, stderr)) return 1;
                _ = Preflight.checkDiskSpace(allocator, "/", 1024, pal, stderr);
                _ = Preflight.checkDiskSpace(allocator, "/var/cache/pacman/pkg", 512, pal, stderr);
                if (!args.quiet and c.geteuid() != 0) {
                    News.printUnreadBanner(allocator, io, &cfg, pal, stderr);
                    var core_pending: usize = 0;
                    if (openAlpmCache(allocator, io, &cfg, false, stderr)) |ac_val| {
                        var ac = ac_val;
                        defer ac.deinit();
                        for (ac.local_records) |*rec| {
                            const lv: AlpmCache.LocalView = .{ .cache = &ac, .rec = rec };
                            if (lv.isForeign() or cfg.isIgnoredPkg(lv.name())) continue;
                            if (lv.syncNewVersion() != null and ui.isCriticalPkg(lv.name())) core_pending += 1;
                        }
                    } else |_| {}
                    Preflight.preUpgradeSnapshotNotice(allocator, io, init.environ_map, cfg.sudoProgram(), core_pending, args.noconfirm, pal, stderr);
                }
                const pac_rc = runPacmanUpgrade(allocator, io, init.environ_map, &cfg, &args) catch 1;
                if (pac_rc != 0) {
                    exit_code = pac_rc;
                } else if (!args.filter_repo) {
                    if (c.geteuid() == 0) {
                        try stderr.writeAll("zap: skipping AUR/AppImage upgrades as root.\n");
                    } else if (!args.filter_appimage) {
                        runAurInstallOrUpdate(allocator, io, init.environ_map, &cfg, &args, &.{}, pal, stderr) catch |err| {
                            if (err != error.PackageFailures) try printCaughtError(stderr, err);
                            exit_code = 1;
                        };
                    }
                    if (exit_code == 0 and c.geteuid() != 0 and (cfg.appimage_upgrade or args.filter_appimage)) {
                        AppImage.updateAll(allocator, io, init.environ_map, &cfg, null, stderr) catch |err| {
                            try stderr.print("warning: AppImage upgrade error: {t}\n", .{err});
                        };
                    }
                }
            }
        },
        .unset => unreachable,
    }
    try stdout.flush();
    try stderr.flush();
    return exit_code;
}

fn applyCliOverrides(cfg: *Config, args: *const Args) void {
    if (args.no_tmpfs) cfg.use_tmpfs = false;
    if (args.no_fast_pkg) cfg.fast_pkg_ext = false;
    if (args.use_ccache) cfg.use_ccache = true;
    if (args.use_sccache) cfg.use_sccache = true;
    if (args.use_mold) cfg.use_mold = true;
    if (args.devel_override) |d| cfg.devel = d;
}

fn runBgRefreshIndex(allocator: std.mem.Allocator, io: Io, cfg: *const Config) void {
    Dir.cwd().createDirPath(io, cfg.cache_dir) catch return;
    const lock_path = Dir.path.join(allocator, &.{ cfg.cache_dir, "aur.idx.lock" }) catch return;
    defer allocator.free(lock_path);
    var lock_file = Dir.createFileAbsolute(io, lock_path, .{}) catch return;
    defer lock_file.close(io);
    if (c.flock(lock_file.handle, c.LOCK_EX | c.LOCK_NB) != 0) return;
    _ = AurIndex.syncAssumingLocked(allocator, io, cfg.cache_dir, true, cfg.cache_ttl_secs) catch {};
}

fn triggerBackgroundIndexRefresh(
    io: Io,
    environ_map: *const std.process.Environ.Map,
) void {
    var exe_buf: [Dir.max_path_bytes]u8 = undefined;
    const len = Dir.cwd().readLink(io, "/proc/self/exe", &exe_buf) catch return;
    const self_exe = exe_buf[0..len];
    _ = std.process.spawn(io, .{
        .argv = &.{ self_exe, "--bg-refresh-index" },
        .environ_map = environ_map,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }) catch {};
}

fn ensureAurIndex(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    force: bool,
    timings: bool,
    stderr: *Io.Writer,
) !AurIndex {
    const t = Timer.start(timings);
    if (!force) {
        if (AurIndex.open(io, allocator, cfg.cache_dir)) |existing| {
            var stamp = AurIndex.loadStamp(io, allocator, cfg.cache_dir);
            defer stamp.deinit(allocator);
            const now = AurIndex.nowUnix();
            if (stamp.checked_unix == 0 or now - stamp.checked_unix >= cfg.cache_ttl_secs) {
                triggerBackgroundIndexRefresh(io, environ_map);
                t.report(stderr, "aur_index_stale_bg_mmap");
            } else {
                t.report(stderr, "aur_index_fresh_mmap");
            }
            return existing;
        } else |_| {}
    }

    if (!force) {
        stderr.writeAll(":: Initializing offline AUR metadata index (one-time download)...\n") catch {};
        stderr.flush() catch {};
    }
    const status = AurIndex.sync(allocator, io, cfg.cache_dir, force, cfg.cache_ttl_secs) catch |err| {
        if (AurIndex.open(io, allocator, cfg.cache_dir)) |existing| {
            stderr.print("warning: AUR index refresh failed ({t}); using cached index\n", .{err}) catch {};
            stderr.flush() catch {};
            t.report(stderr, "aur_index_open_cached");
            return existing;
        } else |_| {
            return err;
        }
    };
    const idx = try AurIndex.open(io, allocator, cfg.cache_dir);
    if (timings) {
        const label = switch (status) {
            .fresh => "aur_index_fresh_mmap",
            .not_modified => "aur_index_304_mmap",
            .updated => "aur_index_rebuilt_mmap",
        };
        t.report(stderr, label);
    }
    return idx;
}

fn openAlpmCache(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: *const Config,
    timings: bool,
    stderr: *Io.Writer,
) !AlpmCache {
    const t = Timer.start(timings);
    const cache = try AlpmCache.openOrBuildAt(allocator, io, cfg.cache_dir, cfg.dbPath(), cfg.logFile(), cfg.repos.items);
    t.report(stderr, "alpm_cache_mmap");
    return cache;
}

fn writeJsonStr(w: *Io.Writer, s: []const u8) !void {
    try std.json.Stringify.value(s, .{}, w);
}

fn runSearch(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: ui.Palette,
    tokens: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    const any_filter = args.filter_repo or args.filter_aur or args.filter_appimage;
    const show_repo = !any_filter or args.filter_repo;
    const show_aur = !any_filter or args.filter_aur;
    const show_app = !any_filter or args.filter_appimage;

    var alpm_cache = try openAlpmCache(allocator, io, cfg, args.timings, stderr);
    defer alpm_cache.deinit();

    if (args.json) try stdout.writeByte('[');
    var json_first = true;

    if (show_repo) {
        const t = Timer.start(args.timings);
        const hits = try alpm_cache.searchTokens(allocator, tokens);
        defer allocator.free(hits);
        t.report(stderr, "repo_simd_search");
        for (hits) |h| {
            if (args.json) {
                if (!json_first) try stdout.writeByte(',');
                json_first = false;
                try stdout.writeAll("{\"source\":\"repo\",\"repo\":");
                try writeJsonStr(stdout, h.repo());
                try stdout.writeAll(",\"name\":");
                try writeJsonStr(stdout, h.name());
                try stdout.writeAll(",\"version\":");
                try writeJsonStr(stdout, h.version());
                try stdout.writeAll(",\"description\":");
                try writeJsonStr(stdout, h.description());
                try stdout.writeByte('}');
                continue;
            }
            if (args.quiet) {
                try stdout.print("{s}\n", .{h.name()});
                continue;
            }
            try stdout.print("{s}{s}/{s}", .{ pal.magenta, h.repo(), pal.reset });
            try ui.writeHighlighted(stdout, pal, pal.bold, h.name(), tokens);
            try stdout.print(" {s}{s}{s}", .{ pal.green, h.version(), pal.reset });
            if (h.installedVersion()) |iv| {
                const upgradable = Alpm.isNewerThan(allocator, h.version(), iv) catch false;
                if (upgradable) {
                    try stdout.print(" {s}[installed: {s} -> {s}]{s}", .{ pal.yellow, iv, h.version(), pal.reset });
                } else {
                    try stdout.print(" {s}[installed: {s}]{s}", .{ pal.cyan, iv, pal.reset });
                }
            }
            try stdout.writeAll("\n    ");
            try ui.writeHighlighted(stdout, pal, pal.dim, h.description(), tokens);
            try stdout.writeByte('\n');
        }
    }

    if (show_aur) {
        // Fast path: compact `aur-hot.idx` (~18-20 MB vs 88 MB `aur.idx`), skipping deps/provides/urls.
        var hot_opt: ?AurHotIndex = null;
        defer if (hot_opt) |*hi| hi.deinit();
        if (!args.refresh_index) {
            if (AurHotIndex.peekAurIndexGenUnix(io, allocator, cfg.cache_dir)) |gen_unix| {
                hot_opt = AurHotIndex.openIfFresh(io, allocator, cfg.cache_dir, gen_unix) catch null;
            }
        }
        if (hot_opt == null) {
            var idx = try ensureAurIndex(allocator, io, environ_map, cfg, args.refresh_index, args.timings, stderr);
            defer idx.deinit();
            AurHotIndex.buildFromAurIndex(io, allocator, cfg.cache_dir, &idx) catch {};
            hot_opt = AurHotIndex.openIfFresh(io, allocator, cfg.cache_dir, idx.header.generated_unix) catch null;
            if (hot_opt == null) {
                const t = Timer.start(args.timings);
                const hits = try idx.searchTokensSorted(allocator, tokens, args.limit, args.sort_mode);
                defer allocator.free(hits);
                t.report(stderr, "aur_index_simd_search");
                for (hits) |h| {
                    if (args.json) {
                        if (!json_first) try stdout.writeByte(',');
                        json_first = false;
                        try stdout.writeAll("{\"source\":\"aur\",\"repo\":\"aur\",\"name\":");
                        try writeJsonStr(stdout, h.pkg.name());
                        try stdout.writeAll(",\"version\":");
                        try writeJsonStr(stdout, h.pkg.version());
                        try stdout.print(",\"votes\":{d},\"popularity\":{d:.2},\"out_of_date\":{},\"orphan\":{},\"description\":", .{
                            h.pkg.rec.num_votes,
                            h.pkg.rec.popularity,
                            h.pkg.rec.out_of_date > 0,
                            h.pkg.maintainer().len == 0,
                        });
                        try writeJsonStr(stdout, h.pkg.description());
                        try stdout.writeByte('}');
                        continue;
                    }
                    if (args.quiet) {
                        try stdout.print("{s}\n", .{h.pkg.name()});
                        continue;
                    }
                    try stdout.print("{s}aur/{s}", .{ pal.blue, pal.reset });
                    try ui.writeHighlighted(stdout, pal, pal.bold, h.pkg.name(), tokens);
                    try stdout.print(" {s}{s}{s} {s}(+{d} {d:.2}){s}", .{
                        pal.green, h.pkg.version(),     pal.reset,
                        pal.dim,   h.pkg.rec.num_votes, h.pkg.rec.popularity,
                        pal.reset,
                    });
                    if (h.pkg.rec.out_of_date > 0) try stdout.print(" {s}[out-of-date]{s}", .{ pal.yellow, pal.reset });
                    if (h.pkg.maintainer().len == 0) try stdout.print(" {s}[orphan]{s}", .{ pal.red, pal.reset });
                    if (alpm_cache.installedVersion(h.pkg.name())) |ver| {
                        const upgradable = Alpm.isNewerThan(allocator, h.pkg.version(), ver) catch false;
                        if (upgradable) {
                            try stdout.print(" {s}[installed: {s} -> {s}]{s}", .{ pal.yellow, ver, h.pkg.version(), pal.reset });
                        } else {
                            try stdout.print(" {s}[installed: {s}]{s}", .{ pal.cyan, ver, pal.reset });
                        }
                    }
                    try stdout.writeAll("\n    ");
                    try ui.writeHighlighted(stdout, pal, pal.dim, h.pkg.description(), tokens);
                    try stdout.writeByte('\n');
                }
            }
        }
        if (hot_opt) |*hot| {
            // Trigger background refresh if aur.idx stamp is stale (without mapping the 88 MB index!).
            var stamp = AurIndex.loadStamp(io, allocator, cfg.cache_dir);
            defer stamp.deinit(allocator);
            if (!args.refresh_index and (stamp.checked_unix == 0 or AurIndex.nowUnix() - stamp.checked_unix >= cfg.cache_ttl_secs)) {
                triggerBackgroundIndexRefresh(io, environ_map);
            }
            const t = Timer.start(args.timings);
            const hits = try hot.searchTokensSorted(allocator, tokens, args.limit, args.sort_mode);
            defer allocator.free(hits);
            t.report(stderr, "aur_hot_simd_search");
            for (hits) |h| {
                if (args.json) {
                    if (!json_first) try stdout.writeByte(',');
                    json_first = false;
                    try stdout.writeAll("{\"source\":\"aur\",\"repo\":\"aur\",\"name\":");
                    try writeJsonStr(stdout, h.pkg.name());
                    try stdout.writeAll(",\"version\":");
                    try writeJsonStr(stdout, h.pkg.version());
                    try stdout.print(",\"votes\":{d},\"popularity\":{d:.2},\"out_of_date\":{},\"orphan\":{},\"description\":", .{
                        h.pkg.rec.num_votes,
                        h.pkg.rec.popularity,
                        h.pkg.rec.out_of_date > 0,
                        h.pkg.isOrphan(),
                    });
                    try writeJsonStr(stdout, h.pkg.description());
                    try stdout.writeByte('}');
                    continue;
                }
                if (args.quiet) {
                    try stdout.print("{s}\n", .{h.pkg.name()});
                    continue;
                }
                try stdout.print("{s}aur/{s}", .{ pal.blue, pal.reset });
                try ui.writeHighlighted(stdout, pal, pal.bold, h.pkg.name(), tokens);
                try stdout.print(" {s}{s}{s} {s}(+{d} {d:.2}){s}", .{
                    pal.green, h.pkg.version(),     pal.reset,
                    pal.dim,   h.pkg.rec.num_votes, h.pkg.rec.popularity,
                    pal.reset,
                });
                if (h.pkg.rec.out_of_date > 0) try stdout.print(" {s}[out-of-date]{s}", .{ pal.yellow, pal.reset });
                if (h.pkg.isOrphan()) try stdout.print(" {s}[orphan]{s}", .{ pal.red, pal.reset });
                if (alpm_cache.installedVersion(h.pkg.name())) |ver| {
                    const upgradable = Alpm.isNewerThan(allocator, h.pkg.version(), ver) catch false;
                    if (upgradable) {
                        try stdout.print(" {s}[installed: {s} -> {s}]{s}", .{ pal.yellow, ver, h.pkg.version(), pal.reset });
                    } else {
                        try stdout.print(" {s}[installed: {s}]{s}", .{ pal.cyan, ver, pal.reset });
                    }
                }
                try stdout.writeAll("\n    ");
                try ui.writeHighlighted(stdout, pal, pal.dim, h.pkg.description(), tokens);
                try stdout.writeByte('\n');
            }
        }
    }

    if (show_app) {
        if (AppImage.HubIndex.hasCache(io, allocator, cfg.cache_dir)) {
            const joined = try mem.join(allocator, " ", tokens);
            defer allocator.free(joined);
            if (AppImage.HubIndex.search(allocator, io, cfg.cache_dir, joined, 15)) |hits| {
                defer {
                    for (hits) |*it| it.deinit(allocator);
                    allocator.free(hits);
                }
                for (hits) |it| {
                    const src = it.github_repo orelse (it.download_url orelse "");
                    if (args.json) {
                        if (!json_first) try stdout.writeByte(',');
                        json_first = false;
                        try stdout.writeAll("{\"source\":\"appimage\",\"repo\":\"appimage\",\"name\":");
                        try writeJsonStr(stdout, it.name);
                        try stdout.writeAll(",\"ref\":");
                        try writeJsonStr(stdout, src);
                        try stdout.writeAll(",\"description\":");
                        try writeJsonStr(stdout, it.description);
                        try stdout.writeByte('}');
                        continue;
                    }
                    if (args.quiet) {
                        try stdout.print("{s}\n", .{it.name});
                        continue;
                    }
                    try stdout.print("{s}appimage/{s}", .{ pal.magenta, pal.reset });
                    try ui.writeHighlighted(stdout, pal, pal.bold, it.name, tokens);
                    try stdout.print(" {s}({s}){s}\n    ", .{ pal.cyan, src, pal.reset });
                    try ui.writeHighlighted(stdout, pal, pal.dim, it.description, tokens);
                    try stdout.writeByte('\n');
                }
            } else |_| {}
        } else if (args.filter_appimage and !args.json) {
            try stderr.writeAll("hint: run `zap app sync` to cache the AppImageHub catalog.\n");
        }
    }

    if (args.json) try stdout.writeAll("]\n");
}

const Choice = struct {
    kind: enum { repo, aur, appimage },
    target: []const u8,
    display: []const u8,
};

fn runInteractive(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: ui.Palette,
    tokens: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    var alpm_cache = try openAlpmCache(allocator, io, cfg, args.timings, stderr);
    defer alpm_cache.deinit();

    var choices: std.ArrayList(Choice) = .empty;
    defer choices.deinit(allocator);

    if (!args.filter_aur and !args.filter_appimage) {
        const repo_hits = try alpm_cache.searchTokens(allocator, tokens);
        defer allocator.free(repo_hits);
        for (repo_hits) |h| {
            if (choices.items.len >= 20) break;
            const target = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ h.repo(), h.name() });
            var row: Io.Writer.Allocating = .init(allocator);
            try row.writer.print("{s}{s}/{s}", .{ pal.magenta, h.repo(), pal.reset });
            try ui.writeHighlighted(&row.writer, pal, pal.bold, h.name(), tokens);
            try row.writer.print(" {s}{s}{s}", .{ pal.green, h.version(), pal.reset });
            if (h.installedVersion()) |iv| {
                try row.writer.print(" {s}[installed: {s}]{s}", .{ pal.cyan, iv, pal.reset });
            }
            try row.writer.print(" {s}—{s} ", .{ pal.dim, pal.reset });
            try ui.writeHighlighted(&row.writer, pal, pal.dim, h.description(), tokens);
            try choices.append(allocator, .{ .kind = .repo, .target = target, .display = try row.toOwnedSlice() });
        }
    }

    if (!args.filter_repo and !args.filter_appimage) {
        if (ensureAurIndex(allocator, io, environ_map, cfg, args.refresh_index, args.timings, stderr)) |idx_val| {
            var idx = idx_val;
            defer idx.deinit();
            const aur_hits = try idx.searchTokensSorted(allocator, tokens, 20, args.sort_mode);
            defer allocator.free(aur_hits);
            for (aur_hits) |h| {
                if (choices.items.len >= 35) break;
                var row: Io.Writer.Allocating = .init(allocator);
                try row.writer.print("{s}aur/{s}", .{ pal.blue, pal.reset });
                try ui.writeHighlighted(&row.writer, pal, pal.bold, h.pkg.name(), tokens);
                try row.writer.print(" {s}{s}{s} {s}(+{d}){s}", .{ pal.green, h.pkg.version(), pal.reset, pal.dim, h.pkg.rec.num_votes, pal.reset });
                if (h.pkg.rec.out_of_date > 0) try row.writer.print(" {s}[OOD]{s}", .{ pal.yellow, pal.reset });
                if (h.pkg.maintainer().len == 0) try row.writer.print(" {s}[orphan]{s}", .{ pal.red, pal.reset });
                if (alpm_cache.installedVersion(h.pkg.name())) |iv| {
                    try row.writer.print(" {s}[installed: {s}]{s}", .{ pal.cyan, iv, pal.reset });
                }
                try row.writer.print(" {s}—{s} ", .{ pal.dim, pal.reset });
                try ui.writeHighlighted(&row.writer, pal, pal.dim, h.pkg.description(), tokens);
                try choices.append(allocator, .{ .kind = .aur, .target = try allocator.dupe(u8, h.pkg.name()), .display = try row.toOwnedSlice() });
            }
        } else |_| {}
    }

    if (!args.filter_repo and !args.filter_aur and AppImage.HubIndex.hasCache(io, allocator, cfg.cache_dir)) {
        const joined = try mem.join(allocator, " ", tokens);
        defer allocator.free(joined);
        if (AppImage.HubIndex.search(allocator, io, cfg.cache_dir, joined, 5)) |app_hits| {
            defer {
                for (app_hits) |*it| it.deinit(allocator);
                allocator.free(app_hits);
            }
            for (app_hits) |it| {
                const spec = if (it.github_repo) |g|
                    try std.fmt.allocPrint(allocator, "gh:{s}", .{g})
                else
                    try std.fmt.allocPrint(allocator, "appimage:{s}", .{it.name});
                const disp = try std.fmt.allocPrint(allocator, "{s}appimage/{s}{s}{s} {s}— {s}{s}", .{
                    pal.magenta, pal.bold, it.name, pal.reset, pal.dim, it.description, pal.reset,
                });
                try choices.append(allocator, .{ .kind = .appimage, .target = spec, .display = disp });
            }
        } else |_| {}
    }

    const joined_q = try mem.join(allocator, " ", tokens);
    if (choices.items.len == 0) {
        try stdout.print("No packages found for '{s}'.\n", .{joined_q});
        return;
    }

    var i: usize = choices.items.len;
    while (i > 0) {
        i -= 1;
        try stdout.print("{s}{d: >2}{s} {s}\n", .{ pal.cyan, i + 1, pal.reset, choices.items[i].display });
    }
    try stdout.print("{s}==>{s} Packages to install {s}(eg: 1 2, 1-3, ^2, all){s}: ", .{ pal.mint, pal.reset, pal.dim, pal.reset });
    try stdout.flush();

    var stdin_buf: [256]u8 = undefined;
    var stdin_reader = Io.File.stdin().reader(io, &stdin_buf);
    const line_opt = stdin_reader.interface.takeDelimiter('\n') catch null;
    const line = mem.trim(u8, line_opt orelse "", " \t\r\n");
    if (line.len == 0) return;

    const selected = try parseSelection(allocator, line, choices.items.len);
    defer allocator.free(selected);
    if (selected.len == 0) return;

    var repo_pkgs: std.ArrayList([]const u8) = .empty;
    var aur_pkgs: std.ArrayList([]const u8) = .empty;
    var app_pkgs: std.ArrayList([]const u8) = .empty;
    for (selected) |num| {
        const ch = choices.items[num - 1];
        switch (ch.kind) {
            .repo => try repo_pkgs.append(allocator, ch.target),
            .aur => try aur_pkgs.append(allocator, ch.target),
            .appimage => try app_pkgs.append(allocator, ch.target),
        }
    }

    if (repo_pkgs.items.len > 0) {
        var cmd: std.ArrayList([]const u8) = .empty;
        try cmd.append(allocator, "-S");
        if (args.needed) try cmd.append(allocator, "--needed");
        if (args.noconfirm) try cmd.append(allocator, "--noconfirm");
        try cmd.append(allocator, "--");
        try cmd.appendSlice(allocator, repo_pkgs.items);
        const rc = try runPacman(allocator, io, environ_map, cfg.sudoProgram(), cmd.items, true);
        if (rc != 0) return error.NonzeroStatus;
    }
    if (aur_pkgs.items.len > 0) {
        if (c.geteuid() == 0) return error.RefusingRootBuild;
        try runAurInstallOrUpdate(allocator, io, environ_map, cfg, args, aur_pkgs.items, pal, stderr);
    }
    for (app_pkgs.items) |spec| {
        try AppImage.install(allocator, io, environ_map, cfg, spec, stderr);
    }
}

fn writeListKv(stdout: *Io.Writer, pal: ui.Palette, label: []const u8, view: AurIndex.PackageView, ls: AurIndex.ListSlice) !void {
    if (ls.count == 0) return;
    try stdout.print("  {s}{s:<17}{s} :", .{ pal.bold, label, pal.reset });
    for (0..ls.count) |i| {
        try stdout.print(" {s}", .{view.listSlice(ls, i)});
    }
    try stdout.writeByte('\n');
}

fn printAurInfoView(stdout: *Io.Writer, pal: ui.Palette, alpm_cache: *const AlpmCache, view: AurIndex.PackageView) !void {
    var d1: [32]u8 = undefined;
    var d2: [32]u8 = undefined;
    var d3: [32]u8 = undefined;
    var vb: [64]u8 = undefined;

    try ui.kv(stdout, pal, "Repository", "aur");
    try ui.kv(stdout, pal, "Name", view.name());
    try ui.kv(stdout, pal, "Package Base", view.pkgbase());
    try stdout.print("  {s}{s:<17}{s} : {s}{s}{s}\n", .{ pal.bold, "Version", pal.reset, pal.green, view.version(), pal.reset });
    if (alpm_cache.installedVersion(view.name())) |iv| {
        try stdout.print("  {s}{s:<17}{s} : {s}{s}{s}\n", .{ pal.bold, "Installed", pal.reset, pal.cyan, iv, pal.reset });
    }
    try ui.kv(stdout, pal, "Description", view.description());
    try ui.kv(stdout, pal, "URL", if (view.url().len > 0) view.url() else "(none)");
    try stdout.print("  {s}{s:<17}{s} : https://aur.archlinux.org/packages/{s}\n", .{ pal.bold, "AUR URL", pal.reset, view.name() });
    if (view.maintainer().len > 0) {
        try ui.kv(stdout, pal, "Maintainer", view.maintainer());
    } else {
        try stdout.print("  {s}{s:<17}{s} : {s}(orphan){s}\n", .{ pal.bold, "Maintainer", pal.reset, pal.red, pal.reset });
    }
    try writeListKv(stdout, pal, "Licenses", view, view.rec.license);
    try writeListKv(stdout, pal, "Provides", view, view.rec.provides);
    try writeListKv(stdout, pal, "Conflicts", view, view.rec.conflicts);
    try writeListKv(stdout, pal, "Replaces", view, view.rec.replaces);
    try writeListKv(stdout, pal, "Depends On", view, view.rec.depends);
    try writeListKv(stdout, pal, "Make Deps", view, view.rec.make_depends);
    try writeListKv(stdout, pal, "Check Deps", view, view.rec.check_depends);
    try writeListKv(stdout, pal, "Optional Deps", view, view.rec.opt_depends);
    try ui.kv(stdout, pal, "Votes / Pop", std.fmt.bufPrint(&vb, "{d} / {d:.2}", .{ view.rec.num_votes, view.rec.popularity }) catch "?");
    try ui.kv(stdout, pal, "First Submitted", ui.formatDate(&d1, view.rec.first_submitted));
    try ui.kv(stdout, pal, "Last Modified", ui.formatDate(&d2, view.rec.last_modified));
    if (view.rec.out_of_date > 0) {
        try stdout.print("  {s}{s:<17}{s} : {s}Yes ({s}){s}\n", .{ pal.bold, "Out of Date", pal.reset, pal.yellow, ui.formatDate(&d3, view.rec.out_of_date), pal.reset });
    } else {
        try ui.kv(stdout, pal, "Out of Date", "No");
    }
}

fn runInfo(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: ui.Palette,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    var alpm_cache = try openAlpmCache(allocator, io, cfg, args.timings, stderr);
    defer alpm_cache.deinit();

    var idx_opt: ?AurIndex = if (!args.filter_repo)
        ensureAurIndex(allocator, io, environ_map, cfg, args.refresh_index, args.timings, stderr) catch null
    else
        null;
    defer if (idx_opt) |*i| i.deinit();

    for (args.pkgs.items) |raw_pkg| {
        const spec = TargetSpec.parse(raw_pkg);
        if (spec.repo) |prefix| {
            if (mem.eql(u8, prefix, "aur")) {
                if (idx_opt) |*idx| {
                    if (idx.get(spec.name)) |view| {
                        try printAurInfoView(stdout, pal, &alpm_cache, view);
                        continue;
                    }
                }
                try stderr.print("error: package '{s}' was not found in AUR\n", .{spec.name});
                return error.ZeroResultsFromAurQuery;
            }
            if (mem.eql(u8, prefix, "appimage")) {
                try AppImage.info(allocator, io, cfg, spec.name, stdout);
                continue;
            }
            if (alpm_cache.findSyncPkgInRepo(prefix, spec.name) != null) {
                try stdout.flush();
                _ = try runPacman(allocator, io, environ_map, cfg.sudoProgram(), &.{ "-Si", raw_pkg }, false);
                continue;
            }
            try stderr.print("error: package '{s}' was not found\n", .{raw_pkg});
            return error.NonzeroStatus;
        }

        if (!args.filter_aur and alpm_cache.findSyncPkg(spec.name) != null) {
            try stdout.flush();
            _ = try runPacman(allocator, io, environ_map, cfg.sudoProgram(), &.{ "-Si", spec.name }, false);
            continue;
        }
        if (!args.filter_repo) {
            if (idx_opt) |*idx| {
                if (idx.get(spec.name)) |view| {
                    try printAurInfoView(stdout, pal, &alpm_cache, view);
                    continue;
                }
            }
        }
        AppImage.info(allocator, io, cfg, spec.name, stdout) catch {
            try stderr.print("error: package '{s}' was not found\n", .{raw_pkg});
            return error.ZeroResultsFromAurQuery;
        };
    }
}

fn stripDepName(raw: []const u8) []const u8 {
    var s = mem.trim(u8, raw, " \t");
    for ([_][]const u8{ ">=", "<=", "==", "=", ">", "<" }) |op| {
        if (mem.indexOf(u8, s, op)) |i| {
            s = mem.trim(u8, s[0..i], " \t");
            break;
        }
    }
    return s;
}

fn printDepNode(
    stdout: *Io.Writer,
    pal: ui.Palette,
    alpm_cache: *const AlpmCache,
    idx: *const AurIndex,
    visited: *std.StringHashMapUnmanaged(void),
    allocator: std.mem.Allocator,
    raw_dep: []const u8,
    kind_label: []const u8,
    depth: usize,
) !void {
    const dep_name = stripDepName(raw_dep);
    if (dep_name.len == 0) return;

    for (0..depth) |_| try stdout.writeAll("  ");
    try stdout.print("{s}├─{s} ", .{ pal.dim, pal.reset });

    if (alpm_cache.installedVersion(dep_name)) |iv| {
        try stdout.print("{s}[installed]{s} {s} {s}({s}, {s}){s}\n", .{ pal.cyan, pal.reset, raw_dep, pal.dim, iv, kind_label, pal.reset });
        return;
    }
    if (alpm_cache.findSyncPkg(dep_name)) |hit| {
        try stdout.print("{s}[{s}]{s} {s} {s}({s}, {s}){s}\n", .{ pal.green, hit.repo(), pal.reset, raw_dep, pal.dim, hit.version(), kind_label, pal.reset });
        return;
    }
    if (idx.get(dep_name)) |view| {
        try stdout.print("{s}[aur]{s} {s} {s}({s}, {s}){s}\n", .{ pal.blue, pal.reset, raw_dep, pal.dim, view.version(), kind_label, pal.reset });
        if (depth < 3 and !visited.contains(view.name())) {
            try visited.put(allocator, view.name(), {});
            for (0..view.rec.depends.count) |i| {
                try printDepNode(stdout, pal, alpm_cache, idx, visited, allocator, view.listSlice(view.rec.depends, i), "dep", depth + 1);
            }
        }
        return;
    }
    try stdout.print("{s}[provider/missing]{s} {s} {s}({s}){s}\n", .{ pal.yellow, pal.reset, raw_dep, pal.dim, kind_label, pal.reset });
}

fn runPlan(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: ui.Palette,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    var alpm_cache = try openAlpmCache(allocator, io, cfg, args.timings, stderr);
    defer alpm_cache.deinit();
    var idx = try ensureAurIndex(allocator, io, environ_map, cfg, args.refresh_index, args.timings, stderr);
    defer idx.deinit();

    var visited: std.StringHashMapUnmanaged(void) = .empty;
    defer visited.deinit(allocator);

    for (args.pkgs.items) |raw_pkg| {
        if (AppImage.looksLikeAppImageTarget(raw_pkg)) {
            try stdout.print("{s}[appimage]{s} {s}\n", .{ pal.magenta, pal.reset, raw_pkg });
            continue;
        }
        const spec = TargetSpec.parse(raw_pkg);
        const force_aur = args.filter_aur or (spec.repo != null and mem.eql(u8, spec.repo.?, "aur"));
        if (!force_aur) {
            const sync_hit = if (spec.repo) |r|
                alpm_cache.findSyncPkgInRepo(r, spec.name)
            else
                alpm_cache.findSyncPkg(spec.name);
            if (sync_hit) |hit| {
                try stdout.print("{s}[{s}]{s} {s}{s}{s} {s}\n", .{ pal.green, hit.repo(), pal.reset, pal.bold, hit.name(), pal.reset, hit.version() });
                continue;
            }
        }
        if (idx.get(spec.name)) |view| {
            try stdout.print("{s}[aur]{s} {s}{s}{s} {s} {s}(base: {s}){s}\n", .{ pal.blue, pal.reset, pal.bold, view.name(), pal.reset, view.version(), pal.dim, view.pkgbase(), pal.reset });
            try visited.put(allocator, view.name(), {});
            for (0..view.rec.depends.count) |i| {
                try printDepNode(stdout, pal, &alpm_cache, &idx, &visited, allocator, view.listSlice(view.rec.depends, i), "dep", 0);
            }
            for (0..view.rec.make_depends.count) |i| {
                try printDepNode(stdout, pal, &alpm_cache, &idx, &visited, allocator, view.listSlice(view.rec.make_depends, i), "make", 0);
            }
        } else {
            try stdout.print("{s}[missing]{s} {s}\n", .{ pal.red, pal.reset, raw_pkg });
        }
    }
}

fn runUpgradePreview(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: ui.Palette,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    try ui.boxHeader(stdout, pal, "zap Upgrade Preview (--dry-run)", "No packages will be modified");

    var alpm_cache = try openAlpmCache(allocator, io, cfg, args.timings, stderr);
    defer alpm_cache.deinit();

    var repo_n: usize = 0;
    var aur_n: usize = 0;
    var app_n: usize = 0;
    var core_n: usize = 0;

    var alpm_groups: ?Alpm = if (cfg.ignore_group.items.len > 0)
        Alpm.init(allocator, .{ .repos = cfg.repos.items }) catch null
    else
        null;
    defer if (alpm_groups) |*a| a.deinit();

    if (!args.filter_aur) {
        for (alpm_cache.local_records) |*rec| {
            const lv: AlpmCache.LocalView = .{ .cache = &alpm_cache, .rec = rec };
            if (lv.isForeign() or cfg.isIgnoredPkg(lv.name())) continue;
            if (alpm_groups) |*a| {
                if (a.isPkgInIgnoredGroup(lv.name(), cfg.ignore_group.items) catch false) continue;
            }
            const nv = lv.syncNewVersion() orelse continue;
            if (repo_n == 0) try ui.section(stdout, pal, "Official Repository Updates");
            repo_n += 1;
            const is_core = ui.isCriticalPkg(lv.name());
            if (is_core) core_n += 1;
            try stdout.print("  {s}{s:<30}{s} {s} -> {s}{s}{s}", .{ pal.bold, lv.name(), pal.reset, lv.version(), pal.green, nv, pal.reset });
            if (is_core) try stdout.print(" {s}[CORE]{s}", .{ pal.red, pal.reset });
            try stdout.writeByte('\n');
        }
    }

    // Launch AppImage GitHub Release check concurrently with AUR RPC check using a thread-safe allocator.
    const AppThreadCtx = struct {
        io_h: Io,
        env_h: *const std.process.Environ.Map,
        cfg_h: *const Config,
        result: ?[]AppImage.PendingUpdate = null,
        fn run(ctx: *@This()) void {
            ctx.result = AppImage.checkPendingUpdates(std.heap.page_allocator, ctx.io_h, ctx.env_h, ctx.cfg_h) catch null;
        }
    };
    var app_ctx: AppThreadCtx = .{ .io_h = io, .env_h = environ_map, .cfg_h = cfg };
    var app_thread: ?std.Thread = if (cfg.appimage_upgrade or args.filter_appimage)
        std.Thread.spawn(.{}, AppThreadCtx.run, .{&app_ctx}) catch null
    else
        null;
    defer if (app_thread) |t| t.join();

    if (!args.filter_repo) {
        var foreign_names: std.ArrayList([]const u8) = .empty;
        for (alpm_cache.local_records) |*rec| {
            const lv: AlpmCache.LocalView = .{ .cache = &alpm_cache, .rec = rec };
            if (!lv.isForeign() or cfg.isIgnoredPkg(lv.name())) continue;
            try foreign_names.append(allocator, lv.name());
        }
        if (foreign_names.items.len > 0) {
            var req = Request.init(allocator, io);
            defer req.deinit();
            if (aur.queryAll(allocator, &req, foreign_names.items)) |resp| {
                defer allocator.free(resp.results);
                for (resp.results) |info_item| {
                    const lv = alpm_cache.getLocal(info_item.name) orelse continue;
                    if (try Alpm.isNewerThan(allocator, info_item.version, lv.version())) {
                        if (aur_n == 0) try ui.section(stdout, pal, "AUR Updates");
                        aur_n += 1;
                        try stdout.print("  {s}{s:<30}{s} {s} -> {s}{s}{s} {s}[AUR]{s}\n", .{
                            pal.bold, info_item.name, pal.reset, lv.version(), pal.green, info_item.version, pal.reset, pal.blue, pal.reset,
                        });
                    }
                }
            } else |_| {
                try stderr.writeAll("warning: live AUR check failed; falling back to local index.\n");
                if (ensureAurIndex(allocator, io, environ_map, cfg, false, false, stderr)) |idx_val| {
                    var idx = idx_val;
                    defer idx.deinit();
                    for (foreign_names.items) |fname| {
                        const lv = alpm_cache.getLocal(fname) orelse continue;
                        const view = idx.get(fname) orelse continue;
                        if (try Alpm.isNewerThan(allocator, view.version(), lv.version())) {
                            if (aur_n == 0) try ui.section(stdout, pal, "AUR Updates (cached)");
                            aur_n += 1;
                            try stdout.print("  {s}{s:<30}{s} {s} -> {s}{s}{s} {s}[AUR]{s}\n", .{
                                pal.bold, fname, pal.reset, lv.version(), pal.green, view.version(), pal.reset, pal.blue, pal.reset,
                            });
                        }
                    }
                } else |_| {}
            }
        }
    }

    if (app_thread) |t| {
        t.join();
        app_thread = null;
    }
    if (app_ctx.result) |app_ups| {
        defer {
            for (app_ups) |*u| u.deinit(std.heap.page_allocator);
            std.heap.page_allocator.free(app_ups);
        }
        for (app_ups) |u| {
            if (app_n == 0) try ui.section(stdout, pal, "AppImage Updates");
            app_n += 1;
            try stdout.print("  {s}{s:<30}{s} {s} -> {s}{s}{s} {s}[APP]{s}\n", .{
                pal.bold, u.id, pal.reset, u.old_version, pal.green, u.new_version, pal.reset, pal.magenta, pal.reset,
            });
        }
    }

    var l1_buf: [112]u8 = undefined;
    var l2_buf: [96]u8 = undefined;
    var l3_buf: [96]u8 = undefined;
    const l1 = std.fmt.bufPrint(&l1_buf, "Pending: {d} repo · {d} AUR · {d} AppImage ({d} total)", .{ repo_n, aur_n, app_n, repo_n + aur_n + app_n }) catch "";
    const l2 = if (core_n > 0)
        std.fmt.bufPrint(&l2_buf, "Notice : {d} [CORE] package(s) — reboot advised after upgrade", .{core_n}) catch ""
    else
        "Status : No core reboot-sensitive packages pending";
    try stdout.writeByte('\n');
    if (Audit.cachedSummary(allocator, io, cfg)) |cve_n| {
        const l3 = std.fmt.bufPrint(&l3_buf, "Audit  : {d} cached Arch CVE advisory match(es)", .{cve_n}) catch "";
        try ui.boxFooter(stdout, pal, core_n == 0 and cve_n == 0, if (repo_n + aur_n + app_n == 0) "System Up to Date" else "Preview Complete", &.{ l1, l2, l3 });
    } else {
        try ui.boxFooter(stdout, pal, core_n == 0, if (repo_n + aur_n + app_n == 0) "System Up to Date" else "Preview Complete", &.{ l1, l2 });
    }
}

fn runListUpdates(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: ui.Palette,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !usize {
    const t_total = Timer.start(args.timings);
    const any_filter = args.filter_repo or args.filter_aur;
    const show_repo = !any_filter or args.filter_repo;
    const show_aur = !any_filter or args.filter_aur;

    var alpm_cache = try openAlpmCache(allocator, io, cfg, args.timings, stderr);
    defer alpm_cache.deinit();

    var count: usize = 0;
    var json_first = true;
    if (args.json) try stdout.writeByte('[');

    const emitUpdate = struct {
        fn call(w: *Io.Writer, p: ui.Palette, quiet: bool, as_json: bool, first: *bool, source: []const u8, name: []const u8, old_v: []const u8, new_v: []const u8) !void {
            if (as_json) {
                if (!first.*) try w.writeByte(',');
                first.* = false;
                try w.print("{{\"source\":\"{s}\",\"name\":", .{source});
                try writeJsonStr(w, name);
                try w.writeAll(",\"old_version\":");
                try writeJsonStr(w, old_v);
                try w.writeAll(",\"new_version\":");
                try writeJsonStr(w, new_v);
                try w.print(",\"core\":{}}}", .{ui.isCriticalPkg(name)});
                return;
            }
            if (quiet) {
                try w.print("{s}\n", .{name});
                return;
            }
            try w.print("{s}{s}{s} {s} -> {s}{s}{s}\n", .{ p.bold, name, p.reset, old_v, p.green, new_v, p.reset });
        }
    }.call;

    if (show_repo) {
        var alpm_groups: ?Alpm = if (cfg.ignore_group.items.len > 0)
            Alpm.init(allocator, .{ .repos = cfg.repos.items }) catch null
        else
            null;
        defer if (alpm_groups) |*a| a.deinit();

        for (alpm_cache.local_records) |*rec| {
            const lv: AlpmCache.LocalView = .{ .cache = &alpm_cache, .rec = rec };
            if (lv.isForeign() or cfg.isIgnoredPkg(lv.name())) continue;
            if (alpm_groups) |*a| {
                if (a.isPkgInIgnoredGroup(lv.name(), cfg.ignore_group.items) catch false) continue;
            }
            const new_ver = lv.syncNewVersion() orelse continue;
            try emitUpdate(stdout, pal, args.quiet, args.json, &json_first, "repo", lv.name(), lv.version(), new_ver);
            count += 1;
        }
    }

    if (show_aur) {
        var stamp = AurIndex.loadStamp(io, allocator, cfg.cache_dir);
        defer stamp.deinit(allocator);
        const index_very_fresh = !args.refresh_index and stamp.checked_unix > 0 and
            (AurIndex.nowUnix() - stamp.checked_unix < 300);

        var handled = false;
        if (index_very_fresh) {
            if (AurIndex.open(io, allocator, cfg.cache_dir)) |idx_val| {
                var idx = idx_val;
                defer idx.deinit();
                for (alpm_cache.local_records) |*rec| {
                    const lv: AlpmCache.LocalView = .{ .cache = &alpm_cache, .rec = rec };
                    if (!lv.isForeign() or cfg.isIgnoredPkg(lv.name())) continue;
                    const view = idx.get(lv.name()) orelse continue;
                    if (try Alpm.isNewerThan(allocator, view.version(), lv.version())) {
                        try emitUpdate(stdout, pal, args.quiet, args.json, &json_first, "aur", lv.name(), lv.version(), view.version());
                        count += 1;
                    }
                }
                handled = true;
            } else |_| {}
        }

        if (!handled) {
            if (!args.refresh_index and (stamp.checked_unix == 0 or AurIndex.nowUnix() - stamp.checked_unix >= cfg.cache_ttl_secs)) {
                triggerBackgroundIndexRefresh(io, environ_map);
            }

            var foreign_names: std.ArrayList([]const u8) = .empty;
            for (alpm_cache.local_records) |*rec| {
                const lv: AlpmCache.LocalView = .{ .cache = &alpm_cache, .rec = rec };
                if (!lv.isForeign() or cfg.isIgnoredPkg(lv.name())) continue;
                try foreign_names.append(allocator, lv.name());
            }

            if (args.refresh_index) {
                var idx = try ensureAurIndex(allocator, io, environ_map, cfg, true, args.timings, stderr);
                defer idx.deinit();
                for (foreign_names.items) |fname| {
                    const lv = alpm_cache.getLocal(fname) orelse continue;
                    const view = idx.get(fname) orelse continue;
                    if (try Alpm.isNewerThan(allocator, view.version(), lv.version())) {
                        try emitUpdate(stdout, pal, args.quiet, args.json, &json_first, "aur", fname, lv.version(), view.version());
                        count += 1;
                    }
                }
            } else if (foreign_names.items.len > 0) {
                var req = Request.init(allocator, io);
                defer req.deinit();
                if (aur.queryAll(allocator, &req, foreign_names.items)) |resp| {
                    defer allocator.free(resp.results);
                    for (resp.results) |info_item| {
                        const lv = alpm_cache.getLocal(info_item.name) orelse continue;
                        if (try Alpm.isNewerThan(allocator, info_item.version, lv.version())) {
                            try emitUpdate(stdout, pal, args.quiet, args.json, &json_first, "aur", info_item.name, lv.version(), info_item.version);
                            count += 1;
                        }
                    }
                } else |_| {
                    var idx = try ensureAurIndex(allocator, io, environ_map, cfg, false, args.timings, stderr);
                    defer idx.deinit();
                    for (foreign_names.items) |fname| {
                        const lv = alpm_cache.getLocal(fname) orelse continue;
                        const view = idx.get(fname) orelse continue;
                        if (try Alpm.isNewerThan(allocator, view.version(), lv.version())) {
                            try emitUpdate(stdout, pal, args.quiet, args.json, &json_first, "aur", fname, lv.version(), view.version());
                            count += 1;
                        }
                    }
                }
            }
        }
    }

    if (args.json) try stdout.writeAll("]\n");
    t_total.report(stderr, "list_updates_total");
    return count;
}

fn runCleanCache(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    stderr: *Io.Writer,
) !u8 {
    var cmd: std.ArrayList([]const u8) = .empty;
    try cmd.append(allocator, if (args.clean_all) "-Scc" else "-Sc");
    if (args.noconfirm) try cmd.append(allocator, "--noconfirm");
    const rc = if (!args.filter_aur)
        try runPacman(allocator, io, environ_map, cfg.sudoProgram(), cmd.items, true)
    else
        0;

    if (args.clean_all) {
        for ([_][]const u8{ "aur.idx", "aur-hot.idx", "aur.idx.stamp", "alpm.idx", "makepkg.zap.conf", "arch-news.xml", "security-all.json", "stats-cache.json" }) |fname| {
            const p = try Dir.path.join(allocator, &.{ cfg.cache_dir, fname });
            defer allocator.free(p);
            Dir.deleteFileAbsolute(io, p) catch {};
        }
        cleanStaleDownloadTmps(allocator, io, cfg.cache_dir);
        if (BuildOverlay.cleanTmpfsBuildDirSafe(io, 120)) {
            try stderr.print(":: Cleaned zap caches in {s}\n", .{cfg.cache_dir});
        } else {
            try stderr.print(":: Cleaned zap caches in {s} (skipped active /tmp/zap-build)\n", .{cfg.cache_dir});
        }
    } else {
        const p = try Dir.path.join(allocator, &.{ cfg.cache_dir, "alpm.idx" });
        defer allocator.free(p);
        Dir.deleteFileAbsolute(io, p) catch {};
        cleanStaleDownloadTmps(allocator, io, cfg.cache_dir);
        if (BuildOverlay.cleanTmpfsBuildDirSafe(io, 120)) {
            try stderr.writeAll(":: Cleaned temporary zap build cache\n");
        } else {
            try stderr.writeAll(":: Cleaned temporary index cache (skipped active /tmp/zap-build)\n");
        }
    }
    return rc;
}

fn cleanStaleDownloadTmps(allocator: std.mem.Allocator, io: Io, cache_dir: []const u8) void {
    var dir = Dir.openDirAbsolute(io, cache_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if ((mem.startsWith(u8, entry.name, "appimage-dl") or mem.startsWith(u8, entry.name, "skill-dl")) and mem.endsWith(u8, entry.name, ".tmp")) {
            const full = Dir.path.join(allocator, &.{ cache_dir, entry.name }) catch continue;
            defer allocator.free(full);
            Dir.deleteFileAbsolute(io, full) catch {};
        }
    }
}

fn runCleanOrphans(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    stderr: *Io.Writer,
) !u8 {
    const res = try std.process.run(allocator, io, .{
        .argv = &.{ "pacman", "-Qdtq" },
        .environ_map = environ_map,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    var orphans: std.ArrayList([]const u8) = .empty;
    var it = mem.tokenizeAny(u8, res.stdout, " \t\r\n");
    while (it.next()) |pkg| try orphans.append(allocator, pkg);

    if (orphans.items.len == 0) {
        try stderr.writeAll(":: No orphaned packages to remove.\n");
        return 0;
    }

    var core_hits: usize = 0;
    try stderr.print(":: Found {d} orphaned package(s):\n", .{orphans.items.len});
    for (orphans.items) |pkg| {
        const is_core = ui.isCriticalPkg(pkg);
        if (is_core) core_hits += 1;
        try stderr.print("   • {s}{s}\n", .{ pkg, if (is_core) " [CORE]" else "" });
    }
    if (core_hits > 0) {
        try stderr.print("WARNING: {d} [CORE] package(s) appeared in orphan list — double-check before removing!\n", .{core_hits});
    }
    try stderr.flush();
    if (args.dry_run) {
        try stderr.writeAll(":: Dry-run: no packages removed.\n");
        return 0;
    }

    var cmd: std.ArrayList([]const u8) = .empty;
    try cmd.append(allocator, "-Rns");
    if (args.noconfirm) try cmd.append(allocator, "--noconfirm");
    try cmd.append(allocator, "--");
    try cmd.appendSlice(allocator, orphans.items);
    return try runPacman(allocator, io, environ_map, cfg.sudoProgram(), cmd.items, true);
}

fn runGetPkgbuild(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: ui.Palette,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    const t = Timer.start(args.timings);
    var idx_opt: ?AurIndex = ensureAurIndex(allocator, io, environ_map, cfg, false, args.timings, stderr) catch null;
    defer if (idx_opt) |*i| i.deinit();

    for (args.pkgs.items) |raw_pkg| {
        const spec = TargetSpec.parse(raw_pkg);
        const pkg = spec.name;
        const base = if (idx_opt) |*idx|
            if (idx.get(pkg)) |v| v.pkgbase() else pkg
        else
            pkg;
        if (!BuildOverlay.isSafePkgbase(base)) {
            try stderr.print("error: invalid package name '{s}'\n", .{raw_pkg});
            return error.InvalidPackageName;
        }
        if (args.print_pkgbuild) {
            const url = try std.fmt.allocPrint(allocator, "https://aur.archlinux.org/cgit/aur.git/plain/PKGBUILD?h={s}", .{base});
            defer allocator.free(url);
            var resp = try http.get(allocator, url, .{ .timeout_secs = 20, .max_bytes = 2 * 1024 * 1024 });
            defer resp.deinit(allocator);
            if (resp.meta.status != 200) return error.HttpErrorStatus;

            const is_tty = c.isatty(std.posix.STDOUT_FILENO) != 0;
            if (is_tty and !args.raw_output) {
                _ = PkgbuildGuard.printWarningsForText(allocator, base, resp.body, pal, stderr);
                if (std.process.spawn(io, .{
                    .argv = &.{ "bat", "--paging=never", "--style=plain", "--language=bash" },
                    .environ_map = environ_map,
                    .stdin = .pipe,
                    .stdout = .inherit,
                    .stderr = .inherit,
                })) |child_val| {
                    var child = child_val;
                    if (child.stdin) |*sin| {
                        sin.writeStreamingAll(io, resp.body) catch {};
                        sin.close(io);
                        child.stdin = null;
                    }
                    _ = child.wait(io) catch {};
                    continue;
                } else |_| {}
            }
            try stdout.writeAll(resp.body);
        } else {
            const url = try std.fmt.allocPrint(allocator, "{s}/{s}.tar.gz", .{ aur.snapshot, base });
            defer allocator.free(url);
            var resp = try http.get(allocator, url, .{ .timeout_secs = 30, .max_bytes = 16 * 1024 * 1024 });
            defer resp.deinit(allocator);
            if (resp.meta.status != 200) return error.HttpErrorStatus;

            try Snapshot.validateArchive(allocator, resp.body);
            const dest = try std.fmt.allocPrint(allocator, "{s}", .{base});
            defer allocator.free(dest);
            const existing_pb = try Dir.path.join(allocator, &.{ dest, "PKGBUILD" });
            defer allocator.free(existing_pb);
            if (!args.noconfirm) {
                if (Dir.cwd().access(io, existing_pb, .{})) |_| {
                    try stderr.print("error: '{s}' already exists; move/remove it or pass --noconfirm to overwrite.\n", .{existing_pb});
                    return error.AlreadyExists;
                } else |_| {}
            }
            if (Dir.cwd().statFile(io, dest, .{ .follow_symlinks = false })) |st| {
                if (st.kind != .directory) return error.InvalidDestination;
            } else |_| {
                try Dir.cwd().createDirPath(io, dest);
            }
            var dir = try Dir.cwd().openDir(io, dest, .{ .follow_symlinks = false });
            defer dir.close(io);
            try dir.writeFile(io, .{ .sub_path = ".snap.tar.gz", .data = resp.body });
            defer dir.deleteFile(io, ".snap.tar.gz") catch {};
            try Snapshot.extractTarGz(io, dir, ".snap.tar.gz");
            try stderr.print("Downloaded snapshot -> ./{s}/\n", .{base});
        }
    }
    t.report(stderr, "get_pkgbuild");
}

fn runInstall(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    _: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    if (args.use_chroot) {
        try stderr.writeAll("zap: --chroot is currently only supported with `zap -Bi [dir]`.\n");
        try stderr.flush();
        return error.UnsupportedFlag;
    }
    if (args.has_custom_db) {
        const rc = try runPacman(allocator, io, environ_map, cfg.sudoProgram(), args.raw_args.items, true);
        if (rc != 0) return error.NonzeroStatus;
        return;
    }

    var alpm_cache = try openAlpmCache(allocator, io, cfg, args.timings, stderr);
    defer alpm_cache.deinit();

    var repo_targets: std.ArrayList([]const u8) = .empty;
    var aur_targets: std.ArrayList([]const u8) = .empty;
    var app_targets: std.ArrayList([]const u8) = .empty;

    for (args.pkgs.items) |raw_pkg| {
        if (args.filter_appimage or AppImage.looksLikeAppImageTarget(raw_pkg)) {
            try app_targets.append(allocator, raw_pkg);
            continue;
        }
        const spec = TargetSpec.parse(raw_pkg);
        if (spec.repo) |prefix| {
            if (mem.eql(u8, prefix, "aur")) {
                try aur_targets.append(allocator, spec.name);
            } else if (mem.eql(u8, prefix, "appimage")) {
                try app_targets.append(allocator, spec.name);
            } else {
                try repo_targets.append(allocator, raw_pkg);
            }
            continue;
        }
        if (args.filter_aur) {
            try aur_targets.append(allocator, spec.name);
        } else if (alpm_cache.findSyncPkg(spec.name) != null) {
            try repo_targets.append(allocator, spec.name);
        } else {
            try aur_targets.append(allocator, spec.name);
        }
    }

    if (repo_targets.items.len > 0) {
        var cmd: std.ArrayList([]const u8) = .empty;
        try cmd.append(allocator, "-S");
        if (args.needed) try cmd.append(allocator, "--needed");
        if (args.noconfirm) try cmd.append(allocator, "--noconfirm");
        try cmd.append(allocator, "--");
        try cmd.appendSlice(allocator, repo_targets.items);
        const rc = try runPacman(allocator, io, environ_map, cfg.sudoProgram(), cmd.items, true);
        if (rc != 0) return error.NonzeroStatus;
    }
    if (aur_targets.items.len > 0) {
        if (c.geteuid() == 0) {
            try stderr.writeAll("zap: refusing to build AUR packages as root.\n");
            return error.RefusingRootBuild;
        }
        try runAurInstallOrUpdate(allocator, io, environ_map, cfg, args, aur_targets.items, ui.Palette.init(useColor(environ_map)), stderr);
    }
    for (app_targets.items) |t| {
        try AppImage.installWithOptions(allocator, io, environ_map, cfg, t, .{
            .allow_http = args.allow_insecure_http,
            .allow_unsandboxed_extract = args.allow_unsandboxed_extract,
        }, stderr);
    }
}

fn runAurInstallOrUpdate(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pkg_list: []const []const u8,
    pal: ui.Palette,
    stderr: *Io.Writer,
) !void {
    var pacman = try Pacman.init(allocator, io, environ_map);
    defer pacman.deinit();
    pacman.repos = cfg.repos.items;
    pacman.use_ccache = cfg.use_ccache;
    pacman.use_sccache = cfg.use_sccache;
    pacman.use_mold = cfg.use_mold;
    pacman.check_devel = cfg.devel;
    pacman.needed = args.needed;
    pacman.ignore_pkgs = cfg.ignore_pkg.items;
    pacman.sudo_program = cfg.sudoProgram();
    const vcs_path = Dir.path.join(allocator, &.{ cfg.data_dir, "vcs.json" }) catch null;
    defer if (vcs_path) |vp| allocator.free(vp);
    pacman.vcs_cache_path = vcs_path;

    pacman.tmpfs_cfg = cfg;
    var overlay = BuildOverlay.writeOverlayOpt(allocator, io, cfg, null) catch null;
    defer if (overlay) |*ov| ov.deinit(allocator);
    if (overlay) |ov| {
        pacman.makepkg_conf = ov.conf_path;
        if (cfg.use_tmpfs or ov.used_fast_pkg) {
            try stderr.print("{s}::{s} Build tuning: PKGEXT={s}, tmpfs={s}\n", .{
                pal.blue,
                pal.reset,
                if (ov.used_fast_pkg) ".pkg.tar" else "default",
                if (cfg.use_tmpfs) "per-pkg" else "off",
            });
            try stderr.flush();
        }
    }

    var sudo_loop = SudoLoop.start(io, environ_map, cfg.sudoProgram());
    if (cfg.sudo_loop) sudo_loop.begin();
    defer sudo_loop.stop();

    try pacman.installOrUpdate(pkg_list);
}

fn runSkill(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: ui.Palette,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    switch (args.skill_action) {
        .help => {
            try stdout.writeAll(
                \\usage: zap skill <sync|search|install|list|info|scan|update|rollback|remove|targets|link|unlink|doctor> [args...]
                \\  options: --target=<auto|all|agents|antigravity|gemini|opencode|claude|codex|cursor|windsurf|cline|roo|copilot|goose|amp|factory|kiro|trae|qwen|continue|path:/abs/dir>
                \\           --skip-review  --noconfirm  --json  -q
                \\
            );
            return 0;
        },
        .sync => {
            try stderr.writeAll(":: Syncing verified skill mirror index...\n");
            try stderr.flush();
            const n = try Skill.syncIndex(allocator, io, cfg);
            try stdout.print("Skills mirror synced: {d} skill(s) available.\n", .{n});
            return 0;
        },
        .search => {
            const q = try mem.join(allocator, " ", args.pkgs.items);
            try Skill.searchIndex(allocator, io, cfg, q, args.quiet, args.json, pal, stdout);
            return 0;
        },
        .install => {
            if (args.pkgs.items.len == 0) return error.MissingSkillSource;
            for (args.pkgs.items) |src| {
                try Skill.install(allocator, io, environ_map, cfg, src, args.skill_target, args.skip_review, args.noconfirm, pal, stderr);
            }
            return 0;
        },
        .list => {
            try Skill.listSkills(allocator, io, cfg, args.quiet, args.json, pal, stdout);
            return 0;
        },
        .info => {
            if (args.pkgs.items.len == 0) return error.MissingSkillId;
            try Skill.infoSkill(allocator, io, cfg, args.pkgs.items[0], stdout);
            return 0;
        },
        .scan => {
            if (args.pkgs.items.len == 0) return error.MissingSkillTarget;
            return try Skill.scanTarget(allocator, io, environ_map, cfg, args.pkgs.items[0], pal, stdout, stderr);
        },
        .update => {
            const target: ?[]const u8 = if (args.pkgs.items.len > 0) args.pkgs.items[0] else null;
            try Skill.updateSkills(allocator, io, environ_map, cfg, target, args.skip_review, args.noconfirm, pal, stderr);
            return 0;
        },
        .rollback => {
            if (args.pkgs.items.len == 0) return error.MissingSkillId;
            try Skill.rollbackSkill(allocator, io, cfg, args.pkgs.items[0], pal, stderr);
            return 0;
        },
        .remove => {
            if (args.pkgs.items.len == 0) return error.MissingSkillId;
            for (args.pkgs.items) |id| try Skill.removeSkill(allocator, io, cfg, id, pal, stderr);
            return 0;
        },
        .targets => {
            try Skill.listTargets(allocator, io, cfg, args.quiet, args.json, pal, stdout);
            return 0;
        },
        .link => {
            const target_id: ?[]const u8 = if (args.pkgs.items.len > 0) args.pkgs.items[0] else null;
            try Skill.linkSkills(allocator, io, cfg, target_id, args.skill_target, pal, stderr);
            return 0;
        },
        .unlink => {
            if (args.pkgs.items.len == 0) return error.MissingSkillId;
            const tspec = args.skill_target orelse return error.MissingSkillTarget;
            try Skill.unlinkSkill(allocator, io, cfg, args.pkgs.items[0], tspec, pal, stderr);
            return 0;
        },
        .doctor => {
            try Skill.doctorSkill(allocator, io, environ_map, cfg, pal, stdout);
            return 0;
        },
    }
}

fn runApp(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: ui.Palette,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    switch (args.app_action) {
        .help => try stdout.writeAll(
            \\usage: zap app <search|install|list|info|run|update|rollback|remove|sync|doctor> [args...]
            \\
        ),
        .sync => {
            try stderr.writeAll(":: Syncing AppImageHub catalog...\n");
            try stderr.flush();
            const res = try AppImage.HubIndex.sync(allocator, io, cfg.cache_dir);
            try stdout.print("AppImageHub: {t}\n", .{res});
        },
        .search => {
            if (!AppImage.HubIndex.hasCache(io, allocator, cfg.cache_dir)) {
                try stderr.writeAll(":: First run: syncing AppImageHub catalog...\n");
                try stderr.flush();
                _ = try AppImage.HubIndex.sync(allocator, io, cfg.cache_dir);
            }
            const q = try mem.join(allocator, " ", args.pkgs.items);
            const hits = try AppImage.HubIndex.search(allocator, io, cfg.cache_dir, q, 25);
            defer {
                for (hits) |*it| it.deinit(allocator);
                allocator.free(hits);
            }
            for (hits) |it| {
                const src = it.github_repo orelse (it.download_url orelse "");
                try stdout.print("{s}appimage/{s}{s}{s} {s}({s}){s}\n    {s}\n", .{
                    pal.magenta, pal.bold, it.name, pal.reset, pal.cyan, src, pal.reset, it.description,
                });
            }
        },
        .install => {
            if (args.pkgs.items.len == 0) return error.MissingAppImageSource;
            for (args.pkgs.items) |src| {
                try AppImage.installWithOptions(allocator, io, environ_map, cfg, src, .{
                    .allow_http = args.allow_insecure_http,
                    .allow_unsandboxed_extract = args.allow_unsandboxed_extract,
                }, stderr);
            }
        },
        .list => try AppImage.listFormatted(allocator, io, cfg, args.quiet, args.json, pal, stdout),
        .info => {
            if (args.pkgs.items.len == 0) return error.MissingAppImageId;
            try AppImage.info(allocator, io, cfg, args.pkgs.items[0], stdout);
        },
        .run => {
            if (args.pkgs.items.len == 0) return error.MissingAppImageId;
            const rc = try AppImage.run(allocator, io, environ_map, cfg, args.pkgs.items[0], args.pkgs.items[1..]);
            if (rc != 0) return error.NonzeroStatus;
        },
        .rollback => {
            if (args.pkgs.items.len == 0) return error.MissingAppImageId;
            try AppImage.rollback(allocator, io, cfg, args.pkgs.items[0], stderr);
        },
        .update => {
            const target: ?[]const u8 = if (args.pkgs.items.len > 0) args.pkgs.items[0] else null;
            try AppImage.updateAll(allocator, io, environ_map, cfg, target, stderr);
        },
        .remove => {
            if (args.pkgs.items.len == 0) return error.MissingAppImageId;
            for (args.pkgs.items) |id| {
                try AppImage.remove(allocator, io, cfg, id, stderr);
            }
        },
        .doctor => try AppImage.doctor(allocator, io, environ_map, cfg, stdout),
    }
}

fn runPacmanUpgrade(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
) !u8 {
    var cmd: std.ArrayList([]const u8) = .empty;
    var double_y = false;
    for (args.raw_args.items) |a| {
        if (mem.eql(u8, a, "-Syyu") or mem.eql(u8, a, "-Syyua")) double_y = true;
    }
    try cmd.append(allocator, if (double_y) "-Syyu" else "-Syu");
    if (args.noconfirm) try cmd.append(allocator, "--noconfirm");
    if (args.needed) try cmd.append(allocator, "--needed");
    var i: usize = 0;
    while (i < args.raw_args.items.len) : (i += 1) {
        const a = args.raw_args.items[i];
        if (mem.startsWith(u8, a, "--ignore=") or mem.startsWith(u8, a, "--ignoregroup=")) {
            try cmd.append(allocator, a);
        } else if ((mem.eql(u8, a, "--ignore") or mem.eql(u8, a, "--ignoregroup")) and i + 1 < args.raw_args.items.len) {
            try cmd.append(allocator, a);
            i += 1;
            try cmd.append(allocator, args.raw_args.items[i]);
        }
    }
    if (args.pkgs.items.len > 0) {
        try cmd.append(allocator, "--");
        try cmd.appendSlice(allocator, args.pkgs.items);
    }
    return try runPacman(allocator, io, environ_map, cfg.sudoProgram(), cmd.items, true);
}

fn runPacman(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    sudo_prog: []const u8,
    pacman_args: []const []const u8,
    maybe_sudo: bool,
) !u8 {
    const needs_root = maybe_sudo and c.geteuid() != 0 and pacmanNeedsRoot(pacman_args);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    if (needs_root) try argv.append(allocator, sudo_prog);
    try argv.append(allocator, "pacman");
    try argv.appendSlice(allocator, pacman_args);

    const stdin_fd = std.posix.STDIN_FILENO;
    const is_tty = c.tcgetpgrp(stdin_fd) != -1;

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = environ_map,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
        .pgid = if (is_tty) 0 else null,
    });

    const original_fg: ?std.posix.pid_t = if (is_tty) blk: {
        const pgrp = c.tcgetpgrp(stdin_fd);
        if (pgrp == -1) break :blk null;
        if (child.id) |pid| _ = c.tcsetpgrp(stdin_fd, pid);
        break :blk pgrp;
    } else null;

    const term = child.wait(io) catch |err| {
        restoreForegroundGroup(stdin_fd, original_fg);
        return err;
    };
    restoreForegroundGroup(stdin_fd, original_fg);

    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

fn restoreForegroundGroup(stdin_fd: std.posix.fd_t, original_fg: ?std.posix.pid_t) void {
    const fg = original_fg orelse return;
    var old_act: std.posix.Sigaction = undefined;
    std.posix.sigaction(
        std.posix.SIG.TTOU,
        &.{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        },
        &old_act,
    );
    _ = c.tcsetpgrp(stdin_fd, fg);
    std.posix.sigaction(std.posix.SIG.TTOU, &old_act, null);
}

fn takesValueFlag(flag: []const u8) bool {
    return mem.eql(u8, flag, "--ignore") or mem.eql(u8, flag, "--ignoregroup") or
        mem.eql(u8, flag, "--overwrite") or mem.eql(u8, flag, "--assume-installed") or
        mem.eql(u8, flag, "--hookdir") or mem.eql(u8, flag, "--cachedir") or
        mem.eql(u8, flag, "--dbpath") or mem.eql(u8, flag, "--root") or
        mem.eql(u8, flag, "--config") or mem.eql(u8, flag, "--logfile") or
        mem.eql(u8, flag, "--gpgdir") or mem.eql(u8, flag, "--arch") or
        mem.eql(u8, flag, "--color") or mem.eql(u8, flag, "--print-format");
}

fn findPacmanOpFlag(args: []const []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (mem.eql(u8, a, "--")) break;
        if (takesValueFlag(a)) {
            i += 1;
            continue;
        }
        if (a.len >= 2 and a[0] == '-' and a[1] != '-') return a;
    }
    return null;
}

fn isPartialUpgrade(args: []const []const u8) bool {
    var saw_sy = false;
    var has_target = false;
    var after_dd = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!after_dd and mem.eql(u8, a, "--")) {
            after_dd = true;
            continue;
        }
        if (!after_dd and takesValueFlag(a)) {
            i += 1;
            continue;
        }
        if (!after_dd and (mem.eql(u8, a, "-Sy") or mem.eql(u8, a, "-Syy"))) {
            saw_sy = true;
            continue;
        }
        if (after_dd or (a.len > 0 and a[0] != '-')) {
            has_target = true;
        }
    }
    return saw_sy and has_target;
}

fn pacmanNeedsRoot(args: []const []const u8) bool {
    if (args.len == 0) return false;
    for (args) |a| {
        if (mem.eql(u8, a, "--")) break;
        if (mem.eql(u8, a, "-h") or mem.eql(u8, a, "--help") or
            mem.eql(u8, a, "-V") or mem.eql(u8, a, "--version") or
            mem.eql(u8, a, "-p") or mem.eql(u8, a, "--print") or
            mem.startsWith(u8, a, "--print-format")) return false;
    }
    const op = findPacmanOpFlag(args) orelse return false;
    if (mem.eql(u8, op, "-Ss") or mem.eql(u8, op, "-Si") or
        mem.eql(u8, op, "-Sg") or mem.eql(u8, op, "-Sl") or
        mem.eql(u8, op, "-Sp") or mem.startsWith(u8, op, "-Q") or
        mem.startsWith(u8, op, "-F")) return false;
    return mem.startsWith(u8, op, "-S") or mem.startsWith(u8, op, "-R") or
        mem.startsWith(u8, op, "-U") or mem.startsWith(u8, op, "-D");
}

fn printCaughtError(stderr: *Io.Writer, err: anyerror) !void {
    switch (err) {
        error.UserDeclined => try stderr.writeAll("Installation cancelled\n"),
        error.ZeroResultsFromAurQuery => try stderr.writeAll("No AUR packages found\n"),
        error.SnapshotVersionMismatch => try stderr.writeAll(
            "AUR metadata and source snapshot versions disagree; retry later.\n",
        ),
        error.ChecksumMismatch => try stderr.writeAll(
            "AppImage SHA-256 verification failed; existing installation was left untouched.\n",
        ),
        error.NoBackupAvailable => try stderr.writeAll(
            "No previous AppImage backup available to roll back.\n",
        ),
        error.RateLimited => try stderr.writeAll(
            "GitHub API rate limit reached (HTTP 403/429). Export GITHUB_TOKEN to raise limits.\n",
        ),
        error.UnknownHostName,
        error.NameServerFailure,
        error.NoAddressReturned,
        error.HostUnreachable,
        => try stderr.writeAll("Please check your connection\n"),
        else => try stderr.print("Found error {any}\n", .{err}),
    }
}

test "parseSelection handles single numbers, ranges, exclusions, and all" {
    const testing = std.testing;
    const sel = try parseSelection(testing.allocator, "1-4 ^2 6 3", 8);
    defer testing.allocator.free(sel);
    try testing.expectEqualSlices(usize, &.{ 1, 3, 4, 6 }, sel);

    const sel_all = try parseSelection(testing.allocator, "all ^2", 4);
    defer testing.allocator.free(sel_all);
    try testing.expectEqualSlices(usize, &.{ 1, 3, 4 }, sel_all);
}

test "TargetSpec splits repo/pkg and aur/pkg while preserving URLs and AppImage targets" {
    const testing = std.testing;
    const s1 = TargetSpec.parse("aur/yay");
    try testing.expectEqualStrings("aur", s1.repo.?);
    try testing.expectEqualStrings("yay", s1.name);

    const s2 = TargetSpec.parse("cachyos/yay");
    try testing.expectEqualStrings("cachyos", s2.repo.?);
    try testing.expectEqualStrings("yay", s2.name);

    const s3 = TargetSpec.parse("gh:owner/repo");
    try testing.expect(s3.repo == null);
    try testing.expectEqualStrings("gh:owner/repo", s3.name);

    const s4 = TargetSpec.parse("./MyApp.AppImage");
    try testing.expect(s4.repo == null);
}

test "CLI reports operational failures with a nonzero exit status" {
    const testing = std.testing;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    for ([_][]const u8{ "-S", "-Ss" }) |action| {
        const result = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{
                @import("cli_test_options").executable,
                action,
                "review-missing-home",
            },
            .environ_map = &environ,
        });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        try testing.expect(mem.indexOf(u8, result.stderr, "NoHomeEnvVarFound") != null);
        try testing.expect(result.term == .exited);
        try testing.expect(result.term.exited != 0);
    }
    const help = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ @import("cli_test_options").executable, "--help" },
        .environ_map = &environ,
    });
    defer testing.allocator.free(help.stdout);
    defer testing.allocator.free(help.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, help.term);
    try testing.expect(mem.indexOf(u8, help.stdout, "zap — All-in-One") != null);
}

test "safety guards: pacmanNeedsRoot and isPartialUpgrade" {
    const testing = std.testing;
    try testing.expect(!pacmanNeedsRoot(&.{ "-S", "--help" }));
    try testing.expect(!pacmanNeedsRoot(&.{ "-S", "--print", "ripgrep" }));
    try testing.expect(!pacmanNeedsRoot(&.{ "-S", "-p", "ripgrep" }));
    try testing.expect(!pacmanNeedsRoot(&.{ "-Ss", "zig" }));
    try testing.expect(!pacmanNeedsRoot(&.{ "-Qi", "pacman" }));
    try testing.expect(pacmanNeedsRoot(&.{ "-S", "ripgrep" }));
    try testing.expect(pacmanNeedsRoot(&.{"-Syu"}));
    try testing.expect(pacmanNeedsRoot(&.{ "--needed", "-R", "ripgrep" }));
    try testing.expect(!pacmanNeedsRoot(&.{ "--needed", "-Qs", "ripgrep" }));

    try testing.expect(isPartialUpgrade(&.{ "-Sy", "ripgrep" }));
    try testing.expect(isPartialUpgrade(&.{ "--needed", "-Sy", "ripgrep" }));
    try testing.expect(isPartialUpgrade(&.{ "--noconfirm", "-Syy", "foo" }));
    try testing.expect(isPartialUpgrade(&.{ "-Syy", "foo" }));
    try testing.expect(!isPartialUpgrade(&.{"-Sy"}));
    try testing.expect(!isPartialUpgrade(&.{ "-Sy", "--ignore", "linux" }));
    try testing.expect(!isPartialUpgrade(&.{ "-Syu", "ripgrep" }));
    try testing.expect(!isPartialUpgrade(&.{ "-Sy", "--noconfirm" }));
}
