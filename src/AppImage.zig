//! All-in-one user-local AppImage package manager façade.

const std = @import("std");
const builtin = @import("builtin");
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
    zsync_url: ?[]const u8 = null,
    sha256_url: ?[]const u8 = null,

    pub fn deinit(self: *GhRelease, allocator: Allocator) void {
        allocator.free(self.tag);
        allocator.free(self.asset_name);
        allocator.free(self.download_url);
        allocator.free(self.etag);
        if (self.zsync_url) |u| allocator.free(u);
        if (self.sha256_url) |u| allocator.free(u);
        self.* = undefined;
    }
};

pub const PendingUpdate = struct {
    id: []const u8,
    old_version: []const u8,
    new_version: []const u8,

    pub fn deinit(self: *PendingUpdate, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.old_version);
        allocator.free(self.new_version);
        self.* = undefined;
    }
};

fn isHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |ch| {
        if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}

/// Extract expected 64-hex SHA-256 digest for `asset_name` from a `.sha256` or `SHA256SUMS` file.
pub fn extractExpectedSha256(body: []const u8, asset_name: []const u8) ?[64]u8 {
    var lines = mem.splitScalar(u8, body, '\n');
    var first_solo: ?[64]u8 = null;
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        if (line.len < 64) continue;
        var it = mem.tokenizeAny(u8, line, " \t*");
        const tok1 = it.next() orelse continue;
        if (!isHex64(tok1)) continue;
        var hex: [64]u8 = undefined;
        for (tok1, 0..) |ch, idx| hex[idx] = std.ascii.toLower(ch);
        if (it.next()) |fname| {
            const base = if (mem.lastIndexOfScalar(u8, fname, '/')) |s| fname[s + 1 ..] else fname;
            if (std.ascii.eqlIgnoreCase(base, asset_name)) return hex;
        } else if (first_solo == null) {
            first_solo = hex;
        }
    }
    return first_solo;
}

fn tryZsyncDelta(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    zsync_url: []const u8,
    existing_path: []const u8,
    out_path: []const u8,
    stderr: *Io.Writer,
) bool {
    const path_env = environ_map.get("PATH") orelse return false;
    var has_zsync = false;
    var it = mem.splitScalar(u8, path_env, ':');
    while (it.next()) |d| {
        if (d.len == 0) continue;
        const cand = Dir.path.join(allocator, &.{ d, "zsync" }) catch continue;
        defer allocator.free(cand);
        if (Dir.accessAbsolute(io, cand, .{})) |_| {
            has_zsync = true;
            break;
        } else |_| {}
    }
    if (!has_zsync) return false;

    if (!mem.startsWith(u8, zsync_url, "https://")) return false;
    stderr.print("{s}::{s} Attempting zsync delta update...\n", .{ color.bold_foreground_blue, color.reset }) catch {};
    stderr.flush() catch {};
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "zsync", "-i", existing_path, "-o", out_path, zsync_url },
        .environ_map = environ_map,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch return false;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    return res.term == .exited and res.term.exited == 0;
}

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

pub fn uniqueTmpPath(allocator: Allocator, dir: []const u8, prefix: []const u8) ![]u8 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    const pid = std.c.getpid();
    return try std.fmt.allocPrint(allocator, "{s}/{s}-{d}-{d}.tmp", .{ dir, prefix, pid, ts.nsec });
}

/// Chunked streaming file copy (avoids loading multi-hundred-MB AppImages into RAM).
pub fn copyFileStreaming(io: Io, src_path: []const u8, dst_path: []const u8) !void {
    var src = if (Dir.path.isAbsolute(src_path))
        try Dir.openFileAbsolute(io, src_path, .{})
    else
        try Dir.cwd().openFile(io, src_path, .{});
    defer src.close(io);

    var dst = try Dir.createFileAbsolute(io, dst_path, .{});
    defer dst.close(io);

    var buf: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try src.readPositionalAll(io, &buf, offset);
        if (n == 0) break;
        try dst.writeStreamingAll(io, buf[0..n]);
        offset += n;
    }
}

fn containsAnyAsciiLower(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (needle.len > haystack.len) continue;
        var i: usize = 0;
        const end = haystack.len - needle.len + 1;
        outer: while (i < end) : (i += 1) {
            for (needle, 0..) |ch, j| {
                if (std.ascii.toLower(haystack[i + j]) != ch) continue :outer;
            }
            return true;
        }
    }
    return false;
}

pub fn assetArchScore(asset_name: []const u8) i8 {
    const x86_tags = [_][]const u8{ "x86_64", "amd64", "x64", "x86-64" };
    const arm64_tags = [_][]const u8{ "aarch64", "arm64" };
    const other_tags = [_][]const u8{ "armv7", "armhf", "i686", "i386", "riscv64", "ppc64" };
    const is_x86 = containsAnyAsciiLower(asset_name, &x86_tags);
    const is_arm64 = containsAnyAsciiLower(asset_name, &arm64_tags);
    const is_other = containsAnyAsciiLower(asset_name, &other_tags);

    return switch (builtin.cpu.arch) {
        .x86_64 => if (is_x86) 2 else if (is_arm64 or is_other) -1 else 1,
        .aarch64 => if (is_arm64) 2 else if (is_x86 or is_other) -1 else 1,
        else => 1,
    };
}

pub const InstallOptions = struct {
    allow_http: bool = false,
    allow_unsandboxed_extract: bool = false,
};

pub fn fetchLatestGithubRelease(
    allocator: Allocator,
    environ_map: *const std.process.Environ.Map,
    owner_repo: []const u8,
    if_none_match: ?[]const u8,
) !?GhRelease {
    if (!HubIndex.isValidGithubRepo(owner_repo)) return error.InvalidGithubRepo;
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
    if (resp.meta.status == 403 or resp.meta.status == 429) return error.RateLimited;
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
    var best_score: i8 = -1;
    for (parsed.value.assets) |asset| {
        if (!std.ascii.endsWithIgnoreCase(asset.name, ".appimage")) continue;
        const score = assetArchScore(asset.name);
        if (score < 0) continue;
        if (score > best_score) {
            best = asset;
            best_score = score;
            if (score == 2) break;
        }
    }
    const chosen = best orelse return error.NoAppImageAsset;

    // Discover optional .zsync delta and SHA-256 checksum assets in the same release.
    var zsync_url: ?[]const u8 = null;
    var sha256_url: ?[]const u8 = null;
    for (parsed.value.assets) |asset| {
        if (zsync_url == null and std.ascii.endsWithIgnoreCase(asset.name, ".zsync")) {
            if (std.ascii.startsWithIgnoreCase(asset.name, chosen.name) or assetArchScore(asset.name) >= 2) {
                zsync_url = try allocator.dupe(u8, asset.browser_download_url);
            }
        }
        if (sha256_url == null) {
            const is_direct = std.ascii.endsWithIgnoreCase(asset.name, ".sha256") and
                std.ascii.startsWithIgnoreCase(asset.name, chosen.name);
            const is_sums = std.ascii.eqlIgnoreCase(asset.name, "SHA256SUMS") or
                std.ascii.eqlIgnoreCase(asset.name, "SHA256SUMS.txt") or
                std.ascii.eqlIgnoreCase(asset.name, "sha256sums.txt") or
                std.ascii.eqlIgnoreCase(asset.name, "checksums.txt");
            if (is_direct or is_sums) {
                sha256_url = try allocator.dupe(u8, asset.browser_download_url);
            }
        }
    }

    return .{
        .tag = try allocator.dupe(u8, parsed.value.tag_name),
        .asset_name = try allocator.dupe(u8, chosen.name),
        .download_url = try allocator.dupe(u8, chosen.browser_download_url),
        .etag = try allocator.dupe(u8, resp.meta.etag),
        .zsync_url = zsync_url,
        .sha256_url = sha256_url,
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
    return installWithOptions(allocator, io, environ_map, cfg, raw_source, .{}, stderr);
}

pub fn installWithOptions(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
    raw_source: []const u8,
    opts: InstallOptions,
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
    var expected_sha256: ?[64]u8 = null;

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

        if (rel.sha256_url) |sum_url| {
            if (!opts.allow_http and !mem.startsWith(u8, sum_url, "https://")) {
                return error.InsecureUrl;
            }
            var sr = http.get(allocator, sum_url, .{
                .timeout_secs = 20,
                .max_bytes = 256 * 1024,
                .allow_http = opts.allow_http,
            }) catch return error.ChecksumFetchFailed;
            defer sr.deinit(allocator);
            if (sr.meta.status < 200 or sr.meta.status >= 300) return error.ChecksumFetchFailed;
            expected_sha256 = extractExpectedSha256(sr.body, rel.asset_name) orelse return error.ChecksumMissing;
        }

        if (!opts.allow_http and !mem.startsWith(u8, rel.download_url, "https://")) {
            return error.InsecureUrl;
        }

        const dl_tmp = try uniqueTmpPath(allocator, cfg.cache_dir, "appimage-dl");
        tmp_file = dl_tmp;

        const repo_tail = repo[(mem.indexOfScalar(u8, repo, '/') orelse 0) + @as(usize, if (mem.indexOfScalar(u8, repo, '/') != null) 1 else 0) ..];
        const maybe_id = try Registry.slugifyId(allocator, repo_tail);
        defer allocator.free(maybe_id);
        const existing_bin = try std.fmt.allocPrint(allocator, "{s}/{s}.AppImage", .{ cfg.appimage_dir, maybe_id });
        defer allocator.free(existing_bin);
        const has_existing = if (Dir.accessAbsolute(io, existing_bin, .{})) |_| true else |_| false;

        var used_delta = false;
        if (has_existing) {
            if (rel.zsync_url) |zu| {
                used_delta = tryZsyncDelta(allocator, io, environ_map, zu, existing_bin, dl_tmp, stderr);
            }
        }
        if (!used_delta) {
            try stderr.print("{s}::{s} Downloading {s} ({s})...\n", .{
                color.bold_foreground_blue,
                color.reset,
                rel.asset_name,
                rel.tag,
            });
            try stderr.flush();
            var meta = try http.downloadFile(allocator, rel.download_url, dl_tmp, .{
                .timeout_secs = 300,
                .max_bytes = 2 * 1024 * 1024 * 1024,
                .show_progress = true,
                .allow_http = opts.allow_http,
            });
            defer meta.deinit(allocator);
            if (meta.status < 200 or meta.status >= 300) return error.HttpErrorStatus;
        }

        source_path = dl_tmp;
        source_ref = try allocator.dupe(u8, repo);
        version = try allocator.dupe(u8, rel.tag);
        asset_name = try allocator.dupe(u8, rel.asset_name);
        etag = try allocator.dupe(u8, rel.etag);
        display_name = try allocator.dupe(u8, repo_tail);
    } else if (mem.startsWith(u8, source, "https://") or mem.startsWith(u8, source, "http://")) {
        if (!opts.allow_http and mem.startsWith(u8, source, "http://")) {
            try stderr.writeAll("error: refusing plain HTTP AppImage URL (use https:// or pass --allow-insecure-http).\n");
            try stderr.flush();
            return error.InsecureUrl;
        }
        kind = .url;
        const dl_tmp = try uniqueTmpPath(allocator, cfg.cache_dir, "appimage-dl");
        tmp_file = dl_tmp;
        try stderr.print("{s}::{s} Downloading {s}...\n", .{
            color.bold_foreground_blue,
            color.reset,
            source,
        });
        try stderr.flush();
        var meta = try http.downloadFile(allocator, source, dl_tmp, .{
            .timeout_secs = 300,
            .max_bytes = 2 * 1024 * 1024 * 1024,
            .show_progress = true,
            .allow_http = opts.allow_http,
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
        return installWithOptions(allocator, io, environ_map, cfg, gh_spec, opts, stderr);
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
    const bak_path = try std.fmt.allocPrint(allocator, "{s}/{s}.AppImage.bak", .{ cfg.appimage_dir, id });
    defer allocator.free(bak_path);

    // Verify upstream SHA-256 BEFORE overwriting any existing installed binary.
    if (expected_sha256) |exp| {
        const dl_sha = try sha256FileHex(allocator, io, source_path);
        defer allocator.free(dl_sha);
        if (!mem.eql(u8, dl_sha, &exp)) {
            try stderr.print("error: SHA-256 mismatch for {s}! expected {s}, got {s}\n", .{ id, &exp, dl_sha });
            try stderr.flush();
            return error.ChecksumMismatch;
        }
        try stderr.print("{s}::{s} Verified SHA-256 checksum for {s}\n", .{ color.bold_foreground_green, color.reset, id });
        try stderr.flush();
    }

    // Stage inside appimage_dir (handles cross-device EXDEV and avoids clobbering final_path on error).
    const stage_path = try uniqueTmpPath(allocator, cfg.appimage_dir, id);
    defer {
        Dir.deleteFileAbsolute(io, stage_path) catch {};
        allocator.free(stage_path);
    }
    if (tmp_file != null) {
        Dir.renameAbsolute(source_path, stage_path, io) catch {
            try copyFileStreaming(io, source_path, stage_path);
            Dir.deleteFileAbsolute(io, source_path) catch {};
        };
        allocator.free(tmp_file.?);
        tmp_file = null;
    } else {
        try copyFileStreaming(io, source_path, stage_path);
    }

    // Set executable bit (0755) & inspect/hash BEFORE touching the currently installed binary.
    var staged_file = try Dir.openFileAbsolute(io, stage_path, .{});
    const stat = try staged_file.stat(io);
    try staged_file.setPermissions(io, .fromMode(0o755));
    staged_file.close(io);

    // Pure-Zig ELF64 inspection (zero execution!).
    var elf = try Elf.inspectFile(allocator, io, stage_path);
    defer elf.deinit(allocator);

    const sha = try sha256FileHex(allocator, io, stage_path);
    defer allocator.free(sha);

    // Preserve previous version as <id>.AppImage.bak only AFTER the new binary is staged & validated.
    var prev_reg = try Registry.load(allocator, io, cfg.data_dir);
    defer prev_reg.deinit();
    var saved_prev_ver: []const u8 = "";
    var saved_prev_sha: []const u8 = "";
    var saved_prev_size: u64 = 0;
    var saved_bak_path: []const u8 = "";
    defer {
        if (saved_prev_ver.len > 0) allocator.free(saved_prev_ver);
        if (saved_prev_sha.len > 0) allocator.free(saved_prev_sha);
        if (saved_bak_path.len > 0) allocator.free(saved_bak_path);
    }

    var rotated_old = false;
    var promoted_new = false;
    errdefer {
        if (promoted_new) {
            if (rotated_old) {
                Dir.renameAbsolute(bak_path, final_path, io) catch {};
            } else {
                Dir.deleteFileAbsolute(io, final_path) catch {};
            }
        }
    }
    if (prev_reg.find(id)) |old_entry| {
        if (!mem.eql(u8, old_entry.source_ref, source_ref) or old_entry.source != kind) {
            try stderr.print("error: AppImage ID `{s}` is already used by {s}; refusing to overwrite.\n", .{ id, old_entry.source_ref });
            try stderr.flush();
            return error.AppIdConflict;
        }
        const old_exists = if (Dir.accessAbsolute(io, final_path, .{})) |_| true else |_| false;
        if (old_exists) {
            if (Dir.renameAbsolute(final_path, bak_path, io)) |_| {
                rotated_old = true;
                saved_prev_ver = try allocator.dupe(u8, old_entry.version);
                saved_prev_sha = if (old_entry.sha256.len > 0) try allocator.dupe(u8, old_entry.sha256) else "";
                saved_prev_size = old_entry.size_bytes;
                saved_bak_path = try allocator.dupe(u8, bak_path);
            } else |_| {}
        } else if (old_entry.backup_path.len > 0) {
            saved_prev_ver = if (old_entry.prev_version.len > 0) try allocator.dupe(u8, old_entry.prev_version) else "";
            saved_prev_sha = if (old_entry.prev_sha256.len > 0) try allocator.dupe(u8, old_entry.prev_sha256) else "";
            saved_prev_size = old_entry.prev_size_bytes;
            saved_bak_path = try allocator.dupe(u8, old_entry.backup_path);
        }
    }

    Dir.renameAbsolute(stage_path, final_path, io) catch |err| {
        if (rotated_old) Dir.renameAbsolute(bak_path, final_path, io) catch {};
        return err;
    };
    promoted_new = true;

    var integ = try Desktop.integrate(
        allocator,
        io,
        environ_map,
        cfg,
        id,
        display_name,
        final_path,
        elf.squashfs_offset,
        opts.allow_unsandboxed_extract,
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
        .prev_version = if (saved_prev_ver.len > 0) try allocator.dupe(u8, saved_prev_ver) else "",
        .prev_sha256 = if (saved_prev_sha.len > 0) try allocator.dupe(u8, saved_prev_sha) else "",
        .prev_size_bytes = saved_prev_size,
        .backup_path = if (saved_bak_path.len > 0) try allocator.dupe(u8, saved_bak_path) else "",
    });
    try reg.save(io, cfg.data_dir);
    promoted_new = false;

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
        \\Previous Backup : {s}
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
        if (e.backup_path.len > 0) e.prev_version else "(none)",
    });
}

pub fn rollback(allocator: Allocator, io: Io, cfg: *const Config, id: []const u8, stderr: *Io.Writer) !void {
    var reg = try Registry.load(allocator, io, cfg.data_dir);
    defer reg.deinit();
    const idx = reg.findIndex(id) orelse return error.AppImageNotFound;
    var e = &reg.entries.items[idx];
    if (e.backup_path.len == 0) return error.NoBackupAvailable;
    if (Dir.accessAbsolute(io, e.backup_path, .{})) |_| {} else |_| return error.NoBackupAvailable;

    const swap_tmp = try uniqueTmpPath(allocator, cfg.appimage_dir, id);
    defer {
        Dir.deleteFileAbsolute(io, swap_tmp) catch {};
        allocator.free(swap_tmp);
    }
    try Dir.renameAbsolute(e.file_path, swap_tmp, io);
    Dir.renameAbsolute(e.backup_path, e.file_path, io) catch |err| {
        Dir.renameAbsolute(swap_tmp, e.file_path, io) catch {};
        return err;
    };
    try Dir.renameAbsolute(swap_tmp, e.backup_path, io);

    const old_ver = e.version;
    e.version = e.prev_version;
    e.prev_version = old_ver;

    const old_sha = e.sha256;
    e.sha256 = e.prev_sha256;
    e.prev_sha256 = old_sha;

    const old_sz = e.size_bytes;
    e.size_bytes = e.prev_size_bytes;
    e.prev_size_bytes = old_sz;

    try reg.save(io, cfg.data_dir);
    try stderr.print("{s}::{s} Rolled back AppImage {s}: {s} -> {s}\n", .{
        color.bold_foreground_green, color.reset, id, e.prev_version, e.version,
    });
    try stderr.flush();
}

pub fn checkPendingUpdates(
    allocator: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cfg: *const Config,
) ![]PendingUpdate {
    var reg = try Registry.load(allocator, io, cfg.data_dir);
    defer reg.deinit();
    var out: std.ArrayList(PendingUpdate) = .empty;
    errdefer {
        for (out.items) |*p| p.deinit(allocator);
        out.deinit(allocator);
    }
    for (reg.entries.items) |*e| {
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
            const rel_opt = fetchLatestGithubRelease(allocator, environ_map, repo, if (e.etag.len > 0) e.etag else null) catch continue;
            if (rel_opt) |rel_val| {
                var rel = rel_val;
                defer rel.deinit(allocator);
                if (!mem.eql(u8, rel.tag, e.version)) {
                    try out.append(allocator, .{
                        .id = try allocator.dupe(u8, e.id),
                        .old_version = try allocator.dupe(u8, e.version),
                        .new_version = try allocator.dupe(u8, rel.tag),
                    });
                }
            }
        }
    }
    return try out.toOwnedSlice(allocator);
}

pub fn remove(allocator: Allocator, io: Io, cfg: *const Config, id: []const u8, stderr: *Io.Writer) !void {
    var reg = try Registry.load(allocator, io, cfg.data_dir);
    defer reg.deinit();
    var removed = reg.remove(id) orelse return error.AppImageNotFound;
    defer removed.deinit(allocator);
    const icons_dir = try Dir.path.join(allocator, &.{ cfg.data_dir, "icons" });
    defer allocator.free(icons_dir);
    const safe_file = if (Desktop.isPathInsideDir(removed.file_path, cfg.appimage_dir)) removed.file_path else "";
    const safe_link = if (Desktop.isPathInsideDir(removed.symlink_path, cfg.bin_dir)) removed.symlink_path else "";
    const safe_desk = if (Desktop.isPathInsideDir(removed.desktop_path, cfg.apps_dir)) removed.desktop_path else "";
    const safe_icon = if (Desktop.isPathInsideDir(removed.icon_path, icons_dir)) removed.icon_path else "";
    Desktop.removeFiles(io, safe_file, safe_link, safe_desk, safe_icon);
    if (removed.backup_path.len > 0 and Desktop.isPathInsideDir(removed.backup_path, cfg.appimage_dir)) {
        Dir.deleteFileAbsolute(io, removed.backup_path) catch {};
    }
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
                    install(allocator, io, environ_map, cfg, gh_spec, stderr) catch |err| {
                        try stderr.print("warning: failed updating AppImage {s} ({t})\n", .{ e.id, err });
                        continue;
                    };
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

test "assetArchScore prefers host arch and rejects mismatched arches" {
    const testing = std.testing;
    if (builtin.cpu.arch == .x86_64) {
        try testing.expectEqual(@as(i8, 2), assetArchScore("Foo-1.0-x86_64.AppImage"));
        try testing.expectEqual(@as(i8, 2), assetArchScore("Foo-1.0-amd64.AppImage"));
        try testing.expectEqual(@as(i8, 1), assetArchScore("Foo-1.0.AppImage"));
        try testing.expectEqual(@as(i8, -1), assetArchScore("Foo-1.0-aarch64.AppImage"));
        try testing.expectEqual(@as(i8, -1), assetArchScore("Foo-1.0-arm64.AppImage"));
    } else if (builtin.cpu.arch == .aarch64) {
        try testing.expectEqual(@as(i8, 2), assetArchScore("Foo-1.0-aarch64.AppImage"));
        try testing.expectEqual(@as(i8, -1), assetArchScore("Foo-1.0-x86_64.AppImage"));
    }
}

test "copyFileStreaming copies multi-chunk file accurately" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [Dir.max_path_bytes]u8 = undefined;
    const dir = pbuf[0..try tmp.dir.realPath(testing.io, &pbuf)];
    const src = try Dir.path.join(testing.allocator, &.{ dir, "src.bin" });
    defer testing.allocator.free(src);
    const dst = try Dir.path.join(testing.allocator, &.{ dir, "dst.bin" });
    defer testing.allocator.free(dst);

    const payload = try testing.allocator.alloc(u8, 140 * 1024);
    defer testing.allocator.free(payload);
    for (payload, 0..) |*b, i| b.* = @intCast(i % 251);
    {
        var f = try Dir.createFileAbsolute(testing.io, src, .{});
        defer f.close(testing.io);
        try f.writeStreamingAll(testing.io, payload);
    }
    try copyFileStreaming(testing.io, src, dst);
    const got = try Dir.cwd().readFileAlloc(testing.io, dst, testing.allocator, .limited(200 * 1024));
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, payload, got);
}

test "extractExpectedSha256 parses standalone and SHA256SUMS formats" {
    const testing = std.testing;
    const h1 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const h2 = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
    const sums = h1 ++ "  Other-1.0.AppImage\n" ++ h2 ++ " *MyApp-1.0-x86_64.AppImage\n";
    try testing.expectEqualStrings(h2, &(extractExpectedSha256(sums, "MyApp-1.0-x86_64.AppImage").?));
    try testing.expectEqualStrings(h1, &(extractExpectedSha256(h1 ++ "\n", "Any.AppImage").?));
    try testing.expect(extractExpectedSha256("not a valid checksum", "Any.AppImage") == null);
}
