#!/usr/bin/env python3
"""Patch a downloaded Tosya module ZIP for built-in kernel mode (.ko disabled)."""
from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

LOAD_SH = """#!/system/bin/sh
# Shared kernel status check for post-fs-data.sh, service.sh, and action.sh.
# Built-in kernel mode: .ko loading is disabled. Active state is probed via
# Generic Netlink ('tosya-sync ping').
tosya_load() {
  _moddir="$1"
  _ctl="$_moddir/bin/tosya-sync"
  _guard="$_moddir/state/booting"
  _prc=1

  mkdir -p "$_moddir/state"
  rm -f "$_guard"

  if [ ! -x "$_ctl" ]; then
    echo "[load] missing executable $_ctl"
    return 1
  fi

  "$_ctl" ping >/dev/null 2>&1
  _prc=$?
  if [ "$_prc" -eq 0 ]; then
    return 0
  fi
  if [ "$_prc" -eq 3 ]; then
    echo "[load] built-in tosya in kernel has mismatched netlink ABI; kernel/module version mismatch"
    return 1
  fi

  echo "[load] built-in tosya netlink not detected (.ko loading disabled, ping exit=$_prc)"
  return 1
}
"""

POST_FS_DATA_SH = """#!/system/bin/sh
umask 022
MODDIR=${0%/*}
mkdir -p "$MODDIR/state"
rm -f "$MODDIR/state/booting"
. "$MODDIR/load.sh"
tosya_load "$MODDIR" >>"$MODDIR/state/sync.log" 2>&1
"""


def replace_exact(text: str, old: str, new: str, label: str) -> str:
    if old not in text:
        raise RuntimeError(f"Anchor not found in customize.sh ({label}): {old!r}")
    return text.replace(old, new, 1)


def patch_customize_sh(text: str) -> str:
    text = replace_exact(
        text,
        'ui_print "- Tosya (kernel module + tosya-sync)"',
        'ui_print "- Tosya (userspace tosya-sync only; built-in kernel mode)"',
        "banner",
    )

    kmi_pattern = re.compile(
        r'(?:# 6\.1\.138-android14.*?\n)?kmi_from_uname\(\) \{.*?ui_print "- Selected \$\{KMI\}_arm64_tosya\.ko[^"]*"\n',
        re.DOTALL,
    )
    if not kmi_pattern.search(text):
        raise RuntimeError("Could not locate KMI selection / .ko copy block in customize.sh")
    text = kmi_pattern.sub(
        'mkdir -p "$MODPATH/state" || abort "! Cannot create module state directory"\n'
        'echo "built-in" > "$MODPATH/state/selected_kmi" || abort "! Cannot save built-in mode"\n'
        'rm -rf "$MODPATH/ko"\n'
        'ui_print "- Mode: built-in kernel Tosya (.ko loading disabled)"\n',
        text,
        count=1,
    )

    text = replace_exact(
        text,
        '[ -f "$MODPATH/ko/tosya.ko" ] && chmod 0644 "$MODPATH/ko/tosya.ko"\n',
        "",
        "chmod tosya.ko",
    )

    loader_pattern = re.compile(
        r'if \[ "\$_mgr" = "APatch" \]; then.*?ui_print "- Root manager: \$_mgr \(loader: \$_loader_name\)"',
        re.DOTALL,
    )
    if not loader_pattern.search(text):
        raise RuntimeError("Could not locate root manager loader check block in customize.sh")
    text = loader_pattern.sub(
        'ui_print "- Root manager: $_mgr (built-in kernel mode)"',
        text,
        count=1,
    )

    new_ping_pattern = re.compile(
        r'_live=/data/adb/modules/tosya\nif \[ -f "\$_live/ko/tosya\.ko" \] \|\| \[ "\$_ping_rc" -eq 0 \] \|\| \[ "\$_ping_rc" -eq 3 \]; then.*?^fi\s*$',
        re.DOTALL | re.MULTILINE,
    )
    old_ping_pattern = re.compile(
        r'elif \[ "\$_ping_rc" -eq 0 \]; then.*?^fi\s*$',
        re.DOTALL | re.MULTILINE,
    )
    if new_ping_pattern.search(text):
        text = new_ping_pattern.sub(
            '_live=/data/adb/modules/tosya\n'
            'if [ "$_ping_rc" -eq 0 ] || [ "$_ping_rc" -eq 3 ]; then\n'
            '  # The manager can activate a staged directory without restarting the kernel.\n'
            '  if ! cat /proc/sys/kernel/random/boot_id > "$MODPATH/state/boot-id" || [ ! -s "$MODPATH/state/boot-id" ]; then\n'
            '    abort "! Cannot record kernel boot ID"\n'
            '  fi\n'
            '  if [ "$_mgr" = KernelSU ] && [ "$_ping_rc" -eq 0 ] &&\n'
            '     [ ! -e "$_live/state/previous-sync" ] && [ ! -e "$_live/state/previous-sync.pending" ] &&\n'
            '     prepare_sync_update; then\n'
            '    MODULE_HOT_INSTALL_REQUEST=true\n'
            '    MODULE_HOT_RUN_SCRIPT=start-sync.sh\n'
            '    ui_print "- Built-in tosya active; requesting a hot update of the sync daemon."\n'
            '  else\n'
            '    MODULE_HOT_INSTALL_REQUEST=false\n'
            '    echo unavailable > "$MODPATH/state/previous-sync.pending" || abort "! Cannot defer update"\n'
            '    ui_print "! Built-in tosya ABI mismatch or sync handoff unavailable. A full reboot is required."\n'
            '  fi\n'
            'else\n'
            '  if [ "$_mgr" = KernelSU ] && [ "${KSU_HAS_HOT_INSTALL:-}" = true ]; then\n'
            '    MODULE_HOT_INSTALL_REQUEST=true\n'
            '  fi\n'
            '  ui_print "! Built-in tosya netlink interface did not respond to ping."\n'
            '  ui_print "! Ensure your kernel has Tosya built in (.ko loading is disabled in this module)."\n'
            'fi\n',
            text,
            count=1,
        )
    elif old_ping_pattern.search(text):
        text = old_ping_pattern.sub(
            'elif [ "$_ping_rc" -eq 0 ]; then\n'
            '  if [ "$_mgr" = "KernelSU" ]; then\n'
            '    if prepare_sync_update; then\n'
            '      MODULE_HOT_INSTALL_REQUEST=true\n'
            '      MODULE_HOT_RUN_SCRIPT=start-sync.sh\n'
            '      ui_print "- Built-in tosya active; requesting a hot update of the sync daemon."\n'
            '    else\n'
            '      ui_print "! Hot update unavailable. Please REBOOT to use the new sync daemon."\n'
            '    fi\n'
            '  else\n'
            '    ui_print "- Built-in tosya is active. Reboot to start the updated sync daemon."\n'
            '  fi\n'
            'elif [ "$_ping_rc" -eq 3 ]; then\n'
            '  ui_print "! Built-in tosya in kernel has a mismatched netlink ABI with this tosya-sync binary."\n'
            '  ui_print "! Update your kernel or flash a matching Tosya userspace version."\n'
            'else\n'
            '  if [ "$_mgr" = "KernelSU" ]; then\n'
            '    MODULE_HOT_INSTALL_REQUEST=true\n'
            '  fi\n'
            '  ui_print "! Built-in tosya netlink interface did not respond to ping."\n'
            '  ui_print "! Ensure your kernel has Tosya built in (.ko loading is disabled in this module)."\n'
            'fi\n',
            text,
            count=1,
        )
    else:
        raise RuntimeError("Could not locate post-ping branches in customize.sh")
    return text


def patch_action_sh(text: str) -> str:
    replacements = [
        (
            'echo "[FAIL] Module load failed; recent kernel log:"',
            'echo "[FAIL] Built-in tosya not active (.ko loading disabled); recent kernel log:"',
        ),
        (
            'echo "[sync] kernel module unavailable, full reboot required"',
            'echo "[sync] built-in tosya unavailable (.ko loading disabled), full reboot required"',
        ),
    ]
    for old, new in replacements:
        if old in text:
            return text.replace(old, new, 1)
    return text


def output_zip_name(src: Path) -> Path:
    name = src.name
    if "-all-kmi-" in name:
        out_name = name.replace("-all-kmi-", "-builtin-")
    elif name.startswith("tosya-module-"):
        rest = name[len("tosya-module-"):]
        out_name = f"Tosya-{rest[:-4]}-builtin-arm64.zip"
    else:
        out_name = f"{src.stem}-builtin.zip"
    return src.with_name(out_name)


def patch_zip(src_zip: Path) -> Path:
    required = {"module.prop", "load.sh", "customize.sh", "post-fs-data.sh", "action.sh", "bin/tosya-sync"}
    entries: list[tuple[zipfile.ZipInfo, bytes]] = []
    present: set[str] = set()

    with zipfile.ZipFile(src_zip, "r") as zin:
        for info in zin.infolist():
            if info.filename.startswith("ko/"):
                continue
            data = zin.read(info.filename)
            present.add(info.filename)
            entries.append((info, data))

    missing = required - present
    if missing:
        raise RuntimeError(f"{src_zip.name} missing required entries: {sorted(missing)}")

    patched_entries: list[tuple[zipfile.ZipInfo, bytes]] = []
    with tempfile.TemporaryDirectory() as tmpdir:
        for info, data in entries:
            fn = info.filename
            if fn == "load.sh":
                data = LOAD_SH.encode("utf-8")
            elif fn == "customize.sh":
                data = patch_customize_sh(data.decode("utf-8")).encode("utf-8")
            elif fn == "post-fs-data.sh":
                pfd_text = data.decode("utf-8")
                if "previous-sync.pending" not in pfd_text:
                    data = POST_FS_DATA_SH.encode("utf-8")
            elif fn == "action.sh":
                data = patch_action_sh(data.decode("utf-8")).encode("utf-8")

            if fn.endswith(".sh"):
                tmp_sh = Path(tmpdir) / Path(fn).name
                tmp_sh.write_bytes(data)
                subprocess.run(["sh", "-n", str(tmp_sh)], check=True)
            patched_entries.append((info, data))

    dest_zip = output_zip_name(src_zip)
    tmp_out = dest_zip.with_suffix(".zip.tmp")
    with zipfile.ZipFile(tmp_out, "w", compression=zipfile.ZIP_DEFLATED) as zout:
        for info, data in patched_entries:
            new_info = zipfile.ZipInfo(filename=info.filename, date_time=info.date_time)
            new_info.external_attr = info.external_attr
            new_info.create_system = info.create_system
            new_info.compress_type = zipfile.ZIP_DEFLATED
            zout.writestr(new_info, data)

    with zipfile.ZipFile(tmp_out, "r") as zchk:
        bad = zchk.testzip()
        if bad is not None:
            raise RuntimeError(f"Corrupt entry in output zip: {bad}")
        for name in zchk.namelist():
            if name.startswith("ko/"):
                raise RuntimeError(f"Unexpected ko/ entry in output zip: {name}")

    tmp_out.replace(dest_zip)
    if dest_zip != src_zip and src_zip.exists():
        src_zip.unlink()

    print(f"[+] Patched Tosya built-in module: {dest_zip.name} ({len(patched_entries)} entries, {dest_zip.stat().st_size} bytes)")
    return dest_zip


def main() -> int:
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <modules_dir_or_zip>", file=sys.stderr)
        return 1
    target = Path(sys.argv[1])
    if target.is_file():
        patch_zip(target)
        return 0
    if not target.is_dir():
        print(f"Target not found: {target}", file=sys.stderr)
        return 1

    zips = sorted(
        p for p in target.iterdir()
        if p.is_file()
        and p.suffix.lower() == ".zip"
        and (p.name.startswith("Tosya-") or p.name.startswith("tosya-module-"))
        and "-builtin" not in p.name
    )
    if not zips:
        print(f"No unpatched Tosya zip found in {target}", file=sys.stderr)
        return 1

    for z in zips:
        patch_zip(z)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
