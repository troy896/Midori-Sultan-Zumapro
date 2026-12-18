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
\tnetlink_exit();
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
static unsigned long lookup_name(const char *name)
{
\treturn kallsyms_lookup_name(name);
}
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

# 3. callsite.c: skip BL sites inside tosya_* functions when built-in
callsite_c = Path("Tosya/src/callsite.c")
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

cat > Tosya/src/Kbuild <<'EOF'
obj-$(CONFIG_TOSYA) += tosya.o
tosya-y := main.o patch.o callsite.o a64_scan.o inline_alloc.o status.o \
	tag.o hooks.o hooks_asm.o inode_index.o inode_hook.o dir_mask.o \
	dir_index.o dir_guard.o dir_hook.o policy.o policy_build.o netlink.o

targets += asm_offsets.s kmi_offsets.h

$(obj)/hooks_asm.o: $(obj)/kmi_offsets.h

$(obj)/asm_offsets.s: $(srctree)/$(src)/asm_offsets.c FORCE
	$(call if_changed_dep,cc_s_c)

$(obj)/kmi_offsets.h: $(obj)/asm_offsets.s
	$(Q)sed -ne 's/.*->\([A-Za-z0-9_]*\) [$$#]*\([0-9][0-9]*\).*/#define \1 \2/p' $< > $@

ccflags-y += -I$(srctree)/$(src)/include -I$(srctree)/$(src)
asflags-y += -I$(obj) -I$(srctree)/$(src)/include -I$(srctree)/$(src)
EOF

ln -sfn ../Tosya/src drivers/tosya
grep -q "drivers/tosya" drivers/Makefile || echo 'obj-$(CONFIG_TOSYA) += tosya/' >> drivers/Makefile
grep -q "drivers/tosya/Kconfig" drivers/Kconfig || sed -i '/endmenu/i source "drivers/tosya/Kconfig"' drivers/Kconfig
echo "[+] Tosya wired into drivers/tosya."
