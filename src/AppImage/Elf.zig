//! Pure-Zig AppImage Type 2 ELF64 inspector (zero execution of untrusted binaries).
//! Extracts SquashFS payload offset and embedded `.upd_info` update string.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;

pub const UpdateInfo = union(enum) {
    gh_releases_zsync: struct {
        owner: []const u8,
        repo: []const u8,
        tag: []const u8,
        pattern: []const u8,
    },
    zsync: []const u8,
    raw: []const u8,
};

pub const Inspection = struct {
    is_type2_appimage: bool,
    squashfs_offset: u64,
    upd_info_raw: ?[]const u8,

    pub fn deinit(self: *Inspection, allocator: Allocator) void {
        if (self.upd_info_raw) |s| allocator.free(s);
        self.* = undefined;
    }

    pub fn parseUpdateInfo(self: *const Inspection) ?UpdateInfo {
        const raw = self.upd_info_raw orelse return null;
        return parseUpdInfoString(raw);
    }
};

pub fn parseUpdInfoString(raw: []const u8) ?UpdateInfo {
    const trimmed = mem.trim(u8, raw, " \t\r\n\x00");
    if (trimmed.len == 0) return null;
    if (mem.startsWith(u8, trimmed, "gh-releases-zsync|")) {
        var it = mem.splitScalar(u8, trimmed["gh-releases-zsync|".len..], '|');
        const owner = it.next() orelse return .{ .raw = trimmed };
        const repo = it.next() orelse return .{ .raw = trimmed };
        const tag = it.next() orelse return .{ .raw = trimmed };
        const pattern = it.next() orelse return .{ .raw = trimmed };
        if (owner.len == 0 or repo.len == 0 or tag.len == 0 or pattern.len == 0) {
            return .{ .raw = trimmed };
        }
        return .{ .gh_releases_zsync = .{
            .owner = owner,
            .repo = repo,
            .tag = tag,
            .pattern = pattern,
        } };
    }
    if (mem.startsWith(u8, trimmed, "zsync|")) {
        const url = trimmed["zsync|".len..];
        if (url.len > 0) return .{ .zsync = url };
    }
    return .{ .raw = trimmed };
}

pub fn inspectFile(allocator: Allocator, io: Io, path: []const u8) !Inspection {
    var file = try Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const file_size: u64 = stat.size;
    // Read ELF headers & section tables from front of file (typical AppImage runtime < 1 MiB).
    const read_len: usize = @intCast(@min(file_size, 2 * 1024 * 1024));
    const buf = try allocator.alloc(u8, read_len);
    defer allocator.free(buf);
    const got = try file.readPositionalAll(io, buf, 0);
    return inspectBytes(allocator, buf[0..got], file_size);
}

pub fn inspectBytes(allocator: Allocator, bytes: []const u8, total_file_size: u64) Allocator.Error!Inspection {
    const empty: Inspection = .{
        .is_type2_appimage = false,
        .squashfs_offset = 0,
        .upd_info_raw = null,
    };
    if (bytes.len < 64) return empty;
    if (!mem.eql(u8, bytes[0..4], "\x7fELF")) return empty;
    const is_elf64 = bytes[4] == 2;
    const is_le = bytes[5] == 1;
    const is_type2 = bytes[8] == 'A' and bytes[9] == 'I' and bytes[10] == 2;
    if (!is_elf64 or !is_le) {
        return .{ .is_type2_appimage = is_type2, .squashfs_offset = 0, .upd_info_raw = null };
    }

    const e_phoff = readU64Le(bytes, 32);
    const e_shoff = readU64Le(bytes, 40);
    const e_phentsize = readU16Le(bytes, 54);
    const e_phnum = readU16Le(bytes, 56);
    const e_shentsize = readU16Le(bytes, 58);
    const e_shnum = readU16Le(bytes, 60);
    const e_shstrndx = readU16Le(bytes, 62);

    var end_off: u64 = 0;
    if (e_phoff > 0 and e_phentsize >= 56 and e_phnum > 0) {
        var i: usize = 0;
        while (i < e_phnum) : (i += 1) {
            const stride = std.math.mul(u64, @as(u64, i), e_phentsize) catch break;
            const off = std.math.add(u64, e_phoff, stride) catch break;
            const off_end = std.math.add(u64, off, 40) catch break;
            if (off_end > bytes.len) break;
            const p_offset = readU64Le(bytes, @intCast(off + 8));
            const p_filesz = readU64Le(bytes, @intCast(off + 32));
            if (p_offset +| p_filesz > end_off) end_off = p_offset +| p_filesz;
        }
    }
    if (e_shoff > 0 and e_shentsize >= 64 and e_shnum > 0) {
        const sh_end = e_shoff +| (@as(u64, e_shentsize) *| @as(u64, e_shnum));
        if (sh_end > end_off) end_off = sh_end;
    }
    if (end_off > total_file_size) end_off = 0;

    var upd_info: ?[]const u8 = null;
    if (e_shoff > 0 and e_shentsize >= 64 and e_shstrndx < e_shnum) {
        const shstr_stride = std.math.mul(u64, @as(u64, e_shstrndx), e_shentsize) catch 0;
        const shstr_hdr_off = std.math.add(u64, e_shoff, shstr_stride) catch bytes.len;
        const shstr_hdr_end = std.math.add(u64, shstr_hdr_off, 40) catch bytes.len + 1;
        if (shstr_hdr_end <= bytes.len) {
            const str_off = readU64Le(bytes, @intCast(shstr_hdr_off + 24));
            const str_sz = readU64Le(bytes, @intCast(shstr_hdr_off + 32));
            const str_end = std.math.add(u64, str_off, str_sz) catch bytes.len + 1;
            if (str_end <= bytes.len) {
                const shstrtab = bytes[@intCast(str_off)..@intCast(str_end)];
                var i: usize = 0;
                while (i < e_shnum) : (i += 1) {
                    const stride = std.math.mul(u64, @as(u64, i), e_shentsize) catch break;
                    const off = std.math.add(u64, e_shoff, stride) catch break;
                    const off_end = std.math.add(u64, off, 40) catch break;
                    if (off_end > bytes.len) break;
                    const name_idx = readU32Le(bytes, @intCast(off));
                    if (name_idx >= shstrtab.len) continue;
                    const sec_name = mem.sliceTo(shstrtab[name_idx..], 0);
                    if (mem.eql(u8, sec_name, ".upd_info")) {
                        const s_off = readU64Le(bytes, @intCast(off + 24));
                        const s_sz = readU64Le(bytes, @intCast(off + 32));
                        const s_end = std.math.add(u64, s_off, s_sz) catch bytes.len + 1;
                        if (s_end <= bytes.len and s_sz > 0 and s_sz <= 4096) {
                            const raw_sec = mem.sliceTo(bytes[@intCast(s_off)..@intCast(s_end)], 0);
                            const trimmed = mem.trim(u8, raw_sec, " \t\r\n");
                            if (trimmed.len > 0) {
                                upd_info = try allocator.dupe(u8, trimmed);
                            }
                        }
                        break;
                    }
                }
            }
        }
    }

    return .{
        .is_type2_appimage = is_type2,
        .squashfs_offset = end_off,
        .upd_info_raw = upd_info,
    };
}

fn readU16Le(buf: []const u8, off: usize) u16 {
    return mem.readInt(u16, buf[off..][0..2], .little);
}

fn readU32Le(buf: []const u8, off: usize) u32 {
    return mem.readInt(u32, buf[off..][0..4], .little);
}

fn readU64Le(buf: []const u8, off: usize) u64 {
    return mem.readInt(u64, buf[off..][0..8], .little);
}

test "inspectBytes parses synthetic Type 2 AppImage ELF64 and .upd_info" {
    const testing = std.testing;
    const upd = "gh-releases-zsync|owner|repo|latest|app-*x86_64.AppImage.zsync\x00";
    const shstrtab = "\x00.shstrtab\x00.upd_info\x00";
    // Layout: 64B ELF hdr | shstrtab | upd_info | 3 * 64B section headers
    const shstr_off: u64 = 64;
    const upd_off: u64 = shstr_off + shstrtab.len;
    const sh_off: u64 = upd_off + upd.len;
    const total: usize = @intCast(sh_off + 3 * 64);

    const buf = try testing.allocator.alloc(u8, total);
    defer testing.allocator.free(buf);
    @memset(buf, 0);

    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2; // ELF64
    buf[5] = 1; // little endian
    buf[8] = 'A';
    buf[9] = 'I';
    buf[10] = 2;
    mem.writeInt(u64, buf[40..48], sh_off, .little);
    mem.writeInt(u16, buf[58..60], 64, .little);
    mem.writeInt(u16, buf[60..62], 3, .little);
    mem.writeInt(u16, buf[62..64], 1, .little);

    @memcpy(buf[@intCast(shstr_off)..@intCast(shstr_off + shstrtab.len)], shstrtab);
    @memcpy(buf[@intCast(upd_off)..@intCast(upd_off + upd.len)], upd);

    // Section 1: .shstrtab
    const s1: usize = @intCast(sh_off + 64);
    mem.writeInt(u32, buf[s1..][0..4], 1, .little);
    mem.writeInt(u64, buf[s1 + 24 ..][0..8], shstr_off, .little);
    mem.writeInt(u64, buf[s1 + 32 ..][0..8], shstrtab.len, .little);

    // Section 2: .upd_info
    const s2: usize = @intCast(sh_off + 128);
    mem.writeInt(u32, buf[s2..][0..4], 11, .little);
    mem.writeInt(u64, buf[s2 + 24 ..][0..8], upd_off, .little);
    mem.writeInt(u64, buf[s2 + 32 ..][0..8], upd.len, .little);

    var info = try inspectBytes(testing.allocator, buf, total + 1024);
    defer info.deinit(testing.allocator);

    try testing.expect(info.is_type2_appimage);
    try testing.expectEqual(@as(u64, total), info.squashfs_offset);
    const parsed = info.parseUpdateInfo().?;
    try testing.expect(parsed == .gh_releases_zsync);
    try testing.expectEqualStrings("owner", parsed.gh_releases_zsync.owner);
    try testing.expectEqualStrings("repo", parsed.gh_releases_zsync.repo);
    try testing.expectEqualStrings("latest", parsed.gh_releases_zsync.tag);
}

test "inspectBytes survives malformed overflowing ELF64 header offsets" {
    const testing = std.testing;
    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2; // ELF64
    buf[5] = 1; // little endian
    buf[8] = 'A';
    buf[9] = 'I';
    buf[10] = 2;
    mem.writeInt(u64, buf[32..40], std.math.maxInt(u64) - 8, .little); // e_phoff overflow trap
    mem.writeInt(u64, buf[40..48], std.math.maxInt(u64) - 4, .little); // e_shoff overflow trap
    mem.writeInt(u16, buf[54..56], 56, .little);
    mem.writeInt(u16, buf[56..58], 10, .little);
    mem.writeInt(u16, buf[58..60], 64, .little);
    mem.writeInt(u16, buf[60..62], 10, .little);
    mem.writeInt(u16, buf[62..64], 1, .little);

    var info = try inspectBytes(testing.allocator, &buf, buf.len);
    defer info.deinit(testing.allocator);
    try testing.expect(info.is_type2_appimage);
    try testing.expectEqual(@as(u64, 0), info.squashfs_offset);
    try testing.expect(info.upd_info_raw == null);
}
