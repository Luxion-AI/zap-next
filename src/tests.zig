//! Test root: pull each child file into the test binary.

test {
    _ = @import("Alpm.zig");
    _ = @import("AlpmCache.zig");
    _ = @import("AppImage.zig");
    _ = @import("AppImage/Desktop.zig");
    _ = @import("AppImage/Elf.zig");
    _ = @import("AppImage/HubIndex.zig");
    _ = @import("AppImage/Registry.zig");
    _ = @import("Args.zig");
    _ = @import("Audit.zig");
    _ = @import("AurHotIndex.zig");
    _ = @import("AurIndex.zig");
    _ = @import("BuildOverlay.zig");
    _ = @import("Config.zig");
    _ = @import("Downgrade.zig");
    _ = @import("News.zig");
    _ = @import("Pacman.zig");
    _ = @import("Pkgbuild.zig");
    _ = @import("PkgbuildGuard.zig");
    _ = @import("Preflight.zig");
    _ = @import("Request.zig");
    _ = @import("Skill.zig");
    _ = @import("SudoLoop.zig");
    _ = @import("VcsCache.zig");
    _ = @import("aur.zig");
    _ = @import("color.zig");
    _ = @import("http.zig");
    _ = @import("review_text.zig");
    _ = @import("ui.zig");
}
