#!/usr/bin/env python3
"""Patch downloaded companion module ZIPs in-place before CI upload/release.

Supported patches:
- --patch-rkpscope: Teach RKP-Scope-*.zip to recognize KRINTEGRITY's vendored
  CustomMyKeymint backend under /data/adb/modules/krintegrity/krintegrity_backends/omk.
- --patch-krintegrity: Teach krintegrity_backends/omk/daemon to honor managed
  rkp_scope / disable_strongbox keymint wrappers in /data/adb/omk/keymint, and
  keep Play/GMS wipe defaults disabled.
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

RKP_OMK_HELPERS_ANCHOR = "eval_omk_strongbox_gating() {"
RKP_OMK_HELPERS_GUARD = "rkp_resolve_omk_mod_dir()"
RKP_OMK_HELPERS_BLOCK = """rkp_omk_mod_is_enabled() {
  _omk_d="${1:-$OMK_MOD_DIR}"
  [ -n "$_omk_d" ] && [ -d "$_omk_d" ] || return 1
  [ ! -f "$_omk_d/disable" ] && [ ! -f "$_omk_d/remove" ] || return 1
  case "$_omk_d" in
    /data/adb/modules/krintegrity/*)
      [ ! -f /data/adb/modules/krintegrity/disable ] && [ ! -f /data/adb/modules/krintegrity/remove ] || return 1
      ;;
  esac
  return 0
}

rkp_resolve_omk_mod_dir() {
  if [ -n "${RKP_OMK_MOD_DIR:-}" ]; then
    printf '%s\\n' "$RKP_OMK_MOD_DIR"
    return 0
  fi
  if [ -d /data/adb/modules/oh_my_keymint ] && [ ! -f /data/adb/modules/oh_my_keymint/disable ] && [ ! -f /data/adb/modules/oh_my_keymint/remove ]; then
    printf '%s\\n' "/data/adb/modules/oh_my_keymint"
    return 0
  fi
  if [ -d /data/adb/modules/krintegrity/krintegrity_backends/omk ] && [ ! -f /data/adb/modules/krintegrity/disable ] && [ ! -f /data/adb/modules/krintegrity/remove ]; then
    printf '%s\\n' "/data/adb/modules/krintegrity/krintegrity_backends/omk"
    return 0
  fi
  printf '%s\\n' "/data/adb/modules/oh_my_keymint"
}

"""

RKP_EVAL_OLD = '  elif [ ! -d "$OMK_MOD_DIR" ] || [ -f "$OMK_MOD_DIR/disable" ] || [ -f "$OMK_MOD_DIR/remove" ]; then'
RKP_EVAL_NEW = '  elif ! rkp_omk_mod_is_enabled "$OMK_MOD_DIR"; then'

RKP_PFD_SOURCE_OLD = '. "$MODDIR/asn1_rkp.sh"'
RKP_PFD_SOURCE_GUARD = "OMK_MOD_DIR=$(rkp_resolve_omk_mod_dir)"
RKP_PFD_SOURCE_NEW = '. "$MODDIR/asn1_rkp.sh"\nOMK_MOD_DIR=$(rkp_resolve_omk_mod_dir)'

RKP_PFD_SELECT_OLD = """  if is_module_enabled oh_my_keymint; then
    if [ -r /data/misc/keystore/omk/keybox.xml ]; then
      probe_xml "Oh My Keymint" "omk" "/data/misc/keystore/omk/keybox.xml" || true
      return 0
    fi
    probe_xml "Oh My Keymint" "omk" "/data/adb/modules/oh_my_keymint/keybox.xml" && return 0
    [ -n "$KEYBOX_PATH" ] && return 0
  fi"""
RKP_PFD_SELECT_NEW = """  if is_module_enabled oh_my_keymint || { is_module_enabled krintegrity && [ -d /data/adb/modules/krintegrity/krintegrity_backends/omk ]; }; then
    if [ -r /data/misc/keystore/omk/keybox.xml ]; then
      probe_xml "Oh My Keymint" "omk" "/data/misc/keystore/omk/keybox.xml" || true
      return 0
    fi
    probe_xml "Oh My Keymint" "omk" "$OMK_MOD_DIR/keybox.xml" && return 0
    [ -n "$KEYBOX_PATH" ] && return 0
  fi"""

RKP_PFD_FALLBACK_OLD = '      omk) mod_dir="/data/adb/modules/oh_my_keymint" ;;'
RKP_PFD_FALLBACK_NEW = """      omk)
        if [ -d /data/adb/modules/oh_my_keymint ]; then
          mod_dir="/data/adb/modules/oh_my_keymint"
        elif [ -d /data/adb/modules/krintegrity/krintegrity_backends/omk ]; then
          mod_dir="/data/adb/modules/krintegrity"
        else
          mod_dir="/data/adb/modules/oh_my_keymint"
        fi
        ;;"""

RKP_WEBUI_OLD = """if [ -f "$MODDIR/asn1_rkp.sh" ]; then
  . "$MODDIR/asn1_rkp.sh"
  BUSYBOX_BIN=$(detect_busybox)"""
RKP_WEBUI_NEW = """if [ -f "$MODDIR/asn1_rkp.sh" ]; then
  . "$MODDIR/asn1_rkp.sh"
  OMK_MOD_DIR=$(rkp_resolve_omk_mod_dir)
  BUSYBOX_BIN=$(detect_busybox)"""

RKP_SB_DIR_OLD = '  omk_dir="/data/adb/modules/oh_my_keymint"'
RKP_SB_DIR_NEW = '  omk_dir=$(rkp_resolve_omk_mod_dir)'

RKP_SB_WRAP_OLD = 'OMK="/data/adb/modules/oh_my_keymint"'
RKP_SB_WRAP_NEW = """OMK="/data/adb/modules/oh_my_keymint"
if [ ! -d "$OMK" ] || [ -f "$OMK/disable" ] || [ -f "$OMK/remove" ]; then
  if [ -d "/data/adb/modules/krintegrity/krintegrity_backends/omk" ] &&
     [ ! -f "/data/adb/modules/krintegrity/disable" ] &&
     [ ! -f "/data/adb/modules/krintegrity/remove" ]; then
    OMK="/data/adb/modules/krintegrity/krintegrity_backends/omk"
  fi
fi"""

KRI_DAEMON_ANCHOR = """find_module_keymint() {
  # The module payload is authoritative after an upgrade. A stale hot-update
  # copy in STATE_DIR must not shadow newly bundled Rust fixes or CLI commands."""
KRI_DAEMON_GUARD = "# Managed by rkp_scope"
KRI_DAEMON_ADD = """  if [ -f "$STATE_DIR/keymint" ] && [ ! -L "$STATE_DIR/keymint" ]; then
    case "$(sed -n '2p;2q' "$STATE_DIR/keymint" 2>/dev/null)" in
      '# Managed by rkp_scope'|'# Managed by disable_strongbox module')
        echo "$STATE_DIR/keymint"
        return 0
        ;;
    esac
  fi"""

KRI_GMS_FIRSTCLEAR_PATH = "features/gms_firstclear.sh"
KRI_GMS_FIRSTCLEAR_NOOP = """#!/system/bin/sh
# Disabled by patch_companion_modules.py: skip the one-time
# `pm clear com.google.android.gms` on first flash/consecration so Google
# accounts, Wallet cards, and Wear OS pairings stay intact.
MODDIR=${0%/*}
[ -f "$MODDIR/../lib/common.sh" ] && . "$MODDIR/../lib/common.sh"
[ -f "$MODDIR/../lib/constants.sh" ] && . "$MODDIR/../lib/constants.sh"
: "${GMS_FIRSTCLEAR_MARKER:=$SPECTER_DIR/.gms_firstclear_done}"
[ -n "${SPECTER_DIR:-}" ] && mkdir -p "$SPECTER_DIR" 2>/dev/null || true
: > "$GMS_FIRSTCLEAR_MARKER" 2>/dev/null || true
if command -v log_i >/dev/null 2>&1; then
  log_i "GMS_FIRSTCLEAR" "Disabled by patch: skipping first-time GMS data/cache clear"
fi
exit 0
"""

KRI_ACTION_FIRSTCLEAR_OLD = '  if _feature_should_run "firstboot_gms_clear" 1; then'
KRI_ACTION_FIRSTCLEAR_NEW = '  if _feature_should_run "firstboot_gms_clear" 0; then'

KRI_CONST_FIRSTCLEAR_OLD = "toggle_firstboot_gms_clear:1"
KRI_CONST_FIRSTCLEAR_NEW = "toggle_firstboot_gms_clear:0"

KRI_CONST_REATTEST_ANCHOR = "toggle_action_gms_force_stop:1 toggle_action_gms_clear_data:0"
KRI_CONST_REATTEST_NEW = (
    "toggle_action_gms_force_stop:1 toggle_action_gms_clear_data:0\n"
    "toggle_action_play_reattest:0"
)

KRI_PLAYREPORT_PATH = "features/play_report.sh"
KRI_PLAYREPORT_OLD = "_reattest=$(cfg_get toggle_action_play_reattest 1)"
KRI_PLAYREPORT_NEW = "_reattest=$(cfg_get toggle_action_play_reattest 0)"


def require_replace_once(
    text: str,
    old: str,
    new: str,
    label: str,
    guard: str | None = None,
) -> tuple[str, bool]:
    if guard and guard in text:
        print(f"[=] {label}: already patched")
        return text, False
    if new in text and (guard is None or guard in new):
        print(f"[=] {label}: already patched")
        return text, False
    count = text.count(old)
    if count != 1:
        raise RuntimeError(f"{label}: expected anchor exactly once, found {count}")
    print(f"[+] {label}: patched")
    return text.replace(old, new, 1), True


def clone_zipinfo(src: zipfile.ZipInfo) -> zipfile.ZipInfo:
    dst = zipfile.ZipInfo(filename=src.filename, date_time=src.date_time)
    dst.compress_type = src.compress_type
    dst.comment = src.comment
    dst.extra = src.extra
    dst.create_system = src.create_system
    dst.create_version = src.create_version
    dst.extract_version = src.extract_version
    dst.reserved = src.reserved
    dst.flag_bits = src.flag_bits
    dst.volume = src.volume
    dst.internal_attr = src.internal_attr
    dst.external_attr = src.external_attr
    return dst


def rewrite_zip_atomic(
    zip_path: Path,
    replacements: dict[str, bytes],
    additions: dict[str, tuple[bytes, int]],
    shell_checks: list[str],
) -> None:
    tmp_fd, tmp_name = tempfile.mkstemp(prefix=zip_path.name + ".", suffix=".tmp", dir=str(zip_path.parent))
    os.close(tmp_fd)
    tmp_path = Path(tmp_name)
    check_dir = Path(tempfile.mkdtemp(prefix="patch_sh_check_"))
    try:
        seen: set[str] = set()
        with zipfile.ZipFile(zip_path, "r") as zin, zipfile.ZipFile(tmp_path, "w") as zout:
            for info in zin.infolist():
                seen.add(info.filename)
                out_info = clone_zipinfo(info)
                if info.filename in replacements:
                    out_info.compress_type = zipfile.ZIP_DEFLATED
                    zout.writestr(out_info, replacements[info.filename])
                elif info.filename in additions:
                    data, mode = additions[info.filename]
                    out_info.compress_type = zipfile.ZIP_DEFLATED
                    out_info.create_system = 3
                    out_info.external_attr = (mode << 16)
                    zout.writestr(out_info, data)
                else:
                    zout.writestr(out_info, zin.read(info.filename))

            for name, (data, mode) in additions.items():
                if name in seen:
                    continue
                new_info = zipfile.ZipInfo(filename=name)
                new_info.compress_type = zipfile.ZIP_DEFLATED
                new_info.create_system = 3
                new_info.external_attr = (mode << 16)
                zout.writestr(new_info, data)

        with zipfile.ZipFile(tmp_path, "r") as zverify:
            bad = zverify.testzip()
            if bad is not None:
                raise RuntimeError(f"{zip_path.name}: corrupt ZIP entry after rewrite: {bad}")
            for rel in shell_checks:
                target = check_dir / rel.replace("/", "__")
                target.write_bytes(zverify.read(rel))
                res = subprocess.run(["sh", "-n", str(target)], capture_output=True, text=True)
                if res.returncode != 0:
                    raise RuntimeError(
                        f"{zip_path.name}: sh -n failed on {rel} (rc={res.returncode}): {res.stderr.strip()}"
                    )
                print(f"[+] {zip_path.name}: sh -n OK for {rel}")

        os.replace(tmp_path, zip_path)
    except Exception:
        if tmp_path.exists():
            tmp_path.unlink()
        raise
    finally:
        shutil.rmtree(check_dir, ignore_errors=True)


def patch_rkpscope(zip_path: Path) -> None:
    print(f"[*] Patching RKP-Scope archive: {zip_path}")
    targets = ["asn1_rkp.sh", "post-fs-data.sh", "webui_ctrl.sh", "strongbox_off.sh"]
    with zipfile.ZipFile(zip_path, "r") as zf:
        names = set(zf.namelist())
        missing = [t for t in targets if t not in names]
        if missing:
            raise RuntimeError(f"{zip_path.name}: missing expected entries: {', '.join(missing)}")
        raw = {t: zf.read(t).decode("utf-8").replace("\r\n", "\n") for t in targets}

    replacements: dict[str, bytes] = {}
    changed_any = False

    # 1. asn1_rkp.sh
    asn1 = raw["asn1_rkp.sh"]
    asn1, c1 = require_replace_once(
        asn1,
        RKP_OMK_HELPERS_ANCHOR,
        RKP_OMK_HELPERS_BLOCK + RKP_OMK_HELPERS_ANCHOR,
        f"{zip_path.name}:asn1_rkp.sh helpers",
        guard=RKP_OMK_HELPERS_GUARD,
    )
    asn1, c2 = require_replace_once(
        asn1,
        RKP_EVAL_OLD,
        RKP_EVAL_NEW,
        f"{zip_path.name}:asn1_rkp.sh eval_omk_strongbox_gating",
    )
    if c1 or c2:
        replacements["asn1_rkp.sh"] = asn1.encode("utf-8")
        changed_any = True

    # 2. post-fs-data.sh
    pfd = raw["post-fs-data.sh"]
    pfd, c3 = require_replace_once(
        pfd,
        RKP_PFD_SOURCE_OLD,
        RKP_PFD_SOURCE_NEW,
        f"{zip_path.name}:post-fs-data.sh OMK_MOD_DIR resolve",
        guard=RKP_PFD_SOURCE_GUARD,
    )
    pfd, c4 = require_replace_once(
        pfd,
        RKP_PFD_SELECT_OLD,
        RKP_PFD_SELECT_NEW,
        f"{zip_path.name}:post-fs-data.sh select_active_keybox",
    )
    pfd, c5 = require_replace_once(
        pfd,
        RKP_PFD_FALLBACK_OLD,
        RKP_PFD_FALLBACK_NEW,
        f"{zip_path.name}:post-fs-data.sh legacy fallback",
    )
    if c3 or c4 or c5:
        replacements["post-fs-data.sh"] = pfd.encode("utf-8")
        changed_any = True

    # 3. webui_ctrl.sh
    webui = raw["webui_ctrl.sh"]
    webui, c6 = require_replace_once(
        webui,
        RKP_WEBUI_OLD,
        RKP_WEBUI_NEW,
        f"{zip_path.name}:webui_ctrl.sh OMK_MOD_DIR resolve",
        guard=RKP_PFD_SOURCE_GUARD,
    )
    if c6:
        replacements["webui_ctrl.sh"] = webui.encode("utf-8")
        changed_any = True

    # 4. strongbox_off.sh
    sboff = raw["strongbox_off.sh"]
    if '. "$MODDIR/asn1_rkp.sh"' not in sboff:
        raise RuntimeError(f"{zip_path.name}:strongbox_off.sh does not source asn1_rkp.sh")
    sboff, c7 = require_replace_once(
        sboff,
        RKP_SB_DIR_OLD,
        RKP_SB_DIR_NEW,
        f"{zip_path.name}:strongbox_off.sh omk_dir resolve",
    )
    sboff, c8 = require_replace_once(
        sboff,
        RKP_SB_WRAP_OLD,
        RKP_SB_WRAP_NEW,
        f"{zip_path.name}:strongbox_off.sh wrapper OMK resolve",
        guard='OMK="/data/adb/modules/krintegrity/krintegrity_backends/omk"',
    )
    if c7 or c8:
        replacements["strongbox_off.sh"] = sboff.encode("utf-8")
        changed_any = True

    if changed_any:
        rewrite_zip_atomic(zip_path, replacements, {}, targets)
        print(f"[+] Updated {zip_path.name}")
    else:
        print(f"[=] {zip_path.name}: already fully patched")


def patch_krintegrity(zip_path: Path) -> None:
    print(f"[*] Patching KRINTEGRITY archive: {zip_path}")
    targets = [
        "action.sh",
        "krintegrity_backends/omk/daemon",
        "lib/constants.sh",
        KRI_PLAYREPORT_PATH,
    ]
    with zipfile.ZipFile(zip_path, "r") as zf:
        names = set(zf.namelist())
        missing = [t for t in targets if t not in names]
        if missing:
            raise RuntimeError(f"{zip_path.name}: missing expected entries: {', '.join(missing)}")
        has_gms_firstclear = KRI_GMS_FIRSTCLEAR_PATH in names
        read_targets = [*targets, KRI_GMS_FIRSTCLEAR_PATH] if has_gms_firstclear else list(targets)
        raw = {t: zf.read(t).decode("utf-8").replace("\r\n", "\n") for t in read_targets}

    replacements: dict[str, bytes] = {}
    changed_any = False

    # 1. action.sh (disable firstboot_gms_clear default if present)
    act = raw["action.sh"]
    if KRI_ACTION_FIRSTCLEAR_OLD in act or KRI_ACTION_FIRSTCLEAR_NEW in act:
        act, c2b = require_replace_once(
            act,
            KRI_ACTION_FIRSTCLEAR_OLD,
            KRI_ACTION_FIRSTCLEAR_NEW,
            f"{zip_path.name}:action.sh disable firstboot_gms_clear default",
        )
        if c2b:
            replacements["action.sh"] = act.encode("utf-8")
            changed_any = True
    else:
        print(f"[=] {zip_path.name}:action.sh: firstboot_gms_clear already removed upstream")

    # 2. krintegrity_backends/omk/daemon
    daemon = raw["krintegrity_backends/omk/daemon"]
    daemon, c3 = require_replace_once(
        daemon,
        KRI_DAEMON_ANCHOR,
        KRI_DAEMON_ANCHOR + "\n" + KRI_DAEMON_ADD,
        f"{zip_path.name}:krintegrity_backends/omk/daemon managed wrapper support",
        guard=KRI_DAEMON_GUARD,
    )
    if c3:
        replacements["krintegrity_backends/omk/daemon"] = daemon.encode("utf-8")
        changed_any = True

    # 3. lib/constants.sh (default toggle_firstboot_gms_clear [if present] & toggle_action_play_reattest off)
    consts = raw["lib/constants.sh"]
    c4 = False
    if KRI_CONST_FIRSTCLEAR_OLD in consts or KRI_CONST_FIRSTCLEAR_NEW in consts:
        consts, c4 = require_replace_once(
            consts,
            KRI_CONST_FIRSTCLEAR_OLD,
            KRI_CONST_FIRSTCLEAR_NEW,
            f"{zip_path.name}:lib/constants.sh disable toggle_firstboot_gms_clear default",
        )
    else:
        print(f"[=] {zip_path.name}:lib/constants.sh: toggle_firstboot_gms_clear already removed upstream")
    consts, c4b = require_replace_once(
        consts,
        KRI_CONST_REATTEST_ANCHOR,
        KRI_CONST_REATTEST_NEW,
        f"{zip_path.name}:lib/constants.sh default toggle_action_play_reattest off",
        guard="toggle_action_play_reattest:0",
    )
    if c4 or c4b:
        replacements["lib/constants.sh"] = consts.encode("utf-8")
        changed_any = True

    # 4. features/gms_firstclear.sh (neutralize first-time pm clear com.google.android.gms when present)
    if has_gms_firstclear:
        if raw[KRI_GMS_FIRSTCLEAR_PATH] == KRI_GMS_FIRSTCLEAR_NOOP:
            print(f"[=] {zip_path.name}:{KRI_GMS_FIRSTCLEAR_PATH}: already disabled")
        else:
            replacements[KRI_GMS_FIRSTCLEAR_PATH] = KRI_GMS_FIRSTCLEAR_NOOP.encode("utf-8")
            print(f"[+] {zip_path.name}:{KRI_GMS_FIRSTCLEAR_PATH}: neutralized")
            changed_any = True
    else:
        print(f"[=] {zip_path.name}:{KRI_GMS_FIRSTCLEAR_PATH}: already removed upstream")

    # 5. features/play_report.sh (report-only by default; no Play Store pm clear / GMS cache wipe)
    pr = raw[KRI_PLAYREPORT_PATH]
    pr, c5 = require_replace_once(
        pr,
        KRI_PLAYREPORT_OLD,
        KRI_PLAYREPORT_NEW,
        f"{zip_path.name}:{KRI_PLAYREPORT_PATH} disable default play_reattest clear",
    )
    if c5:
        replacements[KRI_PLAYREPORT_PATH] = pr.encode("utf-8")
        changed_any = True

    if changed_any:
        rewrite_zip_atomic(zip_path, replacements, {}, list(read_targets))
        print(f"[+] Updated {zip_path.name}")
    else:
        print(f"[=] {zip_path.name}: already fully patched")

def main() -> int:
    parser = argparse.ArgumentParser(description="Patch fetched companion module ZIPs.")
    parser.add_argument("--dir", required=True, help="Directory containing module ZIPs")
    parser.add_argument("--patch-rkpscope", action="store_true", help="Patch RKP-Scope-*.zip for KRINTEGRITY OMK")
    parser.add_argument(
        "--patch-krintegrity",
        action="store_true",
        help="Patch KRINTEGRITY-*.zip with OMK wrapper support and non-destructive Play/GMS defaults",
    )
    args = parser.parse_args()

    mod_dir = Path(args.dir)
    if not mod_dir.is_dir():
        print(f"::error::Module directory does not exist: {mod_dir}", file=sys.stderr)
        return 1

    if args.patch_rkpscope:
        zips = sorted(mod_dir.glob("RKP-Scope-*.zip"))
        if not zips:
            print(f"::error::No RKP-Scope-*.zip found in {mod_dir}", file=sys.stderr)
            return 1
        for zp in zips:
            patch_rkpscope(zp)

    if args.patch_krintegrity:
        zips = sorted(mod_dir.glob("KRINTEGRITY-*.zip"))
        if not zips:
            print(f"::error::No KRINTEGRITY-*.zip found in {mod_dir}", file=sys.stderr)
            return 1
        for zp in zips:
            patch_krintegrity(zp)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
