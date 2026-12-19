#!/usr/bin/env bash
set -euo pipefail

KERNEL_DIR="${KERNEL_DIR:-$(pwd)}"
cd "$KERNEL_DIR"

echo "[+] Cloning Rouyashiki/Tosya (main)..."
rm -rf Tosya
bash "${KERNEL_DIR}/.github/scripts/git_clone_retry.sh" Tosya --depth=1 -b main https://github.com/Rouyashiki/Tosya.git

if [ -n "${GITHUB_ENV:-}" ]; then
  echo "TOSYA_SHA=$(git -C Tosya rev-parse HEAD)" >> "$GITHUB_ENV"
fi

echo "[+] Adapting Tosya/src for built-in kernel build (no CONFIG_KPROBES / MODULE)..."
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
replace_exact(
    main_c,
    "\tnetlink_init();",
    "\ttosya_netlink_init();",
)
replace_exact(
    main_c,
    "\tkobject_del(&THIS_MODULE->mkobj.kobj);\n\tlist_del(&THIS_MODULE->list);",
    "#ifdef MODULE\n\tkobject_del(&THIS_MODULE->mkobj.kobj);\n\tlist_del(&THIS_MODULE->list);\n#endif",
)
replace_exact(
    main_c,
    """static void __exit tosya_exit(void)
{
\tcancel_delayed_work_sync(&tosya_debug_work);
\tnetlink_exit();
\ttosya_dir_exit();
\thooks_remove();
\tpolicy_free();
\tpr_info("tosya: unloaded\\n");
}

module_init(tosya_init);
module_exit(tosya_exit);""",
    """#ifdef MODULE
static void __exit tosya_exit(void)
{
\tcancel_delayed_work_sync(&tosya_debug_work);
\ttosya_netlink_exit();
\ttosya_dir_exit();
\thooks_remove();
\tpolicy_free();
\tpr_info("tosya: unloaded\\n");
}

module_init(tosya_init);
module_exit(tosya_exit);
#else
late_initcall(tosya_init);
#endif""",
)

# 2. patch.c: use direct kallsyms_lookup_name / kallsyms_on_each_symbol when built-in
patch_c = Path("Tosya/src/patch.c")
replace_exact(
    patch_c,
    "#include <linux/kprobes.h>",
    "#ifdef MODULE\n#include <linux/kprobes.h>\n#else\n#include <linux/kallsyms.h>\n#endif",
)
replace_exact(
    patch_c,
    """static int probe_noop(struct kprobe *p, struct pt_regs *r)
{
\treturn 0;
}

static unsigned long lookup_exported(const char *symbol)
{
\tstruct kprobe kp = { .symbol_name = symbol, .pre_handler = probe_noop };
\tunsigned long addr;

\tif (register_kprobe(&kp))
\t\treturn 0;
\taddr = (unsigned long)kp.addr;
\tunregister_kprobe(&kp);
\treturn addr;
}

#define TOSYA_USE_KCFI (LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0))

static noinline unsigned long __nocfi lookup_name(const char *name)
{
\tunsigned long (*fn)(const char *) =
\t\t(void *)lookup_exported("kallsyms_lookup_name");

\treturn fn ? fn(name) : 0;
}""",
    """#define TOSYA_USE_KCFI (LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0))

#ifdef MODULE
static int probe_noop(struct kprobe *p, struct pt_regs *r)
{
\treturn 0;
}

static unsigned long lookup_exported(const char *symbol)
{
\tstruct kprobe kp = { .symbol_name = symbol, .pre_handler = probe_noop };
\tunsigned long addr;

\tif (register_kprobe(&kp))
\t\treturn 0;
\taddr = (unsigned long)kp.addr;
\tunregister_kprobe(&kp);
\treturn addr;
}

static noinline unsigned long __nocfi lookup_name(const char *name)
{
\tunsigned long (*fn)(const char *) =
\t\t(void *)lookup_exported("kallsyms_lookup_name");

\treturn fn ? fn(name) : 0;
}
#else
static unsigned long lookup_exported(const char *symbol)
{
\treturn kallsyms_lookup_name(symbol);
}

static unsigned long lookup_name(const char *name)
{
\treturn kallsyms_lookup_name(name);
}
#endif""",
)
replace_exact(
    patch_c,
    """\traw = lookup_name(name);
\tlookup_size = (void *)lookup_exported("kallsyms_lookup_size_offset");
\tif (raw && lookup_size && lookup_size(raw, &bytes, &offset)) {""",
    """\traw = lookup_name(name);
#ifdef MODULE
\tlookup_size = (void *)lookup_exported("kallsyms_lookup_size_offset");
\tif (raw && lookup_size && lookup_size(raw, &bytes, &offset)) {
#else
\t(void)lookup_size;
\tif (raw && kallsyms_lookup_size_offset(raw, &bytes, &offset)) {
#endif""",
)
replace_exact(
    patch_c,
    """#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 6, 0)
\t{
\t\tint (*walk)(int (*)(void *, const char *, unsigned long),
\t\t\t    void *) =
\t\t\t(void *)lookup_exported("kallsyms_on_each_symbol");

\t\tif (!walk)
\t\t\treturn -EOPNOTSUPP;
\t\twalk(find_symbol_cb, ctx);
\t}
#else
\t{
\t\tint (*walk)(int (*)(void *, const char *, struct module *,
\t\t\t\t    unsigned long),
\t\t\t    void *) =
\t\t\t(void *)lookup_exported("kallsyms_on_each_symbol");

\t\tif (!walk)
\t\t\treturn -EOPNOTSUPP;
\t\twalk(find_symbol_cb_mod, ctx);
\t}
#endif""",
    """#ifdef MODULE
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 6, 0)
\t{
\t\tint (*walk)(int (*)(void *, const char *, unsigned long),
\t\t\t    void *) =
\t\t\t(void *)lookup_exported("kallsyms_on_each_symbol");

\t\tif (!walk)
\t\t\treturn -EOPNOTSUPP;
\t\twalk(find_symbol_cb, ctx);
\t}
#else
\t{
\t\tint (*walk)(int (*)(void *, const char *, struct module *,
\t\t\t\t    unsigned long),
\t\t\t    void *) =
\t\t\t(void *)lookup_exported("kallsyms_on_each_symbol");

\t\tif (!walk)
\t\t\treturn -EOPNOTSUPP;
\t\twalk(find_symbol_cb_mod, ctx);
\t}
#endif
#else
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 6, 0)
\tkallsyms_on_each_symbol(find_symbol_cb, ctx);
#else
\tkallsyms_on_each_symbol(find_symbol_cb_mod, ctx);
#endif
#endif""",
)

# 3. callsite.c: skip BL sites inside tosya_* functions when built-in,
#    and skip unreadable text pages (e.g. pKVM HYPERVISOR_TEXT) in scan_range()
callsite_c = Path("Tosya/src/callsite.c")
replace_exact(
    callsite_c,
    """static int scan_range(unsigned long start, unsigned long end,
\t\t      const struct tosya_callsite_hook *hooks, size_t count,
\t\t      u32 hook_mask, struct callsite_scan_state *st)
{
\tunsigned long pc;
\tsize_t i, k;

\tfor (pc = start; pc < end; pc += PAGE_SIZE) {
\t\tconst size_t bytes = min_t(size_t, PAGE_SIZE, end - pc);
\t\tconst size_t words = bytes / sizeof(u32);

\t\tif (!tosya_read((const void *)pc, st->chunk, bytes)) {
\t\t\tpr_err("tosya: callsite text read failed at %#lx\\n",
\t\t\t       pc);
\t\t\treturn -EFAULT;
\t\t}""",
    """static int scan_range(unsigned long start, unsigned long end,
\t\t      const struct tosya_callsite_hook *hooks, size_t count,
\t\t      u32 hook_mask, struct callsite_scan_state *st)
{
\tunsigned long pc;
\tsize_t i, k;
\tsize_t readable = 0, skipped = 0;

\tfor (pc = start; pc < end; pc += PAGE_SIZE) {
\t\tconst size_t bytes = min_t(size_t, PAGE_SIZE, end - pc);
\t\tconst size_t words = bytes / sizeof(u32);

\t\tif (!tosya_read((const void *)pc, st->chunk, bytes)) {
\t\t\tskipped++;
\t\t\tcontinue;
\t\t}
\t\treadable++;""",
)
replace_exact(
    callsite_c,
    """\t\t\t\tst->hits[st->nhits].hook_idx = (u32)k;
\t\t\t\tst->nhits++;
\t\t\t\tbreak;
\t\t\t}
\t\t}
\t}
\treturn 0;
}

int tosya_callsite_install_all(""",
    """\t\t\t\tst->hits[st->nhits].hook_idx = (u32)k;
\t\t\t\tst->nhits++;
\t\t\t\tbreak;
\t\t\t}
\t\t}
\t}
\tif (readable == 0) {
\t\tpr_err("tosya: callsite text read failed across %#lx-%#lx (%zu page(s))\\n",
\t\t       start, end, skipped);
\t\treturn -EFAULT;
\t}
\tif (skipped > 0)
\t\tpr_info("tosya: skipped %zu unreadable text page(s) in %#lx-%#lx (e.g. pKVM hyp text)\\n",
\t\t\tskipped, start, end);
\treturn 0;
}

int tosya_callsite_install_all(""",
)
replace_exact(
    callsite_c,
    "#include <linux/string.h>",
    "#include <linux/string.h>\n#ifndef MODULE\n#include <linux/kallsyms.h>\n#endif",
)
replace_exact(
    callsite_c,
    "\t\t\t\tif (!(hook_mask & (1u << k)) ||\n\t\t\t\t    dst != hooks[k].orig)\n\t\t\t\t\tcontinue;",
    """\t\t\t\tif (!(hook_mask & (1u << k)) ||
\t\t\t\t    dst != hooks[k].orig)
\t\t\t\t\tcontinue;
#ifndef MODULE
\t\t\t\t{
\t\t\t\t\tchar symbuf[KSYM_NAME_LEN];
\t\t\t\t\tif (lookup_symbol_name(site, symbuf) == 0 &&
\t\t\t\t\t    strncmp(symbuf, "tosya_", 6) == 0)
\t\t\t\t\t\tcontinue;
\t\t\t\t}
#endif""",
)

# 4. dir_guard.c: call original d_alloc_parallel via tosya_orig_d_alloc_parallel
dir_guard_c = Path("Tosya/src/dir_guard.c")
replace_exact(
    dir_guard_c,
    "static noinline struct dentry *\ntosya_dir_materialize_mask_locked(",
    """extern unsigned long tosya_orig_d_alloc_parallel;

static noinline struct dentry *__nocfi
tosya_call_orig_d_alloc_parallel(struct dentry *parent, const struct qstr *name,
\t\t\t\t wait_queue_head_t *wq)
{
\ttypedef struct dentry *(*fn_t)(struct dentry *, const struct qstr *,
\t\t\t\t\twait_queue_head_t *);
\tif (tosya_orig_d_alloc_parallel)
\t\treturn ((fn_t)tosya_orig_d_alloc_parallel)(parent, name, wq);
\treturn d_alloc_parallel(parent, name, wq);
}

static noinline struct dentry *
tosya_dir_materialize_mask_locked(""",
)
replace_exact(
    dir_guard_c,
    "\td = d_alloc_parallel(parent, masked, &wq);",
    "\td = tosya_call_orig_d_alloc_parallel(parent, masked, &wq);",
)

# 5. netlink.c & include/tosya.h: avoid duplicate netlink_init/netlink_exit with fingerprint/netlink.o
tosya_h = Path("Tosya/src/include/tosya.h")
replace_exact(tosya_h, "int netlink_init(void);", "int tosya_netlink_init(void);")
replace_exact(tosya_h, "void netlink_exit(void);", "void tosya_netlink_exit(void);")

netlink_c = Path("Tosya/src/netlink.c")
replace_exact(netlink_c, "int netlink_init(void)", "int tosya_netlink_init(void)")
replace_exact(netlink_c, "void netlink_exit(void)", "void tosya_netlink_exit(void)")

# 6. Generate Tosya/src/Kbuild dynamically from upstream tosya-objs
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
	  Built-in Tosya kernel engine (Generic Netlink v10) for HMA/HMA-OSS
	  UID, package directory, and cgroup hiding.
EOF

ln -sfn ../Tosya/src drivers/tosya
grep -q "drivers/tosya" drivers/Makefile || echo 'obj-$(CONFIG_TOSYA) += tosya/' >> drivers/Makefile
grep -q "drivers/tosya/Kconfig" drivers/Kconfig || sed -i '/endmenu/i source "drivers/tosya/Kconfig"' drivers/Kconfig
echo "[+] Tosya wired into drivers/tosya."
