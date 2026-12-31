# zap-next — Project & Agent Engineering Guide

`zap-next` (`zap`) is a standalone all-in-one Arch Linux package manager (official `pacman`/`libalpm` repositories + AUR + user-local AppImages) written in **Zig 0.17**.

## Core Invariants
- **State isolation:** AUR build trees, verified snapshots, and package archives live under `~/.zap`; binary `mmap` metadata indexes live under `$XDG_CACHE_HOME/zap` (`~/.cache/zap`); configuration lives under `$XDG_CONFIG_HOME/zap/zap.conf`; managed AppImages live under `$XDG_DATA_HOME/zap/appimages` with `~/.local/bin` symlinks and `~/.local/share/applications/zap-*.desktop` launchers.
- **Privilege & trust boundary:** Never execute `makepkg` as `root` (`geteuid() == 0`). Never `source` or execute untrusted `PKGBUILD` scripts or AppImage runtimes merely to inspect metadata (`.SRCINFO` and ELF64 `.upd_info`/SquashFS offsets are parsed in pure Zig). Never interpolate user input into `sh -c`; always pass explicit `argv` arrays.
- **Non-destructive build acceleration:** Never modify `/etc/makepkg.conf` or `/etc/pacman.conf`. All build overrides (`PKGEXT='.pkg.tar'`, RAM-guarded `/tmp/zap-build`, optional `ccache`/`sccache`/`mold`) are applied strictly through a scoped overlay config.
- **Zero-blocking queries:** `-Ss`, `-Si`, and `-Sp` read `alpm.idx` and `aur.idx` via `mmap` and spawn a kernel-`flock`ed background sync (`--bg-refresh-index`) when the TTL expires.

## Style & Validation
- `TitleCase.zig` for single-type modules (`const Foo = @This();`), `snake_case.zig` for namespaces.
- Always run before committing:
  ```sh
  zig fmt build.zig build.zig.zon src
  zig build test
  zig build -Doptimize=ReleaseFast
  sh tests/cli_offline.sh ./zig-out/bin/zap
  ```
