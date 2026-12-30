#!/usr/bin/env bash
set -euo pipefail

KERNEL_DIR="${KERNEL_DIR:-$(pwd)}"
TOSYA_REF="${TOSYA_REF:-main}"
VIOLA_CONTEXT_DIR="${VIOLA_CONTEXT_DIR:-}"
VIOLA_KMI_ID="${VIOLA_KMI_ID:-5}"

if [ -z "$VIOLA_CONTEXT_DIR" ] || \
   [ ! -s "$VIOLA_CONTEXT_DIR/viola_build.h" ] || \
   [ ! -s "$VIOLA_CONTEXT_DIR/viola_loader.h" ]; then
  echo "::error::VIOLA_CONTEXT_DIR must point to a directory containing viola_build.h and viola_loader.h" >&2
  exit 1
fi

VIOLA_CONTEXT_DIR="$(cd "$VIOLA_CONTEXT_DIR" && pwd)"
cd "$KERNEL_DIR"

echo "[+] Fetching Rouyashiki/Tosya (${TOSYA_REF})..."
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

echo "[+] Installing Viola build context into Tosya/build/viola/..."
mkdir -p Tosya/build/viola
cp -f "$VIOLA_CONTEXT_DIR/viola_build.h" "$VIOLA_CONTEXT_DIR/viola_loader.h" Tosya/build/viola/
for extra in context.json publisher.pgp; do
  if [ -f "$VIOLA_CONTEXT_DIR/$extra" ]; then
    cp -f "$VIOLA_CONTEXT_DIR/$extra" Tosya/build/viola/
  fi
done

echo "[+] Adapting Tosya/src for built-in kernel build with Viola (no CONFIG_KPROBES / CONFIG_MODULES / MODULE)..."
VIOLA_KMI_ID="$VIOLA_KMI_ID" python3 - <<'PYEOF'
import os
import re
from pathlib import Path

def replace_exact(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding="utf-8")
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"Expected 1 occurrence in {path}, found {count}: {old!r}")
    path.write_text(text.replace(old, new, 1), encoding="utf-8")

def replace_exact_count(path: Path, old: str, new: str, expected: int) -> None:
    text = path.read_text(encoding="utf-8")
    count = text.count(old)
    if count != expected:
        raise SystemExit(f"Expected {expected} occurrences in {path}, found {count}: {old!r}")
    path.write_text(text.replace(old, new), encoding="utf-8")

kmi_id = int(os.environ.get("VIOLA_KMI_ID", "5"))

# 1. main.c: guard Viola ELF note, THIS_MODULE list_del/kobject_del, rename netlink_*, use late_initcall
main_c = Path("Tosya/src/main.c")
replace_exact(
    main_c,
    "#ifndef TOSYA_QEMU_UNAUTH_TEST\n#include <viola.h>\n#include <viola_identity.h>\n\nVIOLA_EMBED_IDENTITY(VIOLA_ROLE_KO, VIOLA_ABI_ARM64, VIOLA_BUILD_KMI);\n#endif",
    "#if !defined(TOSYA_QEMU_UNAUTH_TEST) && defined(MODULE)\n#include <viola.h>\n#include <viola_identity.h>\n\nVIOLA_EMBED_IDENTITY(VIOLA_ROLE_KO, VIOLA_ABI_ARM64, VIOLA_BUILD_KMI);\n#endif",
)
replace_exact(main_c, "\tnetlink_init();", "\ttosya_netlink_init();")
replace_exact(
    main_c,
    "\trc = tosya_auth_init();\n\tif (rc)\n\t\treturn rc;",
    '\trc = tosya_auth_init();\n\tif (rc) {\n\t\tpr_err("tosya: tosya_auth_init failed (%d)\\n", rc);\n\t\treturn rc;\n\t}',
)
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

# 2. auth.c: adapt Viola kernel-side verification for built-in late_initcall execution
auth_c = Path("Tosya/src/auth.c")
replace_exact(
    auth_c,
    """static const struct {
\tu32 namesz, descsz, type;
\tchar name[8];
\tstruct {
\t\tu8 magic[8];
\t\tu8 sha512[64];
\t} descriptor;
} __packed g_loader_note
\t__attribute__((section(".note.viola.loader"), used, aligned(4))) = {
\t\t6,
\t\t72,
\t\t2,
\t\t{ 'V', 'I', 'O', 'L', 'A', 0, 0, 0 },
\t\t{ { 'V', 'I', 'O', 'L', 'A', 'L', 'D', 'R' },
\t\t  VIOLA_LOADER_SHA512_BYTES }
\t};
#define g_loader_hash g_loader_note.descriptor.sha512""",
    """#ifdef MODULE
static const struct {
\tu32 namesz, descsz, type;
\tchar name[8];
\tstruct {
\t\tu8 magic[8];
\t\tu8 sha512[64];
\t} descriptor;
} __packed g_loader_note
\t__attribute__((section(".note.viola.loader"), used, aligned(4))) = {
\t\t6,
\t\t72,
\t\t2,
\t\t{ 'V', 'I', 'O', 'L', 'A', 0, 0, 0 },
\t\t{ { 'V', 'I', 'O', 'L', 'A', 'L', 'D', 'R' },
\t\t  VIOLA_LOADER_SHA512_BYTES }
\t};
#define g_loader_hash g_loader_note.descriptor.sha512
#else
static const u8 g_loader_hash[VIOLA_DIGEST_SIZE] = VIOLA_LOADER_SHA512_BYTES;
#endif""",
)
replace_exact(
    auth_c,
    "static bool g_auth_enabled;",
    "static bool g_auth_enabled;\nstatic bool g_system_paths_pinned;",
)
# Call VFS helpers directly when built-in (avoid tosya_sym kCFI/LTO indirect calls)
replace_exact(
    auth_c,
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0)\nstatic typeof(&get_task_exe_file)",
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0) && defined(MODULE)\nstatic typeof(&get_task_exe_file)",
)
replace_exact(
    auth_c,
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0)\n\tif (g_get_task_exe_file)",
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0) && defined(MODULE)\n\tif (g_get_task_exe_file)",
)
replace_exact(
    auth_c,
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0) && \\\n\tLINUX_VERSION_CODE < KERNEL_VERSION(6, 6, 0)",
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0) && \\\n\tLINUX_VERSION_CODE < KERNEL_VERSION(6, 6, 0) && defined(MODULE)",
)
replace_exact(
    auth_c,
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0)\n\tg_get_task_exe_file =\n\t\t(typeof(&get_task_exe_file))tosya_sym",
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0) && defined(MODULE)\n\tg_get_task_exe_file =\n\t\t(typeof(&get_task_exe_file))tosya_sym",
)
replace_exact(
    auth_c,
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0)\n\tg_get_task_exe_file = NULL;",
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0) && defined(MODULE)\n\tg_get_task_exe_file = NULL;",
)
# Add lazy system-path pinning helper right before tosya_auth_catalog_ready()
replace_exact(
    auth_c,
    "bool tosya_auth_catalog_ready(void)\n{\n\treturn READ_ONCE(g_auth_enabled)",
    """static void tosya_auth_pin_system_paths_locked(void)
{
\tunsigned int i;
\tbool any_file = false, any_root = false;
\tint ret;

\tfor (i = 0; i < ARRAY_SIZE(g_system_names); ++i) {
\t\tstruct path *path = &g_system_paths[i];

\t\tif (path->dentry) {
\t\t\tany_file = true;
\t\t\tcontinue;
\t\t}
\t\tret = kern_path(g_system_names[i], LOOKUP_FOLLOW, path);
\t\tif (ret) {
\t\t\tmemset(path, 0, sizeof(*path));
\t\t\tcontinue;
\t\t}
\t\tif (!S_ISREG(d_inode(path->dentry)->i_mode) ||
\t\t    !tosya_auth_readonly_path(path)) {
\t\t\tpath_put(path);
\t\t\tmemset(path, 0, sizeof(*path));
\t\t\tcontinue;
\t\t}
\t\tany_file = true;
\t}
\tfor (i = 0; i < ARRAY_SIZE(g_system_root_names); ++i) {
\t\tstruct path *path = &g_system_roots[i];

\t\tif (path->dentry) {
\t\t\tany_root = true;
\t\t\tcontinue;
\t\t}
\t\tret = kern_path(g_system_root_names[i], LOOKUP_FOLLOW, path);
\t\tif (ret) {
\t\t\tmemset(path, 0, sizeof(*path));
\t\t\tcontinue;
\t\t}
\t\tif (!S_ISDIR(d_inode(path->dentry)->i_mode) ||
\t\t    !tosya_auth_readonly_path(path)) {
\t\t\tpath_put(path);
\t\t\tmemset(path, 0, sizeof(*path));
\t\t\tcontinue;
\t\t}
\t\tany_root = true;
\t}
\tif (any_file && any_root)
\t\tg_system_paths_pinned = true;
}

bool tosya_auth_catalog_ready(void)\n{\n\treturn READ_ONCE(g_auth_enabled)""",
)
# Lazily pin /system and /apex/com.android.runtime on catalog install when built-in
replace_exact(
    auth_c,
    "\tif (!g_auth_enabled) {\n\t\tret = -ENODEV;\n\t\tgoto out;\n\t}\n\tif (!g_catalog_ready && (task_tgid(current) != g_loader_pid ||",
    "\tif (!g_auth_enabled) {\n\t\tret = -ENODEV;\n\t\tgoto out;\n\t}\n#ifndef MODULE\n\tif (!g_system_paths_pinned)\n\t\ttosya_auth_pin_system_paths_locked();\n#endif\n\tif (!g_catalog_ready && g_loader_pid && (task_tgid(current) != g_loader_pid ||",
)
# Skip module-load-time caller & /system pinning checks during built-in late_initcall
replace_exact(
    auth_c,
    "int tosya_auth_init(void)\n{\n\tunsigned int i;\n\tint ret;\n\n\tif (!current->mm || !uid_eq(current_euid(), GLOBAL_ROOT_UID) ||\n\t    READ_ONCE(current->ptrace))\n\t\treturn -EPERM;",
    "int tosya_auth_init(void)\n{\n\tunsigned int i;\n\tint ret;\n\n#ifdef MODULE\n\tif (!current->mm || !uid_eq(current_euid(), GLOBAL_ROOT_UID) ||\n\t    READ_ONCE(current->ptrace))\n\t\treturn -EPERM;\n#endif",
)
replace_exact(
    auth_c,
    """\tfor (i = 0; i < ARRAY_SIZE(g_system_names); ++i) {
\t\tstruct path *path = &g_system_paths[i];

\t\tret = kern_path(g_system_names[i], LOOKUP_FOLLOW, path);
\t\tif (ret) {
\t\t\tmemset(path, 0, sizeof(*path));
\t\t\tcontinue;
\t\t}
\t\tif (!S_ISREG(d_inode(path->dentry)->i_mode) ||
\t\t    !tosya_auth_readonly_path(path)) {
\t\t\tpath_put(path);
\t\t\tmemset(path, 0, sizeof(*path));
\t\t}
\t}
\tfor (i = 0; i < ARRAY_SIZE(g_system_root_names); ++i) {
\t\tstruct path *path = &g_system_roots[i];

\t\tret = kern_path(g_system_root_names[i], LOOKUP_FOLLOW, path);
\t\tif (ret) {
\t\t\tmemset(path, 0, sizeof(*path));
\t\t\tcontinue;
\t\t}
\t\tif (!S_ISDIR(d_inode(path->dentry)->i_mode) ||
\t\t    !tosya_auth_readonly_path(path)) {
\t\t\tpath_put(path);
\t\t\tmemset(path, 0, sizeof(*path));
\t\t}
\t}

\tret = tosya_auth_check_loader_current(true);
\tif (ret) {
\t\tpr_err("tosya: Viola loader authentication failed (%d)\\n", ret);
\t\tgoto fail;
\t}
\tg_loader_pid = get_task_pid(current, PIDTYPE_TGID);
\tif (!g_loader_pid) {
\t\tret = -ESRCH;
\t\tgoto fail;
\t}
\tg_loader_mm = current->mm;
\tmmgrab(g_loader_mm);""",
    """#ifdef MODULE
\ttosya_auth_pin_system_paths_locked();

\tret = tosya_auth_check_loader_current(true);
\tif (ret) {
\t\tpr_err("tosya: Viola loader authentication failed (%d)\\n", ret);
\t\tgoto fail;
\t}
\tg_loader_pid = get_task_pid(current, PIDTYPE_TGID);
\tif (!g_loader_pid) {
\t\tret = -ESRCH;
\t\tgoto fail;
\t}
\tg_loader_mm = current->mm;
\tmmgrab(g_loader_mm);
#else
\t(void)i;
#endif""",
)
replace_exact(
    auth_c,
    "\tWRITE_ONCE(g_auth_enabled, false);\n\tsmp_store_release(&g_catalog_ready, false);",
    "\tWRITE_ONCE(g_auth_enabled, false);\n\tsmp_store_release(&g_catalog_ready, false);\n\tg_system_paths_pinned = false;",
)

# Add CONFIG_ANDROID_ONLY_VH_TRACING built-in exit/exec hooks (non-VH tracepoints are stripped)
replace_exact(
    auth_c,
    '#include <uapi/linux/magic.h>\n\n#include "tosya.h"',
    '#include <uapi/linux/magic.h>\n#if !defined(MODULE) && defined(CONFIG_ANDROID_ONLY_VH_TRACING)\n#include <linux/tosya_hooks.h>\n#endif\n\n#include "tosya.h"',
)
replace_exact(
    auth_c,
    """static struct tracepoint *g_exit_tp;
static struct tracepoint *g_exec_tp;
static bool g_exit_registered;
static bool g_exec_registered;""",
    """#if defined(CONFIG_TRACEPOINTS) && (!defined(CONFIG_ANDROID_ONLY_VH_TRACING) || defined(MODULE))
static struct tracepoint *g_exit_tp;
static struct tracepoint *g_exec_tp;
static bool g_exit_registered;
static bool g_exec_registered;
#endif""",
)
tp_cb_pat = re.compile(
    r"(static void tosya_auth_on_exit\(void \*data, struct task_struct \*task.*?"
    r"\telse if \(!strcmp\(tp->name, \"sched_process_exec\"\)\)\n\t\tg_exec_tp = tp;\n\})",
    re.DOTALL,
)
auth_text = auth_c.read_text(encoding="utf-8")
m_tp = tp_cb_pat.search(auth_text)
if not m_tp:
    raise SystemExit("tracepoint callback block not found in Tosya/src/auth.c")
tp_block = m_tp.group(1)
vh_hooks = """#if !defined(MODULE) && defined(CONFIG_ANDROID_ONLY_VH_TRACING)
void tosya_auth_hook_exit(struct task_struct *task, bool group_dead)
{
\tif (!READ_ONCE(g_auth_enabled))
\t\treturn;
\tif (!group_dead && task->pid != task->tgid)
\t\treturn;
\ttosya_auth_revoke_pid(task_tgid(task));
}

void tosya_auth_hook_exec(struct task_struct *task, pid_t old_pid,
\t\t\t  struct linux_binprm *bprm)
{
\t(void)old_pid;
\t(void)bprm;
\tif (!READ_ONCE(g_auth_enabled))
\t\treturn;
\ttosya_auth_revoke_pid(task_tgid(task));
}
#elif defined(CONFIG_TRACEPOINTS)
""" + tp_block + "\n#endif"
auth_c.write_text(
    auth_text[:m_tp.start()] + vh_hooks + auth_text[m_tp.end():],
    encoding="utf-8",
)
replace_exact(
    auth_c,
    "#ifdef CONFIG_TRACEPOINTS\n\tfor_each_kernel_tracepoint(tosya_auth_find_tracepoint, NULL);",
    '#if !defined(MODULE) && defined(CONFIG_ANDROID_ONLY_VH_TRACING)\n\t(void)ret;\n\tpr_info("tosya: Viola auth using built-in exit/exec hooks (ANDROID_ONLY_VH_TRACING)\\n");\n#elif defined(CONFIG_TRACEPOINTS)\n\tfor_each_kernel_tracepoint(tosya_auth_find_tracepoint, NULL);',
)
replace_exact(
    auth_c,
    "\tWRITE_ONCE(g_auth_enabled, true);\n\treturn 0;\nfail:\n\ttosya_auth_exit();\n\treturn ret;",
    "\tWRITE_ONCE(g_auth_enabled, true);\n\treturn 0;\n#if defined(MODULE) || !defined(CONFIG_ANDROID_ONLY_VH_TRACING)\nfail:\n\ttosya_auth_exit();\n\treturn ret;\n#endif",
)
replace_exact(
    auth_c,
    "#ifdef CONFIG_TRACEPOINTS\n\tif (g_exec_registered) {",
    "#if defined(CONFIG_TRACEPOINTS) && (!defined(CONFIG_ANDROID_ONLY_VH_TRACING) || defined(MODULE))\n\tif (g_exec_registered) {",
)

# 3. conflict.c: guard module list/notifier under CONFIG_MODULES (monolithic Sultan has !CONFIG_MODULES)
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

# 4. patch.c: use direct kallsyms_* when built-in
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

# 5. callsite.c: skip BL sites inside tosya_* functions when built-in,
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
    "\t\tif (!tosya_read((const void *)pc, st->chunk, bytes)) {\n\t\t\tskipped++;\n\t\t\tpc += bytes;\n\t\t\tcontinue;\n\t\t}\n\t\treadable++;",
)
replace_exact(
    callsite_c,
    "\t\tpc += bytes;\n\t}\n\treturn 0;\n}",
    '\t\tpc += bytes;\n\t}\n\tif (readable == 0) {\n\t\tpr_err("tosya: callsite text read failed across %#lx-%#lx (%zu page(s))\\n",\n\t\t       start, end, skipped);\n\t\treturn -EFAULT;\n\t}\n\tif (skipped > 0)\n\t\tpr_info("tosya: skipped %zu unreadable text page(s) in %#lx-%#lx (e.g. pKVM hyp text)\\n",\n\t\t\tskipped, start, end);\n\treturn 0;\n}',
)
replace_exact(
    callsite_c,
    "\t\t\t\tif (!(hook_mask & (1u << k)) ||\n\t\t\t\t    (dst != hooks[k].orig &&\n\t\t\t\t     (!st->cfi_jt[k] || dst != st->cfi_jt[k])))\n\t\t\t\t\tcontinue;",
    '\t\t\t\tif (!(hook_mask & (1u << k)) ||\n\t\t\t\t    (dst != hooks[k].orig &&\n\t\t\t\t     (!st->cfi_jt[k] || dst != st->cfi_jt[k])))\n\t\t\t\t\tcontinue;\n#ifndef MODULE\n\t\t\t\t{\n\t\t\t\t\tchar symbuf[KSYM_NAME_LEN];\n\t\t\t\t\tif (lookup_symbol_name(site, symbuf) == 0 &&\n\t\t\t\t\t    strncmp(symbuf, "tosya_", 6) == 0)\n\t\t\t\t\t\tcontinue;\n\t\t\t\t}\n#endif',
)

# 6. dir_guard.c: call original d_alloc_parallel via tosya_orig_d_alloc_parallel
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

# 7. netlink.c & include/tosya.h: avoid duplicate netlink_init/netlink_exit with fingerprint/netlink.o
tosya_h = Path("Tosya/src/include/tosya.h")
replace_exact(tosya_h, "int netlink_init(void);", "int tosya_netlink_init(void);")
replace_exact(tosya_h, "void netlink_exit(void);", "void tosya_netlink_exit(void);")

netlink_c = Path("Tosya/src/netlink.c")
replace_exact(netlink_c, "int netlink_init(void)", "int tosya_netlink_init(void)")
replace_exact(netlink_c, "void netlink_exit(void)", "void tosya_netlink_exit(void)")

# 8. Generate Tosya/src/Kbuild dynamically from upstream tosya-objs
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
    "VIOLA_SHARED_DIR := $(srctree)/Tosya/shared/viola\n"
    "VIOLA_BUILD_DIR := $(srctree)/Tosya/build/viola\n"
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
    "ifneq ($(shell grep -A3 'sched_process_exit,' $(srctree)/include/trace/events/sched.h 2>/dev/null | grep -c 'bool group_dead'),0)\n"
    "ccflags-y += -DTOSYA_EXIT_HAS_GROUP_DEAD\n"
    "endif\n"
    f"ccflags-y += -DVIOLA_KMI_ID={kmi_id} -DVIOLA_BUILD_KMI={kmi_id}\n"
    "ccflags-y += -I$(srctree)/$(src)/include -I$(VIOLA_SHARED_DIR) -I$(VIOLA_BUILD_DIR) -I$(srctree)/$(src)\n"
    "CFLAGS_viola_shared.o += -std=gnu11\n"
    "CFLAGS_viola_libecc.o += -std=gnu11 -Oz -I$(VIOLA_SHARED_DIR)/vendor/libecc/include -Wframe-larger-than=4800\n"
    "asflags-y += -I$(obj) -I$(srctree)/$(src)/include -I$(srctree)/$(src)\n"
)
Path("Tosya/src/Kbuild").write_text(kbuild, encoding="utf-8")
print(f"[+] Generated Tosya/src/Kbuild with tosya-y := {tosya_objs}")
print("[+] Tosya/src patched cleanly for built-in Viola build.")
PYEOF

cat > Tosya/src/Kconfig <<'EOF'
config TOSYA
	bool "Tosya HMA/HMA-OSS kernel companion (built-in + Viola)"
	depends on ARM64 && KALLSYMS_ALL && NET && TRACEPOINTS
	default y
	help
	  Built-in Tosya kernel engine (Generic Netlink v12) with Viola
	  caller admission and signed manifest verification.
EOF

ln -sfn ../Tosya/src drivers/tosya
grep -q "drivers/tosya" drivers/Makefile || echo 'obj-$(CONFIG_TOSYA) += tosya/' >> drivers/Makefile
grep -q "drivers/tosya/Kconfig" drivers/Kconfig || sed -i '/endmenu/i source "drivers/tosya/Kconfig"' drivers/Kconfig
echo "[+] Tosya (Viola) wired into drivers/tosya."
