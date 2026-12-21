#!/usr/bin/env bash
# ==============================================================================
# install-exp-release.sh
# Downloads and installs a specific f0x-exp kernel release from GitHub Releases
# on rubenmgoncalves/f0x-exp side-by-side with your daily-driver kernel.
#
# Usage:
#   ./kernel/install-exp-release.sh                  # List available releases
#   ./kernel/install-exp-release.sh v7.4.0-rc7-f0x-exp-s1
# ==============================================================================

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GH_REPO="rubenmgoncalves/f0x-exp"
WORK_DIR="${REPO_DIR}/work"
KERNEL_BUILDER="${KERNEL_BUILDER:-$(cd "${REPO_DIR}/../kernel-builder" 2>/dev/null && pwd || echo "${HOME}/kernel-builder")}"

if [[ $# -lt 1 ]]; then
    echo "Available f0x-exp kernel releases on ${GH_REPO}:"
    gh release list --repo "$GH_REPO" --limit 15
    echo ""
    echo "Install one with:  $0 <release-tag>"
    exit 0
fi

TAG="$1"
DEST="${WORK_DIR}/${TAG}"
mkdir -p "$DEST"

echo "[f0x-exp] Downloading release ${TAG} from ${GH_REPO} -> ${DEST}..."
gh release download "$TAG" --repo "$GH_REPO" --dir "$DEST" --clobber

(
    cd "$DEST"
    if [[ -f SHA256SUMS ]]; then
        echo "[f0x-exp] Verifying SHA256SUMS..."
        sha256sum -c SHA256SUMS
    fi
)

IMG_DEB="$(ls -1 "${DEST}"/linux-image-*.deb | head -n 1)"
HDR_DEB="$(ls -1 "${DEST}"/linux-headers-*.deb | head -n 1)"
KREL="$(dpkg-deb -f "$IMG_DEB" Package | sed 's/^linux-image-//')"

if [[ "$KREL" == "$(uname -r)" ]]; then
    echo "[f0x-exp] WARNING: ${KREL} matches your currently running kernel! Aborting to avoid overwriting running kernel." >&2
    exit 1
fi

NV_VER="$(ls -1d /usr/src/nvidia-* 2>/dev/null | sed 's|/usr/src/nvidia-||' | sort -V | tail -n 1 || true)"
if [[ -n "$NV_VER" && -x "${KERNEL_BUILDER}/scripts/patch-nvidia-dkms.sh" ]]; then
    sudo "${KERNEL_BUILDER}/scripts/patch-nvidia-dkms.sh" "$KREL" "$NV_VER" --patch-only || true
fi

echo "[f0x-exp] Installing ${KREL} side-by-side (requires sudo)..."
sudo dpkg -i "$HDR_DEB" "$IMG_DEB"

echo "[f0x-exp] Checking DKMS status for ${KREL}..."
dkms status -k "$KREL" || true

VMLINUX_ZST="$(ls -1 "${DEST}"/vmlinux-*.zst 2>/dev/null | head -n 1 || true)"
echo ""
echo "============================================================"
echo "Installed ${KREL} side-by-side!"
if [[ -n "$VMLINUX_ZST" ]]; then
    cp -f "$VMLINUX_ZST" "${WORK_DIR}/"
    echo "Saved matching vmlinux -> ${WORK_DIR}/$(basename "$VMLINUX_ZST")"
fi
echo "To one-shot boot into ${KREL} (keeping your default GRUB entry safe):"
echo "  grep -n \"${KREL}\" /boot/grub/grub.cfg | head -n 3"
echo "  sudo grub-reboot \"Advanced options for Ubuntu>Ubuntu, with Linux ${KREL}\" && sudo reboot"
echo "============================================================"
