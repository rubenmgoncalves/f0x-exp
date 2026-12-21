#!/usr/bin/env bash
# ==============================================================================
# bench-scx-ab.sh
# Head-to-head A/B benchmark:
#   A) Built-in BORE + cpu.compositor=1 (default)
#   B) sched_ext scx_lavd (live-loaded BPF scheduler, auto-unloaded on exit!)
#
# Safety: scx_lavd runs only for the duration of the benchmark and is cleanly
# terminated via trap, instantly restoring BORE/EEVDF with zero reboot.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SCX_BIN="${SCRIPT_DIR}/scx_lavd"
BENCH="${REPO_DIR}/benchmarks/bench-kernel-ab.sh"

if [[ ! -x "$SCX_BIN" ]]; then
    if command -v scx_lavd >/dev/null 2>&1; then
        SCX_BIN="$(command -v scx_lavd)"
    else
        echo "[scx-lab] Downloading prebuilt scx_lavd from rubenmgoncalves/f0x-exp releases..."
        TAG="$(gh release list --repo rubenmgoncalves/f0x-exp --limit 20 | awk '/scx-lavd-/ {print $1; exit}')"
        if [[ -z "$TAG" ]]; then
            echo "[scx-lab] No scx_lavd release found yet. Dispatch it with:" >&2
            echo "  gh workflow run build-scx-tools.yml -R rubenmgoncalves/f0x-exp" >&2
            exit 1
        fi
        gh release download "$TAG" --repo rubenmgoncalves/f0x-exp --dir "$SCRIPT_DIR" --pattern "scx_lavd" --clobber
        chmod +x "$SCX_BIN"
    fi
fi

if [[ $EUID -ne 0 ]]; then
    echo "[scx-lab] Loading a sched_ext BPF scheduler requires sudo: sudo $0" >&2
    exit 1
fi

SCX_PID=""
cleanup() {
    if [[ -n "$SCX_PID" ]] && kill -0 "$SCX_PID" 2>/dev/null; then
        kill -INT "$SCX_PID" 2>/dev/null || true
        wait "$SCX_PID" 2>/dev/null || true
    fi
    echo "[scx-lab] sched_ext state restored: $(cat /sys/kernel/sched_ext/state 2>/dev/null || echo unknown)"
}
trap cleanup EXIT

echo "=== [A] Baseline: BORE + cpu.compositor=1 (sched_ext=$(cat /sys/kernel/sched_ext/state)) ==="
sudo -u "${SUDO_USER:-$USER}" "$BENCH"

echo ""
echo "=== [B] Loading scx_lavd (--autopower) via sched_ext... ==="
"$SCX_BIN" --autopower >/tmp/scx_lavd.log 2>&1 &
SCX_PID=$!
STATE="disabled"
for _ in $(seq 1 30); do
    STATE="$(cat /sys/kernel/sched_ext/state 2>/dev/null || echo disabled)"
    [[ "$STATE" == "enabled" ]] && break
    kill -0 "$SCX_PID" 2>/dev/null || break
    sleep 0.5
done
OPS="$(cat /sys/kernel/sched_ext/root/ops 2>/dev/null || echo none)"
if [[ "$STATE" != "enabled" ]]; then
    echo "[scx-lab] Failed to enable scx_lavd! Log:" >&2
    cat /tmp/scx_lavd.log >&2
    exit 1
fi
echo "[scx-lab] Active BPF scheduler: ${OPS} (state=${STATE})"
sudo -u "${SUDO_USER:-$USER}" "$BENCH"
