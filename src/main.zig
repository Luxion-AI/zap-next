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
const BuildOverlay = @import("BuildOverlay.zig");
const AppImage = @import("AppImage.zig");
const Pacman = @import("Pacman.zig");
const Snapshot = @import("Pacman/Snapshot.zig");
const Request = @import("Request.zig");
const aur = @import("aur.zig");
const http = @import("http.zig");
const color = @import("color.zig");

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

/// Parse paru/yay-style interactive selection strings: `1 3 5`, ranges `2-4`, exclusions `^3`.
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

const Palette = struct {
    bold: []const u8,
    green: []const u8,
    blue: []const u8,
    magenta: []const u8,
    cyan: []const u8,
    yellow: []const u8,
    reset: []const u8,

    fn init(enabled: bool) Palette {
        if (!enabled) {
            return .{ .bold = "", .green = "", .blue = "", .magenta = "", .cyan = "", .yellow = "", .reset = "" };
        }
        return .{
            .bold = color.bold,
            .green = color.bold_foreground_green,
            .blue = color.bold_foreground_blue,
            .magenta = color.bold_foreground_magenta,
            .cyan = color.bold_foreground_cyan,
            .yellow = color.bold_foreground_yellow,
            .reset = color.reset,
        };
    }
};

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

    const pal = Palette.init(useColor(init.environ_map));

    var exit_code: u8 = 0;
    switch (args.action) {
        .print_help => try stdout.writeAll(help_text),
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
        .pacman_passthrough => {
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
            runApp(allocator, io, init.environ_map, &cfg, &args, stdout, stderr) catch |err| {
                try stderr.print("zap app error: {t}\n", .{err});
                exit_code = 1;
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
            runInfo(allocator, io, init.environ_map, &cfg, &args, stdout, stderr) catch |err| {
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
            // Match pacman -Qu / paru -Qua exit code semantics (0 = updates exist, 1 = none).
            if (count == 0) exit_code = 1;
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
            runGetPkgbuild(allocator, io, init.environ_map, &cfg, &args, stdout, stderr) catch |err| {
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
            if (c.geteuid() == 0) {
                try stderr.writeAll("zap: refusing to build AUR packages as root.\n");
                try stderr.flush();
                return 1;
            }
            runAurInstallOrUpdate(allocator, io, init.environ_map, &cfg, &args, &.{}, stderr) catch |err| {
                if (err != error.PackageFailures) try printCaughtError(stderr, err);
                exit_code = 1;
            };
        },
        .sysupgrade => {
            var cfg = Config.init(allocator, io, init.environ_map) catch |err| {
                try stderr.print("Found error {any}\n", .{err});
                try stderr.flush();
                return 1;
            };
            defer cfg.deinit(allocator);
            applyCliOverrides(&cfg, &args);
            const pac_rc = runPacmanUpgrade(allocator, io, init.environ_map, &cfg, &args) catch 1;
            if (pac_rc != 0) {
                exit_code = pac_rc;
            } else if (!args.filter_repo) {
                if (c.geteuid() == 0) {
                    try stderr.writeAll("zap: skipping AUR/AppImage upgrades as root.\n");
                } else if (!args.filter_appimage) {
                    runAurInstallOrUpdate(allocator, io, init.environ_map, &cfg, &args, &.{}, stderr) catch |err| {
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
        },
        .unset => unreachable,
    }
    try stdout.flush();
    try stderr.flush();
    return exit_code;
}

const help_text =
    \\usage: zap [operation] [options] [targets...]
    \\
    \\  all-in-one (pacman + AUR + AppImage):
    \\    zap                         upgrade official repos, AUR, and AppImages
    \\    zap <query...>              interactive search & install (supports 1-3 ^2)
    \\    zap -S <pkg|repo/pkg|aur/pkg|gh:o/r|*.AppImage>
    \\                                install from repo, AUR, or AppImage
    \\    zap -Ss <word1> [word2]...  merged multi-word search (--repo|--aur|--appimage)
    \\    zap -Si <pkg|repo/pkg|aur/pkg>  show repo, AUR, or AppImage info
    \\    zap -Sp <pkg>               print dependency plan without installing
    \\    zap -Syu / -Syua / -Sua     upgrade all / upgrade AUR only
    \\    zap -Qu / -Qua / -Qur       list all / AUR / official pending updates
    \\    zap -Yc / --clean           remove unneeded orphaned dependencies
    \\    zap -Sc / -Scc              clean pacman and zap caches
    \\    zap -G / -Gp <pkg>          fetch or print AUR PKGBUILD
    \\    zap -R / -Q / -F / -U ...   transparent pacman passthrough
    \\
    \\  AppImage manager:
    \\    zap app search <query>      search cached AppImageHub catalog
    \\    zap app install <src>       install local file, URL, gh:owner/repo, or Hub name
    \\    zap app list / info <id>    list or inspect installed AppImages
    \\    zap app update [id]         update managed AppImages
    \\    zap app remove <id>         uninstall AppImage, symlink, desktop entry & icon
    \\    zap app sync / doctor       refresh AppImageHub catalog / check readiness
    \\
    \\  paru/yay & speed flags:
    \\    -a / --aur / --repo         restrict to AUR or official repositories
    \\    --devel / --nodevel         enable or skip -git/-vcs upstream checks
    \\    --refresh-index             force conditional sync of mmap AUR index
    \\    --no-tmpfs / --no-fast-pkg  disable tmpfs BUILDDIR or uncompressed PKGEXT
    \\    --ccache / --sccache / --mold   opt-in build accelerators
    \\    --needed / --noconfirm / --timings
    \\
;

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
    _ = AurIndex.sync(allocator, io, cfg.cache_dir, true, cfg.cache_ttl_secs) catch {};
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
    const cache = try AlpmCache.openOrBuild(allocator, io, cfg.cache_dir, cfg.repos.items);
    t.report(stderr, "alpm_cache_mmap");
    return cache;
}

fn runSearch(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: Palette,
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

    if (show_repo) {
        const t = Timer.start(args.timings);
        const hits = try alpm_cache.searchTokens(allocator, tokens);
        defer allocator.free(hits);
        t.report(stderr, "repo_simd_search");
        for (hits) |h| {
            if (h.installedVersion()) |iv| {
                try stdout.print("{s}{s}/{s}{s} {s}{s}{s} {s}[installed: {s}]{s}\n    {s}\n", .{
                    pal.magenta, h.repo(),    h.name(),        pal.reset,
                    pal.green,   h.version(), pal.reset,       pal.cyan,
                    iv,          pal.reset,   h.description(),
                });
            } else {
                try stdout.print("{s}{s}/{s}{s} {s}{s}{s}\n    {s}\n", .{
                    pal.magenta, h.repo(),    h.name(),  pal.reset,
                    pal.green,   h.version(), pal.reset, h.description(),
                });
            }
        }
    }

    if (show_aur) {
        var idx = try ensureAurIndex(allocator, io, environ_map, cfg, args.refresh_index, args.timings, stderr);
        defer idx.deinit();
        const t = Timer.start(args.timings);
        const hits = try idx.searchTokens(allocator, tokens, 50);
        defer allocator.free(hits);
        t.report(stderr, "aur_index_simd_search");
        for (hits) |h| {
            const iv = alpm_cache.installedVersion(h.pkg.name());
            if (iv) |ver| {
                try stdout.print("{s}aur/{s}{s}{s} {s}{s}{s} (+{d} {d:.2}) {s}[installed: {s}]{s}\n    {s}\n", .{
                    pal.blue,             pal.bold,        h.pkg.name(), pal.reset,
                    pal.green,            h.pkg.version(), pal.reset,    h.pkg.rec.num_votes,
                    h.pkg.rec.popularity, pal.cyan,        ver,          pal.reset,
                    h.pkg.description(),
                });
            } else {
                try stdout.print("{s}aur/{s}{s}{s} {s}{s}{s} (+{d} {d:.2})\n    {s}\n", .{
                    pal.blue,             pal.bold,            h.pkg.name(), pal.reset,
                    pal.green,            h.pkg.version(),     pal.reset,    h.pkg.rec.num_votes,
                    h.pkg.rec.popularity, h.pkg.description(),
                });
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
                    try stdout.print("{s}appimage/{s}{s}{s} {s}({s}){s}\n    {s}\n", .{
                        pal.magenta, pal.bold, it.name,   pal.reset,
                        pal.cyan,    src,      pal.reset, it.description,
                    });
                }
            } else |_| {}
        } else if (args.filter_appimage) {
            try stderr.writeAll("hint: run `zap app sync` to cache the AppImageHub catalog.\n");
        }
    }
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
    pal: Palette,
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
            const disp = try std.fmt.allocPrint(allocator, "{s}{s}/{s}{s} {s}{s}{s} — {s}", .{
                pal.magenta, h.repo(),    h.name(),  pal.reset,
                pal.green,   h.version(), pal.reset, h.description(),
            });
            try choices.append(allocator, .{ .kind = .repo, .target = target, .display = disp });
        }
    }

    if (!args.filter_repo and !args.filter_appimage) {
        if (ensureAurIndex(allocator, io, environ_map, cfg, args.refresh_index, args.timings, stderr)) |idx_val| {
            var idx = idx_val;
            defer idx.deinit();
            const aur_hits = try idx.searchTokens(allocator, tokens, 20);
            defer allocator.free(aur_hits);
            for (aur_hits) |h| {
                if (choices.items.len >= 35) break;
                const disp = try std.fmt.allocPrint(allocator, "{s}aur/{s}{s} {s}{s}{s} (+{d}) — {s}", .{
                    pal.blue,            h.pkg.name(),        pal.reset,
                    pal.green,           h.pkg.version(),     pal.reset,
                    h.pkg.rec.num_votes, h.pkg.description(),
                });
                try choices.append(allocator, .{ .kind = .aur, .target = try allocator.dupe(u8, h.pkg.name()), .display = disp });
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
                const disp = try std.fmt.allocPrint(allocator, "{s}appimage/{s}{s} — {s}", .{
                    pal.magenta, it.name, pal.reset, it.description,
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
    try stdout.print("{s}==>{s} Packages to install (eg: 1 2 3, 1-3, ^4): ", .{ pal.green, pal.reset });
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
        try cmd.appendSlice(allocator, repo_pkgs.items);
        const rc = try runPacman(allocator, io, environ_map, cfg.sudoProgram(), cmd.items, true);
        if (rc != 0) return error.NonzeroStatus;
    }
    if (aur_pkgs.items.len > 0) {
        if (c.geteuid() == 0) return error.RefusingRootBuild;
        try runAurInstallOrUpdate(allocator, io, environ_map, cfg, args, aur_pkgs.items, stderr);
    }
    for (app_pkgs.items) |spec| {
        try AppImage.install(allocator, io, environ_map, cfg, spec, stderr);
    }
}

fn printAurInfoView(stdout: *Io.Writer, view: AurIndex.PackageView) !void {
    try stdout.print(
        \\Repository      : aur
        \\Name            : {s}
        \\Package Base    : {s}
        \\Version         : {s}
        \\Description     : {s}
        \\URL             : {s}
        \\AUR URL         : https://aur.archlinux.org/packages/{s}
        \\Maintainer      : {s}
        \\Votes           : {d}
        \\Popularity      : {d:.2}
        \\Out of date     : {s}
        \\
    , .{
        view.name(),
        view.pkgbase(),
        view.version(),
        view.description(),
        view.url(),
        view.name(),
        if (view.maintainer().len > 0) view.maintainer() else "(orphan)",
        view.rec.num_votes,
        view.rec.popularity,
        if (view.rec.out_of_date > 0) "Yes" else "No",
    });
}

fn runInfo(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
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
                        try printAurInfoView(stdout, view);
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
                    try printAurInfoView(stdout, view);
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

fn runPlan(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: Palette,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    var alpm_cache = try openAlpmCache(allocator, io, cfg, args.timings, stderr);
    defer alpm_cache.deinit();
    var idx = try ensureAurIndex(allocator, io, environ_map, cfg, args.refresh_index, args.timings, stderr);
    defer idx.deinit();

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
                try stdout.print("{s}[{s}]{s} {s} {s}\n", .{ pal.green, hit.repo(), pal.reset, hit.name(), hit.version() });
                continue;
            }
        }
        if (idx.get(spec.name)) |view| {
            try stdout.print("{s}[aur]{s} {s} {s} (base: {s})\n", .{ pal.blue, pal.reset, view.name(), view.version(), view.pkgbase() });
            if (view.rec.depends.count > 0) {
                try stdout.writeAll("  depends     :");
                for (0..view.rec.depends.count) |i| {
                    try stdout.print(" {s}", .{view.listSlice(view.rec.depends, i)});
                }
                try stdout.writeByte('\n');
            }
            if (view.rec.make_depends.count > 0) {
                try stdout.writeAll("  makedepends :");
                for (0..view.rec.make_depends.count) |i| {
                    try stdout.print(" {s}", .{view.listSlice(view.rec.make_depends, i)});
                }
                try stdout.writeByte('\n');
            }
        } else {
            try stdout.print("[missing] {s}\n", .{raw_pkg});
        }
    }
}

fn runListUpdates(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: Palette,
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

    if (show_repo) {
        for (alpm_cache.local_records) |*rec| {
            const lv: AlpmCache.LocalView = .{ .cache = &alpm_cache, .rec = rec };
            if (lv.isForeign()) continue;
            if (cfg.isIgnoredPkg(lv.name())) continue;
            const new_ver = lv.syncNewVersion() orelse continue;
            try stdout.print("{s}{s}{s} {s} -> {s}{s}{s}\n", .{
                pal.bold,     lv.name(), pal.reset,
                lv.version(), pal.green, new_ver,
                pal.reset,
            });
            count += 1;
        }
    }

    if (show_aur) {
        var stamp = AurIndex.loadStamp(io, allocator, cfg.cache_dir);
        defer stamp.deinit(allocator);
        const index_very_fresh = !args.refresh_index and stamp.checked_unix > 0 and
            (AurIndex.nowUnix() - stamp.checked_unix < 300);

        if (index_very_fresh) {
            if (AurIndex.open(io, allocator, cfg.cache_dir)) |idx_val| {
                var idx = idx_val;
                defer idx.deinit();
                for (alpm_cache.local_records) |*rec| {
                    const lv: AlpmCache.LocalView = .{ .cache = &alpm_cache, .rec = rec };
                    if (!lv.isForeign() or cfg.isIgnoredPkg(lv.name())) continue;
                    const view = idx.get(lv.name()) orelse continue;
                    if (try Alpm.isNewerThan(allocator, view.version(), lv.version())) {
                        try stdout.print("{s}{s}{s} {s} -> {s}{s}{s}\n", .{
                            pal.bold,     lv.name(), pal.reset,
                            lv.version(), pal.green, view.version(),
                            pal.reset,
                        });
                        count += 1;
                    }
                }
                t_total.report(stderr, "list_updates_mmap_total");
                return count;
            } else |_| {}
        }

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
                    try stdout.print("{s}{s}{s} {s} -> {s}{s}{s}\n", .{
                        pal.bold,     fname,     pal.reset,
                        lv.version(), pal.green, view.version(),
                        pal.reset,
                    });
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
                        try stdout.print("{s}{s}{s} {s} -> {s}{s}{s}\n", .{
                            pal.bold,     info_item.name, pal.reset,
                            lv.version(), pal.green,      info_item.version,
                            pal.reset,
                        });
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
                        try stdout.print("{s}{s}{s} {s} -> {s}{s}{s}\n", .{
                            pal.bold,     fname,     pal.reset,
                            lv.version(), pal.green, view.version(),
                            pal.reset,
                        });
                        count += 1;
                    }
                }
            }
        }
    }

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
        for ([_][]const u8{ "aur.idx", "aur.idx.stamp", "alpm.idx", "makepkg.zap.conf" }) |fname| {
            const p = try Dir.path.join(allocator, &.{ cfg.cache_dir, fname });
            defer allocator.free(p);
            Dir.deleteFileAbsolute(io, p) catch {};
        }
        Dir.cwd().deleteTree(io, "/tmp/zap-build") catch {};
        try stderr.print(":: Cleaned zap caches in {s}\n", .{cfg.cache_dir});
    } else {
        const p = try Dir.path.join(allocator, &.{ cfg.cache_dir, "alpm.idx" });
        defer allocator.free(p);
        Dir.deleteFileAbsolute(io, p) catch {};
        Dir.cwd().deleteTree(io, "/tmp/zap-build") catch {};
        try stderr.writeAll(":: Cleaned temporary zap build cache\n");
    }
    return rc;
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

    var cmd: std.ArrayList([]const u8) = .empty;
    try cmd.append(allocator, "-Rns");
    if (args.noconfirm) try cmd.append(allocator, "--noconfirm");
    try cmd.appendSlice(allocator, orphans.items);
    return try runPacman(allocator, io, environ_map, cfg.sudoProgram(), cmd.items, true);
}

fn runGetPkgbuild(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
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
            try stdout.writeAll(resp.body);
        } else {
            const url = try std.fmt.allocPrint(allocator, "{s}/{s}.tar.gz", .{ aur.snapshot, base });
            defer allocator.free(url);
            var resp = try http.get(allocator, url, .{ .timeout_secs = 30, .max_bytes = 16 * 1024 * 1024 });
            defer resp.deinit(allocator);
            if (resp.meta.status != 200) return error.HttpErrorStatus;

            const dest = try std.fmt.allocPrint(allocator, "{s}", .{base});
            defer allocator.free(dest);
            try Dir.cwd().createDirPath(io, dest);
            var dir = try Dir.cwd().openDir(io, dest, .{});
            defer dir.close(io);
            try dir.writeFile(io, .{ .sub_path = ".snap.tar.gz", .data = resp.body });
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
                // Explicit `repo/pkg` such as `extra/ripgrep` or `cachyos/yay` -> pacman -S repo/pkg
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
        try cmd.appendSlice(allocator, repo_targets.items);
        const rc = try runPacman(allocator, io, environ_map, cfg.sudoProgram(), cmd.items, true);
        if (rc != 0) return error.NonzeroStatus;
    }
    if (aur_targets.items.len > 0) {
        if (c.geteuid() == 0) {
            try stderr.writeAll("zap: refusing to build AUR packages as root.\n");
            return error.RefusingRootBuild;
        }
        try runAurInstallOrUpdate(allocator, io, environ_map, cfg, args, aur_targets.items, stderr);
    }
    for (app_targets.items) |t| {
        try AppImage.install(allocator, io, environ_map, cfg, t, stderr);
    }
}

fn runAurInstallOrUpdate(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pkg_list: []const []const u8,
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

    const overlay_label = if (pkg_list.len == 1) pkg_list[0] else "batch";
    var overlay = BuildOverlay.writeOverlay(allocator, io, cfg, overlay_label) catch null;
    defer if (overlay) |*ov| ov.deinit(allocator);
    if (overlay) |ov| {
        pacman.makepkg_conf = ov.conf_path;
        pacman.fast_build_dir = ov.build_dir;
        if (ov.used_tmpfs or ov.used_fast_pkg) {
            try stderr.print("{s}::{s} Build tuning: PKGEXT={s}, tmpfs={s}\n", .{
                color.bold_foreground_blue,
                color.reset,
                if (ov.used_fast_pkg) ".pkg.tar" else "default",
                if (ov.used_tmpfs) "on" else "off",
            });
            try stderr.flush();
        }
    }

    try pacman.installOrUpdate(pkg_list);
}

fn runApp(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    switch (args.app_action) {
        .help => try stdout.writeAll(
            \\usage: zap app <search|install|list|info|update|remove|sync|doctor> [args...]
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
                try stdout.print("appimage/{s} ({s})\n    {s}\n", .{ it.name, src, it.description });
            }
        },
        .install => {
            if (args.pkgs.items.len == 0) return error.MissingAppImageSource;
            for (args.pkgs.items) |src| {
                try AppImage.install(allocator, io, environ_map, cfg, src, stderr);
            }
        },
        .list => try AppImage.list(allocator, io, cfg, stdout),
        .info => {
            if (args.pkgs.items.len == 0) return error.MissingAppImageId;
            try AppImage.info(allocator, io, cfg, args.pkgs.items[0], stdout);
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

fn pacmanNeedsRoot(args: []const []const u8) bool {
    if (args.len == 0) return false;
    const first = args[0];
    if (mem.eql(u8, first, "-Ss") or mem.eql(u8, first, "-Si") or
        mem.eql(u8, first, "-Sg") or mem.eql(u8, first, "-Sl") or
        mem.eql(u8, first, "-Sp") or mem.startsWith(u8, first, "-Q") or
        mem.startsWith(u8, first, "-F")) return false;
    return mem.startsWith(u8, first, "-S") or mem.startsWith(u8, first, "-R") or
        mem.startsWith(u8, first, "-U") or mem.startsWith(u8, first, "-D");
}

fn printCaughtError(stderr: *Io.Writer, err: anyerror) !void {
    switch (err) {
        error.UserDeclined => try stderr.writeAll("Installation cancelled\n"),
        error.ZeroResultsFromAurQuery => try stderr.writeAll("No AUR packages found\n"),
        error.SnapshotVersionMismatch => try stderr.writeAll(
            "AUR metadata and source snapshot versions disagree; retry later.\n",
        ),
        error.UnknownHostName,
        error.NameServerFailure,
        error.NoAddressReturned,
        error.HostUnreachable,
        => try stderr.writeAll("Please check your connection\n"),
        else => try stderr.print("Found error {any}\n", .{err}),
    }
}

test "parseSelection handles single numbers, ranges, reversed ranges, and ^exclusions" {
    const testing = std.testing;
    const sel = try parseSelection(testing.allocator, "1-4 ^2 6 3", 8);
    defer testing.allocator.free(sel);
    try testing.expectEqualSlices(usize, &.{ 1, 3, 4, 6 }, sel);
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
    try testing.expect(mem.indexOf(u8, help.stdout, "usage: zap") != null);
}
