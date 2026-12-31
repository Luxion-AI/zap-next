<div align="center">

# ⚡ zap-next (`zap`)

**Ultra-fast all-in-one Arch Linux package manager — Official Repositories (`libalpm`) · AUR · AppImage — written in Zig 0.17.**

Engineered with **dual memory-mapped binary indexes (`mmap`)**, **256-bit SIMD `@Vector(32, u8)` multi-word search**, **stale-while-revalidate background sync**, **zero-execution ELF64 AppImage inspection**, and **full backward compatibility with `pacman`, `paru`, and `yay`**.

[![Zig](https://img.shields.io/badge/Zig-0.17.1-f7a41d?style=flat-square&logo=zig&logoColor=white)](https://ziglang.org/)
[![Arch Linux](https://img.shields.io/badge/Arch_%2F_CachyOS-libalpm_16-1793d1?style=flat-square&logo=archlinux&logoColor=white)](https://archlinux.org/)
[![All-in-One](https://img.shields.io/badge/All--in--One-Pacman_%C2%B7_AUR_%C2%B7_AppImage-a6e3a1?style=flat-square)](#unified-cli-reference)
[![Wibu-Shell](https://img.shields.io/badge/Desktop-Wibu--Shell_Ready-89dceb?style=flat-square)](https://github.com/Luxion-AI/wibu-shell)
[![License](https://img.shields.io/badge/License-MIT-blue?style=flat-square)](LICENSE)

</div>

---

## Why `zap-next`?

Most AUR helpers (`paru`, `yay`) are already fast at CPU parsing—their real wall-clock latency comes from **network RPC round-trips on every search**, **gunzipping `/var/lib/pacman/sync/*.db` tarballs on every invocation (~170 ms)**, and **`zstd -9` recompression during local `makepkg` builds**.

`zap-next` eliminates all three bottlenecks in a **~2.4 MiB stripped native binary**:

1. **Dual `mmap` Binary Indexes (`0.08 ms` startup):**
   - `alpm.idx`: stat-fingerprinted over `/var/lib/pacman/local`, `/var/log/pacman.log`, and every configured repo in `/etc/pacman.conf` (`cachyos*`, `core`, `extra`, `multilib`). Automatically invalidates the instant *any* `pacman`, `paru`, `yay`, or `zap` transaction runs.
   - `aur.idx`: compact aligned binary index + open-addressed FNV-1a hash table built from Arch's official `packages-meta-ext-v1.json.gz` dump via `zlib-ng`, scanned with 32-byte `@Vector(32, u8)` SIMD instructions.
2. **Stale-While-Revalidate + Kernel `flock`:** Searches (`-Ss`, `-Si`, `-Sp`) **never block** waiting for metadata downloads. When the index TTL expires, `zap` answers in milliseconds from `mmap` and spawns a detached, idle-priority background sync (`zap --bg-refresh-index`).
3. **Scoped Non-Destructive Build Accelerators:** Generates an isolated overlay (`~/.cache/zap/makepkg.zap.conf`) enabling `PKGEXT='.pkg.tar'` (skipping pointless local `zstd -9` compression) and RAM-guarded `/tmp/zap-build` (`tmpfs` when free `/tmp >= 3 GiB` and `MemAvailable >= 4 GiB`, with built-in giant-package exclusions for `chromium`/`electron`/`llvm`/`linux`) **without ever modifying `/etc/makepkg.conf`**.
4. **Seamless `paru` / `yay` Drop-In Migration:** Preserves `explicit`/`dependency` install reasons, epochs (`1:...`), split packages, VCS packages (`-git`, `-hg`, `-svn`, etc.), `IgnorePkg`, `/etc/paru.conf` settings, and **imports git-tracked `PKGBUILD` baselines from `~/.cache/paru/clone` & `~/.cache/yay`** via `git ls-files -z` so your very first upgrade shows a clean diff instead of a raw file dump.
5. **First-Class User-Local AppImage Manager:** Search AppImageHub, install from local files, URLs, or `gh:owner/repo`, inspect Type 2 ELF64 `.upd_info` (`gh-releases-zsync`) in pure Zig **without executing untrusted binaries**, auto-integrate `~/.local/bin` symlinks + `.desktop` launchers + icons, and upgrade AppImages alongside `zap -Syu`.

---

## Verified Benchmarks (`zap` vs `paru v2.2.1`)

Measured head-to-head on **CachyOS Linux (`x86_64_v3`, 12 cores, NVMe btrfs, 7 active sync repos, 41 installed foreign packages)** — median of 5 runs via [`bench/compare.sh`](bench/compare.sh):

| Operation | `zap` (median) | `paru v2.2.1` (median) | Speedup |
| :--- | ---: | ---: | ---: |
| `zap -Ss wayland` *(merged 7 repos + AUR)* | **49 ms** | 3,031 ms | **61.8× faster** |
| `zap -Qua` *(41 foreign pkgs, `<5m` fresh `mmap`)* | **26 ms** | 1,491 ms | **57.3× faster** |
| `zap -Si aur/yay` *(package metadata)* | **24 ms** | 1,133 ms | **47.2× faster** |
| `zap -Ss screen recorder` *(multi-word AND)* | **83 ms** | 2,978 ms | **35.9× faster** |
| `zap -Ss ripgrep` *(merged 7 repos + AUR)* | **81 ms** | 2,768 ms | **34.2× faster** |
| `zap -Ss neovim` *(merged 7 repos + AUR)* | **132 ms** | 3,401 ms | **25.8× faster** |
| `zap -Qua` *(live real-time batched RPC)* | **1,316 ms** | 3,518 ms | **2.7× faster** |

Internal phase breakdown (`zap --timings -Ss ripgrep`):
- `alpm_cache_mmap`: **`0.09 ms`**
- `repo_simd_search` *(all 7 official repos)*: **`8.41 ms`**
- `aur_index_fresh_mmap`: **`0.09 ms`**
- `aur_index_simd_search` *(125,000+ AUR packages)*: **`40.93 ms`**

---

## Architecture

```mermaid
flowchart LR
    CLI["zap CLI<br/>(Args.zig + main.zig)"] --> CFG["Config.zig<br/>(pacman.conf + paru.conf + zap.conf)"]
    CLI -->|"-Ss / -Si / -Sp / -Qu"| AC["AlpmCache.zig<br/>(stat-coherent mmap alpm.idx)"]
    CLI -->|"-Ss / -Si / -Sp / -Qua"| AI["AurIndex.zig<br/>(SIMD mmap aur.idx + flock bg sync)"]
    CLI -->|"-S / -Syu / -Sua"| PAC["Pacman.zig + Alpm.zig<br/>(libalpm 16 + PKGBUILD diff review)"]
    CLI -->|"-R / -Q / -F / -U"| PAS["pacman passthrough<br/>(tcsetpgrp + sudo/doas)"]
    CLI -->|"zap app * / gh:o/r"| APP["AppImage.zig<br/>(Pure-Zig ELF64 + Desktop + Hub)"]

    AI -->|"ETag 304 + zlib-ng"| HTTP["http.zig + curl_shim.c<br/>(libcurl HTTP/2 multi)"]
    PAC -->|"scoped overlay"| OVL["BuildOverlay.zig<br/>(PKGEXT=.pkg.tar + RAM-guarded tmpfs)"]
    PAC -->|"git ls-files -z"| LEG["Legacy Baseline Import<br/>(~/.cache/paru/clone & ~/.cache/yay)"]
    APP --> ELF["Elf.zig<br/>(Type 2 .upd_info & SquashFS offset)"]
    APP --> DESK["Desktop.zig<br/>(~/.local/bin + .desktop + icons)"]
```

---

## Installation

### Prerequisites (Arch Linux / CachyOS)

```sh
sudo pacman -S --needed base-devel git zig curl zlib pacman
# Optional: AppImage zero-exec extraction & build accelerators
sudo pacman -S --needed fuse2 fuse3 squashfs-tools ccache sccache mold
```

### Option 1: One-Line Installer (User + Optional System-Wide via Polkit)

```sh
git clone https://github.com/Luxion-AI/zap-next.git ~/Projects/zap
cd ~/Projects/zap
./install.sh --system
```

What `./install.sh --system` sets up:
- `~/.local/bin/zap` & `/usr/local/bin/zap` *(elevated cleanly via graphical Polkit `pkexec` or `sudo`)*
- Shell completions for **Fish**, **Zsh**, and **Bash** *(both user and `/usr/share`)*
- Default configuration at `~/.config/zap/zap.conf`
- File-manager `.AppImage` handler (`zap-appimage-installer.desktop`) and app-launcher shortcut **`Zap Packages`** (`zap-packages.desktop`, distinct from OWASP ZAP)
- `man zap` manual page (`~/.local/share/man/man1/zap.1` & `/usr/local/share/man/man1/zap.1`)
- Hourly idle-priority `systemd --user` background timer (`zap-index-sync.timer`)

### Option 2: Native Arch Package (`PKGBUILD`)

```sh
cd ~/Projects/zap/packaging
makepkg -si
systemctl --user enable --now zap-index-sync.timer
```

---

## Unified CLI Reference

### Pacman + AUR Operations (`paru` / `yay` Compatible)

```sh
zap                             # Full upgrade: official repos + AUR + managed AppImages
zap neovim                      # Interactive bottom-up search & install (`1-3 ^2`, `all`)
zap browse [--repo|--aur]       # Live fzf TUI browser with instant `zap -Si` preview pane
zap -S ripgrep bat              # Install from official repos or AUR automatically
zap -S extra/ripgrep aur/yay    # Explicit repo/pkg or aur/pkg targeting
zap -Ss screen recorder         # Instant multi-word SIMD search with inline match highlighting
zap -Ss --sort=votes --limit=10 zig  # Sort by relevance|votes|pop|name|recent, cap count
zap -Ss --json ripgrep          # Machine-readable JSON (also on -Qu/-Qua/-Qur, app list, stats)
zap -Si aur/paru-bin            # Full metadata: deps, provides, licenses, dates & OOD/orphan status
zap -Sp spotify                 # Recursive color-coded dependency tree
zap -Syu --dry-run              # Grouped upgrade preview with [CORE] reboot advisory
zap -Sua                        # Upgrade AUR packages only (--devel | --nodevel)
zap -Qu / zap -Qua / zap -Qur   # List all / AUR-only / repo-only pending updates (Waybar-safe exit codes)
zap -Qma                        # Audit foreign pkgs (AUR-tracked vs local non-AUR, OOD, orphan)
zap -Bi [dir] [--chroot]        # Build local PKGBUILD (scoped overlay or clean makechrootpkg)
zap downgrade <pkg> [--json]    # Interactive rollback from /var/cache/pacman/pkg & ~/.zap/.build
zap news [--all|--mark-read]    # Arch Linux News RSS alerts (auto-checked before -Syu)
zap audit [--json|-q]           # Cross-check installed pkgs vs security.archlinux.org CVEs
zap -G yay / zap -Gp yay        # Download snapshot or print PKGBUILD (auto-bat syntax highlight)
zap -Gw yay / zap open yay      # Open AUR package page in default browser
zap -Yc / -Sc / -Scc            # Remove orphans / clean pacman and zap caches
zap stats (-Ps)                 # System package dashboard & Top 10 largest packages
zap doctor                      # Full health audit (repos, indexes, tmpfs, FUSE, tools, timer)
zap config                      # Show effective merged pacman/paru/zap configuration
zap -Rns <pkg> / zap -Qm        # Transparent pacman passthrough
```

### Built-In AppImage Package Manager

```sh
zap app doctor                              # Verify FUSE2/FUSE3, ~/.local/bin PATH & broken links
zap app sync                                # Cache AppImageHub catalog (ETag conditional)
zap app search obsidian                     # Search cached AppImageHub catalog
zap app install gh:obsidianmd/obsidian-releases   # Install latest x86_64 AppImage from GitHub Releases
zap app install ./MyApp.AppImage            # Streaming copy + desktop integration (low RAM)
zap -S gh:owner/repo                        # Works directly from `-S` too! (SHA-256 + zsync delta)
zap app list [--json | -q]                  # Aligned table of managed AppImages + total size
zap app info obsidian-releases              # Show SHA-256, backup version & ELF .upd_info
zap app run obsidian-releases [args...]     # Launch managed AppImage directly
zap app update                              # Check GitHub ETag / ELF .upd_info, zsync delta & SHA-256
zap app rollback obsidian-releases          # Atomically swap back to previous .AppImage.bak
zap app remove obsidian-releases            # Cleanly remove binary, backup, symlink, .desktop & icon
```

### AI Agent Skill Manager (`Luxion-AI/zap-skills` + NVIDIA SkillSpector)

```sh
zap skill sync                              # Fetch SkillSpector-verified index.json (HTTPS + ETag)
zap skill search zap                        # Search verified mirror catalog
zap skill install zap-arch-ops              # Verify SHA-256, scan, review SKILL.md & symlink
zap skill install ./my-skill --target=all   # Install local skill folder to agents/gemini/claude
zap skill scan zap-arch-ops                 # Built-in static scan (+ SkillSpector if installed)
zap skill list [--json | -q]                # Table of installed skills & scan status
zap skill update / rollback <id> / remove   # Atomic update, .bak rollback, or clean uninstall
zap skill doctor                            # Audit mirror cache, symlinks & SkillSpector
```

---

## Configuration (`~/.config/zap/zap.conf`)

`zap` automatically inherits `/etc/pacman.conf` (`IgnorePkg`, `Include`, custom repository precedence) and existing `/etc/paru.conf` / `~/.config/paru/paru.conf` preferences (`Devel`, `Sudo`), then applies `~/.config/zap/zap.conf`:

```ini
[options]
FastPkgExt = true          # Scoped PKGEXT='.pkg.tar' for fast local AUR installs
UseTmpfs = true            # Compile in /tmp/zap-build when RAM & /tmp thresholds pass
TmpfsMinFreeMiB = 3072     # Minimum free /tmp space required for tmpfs builds
RamMinAvailMiB = 4096      # Minimum MemAvailable required for tmpfs builds
DiskBuildPackages =        # Extra large packages forced onto NVMe disk cache
UseCcache = false          # Opt-in ccache (--ccache)
UseSccache = false         # Opt-in sccache RUSTC_WRAPPER (--sccache)
UseMold = false            # Opt-in mold linker (--mold)
Devel = true               # Track -git/-hg/-svn/-bzr/-darcs/-cvs/-fossil packages
AppImageUpgrade = true     # Include managed AppImages during `zap` / `zap -Syu`
SkillIndexUrl = https://raw.githubusercontent.com/Luxion-AI/zap-skills/main/index.json
SkillTargets = auto        # auto | agents | gemini | claude | all (comma-separated)
# SkillPublicKey = <64-hex Ed25519 public key>
# RequireSkillSignature = false
CacheTtlSeconds = 3600     # Background stale-while-revalidate interval
SudoBin = sudo             # Privilege helper (sudo or doas)
```

---

## Native Wibu-Shell Desktop Integration

`zap-next` integrates out of the box with **[Wibu-Shell](https://github.com/Luxion-AI/wibu-shell)**:
- **Top Bar Updates Engine (`wibud`):** Uses `zap -Qua` (`26 ms`) and `zap -Qur` fallback for instant, zero-root update telemetry.
- **2.5D Omni-Search Launcher (`Mod+Space`):**
  - Type `zap:<query>` or `pkg:<query>` to launch `zap`'s interactive Official + AUR + AppImage installer directly in Alacritty.
  - Type `app:<query>` (or empty `app:`) to search AppImageHub or list managed AppImages via `zap app`.
  - Type `aur:<query>` to search AUR packages on the web, `> updates` to open the Updates popup, or `> upgrade` to run a full system upgrade.
- **One-Click System Upgrade (`wibu-setup upgrade-system`):** Automatically selects `zap -Syu` with core-package reboot advisories and desktop toast notifications.
- **Graphical Polkit Integration:** Works seamlessly with Wibu-Shell's built-in SekaiPop Polkit AuthenticationAgent for `--system` installs.

---

## Security & Trust Model

- **Never runs `makepkg` as `root`:** Refuses AUR builds when `geteuid() == 0`; privilege elevation is invoked exclusively for final `pacman` transactions.
- **Zero-execution metadata parsing:** `.SRCINFO` and AppImage Type 2 ELF64 headers (`.upd_info` & SquashFS offsets) are parsed in pure Zig without sourcing `PKGBUILD` bash scripts or executing untrusted AppImage runtimes (when `unsquashfs` is installed).
- **Mandatory `PKGBUILD` / diff review:** First-seen or modified AUR build files require interactive review before `makepkg` runs.
- **Path-traversal & argv hardening:** Strictly validates package bases and archive entries; external commands always use explicit `argv` arrays (never `sh -c` interpolation).

---

## Development & Testing

```sh
zig fmt --check build.zig build.zig.zon src
zig build test                              # Unit + integration + CLI tests (100% offline)
zig build -Doptimize=ReleaseFast            # Build stripped 1.9 MiB release binary
sh tests/cli_offline.sh ./zig-out/bin/zap   # Fake-pacman & isolated AppImage lifecycle suite
bash bench/compare.sh ./zig-out/bin/zap     # Head-to-head benchmark vs paru
```

---

## Credits & License

- **[zur](https://github.com/hspak/zur)** by **Hong Shick Pak (`hspak`)** *(MIT)* — foundational Zig 0.17 `libalpm`, `.SRCINFO`, snapshot validation, and `PKGBUILD` diff engine upon which `zap-next` is built.
- Inspired by the workflows and safety conventions of **[paru](https://github.com/Morganamilo/paru)**, **[yay](https://github.com/Jguer/yay)**, and **[zay](https://github.com/nihitdev/zay)**.

Licensed under the **MIT License**. See [LICENSE](LICENSE).
