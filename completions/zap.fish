# Fish shell completions for zap (zap-next: pacman + AUR + AppImage)

function __zap_installed_pkgs
    pacman -Qq 2>/dev/null
end

function __zap_sync_pkgs
    pacman -Slq 2>/dev/null
end

function __zap_appimages
    if test -f "$HOME/.local/share/zap/appimages.json"
        string match -rg '"id":\s*"([^"]+)"' < "$HOME/.local/share/zap/appimages.json"
    end
end

function __zap_needs_cmd
    set -l cmd (commandline -opc)
    test (count $cmd) -eq 1
end

function __zap_using_app
    set -l cmd (commandline -opc)
    test (count $cmd) -ge 2; and contains -- $cmd[2] app appimage
end

function __zap_app_needs_sub
    set -l cmd (commandline -opc)
    test (count $cmd) -eq 2; and contains -- $cmd[2] app appimage
end

complete -c zap -f

# Top-level operations
complete -c zap -n __zap_needs_cmd -a "app" -d "Manage user-local AppImages"
complete -c zap -n __zap_needs_cmd -s S -d "Install packages from official repos, AUR, or AppImage"
complete -c zap -n __zap_needs_cmd -o Ss -d "Multi-word search across repos, AUR & AppImageHub"
complete -c zap -n __zap_needs_cmd -o Si -d "Show package info (repo, AUR, or AppImage)"
complete -c zap -n __zap_needs_cmd -o Sp -d "Print dependency plan without installing"
complete -c zap -n __zap_needs_cmd -o Syu -d "Upgrade official repos, AUR, and managed AppImages"
complete -c zap -n __zap_needs_cmd -o Syua -d "Upgrade official repos, AUR, and managed AppImages"
complete -c zap -n __zap_needs_cmd -o Sua -d "Upgrade AUR packages only"
complete -c zap -n __zap_needs_cmd -o Qu -d "List pending official and AUR updates"
complete -c zap -n __zap_needs_cmd -o Qua -d "List pending AUR updates"
complete -c zap -n __zap_needs_cmd -o Qur -d "List pending official repo updates"
complete -c zap -n __zap_needs_cmd -o Yc -d "Remove unneeded orphaned dependencies"
complete -c zap -n __zap_needs_cmd -o Sc -d "Clean package & temporary zap caches"
complete -c zap -n __zap_needs_cmd -o Scc -d "Clean all package & zap index caches"
complete -c zap -n __zap_needs_cmd -s G -d "Download AUR PKGBUILD snapshot"
complete -c zap -n __zap_needs_cmd -o Gp -d "Print AUR PKGBUILD to stdout"
complete -c zap -n __zap_needs_cmd -o Rns -d "Remove package and its unused dependencies + configs"
complete -c zap -n __zap_needs_cmd -o Qm -d "List installed foreign/AUR packages"
complete -c zap -n __zap_needs_cmd -o Qs -d "Search locally installed packages"
complete -c zap -n __zap_needs_cmd -o Qi -d "Show installed package details"

# Global modifiers
complete -c zap -s h -l help -d "Show help"
complete -c zap -s v -l version -d "Show version"
complete -c zap -s a -l aur -d "Restrict operation to AUR"
complete -c zap -l repo -d "Restrict operation to official repositories"
complete -c zap -l appimage -d "Restrict operation to AppImages"
complete -c zap -l devel -d "Check -git/-vcs development packages"
complete -c zap -l nodevel -d "Skip -git/-vcs upstream checks"
complete -c zap -l refresh-index -d "Force conditional refresh of mmap AUR index"
complete -c zap -l no-tmpfs -d "Disable RAM-guarded /tmp/zap-build BUILDDIR"
complete -c zap -l no-fast-pkg -d "Keep default PKGEXT compression"
complete -c zap -l ccache -d "Enable ccache during makepkg builds"
complete -c zap -l sccache -d "Enable sccache RUSTC_WRAPPER during builds"
complete -c zap -l mold -d "Link with mold during makepkg builds"
complete -c zap -l needed -d "Do not reinstall up-to-date targets"
complete -c zap -l noconfirm -d "Skip standard pacman confirmation prompts"
complete -c zap -l clean -d "Remove unneeded orphaned dependencies"
complete -c zap -l timings -d "Print internal millisecond phase timings"

# AppImage subcommands
complete -c zap -n __zap_app_needs_sub -a "search" -d "Search AppImageHub catalog"
complete -c zap -n __zap_app_needs_sub -a "install" -d "Install AppImage (file, URL, gh:owner/repo, Hub name)"
complete -c zap -n __zap_app_needs_sub -a "list" -d "List managed AppImages"
complete -c zap -n __zap_app_needs_sub -a "info" -d "Show managed AppImage metadata"
complete -c zap -n __zap_app_needs_sub -a "update" -d "Update managed AppImages"
complete -c zap -n __zap_app_needs_sub -a "remove" -d "Uninstall managed AppImage & desktop integration"
complete -c zap -n __zap_app_needs_sub -a "sync" -d "Refresh cached AppImageHub feed.json"
complete -c zap -n __zap_app_needs_sub -a "doctor" -d "Check FUSE2/FUSE3, PATH & unsquashfs readiness"

complete -c zap -n "__zap_using_app; and __fish_seen_subcommand_from info remove update" -a "(__zap_appimages)"
complete -c zap -n "__zap_using_app; and __fish_seen_subcommand_from install" -F

# Package name completions for pacman/AUR ops
complete -c zap -n "not __zap_using_app; and string match -rq -- '^-(R|Qi|Ql|Qs)' (commandline -opc)[2]" -a "(__zap_installed_pkgs)"
complete -c zap -n "not __zap_using_app; and string match -rq -- '^-(S|Si|Sp)' (commandline -opc)[2]" -a "(__zap_sync_pkgs)"
