#!/usr/bin/env bash
set -euo pipefail

VARIANT="${VARIANT:-MidoriSU-XX}"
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

case "$VARIANT" in
  MidoriSU-XX)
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
    ;;

  KernelSU-Next)
    if [ "$USE_SUSFS" != "true" ]; then
      echo "::error::KernelSU-Next requires USE_SUSFS=true on this Sultan kernel (CONFIG_KPROBES is disabled)." >&2
      exit 1
    fi

    echo "[+] Setting up KernelSU-Next (dev) with inline SUSFS..."
    rm -rf KernelSU-Next
    bash "$CLONE_RETRY" KernelSU-Next -b dev https://github.com/KernelSU-Next/KernelSU-Next.git
    ln -sfn ../KernelSU-Next/kernel drivers/kernelsu
    grep -q "kernelsu" drivers/Makefile || echo 'obj-$(CONFIG_KSU) += kernelsu/' >> drivers/Makefile
    grep -q "drivers/kernelsu/Kconfig" drivers/Kconfig || sed -i '/endmenu/i source "drivers/kernelsu/Kconfig"' drivers/Kconfig

    SUSFS_DIR="$(clone_susfs)"
    echo "[+] Applying full inline 50_add_susfs_in_gki-android14-6.1.patch..."
    patch -p1 --batch --forward < "$KERNEL_DIR/.github/patches/android14-6.1/50_add_susfs_in_gki-android14-6.1.patch"

    ANTE0_PATCHES="${WORK_DIR}/ante0_kernel_patches"
    rm -rf "$ANTE0_PATCHES"
    bash "$CLONE_RETRY" "$ANTE0_PATCHES" --depth=1 https://github.com/Ante0/kernel_patches.git

    echo "[+] Applying 10_enable_susfs_for_ksu.patch (expected rejects fixed below)..."
    patch -p1 --batch --forward -d KernelSU-Next < "$SUSFS_DIR/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch" || true

    apply_ksu_next_patch() {
      local label="$1"
      local pfile="$2"
      if patch -p1 --batch --forward --dry-run -d KernelSU-Next < "$pfile" >/dev/null 2>&1; then
        echo "[+] Applying $label"
        patch -p1 --batch --forward -d KernelSU-Next < "$pfile"
      elif git -C KernelSU-Next apply --reverse --check < "$pfile" >/dev/null 2>&1; then
        echo "[*] Already applied, skipping: $label"
      else
        echo "[+] Applying $label"
        patch -p1 --batch --forward -d KernelSU-Next < "$pfile"
      fi
    }

    FIX_DIR="$ANTE0_PATCHES/next/susfs_fix_patches/v2.2.0"
    for pf in \
      fix_Kbuild.patch \
      fix_dispatch.c.patch \
      fix_init.c.patch \
      fix_kernel_umount.c.patch \
      fix_sucompat.c.patch \
      fix_supercall.c.patch \
      fix_selinux.c.patch \
      fix_ksu.h.patch \
      fix_rules.c.patch \
      fix_pkg_observer.c.patch \
      ksu_toolkit.patch \
      overwrite_hook_mode.patch
    do
      apply_ksu_next_patch "Ante0 fix patch: $pf" "$FIX_DIR/$pf"
    done

    for pf in fix_setuid_hook.c.patch fix_app_profile.c.patch; do
      apply_ksu_next_patch "repo-local rebased patch: $pf" "$KERNEL_DIR/.github/patches/ksu-next/$pf"
    done

    find KernelSU-Next -type f \( -name '*.rej' -o -name '*.orig' \) -delete

    if grep -qE "ksu_mark_task|ksu_unmark_current|tp_marker" \
      KernelSU-Next/kernel/hook/setuid_hook.c \
      KernelSU-Next/kernel/policy/app_profile.c; then
      echo "::error::Unresolved tp_marker/ksu_mark_task references remain in KernelSU-Next!" >&2
      exit 1
    fi
    if grep -q "depends on KPROBES" KernelSU-Next/kernel/Kconfig; then
      echo "::error::depends on KPROBES still present in KernelSU-Next/kernel/Kconfig!" >&2
      exit 1
    fi
    echo "[+] KernelSU-Next + inline SUSFS setup verified."
    ;;

  *)
    echo "::error::Unknown VARIANT '$VARIANT' (expected MidoriSU-XX or KernelSU-Next)" >&2
    exit 1
    ;;
esac
