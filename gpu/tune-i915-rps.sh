#!/usr/bin/env bash
# ==============================================================================
# tune-i915-rps.sh
# Safe, zero-kernel-patch Tiger Lake Iris Xe RPS early-ramp tuning.
# Stock i915 waits until 95% GPU busy (rps_up_threshold_pct=95) before stepping
# above RP1 (350 MHz) and drops below 85%. Tuning to 70% / 50% gives xe-style
# early GT frequency ramp-up on short interactive frames while preserving full
# RC6 (0 MHz) idle sleep.
#
# Usage:
#   ./gpu/tune-i915-rps.sh --status
#   sudo ./gpu/tune-i915-rps.sh --apply [UP_PCT] [DOWN_PCT]   # defaults: 70 50
#   sudo ./gpu/tune-i915-rps.sh --reset                       # restores 95 85
#   sudo ./gpu/tune-i915-rps.sh --bench [UP_PCT] [DOWN_PCT]   # A/B test stock vs tuned
# ==============================================================================

set -euo pipefail

GT_DIR=""
for d in /sys/class/drm/card*/gt/gt0; do
    if [[ -f "${d}/rps_up_threshold_pct" ]]; then
        GT_DIR="$d"
        break
    fi
done

if [[ -z "$GT_DIR" ]]; then
    echo "[i915-rps] No i915 host-RPS gt0 sysfs directory found." >&2
    exit 1
fi

show_status() {
    echo "i915 GT path       : ${GT_DIR}"
    echo "  up_threshold_pct : $(cat "${GT_DIR}/rps_up_threshold_pct")% (default: $(cat "${GT_DIR}/.defaults/rps_up_threshold_pct" 2>/dev/null || echo 95)%)"
    echo "  down_threshold   : $(cat "${GT_DIR}/rps_down_threshold_pct")% (default: $(cat "${GT_DIR}/.defaults/rps_down_threshold_pct" 2>/dev/null || echo 85)%)"
    echo "  RPn / RP1 / RP0  : $(cat "${GT_DIR}/rps_RPn_freq_mhz") / $(cat "${GT_DIR}/rps_RP1_freq_mhz") / $(cat "${GT_DIR}/rps_RP0_freq_mhz") MHz"
    echo "  cur / act / boost: $(cat "${GT_DIR}/rps_cur_freq_mhz") / $(cat "${GT_DIR}/rps_act_freq_mhz") / $(cat "${GT_DIR}/rps_boost_freq_mhz") MHz"
    echo "  RC6 enabled / ms : $(cat "${GT_DIR}/rc6_enable") / $(cat "${GT_DIR}/rc6_residency_ms") ms"
}

set_rps() {
    local up="$1" down="$2"
    local cur_up
    cur_up="$(cat "${GT_DIR}/rps_up_threshold_pct")"
    if (( up > cur_up )); then
        echo "$up" > "${GT_DIR}/rps_up_threshold_pct"
        echo "$down" > "${GT_DIR}/rps_down_threshold_pct"
    else
        echo "$down" > "${GT_DIR}/rps_down_threshold_pct"
        echo "$up" > "${GT_DIR}/rps_up_threshold_pct"
    fi
}

run_bench_pass() {
    local label="$1" up="$2" down="$3"
    local target_user="${SUDO_USER:-$USER}"
    local target_uid
    target_uid="$(id -u "$target_user")"

    set_rps "$up" "$down"
    sleep 1.0

    python3 - "$label" "$GT_DIR" "$target_user" "$target_uid" <<'PY'
import os, re, statistics, subprocess, sys, time

label, gt_dir, tuser, tuid = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

def read_int(path):
    try:
        return int(open(path).read().strip())
    except OSError:
        return None

rc6_path = f"{gt_dir}/rc6_residency_ms"
act_path = f"{gt_dir}/rps_act_freq_mhz"
rapl_path = "/sys/class/powercap/intel-rapl:0/energy_uj"

# 1. Idle check (4s) — proves zero idle power / RC6 regression
rc6_0 = read_int(rc6_path)
e_idle0 = read_int(rapl_path)
t_idle0 = time.perf_counter()
time.sleep(4.0)
dt_idle = time.perf_counter() - t_idle0
rc6_1 = read_int(rc6_path)
e_idle1 = read_int(rapl_path)
rc6_pct = min(100.0, ((rc6_1 - rc6_0) / (dt_idle * 1000.0)) * 100.0) if (rc6_0 is not None and rc6_1 is not None) else 0.0
idle_w = (e_idle1 - e_idle0) / (dt_idle * 1e6) if (e_idle0 and e_idle1 and e_idle1 >= e_idle0) else 0.0

# 2. Bursty off-screen Wayland OpenGL workload (3 short 2s bursts with brief pauses)
env = os.environ.copy()
env["XDG_RUNTIME_DIR"] = f"/run/user/{tuid}"
env.setdefault("WAYLAND_DISPLAY", "wayland-0")

cmd = [
    "sudo", "-u", tuser,
    f"XDG_RUNTIME_DIR=/run/user/{tuid}",
    f"WAYLAND_DISPLAY={env['WAYLAND_DISPLAY']}",
    "glmark2-wayland", "--off-screen", "--size", "800x600",
    "-b", "build:duration=2.0",
    "-b", "texture:duration=2.0",
    "-b", "shading:duration=2.0",
]

freqs = []
ramp_ms = None
e0 = read_int(rapl_path)
t0 = time.perf_counter()
proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
while proc.poll() is None:
    f = read_int(act_path)
    if f is not None and f > 0:
        freqs.append(f)
        if ramp_ms is None and f >= 600:
            ramp_ms = (time.perf_counter() - t0) * 1000.0
    time.sleep(0.02)
out, _ = proc.communicate()
dt = time.perf_counter() - t0
e1 = read_int(rapl_path)
load_w = (e1 - e0) / (dt * 1e6) if (e0 and e1 and e1 >= e0) else 0.0

fps_vals = [int(m) for m in re.findall(r"FPS:\s*(\d+)", out)]
avg_fps = statistics.mean(fps_vals) if fps_vals else 0.0
med_mhz = statistics.median(freqs) if freqs else 0
max_mhz = max(freqs) if freqs else 0
ramp_s = f"{ramp_ms:5.0f}ms" if ramp_ms is not None else "  n/a"

print(
    f"  {label:18s} | idle RC6={rc6_pct:5.1f}% ({idle_w:4.2f}W) | "
    f"FPS={avg_fps:6.1f} | GT med={med_mhz:4.0f}MHz max={max_mhz:4.0f}MHz | "
    f"ramp>=600={ramp_s} | load={load_w:5.2f}W"
)
PY
}

MODE="${1:---status}"
case "$MODE" in
    --status)
        show_status
        ;;
    --apply)
        [[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo $0 $*" >&2; exit 1; }
        UP="${2:-70}"
        DOWN="${3:-50}"
        set_rps "$UP" "$DOWN"
        echo "[i915-rps] Applied early GT ramp-up (up=${UP}%, down=${DOWN}%):"
        show_status
        ;;
    --reset)
        [[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo $0 $*" >&2; exit 1; }
        DEF_UP="$(cat "${GT_DIR}/.defaults/rps_up_threshold_pct" 2>/dev/null || echo 95)"
        DEF_DOWN="$(cat "${GT_DIR}/.defaults/rps_down_threshold_pct" 2>/dev/null || echo 85)"
        set_rps "$DEF_UP" "$DEF_DOWN"
        echo "[i915-rps] Restored stock RPS defaults:"
        show_status
        ;;
    --bench)
        [[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo $0 $*" >&2; exit 1; }
        command -v glmark2-wayland >/dev/null 2>&1 || { echo "glmark2-wayland not found." >&2; exit 1; }
        UP="${2:-70}"
        DOWN="${3:-50}"
        ORIG_UP="$(cat "${GT_DIR}/rps_up_threshold_pct")"
        ORIG_DOWN="$(cat "${GT_DIR}/rps_down_threshold_pct")"
        trap 'set_rps "$ORIG_UP" "$ORIG_DOWN"' EXIT
        echo "=== i915 Tiger Lake RPS A/B Benchmark (hands off keyboard/mouse for ~20s) ==="
        run_bench_pass "Stock (95% / 85%)" 95 85
        run_bench_pass "Tuned (${UP}% / ${DOWN}%)" "$UP" "$DOWN"
        echo "=== Restored RPS to ${ORIG_UP}% / ${ORIG_DOWN}% ==="
        ;;
    *)
        echo "Usage: $0 [--status | --apply [UP_PCT] [DOWN_PCT] | --reset | --bench [UP_PCT] [DOWN_PCT]]" >&2
        exit 1
        ;;
esac
