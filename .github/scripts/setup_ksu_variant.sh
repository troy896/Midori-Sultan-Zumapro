#!/usr/bin/env bash
set -euo pipefail

HOOK_MODE="${HOOK_MODE:-branch link hijacking}"
USE_SUSFS="${USE_SUSFS:-true}"
SUSFS_COMMIT="${SUSFS_COMMIT:-}"
KERNEL_DIR="${KERNEL_DIR:-$(pwd)}"
WORK_DIR="${WORK_DIR:-$(cd "${KERNEL_DIR}/.." && pwd)}"
CLONE_RETRY="${KERNEL_DIR}/.github/scripts/git_clone_retry.sh"

cd "$KERNEL_DIR"

echo "[+] Setting up otg_host_shim..."
OTG_SHIM_DIR="${WORK_DIR}/otg_host_shim"
rm -rf "$OTG_SHIM_DIR"
bash "$CLONE_RETRY" "$OTG_SHIM_DIR" --depth=1 -b R12_16 https://github.com/leegarchat/twrp_device_google_pixels.git
cp "$OTG_SHIM_DIR/include/source/otg_host_shim/otg_host_shim.c" \
  "$KERNEL_DIR/google-modules/soc/gs/drivers/usb/dwc3/"
patch -p1 --batch --forward < "$KERNEL_DIR/.github/patches/sultan/otg_host_shim.patch"

clone_susfs() {
  local susfs_dir="${WORK_DIR}/susfs4ksu"
  local susfs_repo="https://gitlab.com/simonpunk/susfs4ksu"
  rm -rf "$susfs_dir"
  git ls-remote "$susfs_repo" >/dev/null 2>&1 || susfs_repo="https://github.com/midori01/susfs4ksu"
  if [ -n "$SUSFS_COMMIT" ]; then
    bash "$CLONE_RETRY" "$susfs_dir" "$susfs_repo"
    git -C "$susfs_dir" checkout "$SUSFS_COMMIT"
  else
    bash "$CLONE_RETRY" "$susfs_dir" --depth 1 --branch gki-android14-6.1 "$susfs_repo"
  fi
  cp "$susfs_dir"/kernel_patches/fs/* fs/
  cp "$susfs_dir"/kernel_patches/include/linux/* include/linux/
  echo "$susfs_dir"
}

echo "[+] Setting up MidoriSU-XX (hook_mode=${HOOK_MODE})..."
COMMIT_COUNT=$(curl -s \
  ${GITHUB_TOKEN:+-H "Authorization: Bearer ${GITHUB_TOKEN}"} \
  "https://api.github.com/repos/midori01/KernelSU/commits?per_page=1" \
  -I 2>&1 | grep -i "^link:" | grep -oP '&page=\K\d+(?=>; rel="last")' || true)
KSU_VERSION=$((30999 + ${COMMIT_COUNT:-0}))
export KSU_VERSION

rm -rf KernelSU
bash "$CLONE_RETRY" KernelSU --branch rebase "https://github.com/RexxSU/KernelSU.git"
bash "$KERNEL_DIR/.github/scripts/setup_ksu.sh"

kp() {
  local patch_file
  patch_file="$(mktemp)"
  curl -sSfL --retry 5 --retry-all-errors --retry-delay 10 \
    -o "$patch_file" "https://github.com/midori01/KernelSU/commit/$1.patch"
  patch -p1 -d KernelSU < "$patch_file"
  rm -f "$patch_file"
}

kp xx~1
SELINUX_HIDE_FIX="$KERNEL_DIR/.github/patches/kernelsu-xx-selinux-hide-ct.patch"
if patch -p1 -d KernelSU --forward --dry-run < "$SELINUX_HIDE_FIX" > /dev/null 2>&1; then
  echo "[+] Applying kernelsu-xx-selinux-hide-ct.patch..."
  patch -p1 -d KernelSU --forward < "$SELINUX_HIDE_FIX"
fi
ln -sfn ../KernelSU/kernel drivers/kernelsu
grep -q "kernelsu" drivers/Makefile || echo 'obj-$(CONFIG_KSU) += kernelsu/' >> drivers/Makefile
grep -q "drivers/kernelsu/Kconfig" drivers/Kconfig || sed -i '/endmenu/i source "drivers/kernelsu/Kconfig"' drivers/Kconfig

if [ "$HOOK_MODE" = "branch link hijacking" ]; then
  for name in kernelsu-xx-bl-execve-fallback kernelsu-xx-mirror-skip-foreign; do
    FIX="$KERNEL_DIR/.github/patches/$name.patch"
    if patch -p1 -d KernelSU --forward --dry-run < "$FIX" > /dev/null 2>&1; then
      patch -p1 -d KernelSU --forward < "$FIX"
    fi
  done
else
  patch -p1 --batch --forward < "$KERNEL_DIR/.github/patches/android14-6.1/scope-min-manual-hooks-v2.3.patch"
fi

if [ "$USE_SUSFS" = "true" ]; then
  echo "[+] Applying de-inlined SUSFS for MidoriSU-XX..."
  clone_susfs > /dev/null
  bash "$KERNEL_DIR/.github/scripts/susfs_deinlined.sh" \
    "$KERNEL_DIR/.github/patches/android14-6.1/50_add_susfs_in_gki-android14-6.1.patch" \
    deinlined.patch
  patch -p1 --batch --forward < deinlined.patch
  rm -f deinlined.patch
  kp xx
fi

echo "[+] MidoriSU-XX setup complete."
