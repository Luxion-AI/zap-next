//! Extended v0.2.0 power commands for zap:
//! `stats`/`-Ps`, `doctor`, `config`, `browse` (fzf TUI), `-Qma`/`-Qmv`, `-Bi`, `open`/`-Gw`.

const std = @import("std");
const Allocator = std.mem.Allocator;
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
const Audit = @import("Audit.zig");
const AurHotIndex = @import("AurHotIndex.zig");
const PkgbuildGuard = @import("PkgbuildGuard.zig");
const Preflight = @import("Preflight.zig");
const Skill = @import("Skill.zig");
const SudoLoop = @import("SudoLoop.zig");
const ui = @import("ui.zig");

pub fn printHelp(w: *Io.Writer, pal: ui.Palette, version: []const u8) !void {
    var sub_buf: [96]u8 = undefined;
    const sub = std.fmt.bufPrint(&sub_buf, "v{s} · Official Repos + AUR + AppImage (Zig 0.17)", .{version}) catch version;
    try ui.boxHeader(w, pal, "zap — All-in-One Arch Linux Package Manager", sub);

    try ui.section(w, pal, "Daily Package Operations");
    try w.print("  {s}zap{s}                             Upgrade repos, AUR & AppImages\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap <query...>{s}                  Interactive search & install (1-3 ^2 / all)\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap browse [--repo|--aur]{s}       Live fzf TUI browser with instant preview\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap -S <pkg|repo/pkg|aur/pkg>{s}   Install (also gh:o/r, URL, *.AppImage)\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap -Ss <words...>{s}              Multi-word SIMD search (match highlighting)\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap -Si <pkg|repo/pkg|aur/pkg>{s}  Full metadata, deps, dates & status\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap -Sp <pkg>{s}                   Recursive color-coded dependency tree\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap -Syu [--dry-run]{s}            Full upgrade or grouped [CORE] preview\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap -Qu / -Qua / -Qur{s}           List all / AUR / official pending updates\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap -Qma / -Qmv{s}                 Audit foreign pkgs (AUR vs local-only)\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap -Bi [dir]{s}                   Build & install local PKGBUILD directory\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap -G / -Gp / -Gw <pkg>{s}        Snapshot / bat PKGBUILD / open AUR URL\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap downgrade <pkg>{s}             Rollback pkg from local pacman/zap cache\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap news [--all|--mark-read]{s}    Arch Linux news & intervention alerts\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap audit [--json|-q]{s}           Check installed pkgs vs Arch CVE tracker\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap -Yc / -Sc / -Scc{s}            Remove orphans / clean package & zap caches\n", .{ pal.mint, pal.reset });
    try w.print("  {s}zap -R / -Q / -F / -U ...{s}       Transparent pacman passthrough\n", .{ pal.mint, pal.reset });

    try ui.section(w, pal, "AppImage Package Manager");
    try w.print("  {s}zap app search / sync{s}           Search or refresh AppImageHub catalog\n", .{ pal.magenta, pal.reset });
    try w.print("  {s}zap app install <src>{s}           File, URL, gh:owner/repo, or Hub name\n", .{ pal.magenta, pal.reset });
    try w.print("  {s}zap app list / info <id>{s}        Aligned table (--json, -q) or details\n", .{ pal.magenta, pal.reset });
    try w.print("  {s}zap app run <id> [args...]{s}      Launch managed AppImage directly\n", .{ pal.magenta, pal.reset });
    try w.print("  {s}zap app update / rollback / rm{s}  Update, undo last update, or uninstall\n", .{ pal.magenta, pal.reset });

    try ui.section(w, pal, "AI Agent Skill Manager (SkillSpector-Verified Mirror)");
    try w.print("  {s}zap skill sync / search [q]{s}     Refresh or query verified skills mirror\n", .{ pal.cyan, pal.reset });
    try w.print("  {s}zap skill install <id|dir>{s}       SHA-256 verify, scan, review & symlink\n", .{ pal.cyan, pal.reset });
    try w.print("  {s}zap skill scan <id|dir>{s}          Static scan (+ SkillSpector if installed)\n", .{ pal.cyan, pal.reset });
    try w.print("  {s}zap skill list / info / doctor{s}   Inspect store, targets & symlinks\n", .{ pal.cyan, pal.reset });
    try w.print("  {s}zap skill update / rollback / rm{s} Update, undo last update, or remove\n", .{ pal.cyan, pal.reset });

    try ui.section(w, pal, "System & Diagnostics");
    try w.print("  {s}zap stats (-Ps){s}                 Package dashboard & Top 10 largest pkgs\n", .{ pal.cyan, pal.reset });
    try w.print("  {s}zap doctor{s}                      Audit repos, indexes, tmpfs, FUSE & timer\n", .{ pal.cyan, pal.reset });
    try w.print("  {s}zap config{s}                      Show effective pacman/paru/zap settings\n", .{ pal.cyan, pal.reset });

    try ui.section(w, pal, "Power Flags");
    try w.print("  {s}-a/--aur  --repo  --appimage{s}    Filter source\n", .{ pal.dim, pal.reset });
    try w.print("  {s}--sort=<rel|votes|pop|name|recent>  --limit=<N>  -q/--quiet  --json{s}\n", .{ pal.dim, pal.reset });
    try w.print("  {s}--devel / --nodevel  --needed  --noconfirm  --dry-run  --raw  --timings{s}\n", .{ pal.dim, pal.reset });
    try w.print("  {s}--refresh-index  --no-tmpfs  --no-fast-pkg  --chroot  --ccache  --sccache  --mold{s}\n\n", .{ pal.dim, pal.reset });
}

fn dirSizeBytes(allocator: Allocator, io: Io, path: []const u8) u64 {
    var total: u64 = 0;
    var dir = Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var walker = dir.walkSelectively(allocator) catch return 0;
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            walker.enter(io, entry) catch {};
            continue;
        }
        if (entry.kind != .file) continue;
        const st = dir.statFile(io, entry.path, .{ .follow_symlinks = false }) catch continue;
        total +|= st.size;
    }
    return total;
}

fn hasInPath(allocator: Allocator, io: Io, environ_map: *const std.process.Environ.Map, cmd: []const u8) bool {
    const path_env = environ_map.get("PATH") orelse return false;
    var it = mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const cand = Dir.path.join(allocator, &.{ dir, cmd }) catch continue;
        defer allocator.free(cand);
        if (Dir.accessAbsolute(io, cand, .{})) |_| return true else |_| {}
    }
    return false;
}

fn timerActive(allocator: Allocator, io: Io, environ_map: *const std.process.Environ.Map) ?[]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "systemctl", "--user", "is-active", "zap-index-sync.timer" },
        .environ_map = environ_map,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch return null;
    defer allocator.free(res.stderr);
    const trimmed = mem.trim(u8, res.stdout, " \t\r\n");
    if (trimmed.len == 0) {
        allocator.free(res.stdout);
        return null;
    }
    const copy = allocator.dupe(u8, trimmed) catch {
        allocator.free(res.stdout);
        return null;
    };
    allocator.free(res.stdout);
    return copy;
}

fn cachedBuildDirSize(allocator: Allocator, io: Io, cache_dir: []const u8, zap_dir: []const u8, deep: bool) u64 {
    const st = Dir.cwd().statFile(io, zap_dir, .{}) catch return 0;
    const mtime_ns: i128 = st.mtime.nanoseconds;
    const ctime_ns: i128 = st.ctime.nanoseconds;
    const stamp_path = Dir.path.join(allocator, &.{ cache_dir, "stats-cache.json" }) catch return dirSizeBytes(allocator, io, zap_dir);
    defer allocator.free(stamp_path);

    if (!deep) {
        if (Dir.cwd().readFileAlloc(io, stamp_path, allocator, .limited(4096))) |raw| {
            defer allocator.free(raw);
            const Cached = struct { mtime_ns: i128, ctime_ns: i128, bytes: u64 };
            if (std.json.parseFromSlice(Cached, allocator, raw, .{ .ignore_unknown_fields = true })) |p| {
                defer p.deinit();
                if (p.value.mtime_ns == mtime_ns and p.value.ctime_ns == ctime_ns) return p.value.bytes;
            } else |_| {}
        } else |_| {}
    }

    const bytes = dirSizeBytes(allocator, io, zap_dir);
    var out: [160]u8 = undefined;
    const json_line = std.fmt.bufPrint(&out, "{{\"mtime_ns\":{d},\"ctime_ns\":{d},\"bytes\":{d}}}\n", .{ mtime_ns, ctime_ns, bytes }) catch return bytes;
    if (Dir.createFileAbsolute(io, stamp_path, .{})) |f_val| {
        var f = f_val;
        f.writeStreamingAll(io, json_line) catch {};
        f.close(io);
    } else |_| {}
    return bytes;
}

pub fn runStats(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    as_json: bool,
    deep: bool,
    pal: ui.Palette,
    stdout: *Io.Writer,
) !void {
    _ = environ_map;
    var alpm = try Alpm.init(allocator, .{ .repos = cfg.repos.items });
    defer alpm.deinit();
    var lstats = try alpm.collectStats(allocator, 10);
    defer lstats.deinit(allocator);

    var reg = try AppImage.Registry.load(allocator, io, cfg.data_dir);
    defer reg.deinit();
    var app_bytes: u64 = 0;
    for (reg.entries.items) |e| app_bytes +|= e.size_bytes;

    const zap_dir = try Dir.path.join(allocator, &.{ cfg.home, ".zap" });
    defer allocator.free(zap_dir);
    const cache_bytes = dirSizeBytes(allocator, io, cfg.cache_dir);
    const build_bytes = cachedBuildDirSize(allocator, io, cfg.cache_dir, zap_dir, deep);
    const orphans = lstats.orphans;

    var aur_count: u32 = 0;
    var aur_age: i64 = -1;
    if (AurHotIndex.peekAurIndexHeader(io, allocator, cfg.cache_dir)) |hdr| {
        aur_count = hdr.pkg_count;
        var stamp = AurIndex.loadStamp(io, allocator, cfg.cache_dir);
        defer stamp.deinit(allocator);
        if (stamp.checked_unix > 0) aur_age = AurIndex.nowUnix() - stamp.checked_unix;
    }

    var sync_count: u32 = 0;
    if (AlpmCache.openOrBuildAt(allocator, io, cfg.cache_dir, cfg.dbPath(), cfg.logFile(), cfg.repos.items)) |ac_val| {
        var ac = ac_val;
        defer ac.deinit();
        sync_count = ac.header.sync_count;
    } else |_| {}

    if (as_json) {
        try stdout.print(
            \\{{"installed":{d},"explicit":{d},"deps":{d},"foreign":{d},"orphans":{d},"appimages":{d},"installed_bytes":{d},"cache_bytes":{d},"build_cache_bytes":{d},"appimage_bytes":{d},"sync_catalog":{d},"aur_catalog":{d},"aur_age_secs":{d},"top_largest":[
        , .{
            lstats.total,
            lstats.explicit,
            lstats.deps,
            lstats.foreign,
            orphans,
            reg.entries.items.len,
            lstats.total_bytes,
            cache_bytes,
            build_bytes,
            app_bytes,
            sync_count,
            aur_count,
            aur_age,
        });
        for (lstats.top_largest, 0..) |p, i| {
            if (i > 0) try stdout.writeByte(',');
            try stdout.writeAll("{\"name\":");
            try std.json.Stringify.value(p.name, .{}, stdout);
            try stdout.writeAll(",\"version\":");
            try std.json.Stringify.value(p.version, .{}, stdout);
            try stdout.print(",\"bytes\":{d}}}", .{p.bytes});
        }
        try stdout.writeAll("]}\n");
        return;
    }

    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    var b4: [32]u8 = undefined;
    var age_buf: [32]u8 = undefined;
    var val_buf: [160]u8 = undefined;

    try ui.boxHeader(stdout, pal, "zap Package Dashboard", "Official Repos · AUR · AppImage Telemetry");

    try ui.section(stdout, pal, "Installed Packages");
    try ui.kv(stdout, pal, "Total Installed", std.fmt.bufPrint(&val_buf, "{d} ({d} explicit · {d} deps)", .{ lstats.total, lstats.explicit, lstats.deps }) catch "?");
    try ui.kv(stdout, pal, "Foreign (AUR)", std.fmt.bufPrint(&val_buf, "{d}", .{lstats.foreign}) catch "?");
    try ui.kv(stdout, pal, "Managed AppImages", std.fmt.bufPrint(&val_buf, "{d} ({s})", .{ reg.entries.items.len, ui.formatBytes(&b4, app_bytes) }) catch "?");
    try ui.kv(stdout, pal, "Orphaned Deps", std.fmt.bufPrint(&val_buf, "{d}{s}", .{ orphans, if (orphans > 0) "  (run `zap -Yc`)" else "" }) catch "?");
    try ui.kv(stdout, pal, "Installed Size", ui.formatBytes(&b1, lstats.total_bytes));

    try ui.section(stdout, pal, "Indexes & Disk Caches");
    try ui.kv(stdout, pal, "Sync Catalog", std.fmt.bufPrint(&val_buf, "{d} packages across {d} repos", .{ sync_count, cfg.repos.items.len }) catch "?");
    try ui.kv(stdout, pal, "AUR mmap Index", std.fmt.bufPrint(&val_buf, "{d} packages (refreshed {s})", .{ aur_count, ui.formatAge(&age_buf, aur_age) }) catch "?");
    try ui.kv(stdout, pal, "Index Cache", std.fmt.bufPrint(&val_buf, "{s}  ({s})", .{ ui.formatBytes(&b2, cache_bytes), cfg.cache_dir }) catch "?");
    try ui.kv(stdout, pal, "AUR Build Cache", std.fmt.bufPrint(&val_buf, "{s}  ({s})", .{ ui.formatBytes(&b3, build_bytes), zap_dir }) catch "?");

    try ui.section(stdout, pal, "Build Accelerators (Live)");
    const tmp_free = BuildOverlay.fsFreeMiB(allocator, "/tmp");
    const ram_free = BuildOverlay.memAvailableMiB(io, allocator);
    const tmp_ok = BuildOverlay.shouldUseTmpfs(cfg, "sample", tmp_free, ram_free);
    try ui.kv(stdout, pal, "PKGEXT Override", if (cfg.fast_pkg_ext) ".pkg.tar (uncompressed, fast)" else "system default");
    var root_buf: [64]u8 = undefined;
    const tmp_root = BuildOverlay.tmpfsBuildRoot(&root_buf);
    var act_buf: [128]u8 = undefined;
    const act_lbl = std.fmt.bufPrint(&act_buf, "ACTIVE ({s})", .{tmp_root}) catch "ACTIVE";
    try ui.kv(stdout, pal, "tmpfs Build Dir", std.fmt.bufPrint(&val_buf, "{s}  (/tmp free: {d} MiB · RAM avail: {d} MiB)", .{
        if (tmp_ok) act_lbl else "fallback (disk)",
        tmp_free orelse 0,
        ram_free orelse 0,
    }) catch "?");

    if (lstats.top_largest.len > 0) {
        try ui.section(stdout, pal, "Top 10 Largest Installed Packages");
        const max_b = @max(lstats.top_largest[0].bytes, 1);
        for (lstats.top_largest, 0..) |p, idx| {
            var sbuf: [32]u8 = undefined;
            const disp_name = if (p.name.len > 36) p.name[0..36] else p.name;
            const bar_len: usize = @intCast((@as(u128, p.bytes) * 14) / max_b);
            try stdout.print("  {s}{d: >2}{s} {s}{s:<36}{s} {s:>10}  {s}", .{
                pal.dim,                        idx + 1,   pal.reset,
                pal.bold,                       disp_name, pal.reset,
                ui.formatBytes(&sbuf, p.bytes), pal.mint,
            });
            for (0..bar_len) |_| try stdout.writeAll("█");
            try stdout.print("{s}\n", .{pal.reset});
        }
    }
    try stdout.writeByte('\n');
}

pub fn runDoctor(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    pal: ui.Palette,
    stdout: *Io.Writer,
) !void {
    try ui.boxHeader(stdout, pal, "zap Doctor", "System, Indexes, Build Tuning & AppImage Health Check");

    try ui.section(stdout, pal, "Core Stack & Repositories");
    var repo_buf: [256]u8 = undefined;
    const repo_joined = mem.join(allocator, ", ", cfg.repos.items) catch "";
    defer if (repo_joined.len > 0) allocator.free(repo_joined);
    try ui.statusRow(stdout, pal, if (cfg.repos.items.len > 0) .ok else .warn, "pacman.conf repos", std.fmt.bufPrint(&repo_buf, "{d} ({s})", .{ cfg.repos.items.len, repo_joined }) catch "?");

    if (AlpmCache.openOrBuildAt(allocator, io, cfg.cache_dir, cfg.dbPath(), cfg.logFile(), cfg.repos.items)) |ac_val| {
        var ac = ac_val;
        defer ac.deinit();
        var d: [96]u8 = undefined;
        try ui.statusRow(stdout, pal, .ok, "alpm.idx (mmap)", std.fmt.bufPrint(&d, "{d} sync · {d} local", .{ ac.header.sync_count, ac.header.local_count }) catch "");
    } else |_| {
        try ui.statusRow(stdout, pal, .warn, "alpm.idx (mmap)", "unavailable");
    }

    if (AurHotIndex.peekAurIndexHeader(io, allocator, cfg.cache_dir)) |hdr| {
        var stamp = AurIndex.loadStamp(io, allocator, cfg.cache_dir);
        defer stamp.deinit(allocator);
        var ab: [32]u8 = undefined;
        var d: [96]u8 = undefined;
        const age = if (stamp.checked_unix > 0) AurIndex.nowUnix() - stamp.checked_unix else -1;
        try ui.statusRow(stdout, pal, .ok, "aur.idx (mmap)", std.fmt.bufPrint(&d, "{d} pkgs · {s}", .{ hdr.pkg_count, ui.formatAge(&ab, age) }) catch "");
    } else {
        try ui.statusRow(stdout, pal, .warn, "aur.idx (mmap)", "missing (run `zap --refresh-index -Ss --aur yay`)");
    }

    if (timerActive(allocator, io, environ_map)) |st| {
        defer allocator.free(st);
        try ui.statusRow(stdout, pal, if (mem.eql(u8, st, "active")) .ok else .warn, "zap-index-sync.timer", st);
    } else {
        try ui.statusRow(stdout, pal, .opt, "zap-index-sync.timer", "inactive or systemd unavailable");
    }

    try ui.section(stdout, pal, "Privilege & UX Helpers");
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, cfg.sudoProgram())) .ok else .miss, cfg.sudoProgram(), "privilege elevation");
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, "git")) .ok else .miss, "git", "AUR legacy diff baseline & VCS");
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, "makepkg")) .ok else .miss, "makepkg", "AUR build engine");
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, "bat")) .ok else .opt, "bat", "syntax-highlighted -Gp PKGBUILD");
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, "fzf")) .ok else .opt, "fzf", "interactive `zap browse` TUI");

    try ui.section(stdout, pal, "Build Accelerators");
    const tf = BuildOverlay.fsFreeMiB(allocator, "/tmp") orelse 0;
    const ra = BuildOverlay.memAvailableMiB(io, allocator) orelse 0;
    const tmpfs_leftovers = BuildOverlay.countTmpfsEntries(io);
    var tb: [128]u8 = undefined;
    const tb_msg = if (tmpfs_leftovers > 0)
        std.fmt.bufPrint(&tb, "/tmp free {d} MiB · RAM avail {d} MiB · {d} leftover dir(s) (run zap -Sc)", .{ tf, ra, tmpfs_leftovers }) catch ""
    else
        std.fmt.bufPrint(&tb, "/tmp free {d} MiB · RAM avail {d} MiB · clean", .{ tf, ra }) catch "";
    var root_buf: [64]u8 = undefined;
    var lbl_buf: [96]u8 = undefined;
    const tmpfs_lbl = std.fmt.bufPrint(&lbl_buf, "tmpfs {s}", .{BuildOverlay.tmpfsBuildRoot(&root_buf)}) catch "tmpfs";
    try ui.statusRow(stdout, pal, if (BuildOverlay.shouldUseTmpfs(cfg, "sample", tf, ra)) (if (tmpfs_leftovers > 0) .warn else .ok) else .warn, tmpfs_lbl, tb_msg);
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, "ccache")) .ok else .opt, "ccache", if (cfg.use_ccache) "enabled" else "installed (opt-in via --ccache)");
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, "sccache")) .ok else .opt, "sccache", if (cfg.use_sccache) "enabled" else "installed (opt-in via --sccache)");
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, "mold")) .ok else .opt, "mold", if (cfg.use_mold) "enabled" else "installed (opt-in via --mold)");
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, "makechrootpkg")) .ok else .opt, "makechrootpkg", "clean chroot builds (--chroot; pkg: devtools)");
    if (Audit.cachedSummary(allocator, io, cfg)) |cve_n| {
        var abuf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&abuf, "{d} advisory match(es) (cached — run `zap audit`)", .{cve_n}) catch "";
        try ui.statusRow(stdout, pal, if (cve_n == 0) .ok else .warn, "Security Tracker", msg);
    } else {
        try ui.statusRow(stdout, pal, .opt, "Security Tracker", "not cached yet (run `zap audit`)");
    }

    try ui.section(stdout, pal, "AppImage Runtime");
    const path_env = environ_map.get("PATH") orelse "";
    const in_path = mem.indexOf(u8, path_env, cfg.bin_dir) != null;
    try ui.statusRow(stdout, pal, if (in_path) .ok else .warn, cfg.bin_dir, if (in_path) "in PATH" else "NOT in PATH");
    const fuse2 = if (Dir.accessAbsolute(io, "/usr/lib/libfuse.so.2", .{})) |_| true else |_| false;
    const fuse3 = (if (Dir.accessAbsolute(io, "/usr/lib/libfuse3.so.4", .{})) |_| true else |_| false) or
        (if (Dir.accessAbsolute(io, "/usr/lib/libfuse3.so.3", .{})) |_| true else |_| false) or
        (if (Dir.accessAbsolute(io, "/usr/lib/libfuse3.so", .{})) |_| true else |_| false);
    try ui.statusRow(stdout, pal, if (fuse2) .ok else .opt, "FUSE2", "legacy Type 2 AppImages");
    try ui.statusRow(stdout, pal, if (fuse3) .ok else .opt, "FUSE3", "modern AppImages");
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, "unsquashfs")) .ok else .opt, "unsquashfs", "zero-exec metadata extract (fallback: bwrap / --appimage-extract)");
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, "bwrap")) .ok else .opt, "bwrap", "sandboxed AppImage extraction fallback (no net, ro host)");
    try ui.statusRow(stdout, pal, if (Preflight.detectSnapshotTool(allocator, io, environ_map) != null) .ok else .opt, "btrfs snapshot", Preflight.detectSnapshotTool(allocator, io, environ_map) orelse "install snapper or timeshift for [CORE] rollback");
    try ui.statusRow(stdout, pal, if (hasInPath(allocator, io, environ_map, "zsync")) .ok else .opt, "zsync", "delta updates");
    const hot_path = Dir.path.join(allocator, &.{ cfg.cache_dir, AurHotIndex.index_filename }) catch "";
    defer if (hot_path.len > 0) allocator.free(hot_path);
    const has_hot = hot_path.len > 0 and (if (Dir.accessAbsolute(io, hot_path, .{})) |_| true else |_| false);
    try ui.statusRow(stdout, pal, if (has_hot) .ok else .opt, "aur-hot.idx (mmap)", if (has_hot) "compact low-RSS -Ss index ready" else "built lazily on next `zap -Ss`");

    var reg = AppImage.Registry.load(allocator, io, cfg.data_dir) catch return;
    defer reg.deinit();
    var broken: usize = 0;
    for (reg.entries.items) |e| {
        const fok = if (Dir.accessAbsolute(io, e.file_path, .{})) |_| true else |_| false;
        const lok = e.symlink_path.len == 0 or (if (Dir.accessAbsolute(io, e.symlink_path, .{})) |_| true else |_| false);
        if (!fok or !lok) broken += 1;
    }
    var mb: [64]u8 = undefined;
    try ui.statusRow(stdout, pal, if (broken == 0) .ok else .warn, "Managed AppImages", std.fmt.bufPrint(&mb, "{d} installed · {d} broken", .{ reg.entries.items.len, broken }) catch "");
    const sk = Skill.cachedHealth(allocator, io, cfg);
    var skb: [64]u8 = undefined;
    try ui.statusRow(stdout, pal, if (sk.broken == 0) .ok else .warn, "Managed Skills", std.fmt.bufPrint(&skb, "{d} installed · {d} broken", .{ sk.count, sk.broken }) catch "");
    try stdout.writeByte('\n');
}

pub fn runConfig(
    allocator: Allocator,
    cfg: *const Config,
    pal: ui.Palette,
    stdout: *Io.Writer,
) !void {
    try ui.boxHeader(stdout, pal, "zap Effective Configuration", "pacman.conf -> paru.conf -> ~/.config/zap/zap.conf");
    try ui.section(stdout, pal, "Paths");
    try ui.kv(stdout, pal, "Config Dir", cfg.config_dir);
    try ui.kv(stdout, pal, "Cache Dir", cfg.cache_dir);
    try ui.kv(stdout, pal, "Data Dir", cfg.data_dir);
    try ui.kv(stdout, pal, "AppImage Dir", cfg.appimage_dir);
    try ui.kv(stdout, pal, "Bin Dir", cfg.bin_dir);

    try ui.section(stdout, pal, "Options");
    const repos_str = try mem.join(allocator, ", ", cfg.repos.items);
    defer allocator.free(repos_str);
    try ui.kv(stdout, pal, "Sync Repos", repos_str);
    const ign_str = if (cfg.ignore_pkg.items.len > 0) try mem.join(allocator, ", ", cfg.ignore_pkg.items) else "";
    defer if (ign_str.len > 0) allocator.free(ign_str);
    try ui.kv(stdout, pal, "IgnorePkg", if (ign_str.len > 0) ign_str else "(none)");
    try ui.kv(stdout, pal, "SudoBin", cfg.sudoProgram());
    try ui.kv(stdout, pal, "SudoLoop", if (cfg.sudo_loop) "true (opt-in)" else "false");
    try ui.kv(stdout, pal, "FastPkgExt", if (cfg.fast_pkg_ext) "true (PKGEXT='.pkg.tar')" else "false");
    var buf: [64]u8 = undefined;
    try ui.kv(stdout, pal, "UseTmpfs", std.fmt.bufPrint(&buf, "{s} (min /tmp={d} MiB, RAM={d} MiB)", .{ if (cfg.use_tmpfs) "true" else "false", cfg.tmpfs_min_free_mib, cfg.ram_min_avail_mib }) catch "?");
    try ui.kv(stdout, pal, "UseCcache", if (cfg.use_ccache) "true" else "false");
    try ui.kv(stdout, pal, "UseSccache", if (cfg.use_sccache) "true" else "false");
    try ui.kv(stdout, pal, "UseMold", if (cfg.use_mold) "true" else "false");
    try ui.kv(stdout, pal, "Devel (-git/-vcs)", if (cfg.devel) "true" else "false");
    try ui.kv(stdout, pal, "AppImageUpgrade", if (cfg.appimage_upgrade) "true" else "false");
    try ui.kv(stdout, pal, "SkillPublicKey", if (cfg.skill_public_key != null) "configured (Ed25519 enforced)" else "(unset)");
    try ui.kv(stdout, pal, "RequireSkillSig", if (cfg.require_skill_sig) "true" else "false");
    try ui.kv(stdout, pal, "CacheTtlSeconds", std.fmt.bufPrint(&buf, "{d}s", .{cfg.cache_ttl_secs}) catch "?");
    try stdout.writeByte('\n');
}

pub fn runForeignStatus(
    allocator: Allocator,
    io: Io,
    cfg: *const Config,
    idx: *const AurIndex,
    as_json: bool,
    quiet: bool,
    pal: ui.Palette,
    stdout: *Io.Writer,
) !void {
    var alpm_cache = try AlpmCache.openOrBuildAt(allocator, io, cfg.cache_dir, cfg.dbPath(), cfg.logFile(), cfg.repos.items);
    defer alpm_cache.deinit();

    var aur_tracked: usize = 0;
    var local_only: usize = 0;
    var flagged_ood: usize = 0;
    var orphaned: usize = 0;
    var updates_avail: usize = 0;

    if (as_json) {
        try stdout.writeByte('[');
        var first = true;
        for (alpm_cache.local_records) |*rec| {
            const lv: AlpmCache.LocalView = .{ .cache = &alpm_cache, .rec = rec };
            if (!lv.isForeign()) continue;
            if (!first) try stdout.writeByte(',');
            first = false;
            if (idx.get(lv.name())) |view| {
                const is_newer = try Alpm.isNewerThan(allocator, view.version(), lv.version());
                try stdout.writeAll("{\"name\":");
                try std.json.Stringify.value(lv.name(), .{}, stdout);
                try stdout.writeAll(",\"installed\":");
                try std.json.Stringify.value(lv.version(), .{}, stdout);
                try stdout.writeAll(",\"source\":\"aur\",\"aur_version\":");
                try std.json.Stringify.value(view.version(), .{}, stdout);
                try stdout.print(",\"update\":{},\"out_of_date\":{},\"orphan\":{}}}", .{
                    is_newer,
                    view.rec.out_of_date > 0,
                    view.maintainer().len == 0,
                });
            } else {
                try stdout.writeAll("{\"name\":");
                try std.json.Stringify.value(lv.name(), .{}, stdout);
                try stdout.writeAll(",\"installed\":");
                try std.json.Stringify.value(lv.version(), .{}, stdout);
                try stdout.writeAll(",\"source\":\"local\"}");
            }
        }
        try stdout.writeAll("]\n");
        return;
    }

    if (!quiet) {
        try ui.boxHeader(stdout, pal, "Foreign Package Audit (-Qma)", "AUR-Tracked vs Local / Non-AUR Packages");
        try stdout.writeByte('\n');
    }

    for (alpm_cache.local_records) |*rec| {
        const lv: AlpmCache.LocalView = .{ .cache = &alpm_cache, .rec = rec };
        if (!lv.isForeign()) continue;
        if (idx.get(lv.name())) |view| {
            aur_tracked += 1;
            const is_newer = try Alpm.isNewerThan(allocator, view.version(), lv.version());
            const is_ood = view.rec.out_of_date > 0;
            const is_orp = view.maintainer().len == 0;
            if (is_newer) updates_avail += 1;
            if (is_ood) flagged_ood += 1;
            if (is_orp) orphaned += 1;
            if (quiet) {
                try stdout.print("{s}\n", .{lv.name()});
                continue;
            }
            try stdout.print("  {s}aur{s}   {s}{s:<36}{s} {s}", .{
                pal.blue,  pal.reset,
                pal.bold,  lv.name(),
                pal.reset, lv.version(),
            });
            if (is_newer) {
                try stdout.print(" {s}-> {s}{s}", .{ pal.green, view.version(), pal.reset });
            }
            if (is_ood) try stdout.print(" {s}[out-of-date]{s}", .{ pal.yellow, pal.reset });
            if (is_orp) try stdout.print(" {s}[orphan]{s}", .{ pal.red, pal.reset });
            try stdout.writeByte('\n');
        } else {
            local_only += 1;
            if (quiet) {
                try stdout.print("{s}\n", .{lv.name()});
                continue;
            }
            try stdout.print("  {s}local{s} {s}{s:<36}{s} {s} {s}[not in AUR]{s}\n", .{
                pal.magenta, pal.reset,
                pal.bold,    lv.name(),
                pal.reset,   lv.version(),
                pal.dim,     pal.reset,
            });
        }
    }

    if (!quiet) {
        var line_buf: [128]u8 = undefined;
        const summary = std.fmt.bufPrint(&line_buf, "AUR: {d} · Local-only: {d} · Updates: {d} · OOD: {d} · Orphan: {d}", .{
            aur_tracked, local_only, updates_avail, flagged_ood, orphaned,
        }) catch "";
        try stdout.print("\n  {s}{s}{s}\n", .{ pal.cyan, summary, pal.reset });
    }
}

pub fn runBuildLocal(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    args: *const Args,
    pal: ui.Palette,
    stderr: *Io.Writer,
) !u8 {
    if (c.geteuid() == 0) {
        try stderr.writeAll("zap: refusing to build PKGBUILD as root.\n");
        return 1;
    }
    const dir = if (args.pkgs.items.len > 0) args.pkgs.items[0] else ".";
    const pkgbuild_path = try Dir.path.join(allocator, &.{ dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    Dir.cwd().access(io, pkgbuild_path, .{}) catch {
        try stderr.print("zap: no PKGBUILD found in '{s}'\n", .{dir});
        return 1;
    };
    _ = Preflight.checkDiskSpace(allocator, dir, 512, pal, stderr);
    _ = PkgbuildGuard.printWarningsForFile(allocator, io, pkgbuild_path, pal, stderr);

    const base_name = Dir.path.basename(dir);
    const label = if (mem.eql(u8, base_name, ".") or base_name.len == 0) "local-pkg" else base_name;
    var overlay = BuildOverlay.writeOverlay(allocator, io, cfg, label) catch null;
    defer if (overlay) |*ov| ov.deinit(allocator);

    var sudo_loop = SudoLoop.start(io, environ_map, cfg.sudoProgram());
    if (cfg.sudo_loop) sudo_loop.begin();
    defer sudo_loop.stop();

    if (args.use_chroot) {
        if (!hasInPath(allocator, io, environ_map, "makechrootpkg")) {
            try stderr.writeAll("zap: --chroot requires `makechrootpkg` (`sudo pacman -S devtools`).\n");
            return 1;
        }
        const chroot_root = environ_map.get("CHROOT") orelse "/var/lib/archbuild/extra-x86_64";
        const chroot_marker = try Dir.path.join(allocator, &.{ chroot_root, "root" });
        defer allocator.free(chroot_marker);
        Dir.accessAbsolute(io, chroot_marker, .{}) catch {
            try stderr.print(
                "zap: chroot root not found at '{s}'. Create it with:\n  sudo mkdir -p '{s}' && sudo mkarchroot '{s}/root' base-devel\n",
                .{ chroot_marker, chroot_root, chroot_root },
            );
            return 1;
        };
        try stderr.print("{s}::{s} Building in clean chroot ({s}) via makechrootpkg...\n", .{ pal.blue, pal.reset, chroot_root });
        try stderr.flush();
        var c_child = try std.process.spawn(io, .{
            .argv = &.{ "makechrootpkg", "-c", "-r", chroot_root },
            .cwd = .{ .path = dir },
            .environ_map = environ_map,
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        });
        const c_term = try c_child.wait(io);
        return switch (c_term) {
            .exited => |code| code,
            else => 1,
        };
    }

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, "makepkg");
    if (overlay) |ov| {
        try argv.appendSlice(allocator, &.{ "--config", ov.conf_path });
        try stderr.print("{s}::{s} Building local PKGBUILD in {s} (PKGEXT={s}, tmpfs={s})\n", .{
            pal.blue,                                        pal.reset,                          dir,
            if (ov.used_fast_pkg) ".pkg.tar" else "default", if (ov.used_tmpfs) "on" else "off",
        });
        try stderr.flush();
    }
    try argv.append(allocator, "-si");
    if (args.noconfirm) try argv.append(allocator, "--noconfirm");
    if (args.needed) try argv.append(allocator, "--needed");

    var env = try environ_map.clone(allocator);
    defer env.deinit();
    if (overlay) |ov| {
        if (ov.build_dir) |bd| try env.put("BUILDDIR", bd);
    }
    if (cfg.use_sccache) try env.put("RUSTC_WRAPPER", "sccache");

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = dir },
        .environ_map = &env,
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

pub fn runOpenPkg(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    idx: *const AurIndex,
    raw_pkg: []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    const clean = if (mem.startsWith(u8, raw_pkg, "aur/")) raw_pkg["aur/".len..] else raw_pkg;
    const url = if (idx.get(clean)) |view| blk: {
        break :blk try std.fmt.allocPrint(allocator, "https://aur.archlinux.org/packages/{s}", .{view.name()});
    } else blk: {
        if (!BuildOverlay.isSafePkgbase(clean)) {
            try stderr.print("zap: invalid package name '{s}'\n", .{raw_pkg});
            return error.InvalidPackageName;
        }
        break :blk try std.fmt.allocPrint(allocator, "https://aur.archlinux.org/packages/{s}", .{clean});
    };
    defer allocator.free(url);
    try stdout.print("{s}\n", .{url});
    try stdout.flush();

    if (hasInPath(allocator, io, environ_map, "xdg-open") and c.isatty(std.posix.STDOUT_FILENO) != 0) {
        _ = std.process.spawn(io, .{
            .argv = &.{ "xdg-open", url },
            .environ_map = environ_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch {};
    }
    _ = cfg;
}

pub fn runDumpBrowse(
    allocator: Allocator,
    io: Io,
    cfg: *const Config,
    idx: *const AurIndex,
    args: *const Args,
    stdout: *Io.Writer,
) !void {
    const any_filter = args.filter_repo or args.filter_aur or args.filter_appimage;
    const show_repo = !any_filter or args.filter_repo;
    const show_aur = !any_filter or args.filter_aur;
    const show_app = !any_filter or args.filter_appimage;

    if (show_repo) {
        var ac = try AlpmCache.openOrBuildAt(allocator, io, cfg.cache_dir, cfg.dbPath(), cfg.logFile(), cfg.repos.items);
        defer ac.deinit();
        for (ac.sync_records) |*rec| {
            const v: AlpmCache.SyncView = .{ .cache = &ac, .rec = rec };
            const inst = if (v.installedVersion() != null) "[installed] " else "";
            try stdout.print("{s}/{s}\t{s}\t{s}{s}\n", .{ v.repo(), v.name(), v.version(), inst, v.description() });
        }
    }
    if (show_aur) {
        for (idx.records) |*rec| {
            const v: AurIndex.PackageView = .{ .index = idx, .rec = rec };
            const ood = if (v.rec.out_of_date > 0) "[OOD] " else "";
            try stdout.print("aur/{s}\t{s}\t{s}(+{d}) {s}\n", .{ v.name(), v.version(), ood, v.rec.num_votes, v.description() });
        }
    }
    if (show_app and AppImage.HubIndex.hasCache(io, allocator, cfg.cache_dir)) {
        if (AppImage.HubIndex.search(allocator, io, cfg.cache_dir, "", 0)) |hits| {
            defer {
                for (hits) |*h| h.deinit(allocator);
                allocator.free(hits);
            }
            for (hits) |h| {
                const spec = if (h.github_repo) |g|
                    try std.fmt.allocPrint(allocator, "gh:{s}", .{g})
                else
                    try std.fmt.allocPrint(allocator, "appimage:{s}", .{h.name});
                defer allocator.free(spec);
                try stdout.print("{s}\tappimage\t{s}\n", .{ spec, h.description });
            }
        } else |_| {}
    }
}

pub fn runBrowse(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    args: *const Args,
    stderr: *Io.Writer,
) ![]const []const u8 {
    if (!hasInPath(allocator, io, environ_map, "fzf")) {
        try stderr.writeAll("zap: `fzf` is required for `zap browse` (install: zap -S fzf)\n");
        return error.FzfMissing;
    }

    var exe_buf: [Dir.max_path_bytes]u8 = undefined;
    const len = try Dir.cwd().readLink(io, "/proc/self/exe", &exe_buf);
    const self_exe = exe_buf[0..len];

    const query_init = try mem.join(allocator, " ", args.pkgs.items);
    defer allocator.free(query_init);

    // Feed fzf directly from zap --dump-browse via a piped child process (zero shell interpolation!).
    var dump_argv: std.ArrayList([]const u8) = .empty;
    defer dump_argv.deinit(allocator);
    try dump_argv.appendSlice(allocator, &.{ self_exe, "--dump-browse" });
    if (args.filter_repo) try dump_argv.append(allocator, "--repo");
    if (args.filter_aur) try dump_argv.append(allocator, "--aur");
    if (args.filter_appimage) try dump_argv.append(allocator, "--appimage");

    const dump_res = try std.process.run(allocator, io, .{
        .argv = dump_argv.items,
        .environ_map = environ_map,
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(dump_res.stdout);
    defer allocator.free(dump_res.stderr);

    // Quote self_exe for fzf's /bin/sh preview command so spaces/metachars can never inject or break.
    var quoted_exe: std.ArrayList(u8) = .empty;
    defer quoted_exe.deinit(allocator);
    try quoted_exe.append(allocator, '\'');
    for (self_exe) |ch| {
        if (ch == '\'') {
            try quoted_exe.appendSlice(allocator, "'\\''");
        } else {
            try quoted_exe.append(allocator, ch);
        }
    }
    try quoted_exe.append(allocator, '\'');
    const preview_cmd = try std.fmt.allocPrint(allocator, "{s} -Si {{1}}", .{quoted_exe.items});
    defer allocator.free(preview_cmd);

    var fzf_argv: std.ArrayList([]const u8) = .empty;
    defer fzf_argv.deinit(allocator);
    try fzf_argv.appendSlice(allocator, &.{
        "fzf",
        "--multi",
        "--delimiter=\t",
        "--with-nth=1,2,3",
        "--height=90%",
        "--layout=reverse",
        "--border=rounded",
        "--prompt=zap ▸ ",
        "--header=Tab: multi-select · Enter: install · Esc: cancel",
        "--preview",
        preview_cmd,
        "--preview-window=right:48%:wrap",
    });
    if (query_init.len > 0) {
        try fzf_argv.appendSlice(allocator, &.{ "--query", query_init });
    }

    var child = try std.process.spawn(io, .{
        .argv = fzf_argv.items,
        .environ_map = environ_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    if (child.stdin) |*sin| {
        sin.writeStreamingAll(io, dump_res.stdout) catch {};
        sin.close(io);
        child.stdin = null;
    }
    var selected_raw: []u8 = &.{};
    if (child.stdout) |*sout| {
        var rbuf: [4096]u8 = undefined;
        var reader = sout.reader(io, &rbuf);
        selected_raw = reader.interface.allocRemaining(allocator, .limited(256 * 1024)) catch &.{};
        sout.close(io);
        child.stdout = null;
    }
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) {
        if (selected_raw.len > 0) allocator.free(selected_raw);
        return try allocator.alloc([]const u8, 0);
    }

    var picks: std.ArrayList([]const u8) = .empty;
    errdefer picks.deinit(allocator);
    var lines = mem.splitScalar(u8, selected_raw, '\n');
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) continue;
        const target = if (mem.indexOfScalar(u8, trimmed, '\t')) |tab| trimmed[0..tab] else trimmed;
        try picks.append(allocator, try allocator.dupe(u8, target));
    }
    if (selected_raw.len > 0) allocator.free(selected_raw);
    return try picks.toOwnedSlice(allocator);
}
