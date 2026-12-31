//! Interactive package downgrade / rollback from pacman & ~/.zap local package caches.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const c = @import("c");

const Alpm = @import("Alpm.zig");
const Config = @import("Config.zig");
const ui = @import("ui.zig");

pub const Candidate = struct {
    version: []const u8,
    arch: []const u8,
    source: []const u8,
    path: []const u8,
    size_bytes: u64,

    pub fn deinit(self: *Candidate, allocator: Allocator) void {
        allocator.free(self.version);
        allocator.free(self.arch);
        allocator.free(self.path);
        self.* = undefined;
    }
};

pub const ParsedArchive = struct {
    name: []const u8,
    version: []const u8,
    arch: []const u8,
};

/// Parse `<name>-<pkgver>-<pkgrel>-<arch>.pkg.tar[.zst|.xz|.gz]` strictly without touching disk.
pub fn parseArchiveFilename(filename: []const u8) ?ParsedArchive {
    if (mem.endsWith(u8, filename, ".sig")) return null;
    const base = blk: {
        const idx = mem.indexOf(u8, filename, ".pkg.tar") orelse return null;
        break :blk filename[0..idx];
    };
    const dash_arch = mem.lastIndexOfScalar(u8, base, '-') orelse return null;
    const arch = base[dash_arch + 1 ..];
    if (arch.len == 0) return null;
    const before_arch = base[0..dash_arch];
    const dash_rel = mem.lastIndexOfScalar(u8, before_arch, '-') orelse return null;
    const before_rel = before_arch[0..dash_rel];
    const dash_ver = mem.lastIndexOfScalar(u8, before_rel, '-') orelse return null;
    const name = before_rel[0..dash_ver];
    const version = base[dash_ver + 1 .. dash_arch];
    if (name.len == 0 or version.len == 0) return null;
    return .{ .name = name, .version = version, .arch = arch };
}

fn scanDir(
    allocator: Allocator,
    io: Io,
    dir_path: []const u8,
    source_label: []const u8,
    pkg_name: []const u8,
    max_depth: usize,
    depth: usize,
    out: *std.ArrayList(Candidate),
) void {
    if (depth > max_depth) return;
    var dir = Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            if (depth < max_depth) {
                const sub = Dir.path.join(allocator, &.{ dir_path, entry.name }) catch continue;
                defer allocator.free(sub);
                scanDir(allocator, io, sub, source_label, pkg_name, max_depth, depth + 1, out);
            }
            continue;
        }
        if (entry.kind != .file) continue;
        const parsed = parseArchiveFilename(entry.name) orelse continue;
        if (!mem.eql(u8, parsed.name, pkg_name)) continue;

        const full = Dir.path.join(allocator, &.{ dir_path, entry.name }) catch continue;
        const st = dir.statFile(io, entry.name, .{}) catch {
            allocator.free(full);
            continue;
        };
        const ver_copy = allocator.dupe(u8, parsed.version) catch {
            allocator.free(full);
            continue;
        };
        const arch_copy = allocator.dupe(u8, parsed.arch) catch {
            allocator.free(ver_copy);
            allocator.free(full);
            continue;
        };
        out.append(allocator, .{
            .version = ver_copy,
            .arch = arch_copy,
            .source = source_label,
            .path = full,
            .size_bytes = st.size,
        }) catch {
            allocator.free(arch_copy);
            allocator.free(ver_copy);
            allocator.free(full);
        };
    }
}

pub fn findCandidates(
    allocator: Allocator,
    io: Io,
    cfg: *const Config,
    pkg_name: []const u8,
) ![]Candidate {
    var list: std.ArrayList(Candidate) = .empty;
    errdefer {
        for (list.items) |*item| item.deinit(allocator);
        list.deinit(allocator);
    }

    scanDir(allocator, io, "/var/cache/pacman/pkg", "pacman-cache", pkg_name, 0, 0, &list);

    const zap_build = try Dir.path.join(allocator, &.{ cfg.home, ".zap", ".build", pkg_name });
    defer allocator.free(zap_build);
    scanDir(allocator, io, zap_build, "zap-build", pkg_name, 2, 0, &list);

    // Sort newest version first using libalpm vercmp.
    const SortCtx = struct {
        alloc: Allocator,
        fn lessThan(ctx: @This(), a: Candidate, b: Candidate) bool {
            const ord = Alpm.compareVersions(ctx.alloc, a.version, b.version) catch return false;
            if (ord != .eq) return ord == .gt;
            return mem.order(u8, a.path, b.path) == .lt;
        }
    };
    mem.sort(Candidate, list.items, SortCtx{ .alloc = allocator }, SortCtx.lessThan);
    return try list.toOwnedSlice(allocator);
}

fn hasFzf(allocator: Allocator, io: Io, environ_map: *const std.process.Environ.Map) bool {
    const path_env = environ_map.get("PATH") orelse return false;
    var it = mem.splitScalar(u8, path_env, ':');
    while (it.next()) |d| {
        if (d.len == 0) continue;
        const cand = Dir.path.join(allocator, &.{ d, "fzf" }) catch continue;
        defer allocator.free(cand);
        if (Dir.accessAbsolute(io, cand, .{})) |_| return true else |_| {}
    }
    return false;
}

pub fn runDowngrade(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    pkg_name: []const u8,
    as_json: bool,
    noconfirm: bool,
    pal: ui.Palette,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    if (pkg_name.len == 0) return error.MissingPackageName;

    var installed_ver: ?[]u8 = null;
    defer if (installed_ver) |v| allocator.free(v);
    if (Alpm.init(allocator, .{ .repos = cfg.repos.items })) |alpm_val| {
        var alpm = alpm_val;
        defer alpm.deinit();
        if (alpm.installedVersion(pkg_name) catch null) |v| {
            installed_ver = try allocator.dupe(u8, v);
        }
    } else |_| {}

    const cands = try findCandidates(allocator, io, cfg, pkg_name);
    defer {
        for (cands) |*item| item.deinit(allocator);
        allocator.free(cands);
    }

    if (as_json) {
        try stdout.writeByte('[');
        for (cands, 0..) |item, i| {
            if (i > 0) try stdout.writeByte(',');
            const is_cur = if (installed_ver) |iv| mem.eql(u8, iv, item.version) else false;
            try stdout.writeAll("{\"version\":");
            try std.json.Stringify.value(item.version, .{}, stdout);
            try stdout.writeAll(",\"arch\":");
            try std.json.Stringify.value(item.arch, .{}, stdout);
            try stdout.writeAll(",\"source\":");
            try std.json.Stringify.value(item.source, .{}, stdout);
            try stdout.writeAll(",\"path\":");
            try std.json.Stringify.value(item.path, .{}, stdout);
            try stdout.print(",\"size_bytes\":{d},\"installed\":{}}}", .{ item.size_bytes, is_cur });
        }
        try stdout.writeAll("]\n");
        return 0;
    }

    try ui.boxHeader(stdout, pal, "zap Downgrade / Rollback", "Local pacman & ~/.zap Package Archives");
    try ui.kv(stdout, pal, "Package", pkg_name);
    try ui.kv(stdout, pal, "Installed", installed_ver orelse "(not installed)");

    if (cands.len == 0) {
        try stdout.print("\n  {s}No cached archives found for `{s}` in /var/cache/pacman/pkg or ~/.zap/.build.{s}\n\n", .{ pal.yellow, pkg_name, pal.reset });
        return 1;
    }

    try stdout.writeByte('\n');
    for (cands, 0..) |item, i| {
        var sz_buf: [32]u8 = undefined;
        const is_cur = if (installed_ver) |iv| mem.eql(u8, iv, item.version) else false;
        const tag = if (is_cur) " [installed]" else "";
        const tcol = if (is_cur) pal.cyan else "";
        try stdout.print("  {s}{d:>2}{s}  {s}{s:<24}{s} {s:<12} {s:>10}  {s}{s}{s}{s}\n", .{
            pal.mint,    i + 1,                                    pal.reset,
            pal.bold,    item.version,                             pal.reset,
            item.source, ui.formatBytes(&sz_buf, item.size_bytes), pal.dim,
            tcol,        tag,                                      pal.reset,
        });
    }
    try stdout.flush();

    var chosen_idx: ?usize = null;
    if (c.isatty(std.posix.STDIN_FILENO) == 0) {
        return 0;
    }

    if (hasFzf(allocator, io, environ_map) and cands.len > 1) {
        var input_buf: std.Io.Writer.Allocating = .init(allocator);
        defer input_buf.deinit();
        for (cands, 0..) |item, i| {
            var sz_buf: [32]u8 = undefined;
            const is_cur = if (installed_ver) |iv| mem.eql(u8, iv, item.version) else false;
            try input_buf.writer.print("{d}\t{s}\t{s}\t{s}{s}\n", .{
                i + 1,
                item.version,
                item.source,
                ui.formatBytes(&sz_buf, item.size_bytes),
                if (is_cur) " [installed]" else "",
            });
        }
        var child = try std.process.spawn(io, .{
            .argv = &.{ "fzf", "--height=40%", "--reverse", "--with-nth=2..", "--prompt=Select archive > " },
            .environ_map = environ_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        if (child.stdin) |sin| {
            sin.writeStreamingAll(io, input_buf.written()) catch {};
            sin.close(io);
            child.stdin = null;
        }
        var out_buf: [512]u8 = undefined;
        var out_len: usize = 0;
        if (child.stdout) |sout| {
            out_len = sout.readStreaming(io, &.{&out_buf}) catch 0;
        }
        const term = try child.wait(io);
        switch (term) {
            .exited => |code| if (code == 0 and out_len > 0) {
                const line = mem.trim(u8, out_buf[0..out_len], " \t\r\n");
                const tab = mem.indexOfScalar(u8, line, '\t') orelse line.len;
                if (std.fmt.parseInt(usize, line[0..tab], 10) catch null) |num| {
                    if (num >= 1 and num <= cands.len) chosen_idx = num - 1;
                }
            },
            else => {},
        }
    } else {
        try stderr.print("\n{s}==>{s} Select archive number (empty to cancel): ", .{ pal.mint, pal.reset });
        try stderr.flush();
        var line_buf: [64]u8 = undefined;
        const n = Io.File.stdin().readStreaming(io, &.{&line_buf}) catch 0;
        const trimmed = mem.trim(u8, line_buf[0..n], " \t\r\n");
        if (trimmed.len > 0) {
            if (std.fmt.parseInt(usize, trimmed, 10) catch null) |num| {
                if (num >= 1 and num <= cands.len) chosen_idx = num - 1;
            }
        }
    }

    const idx = chosen_idx orelse {
        try stderr.writeAll("Cancelled.\n");
        return 0;
    };
    const chosen = cands[idx];
    if (ui.isCriticalPkg(pkg_name)) {
        try stderr.print("{s}WARNING:{s} `{s}` is a [CORE] system package! Downgrading it can break boot or libraries.\n", .{
            pal.red, pal.reset, pkg_name,
        });
        try stderr.flush();
    }
    try stderr.print("{s}::{s} Installing {s} via pacman -U...\n", .{ pal.blue, pal.reset, chosen.path });
    try stderr.flush();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ cfg.sudoProgram(), "pacman", "-U" });
    if (noconfirm) try argv.append(allocator, "--noconfirm");
    try argv.append(allocator, chosen.path);

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = environ_map,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

test "parseArchiveFilename strictly splits package name, version, and arch" {
    const testing = std.testing;
    const a = parseArchiveFilename("ripgrep-14.1.1-1-x86_64.pkg.tar.zst").?;
    try testing.expectEqualStrings("ripgrep", a.name);
    try testing.expectEqualStrings("14.1.1-1", a.version);
    try testing.expectEqualStrings("x86_64", a.arch);

    const b = parseArchiveFilename("foo-bar-baz-1:2.0.0-3-any.pkg.tar").?;
    try testing.expectEqualStrings("foo-bar-baz", b.name);
    try testing.expectEqualStrings("1:2.0.0-3", b.version);
    try testing.expectEqualStrings("any", b.arch);

    // Must ignore signatures and non-matching files.
    try testing.expect(parseArchiveFilename("ripgrep-14.1.1-1-x86_64.pkg.tar.zst.sig") == null);
    try testing.expect(parseArchiveFilename("README.md") == null);
}
