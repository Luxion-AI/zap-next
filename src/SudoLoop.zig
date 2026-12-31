//! Background sudo credential keep-alive loop for long-running AUR builds.
//! Uses non-interactive `sudo -n -v` every 45 seconds so it never prompts or blocks PKGBUILD review.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const c = @import("c");

const SudoLoop = @This();

stop_flag: std.atomic.Value(bool) = .init(false),
thread: ?std.Thread = null,
io: Io,
environ_map: *const std.process.Environ.Map,
sudo_bin: []const u8,

pub fn isSudoBinary(sudo_bin: []const u8) bool {
    const base = Dir.path.basename(sudo_bin);
    return mem.eql(u8, base, "sudo");
}

pub fn start(
    io: Io,
    environ_map: *const std.process.Environ.Map,
    sudo_bin: []const u8,
) SudoLoop {
    return .{
        .io = io,
        .environ_map = environ_map,
        .sudo_bin = sudo_bin,
    };
}

/// Spawn the keep-alive thread only when running non-root with `sudo`.
pub fn begin(self: *SudoLoop) void {
    if (c.geteuid() == 0) return;
    if (!isSudoBinary(self.sudo_bin)) return;
    if (self.thread != null) return;
    self.stop_flag.store(false, .release);
    self.thread = std.Thread.spawn(.{}, loopFn, .{self}) catch null;
}

pub fn stop(self: *SudoLoop) void {
    self.stop_flag.store(true, .release);
    if (self.thread) |t| {
        t.join();
        self.thread = null;
    }
}

fn sleepSlice(self: *SudoLoop, total_ms: u64) void {
    var elapsed: u64 = 0;
    while (elapsed < total_ms) : (elapsed += 250) {
        if (self.stop_flag.load(.acquire)) return;
        const ts: std.c.timespec = .{ .sec = 0, .nsec = 250 * 1000 * 1000 };
        _ = std.c.nanosleep(&ts, null);
    }
}

fn loopFn(self: *SudoLoop) void {
    while (!self.stop_flag.load(.acquire)) {
        self.sleepSlice(45 * 1000);
        if (self.stop_flag.load(.acquire)) return;
        var child = std.process.spawn(self.io, .{
            .argv = &.{ self.sudo_bin, "-n", "-v" },
            .environ_map = self.environ_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch continue;
        _ = child.wait(self.io) catch {};
    }
}

test "isSudoBinary accepts sudo paths and skips doas" {
    const testing = std.testing;
    try testing.expect(isSudoBinary("sudo"));
    try testing.expect(isSudoBinary("/usr/bin/sudo"));
    try testing.expect(!isSudoBinary("doas"));
    try testing.expect(!isSudoBinary("/usr/bin/doas"));
    try testing.expect(!isSudoBinary("pkexec"));
}

test "SudoLoop start and immediate stop leaves no hanging thread" {
    const testing = std.testing;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var loop = SudoLoop.start(testing.io, &env, "doas");
    loop.begin();
    try testing.expect(loop.thread == null);
    loop.stop();
}
