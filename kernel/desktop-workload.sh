#!/usr/bin/env bash
# ==============================================================================
# desktop-workload.sh
# Hands-free, isolated real-desktop workload generator for AutoFDO & Propeller
# LBR kernel profiling on Tiger Lake + GNOME Wayland + 8 GiB RAM + ZRAM.
#
# Launches real desktop apps in temporary isolated profiles (never touches your
# real browser tabs, VS Code workspaces, Obsidian vaults, Zotero library, or
# LibreOffice config) while mixing YouTube/web rendering, GPU RPS bursts,
# MGLRU-FG / ZRAM working-set churn, VFS/NVMe ext4 traffic, and TLS/BBR3 I/O.
#
# Usage:
#   ./kernel/desktop-workload.sh [--duration 150] [--no-gui]
# ==============================================================================

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DURATION=150
NO_GUI=0

GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[desktop-load]${NC} $*"; }
info() { echo -e "${BLUE}[info]${NC} $*"; }
warn() { echo -e "${YELLOW}[warn]${NC} $*"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --duration) DURATION="$2"; shift 2 ;;
        --no-gui)   NO_GUI=1; shift ;;
        -h|--help)  sed -n '2,15p' "$0"; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 1 ;;
    esac
done

if [[ $EUID -eq 0 ]]; then
    echo "[desktop-load] Run as your normal desktop user (not root)." >&2
    exit 1
fi

# Auto-detect live GNOME Wayland/X11 session env if invoked from a minimal env
UID_NUM="$(id -u)"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/${UID_NUM}}"
if [[ -z "${WAYLAND_DISPLAY:-}" ]]; then
    for sock in "${XDG_RUNTIME_DIR}"/wayland-*; do
        if [[ -S "$sock" ]]; then
            export WAYLAND_DISPLAY="$(basename "$sock")"
            break
        fi
    done
fi
export DISPLAY="${DISPLAY:-:0}"
if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" && -S "${XDG_RUNTIME_DIR}/bus" ]]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"
fi

if [[ "$NO_GUI" -eq 0 && -z "${WAYLAND_DISPLAY:-}" && -z "${DISPLAY:-}" ]]; then
    warn "No Wayland/X11 display detected; falling back to --no-gui mode."
    NO_GUI=1
fi

SANDBOX="$(mktemp -d /tmp/f0x-desktop-workload.XXXXXX)"
PIDS=()
NAUTILUS_WAS_RUNNING=0
pgrep -u "$USER" -x nautilus >/dev/null 2>&1 && NAUTILUS_WAS_RUNNING=1 || true
PAPERS_WAS_RUNNING=0
pgrep -u "$USER" -x papers >/dev/null 2>&1 && PAPERS_WAS_RUNNING=1 || true

spawn_bg() {
    # Launch in its own process group (setsid) so cleanup kills entire app trees cleanly
    setsid "$@" >/dev/null 2>&1 &
    PIDS+=("$!")
}

cleanup() {
    trap - EXIT INT TERM
    log "Stopping temporary workload apps and cleaning sandbox..."
    # Close nautilus / papers only if we started them
    if [[ "$NAUTILUS_WAS_RUNNING" -eq 0 ]] && pgrep -u "$USER" -x nautilus >/dev/null 2>&1; then
        nautilus -q >/dev/null 2>&1 || true
    fi
    if [[ "$PAPERS_WAS_RUNNING" -eq 0 ]] && pgrep -u "$USER" -x papers >/dev/null 2>&1; then
        pkill -TERM -u "$USER" -x papers 2>/dev/null || true
    fi
    # Graceful SIGTERM to every spawned process group
    for pid in "${PIDS[@]}"; do
        kill -TERM -- "-${pid}" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    done
    sleep 2
    # Force-kill any stragglers strictly inside our sandbox
    for pid in "${PIDS[@]}"; do
        kill -KILL -- "-${pid}" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    done
    pkill -9 -f "$SANDBOX" 2>/dev/null || true
    rm -rf "$SANDBOX"
    log "Desktop workload cleanly shut down."
}
trap cleanup EXIT INT TERM

START_TS="$(date +%s)"
END_TS=$(( START_TS + DURATION ))
remaining() {
    local now rem
    now="$(date +%s)"
    rem=$(( END_TS - now ))
    (( rem > 0 )) && echo "$rem" || echo 0
}

# Prepare scratch documents for LibreOffice / VFS / compression passes
mkdir -p "$SANDBOX"/{chrome,vscode,vscode-ext,obsidian,zotero,lo-profile,docs}
python3 - "$SANDBOX/docs" <<'PY'
import os, sys
out = sys.argv[1]
with open(os.path.join(out, "workload-report.html"), "w") as f:
    f.write("<html><body><h1>f0x-exp AutoFDO Desktop Profiling Document</h1>\n")
    for i in range(120):
        f.write(f"<h2>Section {i+1}: Kernel Memory, Scheduler &amp; GPU Telemetry</h2>\n")
        f.write("<p>" + ("The quick brown fox jumps over the lazy Tiger Lake page table. " * 12) + "</p>\n")
    f.write("</body></html>\n")
with open(os.path.join(out, "metrics.csv"), "w") as f:
    f.write("sample,ipc_us,faults_per_s,wake_p99_us,pkg_watts\n")
    for i in range(4000):
        f.write(f"{i},{5.5 + (i % 17)*0.08:.3f},{950000 + (i % 97)*750},{60.0 + (i % 23)*0.9:.2f},{6.1 + (i % 11)*0.15:.2f}\n")

# Generate a genuinely heavy 80-page PDF (embedded RGB raster + vector curves + dense text)
# to exercise GNOME Papers (Poppler + Cairo + GTK4 + Wayland + i915 texture uploads).
import zlib
pdf_path = os.path.join(out, "heavy-workload.pdf")
num_pages = 80
img_w, img_h = 320, 200
# Build a colorful procedural RGB raster image (~192 KiB raw, reused & varied via vector overlays)
img_raw = bytearray(img_w * img_h * 3)
idx = 0
for y in range(img_h):
    for x in range(img_w):
        img_raw[idx]     = (x * 3 + y) & 0xFF
        img_raw[idx + 1] = (y * 2 + (x ^ y)) & 0xFF
        img_raw[idx + 2] = ((x * y) >> 5) & 0xFF
        idx += 3
img_z = zlib.compress(bytes(img_raw), 6)

objs = []
def add_obj(body: bytes) -> int:
    objs.append(body)
    return len(objs)

# 1: Catalog, 2: Pages, 3: Font, 4: Shared Image XObject
add_obj(b"<< /Type /Catalog /Pages 2 0 R >>")
add_obj(b"")  # placeholder for /Pages
font_id = add_obj(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
img_id = add_obj(
    f"<< /Type /XObject /Subtype /Image /Width {img_w} /Height {img_h} "
    f"/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode /Length {len(img_z)} >>\nstream\n".encode()
    + img_z + b"\nendstream"
)

page_ids = []
for p in range(1, num_pages + 1):
    # Dense vector grid + curves + embedded image + 35 lines of text per page
    cmds = [
        f"q 460 0 0 240 72 510 cm /Im1 Do Q",
        f"0.2 0.4 0.8 RG 0.8 w",
    ]
    for g in range(16):
        x0 = 72 + g * 28
        y0 = 490 - ((p * 13 + g * 19) % 120)
        cmds.append(f"{x0} 490 m {x0+14} {y0} {x0+20} {y0-40} {x0+28} 490 c S")
    cmds.append("0 0 0 rg BT /F1 10 Tf 72 470 Td 12 TL")
    cmds.append(f"(f0x-exp Heavy PDF Workload - Page {p} of {num_pages} - Poppler/GTK4/i915 Stress) Tj T*")
    for ln in range(32):
        cmds.append(
            f"(Line {ln+1:02d}: Tiger Lake MGLRU-FG AutoFDO Propeller page={p} vector+raster+glyph rendering benchmark.) Tj T*"
        )
    cmds.append("ET")
    stream_z = zlib.compress("\n".join(cmds).encode("latin1"), 6)
    cont_id = add_obj(
        f"<< /Filter /FlateDecode /Length {len(stream_z)} >>\nstream\n".encode()
        + stream_z + b"\nendstream"
    )
    page_id = add_obj(
        f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
        f"/Resources << /Font << /F1 {font_id} 0 R >> /XObject << /Im1 {img_id} 0 R >> >> "
        f"/Contents {cont_id} 0 R >>".encode()
    )
    page_ids.append(page_id)

kids = " ".join(f"{pid} 0 R" for pid in page_ids)
objs[1] = f"<< /Type /Pages /Kids [{kids}] /Count {num_pages} >>".encode()

with open(pdf_path, "wb") as pf:
    pf.write(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets = [0]
    for i, body in enumerate(objs, 1):
        offsets.append(pf.tell())
        pf.write(f"{i} 0 obj\n".encode() + body + b"\nendobj\n")
    xref_pos = pf.tell()
    pf.write(f"xref\n0 {len(objs) + 1}\n0000000000 65535 f \n".encode())
    for off in offsets[1:]:
        pf.write(f"{off:010d} 00000 n \n".encode())
    pf.write(
        f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n".encode()
    )
PY

log "Starting ${DURATION}s isolated desktop workload (GUI=$((1 - NO_GUI)), sandbox=${SANDBOX})"

# ------------------------------------------------------------------------------
# Wave 1: Chrome (YouTube 4K60 + real web sites) + background TLS/BBR3 fetches
# ------------------------------------------------------------------------------
if [[ "$NO_GUI" -eq 0 ]] && command -v google-chrome >/dev/null 2>&1; then
    info "Wave 1: Launching isolated Chrome (YouTube + Phoronix + Wikipedia + GitHub + HN + kernel.org)..."
    spawn_bg google-chrome \
        --user-data-dir="$SANDBOX/chrome" \
        --no-first-run \
        --no-default-browser-check \
        --disable-sync \
        --disable-background-networking=false \
        --autoplay-policy=no-user-gesture-required \
        --mute-audio \
        --ozone-platform-hint=auto \
        --new-window \
        "https://www.youtube.com/watch?v=aqz-KE-bpKQ" \
        "https://www.phoronix.com/" \
        "https://en.wikipedia.org/wiki/Linux_kernel" \
        "https://github.com/torvalds/linux" \
        "https://news.ycombinator.com/" \
        "https://www.kernel.org/"
fi

# Real network / TLS / TCP BBR3 / DNS churn in background
spawn_bg bash -c '
    urls=(
        "https://www.kernel.org/"
        "https://www.phoronix.com/"
        "https://en.wikipedia.org/wiki/Linux_kernel"
        "https://news.ycombinator.com/"
        "https://github.com/torvalds/linux"
        "https://lore.kernel.org/lkml/"
    )
    end_ts="'"$END_TS"'"
    while (( $(date +%s) < end_ts - 8 )); do
        for u in "${urls[@]}"; do
            curl -sS -L --max-time 8 -o /dev/null "$u" 2>/dev/null &
        done
        wait || true
        sleep 4
    done
'

sleep $(( $(remaining) > 12 ? 12 : $(remaining) ))

# ------------------------------------------------------------------------------
# Wave 2: Productivity suite (VS Code, LibreOffice, Obsidian, Zotero, Files)
# ------------------------------------------------------------------------------
if [[ "$NO_GUI" -eq 0 && $(remaining) -gt 20 ]]; then
    info "Wave 2: Launching isolated VS Code, LibreOffice, Obsidian, Zotero & Files..."

    if command -v code >/dev/null 2>&1; then
        spawn_bg code \
            --user-data-dir="$SANDBOX/vscode" \
            --extensions-dir="$SANDBOX/vscode-ext" \
            --disable-workspace-trust \
            --new-window \
            "$REPO_DIR"
        sleep 3
    fi

    if command -v libreoffice >/dev/null 2>&1; then
        spawn_bg libreoffice \
            "-env:UserInstallation=file://${SANDBOX}/lo-profile" \
            --norestore --nologo \
            "$SANDBOX/docs/workload-report.html"
        sleep 3
    fi

    if command -v obsidian >/dev/null 2>&1; then
        spawn_bg obsidian \
            --user-data-dir="$SANDBOX/obsidian" \
            --ozone-platform-hint=auto
        sleep 3
    fi

    ZOTERO_BIN=""
    for cand in "$HOME/Apps/zotero/zotero" "$(command -v zotero 2>/dev/null || true)"; do
        if [[ -n "$cand" && -x "$cand" ]]; then
            ZOTERO_BIN="$cand"
            break
        fi
    done
    if [[ -n "$ZOTERO_BIN" ]]; then
        spawn_bg "$ZOTERO_BIN" -profile "$SANDBOX/zotero" -no-remote
        sleep 3
    fi

    if command -v nautilus >/dev/null 2>&1; then
        spawn_bg nautilus --new-window "$REPO_DIR"
        sleep 2
    fi

    # Open heavy 80-page PDF in GNOME Document Viewer (Papers) and scroll/jump through pages
    PDF_VIEWER=""
    for v in papers evince; do
        command -v "$v" >/dev/null 2>&1 && { PDF_VIEWER="$v"; break; }
    done
    if [[ -n "$PDF_VIEWER" && -f "$SANDBOX/docs/heavy-workload.pdf" ]]; then
        info "Wave 2b: Opening heavy 80-page PDF in Document Viewer (${PDF_VIEWER}) with live page scrolling..."
        spawn_bg "$PDF_VIEWER" -i 1 "$SANDBOX/docs/heavy-workload.pdf"
        sleep 2
        spawn_bg bash -c '
            viewer="'"$PDF_VIEWER"'"
            pdf="'"$SANDBOX/docs/heavy-workload.pdf"'"
            end_ts="'"$END_TS"'"
            pages=(5 12 20 29 38 47 56 65 74 80 60 40 22 8)
            idx=0
            while (( $(date +%s) < end_ts - 8 )); do
                pg="${pages[$(( idx % ${#pages[@]} ))]}"
                "$viewer" -i "$pg" "$pdf" >/dev/null 2>&1 || true
                idx=$((idx + 1))
                sleep 3
            done
        '
    fi
fi

# ------------------------------------------------------------------------------
# Wave 3: Concurrent GPU RPS + MGLRU-FG / ZRAM working set + ext4/VFS + PDF/zstd
# ------------------------------------------------------------------------------
if [[ $(remaining) -gt 15 ]]; then
    info "Wave 3: Running concurrent GPU, MGLRU-FG/ZRAM, ext4/f0x-pace & build/VFS sweeps (~$(remaining)s left)..."

    # 3a. Intel i915 GPU + Wayland rendering sweeps (exercises i915 RPS + dma-buf + GEM)
    if [[ "$NO_GUI" -eq 0 ]] && command -v glmark2-wayland >/dev/null 2>&1; then
        spawn_bg bash -c '
            end_ts="'"$END_TS"'"
            while (( $(date +%s) < end_ts - 10 )); do
                timeout 14 glmark2-wayland --off-screen --size 1280x720 -b build:duration=4 -b shading:duration=4 -b ideas:duration=4 >/dev/null 2>&1 || true
                sleep 3
            done
        '
    fi

    # 3b. Gentle MGLRU-FG + ZRAM working-set churn (safe: capped at <= 1.2 GiB, leaves plenty of headroom)
    spawn_bg python3 - "$END_TS" <<'PY'
import mmap, os, sys, time

end_ts = int(sys.argv[1])
# Check available RAM + ZRAM so we never cause OOM on 8 GiB systems
avail_mb = 1500
with open("/proc/meminfo") as f:
    for line in f:
        if line.startswith("MemAvailable:"):
            avail_mb = int(line.split()[1]) // 1024
            break

# Keep working set conservative (hot 160 MiB touched frequently + cold streaming 384-640 MiB)
hot_mb = min(160, max(64, avail_mb // 10))
cold_mb = min(512, max(128, avail_mb // 4))

hot = mmap.mmap(-1, hot_mb * 1024 * 1024)
# Initialize hot pages once
for off in range(0, len(hot), 4096):
    hot[off] = (off >> 12) & 0xFF

tick = 0
while time.time() < end_ts - 6:
    # Touch hot pages repeatedly -> triggers MGLRU-FG frequency promotion
    for _ in range(3):
        for off in range(0, len(hot), 4096):
            hot[off] = (hot[off] + 1) & 0xFF
    # Allocate & stream a cold slab -> pushes mild pressure into MGLRU + ZRAM LZ4
    cold = mmap.mmap(-1, cold_mb * 1024 * 1024)
    step = 4096
    for off in range(0, len(cold), step):
        cold[off] = (tick + (off >> 12)) & 0xFF
    time.sleep(0.5)
    cold.close()
    tick += 1
    time.sleep(1.5)

hot.close()
PY

    # 3c. VFS / ext4 / f0x-pace / zstd / git / LibreOffice headless PDF export bursts
    spawn_bg bash -c '
        sandbox="'"$SANDBOX"'"
        repo="'"$REPO_DIR"'"
        end_ts="'"$END_TS"'"
        iter=0
        while (( $(date +%s) < end_ts - 8 )); do
            iter=$((iter + 1))
            # Directory tree walk + stat storm (dcache / inode / ext4)
            find "$repo" /usr/include /usr/share/doc -maxdepth 3 -type f 2>/dev/null | head -n 4000 | xargs -r stat >/dev/null 2>&1 || true
            # Git + grep across workspace
            git -C "$repo" status --short >/dev/null 2>&1 || true
            git -C "$repo" log -n 40 --stat >/dev/null 2>&1 || true
            # File create + fsync + zstd compress/decompress + unlink (ext4 + f0x-pace)
            dd if=/dev/urandom of="${sandbox}/blob_${iter}.bin" bs=1M count=24 conv=fsync status=none 2>/dev/null || true
            zstd -q -T0 -3 -f "${sandbox}/blob_${iter}.bin" -o "${sandbox}/blob_${iter}.bin.zst" 2>/dev/null || true
            zstd -q -d -f "${sandbox}/blob_${iter}.bin.zst" -o "${sandbox}/blob_${iter}.out" 2>/dev/null || true
            rm -f "${sandbox}/blob_${iter}.bin" "${sandbox}/blob_${iter}.bin.zst" "${sandbox}/blob_${iter}.out"
            # Occasional LibreOffice headless conversion (separate profile dir)
            if (( iter == 1 )) && command -v libreoffice >/dev/null 2>&1; then
                libreoffice "-env:UserInstallation=file://${sandbox}/lo-headless" \
                    --headless --convert-to pdf --outdir "${sandbox}/docs" \
                    "${sandbox}/docs/workload-report.html" >/dev/null 2>&1 || true
            fi
            # High-DPI Poppler PDF page rasterization + text extraction (mirrors Document Viewer rendering)
            if command -v pdftoppm >/dev/null 2>&1 && [[ -f "${sandbox}/docs/heavy-workload.pdf" ]]; then
                p_start=$(( ((iter - 1) * 8) % 70 + 1 ))
                p_end=$(( p_start + 7 ))
                pdftoppm -r 150 -f "$p_start" -l "$p_end" "${sandbox}/docs/heavy-workload.pdf" "${sandbox}/pdf_page" >/dev/null 2>&1 || true
                rm -f "${sandbox}"/pdf_page*.ppm 2>/dev/null || true
            fi
            if command -v pdftotext >/dev/null 2>&1 && [[ -f "${sandbox}/docs/heavy-workload.pdf" ]]; then
                pdftotext "${sandbox}/docs/heavy-workload.pdf" /dev/null 2>/dev/null || true
            fi
            sleep 2
        done
    '

    # 3d. Mid-run Chrome tab/process churn (second short-lived browser window for execve/mmap/munmap paths)
    if [[ "$NO_GUI" -eq 0 ]] && command -v google-chrome >/dev/null 2>&1 && [[ $(remaining) -gt 35 ]]; then
        sleep 20
        if [[ $(remaining) -gt 15 ]]; then
            info "Wave 3b: Opening secondary Chrome documentation burst (execve/page-fault churn)..."
            timeout 20 google-chrome \
                --user-data-dir="$SANDBOX/chrome-burst" \
                --no-first-run --no-default-browser-check --disable-sync --mute-audio \
                --ozone-platform-hint=auto --new-window \
                "https://docs.kernel.org/admin-guide/mm/multigen_lru.html" \
                "https://lwn.net/" >/dev/null 2>&1 || true
            rm -rf "$SANDBOX/chrome-burst" 2>/dev/null || true
        fi
    fi
fi

# Wait out the remainder of the requested duration
REM="$(remaining)"
if (( REM > 0 )); then
    info "Holding desktop workload active for remaining ${REM}s..."
    sleep "$REM"
fi
