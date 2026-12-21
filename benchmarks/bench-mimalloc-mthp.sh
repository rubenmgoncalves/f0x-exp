#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="${SCRIPT_DIR}/bench-alloc-mthp"
MIMALLOC="/usr/lib/x86_64-linux-gnu/libmimalloc.so.3"

if [[ ! -f "$MIMALLOC" ]]; then
  echo "ERROR: $MIMALLOC not found. Install libmimalloc3." >&2
  exit 1
fi

echo "=== Compiling bench-alloc-mthp (-O2 -march=native) ==="
clang-21 -O2 -march=native -pthread "${SCRIPT_DIR}/bench-alloc-mthp.c" -o "$BIN"

read_mthp_allocs() {
  local s64 s128 s2048
  s64=$(cat /sys/kernel/mm/transparent_hugepage/hugepages-64kB/stats/anon_fault_alloc 2>/dev/null || echo 0)
  s128=$(cat /sys/kernel/mm/transparent_hugepage/hugepages-128kB/stats/anon_fault_alloc 2>/dev/null || echo 0)
  s2048=$(cat /sys/kernel/mm/transparent_hugepage/hugepages-2048kB/stats/anon_fault_alloc 2>/dev/null || echo 0)
  echo "$s64 $s128 $s2048"
}

run_timed() {
  local label="$1"
  shift
  local before after b64 b128 b2048 a64 a128 a2048
  before="$(read_mthp_allocs)"
  local out
  out="$(/usr/bin/time -f "wall_s=%e maxrss_kib=%M minflt=%R" "$@" 2>&1 >/dev/null)"
  after="$(read_mthp_allocs)"
  read -r b64 b128 b2048 <<<"$before"
  read -r a64 a128 a2048 <<<"$after"
  printf "  %-34s | %s | +mTHP(64K=%d,128K=%d,2M=%d)\n" \
    "$label" "$out" "$((a64-b64))" "$((a128-b128))" "$((a2048-b2048))"
}

echo ""
echo "=== Kernel THP / mTHP Active Policy ==="
echo "  THP global : $(cat /sys/kernel/mm/transparent_hugepage/enabled) (defrag: $(cat /sys/kernel/mm/transparent_hugepage/defrag))"
echo "  64kB / 128kB / 2048kB : $(cat /sys/kernel/mm/transparent_hugepage/hugepages-64kB/enabled | grep -o '\[.*\]') / $(cat /sys/kernel/mm/transparent_hugepage/hugepages-128kB/enabled | grep -o '\[.*\]') / $(cat /sys/kernel/mm/transparent_hugepage/hugepages-2048kB/enabled | grep -o '\[.*\]')"

echo ""
echo "=== [1] Multi-Threaded Allocator Storm (4T x 400k mixed 24B..64KB) ==="
for mode in glibc mimalloc mimalloc_lp; do
  before="$(read_mthp_allocs)"
  case "$mode" in
    glibc)
      res="$("$BIN" alloc 4 400000)"
      ;;
    mimalloc)
      res="$(LD_PRELOAD="$MIMALLOC" "$BIN" alloc 4 400000)"
      ;;
    mimalloc_lp)
      res="$(MIMALLOC_ALLOW_LARGE_OS_PAGES=1 LD_PRELOAD="$MIMALLOC" "$BIN" alloc 4 400000)"
      ;;
  esac
  after="$(read_mthp_allocs)"
  read -r b64 b128 b2048 <<<"$before"
  read -r a64 a128 a2048 <<<"$after"
  printf "  %-16s | %s | +mTHP(64K=%d,128K=%d,2M=%d)\n" \
    "$mode" "$res" "$((a64-b64))" "$((a128-b128))" "$((a2048-b2048))"
done

echo ""
echo "=== [2] mTHP Working-Set & dTLB Latency (256 MiB random pointer chase, 8M hops) ==="
for mode in nohuge default huge; do
  before="$(read_mthp_allocs)"
  res="$("$BIN" mthp "$mode" 256 8000000)"
  after="$(read_mthp_allocs)"
  read -r b64 b128 b2048 <<<"$before"
  read -r a64 a128 a2048 <<<"$after"
  printf "  %-16s | %s | +mTHP(64K=%d,128K=%d,2M=%d)\n" \
    "$mode" "$res" "$((a64-b64))" "$((a128-b128))" "$((a2048-b2048))"
done

echo ""
echo "=== [3] Real-World App A/B: Python 3 (JSON + Dict/Object Churn) ==="
PY_SCRIPT='
import json, gc
data = [{"id": i, "tags": [f"tag_{i%50}", f"grp_{i%17}"], "vals": list(range(i%12)), "meta": {"a": i*3, "b": f"str_{i}"}} for i in range(45000)]
s = json.dumps(data)
for _ in range(4):
    parsed = json.loads(s)
    idx = {row["id"]: row["meta"]["b"] for row in parsed if row["id"] % 2 == 0}
    del parsed, idx
gc.collect()
'
run_timed "python3 (glibc)"                   python3 -c "$PY_SCRIPT"
run_timed "python3 (mimalloc)"                env LD_PRELOAD="$MIMALLOC" python3 -c "$PY_SCRIPT"
run_timed "python3 (mimalloc+large_pages)"    env MIMALLOC_ALLOW_LARGE_OS_PAGES=1 LD_PRELOAD="$MIMALLOC" python3 -c "$PY_SCRIPT"
run_timed "python3 (mimalloc+purge100ms)"     env MIMALLOC_PURGE_DELAY=100 MIMALLOC_ALLOW_LARGE_OS_PAGES=1 LD_PRELOAD="$MIMALLOC" python3 -c "$PY_SCRIPT"

echo ""
echo "=== [4] Real-World App A/B: Clang-21 -O2 Compilation (Heavy AST/IR Malloc) ==="
TMP_C="$(mktemp /tmp/bench-clang-XXXXXX.c)"
TMP_O="$(mktemp /tmp/bench-clang-XXXXXX.o)"
trap 'rm -f "$TMP_C" "$TMP_O"' EXIT
python3 -c '
print("#include <stdint.h>")
for f in range(400):
    print(f"__attribute__((noinline)) uint64_t fn_{f}(uint64_t *a, int n) {{")
    print("  uint64_t s = 0;")
    print(f"  for (int i = 0; i < n; i++) {{ s = (s * 1315423911ULL + a[i] + {f}) ^ (s >> 7); if (s & {1 + (f%15)}) s += a[i] * {f+3}; }}")
    print("  return s;")
    print("}")
' > "$TMP_C"

run_timed "clang-21 -O2 (glibc)"              clang-21 -O2 -c "$TMP_C" -o "$TMP_O"
run_timed "clang-21 -O2 (mimalloc)"           env LD_PRELOAD="$MIMALLOC" clang-21 -O2 -c "$TMP_C" -o "$TMP_O"
run_timed "clang-21 -O2 (mimalloc+lp)"        env MIMALLOC_ALLOW_LARGE_OS_PAGES=1 LD_PRELOAD="$MIMALLOC" clang-21 -O2 -c "$TMP_C" -o "$TMP_O"

echo ""
echo "=== [5] Real-World App A/B: Node.js V8 (Heap + JSON/Map Churn) ==="
NODE_SCRIPT='
const arr = [];
for (let i = 0; i < 60000; i++) {
  arr.push({ id: i, name: "item_" + i, tags: ["a" + (i % 30), "b" + (i % 19)], v: i * 1.5 });
}
const s = JSON.stringify(arr);
for (let r = 0; r < 5; r++) {
  const p = JSON.parse(s);
  const m = new Map();
  for (const x of p) if ((x.id & 1) === 0) m.set(x.id, x.name);
}
'
if command -v node >/dev/null 2>&1; then
  run_timed "node (glibc)"                    node -e "$NODE_SCRIPT"
  run_timed "node (mimalloc)"                 env LD_PRELOAD="$MIMALLOC" node -e "$NODE_SCRIPT"
  run_timed "node (mimalloc+large_pages)"     env MIMALLOC_ALLOW_LARGE_OS_PAGES=1 LD_PRELOAD="$MIMALLOC" node -e "$NODE_SCRIPT"
fi
