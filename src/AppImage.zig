//! All-in-one user-local AppImage package manager façade.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const Config = @import("Config.zig");
const http = @import("http.zig");
const color = @import("color.zig");

pub const Elf = @import("AppImage/Elf.zig");
pub const Registry = @import("AppImage/Registry.zig");
pub const HubIndex = @import("AppImage/HubIndex.zig");
pub const Desktop = @import("AppImage/Desktop.zig");

pub const GhRelease = struct {
    tag: []const u8,
    asset_name: []const u8,
    download_url: []const u8,
    etag: []const u8,

    pub fn deinit(self: *GhRelease, allocator: Allocator) void {
        allocator.free(self.tag);
        allocator.free(self.asset_name);
        allocator.free(self.download_url);
        allocator.free(self.etag);
        self.* = undefined;
    }
};

pub fn looksLikeAppImageTarget(target: []const u8) bool {
    return mem.startsWith(u8, target, "appimage:") or
        mem.startsWith(u8, target, "gh:") or
        (mem.startsWith(u8, target, "https://") and std.ascii.endsWithIgnoreCase(target, ".appimage")) or
        std.ascii.endsWithIgnoreCase(target, ".appimage");
}

fn isLocalPath(io: Io, path: []const u8) bool {
    if (Dir.accessAbsolute(io, path, .{})) |_| return true else |_| {}
    if (Dir.cwd().access(io, path, .{})) |_| return true else |_| {}
    return false;
}

pub fn sha256FileHex(allocator: Allocator, io: Io, path: []const u8) ![]u8 {
    var file = try Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositionalAll(io, &buf, offset);
        if (n == 0) break;
        hasher.update(buf[0..n]);
        offset += n;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return try allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

pub fn fetchLatestGithubRelease(
    allocator: Allocator,
    environ_map: *const std.process.Environ.Map,
    owner_repo: []const u8,
    if_none_match: ?[]const u8,
) !?GhRelease {
    const api_url = try std.fmt.allocPrint(allocator, "https://api.github.com/repos/{s}/releases/latest", .{owner_repo});
    defer allocator.free(api_url);

    const token_header: ?[]u8 = if (environ_map.get("GITHUB_TOKEN")) |tok|
        if (tok.len > 0) try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{tok}) else null
    else
        null;
    defer if (token_header) |h| allocator.free(h);

    var resp = try http.get(allocator, api_url, .{
        .if_none_match = if_none_match,
        .extra_header = token_header,
        .timeout_secs = 30,
        .max_bytes = 4 * 1024 * 1024,
    });
    defer resp.deinit(allocator);

    if (resp.meta.status == 304) return null;
    if (resp.meta.status == 404) return error.ReleaseNotFound;
    if (resp.meta.status < 200 or resp.meta.status >= 300) return error.HttpErrorStatus;

    const AssetJson = struct {
        name: []const u8,
        browser_download_url: []const u8,
    };
    const ReleaseJson = struct {
        tag_name: []const u8,
        assets: []AssetJson = &.{},
    };
    const parsed = try std.json.parseFromSlice(ReleaseJson, allocator, resp.body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    var best: ?AssetJson = null;
    for (parsed.value.assets) |asset| {
        if (!std.ascii.endsWithIgnoreCase(asset.name, ".appimage")) continue;
        const is_x86 = mem.indexOf(u8, asset.name, "x86_64") != null or
            mem.indexOf(u8, asset.name, "amd64") != null or
            mem.indexOf(u8, asset.name, "x64") != null;
        if (is_x86) {
            best = asset;
            break;
        }
        if (best == null) best = asset;
    }
    const chosen = best orelse return error.NoAppImageAsset;

    return .{
        .tag = try allocator.dupe(u8, parsed.value.tag_name),
        .asset_name = try allocator.dupe(u8, chosen.name),
        .download_url = try allocator.dupe(u8, chosen.browser_download_url),
        .etag = try allocator.dupe(u8, resp.meta.etag),
    };
}

pub fn install(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    raw_source: []const u8,
    stderr: *Io.Writer,
) !void {
    try Dir.cwd().createDirPath(io, cfg.appimage_dir);
    try Dir.cwd().createDirPath(io, cfg.cache_dir);

    var source = raw_source;
    if (mem.startsWith(u8, source, "appimage:")) source = source["appimage:".len..];

    var kind: Registry.SourceKind = .local;
    var source_ref: []u8 = undefined;
    var version: []u8 = undefined;
    var asset_name: []u8 = "";
    var etag: []u8 = "";
    var last_mod: []u8 = "";
    var tmp_file: ?[]u8 = null;
    defer if (tmp_file) |tf| {
        Dir.deleteFileAbsolute(io, tf) catch {};
        allocator.free(tf);
    };

    var source_path: []const u8 = "";
    var display_name: []u8 = undefined;

    if (mem.startsWith(u8, source, "gh:")) {
        kind = .github;
        const repo = source["gh:".len..];
        try stderr.print("{s}::{s} Checking latest GitHub release for {s}...\n", .{
            color.bold_foreground_blue,
            color.reset,
            repo,
        });
        try stderr.flush();
        var rel = (try fetchLatestGithubRelease(allocator, environ_map, repo, null)) orelse
            return error.ReleaseNotFound;
        defer rel.deinit(allocator);

        const dl_tmp = try std.fmt.allocPrint(allocator, "{s}/appimage-dl.tmp", .{cfg.cache_dir});
        tmp_file = dl_tmp;
        try stderr.print("{s}::{s} Downloading {s} ({s})...\n", .{
            color.bold_foreground_blue,
            color.reset,
            rel.asset_name,
            rel.tag,
        });
        try stderr.flush();
        var meta = try http.downloadFile(allocator, rel.download_url, dl_tmp, .{
            .timeout_secs = 300,
            .show_progress = true,
        });
        defer meta.deinit(allocator);
        if (meta.status < 200 or meta.status >= 300) return error.HttpErrorStatus;

        source_path = dl_tmp;
        source_ref = try allocator.dupe(u8, repo);
        version = try allocator.dupe(u8, rel.tag);
        asset_name = try allocator.dupe(u8, rel.asset_name);
        etag = try allocator.dupe(u8, rel.etag);
        display_name = try allocator.dupe(u8, repo[(mem.indexOfScalar(u8, repo, '/') orelse 0) + @as(usize, if (mem.indexOfScalar(u8, repo, '/') != null) 1 else 0) ..]);
    } else if (mem.startsWith(u8, source, "https://") or mem.startsWith(u8, source, "http://")) {
        kind = .url;
        const dl_tmp = try std.fmt.allocPrint(allocator, "{s}/appimage-dl.tmp", .{cfg.cache_dir});
        tmp_file = dl_tmp;
        try stderr.print("{s}::{s} Downloading {s}...\n", .{
            color.bold_foreground_blue,
            color.reset,
            source,
        });
        try stderr.flush();
        var meta = try http.downloadFile(allocator, source, dl_tmp, .{
            .timeout_secs = 300,
            .show_progress = true,
        });
        defer meta.deinit(allocator);
        if (meta.status < 200 or meta.status >= 300) return error.HttpErrorStatus;

        const base = if (mem.lastIndexOfScalar(u8, source, '/')) |idx| source[idx + 1 ..] else source;
        source_path = dl_tmp;
        source_ref = try allocator.dupe(u8, source);
        version = try allocator.dupe(u8, "url");
        etag = try allocator.dupe(u8, meta.etag);
        last_mod = try allocator.dupe(u8, meta.last_modified);
        display_name = try allocator.dupe(u8, base);
    } else if (isLocalPath(io, source)) {
        kind = .local;
        source_path = source;
        source_ref = try allocator.dupe(u8, source);
        version = try allocator.dupe(u8, "local");
        display_name = try allocator.dupe(u8, Dir.path.basename(source));
    } else {
        // Resolve by name from cached AppImageHub catalog.
        if (!HubIndex.hasCache(io, allocator, cfg.cache_dir)) {
            try stderr.writeAll(":: AppImageHub cache missing; run `zap app sync` first (or install via gh:owner/repo or URL).\n");
            try stderr.flush();
            return error.HubCacheMissing;
        }
        const hits = try HubIndex.search(allocator, io, cfg.cache_dir, source, 5);
        defer {
            for (hits) |*h| h.deinit(allocator);
            allocator.free(hits);
        }
        if (hits.len == 0) return error.AppImageNotFound;
        const chosen = hits[0];
        const repo = chosen.github_repo orelse return error.NoGithubSource;
        const gh_spec = try std.fmt.allocPrint(allocator, "gh:{s}", .{repo});
        defer allocator.free(gh_spec);
        return install(allocator, io, environ_map, cfg, gh_spec, stderr);
    }
    defer allocator.free(source_ref);
    defer allocator.free(version);
    defer if (asset_name.len > 0) allocator.free(asset_name);
    defer if (etag.len > 0) allocator.free(etag);
    defer if (last_mod.len > 0) allocator.free(last_mod);
    defer allocator.free(display_name);

    const id = try Registry.slugifyId(allocator, display_name);
    defer allocator.free(id);
    if (!Registry.isSafeId(id)) return error.InvalidAppImageId;

    const final_path = try std.fmt.allocPrint(allocator, "{s}/{s}.AppImage", .{ cfg.appimage_dir, id });
    defer allocator.free(final_path);

    // Copy/move atomically into ~/.local/share/zap/appimages/<id>.AppImage
    if (tmp_file != null) {
        try Dir.renameAbsolute(source_path, final_path, io);
        allocator.free(tmp_file.?);
        tmp_file = null;
    } else {
        const bytes = try Dir.cwd().readFileAlloc(io, source_path, allocator, .limited(1024 * 1024 * 1024));
        defer allocator.free(bytes);
        var f = try Dir.createFileAbsolute(io, final_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, bytes);
    }
    // Set executable bit (0755)
    var installed_file = try Dir.openFileAbsolute(io, final_path, .{});
    const stat = try installed_file.stat(io);
    try installed_file.setPermissions(io, .fromMode(0o755));
    installed_file.close(io);

    // Pure-Zig ELF64 inspection (zero execution!).
    var elf = try Elf.inspectFile(allocator, io, final_path);
    defer elf.deinit(allocator);

    const sha = try sha256FileHex(allocator, io, final_path);
    defer allocator.free(sha);

    var integ = try Desktop.integrate(
        allocator,
        io,
        environ_map,
        cfg,
        id,
        display_name,
        final_path,
        elf.squashfs_offset,
        true,
        stderr,
    );
    defer integ.deinit(allocator);

    var reg = try Registry.load(allocator, io, cfg.data_dir);
    defer reg.deinit();
    try reg.upsert(.{
        .id = try allocator.dupe(u8, id),
        .name = try allocator.dupe(u8, integ.desktop_name),
        .version = try allocator.dupe(u8, version),
        .source = kind,
        .source_ref = try allocator.dupe(u8, source_ref),
        .asset_name = if (asset_name.len > 0) try allocator.dupe(u8, asset_name) else "",
        .update_info = if (elf.upd_info_raw) |u| try allocator.dupe(u8, u) else "",
        .etag = if (etag.len > 0) try allocator.dupe(u8, etag) else "",
        .last_modified = if (last_mod.len > 0) try allocator.dupe(u8, last_mod) else "",
        .sha256 = try allocator.dupe(u8, sha),
        .file_path = try allocator.dupe(u8, final_path),
        .symlink_path = try allocator.dupe(u8, integ.symlink_path),
        .desktop_path = try allocator.dupe(u8, integ.desktop_path),
        .icon_path = if (integ.icon_path.len > 0) try allocator.dupe(u8, integ.icon_path) else "",
        .size_bytes = stat.size,
        .installed_at = blk: {
            var ts: std.c.timespec = undefined;
            _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
            break :blk @intCast(ts.sec);
        },
    });
    try reg.save(io, cfg.data_dir);

    try stderr.print("{s}::{s} Installed AppImage {s}{s}{s} ({s})\n   bin: {s}\n   desktop: {s}\n", .{
        color.bold_foreground_green,
        color.reset,
        color.bold,
        id,
        color.reset,
        version,
        integ.symlink_path,
        integ.desktop_path,
    });
    try stderr.flush();
}

pub fn list(allocator: Allocator, io: Io, cfg: *const Config, stdout: *Io.Writer) !void {
    const ui = @import("ui.zig");
    return listFormatted(allocator, io, cfg, false, false, ui.Palette.init(false), stdout);
}

pub fn listFormatted(
    allocator: Allocator,
    io: Io,
    cfg: *const Config,
    quiet: bool,
    as_json: bool,
    pal: @import("ui.zig").Palette,
    stdout: *Io.Writer,
) !void {
    const ui = @import("ui.zig");
    var reg = try Registry.load(allocator, io, cfg.data_dir);
    defer reg.deinit();
    if (as_json) {
        try std.json.Stringify.value(reg.entries.items, .{ .whitespace = .indent_2 }, stdout);
        try stdout.writeByte('\n');
        return;
    }
    if (reg.entries.items.len == 0) {
        if (!quiet) try stdout.writeAll("No zap-managed AppImages installed.\n");
        return;
    }
    if (quiet) {
        for (reg.entries.items) |e| {
            try stdout.print("{s}\n", .{e.id});
        }
        return;
    }

    var total_bytes: u64 = 0;
    try stdout.print("  {s}{s:<22} {s:<14} {s:<9} {s:<10} {s}{s}\n", .{
        pal.bold, "ID", "VERSION", "SOURCE", "SIZE", "UPD-INFO", pal.reset,
    });
    try stdout.print("  {s}──────────────────────────────────────────────────────────────────{s}\n", .{ pal.dim, pal.reset });
    for (reg.entries.items) |e| {
        total_bytes +|= e.size_bytes;
        var sz_buf: [32]u8 = undefined;
        const sz_str = ui.formatBytes(&sz_buf, e.size_bytes);
        const upd_tag = if (e.update_info.len > 0) "embedded" else if (e.source == .github or e.source == .hub) "github" else if (e.source == .url) "http" else "local";
        try stdout.print("  {s}{s:<22}{s} {s}{s:<14}{s} {s:<9} {s:<10} {s}\n", .{
            pal.magenta,        e.id,      pal.reset,
            pal.green,          e.version, pal.reset,
            @tagName(e.source), sz_str,    upd_tag,
        });
    }
    var tot_buf: [32]u8 = undefined;
    try stdout.print("  {s}Total:{s} {d} AppImage(s) · {s}\n", .{
        pal.bold,
        pal.reset,
        reg.entries.items.len,
        ui.formatBytes(&tot_buf, total_bytes),
    });
}

pub fn run(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    id: []const u8,
    extra_args: []const []const u8,
) !u8 {
    var reg = try Registry.load(allocator, io, cfg.data_dir);
    defer reg.deinit();
    const e = reg.find(id) orelse return error.AppImageNotFound;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, e.file_path);
    try argv.appendSlice(allocator, extra_args);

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

pub fn info(allocator: Allocator, io: Io, cfg: *const Config, id: []const u8, stdout: *Io.Writer) !void {
    var reg = try Registry.load(allocator, io, cfg.data_dir);
    defer reg.deinit();
    const e = reg.find(id) orelse return error.AppImageNotFound;
    try stdout.print(
        \\Repository      : appimage
        \\Name            : {s} ({s})
        \\Version         : {s}
        \\Source          : {t} ({s})
        \\File            : {s}
        \\Binary          : {s}
        \\Desktop         : {s}
        \\Update Info     : {s}
        \\SHA-256         : {s}
        \\
    , .{
        e.id,
        e.name,
        e.version,
        e.source,
        e.source_ref,
        e.file_path,
        e.symlink_path,
        e.desktop_path,
        if (e.update_info.len > 0) e.update_info else "(none)",
        e.sha256,
    });
}

pub fn remove(allocator: Allocator, io: Io, cfg: *const Config, id: []const u8, stderr: *Io.Writer) !void {
    var reg = try Registry.load(allocator, io, cfg.data_dir);
    defer reg.deinit();
    var removed = reg.remove(id) orelse return error.AppImageNotFound;
    defer removed.deinit(allocator);
    Desktop.removeFiles(io, removed.file_path, removed.symlink_path, removed.desktop_path, removed.icon_path);
    try reg.save(io, cfg.data_dir);
    try stderr.print("{s}::{s} Removed AppImage {s}\n", .{ color.bold_foreground_green, color.reset, id });
    try stderr.flush();
}

pub fn updateAll(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    only_id: ?[]const u8,
    stderr: *Io.Writer,
) !void {
    var reg = try Registry.load(allocator, io, cfg.data_dir);
    defer reg.deinit();
    if (reg.entries.items.len == 0) {
        if (only_id != null) return error.AppImageNotFound;
        return;
    }

    var updated: usize = 0;
    for (reg.entries.items) |*e| {
        if (only_id) |target| {
            if (!mem.eql(u8, e.id, target)) continue;
        }
        // Check GitHub Releases (either explicit source=github or embedded gh-releases-zsync).
        var gh_repo: ?[]u8 = null;
        defer if (gh_repo) |g| allocator.free(g);
        if (e.source == .github or e.source == .hub) {
            gh_repo = try allocator.dupe(u8, e.source_ref);
        } else if (e.update_info.len > 0) {
            if (Elf.parseUpdInfoString(e.update_info)) |ui| {
                if (ui == .gh_releases_zsync) {
                    gh_repo = try std.fmt.allocPrint(allocator, "{s}/{s}", .{
                        ui.gh_releases_zsync.owner,
                        ui.gh_releases_zsync.repo,
                    });
                }
            }
        }
        if (gh_repo) |repo| {
            const rel_opt = fetchLatestGithubRelease(
                allocator,
                environ_map,
                repo,
                if (e.etag.len > 0) e.etag else null,
            ) catch |err| {
                try stderr.print("warning: AppImage {s} update check failed ({t})\n", .{ e.id, err });
                continue;
            };
            if (rel_opt) |rel_val| {
                var rel = rel_val;
                defer rel.deinit(allocator);
                if (!mem.eql(u8, rel.tag, e.version)) {
                    try stderr.print("{s}::{s} Updating AppImage {s}: {s} -> {s}\n", .{
                        color.bold_foreground_blue,
                        color.reset,
                        e.id,
                        e.version,
                        rel.tag,
                    });
                    try stderr.flush();
                    const gh_spec = try std.fmt.allocPrint(allocator, "gh:{s}", .{repo});
                    defer allocator.free(gh_spec);
                    try install(allocator, io, environ_map, cfg, gh_spec, stderr);
                    updated += 1;
                }
            }
            continue;
        }

        if (e.source == .url) {
            var head_meta = http.head(allocator, e.source_ref, .{
                .if_none_match = if (e.etag.len > 0) e.etag else null,
                .if_modified_since = if (e.last_modified.len > 0) e.last_modified else null,
                .timeout_secs = 20,
            }) catch continue;
            defer head_meta.deinit(allocator);
            if (head_meta.status == 200 and
                ((e.etag.len > 0 and head_meta.etag.len > 0 and !mem.eql(u8, e.etag, head_meta.etag)) or
                    (e.last_modified.len > 0 and head_meta.last_modified.len > 0 and !mem.eql(u8, e.last_modified, head_meta.last_modified))))
            {
                try stderr.print("{s}::{s} Updating AppImage {s} from URL...\n", .{
                    color.bold_foreground_blue,
                    color.reset,
                    e.id,
                });
                try install(allocator, io, environ_map, cfg, e.source_ref, stderr);
                updated += 1;
            }
        }
    }
    if (updated == 0) {
        try stderr.writeAll(":: AppImages are up to date.\n");
    }
    try stderr.flush();
}

pub fn doctor(allocator: Allocator, io: Io, environ_map: *const std.process.Environ.Map, cfg: *const Config, stdout: *Io.Writer) !void {
    const path_env = environ_map.get("PATH") orelse "";
    const in_path = mem.indexOf(u8, path_env, cfg.bin_dir) != null;
    try stdout.print("bin dir      : {s} ({s})\n", .{
        cfg.bin_dir,
        if (in_path) "in PATH" else "NOT in PATH — add to shell profile",
    });
    try stdout.print("appimage dir : {s}\n", .{cfg.appimage_dir});
    try stdout.print("hub cache    : {s}\n", .{
        if (HubIndex.hasCache(io, allocator, cfg.cache_dir)) "present" else "missing (run `zap app sync`)",
    });

    const fuse2 = if (Dir.accessAbsolute(io, "/usr/lib/libfuse.so.2", .{})) |_| true else |_| false;
    const fuse3 = (if (Dir.accessAbsolute(io, "/usr/lib/libfuse3.so.4", .{})) |_| true else |_| false) or
        (if (Dir.accessAbsolute(io, "/usr/lib/libfuse3.so.3", .{})) |_| true else |_| false) or
        (if (Dir.accessAbsolute(io, "/usr/lib/libfuse3.so", .{})) |_| true else |_| false);
    try stdout.print("FUSE2 / FUSE3: {s} / {s}\n", .{
        if (fuse2) "ok" else "missing",
        if (fuse3) "ok" else "missing",
    });
    var unsquashfs_ok = false;
    var it = mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const cand = Dir.path.join(allocator, &.{ dir, "unsquashfs" }) catch continue;
        defer allocator.free(cand);
        if (Dir.accessAbsolute(io, cand, .{})) |_| {
            unsquashfs_ok = true;
            break;
        } else |_| {}
    }
    try stdout.print("unsquashfs   : {s}\n", .{
        if (unsquashfs_ok) "ok (zero-exec metadata extract)" else "missing (fallback: --appimage-extract)",
    });

    // Audit managed AppImages for missing files or broken symlinks.
    var reg = Registry.load(allocator, io, cfg.data_dir) catch return;
    defer reg.deinit();
    var broken: usize = 0;
    for (reg.entries.items) |e| {
        const file_ok = if (Dir.accessAbsolute(io, e.file_path, .{})) |_| true else |_| false;
        const link_ok = e.symlink_path.len == 0 or (if (Dir.accessAbsolute(io, e.symlink_path, .{})) |_| true else |_| false);
        if (!file_ok or !link_ok) broken += 1;
    }
    try stdout.print("managed apps : {d} ({d} broken)\n", .{ reg.entries.items.len, broken });
}
