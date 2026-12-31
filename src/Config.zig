//! Runtime configuration for zap: XDG paths, zap.conf INI options, and /etc/pacman.conf parser.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;

const Config = @This();

// Build & speed defaults tuned for reliability + speed (like yay/paru, with safe local wins).
fast_pkg_ext: bool = true, // PKGEXT='.pkg.tar' on scoped zap makepkg overlay
use_tmpfs: bool = true, // RAM-guarded /tmp/zap-build
tmpfs_min_free_mib: u64 = 3072,
ram_min_avail_mib: u64 = 4096,
use_ccache: bool = false, // Opt-in for reliability
use_sccache: bool = false, // Opt-in for reliability
use_mold: bool = false, // Opt-in for reliability
devel: bool = true, // Check -git/-vcs updates (inherits paru.conf Devel too)
appimage_upgrade: bool = true, // Include managed AppImages in `zap` / `zap -Syu`
cache_ttl_secs: i64 = 3600, // Stale-while-revalidate background refresh interval (1h)
max_concurrent_fetches: usize = 6,
sudo_bin: ?[]const u8 = null,
sudo_loop: bool = false,
db_path: ?[]const u8 = null,
log_file: ?[]const u8 = null,
skill_index_url: ?[]const u8 = null,
skill_targets: ?[]const u8 = null,
skill_public_key: ?[]const u8 = null,
require_skill_sig: bool = false,
blacklist_disk_build: std.ArrayList([]const u8) = .empty,

// Parsed from /etc/pacman.conf (falls back to Arch defaults if unavailable).
repos: std.ArrayList([]const u8) = .empty,
ignore_pkg: std.ArrayList([]const u8) = .empty,
ignore_group: std.ArrayList([]const u8) = .empty,

// XDG directories (owned slices).
home: []const u8,
cache_dir: []const u8,
config_dir: []const u8,
data_dir: []const u8,
bin_dir: []const u8,
apps_dir: []const u8,
appimage_dir: []const u8,

pub fn init(allocator: Allocator, io: Io, environ_map: *const std.process.Environ.Map) !Config {
    const home = try allocator.dupe(u8, environ_map.get("HOME") orelse return error.NoHomeEnvVarFound);
    errdefer allocator.free(home);

    const cache_root = environ_map.get("XDG_CACHE_HOME");
    const cache_dir = if (cache_root) |r|
        if (r.len > 0) try Dir.path.join(allocator, &.{ r, "zap" }) else try Dir.path.join(allocator, &.{ home, ".cache", "zap" })
    else
        try Dir.path.join(allocator, &.{ home, ".cache", "zap" });
    errdefer allocator.free(cache_dir);

    const cfg_root = environ_map.get("XDG_CONFIG_HOME");
    const config_dir = if (cfg_root) |r|
        if (r.len > 0) try Dir.path.join(allocator, &.{ r, "zap" }) else try Dir.path.join(allocator, &.{ home, ".config", "zap" })
    else
        try Dir.path.join(allocator, &.{ home, ".config", "zap" });
    errdefer allocator.free(config_dir);

    const data_root = environ_map.get("XDG_DATA_HOME");
    const data_base = if (data_root) |r|
        if (r.len > 0) try allocator.dupe(u8, r) else try Dir.path.join(allocator, &.{ home, ".local", "share" })
    else
        try Dir.path.join(allocator, &.{ home, ".local", "share" });
    defer allocator.free(data_base);

    const data_dir = try Dir.path.join(allocator, &.{ data_base, "zap" });
    errdefer allocator.free(data_dir);
    const bin_dir = try Dir.path.join(allocator, &.{ home, ".local", "bin" });
    errdefer allocator.free(bin_dir);
    const apps_dir = try Dir.path.join(allocator, &.{ data_base, "applications" });
    errdefer allocator.free(apps_dir);
    const appimage_dir = try Dir.path.join(allocator, &.{ data_dir, "appimages" });
    errdefer allocator.free(appimage_dir);

    var cfg: Config = .{
        .home = home,
        .cache_dir = cache_dir,
        .config_dir = config_dir,
        .data_dir = data_dir,
        .bin_dir = bin_dir,
        .apps_dir = apps_dir,
        .appimage_dir = appimage_dir,
    };
    errdefer cfg.deinit(allocator);

    cfg.loadPacmanConfWithIncludes(allocator, io, "/etc/pacman.conf", 0) catch {};
    if (cfg.repos.items.len == 0) {
        for ([_][]const u8{ "core", "extra", "multilib" }) |r| {
            try cfg.repos.append(allocator, try allocator.dupe(u8, r));
        }
    }

    // Inherit existing paru.conf preferences (e.g. Devel, Sudo) before applying zap.conf overrides.
    cfg.loadParuConf(allocator, io, "/etc/paru.conf") catch {};
    const user_paru_conf = try Dir.path.join(allocator, &.{ home, ".config", "paru", "paru.conf" });
    defer allocator.free(user_paru_conf);
    cfg.loadParuConf(allocator, io, user_paru_conf) catch {};

    const zap_conf_path = try Dir.path.join(allocator, &.{ config_dir, "zap.conf" });
    defer allocator.free(zap_conf_path);
    cfg.loadZapConf(allocator, io, zap_conf_path) catch {};

    return cfg;
}

pub fn deinit(self: *Config, allocator: Allocator) void {
    if (self.sudo_bin) |s| allocator.free(s);
    if (self.db_path) |s| allocator.free(s);
    if (self.log_file) |s| allocator.free(s);
    if (self.skill_index_url) |s| allocator.free(s);
    if (self.skill_targets) |s| allocator.free(s);
    if (self.skill_public_key) |s| allocator.free(s);
    for (self.blacklist_disk_build.items) |s| allocator.free(s);
    self.blacklist_disk_build.deinit(allocator);
    for (self.repos.items) |s| allocator.free(s);
    self.repos.deinit(allocator);
    for (self.ignore_pkg.items) |s| allocator.free(s);
    self.ignore_pkg.deinit(allocator);
    for (self.ignore_group.items) |s| allocator.free(s);
    self.ignore_group.deinit(allocator);
    allocator.free(self.appimage_dir);
    allocator.free(self.apps_dir);
    allocator.free(self.bin_dir);
    allocator.free(self.data_dir);
    allocator.free(self.config_dir);
    allocator.free(self.cache_dir);
    allocator.free(self.home);
    self.* = undefined;
}

pub fn isBlacklistedFromTmpfs(self: *const Config, pkgbase: []const u8) bool {
    const built_in = [_][]const u8{
        "chromium",
        "electron",
        "ungoogled-chromium",
        "libreoffice",
        "llvm",
        "linux",
        "qt6-webengine",
    };
    for (built_in) |b| {
        if (mem.startsWith(u8, pkgbase, b)) return true;
    }
    for (self.blacklist_disk_build.items) |b| {
        if (mem.eql(u8, pkgbase, b)) return true;
    }
    return false;
}

pub fn isIgnoredPkg(self: *const Config, name: []const u8) bool {
    for (self.ignore_pkg.items) |p| {
        if (mem.eql(u8, p, name)) return true;
    }
    return false;
}

pub fn sudoProgram(self: *const Config) []const u8 {
    if (self.sudo_bin) |s| {
        if (s.len > 0) return s;
    }
    return "sudo";
}

pub fn dbPath(self: *const Config) []const u8 {
    if (self.db_path) |s| {
        if (s.len > 0) return s;
    }
    return "/var/lib/pacman";
}

pub fn logFile(self: *const Config) []const u8 {
    if (self.log_file) |s| {
        if (s.len > 0) return s;
    }
    return "/var/log/pacman.log";
}

pub fn loadParuConf(self: *Config, allocator: Allocator, io: Io, path: []const u8) !void {
    const text = try Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024));
    defer allocator.free(text);
    self.parseParuConf(allocator, text) catch {};
}

pub fn parseParuConf(self: *Config, allocator: Allocator, text: []const u8) !void {
    var section: []const u8 = "";
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[' and line[line.len - 1] == ']') {
            section = mem.trim(u8, line[1 .. line.len - 1], " \t");
            continue;
        }
        if (mem.indexOfScalar(u8, line, '=')) |eq| {
            const key = mem.trim(u8, line[0..eq], " \t");
            const val = mem.trim(u8, line[eq + 1 ..], " \t");
            if (mem.eql(u8, section, "bin") and mem.eql(u8, key, "Sudo") and val.len > 0) {
                if (self.sudo_bin) |old| allocator.free(old);
                self.sudo_bin = try allocator.dupe(u8, val);
            } else if (mem.eql(u8, key, "Devel")) {
                self.devel = parseBool(val, true);
            }
        } else {
            if (mem.eql(u8, line, "Devel")) self.devel = true;
        }
    }
}

pub fn loadPacmanConf(self: *Config, allocator: Allocator, io: Io, path: []const u8) !void {
    const text = try Dir.cwd().readFileAlloc(io, path, allocator, .limited(256 * 1024));
    defer allocator.free(text);
    try self.parsePacmanConf(allocator, text);
}

pub fn parsePacmanConf(self: *Config, allocator: Allocator, text: []const u8) !void {
    var in_options = false;
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[' and line[line.len - 1] == ']') {
            const section = mem.trim(u8, line[1 .. line.len - 1], " \t");
            in_options = mem.eql(u8, section, "options");
            if (section.len > 0 and !in_options) {
                var dup = false;
                for (self.repos.items) |existing| {
                    if (mem.eql(u8, existing, section)) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) try self.repos.append(allocator, try allocator.dupe(u8, section));
            }
            continue;
        }
        if (in_options) {
            if (mem.indexOfScalar(u8, line, '=')) |eq| {
                const key = mem.trim(u8, line[0..eq], " \t");
                const val = mem.trim(u8, line[eq + 1 ..], " \t");
                if (mem.eql(u8, key, "IgnorePkg")) {
                    try appendWords(allocator, &self.ignore_pkg, val);
                } else if (mem.eql(u8, key, "IgnoreGroup")) {
                    try appendWords(allocator, &self.ignore_group, val);
                } else if (mem.eql(u8, key, "DBPath") and val.len > 0) {
                    if (self.db_path) |old| allocator.free(old);
                    self.db_path = try allocator.dupe(u8, val);
                } else if (mem.eql(u8, key, "LogFile") and val.len > 0) {
                    if (self.log_file) |old| allocator.free(old);
                    self.log_file = try allocator.dupe(u8, val);
                }
            }
        }
    }
}

pub fn loadPacmanConfWithIncludes(self: *Config, allocator: Allocator, io: Io, path: []const u8, depth: usize) !void {
    if (depth > 3) return;
    const text = try Dir.cwd().readFileAlloc(io, path, allocator, .limited(256 * 1024));
    defer allocator.free(text);
    try self.parsePacmanConf(allocator, text);
    var lines = mem.splitScalar(u8, text, '\n');
    var in_options = false;
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[' and line[line.len - 1] == ']') {
            const sec = mem.trim(u8, line[1 .. line.len - 1], " \t");
            in_options = mem.eql(u8, sec, "options");
            continue;
        }
        if (in_options) {
            if (mem.indexOfScalar(u8, line, '=')) |eq| {
                const k = mem.trim(u8, line[0..eq], " \t");
                const v = mem.trim(u8, line[eq + 1 ..], " \t");
                if (mem.eql(u8, k, "Include") and mem.indexOfScalar(u8, v, '*') == null and
                    mem.indexOf(u8, v, "mirrorlist") == null)
                {
                    self.loadPacmanConfWithIncludes(allocator, io, v, depth + 1) catch {};
                }
            }
        }
    }
}

pub fn loadZapConf(self: *Config, allocator: Allocator, io: Io, path: []const u8) !void {
    const text = try Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024));
    defer allocator.free(text);
    try self.parseZapConf(allocator, text);
}

pub fn parseZapConf(self: *Config, allocator: Allocator, text: []const u8) !void {
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == '[') continue;
        const eq = mem.indexOfScalar(u8, line, '=') orelse {
            if (mem.eql(u8, line, "FastPkgExt")) self.fast_pkg_ext = true;
            if (mem.eql(u8, line, "UseTmpfs")) self.use_tmpfs = true;
            if (mem.eql(u8, line, "UseCcache")) self.use_ccache = true;
            if (mem.eql(u8, line, "UseSccache")) self.use_sccache = true;
            if (mem.eql(u8, line, "UseMold")) self.use_mold = true;
            if (mem.eql(u8, line, "Devel")) self.devel = true;
            if (mem.eql(u8, line, "AppImageUpgrade")) self.appimage_upgrade = true;
            continue;
        };
        const key = mem.trim(u8, line[0..eq], " \t");
        const val = mem.trim(u8, line[eq + 1 ..], " \t");
        if (mem.eql(u8, key, "FastPkgExt")) {
            self.fast_pkg_ext = parseBool(val, self.fast_pkg_ext);
        } else if (mem.eql(u8, key, "UseTmpfs")) {
            self.use_tmpfs = parseBool(val, self.use_tmpfs);
        } else if (mem.eql(u8, key, "UseCcache")) {
            self.use_ccache = parseBool(val, self.use_ccache);
        } else if (mem.eql(u8, key, "UseSccache")) {
            self.use_sccache = parseBool(val, self.use_sccache);
        } else if (mem.eql(u8, key, "UseMold")) {
            self.use_mold = parseBool(val, self.use_mold);
        } else if (mem.eql(u8, key, "Devel")) {
            self.devel = parseBool(val, self.devel);
        } else if (mem.eql(u8, key, "AppImageUpgrade")) {
            self.appimage_upgrade = parseBool(val, self.appimage_upgrade);
        } else if (mem.eql(u8, key, "TmpfsMinFreeMiB")) {
            self.tmpfs_min_free_mib = std.fmt.parseInt(u64, val, 10) catch self.tmpfs_min_free_mib;
        } else if (mem.eql(u8, key, "RamMinAvailMiB")) {
            self.ram_min_avail_mib = std.fmt.parseInt(u64, val, 10) catch self.ram_min_avail_mib;
        } else if (mem.eql(u8, key, "CacheTtlSeconds")) {
            self.cache_ttl_secs = std.fmt.parseInt(i64, val, 10) catch self.cache_ttl_secs;
        } else if (mem.eql(u8, key, "MaxConcurrentFetches")) {
            self.max_concurrent_fetches = std.fmt.parseInt(usize, val, 10) catch self.max_concurrent_fetches;
        } else if (mem.eql(u8, key, "SudoBin") and val.len > 0) {
            if (self.sudo_bin) |old| allocator.free(old);
            self.sudo_bin = try allocator.dupe(u8, val);
        } else if (mem.eql(u8, key, "SudoLoop")) {
            self.sudo_loop = parseBool(val, self.sudo_loop);
        } else if (mem.eql(u8, key, "SkillIndexUrl") and val.len > 0) {
            if (self.skill_index_url) |old| allocator.free(old);
            self.skill_index_url = try allocator.dupe(u8, val);
        } else if (mem.eql(u8, key, "SkillTargets") and val.len > 0) {
            if (self.skill_targets) |old| allocator.free(old);
            self.skill_targets = try allocator.dupe(u8, val);
        } else if (mem.eql(u8, key, "SkillPublicKey") and val.len > 0) {
            if (self.skill_public_key) |old| allocator.free(old);
            self.skill_public_key = try allocator.dupe(u8, val);
        } else if (mem.eql(u8, key, "RequireSkillSignature")) {
            self.require_skill_sig = parseBool(val, self.require_skill_sig);
        } else if (mem.eql(u8, key, "DiskBuildPackages")) {
            try appendWords(allocator, &self.blacklist_disk_build, val);
        }
    }
}

fn appendWords(allocator: Allocator, list: *std.ArrayList([]const u8), val: []const u8) !void {
    var it = mem.tokenizeAny(u8, val, " \t,");
    while (it.next()) |w| {
        try list.append(allocator, try allocator.dupe(u8, w));
    }
}

fn parseBool(val: []const u8, fallback: bool) bool {
    if (std.ascii.eqlIgnoreCase(val, "true") or
        mem.eql(u8, val, "1") or
        std.ascii.eqlIgnoreCase(val, "yes")) return true;
    if (std.ascii.eqlIgnoreCase(val, "false") or
        mem.eql(u8, val, "0") or
        std.ascii.eqlIgnoreCase(val, "no")) return false;
    return fallback;
}

test "parsePacmanConf captures custom CachyOS repos and IgnorePkg" {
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
    defer {
        for (cfg.repos.items) |s| testing.allocator.free(s);
        cfg.repos.deinit(testing.allocator);
        for (cfg.ignore_pkg.items) |s| testing.allocator.free(s);
        cfg.ignore_pkg.deinit(testing.allocator);
        for (cfg.ignore_group.items) |s| testing.allocator.free(s);
        cfg.ignore_group.deinit(testing.allocator);
    }
    const sample =
        \\[options]
        \\IgnorePkg = linux-cachyos foo
        \\[cachyos-v3]
        \\Include = /etc/pacman.d/cachyos-v3-mirrorlist
        \\[core]
        \\[extra]
        \\[multilib]
    ;
    try cfg.parsePacmanConf(testing.allocator, sample);
    try testing.expectEqual(@as(usize, 4), cfg.repos.items.len);
    try testing.expectEqualStrings("cachyos-v3", cfg.repos.items[0]);
    try testing.expect(cfg.isIgnoredPkg("linux-cachyos"));
    try testing.expect(cfg.isIgnoredPkg("foo"));
    try testing.expect(!cfg.isIgnoredPkg("bar"));
}
