//! Command-line flag parsing for zap (pacman/yay/paru-compatible + `zap app` AppImage manager).

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const AurIndex = @import("AurIndex.zig");

const Args = @This();

allocator: Allocator,
action: Action = .unset,
app_action: AppAction = .help,
skill_action: SkillAction = .help,
skill_target: ?[]const u8 = null,
skip_review: bool = false,
allow_insecure_http: bool = false,
allow_unsandboxed_extract: bool = false,
pkgs: std.ArrayList([]const u8) = .empty,
raw_args: std.ArrayList([]const u8) = .empty,

// Modifiers
refresh_index: bool = false,
filter_repo: bool = false,
filter_aur: bool = false,
filter_appimage: bool = false,
no_tmpfs: bool = false,
no_fast_pkg: bool = false,
use_ccache: bool = false,
use_sccache: bool = false,
use_mold: bool = false,
use_chroot: bool = false,
devel_override: ?bool = null,
noconfirm: bool = false,
needed: bool = false,
timings: bool = false,
quiet: bool = false,
json: bool = false,
dry_run: bool = false,
raw_output: bool = false,
deep: bool = false,
print_pkgbuild: bool = false,
clean_all: bool = false, // -Scc vs -Sc
mark_read: bool = false, // zap news --mark-read
show_all: bool = false, // zap news --all
sort_mode: AurIndex.SortMode = .relevance,
limit: usize = 50,
has_custom_db: bool = false,

pub const Error = Allocator.Error;

pub const Action = enum {
    unset,
    sysupgrade, // zap / zap -Syu / -Syyu / -Syua / -Syyua
    aur_upgrade, // zap -Sua
    list_updates, // zap -Qu / -Qua / -Qur
    interactive_search, // zap <query...>
    search, // zap -Ss / -Ssa <query...>
    info, // zap -Si / -Sia <pkg...>
    plan, // zap -Sp / -Spa <pkg...>
    install, // zap -S / -Sa <pkg...>
    build_local, // zap -Bi [dir]
    foreign_status, // zap -Qma / -Qmv
    get_pkgbuild, // zap -G / -Gp <pkg...>
    open_pkg, // zap open / -Gw <pkg>
    news, // zap news [--all] [--mark-read] [--json]
    downgrade, // zap downgrade <pkg> [--json]
    audit, // zap audit [--refresh-index] [--json] [-q]
    stats, // zap stats / -Ps
    doctor, // zap doctor
    show_config, // zap config
    browse, // zap browse / tui / --tui / -B
    dump_browse, // internal TSV feed for fzf preview browser
    clean_cache, // zap -Sc / -Scc
    clean_orphans, // zap -Yc / --clean
    pacman_passthrough, // -R*, -Q*, -F*, -D*, -U*, -Sy, etc.
    bg_refresh_index, // internal detached background index sync
    app, // zap app <subcommand>
    skill, // zap skill <subcommand>
    print_version,
    print_help,
    invalid_flags,
};

pub const AppAction = enum {
    help,
    search,
    install,
    list,
    info,
    run,
    update,
    rollback,
    remove,
    sync,
    doctor,
};

pub const SkillAction = enum {
    help,
    sync,
    search,
    install,
    list,
    info,
    scan,
    update,
    rollback,
    remove,
    targets,
    link,
    unlink,
    doctor,
};

pub fn init(allocator: Allocator) Args {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Args) void {
    self.pkgs.deinit(self.allocator);
    self.raw_args.deinit(self.allocator);
    self.* = undefined;
}

pub fn parse(self: *Args, process_args: std.process.Args) Error!void {
    var iter = process_args.iterate();
    _ = iter.next(); // skip argv[0]
    while (iter.next()) |arg| {
        try self.raw_args.append(self.allocator, arg);
    }
    try self.parseSlice(self.raw_args.items);
}

pub fn parseSlice(self: *Args, argv: []const []const u8) Error!void {
    if (argv.len == 0) {
        self.action = .sysupgrade;
        return;
    }

    const first = argv[0];
    if (mem.eql(u8, first, "-h") or mem.eql(u8, first, "--help") or mem.eql(u8, first, "help")) {
        self.action = .print_help;
        return;
    }
    if (mem.eql(u8, first, "-v") or mem.eql(u8, first, "-V") or mem.eql(u8, first, "--version")) {
        self.action = .print_version;
        return;
    }
    if (mem.eql(u8, first, "--dump-browse")) {
        self.action = .dump_browse;
        return;
    }
    if (mem.eql(u8, first, "app") or mem.eql(u8, first, "appimage")) {
        self.action = .app;
        if (argv.len < 2) {
            self.app_action = .help;
            return;
        }
        const sub = argv[1];
        if (mem.eql(u8, sub, "search") or mem.eql(u8, sub, "s")) {
            self.app_action = .search;
        } else if (mem.eql(u8, sub, "install") or mem.eql(u8, sub, "i") or mem.eql(u8, sub, "add")) {
            self.app_action = .install;
        } else if (mem.eql(u8, sub, "list") or mem.eql(u8, sub, "ls")) {
            self.app_action = .list;
        } else if (mem.eql(u8, sub, "info") or mem.eql(u8, sub, "show")) {
            self.app_action = .info;
        } else if (mem.eql(u8, sub, "run") or mem.eql(u8, sub, "exec") or mem.eql(u8, sub, "launch")) {
            self.app_action = .run;
        } else if (mem.eql(u8, sub, "update") or mem.eql(u8, sub, "upgrade") or mem.eql(u8, sub, "up")) {
            self.app_action = .update;
        } else if (mem.eql(u8, sub, "rollback") or mem.eql(u8, sub, "undo") or mem.eql(u8, sub, "revert")) {
            self.app_action = .rollback;
        } else if (mem.eql(u8, sub, "remove") or mem.eql(u8, sub, "rm") or mem.eql(u8, sub, "uninstall")) {
            self.app_action = .remove;
        } else if (mem.eql(u8, sub, "sync")) {
            self.app_action = .sync;
        } else if (mem.eql(u8, sub, "doctor")) {
            self.app_action = .doctor;
        } else {
            self.app_action = .help;
        }
        for (argv[2..]) |a| {
            if (self.app_action != .run and mem.eql(u8, a, "--json")) {
                self.json = true;
            } else if (self.app_action != .run and (mem.eql(u8, a, "-q") or mem.eql(u8, a, "--quiet"))) {
                self.quiet = true;
            } else if (self.app_action != .run and mem.eql(u8, a, "--allow-insecure-http")) {
                self.allow_insecure_http = true;
            } else if (self.app_action != .run and mem.eql(u8, a, "--allow-unsandboxed-extract")) {
                self.allow_unsandboxed_extract = true;
            } else {
                try self.pkgs.append(self.allocator, a);
            }
        }
        return;
    }

    if (mem.eql(u8, first, "skill") or mem.eql(u8, first, "skills")) {
        self.action = .skill;
        if (argv.len < 2) {
            self.skill_action = .help;
            return;
        }
        const sub = argv[1];
        if (mem.eql(u8, sub, "sync")) {
            self.skill_action = .sync;
        } else if (mem.eql(u8, sub, "search") or mem.eql(u8, sub, "s")) {
            self.skill_action = .search;
        } else if (mem.eql(u8, sub, "install") or mem.eql(u8, sub, "i") or mem.eql(u8, sub, "add")) {
            self.skill_action = .install;
        } else if (mem.eql(u8, sub, "list") or mem.eql(u8, sub, "ls")) {
            self.skill_action = .list;
        } else if (mem.eql(u8, sub, "info") or mem.eql(u8, sub, "show")) {
            self.skill_action = .info;
        } else if (mem.eql(u8, sub, "scan") or mem.eql(u8, sub, "audit")) {
            self.skill_action = .scan;
        } else if (mem.eql(u8, sub, "update") or mem.eql(u8, sub, "upgrade") or mem.eql(u8, sub, "up")) {
            self.skill_action = .update;
        } else if (mem.eql(u8, sub, "rollback") or mem.eql(u8, sub, "undo")) {
            self.skill_action = .rollback;
        } else if (mem.eql(u8, sub, "remove") or mem.eql(u8, sub, "rm") or mem.eql(u8, sub, "uninstall")) {
            self.skill_action = .remove;
        } else if (mem.eql(u8, sub, "targets") or mem.eql(u8, sub, "harnesses") or mem.eql(u8, sub, "agents")) {
            self.skill_action = .targets;
        } else if (mem.eql(u8, sub, "link") or mem.eql(u8, sub, "sync-links")) {
            self.skill_action = .link;
        } else if (mem.eql(u8, sub, "unlink")) {
            self.skill_action = .unlink;
        } else if (mem.eql(u8, sub, "doctor")) {
            self.skill_action = .doctor;
        } else {
            self.skill_action = .help;
        }
        var j: usize = 2;
        while (j < argv.len) : (j += 1) {
            const a = argv[j];
            if (mem.eql(u8, a, "--json")) {
                self.json = true;
            } else if (mem.eql(u8, a, "-q") or mem.eql(u8, a, "--quiet")) {
                self.quiet = true;
            } else if (mem.eql(u8, a, "--skip-review")) {
                self.skip_review = true;
            } else if (mem.eql(u8, a, "--noconfirm")) {
                self.noconfirm = true;
            } else if (mem.startsWith(u8, a, "--target=")) {
                self.skill_target = a["--target=".len..];
            } else if (mem.eql(u8, a, "--target") and j + 1 < argv.len) {
                j += 1;
                self.skill_target = argv[j];
            } else {
                try self.pkgs.append(self.allocator, a);
            }
        }
        return;
    }

    // Friendly word subcommands (alongside classic pacman flags).
    if (mem.eql(u8, first, "stats") or mem.eql(u8, first, "stat")) {
        self.action = .stats;
        self.parseSimpleModifiers(argv[1..]);
        return;
    }
    if (mem.eql(u8, first, "doctor")) {
        self.action = .doctor;
        self.parseSimpleModifiers(argv[1..]);
        return;
    }
    if (mem.eql(u8, first, "config") or mem.eql(u8, first, "cfg")) {
        self.action = .show_config;
        self.parseSimpleModifiers(argv[1..]);
        return;
    }
    if (mem.eql(u8, first, "browse") or mem.eql(u8, first, "tui")) {
        self.action = .browse;
        for (argv[1..]) |a| {
            if (mem.eql(u8, a, "--aur") or mem.eql(u8, a, "-a")) {
                self.filter_aur = true;
            } else if (mem.eql(u8, a, "--repo")) {
                self.filter_repo = true;
            } else if (mem.eql(u8, a, "--appimage")) {
                self.filter_appimage = true;
            } else {
                try self.pkgs.append(self.allocator, a);
            }
        }
        return;
    }
    if (mem.eql(u8, first, "open")) {
        self.action = if (argv.len >= 2) .open_pkg else .print_help;
        for (argv[1..]) |a| try self.pkgs.append(self.allocator, a);
        return;
    }
    if (mem.eql(u8, first, "news")) {
        self.action = .news;
        for (argv[1..]) |a| {
            if (mem.eql(u8, a, "--all") or mem.eql(u8, a, "-a")) {
                self.show_all = true;
            } else if (mem.eql(u8, a, "--mark-read") or mem.eql(u8, a, "--read")) {
                self.mark_read = true;
            } else if (mem.eql(u8, a, "--refresh") or mem.eql(u8, a, "--refresh-index")) {
                self.refresh_index = true;
            } else if (mem.eql(u8, a, "--json")) {
                self.json = true;
            } else if (mem.eql(u8, a, "-q") or mem.eql(u8, a, "--quiet")) {
                self.quiet = true;
            }
        }
        return;
    }
    if (mem.eql(u8, first, "downgrade") or mem.eql(u8, first, "rollback")) {
        self.action = if (argv.len >= 2) .downgrade else .print_help;
        for (argv[1..]) |a| {
            if (mem.eql(u8, a, "--json")) {
                self.json = true;
            } else if (mem.eql(u8, a, "--noconfirm")) {
                self.noconfirm = true;
            } else if (!mem.startsWith(u8, a, "-")) {
                try self.pkgs.append(self.allocator, a);
            }
        }
        return;
    }
    if (mem.eql(u8, first, "audit") or mem.eql(u8, first, "cve")) {
        self.action = .audit;
        for (argv[1..]) |a| {
            if (mem.eql(u8, a, "--json")) {
                self.json = true;
            } else if (mem.eql(u8, a, "-q") or mem.eql(u8, a, "--quiet")) {
                self.quiet = true;
            } else if (mem.eql(u8, a, "--refresh") or mem.eql(u8, a, "--refresh-index")) {
                self.refresh_index = true;
            }
        }
        return;
    }

    var i: usize = 0;
    var after_dashdash = false;
    var op_flag: ?[]const u8 = null;

    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (!after_dashdash and mem.eql(u8, a, "--")) {
            after_dashdash = true;
            continue;
        }
        if (!after_dashdash and mem.startsWith(u8, a, "--")) {
            if (mem.eql(u8, a, "--help")) {
                self.action = .print_help;
                return;
            } else if (mem.eql(u8, a, "--version")) {
                self.action = .print_version;
                return;
            } else if (mem.eql(u8, a, "--bg-refresh-index")) {
                self.action = .bg_refresh_index;
                return;
            } else if (mem.eql(u8, a, "--tui")) {
                op_flag = "-B";
            } else if (mem.eql(u8, a, "--clean")) {
                op_flag = "-Yc";
            } else if (mem.eql(u8, a, "--refresh-index") or mem.eql(u8, a, "--refresh")) {
                self.refresh_index = true;
            } else if (mem.eql(u8, a, "--repo")) {
                self.filter_repo = true;
            } else if (mem.eql(u8, a, "--aur")) {
                self.filter_aur = true;
            } else if (mem.eql(u8, a, "--appimage")) {
                self.filter_appimage = true;
            } else if (mem.eql(u8, a, "--devel")) {
                self.devel_override = true;
            } else if (mem.eql(u8, a, "--nodevel")) {
                self.devel_override = false;
            } else if (mem.eql(u8, a, "--no-tmpfs")) {
                self.no_tmpfs = true;
            } else if (mem.eql(u8, a, "--no-fast-pkg")) {
                self.no_fast_pkg = true;
            } else if (mem.eql(u8, a, "--ccache")) {
                self.use_ccache = true;
            } else if (mem.eql(u8, a, "--sccache")) {
                self.use_sccache = true;
            } else if (mem.eql(u8, a, "--mold")) {
                self.use_mold = true;
            } else if (mem.eql(u8, a, "--chroot")) {
                self.use_chroot = true;
            } else if (mem.eql(u8, a, "--noconfirm")) {
                self.noconfirm = true;
            } else if (mem.eql(u8, a, "--needed")) {
                self.needed = true;
            } else if (mem.eql(u8, a, "--timings")) {
                self.timings = true;
            } else if (mem.eql(u8, a, "--quiet")) {
                self.quiet = true;
            } else if (mem.eql(u8, a, "--json")) {
                self.json = true;
            } else if (mem.eql(u8, a, "--dry-run")) {
                self.dry_run = true;
            } else if (mem.eql(u8, a, "--raw")) {
                self.raw_output = true;
            } else if (mem.startsWith(u8, a, "--sort=")) {
                if (AurIndex.SortMode.parse(a["--sort=".len..])) |sm| self.sort_mode = sm;
            } else if (mem.eql(u8, a, "--sort") and i + 1 < argv.len) {
                i += 1;
                if (AurIndex.SortMode.parse(argv[i])) |sm| self.sort_mode = sm;
            } else if (mem.startsWith(u8, a, "--limit=")) {
                self.limit = std.fmt.parseInt(usize, a["--limit=".len..], 10) catch self.limit;
            } else if (mem.eql(u8, a, "--limit") and i + 1 < argv.len) {
                i += 1;
                self.limit = std.fmt.parseInt(usize, argv[i], 10) catch self.limit;
            } else if (mem.eql(u8, a, "--config") or mem.startsWith(u8, a, "--config=") or
                mem.eql(u8, a, "--dbpath") or mem.startsWith(u8, a, "--dbpath=") or
                mem.eql(u8, a, "--root") or mem.startsWith(u8, a, "--root="))
            {
                self.has_custom_db = true;
                if (op_flag == null) op_flag = a;
            } else {
                if (op_flag == null) op_flag = a;
            }
            continue;
        }
        if (!after_dashdash and mem.eql(u8, a, "-a")) {
            self.filter_aur = true;
            continue;
        }
        if (!after_dashdash and mem.eql(u8, a, "-q")) {
            self.quiet = true;
            continue;
        }
        if (!after_dashdash and mem.eql(u8, a, "-p") and op_flag != null) {
            self.dry_run = true;
            continue;
        }
        if (!after_dashdash and mem.eql(u8, a, "-n") and i + 1 < argv.len) {
            i += 1;
            self.limit = std.fmt.parseInt(usize, argv[i], 10) catch self.limit;
            continue;
        }
        if (!after_dashdash and a.len >= 2 and a[0] == '-' and op_flag == null) {
            op_flag = a;
            continue;
        }
        try self.pkgs.append(self.allocator, a);
    }

    const op = op_flag orelse {
        if (self.pkgs.items.len > 0) {
            self.action = .interactive_search;
        } else if (self.filter_aur) {
            self.action = .aur_upgrade;
        } else {
            self.action = .sysupgrade;
        }
        return;
    };

    if (mem.eql(u8, op, "-Ss") or mem.eql(u8, op, "-Ssa") or mem.eql(u8, op, "-Ssq")) {
        if (mem.eql(u8, op, "-Ssa")) self.filter_aur = true;
        if (mem.eql(u8, op, "-Ssq")) self.quiet = true;
        self.action = if (self.pkgs.items.len > 0) .search else .print_help;
    } else if (mem.eql(u8, op, "-Si") or mem.eql(u8, op, "-Sia")) {
        if (mem.eql(u8, op, "-Sia")) self.filter_aur = true;
        self.action = if (self.pkgs.items.len > 0) .info else .print_help;
    } else if (mem.eql(u8, op, "-Sp") or mem.eql(u8, op, "-Spa")) {
        if (mem.eql(u8, op, "-Spa")) self.filter_aur = true;
        self.action = if (self.pkgs.items.len > 0) .plan else .print_help;
    } else if (mem.eql(u8, op, "-S") or mem.eql(u8, op, "-Sa")) {
        if (mem.eql(u8, op, "-Sa")) self.filter_aur = true;
        self.action = if (self.pkgs.items.len > 0) .install else .print_help;
    } else if (mem.eql(u8, op, "-Syu") or mem.eql(u8, op, "-Syyu") or
        mem.eql(u8, op, "-Syua") or mem.eql(u8, op, "-Syyua") or mem.eql(u8, op, "-Su"))
    {
        if (self.has_custom_db) {
            self.action = .pacman_passthrough;
        } else if (self.filter_aur and !mem.endsWith(u8, op, "yua")) {
            self.action = .aur_upgrade;
        } else {
            self.action = .sysupgrade;
        }
    } else if (mem.eql(u8, op, "-Sua")) {
        self.action = .aur_upgrade;
    } else if (mem.eql(u8, op, "-Qu") or mem.eql(u8, op, "-Qua") or mem.eql(u8, op, "-Qur") or
        mem.eql(u8, op, "-Quq") or mem.eql(u8, op, "-Quaq"))
    {
        if (mem.eql(u8, op, "-Qua") or mem.eql(u8, op, "-Quaq")) self.filter_aur = true;
        if (mem.eql(u8, op, "-Qur")) self.filter_repo = true;
        if (mem.eql(u8, op, "-Quq") or mem.eql(u8, op, "-Quaq")) self.quiet = true;
        if (self.has_custom_db) {
            self.action = .pacman_passthrough;
        } else {
            self.action = .list_updates;
        }
    } else if (mem.eql(u8, op, "-Qma") or mem.eql(u8, op, "-Qmv")) {
        self.action = .foreign_status;
    } else if (mem.eql(u8, op, "-Bi")) {
        self.action = .build_local;
    } else if (mem.eql(u8, op, "-Ps")) {
        self.action = .stats;
    } else if (mem.eql(u8, op, "-B")) {
        self.action = .browse;
    } else if (mem.eql(u8, op, "-Sc") or mem.eql(u8, op, "-Scc")) {
        self.clean_all = mem.eql(u8, op, "-Scc");
        self.action = .clean_cache;
    } else if (mem.eql(u8, op, "-Yc")) {
        self.action = .clean_orphans;
    } else if (mem.eql(u8, op, "-G")) {
        self.action = if (self.pkgs.items.len > 0) .get_pkgbuild else .print_help;
    } else if (mem.eql(u8, op, "-Gp")) {
        self.print_pkgbuild = true;
        self.action = if (self.pkgs.items.len > 0) .get_pkgbuild else .print_help;
    } else if (mem.eql(u8, op, "-Gw")) {
        self.action = if (self.pkgs.items.len > 0) .open_pkg else .print_help;
    } else if (mem.startsWith(u8, op, "-R") or mem.startsWith(u8, op, "-Q") or
        mem.startsWith(u8, op, "-F") or mem.startsWith(u8, op, "-D") or
        mem.startsWith(u8, op, "-U") or mem.eql(u8, op, "-Sy") or
        mem.eql(u8, op, "-Syy") or mem.eql(u8, op, "-Sg") or mem.eql(u8, op, "-Sl"))
    {
        self.action = .pacman_passthrough;
    } else if (mem.startsWith(u8, op, "-S")) {
        self.action = .pacman_passthrough;
    } else {
        self.action = .invalid_flags;
    }
}

fn parseSimpleModifiers(self: *Args, rest: []const []const u8) void {
    for (rest) |a| {
        if (mem.eql(u8, a, "--json")) self.json = true;
        if (mem.eql(u8, a, "--deep")) self.deep = true;
        if (mem.eql(u8, a, "-q") or mem.eql(u8, a, "--quiet")) self.quiet = true;
        if (mem.eql(u8, a, "--no-tmpfs")) self.no_tmpfs = true;
        if (mem.eql(u8, a, "--no-fast-pkg")) self.no_fast_pkg = true;
        if (mem.eql(u8, a, "--ccache")) self.use_ccache = true;
        if (mem.eql(u8, a, "--sccache")) self.use_sccache = true;
        if (mem.eql(u8, a, "--mold")) self.use_mold = true;
    }
}

test "Args parses v0.2.0 power commands and modifiers" {
    const testing = std.testing;
    var a1 = Args.init(testing.allocator);
    defer a1.deinit();
    try a1.parseSlice(&.{ "-Ss", "zig", "--sort=votes", "--limit", "10", "--json" });
    try testing.expectEqual(Action.search, a1.action);
    try testing.expectEqual(AurIndex.SortMode.votes, a1.sort_mode);
    try testing.expectEqual(@as(usize, 10), a1.limit);
    try testing.expect(a1.json);

    var a2 = Args.init(testing.allocator);
    defer a2.deinit();
    try a2.parseSlice(&.{"stats"});
    try testing.expectEqual(Action.stats, a2.action);

    var a3 = Args.init(testing.allocator);
    defer a3.deinit();
    try a3.parseSlice(&.{ "browse", "--aur" });
    try testing.expectEqual(Action.browse, a3.action);
    try testing.expect(a3.filter_aur);

    var a4 = Args.init(testing.allocator);
    defer a4.deinit();
    try a4.parseSlice(&.{ "app", "run", "obsidian", "--disable-gpu" });
    try testing.expectEqual(Action.app, a4.action);
    try testing.expectEqual(AppAction.run, a4.app_action);
    try testing.expectEqual(@as(usize, 2), a4.pkgs.items.len);

    var a5 = Args.init(testing.allocator);
    defer a5.deinit();
    try a5.parseSlice(&.{ "-Syu", "--dry-run" });
    try testing.expectEqual(Action.sysupgrade, a5.action);
    try testing.expect(a5.dry_run);

    var a6 = Args.init(testing.allocator);
    defer a6.deinit();
    try a6.parseSlice(&.{"-Qma"});
    try testing.expectEqual(Action.foreign_status, a6.action);

    var a7 = Args.init(testing.allocator);
    defer a7.deinit();
    try a7.parseSlice(&.{ "-Bi", "." });
    try testing.expectEqual(Action.build_local, a7.action);
}
