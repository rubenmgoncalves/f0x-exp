#!/usr/bin/env bash
# ==============================================================================
# bench-kernel-ab.sh
# Kernel-focused A/B benchmark suite for comparing `-f0x` vs `-f0x-exp`.
# Specifically targets kernel-space CPU & MM paths (NOT userspace compute):
#   1. AF_UNIX & pipe IPC ping-pong latency (scheduler + socket/pipe + AutoFDO/Propeller)
#   2. Syscall micro-latency (getpid / statx / open-close)
#   3. Minor page-fault & mmap throughput (mm/fault + mTHP + AutoFDO/Propeller)
#   4. In-kernel AF_ALG gcm(aes) throughput (Linux 7.5 AVX-512 lib/crypto)
#   5. Memory pressure & ZRAM/MGLRU refault rate (MGLRU-FG + ZRAM tiering)
#   6. Wakeup / context-switch jitter under CPU load (BORE vs sched_ext vs EPP)
#
# Usage:
#   ./benchmarks/bench-kernel-ab.sh                # Full benchmark, saves Markdown + JSON
#   ./benchmarks/bench-kernel-ab.sh --train-only   # Shorter pass for LBR AutoFDO/Propeller training
# ==============================================================================

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RES_DIR="${REPO_DIR}/benchmarks/results"
TRAIN_ONLY=0
[[ "${1:-}" == "--train-only" ]] && TRAIN_ONLY=1

KREL="$(uname -r)"
STAMP="$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RES_DIR"
OUT_MD="${RES_DIR}/bench-${KREL}-${STAMP}.md"

echo "=== f0x-exp Kernel-Focused A/B Benchmark ==="
echo "Kernel : ${KREL}"
echo "CPU    : $(awk -F: '/model name/{print $2; exit}' /proc/cpuinfo | xargs)"
echo "GOV/EPP: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo '?') / $(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference 2>/dev/null || echo '?')"

python3 - "$TRAIN_ONLY" "$KREL" "$OUT_MD" <<'PY'
import array, json, mmap, os, socket, statistics, subprocess, sys, tempfile, threading, time

train_only = sys.argv[1] == "1"
krel = sys.argv[2]
out_md = sys.argv[3]
scale = 0.35 if train_only else 1.0

results = {"kernel": krel, "metrics": {}}

def bench_syscalls():
    iters = int(400_000 * scale)
    t0 = time.perf_counter_ns()
    getpid = os.getpid
    for _ in range(iters):
        getpid()
    dt = (time.perf_counter_ns() - t0) / iters
    results["metrics"]["getpid_ns"] = round(dt, 1)

    with tempfile.NamedTemporaryFile() as f:
        p = f.name
        iters2 = int(120_000 * scale)
        t0 = time.perf_counter_ns()
        stat = os.stat
        for _ in range(iters2):
            stat(p)
        dt2 = (time.perf_counter_ns() - t0) / iters2
        results["metrics"]["stat_ns"] = round(dt2, 1)

def bench_ipc_pingpong():
    iters = int(60_000 * scale)
    a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    payload = b"x" * 64
    def echo():
        for _ in range(iters):
            d = b.recv(64)
            if not d:
                break
            b.sendall(d)
    th = threading.Thread(target=echo)
    th.start()
    t0 = time.perf_counter_ns()
    for _ in range(iters):
        a.sendall(payload)
        a.recv(64)
    dt_us = (time.perf_counter_ns() - t0) / (iters * 1000.0)
    th.join()
    a.close(); b.close()
    results["metrics"]["af_unix_rtt_us"] = round(dt_us, 3)

def bench_page_faults():
    # Touch 256 MiB across repeated anonymous mmap/munmap cycles
    chunk = 16 * 1024 * 1024
    rounds = max(4, int(24 * scale))
    page = 4096
    t0 = time.perf_counter()
    total_pages = 0
    for _ in range(rounds):
        m = mmap.mmap(-1, chunk, flags=mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS)
        for off in range(0, chunk, page):
            m[off] = 1
        total_pages += chunk // page
        m.close()
    dt = time.perf_counter() - t0
    results["metrics"]["minor_faults_per_sec"] = round(total_pages / dt, 0)

def bench_af_alg_aes_gcm():
    # Measures kernel-space gcm(aes) crypto throughput via AF_ALG
    try:
        alg = socket.socket(socket.AF_ALG, socket.SOCK_SEQPACKET, 0)
        alg.bind(("aead", "gcm(aes)"))
        key = b"\x00" * 32
        alg.setsockopt(socket.SOL_ALG, socket.ALG_SET_KEY, key)
        alg.setsockopt(socket.SOL_ALG, socket.ALG_SET_AEAD_AUTHSIZE, b"\x00" * 16)
        op, _ = alg.accept()
        buf = b"\x5a" * (64 * 1024)
        iv = b"\x01" * 12
        # Build ancillary control data for OP=ENCRYPT and IV
        import struct
        cmsgs = [
            (socket.SOL_ALG, socket.ALG_SET_OP, struct.pack("I", socket.ALG_OP_ENCRYPT)),
            (socket.SOL_ALG, socket.ALG_SET_IV, struct.pack("I", len(iv)) + iv),
        ]
        iters = max(400, int(3000 * scale))
        t0 = time.perf_counter()
        for _ in range(iters):
            op.sendmsg([buf], cmsgs)
            op.recv(len(buf) + 16)
        dt = time.perf_counter() - t0
        mb_s = (iters * len(buf)) / (dt * 1024 * 1024)
        results["metrics"]["kernel_aes_gcm_64k_MB_s"] = round(mb_s, 1)
        op.close(); alg.close()
    except Exception as e:
        results["metrics"]["kernel_aes_gcm_64k_MB_s"] = f"skipped ({e})"

def bench_wakeup_jitter():
    # Measure wakeup latency under 4 separate OS spinner processes (avoids Python GIL skew)
    spinners = [
        subprocess.Popen([sys.executable, "-c", "x=0\nwhile True:\n x=(x+1)&65535"])
        for _ in range(4)
    ]
    time.sleep(0.05)
    samples_us = []
    iters = max(80, int(300 * scale))
    try:
        for _ in range(iters):
            t0 = time.perf_counter_ns()
            time.sleep(0.002)
            over = (time.perf_counter_ns() - t0) / 1000.0 - 2000.0
            samples_us.append(max(0.0, over))
    finally:
        for s in spinners:
            s.terminate()
        for s in spinners:
            s.wait(timeout=2)
    samples_us.sort()
    p50 = samples_us[len(samples_us) // 2]
    p99 = samples_us[int(len(samples_us) * 0.99)]
    results["metrics"]["wakeup_overshoot_p50_us"] = round(p50, 1)
    results["metrics"]["wakeup_overshoot_p99_us"] = round(p99, 1)

def read_vmstat():
    out = {}
    with open("/proc/vmstat") as f:
        for line in f:
            k, v = line.split()
            if k in ("pswpin", "pswpout", "workingset_refault_anon", "workingset_refault_file", "pgfault"):
                out[k] = int(v)
    return out

vm_before = read_vmstat()
bench_syscalls()
bench_ipc_pingpong()
bench_page_faults()
bench_af_alg_aes_gcm()
bench_wakeup_jitter()
vm_after = read_vmstat()

results["vmstat_delta"] = {k: vm_after[k] - vm_before[k] for k in vm_before}

for k, v in results["metrics"].items():
    print(f"  {k:28s}: {v}")

if not train_only:
    lines = [
        f"# Kernel A/B Benchmark — `{krel}`",
        "",
        "| Metric | Value |",
        "| --- | --- |",
    ]
    for k, v in results["metrics"].items():
        lines.append(f"| `{k}` | `{v}` |")
    lines += ["", "## vmstat deltas", "```json", json.dumps(results["vmstat_delta"], indent=2), "```", ""]
    with open(out_md, "w") as f:
        f.write("\n".join(lines))
    with open(out_md.replace(".md", ".json"), "w") as f:
        json.dump(results, f, indent=2)
    print(f"\nSaved: {out_md}")
PY
