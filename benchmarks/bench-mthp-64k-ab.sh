#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo so it can temporarily toggle 64kB mTHP (auto-restored on exit)." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="${SCRIPT_DIR}/bench-alloc-mthp"
THP_64="/sys/kernel/mm/transparent_hugepage/hugepages-64kB/enabled"
THP_DEFRAG="/sys/kernel/mm/transparent_hugepage/defrag"

ORIG_64="$(grep -o '\[.*\]' "$THP_64" | tr -d '[]')"
ORIG_DEFRAG="$(grep -o '\[.*\]' "$THP_DEFRAG" | tr -d '[]')"
TMP_C="$(mktemp /tmp/bench-mthp64-XXXXXX.c)"
TMP_O="$(mktemp /tmp/bench-mthp64-XXXXXX.o)"

cleanup() {
  echo "$ORIG_64" > "$THP_64" 2>/dev/null || true
  echo "$ORIG_DEFRAG" > "$THP_DEFRAG" 2>/dev/null || true
  rm -f "$TMP_C" "$TMP_O"
  echo "=== Restored 64kB=${ORIG_64}, defrag=${ORIG_DEFRAG} ==="
}
trap cleanup EXIT

if [[ ! -x "$BIN" ]]; then
  clang-21 -O2 -march=native -pthread "${SCRIPT_DIR}/bench-alloc-mthp.c" -o "$BIN"
fi

python3 -c '
print("#include <stdint.h>")
for f in range(400):
    print(f"__attribute__((noinline)) uint64_t fn_{f}(uint64_t *a, int n) {{")
    print("  uint64_t s = 0;")
    print(f"  for (int i = 0; i < n; i++) {{ s = (s * 1315423911ULL + a[i] + {f}) ^ (s >> 7); if (s & {1 + (f%15)}) s += a[i] * {f+3}; }}")
    print("  return s;")
    print("}")
' > "$TMP_C"

read_64k() {
  printf "%s %s" \
    "$(cat /sys/kernel/mm/transparent_hugepage/hugepages-64kB/stats/anon_fault_alloc)" \
    "$(cat /sys/kernel/mm/transparent_hugepage/hugepages-64kB/stats/anon_fault_fallback)"
}

run_suite() {
  local label="$1"
  echo ""
  echo "=== ${label} (64kB=$(grep -o '\[.*\]' "$THP_64"), defrag=$(grep -o '\[.*\]' "$THP_DEFRAG")) ==="

  local b a ba bf aa af
  b="$(read_64k)"
  local r1
  r1="$("$BIN" mthp default 256 8000000)"
  a="$(read_64k)"
  read -r ba bf <<<"$b"; read -r aa af <<<"$a"
  printf "  %-22s | %s | +64K(alloc=%d,fb=%d)\n" "256MiB default chase" "$r1" "$((aa-ba))" "$((af-bf))"

  b="$(read_64k)"
  local r2
  r2="$(/usr/bin/time -f "wall_s=%e maxrss_kib=%M minflt=%R" clang-21 -O2 -c "$TMP_C" -o "$TMP_O" 2>&1 >/dev/null)"
  a="$(read_64k)"
  read -r ba bf <<<"$b"; read -r aa af <<<"$a"
  printf "  %-22s | %s | +64K(alloc=%d,fb=%d)\n" "clang-21 -O2" "$r2" "$((aa-ba))" "$((af-bf))"

  local py='import json; d=[{"i":i,"s":f"v_{i}","a":list(range(i%10))} for i in range(45000)]; s=json.dumps(d); [json.loads(s) for _ in range(4)]'
  b="$(read_64k)"
  local r3
  r3="$(/usr/bin/time -f "wall_s=%e maxrss_kib=%M minflt=%R" python3 -c "$py" 2>&1 >/dev/null)"
  a="$(read_64k)"
  read -r ba bf <<<"$b"; read -r aa af <<<"$a"
  printf "  %-22s | %s | +64K(alloc=%d,fb=%d)\n" "python3 JSON churn" "$r3" "$((aa-ba))" "$((af-bf))"
}

echo "madvise" > "$THP_64"
echo "madvise" > "$THP_DEFRAG"
run_suite "[A] Stock 64kB=madvise (4 KiB pages for normal apps)"

echo "always" > "$THP_64"
echo "defer+madvise" > "$THP_DEFRAG"
run_suite "[B] 64kB=always + defrag=defer+madvise (2M stays madvise)"
