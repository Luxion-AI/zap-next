# Fish shell completions for zap (zap-next v0.5.5: pacman + AUR + AppImage + Agent Skills)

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

function __zap_using_skill
    set -l cmd (commandline -opc)
    test (count $cmd) -ge 2; and contains -- $cmd[2] skill skills
end

function __zap_skill_needs_sub
    set -l cmd (commandline -opc)
    test (count $cmd) -eq 2; and contains -- $cmd[2] skill skills
end

function __zap_skills
    if test -f "$HOME/.local/share/zap/skills.json"
        string match -rg '"id":\s*"([^"]+)"' < "$HOME/.local/share/zap/skills.json"
    end
end

function __zap_app_needs_sub
    set -l cmd (commandline -opc)
    test (count $cmd) -eq 2; and contains -- $cmd[2] app appimage
end

complete -c zap -f

# Friendly top-level subcommands
complete -c zap -n __zap_needs_cmd -a "app" -d "Manage user-local AppImages"
complete -c zap -n __zap_needs_cmd -a "skill" -d "Manage SkillSpector-verified AI agent skills"
complete -c zap -n __zap_needs_cmd -a "browse" -d "Interactive fzf TUI browser across repos, AUR & AppImages"
complete -c zap -n __zap_needs_cmd -a "stats" -d "Package dashboard & Top 10 largest packages"
complete -c zap -n __zap_needs_cmd -a "doctor" -d "Check repos, mmap indexes, tmpfs, FUSE & timer health"
complete -c zap -n __zap_needs_cmd -a "config" -d "Show effective pacman/paru/zap configuration"
complete -c zap -n __zap_needs_cmd -a "open" -d "Open package AUR page in default browser"
complete -c zap -n __zap_needs_cmd -a "news" -d "Show Arch Linux News & manual intervention alerts"
complete -c zap -n __zap_needs_cmd -a "downgrade" -d "Rollback package from local pacman/zap caches"
complete -c zap -n __zap_needs_cmd -a "audit" -d "Check installed packages vs Arch CVE tracker"

# Pacman/AUR operations
complete -c zap -n __zap_needs_cmd -s S -d "Install packages from official repos, AUR, or AppImage"
complete -c zap -n __zap_needs_cmd -o Ss -d "Multi-word SIMD search across repos, AUR & AppImageHub"
complete -c zap -n __zap_needs_cmd -o Si -d "Show full package metadata & dates"
complete -c zap -n __zap_needs_cmd -o Sp -d "Print recursive color-coded dependency tree"
complete -c zap -n __zap_needs_cmd -o Syu -d "Upgrade official repos, AUR, and managed AppImages"
complete -c zap -n __zap_needs_cmd -o Syua -d "Upgrade official repos, AUR, and managed AppImages"
complete -c zap -n __zap_needs_cmd -o Sua -d "Upgrade AUR packages only"
complete -c zap -n __zap_needs_cmd -o Qu -d "List pending official and AUR updates"
complete -c zap -n __zap_needs_cmd -o Qua -d "List pending AUR updates"
complete -c zap -n __zap_needs_cmd -o Qur -d "List pending official repo updates"
complete -c zap -n __zap_needs_cmd -o Qma -d "Audit foreign packages (AUR-tracked vs local-only)"
complete -c zap -n __zap_needs_cmd -o Bi -d "Build & install local PKGBUILD directory"
complete -c zap -n __zap_needs_cmd -o Ps -d "Package dashboard & Top 10 largest packages"
complete -c zap -n __zap_needs_cmd -o Yc -d "Remove unneeded orphaned dependencies"
complete -c zap -n __zap_needs_cmd -o Sc -d "Clean package & temporary zap caches"
complete -c zap -n __zap_needs_cmd -o Scc -d "Clean all package & zap index caches"
complete -c zap -n __zap_needs_cmd -s G -d "Download AUR PKGBUILD snapshot"
complete -c zap -n __zap_needs_cmd -o Gp -d "Print AUR PKGBUILD (bat syntax highlighted on TTY)"
complete -c zap -n __zap_needs_cmd -o Gw -d "Open package AUR page in browser"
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
complete -c zap -s q -l quiet -d "Print bare package names"
complete -c zap -l json -d "Emit machine-readable JSON"
complete -c zap -l deep -d "Force full recursive disk-size walk in zap stats"
complete -c zap -l dry-run -d "Preview upgrade plan with [CORE] badges"
complete -c zap -l raw -d "Disable bat highlighting for -Gp"
complete -c zap -l sort -x -a "relevance votes pop name recent" -d "Sort AUR search results"
complete -c zap -s n -l limit -x -d "Limit AUR search results"
complete -c zap -l devel -d "Check -git/-vcs development packages"
complete -c zap -l nodevel -d "Skip -git/-vcs upstream checks"
complete -c zap -l refresh-index -d "Force conditional refresh of mmap AUR index"
complete -c zap -l no-tmpfs -d "Disable RAM-guarded /tmp/zap-build BUILDDIR"
complete -c zap -l no-fast-pkg -d "Keep default PKGEXT compression"
complete -c zap -l ccache -d "Enable ccache during makepkg builds"
complete -c zap -l sccache -d "Enable sccache RUSTC_WRAPPER during builds"
complete -c zap -l mold -d "Link with mold during makepkg builds"
complete -c zap -l chroot -d "Build local PKGBUILD in clean chroot (makechrootpkg)"
complete -c zap -l all -d "Show all news items including already read"
complete -c zap -l mark-read -d "Mark current Arch News items as read"
complete -c zap -l needed -d "Do not reinstall up-to-date targets"
complete -c zap -l noconfirm -d "Skip standard pacman confirmation prompts"
complete -c zap -l clean -d "Remove unneeded orphaned dependencies"
complete -c zap -l timings -d "Print internal millisecond phase timings"

# AppImage subcommands
complete -c zap -n __zap_app_needs_sub -a "search" -d "Search AppImageHub catalog"
complete -c zap -n __zap_app_needs_sub -a "install" -d "Install AppImage (file, URL, gh:owner/repo, Hub name)"
complete -c zap -n __zap_app_needs_sub -a "list" -d "List managed AppImages (table / --json / -q)"
complete -c zap -n __zap_app_needs_sub -a "info" -d "Show managed AppImage metadata"
complete -c zap -n __zap_app_needs_sub -a "run" -d "Launch managed AppImage directly"
complete -c zap -n __zap_app_needs_sub -a "update" -d "Update managed AppImages"
complete -c zap -n __zap_app_needs_sub -a "rollback" -d "Swap AppImage back to previous .bak version"
complete -c zap -n __zap_app_needs_sub -a "remove" -d "Uninstall managed AppImage & desktop integration"
complete -c zap -n __zap_app_needs_sub -a "sync" -d "Refresh cached AppImageHub feed.json"
complete -c zap -n __zap_app_needs_sub -a "doctor" -d "Check FUSE2/FUSE3, PATH & unsquashfs readiness"

complete -c zap -n "__zap_using_app; and __fish_seen_subcommand_from info run remove update rollback" -a "(__zap_appimages)"
complete -c zap -n "__zap_using_app; and __fish_seen_subcommand_from install" -F

# Agent skill subcommands
complete -c zap -n __zap_skill_needs_sub -a "sync" -d "Fetch verified skills mirror index.json"
complete -c zap -n __zap_skill_needs_sub -a "search" -d "Search verified skills mirror"
complete -c zap -n __zap_skill_needs_sub -a "install" -d "Install skill from mirror or local folder"
complete -c zap -n __zap_skill_needs_sub -a "list" -d "List installed agent skills"
complete -c zap -n __zap_skill_needs_sub -a "info" -d "Inspect installed skill metadata"
complete -c zap -n __zap_skill_needs_sub -a "scan" -d "Run static scan + optional SkillSpector"
complete -c zap -n __zap_skill_needs_sub -a "update" -d "Update managed skills from mirror"
complete -c zap -n __zap_skill_needs_sub -a "rollback" -d "Swap skill back to .bak version"
complete -c zap -n __zap_skill_needs_sub -a "remove" -d "Remove skill & zap-managed symlinks"
complete -c zap -n __zap_skill_needs_sub -a "targets" -d "Show auto-detected & supported agent harnesses"
complete -c zap -n __zap_skill_needs_sub -a "link" -d "Link installed skills to detected or requested harnesses"
complete -c zap -n __zap_skill_needs_sub -a "unlink" -d "Remove zap-managed symlinks for a target harness"
complete -c zap -n __zap_skill_needs_sub -a "doctor" -d "Audit skill mirror, store & SkillSpector"
complete -c zap -n __zap_using_skill -l target -x -a "auto all agents antigravity gemini opencode claude codex cursor windsurf cline roo copilot goose amp factory kiro trae qwen continue" -d "Target agent skill directories"
complete -c zap -n __zap_using_skill -l skip-review -d "Skip SKILL.md confirmation prompt"
complete -c zap -n "__zap_using_skill; and __fish_seen_subcommand_from info scan update rollback remove link unlink" -a "(__zap_skills)"

# Package name completions for pacman/AUR ops
complete -c zap -n "not __zap_using_app; and string match -rq -- '^-(R|Qi|Ql|Qs)' (commandline -opc)[2]" -a "(__zap_installed_pkgs)"
complete -c zap -n "not __zap_using_app; and string match -rq -- '^-(S|Si|Sp)' (commandline -opc)[2]" -a "(__zap_sync_pkgs)"
