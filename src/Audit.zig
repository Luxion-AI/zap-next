//! Arch Security Tracker CVE audit (`zap audit`) — zero external `arch-audit` dependency.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;

const Alpm = @import("Alpm.zig");
const AurIndex = @import("AurIndex.zig");
const Config = @import("Config.zig");
const http = @import("http.zig");
const ui = @import("ui.zig");

pub const tracker_url = "https://security.archlinux.org/all.json";
pub const cache_filename = "security-all.json";
pub const default_ttl_secs: i64 = 6 * 3600;

pub const Finding = struct {
    avg_name: []const u8,
    pkg_name: []const u8,
    installed: []const u8,
    fixed: ?[]const u8,
    severity: []const u8,
    status: []const u8,
    cve_list: []const u8,

    pub fn deinit(self: *Finding, allocator: Allocator) void {
        allocator.free(self.avg_name);
        allocator.free(self.pkg_name);
        allocator.free(self.installed);
        if (self.fixed) |f| allocator.free(f);
        allocator.free(self.severity);
        allocator.free(self.status);
        allocator.free(self.cve_list);
        self.* = undefined;
    }
};

fn severityRank(s: []const u8) u8 {
    if (std.ascii.eqlIgnoreCase(s, "Critical")) return 4;
    if (std.ascii.eqlIgnoreCase(s, "High")) return 3;
    if (std.ascii.eqlIgnoreCase(s, "Medium")) return 2;
    if (std.ascii.eqlIgnoreCase(s, "Low")) return 1;
    return 0;
}

fn severityColor(pal: ui.Palette, s: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(s, "Critical")) return pal.red;
    if (std.ascii.eqlIgnoreCase(s, "High")) return pal.red;
    if (std.ascii.eqlIgnoreCase(s, "Medium")) return pal.yellow;
    if (std.ascii.eqlIgnoreCase(s, "Low")) return pal.cyan;
    return pal.dim;
}

fn fileAgeSecs(io: Io, path: []const u8) ?i64 {
    const st = Dir.cwd().statFile(io, path, .{}) catch return null;
    const now = AurIndex.nowUnix();
    const mtime_sec: i64 = @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_s));
    return @max(0, now - mtime_sec);
}

fn loadTrackerJson(allocator: Allocator, io: Io, cache_dir: []const u8, force_refresh: bool) ![]u8 {
    const cache_path = try Dir.path.join(allocator, &.{ cache_dir, cache_filename });
    defer allocator.free(cache_path);

    const age = fileAgeSecs(io, cache_path);
    const fresh = !force_refresh and age != null and age.? < default_ttl_secs;

    if (!fresh) {
        if (http.get(allocator, tracker_url, .{
            .timeout_secs = 20,
            .max_bytes = 12 * 1024 * 1024,
        })) |resp_val| {
            var resp = resp_val;
            defer resp.deinit(allocator);
            if (resp.meta.status >= 200 and resp.meta.status < 300 and resp.body.len > 0) {
                Dir.cwd().createDirPath(io, cache_dir) catch {};
                const tmp_path = std.fmt.allocPrint(allocator, "{s}.tmp", .{cache_path}) catch null;
                defer if (tmp_path) |t| allocator.free(t);
                if (tmp_path) |tp| {
                    if (Dir.createFileAbsolute(io, tp, .{})) |f_val| {
                        var f = f_val;
                        f.writeStreamingAll(io, resp.body) catch {};
                        f.close(io);
                        Dir.renameAbsolute(tp, cache_path, io) catch {};
                    } else |_| {}
                }
                return try allocator.dupe(u8, resp.body);
            }
        } else |_| {}
    }

    return try Dir.cwd().readFileAlloc(io, cache_path, allocator, .limited(12 * 1024 * 1024));
}

pub fn scanJsonAgainstAlpm(
    allocator: Allocator,
    json_bytes: []const u8,
    alpm: *Alpm,
) ![]Finding {
    const AvgEntry = struct {
        name: []const u8,
        packages: []const []const u8 = &.{},
        status: []const u8 = "",
        severity: []const u8 = "Unknown",
        affected: ?[]const u8 = null,
        fixed: ?[]const u8 = null,
        issues: []const []const u8 = &.{},
    };

    const parsed = try std.json.parseFromSlice([]AvgEntry, allocator, json_bytes, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    var findings: std.ArrayList(Finding) = .empty;
    errdefer {
        for (findings.items) |*f| f.deinit(allocator);
        findings.deinit(allocator);
    }

    for (parsed.value) |ev| {
        const is_fixed = std.ascii.eqlIgnoreCase(ev.status, "Fixed");
        const is_vuln = std.ascii.eqlIgnoreCase(ev.status, "Vulnerable");
        if (!is_fixed and !is_vuln) continue;

        for (ev.packages) |pkg_name| {
            const installed = (alpm.installedVersion(pkg_name) catch null) orelse continue;

            const matches = if (ev.fixed) |fix_ver| blk: {
                const ord = Alpm.compareVersions(allocator, installed, fix_ver) catch break :blk false;
                break :blk ord == .lt;
            } else if (is_vuln) blk: {
                if (ev.affected) |aff| {
                    const ord = Alpm.compareVersions(allocator, installed, aff) catch break :blk true;
                    break :blk ord != .gt;
                }
                break :blk true;
            } else false;

            if (!matches) continue;

            const cve_joined = if (ev.issues.len > 0)
                try mem.join(allocator, ", ", ev.issues[0..@min(ev.issues.len, 3)])
            else
                try allocator.dupe(u8, "");
            errdefer allocator.free(cve_joined);

            try findings.append(allocator, .{
                .avg_name = try allocator.dupe(u8, ev.name),
                .pkg_name = try allocator.dupe(u8, pkg_name),
                .installed = try allocator.dupe(u8, installed),
                .fixed = if (ev.fixed) |fv| try allocator.dupe(u8, fv) else null,
                .severity = try allocator.dupe(u8, ev.severity),
                .status = try allocator.dupe(u8, ev.status),
                .cve_list = cve_joined,
            });
        }
    }

    mem.sort(Finding, findings.items, {}, struct {
        fn desc(_: void, a: Finding, b: Finding) bool {
            const ra = severityRank(a.severity);
            const rb = severityRank(b.severity);
            if (ra != rb) return ra > rb;
            return mem.order(u8, a.pkg_name, b.pkg_name) == .lt;
        }
    }.desc);

    return try findings.toOwnedSlice(allocator);
}

/// Fast offline-only check for `zap doctor` (never hits the network).
pub fn cachedSummary(allocator: Allocator, io: Io, cfg: *const Config) ?usize {
    const cache_path = Dir.path.join(allocator, &.{ cfg.cache_dir, cache_filename }) catch return null;
    defer allocator.free(cache_path);
    const bytes = Dir.cwd().readFileAlloc(io, cache_path, allocator, .limited(12 * 1024 * 1024)) catch return null;
    defer allocator.free(bytes);
    var alpm = Alpm.init(allocator, .{ .repos = cfg.repos.items }) catch return null;
    defer alpm.deinit();
    const findings = scanJsonAgainstAlpm(allocator, bytes, &alpm) catch return null;
    defer {
        for (findings) |*f| f.deinit(allocator);
        allocator.free(findings);
    }
    return findings.len;
}

pub fn runAudit(
    allocator: Allocator,
    io: Io,
    cfg: *const Config,
    force_refresh: bool,
    as_json: bool,
    quiet: bool,
    pal: ui.Palette,
    stdout: *Io.Writer,
) !u8 {
    const json_bytes = try loadTrackerJson(allocator, io, cfg.cache_dir, force_refresh);
    defer allocator.free(json_bytes);

    var alpm = try Alpm.init(allocator, .{ .repos = cfg.repos.items });
    defer alpm.deinit();

    const findings = try scanJsonAgainstAlpm(allocator, json_bytes, &alpm);
    defer {
        for (findings) |*f| f.deinit(allocator);
        allocator.free(findings);
    }

    if (as_json) {
        try stdout.writeByte('[');
        for (findings, 0..) |f, i| {
            if (i > 0) try stdout.writeByte(',');
            try stdout.writeAll("{\"avg\":");
            try std.json.Stringify.value(f.avg_name, .{}, stdout);
            try stdout.writeAll(",\"package\":");
            try std.json.Stringify.value(f.pkg_name, .{}, stdout);
            try stdout.writeAll(",\"installed\":");
            try std.json.Stringify.value(f.installed, .{}, stdout);
            try stdout.writeAll(",\"fixed\":");
            if (f.fixed) |fx| {
                try std.json.Stringify.value(fx, .{}, stdout);
            } else {
                try stdout.writeAll("null");
            }
            try stdout.writeAll(",\"severity\":");
            try std.json.Stringify.value(f.severity, .{}, stdout);
            try stdout.writeAll(",\"status\":");
            try std.json.Stringify.value(f.status, .{}, stdout);
            try stdout.writeAll(",\"cves\":");
            try std.json.Stringify.value(f.cve_list, .{}, stdout);
            try stdout.writeByte('}');
        }
        try stdout.writeAll("]\n");
        return if (findings.len == 0) 0 else 1;
    }

    if (quiet) {
        for (findings) |f| try stdout.print("{s}\n", .{f.pkg_name});
        return if (findings.len == 0) 0 else 1;
    }

    try ui.boxHeader(stdout, pal, "zap Security Audit", "Arch Linux Security Tracker (cached 6h)");
    if (findings.len == 0) {
        try stdout.print("  {s}✓ No known unpatched Arch CVEs matched installed packages.{s}\n\n", .{ pal.green, pal.reset });
        return 0;
    }

    var fixable: usize = 0;
    for (findings) |f| {
        if (f.fixed != null) fixable += 1;
        const scol = severityColor(pal, f.severity);
        try stdout.print("  {s}[{s:<8}]{s} {s}", .{ scol, f.severity, pal.reset, pal.bold });
        try ui.writeSanitized(stdout, f.pkg_name);
        if (f.pkg_name.len < 28) {
            for (0..28 - f.pkg_name.len) |_| try stdout.writeByte(' ');
        }
        try stdout.print("{s} ", .{pal.reset});
        try ui.writeSanitized(stdout, f.installed);
        if (f.fixed) |fx| {
            try stdout.print(" -> {s}", .{pal.green});
            try ui.writeSanitized(stdout, fx);
            try stdout.print("{s} (", .{pal.reset});
            try ui.writeSanitized(stdout, f.avg_name);
            try stdout.writeByte(')');
        } else {
            try stdout.print(" {s}(unfixed · ", .{pal.dim});
            try ui.writeSanitized(stdout, f.avg_name);
            try stdout.print("){s}", .{pal.reset});
        }
        try stdout.writeByte('\n');
        if (f.cve_list.len > 0) {
            try stdout.print("             {s}", .{pal.dim});
            try ui.writeSanitized(stdout, f.cve_list);
            try stdout.print("{s}\n", .{pal.reset});
        }
    }
    var l1_buf: [96]u8 = undefined;
    const l1 = std.fmt.bufPrint(&l1_buf, "Matched: {d} advisory(s) · {d} with published fix", .{ findings.len, fixable }) catch "";
    try stdout.writeByte('\n');
    try ui.boxFooter(stdout, pal, false, "Review Recommended", &.{l1});
    return 1;
}

test "severityRank orders Critical > High > Medium > Low" {
    const testing = std.testing;
    try testing.expect(severityRank("Critical") > severityRank("High"));
    try testing.expect(severityRank("High") > severityRank("Medium"));
    try testing.expect(severityRank("Medium") > severityRank("Low"));
    try testing.expect(severityRank("Low") > severityRank("Unknown"));
}
