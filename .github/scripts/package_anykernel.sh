#!/usr/bin/env bash
set -euo pipefail

VARIANT="${1:-${VARIANT:-MidoriSU-XX}}"
EXTRA_SUFFIX="${2:-${EXTRA_SUFFIX:-}}"
KERNEL_DIR="${KERNEL_DIR:-kernel}"
OUT_DIR="$(cd "${OUT_DIR:-.}" && pwd)"

IMAGE="${KERNEL_DIR}/out/arch/arm64/boot/Image.lz4"
DTB_DIR="${KERNEL_DIR}/out/google-devices/zumapro/dts"

[ -f "$IMAGE" ] || { echo "::error::Image.lz4 missing at $IMAGE!"; exit 1; }
ls "$DTB_DIR"/*.dtb >/dev/null 2>&1 || { echo "::error::DTB files missing in $DTB_DIR!"; exit 1; }

SHORT_SHA="$(git -C "$KERNEL_DIR" rev-parse --short HEAD)"
ZIP_NAME="Midori-Sultan-Zumapro-komodo-${VARIANT}${EXTRA_SUFFIX}-$(date +%Y%m%d)-${SHORT_SHA}.zip"

rm -rf anykernel
git clone --depth=1 --branch sultan-17-zumapro https://github.com/Ante0/AnyKernel3.git anykernel

cp "$IMAGE" anykernel/Image.lz4
cat "$DTB_DIR"/*.dtb > anykernel/dtb
[ -s anykernel/dtb ] || { echo "::error::Concatenated dtb is empty!"; exit 1; }

# Customize kernel.string while preserving Ante0's AnyKernel3 script and Issue #39 Image.lz4 failsafe
sed -i "s|^kernel\.string=.*|kernel.string=Midori-Sultan-Zumapro (${VARIANT}${EXTRA_SUFFIX}) for Pixel 9 series|" anykernel/anykernel.sh

(
  cd anykernel
  zip -r9 "${OUT_DIR}/${ZIP_NAME}" . -x ".git/*" -x ".github/*" -x "*.zip" -x "README.md"
)

[ -s "${OUT_DIR}/${ZIP_NAME}" ] || { echo "::error::Failed to create ${OUT_DIR}/${ZIP_NAME}!"; exit 1; }

if [ -n "${GITHUB_ENV:-}" ]; then
  echo "ZIP_NAME=${ZIP_NAME}" >> "$GITHUB_ENV"
fi

echo "[+] Packaged ${ZIP_NAME}"
