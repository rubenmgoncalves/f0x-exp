#!/usr/bin/env bash
# ==============================================================================
# bench-epp-ab.sh
# Clean A/B benchmark comparing:
#   A) Static global EPP (balance_power vs balance_performance)
#   B) f0x-epp-boost (per-physical-core dynamic continuous EPP)
#
# Temporarily pauses f0x-napd.service ONLY during the benchmark window (and
# restores it unconditionally on exit via trap) so global EPP doesn't fight
# per-core EPP during A/B testing.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="${SCRIPT_DIR}/target/release/f0x-epp-boost"

if [[ ! -x "$BIN" ]]; then
    echo "[bench-epp] Building f0x-epp-boost (release, -C target-cpu=native)..."
    (cd "$SCRIPT_DIR" && RUSTFLAGS="-C target-cpu=native" cargo build --release --quiet)
fi

USER_NAME="${SUDO_USER:-$USER}"
USER_UID="$(id -u "$USER_NAME")"
user_systemctl() {
    if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" ]]; then
        sudo -u "$USER_NAME" XDG_RUNTIME_DIR="/run/user/${USER_UID}" systemctl --user "$@"
    else
        systemctl --user "$@"
    fi
}

NAPD_WAS_ACTIVE=0
if user_systemctl is-active --quiet f0x-napd.service 2>/dev/null; then
    NAPD_WAS_ACTIVE=1
fi

ORIG_EPP="$(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference 2>/dev/null || echo balance_power)"
BOOST_PID=""

cleanup() {
    if [[ -n "$BOOST_PID" ]] && kill -0 "$BOOST_PID" 2>/dev/null; then
        kill -TERM "$BOOST_PID" 2>/dev/null || true
        wait "$BOOST_PID" 2>/dev/null || true
    fi
    for e in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
        [[ -w "$e" ]] && echo "$ORIG_EPP" > "$e" 2>/dev/null || true
    done
    if [[ "$NAPD_WAS_ACTIVE" -eq 1 ]]; then
        user_systemctl start f0x-napd.service 2>/dev/null || true
    fi
}
trap cleanup EXIT

if [[ "$NAPD_WAS_ACTIVE" -eq 1 ]]; then
    echo "[bench-epp] Pausing f0x-napd.service for ${USER_NAME} during A/B measurement (auto-restarted on exit)..."
    user_systemctl stop f0x-napd.service
fi

set_all_epp() {
    local val="$1"
    for e in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
        echo "$val" > "$e"
    done
}

run_burst_workload() {
    local label="$1"
    python3 - "$label" <<'PY'
import os, subprocess, sys, time

label = sys.argv[1]

def read_rapl_uj():
    try:
        return int(open("/sys/class/powercap/intel-rapl:0/energy_uj").read().strip())
    except OSError:
        return None

e0 = read_rapl_uj()
t_all = time.perf_counter()

# 1. Single-threaded burst latency (simulates compositor/UI/interactive burst after brief idle)
burst_ms = []
for _ in range(18):
    time.sleep(0.18)  # let core go idle / drop frequency
    t0 = time.perf_counter()
    # Short integer + memory compute burst (~15-30ms)
    s = 0
    for i in range(450_000):
        s = (s + (i * 2654435761)) & 0xFFFFFFFF
    burst_ms.append((time.perf_counter() - t0) * 1000.0)

# 2. Wakeup overshoot under 2 busy cores (2 idle cores left on 4C/8T Tiger Lake!)
spinners = [
    subprocess.Popen([sys.executable, "-c", "x=0\nwhile True:\n x=(x+1)&65535"])
    for _ in range(2)
]
time.sleep(0.1)
wake_us = []
try:
    for _ in range(200):
        t0 = time.perf_counter_ns()
        time.sleep(0.002)
        wake_us.append(max(0.0, (time.perf_counter_ns() - t0) / 1000.0 - 2000.0))
finally:
    for p in spinners:
        p.terminate()
    for p in spinners:
        p.wait(timeout=2)

e1 = read_rapl_uj()
dt_all = time.perf_counter() - t_all
watts_str = "n/a"
if e0 is not None and e1 is not None and e1 >= e0 and dt_all > 0:
    watts_str = f"{(e1 - e0) / (dt_all * 1e6):.2f}W"

burst_ms.sort()
wake_us.sort()
b_p50 = burst_ms[len(burst_ms)//2]
b_p95 = burst_ms[int(len(burst_ms)*0.95)]
w_p50 = wake_us[len(wake_us)//2]
w_p99 = wake_us[int(len(wake_us)*0.99)]

# Sample per-core live EPP snapshot
epps = []
for c in range(4):
    try:
        epps.append(open(f"/sys/devices/system/cpu/cpu{c}/cpufreq/energy_performance_preference").read().strip())
    except OSError:
        pass
print(f"  {label:28s} | burst p50={b_p50:5.2f}ms p95={b_p95:5.2f}ms | wake p50={w_p50:5.1f}us p99={w_p99:6.1f}us | pkg={watts_str:6s} | EPP={','.join(epps)}")
PY
}

echo "=== Per-Core Dynamic EPP A/B Benchmark (Tiger Lake 4C/8T) ==="
DYN_EPP="/sys/devices/system/cpu/intel_pstate/hwp_dynamic_epp"
ORIG_DYN_EPP=""
if [[ -r "$DYN_EPP" ]]; then
    ORIG_DYN_EPP="$(cat "$DYN_EPP")"
fi
restore_dyn_epp() {
    if [[ -n "$ORIG_DYN_EPP" && -w "$DYN_EPP" ]]; then
        echo "$ORIG_DYN_EPP" > "$DYN_EPP" 2>/dev/null || true
    fi
}
trap 'restore_dyn_epp; cleanup' EXIT

[[ -w "$DYN_EPP" ]] && echo 0 > "$DYN_EPP"
set_all_epp balance_power
sleep 0.3
run_burst_workload "Static global balance_power"

set_all_epp balance_performance
sleep 0.3
run_burst_workload "Static global balance_perf"

set_all_epp performance
sleep 0.3
run_burst_workload "Static global performance"

if [[ -w "$DYN_EPP" ]]; then
    set_all_epp balance_power
    echo 1 > "$DYN_EPP"
    sleep 0.3
    run_burst_workload "In-kernel hwp_dynamic_epp=1"
    echo 0 > "$DYN_EPP"
fi

set_all_epp balance_power
"$BIN" --interval-ms 20 --hold-ms 160 --busy-thresh 0.35 &
BOOST_PID=$!
sleep 0.3
run_burst_workload "Userspace f0x-epp-boost"

kill -TERM "$BOOST_PID" 2>/dev/null || true
wait "$BOOST_PID" 2>/dev/null || true
BOOST_PID=""
echo "=== Done (f0x-napd restored) ==="
