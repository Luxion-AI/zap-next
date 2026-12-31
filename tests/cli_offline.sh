#!/bin/sh
set -eu

ZAP="${1:-./zig-out/bin/zap}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/home/.local/bin" "$TMP/bin" "$TMP/cache" "$TMP/config" "$TMP/data"
cat > "$TMP/bin/sudo" <<'EOF'
#!/bin/sh
echo "FAKE_SUDO:$*"
exec "$@"
EOF
chmod +x "$TMP/bin/sudo"

cat > "$TMP/bin/pacman" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-Qdtq" ]; then
    exit 1
fi
echo "FAKE_PACMAN:$*"
exit 0
EOF
chmod +x "$TMP/bin/pacman"

export HOME="$TMP/home"
export XDG_CACHE_HOME="$TMP/cache"
export XDG_CONFIG_HOME="$TMP/config"
export XDG_DATA_HOME="$TMP/data"
export PATH="$TMP/bin:$HOME/.local/bin:$PATH"
export NO_COLOR=1

# 1. --help and --version
"$ZAP" --help | grep -q "All-in-One Arch Linux Package Manager"
"$ZAP" --version | grep -qE '^zap [0-9]+\.[0-9]+\.[0-9]+'

# 1b. v0.2.0 doctor, stats & config run cleanly
"$ZAP" doctor | grep -q "zap Doctor"
"$ZAP" config | grep -q "Effective Configuration"
"$ZAP" stats --json | grep -q '"installed":'

# 2. Invalid flag rejected cleanly
if "$ZAP" --definitely-unknown-flag 2>/dev/null; then
    echo "FAIL: expected nonzero exit for unknown flag" >&2
    exit 1
fi

# 3. pacman passthrough (-Rns)
OUT="$("$ZAP" -Rns demo-pkg)"
echo "$OUT" | grep -q "FAKE_PACMAN:-Rns demo-pkg"

# 4. repo/pkg install target routed cleanly to pacman
OUT2="$("$ZAP" -S extra/ripgrep)"
echo "$OUT2" | grep -q "FAKE_PACMAN:-S extra/ripgrep"

# 4b. Safety: -R --print never invokes sudo; -Sy <pkg> prints partial-upgrade warning
OUT_H="$("$ZAP" -R --print demo-pkg)"
if echo "$OUT_H" | grep -q "FAKE_SUDO"; then
    echo "FAIL: -R --print must never invoke sudo" >&2
    exit 1
fi
if "$ZAP" -Sy demo-pkg < /dev/null 2>&1 | grep -q "FAKE_SUDO"; then
    echo "FAIL: non-interactive -Sy <pkg> must abort safely" >&2
    exit 1
fi
("$ZAP" -Sy demo-pkg < /dev/null 2>&1 || true) | grep -q "Partial upgrade detected"
# Verify -Yc --dry-run runs safely without invoking sudo/pacman -Rns
OUT_YC="$("$ZAP" -Yc --dry-run 2>&1)"
if echo "$OUT_YC" | grep -q "FAKE_SUDO"; then
    echo "FAIL: -Yc --dry-run must never invoke sudo" >&2
    exit 1
fi

# 5. yay -Yc / --clean orphan cleanup with 0 orphans
"$ZAP" -Yc 2>&1 | grep -q "No orphaned packages to remove"

# 6. -Sc --aur cleans temp cache cleanly
"$ZAP" -Sc --aur 2>&1 | grep -q "Cleaned temporary zap build cache"

# 7. AppImage doctor & empty list
"$ZAP" app doctor | grep -q "FUSE2 / FUSE3"
"$ZAP" app list | grep -q "No zap-managed AppImages installed."

# 8. End-to-end AppImage lifecycle (local install -> list -> info -> remove) inside isolated $TMP
cat > "$TMP/DemoApp.AppImage" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "--appimage-extract" ]; then
    mkdir -p squashfs-root
    cat > squashfs-root/demo.desktop <<'DESK'
[Desktop Entry]
Type=Application
Name=Demo Safe App
Exec=demo
Icon=demo
Categories=Utility;
DESK
    printf '\x89PNG\r\n\x1a\n' > squashfs-root/.DirIcon
    exit 0
fi
echo "DEMO_RUNNING"
EOF
chmod +x "$TMP/DemoApp.AppImage"

"$ZAP" app install "$TMP/DemoApp.AppImage" 2>/dev/null
"$ZAP" app list | grep -q "demoapp"
"$ZAP" app list --json | grep -q '"id": "demoapp"'
"$ZAP" app run demoapp | grep -q "DEMO_RUNNING"
"$ZAP" app info demoapp | grep -q "Demo Safe App"
test -L "$HOME/.local/bin/demoapp"
test -f "$XDG_DATA_HOME/applications/zap-demoapp.desktop"
grep -q "X-Zap-Managed=true" "$XDG_DATA_HOME/applications/zap-demoapp.desktop"
"$HOME/.local/bin/demoapp" | grep -q "DEMO_RUNNING"
# Re-install creates a .bak rollback point; rollback swaps cleanly back
"$ZAP" app install "$TMP/DemoApp.AppImage" 2>/dev/null
"$ZAP" app rollback demoapp 2>&1 | grep -q "Rolled back AppImage demoapp"
"$ZAP" app remove demoapp 2>/dev/null
test ! -e "$HOME/.local/bin/demoapp"
test ! -e "$XDG_DATA_HOME/applications/zap-demoapp.desktop"
test ! -e "$XDG_DATA_HOME/zap/appimages/demoapp.AppImage.bak"
"$ZAP" app list | grep -q "No zap-managed AppImages installed."

# 8b. Downgrade JSON mode handles missing package cleanly
"$ZAP" downgrade nonexistent-zap-test-pkg --json | grep -q '^\[\]$'

# 8c. Help advertises v0.5.0 news, downgrade, audit, rollback, and skill commands
"$ZAP" --help | grep -q "zap audit"
"$ZAP" --help | grep -q "zap news"
"$ZAP" --help | grep -q "zap downgrade"
"$ZAP" --help | grep -q "rollback"
"$ZAP" --help | grep -q "zap skill"

# 8d. End-to-end local agent skill lifecycle (install -> list -> info -> scan -> rollback -> remove)
mkdir -p "$TMP/demo-skill" "$TMP/home/.agents/skills"
cat > "$TMP/demo-skill/SKILL.md" <<'SKILL'
---
name: demo-skill
description: Safe test skill
version: 1.0.0
---
# Demo Skill
Run `zap doctor`.
SKILL
"$ZAP" skill install "$TMP/demo-skill" --target=agents --skip-review 2>/dev/null
"$ZAP" skill list | grep -q "demo-skill"
"$ZAP" skill list --json | grep -q '"id": "demo-skill"'
"$ZAP" skill info demo-skill | grep -q "demo-skill"
"$ZAP" skill scan demo-skill | grep -q "0 risky patterns"
test -L "$TMP/home/.agents/skills/demo-skill"
"$ZAP" skill install "$TMP/demo-skill" --target=agents --skip-review 2>/dev/null
"$ZAP" skill rollback demo-skill 2>&1 | grep -q "Rolled back skill demo-skill"
"$ZAP" skill remove demo-skill 2>/dev/null
test ! -e "$TMP/home/.agents/skills/demo-skill"
"$ZAP" skill list | grep -q "No zap-managed agent skills installed."
# Reject non-HTTPS or unsafe traversal skill id
if "$ZAP" skill install "../evil-skill" --skip-review 2>/dev/null; then
    echo "FAIL: expected invalid skill id rejection" >&2
    exit 1
fi

# 9. Path traversal rejection on -G
if "$ZAP" -G "../etc/passwd" 2>/dev/null; then
    echo "FAIL: expected invalid package name rejection" >&2
    exit 1
fi

echo "PASS: all offline CLI & AppImage lifecycle checks succeeded"
