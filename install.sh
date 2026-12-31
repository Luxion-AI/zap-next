#!/usr/bin/env bash
set -euo pipefail

REPO_URL="${ZAP_REPO_URL:-https://github.com/Luxion-AI/zap-next.git}"
DEFAULT_DIR="${ZAP_REPO_DIR:-$HOME/Projects/zap}"
BIN_DIR="${ZAP_BIN_DIR:-$HOME/.local/bin}"
CFG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}"
SYSTEM_WIDE=0
SYSTEM_ONLY=0
SKIP_BUILD=0

while [ $# -gt 0 ]; do
    case "$1" in
        --system) SYSTEM_WIDE=1; shift ;;
        --system-only) SYSTEM_WIDE=1; SYSTEM_ONLY=1; shift ;;
        --skip-build) SKIP_BUILD=1; shift ;;
        --prefix)
            if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                echo "error: --prefix requires a directory argument" >&2
                exit 2
            fi
            BIN_DIR="$2"
            shift 2
            ;;
        --prefix=*)
            BIN_DIR="${1#--prefix=}"
            if [ -z "$BIN_DIR" ]; then
                echo "error: --prefix requires a non-empty directory argument" >&2
                exit 2
            fi
            shift
            ;;
        -h|--help)
            cat <<'EOF'
zap-next installer (https://github.com/Luxion-AI/zap-next)

Usage:
  ./install.sh [--system | --system-only] [--skip-build] [--prefix <dir>]

Options:
  --system       Also install /usr/local/bin/zap & system-wide completions via Polkit (pkexec) or sudo
  --system-only  Install only /usr/local/bin/zap & system-wide assets (no duplicate ~/.local/bin/zap)
  --skip-build   Reuse existing zig-out/bin/zap binary
  --prefix <d>   User binary directory (default: ~/.local/bin)
EOF
            exit 0
            ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

ROOT=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    CAND="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [ -f "$CAND/build.zig" ]; then
        ROOT="$CAND"
    fi
fi

if [ -z "$ROOT" ]; then
    ROOT="$DEFAULT_DIR"
    if [ -d "$ROOT/.git" ]; then
        git -C "$ROOT" pull --ff-only
    else
        mkdir -p "$(dirname "$ROOT")"
        git clone "$REPO_URL" "$ROOT"
    fi
fi

if [ "$SKIP_BUILD" -eq 0 ]; then
    echo ":: Building zap (ReleaseFast)..."
    (cd "$ROOT" && zig build -Doptimize=ReleaseFast)
fi

BIN_SRC="$ROOT/zig-out/bin/zap"
if [ ! -x "$BIN_SRC" ]; then
    echo "error: missing binary $BIN_SRC" >&2
    exit 1
fi

ACTIVE_BIN="$BIN_DIR/zap"
if [ "$SYSTEM_ONLY" -eq 1 ]; then
    ACTIVE_BIN="/usr/local/bin/zap"
    echo ":: Configuring user config & background timer for $ACTIVE_BIN..."
    mkdir -p "$CFG_DIR/zap" "$CFG_DIR/systemd/user"
else
    echo ":: Installing user binary, completions, desktop entry, config & background timer..."
    mkdir -p \
        "$BIN_DIR" \
        "$CFG_DIR/zap" \
        "$CFG_DIR/fish/completions" \
        "$CFG_DIR/systemd/user" \
        "$DATA_DIR/zsh/site-functions" \
        "$DATA_DIR/bash-completion/completions" \
        "$DATA_DIR/applications" \
        "$DATA_DIR/man/man1"

    rm -f "$BIN_DIR/.zap.new"
    install -Dm755 "$BIN_SRC" "$BIN_DIR/.zap.new"
    mv -f "$BIN_DIR/.zap.new" "$BIN_DIR/zap"

    install -Dm644 "$ROOT/completions/zap.fish" "$CFG_DIR/fish/completions/zap.fish"
    install -Dm644 "$ROOT/completions/_zap" "$DATA_DIR/zsh/site-functions/_zap"
    install -Dm644 "$ROOT/completions/zap.bash" "$DATA_DIR/bash-completion/completions/zap"
    install -Dm644 "$ROOT/packaging/desktop/zap-appimage-installer.desktop" "$DATA_DIR/applications/zap-appimage-installer.desktop"
    install -Dm644 "$ROOT/packaging/desktop/zap-packages.desktop" "$DATA_DIR/applications/zap-packages.desktop"
    install -Dm644 "$ROOT/docs/zap.1" "$DATA_DIR/man/man1/zap.1"
fi

ZAP_BIN_TARGET="$ACTIVE_BIN" awk '
    BEGIN { pat = "%h/.local/bin/zap"; rep = ENVIRON["ZAP_BIN_TARGET"] }
    {
        out = ""
        line = $0
        while ((idx = index(line, pat)) > 0) {
            out = out substr(line, 1, idx - 1) rep
            line = substr(line, idx + length(pat))
        }
        print out line
    }
' "$ROOT/packaging/systemd/zap-index-sync.service" > "$CFG_DIR/systemd/user/zap-index-sync.service"
install -Dm644 "$ROOT/packaging/systemd/zap-index-sync.timer" "$CFG_DIR/systemd/user/zap-index-sync.timer"

if [ ! -f "$CFG_DIR/zap/zap.conf" ]; then
    install -Dm644 "$ROOT/packaging/zap.conf.example" "$CFG_DIR/zap/zap.conf"
fi

if [ "$SYSTEM_ONLY" -eq 0 ] && command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$DATA_DIR/applications" >/dev/null 2>&1 || true
fi

if [ "$SYSTEM_WIDE" -eq 1 ]; then
    echo ":: Installing system-wide /usr/local/bin/zap, completions, desktop entries & man page..."
    ELEVATE="sudo"
    if command -v pkexec >/dev/null 2>&1 && [ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]; then
        ELEVATE="pkexec"
    fi
    "$ELEVATE" sh -c '
        bin_src="$1"
        root="$2"
        install -Dm755 "$bin_src" /usr/local/bin/.zap.new &&
        mv -f /usr/local/bin/.zap.new /usr/local/bin/zap &&
        install -Dm644 "$root/completions/zap.fish" /usr/share/fish/vendor_completions.d/zap.fish &&
        install -Dm644 "$root/completions/_zap" /usr/share/zsh/site-functions/_zap &&
        install -Dm644 "$root/completions/zap.bash" /usr/share/bash-completion/completions/zap &&
        install -Dm644 "$root/packaging/desktop/zap-appimage-installer.desktop" /usr/share/applications/zap-appimage-installer.desktop &&
        install -Dm644 "$root/packaging/desktop/zap-packages.desktop" /usr/share/applications/zap-packages.desktop &&
        install -Dm644 "$root/docs/zap.1" /usr/local/share/man/man1/zap.1 &&
        if command -v update-desktop-database >/dev/null 2>&1; then update-desktop-database /usr/share/applications >/dev/null 2>&1 || true; fi
    ' _ "$BIN_SRC" "$ROOT"
fi

if command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload >/dev/null 2>&1; then
    systemctl --user enable --now zap-index-sync.timer >/dev/null 2>&1 || true
fi

echo ":: zap installed cleanly! ($( "$ACTIVE_BIN" --version ))"
