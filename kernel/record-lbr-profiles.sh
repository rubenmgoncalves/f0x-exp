#!/usr/bin/env bash
# ==============================================================================
# record-lbr-profiles.sh
# Records Intel Tiger Lake hardware LBR kernel branch samples on a booted
# Stage-1 f0x-exp kernel and generates BOTH:
#   1. AutoFDO extbinary profile : kernel/profiles/f0x-exp.afdo  (llvm-profgen-21)
#   2. Propeller profiles        : kernel/profiles/f0x-exp_{cc,ld}_profile.txt
#                                  (create_llvm_prof --format=propeller, from `autofdo` pkg)
#
# Usage:
#   sudo ./kernel/record-lbr-profiles.sh --duration 300 --auto-desktop --bench
#   sudo ./kernel/record-lbr-profiles.sh --propeller-only --duration 300 --auto-desktop --bench
# ==============================================================================

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${REPO_DIR}/kernel/profiles"
OUT_PREFIX="${OUT_DIR}/f0x-exp"
DURATION=""
VMLINUX_PATH=""
RUN_BENCH=0
AUTO_DESKTOP=0
PROPELLER_ONLY=0

GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log()  { echo -e "${GREEN}[lbr-prof]${NC} $*"; }
info() { echo -e "${BLUE}[info]${NC} $*"; }
warn() { echo -e "${YELLOW}[warn]${NC} $*"; }
err()  { echo -e "${RED}[error]${NC} $*" >&2; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --duration) DURATION="$2"; shift 2 ;;
        --out-prefix) OUT_PREFIX="$2"; shift 2 ;;
        --vmlinux)       VMLINUX_PATH="$2"; shift 2 ;;
        --bench)         RUN_BENCH=1; shift ;;
        --auto-desktop)  AUTO_DESKTOP=1; shift ;;
        --propeller-only) PROPELLER_ONLY=1; shift ;;
        -h|--help)       sed -n '2,13p' "$0"; exit 0 ;;
        *) err "Unknown argument: $1"; exit 1 ;;
    esac
done

[[ -n "$DURATION" ]] || DURATION=$(( RUN_BENCH == 1 ? 240 : 180 ))

if [[ $EUID -ne 0 ]]; then
    err "Hardware LBR kernel sampling requires sudo: sudo $0 $*"
    exit 1
fi

KREL="$(uname -r)"
grep -q '^CONFIG_AUTOFDO_CLANG=y' "/boot/config-${KREL}" 2>/dev/null \
    || warn "Running kernel ${KREL} does not have CONFIG_AUTOFDO_CLANG=y."
grep -q '^CONFIG_PROPELLER_CLANG=y' "/boot/config-${KREL}" 2>/dev/null \
    || warn "Running kernel ${KREL} does not have CONFIG_PROPELLER_CLANG=y (Propeller profiles need Stage-1 Propeller metadata)."

PROFGEN=""
for c in llvm-profgen-22 /usr/lib/llvm-22/bin/llvm-profgen llvm-profgen-21 /usr/lib/llvm-21/bin/llvm-profgen llvm-profgen; do
    command -v "$c" >/dev/null 2>&1 && { PROFGEN="$(command -v "$c")"; break; }
done
[[ -n "$PROFGEN" ]] || { err "llvm-profgen not found (install llvm-22 or llvm-21)."; exit 1; }

CREATE_PROPELLER=""
PROPELLER_TOOL_KIND=""
TARGET_HOME="$(eval echo "~${SUDO_USER:-$USER}")"
for c in \
    "${TARGET_HOME}/.local/bin/generate_propeller_profiles" \
    generate_propeller_profiles \
    /usr/local/bin/generate_propeller_profiles; do
    if [[ -x "$c" ]] || command -v "$c" >/dev/null 2>&1; then
        CAND="$(command -v "$c" 2>/dev/null || echo "$c")"
        if ("$CAND" --help 2>&1 || true) | grep -q "cc_profile"; then
            CREATE_PROPELLER="$CAND"
            PROPELLER_TOOL_KIND="llvm-propeller"
            break
        fi
    fi
done
if [[ -z "$CREATE_PROPELLER" ]]; then
    for c in "${TARGET_HOME}/.local/bin/create_llvm_prof" create_llvm_prof /usr/bin/create_llvm_prof; do
        if [[ -x "$c" ]] || command -v "$c" >/dev/null 2>&1; then
            CAND="$(command -v "$c" 2>/dev/null || echo "$c")"
            # Google gflags --help exits 1; use `|| true` so pipefail does not reject it.
            if ("$CAND" --help 2>&1 || true) | grep -q "propeller_symorder"; then
                CREATE_PROPELLER="$CAND"
                PROPELLER_TOOL_KIND="autofdo"
                break
            fi
        fi
    done
fi
if [[ -z "$CREATE_PROPELLER" ]]; then
    warn "No Propeller profile generator found (install generate_propeller_profiles into ~/.local/bin/)."
    warn "Will still generate AutoFDO (.afdo), but Propeller (_cc/_ld_profile.txt) requires generate_propeller_profiles."
fi

TMP_WORK="$(mktemp -d)"
ORIG_KPTR="$(sysctl -n kernel.kptr_restrict 2>/dev/null || echo "")"
WORKLOAD_PID=""
cleanup() {
    if [[ -n "$WORKLOAD_PID" ]] && kill -0 "$WORKLOAD_PID" 2>/dev/null; then
        kill -TERM "$WORKLOAD_PID" 2>/dev/null || true
        wait "$WORKLOAD_PID" 2>/dev/null || true
    fi
    [[ -n "$ORIG_KPTR" ]] && sysctl -q -w "kernel.kptr_restrict=${ORIG_KPTR}" 2>/dev/null || true
    rm -rf "$TMP_WORK"
}
trap cleanup EXIT INT TERM

if [[ -z "$VMLINUX_PATH" ]]; then
    for cand in \
        "${REPO_DIR}/work/v${KREL}/vmlinux-${KREL}.zst" \
        "${REPO_DIR}/work/vmlinux-${KREL}.zst" \
        "${REPO_DIR}/work/vmlinux-${KREL}" \
        "$(cd "${REPO_DIR}/../kernel-builder" 2>/dev/null && pwd)/builds/vmlinux-${KREL}.zst" \
        "/usr/lib/debug/boot/vmlinux-${KREL}"; do
        if [[ -f "$cand" ]]; then
            VMLINUX_PATH="$cand"
            break
        fi
    done
fi
[[ -n "$VMLINUX_PATH" && -f "$VMLINUX_PATH" ]] || {
    err "Matching unstripped vmlinux for ${KREL} not found. Pass --vmlinux /path/to/vmlinux-${KREL}.zst"
    exit 1
}
VMLINUX_PATH="$(realpath "$VMLINUX_PATH")"

if [[ "$VMLINUX_PATH" == *.zst ]]; then
    log "Decompressing ${VMLINUX_PATH}..."
    zstd -d -f "$VMLINUX_PATH" -o "${TMP_WORK}/vmlinux"
    VMLINUX_RAW="${TMP_WORK}/vmlinux"
else
    VMLINUX_RAW="$VMLINUX_PATH"
fi

if [[ -n "$ORIG_KPTR" && "$ORIG_KPTR" != "0" ]]; then
    sysctl -q -w kernel.kptr_restrict=0
fi

PERF_DATA="${TMP_WORK}/kernel-lbr.perf.data"
LBR_EVENT="BR_INST_RETIRED.NEAR_TAKEN:k"
TARGET_USER="${SUDO_USER:-$USER}"
TARGET_UID="$(id -u "$TARGET_USER")"
USER_RUNTIME_DIR="/run/user/${TARGET_UID}"
USER_WAYLAND="${WAYLAND_DISPLAY:-}"
if [[ -z "$USER_WAYLAND" ]]; then
    for sock in "${USER_RUNTIME_DIR}"/wayland-*; do
        if [[ -S "$sock" ]]; then
            USER_WAYLAND="$(basename "$sock")"
            break
        fi
    done
fi
USER_DISPLAY="${DISPLAY:-:0}"
USER_DBUS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=${USER_RUNTIME_DIR}/bus}"

run_auto_desktop() {
    local secs="$1"
    if [[ ! -x "${REPO_DIR}/kernel/desktop-workload.sh" ]]; then
        warn "desktop-workload.sh not found/executable; falling back to passive sleep."
        sleep "$secs"
        return
    fi
    sudo -u "$TARGET_USER" env \
        HOME="$TARGET_HOME" \
        XDG_RUNTIME_DIR="$USER_RUNTIME_DIR" \
        WAYLAND_DISPLAY="$USER_WAYLAND" \
        DISPLAY="$USER_DISPLAY" \
        DBUS_SESSION_BUS_ADDRESS="$USER_DBUS" \
        "${REPO_DIR}/kernel/desktop-workload.sh" --duration "$secs" &
    WORKLOAD_PID=$!
    wait "$WORKLOAD_PID" || true
    WORKLOAD_PID=""
}

log "Recording ${DURATION}s of Intel LBR kernel branches (${LBR_EVENT}) on ${KREL}..."
if [[ "$RUN_BENCH" -eq 1 ]]; then
    P1=$(( DURATION * 60 / 100 ))
    if [[ "$AUTO_DESKTOP" -eq 1 ]]; then
        info "Phase 1/2 (0-${P1}s): Running HANDS-FREE isolated desktop workload (Chrome+YouTube, VS Code, LibreOffice, Obsidian, Zotero, Files, GPU, ZRAM)..."
    else
        info "Phase 1/2 (0-${P1}s): YOUR TURN — use your desktop normally (GNOME switching, Ghostty, browser, media)..."
    fi
    perf record -e "$LBR_EVENT" -a -N -b -c 500009 -o "$PERF_DATA" -- sleep "$DURATION" &
    PERF_PID=$!
    if [[ "$AUTO_DESKTOP" -eq 1 ]]; then
        run_auto_desktop "$P1"
    else
        sleep "$P1"
    fi
    if kill -0 "$PERF_PID" 2>/dev/null && [[ -x "${REPO_DIR}/benchmarks/bench-kernel-ab.sh" ]]; then
        info "Phase 2/2 (${P1}-${DURATION}s): Running automated kernel benchmark sweep for balanced coverage..."
        sudo -u "$TARGET_USER" "${REPO_DIR}/benchmarks/bench-kernel-ab.sh" --train-only >/dev/null 2>&1 || true
    fi
    wait "$PERF_PID" || true
elif [[ "$AUTO_DESKTOP" -eq 1 ]]; then
    info "Running HANDS-FREE isolated desktop workload for ${DURATION}s..."
    perf record -e "$LBR_EVENT" -a -N -b -c 500009 -o "$PERF_DATA" -- sleep "$DURATION" &
    PERF_PID=$!
    run_auto_desktop "$DURATION"
    wait "$PERF_PID" || true
else
    perf record -e "$LBR_EVENT" -a -N -b -c 500009 -o "$PERF_DATA" -- sleep "$DURATION"
fi

mkdir -p "$(dirname "$OUT_PREFIX")"
info "Recorded $(du -h "$PERF_DATA" | awk '{print $1}') of raw LBR data."

if [[ "$PROPELLER_ONLY" -eq 0 ]]; then
    log "Generating AutoFDO profile -> ${OUT_PREFIX}.afdo"
    "$PROFGEN" \
        --kernel \
        --binary="$VMLINUX_RAW" \
        --perfdata="$PERF_DATA" \
        --output="${OUT_PREFIX}.afdo" \
        --format=extbinary
fi

PROPELLER_OK=0
if [[ -n "$CREATE_PROPELLER" ]]; then
    log "Generating Propeller profiles (${CREATE_PROPELLER}, mode=${PROPELLER_TOOL_KIND}) -> ${OUT_PREFIX}_{cc,ld}_profile.txt"
    if [[ "$PROPELLER_TOOL_KIND" == "llvm-propeller" ]]; then
        WRITE_CFG="false"
        if grep -qE '^CONFIG_CLANG_VERSION=2[2-9]' "/boot/config-${KREL}" 2>/dev/null; then
            WRITE_CFG="true"
            info "Detected Clang 22+ kernel — enabling FULL Propeller v2 CFG-edge profile (write_cfg_profile: true)!"
        fi
        if "$CREATE_PROPELLER" \
            --binary="$VMLINUX_RAW" \
            --profile="$PERF_DATA" \
            --cc_profile="${OUT_PREFIX}_cc_profile.txt" \
            --ld_profile="${OUT_PREFIX}_ld_profile.txt" \
            --propeller_options="output_module_name: true write_cfg_profile: ${WRITE_CFG}"; then
            PROPELLER_OK=1
        fi
    else
        if "$CREATE_PROPELLER" \
            --format=propeller \
            --propeller_output_module_name \
            --binary="$VMLINUX_RAW" \
            --profile="$PERF_DATA" \
            --out="${OUT_PREFIX}_cc_profile.txt" \
            --propeller_symorder="${OUT_PREFIX}_ld_profile.txt"; then
            PROPELLER_OK=1
        fi
    fi
    if [[ "$PROPELLER_OK" -eq 0 ]]; then
        warn "Propeller profile generation failed (Clang 21 requires google/llvm-propeller generate_propeller_profiles for SHT_LLVM_BB_ADDR_MAP v3)."
        if [[ "$PROPELLER_ONLY" -eq 1 ]]; then
            exit 1
        fi
    fi
fi

if [[ -n "${SUDO_USER:-}" ]]; then
    chown -R "${SUDO_USER}:${SUDO_USER}" "$(dirname "$OUT_PREFIX")"
fi

ls -lh "${OUT_PREFIX}".* "${OUT_PREFIX}"_*.txt 2>/dev/null || true
NEXT_STAGE="stage2"
[[ "$PROPELLER_ONLY" -eq 1 ]] && NEXT_STAGE="stage3"
log "Done! Commit kernel/profiles/ and dispatch build-exp-kernel.yml with stage=${NEXT_STAGE}."
