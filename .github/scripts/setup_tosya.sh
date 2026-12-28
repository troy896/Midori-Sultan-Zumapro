#!/usr/bin/env bash
set -euo pipefail

KERNEL_DIR="${KERNEL_DIR:-$(pwd)}"
TOSYA_REF="${TOSYA_REF:-0b00ad7b411918aecd6f44334cfbdc8bf3f96e57}"
cd "$KERNEL_DIR"

echo "[+] Fetching Rouyashiki/Tosya (${TOSYA_REF:0:9}, pre-Viola ABI v11)..."
rm -rf Tosya
mkdir -p Tosya
git -C Tosya init -q
git -C Tosya remote add origin https://github.com/Rouyashiki/Tosya.git
for attempt in 1 2 3 4 5; do
  if git -C Tosya fetch --depth=1 origin "$TOSYA_REF"; then
    break
  fi
  if [ "$attempt" -eq 5 ]; then
    echo "::error::Failed to fetch Rouyashiki/Tosya @ $TOSYA_REF" >&2
    exit 1
  fi
  sleep $((attempt * 5))
done
git -C Tosya checkout -q FETCH_HEAD

if [ -n "${GITHUB_ENV:-}" ]; then
  echo "TOSYA_SHA=$(git -C Tosya rev-parse HEAD)" >> "$GITHUB_ENV"
fi

echo "[+] Adapting Tosya/src for built-in kernel build (no CONFIG_KPROBES / CONFIG_MODULES / MODULE)..."
python3 - <<'PYEOF'
import re
from pathlib import Path

def replace_exact(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding="utf-8")
    if old not in text:
        raise SystemExit(f"Anchor not found in {path}: {old!r}")
    path.write_text(text.replace(old, new, 1), encoding="utf-8")

# 1. main.c: guard THIS_MODULE list_del/kobject_del and use late_initcall when built-in
main_c = Path("Tosya/src/main.c")
replace_exact(main_c, "\tnetlink_init();", "\ttosya_netlink_init();")
replace_exact(
    main_c,
    "\tkobject_del(&THIS_MODULE->mkobj.kobj);\n\tlist_del(&THIS_MODULE->list);",
    "#ifdef MODULE\n\tkobject_del(&THIS_MODULE->mkobj.kobj);\n\tlist_del(&THIS_MODULE->list);\n#endif",
)
exit_pat = re.compile(
    r"static void __exit tosya_exit\(void\)\n\{.*?\n\}\n\nmodule_init\(tosya_init\);\nmodule_exit\(tosya_exit\);",
    re.DOTALL,
)
main_text = main_c.read_text(encoding="utf-8")
m_exit = exit_pat.search(main_text)
if not m_exit:
    raise SystemExit("tosya_exit block not found in Tosya/src/main.c")
exit_block = m_exit.group(0).replace("\tnetlink_exit();", "\ttosya_netlink_exit();")
main_text = (
    main_text[:m_exit.start()]
    + "#ifdef MODULE\n"
    + exit_block
    + "\n#else\nlate_initcall(tosya_init);\n#endif"
    + main_text[m_exit.end():]
)
main_c.write_text(main_text, encoding="utf-8")

# 2. conflict.c: guard module list/notifier under CONFIG_MODULES (monolithic Sultan has !CONFIG_MODULES)
conflict_c = Path("Tosya/src/conflict.c")
if conflict_c.exists():
    replace_exact(
        conflict_c,
        "static struct mutex *g_loader_mutex;",
        "#ifdef CONFIG_MODULES\nstatic struct mutex *g_loader_mutex;",
    )
    replace_exact(
        conflict_c,
        "void tosya_conflict_guard_exit(void)\n{\n\tif (!g_guard_registered)\n\t\treturn;\n\tunregister_module_notifier(&g_module_notifier);\n\tg_guard_registered = false;\n}",
        "void tosya_conflict_guard_exit(void)\n{\n\tif (!g_guard_registered)\n\t\treturn;\n\tunregister_module_notifier(&g_module_notifier);\n\tg_guard_registered = false;\n}\n#else\nbool tosya_conflict_blocked(void)\n{\n\treturn false;\n}\n\nint tosya_conflict_guard_acquire(void)\n{\n\treturn 0;\n}\n\nvoid tosya_conflict_guard_release(void)\n{\n}\n\nint tosya_conflict_guard_init(void)\n{\n\treturn 0;\n}\n\nvoid tosya_conflict_guard_exit(void)\n{\n}\n#endif",
    )

# 3. patch.c: use direct kallsyms_* when built-in
patch_c = Path("Tosya/src/patch.c")
replace_exact(
    patch_c,
    "#include <linux/kprobes.h>",
    "#ifdef MODULE\n#include <linux/kprobes.h>\n#else\n#include <linux/kallsyms.h>\n#endif",
)
replace_exact(
    patch_c,
    "static int probe_noop(struct kprobe *p, struct pt_regs *r)\n{\n\treturn 0;\n}\n\nstatic unsigned long lookup_exported(const char *symbol)\n{\n\tstruct kprobe kp = { .symbol_name = symbol, .pre_handler = probe_noop };\n\tunsigned long addr;\n\n\tif (register_kprobe(&kp))\n\t\treturn 0;\n\taddr = (unsigned long)kp.addr;\n\tunregister_kprobe(&kp);\n\treturn addr;\n}",
    "#ifdef MODULE\nstatic int probe_noop(struct kprobe *p, struct pt_regs *r)\n{\n\treturn 0;\n}\n\nstatic unsigned long lookup_exported(const char *symbol)\n{\n\tstruct kprobe kp = { .symbol_name = symbol, .pre_handler = probe_noop };\n\tunsigned long addr;\n\n\tif (register_kprobe(&kp))\n\t\treturn 0;\n\taddr = (unsigned long)kp.addr;\n\tunregister_kprobe(&kp);\n\treturn addr;\n}\n#else\nstatic unsigned long lookup_exported(const char *symbol)\n{\n\treturn kallsyms_lookup_name(symbol);\n}\n#endif",
)
if "ensure_kallsyms_resolved(void)" in patch_c.read_text(encoding="utf-8"):
    replace_exact(
        patch_c,
        '\tif (!g_kallsyms_ready) {\n\t\tfn = lookup_exported("kallsyms_lookup_name");',
        '\tif (!g_kallsyms_ready) {\n#ifndef MODULE\n\t\t(void)fn;\n\t\tg_kallsyms_lookup_name_addr = (unsigned long)kallsyms_lookup_name;\n\t\tg_kallsyms_lookup_size_addr = (unsigned long)kallsyms_lookup_size_offset;\n\t\tg_kallsyms_walk_addr = (unsigned long)kallsyms_on_each_symbol;\n\t\tsmp_store_release(&g_kallsyms_ready, true);\n\t\tmutex_unlock(&g_kallsyms_mutex);\n\t\treturn;\n#endif\n\t\tfn = lookup_exported("kallsyms_lookup_name");',
    )

# 4. callsite.c: skip BL sites inside tosya_* functions when built-in,
#    and skip unreadable text pages (e.g. pKVM HYPERVISOR_TEXT) in scan_range()
callsite_c = Path("Tosya/src/callsite.c")
replace_exact(
    callsite_c,
    "#include <linux/string.h>",
    "#include <linux/string.h>\n#ifndef MODULE\n#include <linux/kallsyms.h>\n#endif",
)
replace_exact(
    callsite_c,
    "\tunsigned long pc;\n\tsize_t i, k;",
    "\tunsigned long pc;\n\tsize_t i, k;\n\tsize_t readable = 0, skipped = 0;",
)
replace_exact(
    callsite_c,
    '\t\tif (!tosya_read((const void *)pc, st->chunk, bytes)) {\n\t\t\tpr_err("tosya: callsite text read failed at %#lx\\n",\n\t\t\t       pc);\n\t\t\treturn -EFAULT;\n\t\t}',
    "\t\tif (!tosya_read((const void *)pc, st->chunk, bytes)) {\n\t\t\tskipped++;\n\t\t\tcontinue;\n\t\t}\n\t\treadable++;",
)
cs_text = callsite_c.read_text(encoding="utf-8")
old_cs_end = "\t\t\t\tst->hits[st->nhits].hook_idx = (u32)k;\n\t\t\t\tst->nhits++;\n\t\t\t\tbreak;\n\t\t\t}\n\t\t}\n\t}\n\treturn 0;\n}"
if old_cs_end not in cs_text:
    cs_pat = re.compile(r"(st->hits\[st->nhits\]\.hook_idx = \(u32\)k;\n\t\t\t\tst->nhits\+\+;\n\t\t\t\tbreak;\n\t\t\t\}\n\t\t\}\n\t\}\n)\treturn 0;\n\}")
    m_cs = cs_pat.search(cs_text)
    if not m_cs:
        raise SystemExit("scan_range return anchor not found in Tosya/src/callsite.c")
    cs_text = (
        cs_text[:m_cs.end(1)]
        + '\tif (readable == 0) {\n\t\tpr_err("tosya: callsite text read failed across %#lx-%#lx (%zu page(s))\\n",\n\t\t       start, end, skipped);\n\t\treturn -EFAULT;\n\t}\n\tif (skipped > 0)\n\t\tpr_info("tosya: skipped %zu unreadable text page(s) in %#lx-%#lx (e.g. pKVM hyp text)\\n",\n\t\t\tskipped, start, end);\n\treturn 0;\n}'
        + cs_text[m_cs.end():]
    )
    callsite_c.write_text(cs_text, encoding="utf-8")
else:
    replace_exact(
        callsite_c,
        old_cs_end,
        '\t\t\t\tst->hits[st->nhits].hook_idx = (u32)k;\n\t\t\t\tst->nhits++;\n\t\t\t\tbreak;\n\t\t\t}\n\t\t}\n\t}\n\tif (readable == 0) {\n\t\tpr_err("tosya: callsite text read failed across %#lx-%#lx (%zu page(s))\\n",\n\t\t       start, end, skipped);\n\t\treturn -EFAULT;\n\t}\n\tif (skipped > 0)\n\t\tpr_info("tosya: skipped %zu unreadable text page(s) in %#lx-%#lx (e.g. pKVM hyp text)\\n",\n\t\t\tskipped, start, end);\n\treturn 0;\n}',
    )
replace_exact(
    callsite_c,
    "\t\t\t\tif (!(hook_mask & (1u << k)) ||\n\t\t\t\t    (dst != hooks[k].orig &&\n\t\t\t\t     (!st->cfi_jt[k] || dst != st->cfi_jt[k])))\n\t\t\t\t\tcontinue;",
    '\t\t\t\tif (!(hook_mask & (1u << k)) ||\n\t\t\t\t    (dst != hooks[k].orig &&\n\t\t\t\t     (!st->cfi_jt[k] || dst != st->cfi_jt[k])))\n\t\t\t\t\tcontinue;\n#ifndef MODULE\n\t\t\t\t{\n\t\t\t\t\tchar symbuf[KSYM_NAME_LEN];\n\t\t\t\t\tif (lookup_symbol_name(site, symbuf) == 0 &&\n\t\t\t\t\t    strncmp(symbuf, "tosya_", 6) == 0)\n\t\t\t\t\t\tcontinue;\n\t\t\t\t}\n#endif',
)

# 5. dir_guard.c: call original d_alloc_parallel via tosya_orig_d_alloc_parallel
dir_guard_c = Path("Tosya/src/dir_guard.c")
replace_exact(
    dir_guard_c,
    "static noinline struct dentry *\ntosya_dir_materialize_mask_locked(",
    "extern unsigned long tosya_orig_d_alloc_parallel;\n\nstatic noinline struct dentry *__nocfi\ntosya_call_orig_d_alloc_parallel(struct dentry *parent, const struct qstr *name,\n\t\t\t\t wait_queue_head_t *wq)\n{\n\ttypedef struct dentry *(*fn_t)(struct dentry *, const struct qstr *,\n\t\t\t\t\twait_queue_head_t *);\n\tif (tosya_orig_d_alloc_parallel)\n\t\treturn ((fn_t)tosya_orig_d_alloc_parallel)(parent, name, wq);\n\treturn d_alloc_parallel(parent, name, wq);\n}\n\nstatic noinline struct dentry *\ntosya_dir_materialize_mask_locked(",
)
replace_exact(
    dir_guard_c,
    "\td = d_alloc_parallel(parent, masked, &wq);",
    "\td = tosya_call_orig_d_alloc_parallel(parent, masked, &wq);",
)

# 6. netlink.c & include/tosya.h: avoid duplicate netlink_init/netlink_exit with fingerprint/netlink.o
tosya_h = Path("Tosya/src/include/tosya.h")
replace_exact(tosya_h, "int netlink_init(void);", "int tosya_netlink_init(void);")
replace_exact(tosya_h, "void netlink_exit(void);", "void tosya_netlink_exit(void);")

netlink_c = Path("Tosya/src/netlink.c")
replace_exact(netlink_c, "int netlink_init(void)", "int tosya_netlink_init(void)")
replace_exact(netlink_c, "void netlink_exit(void)", "void tosya_netlink_exit(void)")

# 7. Generate Tosya/src/Kbuild dynamically from upstream tosya-objs
mk_text = Path("Tosya/src/Makefile").read_text(encoding="utf-8")
mk_joined = mk_text.replace("\\\n", " ")
m = re.search(r"^tosya-objs\s*:=\s*(.+)$", mk_joined, flags=re.MULTILINE)
if not m:
    raise SystemExit("Could not parse tosya-objs from Tosya/src/Makefile")
tosya_objs = " ".join(m.group(1).split())
if "main.o" not in tosya_objs:
    raise SystemExit(f"Unexpected tosya-objs value: {tosya_objs!r}")

kbuild = (
    "obj-$(CONFIG_TOSYA) += tosya.o\n"
    f"tosya-y := {tosya_objs}\n"
    "\n"
    "targets += asm_offsets.s kmi_offsets.h\n"
    "\n"
    "$(obj)/hooks_asm.o: $(obj)/kmi_offsets.h\n"
    "\n"
    "$(obj)/asm_offsets.s: $(srctree)/$(src)/asm_offsets.c FORCE\n"
    "\t$(call if_changed_dep,cc_s_c)\n"
    "\n"
    "$(obj)/kmi_offsets.h: $(obj)/asm_offsets.s\n"
    "\t$(Q)sed -ne 's/.*->\\([A-Za-z0-9_]*\\) [$$#]*\\([0-9][0-9]*\\).*/#define \\1 \\2/p' $< > $@\n"
    "\n"
    "ccflags-y += -I$(srctree)/$(src)/include -I$(srctree)/$(src)\n"
    "asflags-y += -I$(obj) -I$(srctree)/$(src)/include -I$(srctree)/$(src)\n"
)
Path("Tosya/src/Kbuild").write_text(kbuild, encoding="utf-8")
print(f"[+] Generated Tosya/src/Kbuild with tosya-y := {tosya_objs}")
print("[+] Tosya/src patched cleanly for built-in build.")
PYEOF

cat > Tosya/src/Kconfig <<'EOF'
config TOSYA
	bool "Tosya HMA/HMA-OSS kernel companion (built-in)"
	depends on ARM64 && KALLSYMS_ALL && NET
	default y
	help
	  Built-in Tosya kernel engine (Generic Netlink v11) for HMA/HMA-OSS
	  UID, package directory, and cgroup hiding.
EOF

ln -sfn ../Tosya/src drivers/tosya
grep -q "drivers/tosya" drivers/Makefile || echo 'obj-$(CONFIG_TOSYA) += tosya/' >> drivers/Makefile
grep -q "drivers/tosya/Kconfig" drivers/Kconfig || sed -i '/endmenu/i source "drivers/tosya/Kconfig"' drivers/Kconfig
echo "[+] Tosya wired into drivers/tosya."