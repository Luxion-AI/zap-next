//! Command-line flag parsing for zap (pacman/yay/paru-compatible + `zap app` AppImage manager).

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

const Args = @This();

allocator: Allocator,
action: Action = .unset,
app_action: AppAction = .help,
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
devel_override: ?bool = null,
noconfirm: bool = false,
needed: bool = false,
timings: bool = false,
print_pkgbuild: bool = false,
clean_all: bool = false, // -Scc vs -Sc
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
    get_pkgbuild, // zap -G / -Gp <pkg...>
    clean_cache, // zap -Sc / -Scc
    clean_orphans, // zap -Yc / --clean
    pacman_passthrough, // -R*, -Q*, -F*, -D*, -U*, -Sy, etc.
    bg_refresh_index, // internal detached background index sync
    app, // zap app <subcommand>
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
    update,
    remove,
    sync,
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
    if (mem.eql(u8, first, "-h") or mem.eql(u8, first, "--help")) {
        self.action = .print_help;
        return;
    }
    if (mem.eql(u8, first, "-v") or mem.eql(u8, first, "-V") or mem.eql(u8, first, "--version")) {
        self.action = .print_version;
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
        } else if (mem.eql(u8, sub, "update") or mem.eql(u8, sub, "upgrade") or mem.eql(u8, sub, "up")) {
            self.app_action = .update;
        } else if (mem.eql(u8, sub, "remove") or mem.eql(u8, sub, "rm") or mem.eql(u8, sub, "uninstall")) {
            self.app_action = .remove;
        } else if (mem.eql(u8, sub, "sync")) {
            self.app_action = .sync;
        } else if (mem.eql(u8, sub, "doctor")) {
            self.app_action = .doctor;
        } else {
            self.app_action = .help;
        }
        for (argv[2..]) |a| try self.pkgs.append(self.allocator, a);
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
            } else if (mem.eql(u8, a, "--noconfirm")) {
                self.noconfirm = true;
            } else if (mem.eql(u8, a, "--needed")) {
                self.needed = true;
            } else if (mem.eql(u8, a, "--timings")) {
                self.timings = true;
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

    if (mem.eql(u8, op, "-Ss") or mem.eql(u8, op, "-Ssa")) {
        if (mem.eql(u8, op, "-Ssa")) self.filter_aur = true;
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
    } else if (mem.eql(u8, op, "-Qu") or mem.eql(u8, op, "-Qua") or mem.eql(u8, op, "-Qur")) {
        if (mem.eql(u8, op, "-Qua")) self.filter_aur = true;
        if (mem.eql(u8, op, "-Qur")) self.filter_repo = true;
        if (self.has_custom_db) {
            self.action = .pacman_passthrough;
        } else {
            self.action = .list_updates;
        }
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

test "Args parses paru/yay muscle-memory flags (-Syua, -Ssa, -Qu, -Qua, -Yc, --devel)" {
    const testing = std.testing;
    var a1 = Args.init(testing.allocator);
    defer a1.deinit();
    try a1.parseSlice(&.{ "-Ssa", "zig", "lsp" });
    try testing.expectEqual(Action.search, a1.action);
    try testing.expect(a1.filter_aur);
    try testing.expectEqual(@as(usize, 2), a1.pkgs.items.len);

    var a2 = Args.init(testing.allocator);
    defer a2.deinit();
    try a2.parseSlice(&.{ "-Syua", "--nodevel" });
    try testing.expectEqual(Action.sysupgrade, a2.action);
    try testing.expectEqual(@as(?bool, false), a2.devel_override);

    var a3 = Args.init(testing.allocator);
    defer a3.deinit();
    try a3.parseSlice(&.{"-Qua"});
    try testing.expectEqual(Action.list_updates, a3.action);
    try testing.expect(a3.filter_aur);

    var a4 = Args.init(testing.allocator);
    defer a4.deinit();
    try a4.parseSlice(&.{"-Qu"});
    try testing.expectEqual(Action.list_updates, a4.action);
    try testing.expect(!a4.filter_aur);

    var a5 = Args.init(testing.allocator);
    defer a5.deinit();
    try a5.parseSlice(&.{"-Yc"});
    try testing.expectEqual(Action.clean_orphans, a5.action);

    var a6 = Args.init(testing.allocator);
    defer a6.deinit();
    try a6.parseSlice(&.{"-Scc"});
    try testing.expectEqual(Action.clean_cache, a6.action);
    try testing.expect(a6.clean_all);
}
