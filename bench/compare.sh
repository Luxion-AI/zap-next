#!/usr/bin/env bash
set -euo pipefail

ZAP="${1:-/home/luxion/Projects/zap/zig-out/bin/zap}"
PARU="$(command -v paru || true)"

bench() {
    local label="$1"
    shift
    local runs=5
    local times=()
    for _ in $(seq 1 "$runs"); do
        local s e ms
        s=$(date +%s%3N)
        "$@" >/dev/null 2>&1 || true
        e=$(date +%s%3N)
        ms=$((e - s))
        times+=("$ms")
    done
    IFS=$'\n' sorted=($(sort -n <<<"${times[*]}"))
    unset IFS
    printf "%-34s median=%4d ms  runs=[%s]\n" "$label" "${sorted[2]}" "${times[*]}"
}

echo "=== zap vs paru benchmark (median of 5 runs) ==="
echo "--- Warming zap caches (aur.idx + alpm.idx) ---"
"$ZAP" -Ss ripgrep >/dev/null 2>&1 || true

bench "zap  -Ss ripgrep (warm)" "$ZAP" -Ss ripgrep
[[ -n "$PARU" ]] && bench "paru -Ss ripgrep" "$PARU" -Ss ripgrep

bench "zap  -Ss neovim (warm)" "$ZAP" -Ss neovim
[[ -n "$PARU" ]] && bench "paru -Ss neovim" "$PARU" -Ss neovim

bench "zap  -Ss wayland (warm)" "$ZAP" -Ss wayland
[[ -n "$PARU" ]] && bench "paru -Ss wayland" "$PARU" -Ss wayland

bench "zap  -Ss screen recorder (multi)" "$ZAP" -Ss screen recorder
[[ -n "$PARU" ]] && bench "paru -Ss screen recorder" "$PARU" -Ss screen recorder

bench "zap  -Qua (41 foreign pkgs)" "$ZAP" -Qua
[[ -n "$PARU" ]] && bench "paru -Qua" "$PARU" -Qua

bench "zap  -Qu  (repo + AUR updates)" "$ZAP" -Qu

bench "zap  -Si aur/yay (warm)" "$ZAP" -Si aur/yay
[[ -n "$PARU" ]] && bench "paru -Si aur/yay" "$PARU" -Si aur/yay

echo "--- zap internal timing breakdown ---"
"$ZAP" --timings -Ss ripgrep >/dev/null
"$ZAP" --timings -Qua >/dev/null || true
