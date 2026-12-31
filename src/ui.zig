//! Polished TTY- and NO_COLOR-aware terminal UI toolkit for zap.
//! Provides rounded enamel boxes, badges, inline search highlighting, and date/size formatters.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const color = @import("color.zig");

pub const box_width: usize = 60;

pub const Palette = struct {
    enabled: bool,
    bold: []const u8,
    dim: []const u8,
    green: []const u8,
    red: []const u8,
    blue: []const u8,
    magenta: []const u8,
    cyan: []const u8,
    yellow: []const u8,
    mint: []const u8,
    match_hl: []const u8,
    reset: []const u8,

    pub fn init(enabled: bool) Palette {
        if (!enabled) {
            return .{
                .enabled = false,
                .bold = "",
                .dim = "",
                .green = "",
                .red = "",
                .blue = "",
                .magenta = "",
                .cyan = "",
                .yellow = "",
                .mint = "",
                .match_hl = "",
                .reset = "",
            };
        }
        return .{
            .enabled = true,
            .bold = color.bold,
            .dim = "\x1B[2m",
            .green = color.bold_foreground_green,
            .red = "\x1B[1;31m",
            .blue = color.bold_foreground_blue,
            .magenta = color.bold_foreground_magenta,
            .cyan = color.bold_foreground_cyan,
            .yellow = color.bold_foreground_yellow,
            .mint = "\x1B[1;38;2;166;227;161m",
            .match_hl = "\x1B[1;4;38;2;249;226;175m",
            .reset = color.reset,
        };
    }
};

pub fn boxHeader(w: *Io.Writer, pal: Palette, title: []const u8, subtitle: []const u8) !void {
    try w.print("{s}╭", .{pal.cyan});
    for (0..box_width) |_| try w.writeAll("─");
    try w.print("╮{s}\n", .{pal.reset});

    try writeBoxLine(w, pal, pal.cyan, pal.bold, title);
    if (subtitle.len > 0) {
        try writeBoxLine(w, pal, pal.cyan, pal.dim, subtitle);
    }

    try w.print("{s}╰", .{pal.cyan});
    for (0..box_width) |_| try w.writeAll("─");
    try w.print("╯{s}\n", .{pal.reset});
}

pub fn boxFooter(w: *Io.Writer, pal: Palette, ok: bool, title: []const u8, lines: []const []const u8) !void {
    const border = if (ok) pal.mint else pal.yellow;
    try w.print("{s}╭", .{border});
    for (0..box_width) |_| try w.writeAll("─");
    try w.print("╮{s}\n", .{pal.reset});

    try writeBoxLine(w, pal, border, border, title);
    for (lines) |line| {
        try writeBoxLine(w, pal, border, "", line);
    }

    try w.print("{s}╰", .{border});
    for (0..box_width) |_| try w.writeAll("─");
    try w.print("╯{s}\n", .{pal.reset});
}

fn writeBoxLine(
    w: *Io.Writer,
    pal: Palette,
    border_col: []const u8,
    text_col: []const u8,
    text: []const u8,
) !void {
    const inner = box_width - 4;
    const vis_len = utf8Count(text);
    const clip_text = if (vis_len > inner) sliceUtf8Chars(text, inner) else text;
    const pad = if (vis_len >= inner) 0 else inner - vis_len;
    try w.print("{s}│{s}  {s}{s}{s}", .{ border_col, pal.reset, text_col, clip_text, pal.reset });
    for (0..pad) |_| try w.writeByte(' ');
    try w.print("  {s}│{s}\n", .{ border_col, pal.reset });
}

pub fn section(w: *Io.Writer, pal: Palette, title: []const u8) !void {
    try w.print("\n{s}▸{s} {s}{s}{s}\n", .{ pal.cyan, pal.reset, pal.bold, title, pal.reset });
}

pub fn kv(w: *Io.Writer, pal: Palette, label: []const u8, val: []const u8) !void {
    try w.print("  {s}{s:<17}{s} : {s}\n", .{ pal.bold, label, pal.reset, val });
}

pub fn statusRow(w: *Io.Writer, pal: Palette, level: enum { ok, opt, warn, miss }, label: []const u8, detail: []const u8) !void {
    const tag = switch (level) {
        .ok => "[OK]  ",
        .opt => "[OPT] ",
        .warn => "[WARN]",
        .miss => "[MISS]",
    };
    const col = switch (level) {
        .ok => pal.mint,
        .opt => pal.dim,
        .warn => pal.yellow,
        .miss => pal.red,
    };
    if (detail.len > 0) {
        try w.print("  {s}{s}{s} {s:<18} {s}{s}{s}\n", .{ col, tag, pal.reset, label, pal.dim, detail, pal.reset });
    } else {
        try w.print("  {s}{s}{s} {s}\n", .{ col, tag, pal.reset, label });
    }
}

/// Write `text` highlighting any case-insensitive occurrence of any token in `tokens`.
pub fn writeHighlighted(
    w: *Io.Writer,
    pal: Palette,
    base_col: []const u8,
    text: []const u8,
    tokens: []const []const u8,
) !void {
    if (!pal.enabled or tokens.len == 0 or text.len == 0) {
        try w.print("{s}{s}{s}", .{ base_col, text, pal.reset });
        return;
    }

    var in_base = false;
    var i: usize = 0;
    while (i < text.len) {
        var best_len: usize = 0;
        for (tokens) |tok| {
            if (tok.len == 0 or i + tok.len > text.len) continue;
            if (tok.len > best_len and std.ascii.eqlIgnoreCase(text[i .. i + tok.len], tok)) {
                best_len = tok.len;
            }
        }
        if (best_len > 0) {
            if (in_base) {
                try w.writeAll(pal.reset);
                in_base = false;
            }
            try w.print("{s}{s}{s}", .{ pal.match_hl, text[i .. i + best_len], pal.reset });
            i += best_len;
        } else {
            if (!in_base and base_col.len > 0) {
                try w.writeAll(base_col);
                in_base = true;
            }
            try w.writeByte(text[i]);
            i += 1;
        }
    }
    if (in_base) try w.writeAll(pal.reset);
}

pub fn writeSanitized(w: *Io.Writer, s: []const u8) !void {
    for (s) |ch| {
        if (ch == '\n' or ch == '\t') {
            try w.writeByte(ch);
        } else if (ch < 0x20 or ch == 0x7f) {
            continue;
        } else {
            try w.writeByte(ch);
        }
    }
}

pub fn isCriticalPkg(name: []const u8) bool {
    const exact = [_][]const u8{
        "base",     "filesystem", "bash",       "coreutils",  "cryptsetup",
        "lvm2",     "grub",       "efibootmgr", "dracut",     "booster",
        "sudo",     "util-linux", "openssh",    "iproute2",   "networkmanager",
        "dbus",     "polkit",     "gcc-libs",   "niri",       "sddm",
        "plymouth", "glibc",      "limine",     "mkinitcpio", "pipewire",
        "pacman",   "openssl",
    };
    for (exact) |e| {
        if (std.ascii.eqlIgnoreCase(name, e)) return true;
    }
    const prefixes = [_][]const u8{
        "linux", "nvidia", "mesa", "systemd", "wayland", "wlroots",
    };
    for (prefixes) |p| {
        if (name.len >= p.len and std.ascii.eqlIgnoreCase(name[0..p.len], p)) return true;
    }
    return false;
}

pub fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    const f: f64 = @floatFromInt(bytes);
    if (bytes >= 1024 * 1024 * 1024) {
        return std.fmt.bufPrint(buf, "{d:.2} GiB", .{f / (1024.0 * 1024.0 * 1024.0)}) catch "?";
    }
    if (bytes >= 1024 * 1024) {
        return std.fmt.bufPrint(buf, "{d:.1} MiB", .{f / (1024.0 * 1024.0)}) catch "?";
    }
    if (bytes >= 1024) {
        return std.fmt.bufPrint(buf, "{d:.1} KiB", .{f / 1024.0}) catch "?";
    }
    return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "?";
}

/// Convert Unix epoch seconds to ISO date `YYYY-MM-DD` (Howard Hinnant civil-from-days).
pub fn formatDate(buf: []u8, unix_secs: i64) []const u8 {
    if (unix_secs <= 0) return "unknown";
    const z = @divFloor(unix_secs, 86_400) + 719_468;
    const era = @divFloor(if (z >= 0) z else z - 146_096, 146_097);
    const doe: u64 = @intCast(z - era * 146_097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    var y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u64 = doy - (153 * mp + 2) / 5 + 1;
    const m: u64 = if (mp < 10) mp + 3 else mp - 9;
    if (m <= 2) y += 1;
    const yu: u64 = if (y >= 0) @intCast(y) else return "unknown";
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yu, m, d }) catch "unknown";
}

pub fn formatAge(buf: []u8, age_secs: i64) []const u8 {
    if (age_secs < 0) return "unknown";
    if (age_secs < 60) return std.fmt.bufPrint(buf, "{d}s ago", .{age_secs}) catch "?";
    if (age_secs < 3600) return std.fmt.bufPrint(buf, "{d}m ago", .{@divFloor(age_secs, 60)}) catch "?";
    if (age_secs < 86_400) return std.fmt.bufPrint(buf, "{d}h ago", .{@divFloor(age_secs, 3600)}) catch "?";
    return std.fmt.bufPrint(buf, "{d}d ago", .{@divFloor(age_secs, 86_400)}) catch "?";
}

fn utf8Count(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

fn sliceUtf8Chars(s: []const u8, max_chars: usize) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len and count < max_chars) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + n > s.len) break;
        i += n;
        count += 1;
    }
    return s[0..i];
}

test "formatDate, formatBytes, formatAge, and isCriticalPkg produce exact outputs" {
    const testing = std.testing;
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("1970-01-01", formatDate(&buf, 1));
    try testing.expectEqualStrings("2026-12-31", formatDate(&buf, 1_798_675_200));
    try testing.expectEqualStrings("1.5 MiB", formatBytes(&buf, 1572864));
    try testing.expectEqualStrings("2.00 GiB", formatBytes(&buf, 2 * 1024 * 1024 * 1024));
    try testing.expectEqualStrings("42s ago", formatAge(&buf, 42));
    try testing.expectEqualStrings("5m ago", formatAge(&buf, 310));
    try testing.expectEqualStrings("3h ago", formatAge(&buf, 10_800));
    try testing.expect(isCriticalPkg("linux-cachyos"));
    try testing.expect(isCriticalPkg("nvidia-utils"));
    try testing.expect(isCriticalPkg("glibc"));
    try testing.expect(!isCriticalPkg("ripgrep"));
}

test "writeHighlighted marks case-insensitive matches when color enabled" {
    const testing = std.testing;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const pal = Palette.init(true);
    try writeHighlighted(&out.writer, pal, "", "ripgrep-all tool", &.{"RIP"});
    try testing.expect(mem.indexOf(u8, out.written(), pal.match_hl) != null);
    try testing.expect(mem.indexOf(u8, out.written(), "rip") != null);
    try testing.expect(mem.indexOf(u8, out.written(), "grep-all tool") != null);
}
