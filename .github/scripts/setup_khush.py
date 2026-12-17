#!/usr/bin/env python3
"""In-tree RabehX/KHush installer and Linux 6.1 hook injector."""

import argparse
import os
import re
import shutil
import sys


def read_text(path: str) -> str:
    with open(path, "r", encoding="utf-8") as f:
        return f.read().replace("\r\n", "\n")


def write_text(path: str, content: str) -> None:
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(content)


def insert_once(
    content: str,
    rel_path: str,
    label: str,
    marker: str,
    pattern: str,
    replacement: str,
    *,
    is_regex: bool = False,
) -> str:
    if marker in content:
        return content
    if is_regex:
        matches = list(re.finditer(pattern, content, flags=re.MULTILINE | re.DOTALL))
        if len(matches) != 1:
            raise RuntimeError(
                f"{rel_path} [{label}]: expected 1 regex match, found {len(matches)}"
            )
        m = matches[0]
        return content[: m.start()] + m.expand(replacement) + content[m.end() :]
    count = content.count(pattern)
    if count != 1:
        raise RuntimeError(f"{rel_path} [{label}]: expected 1 match, found {count}")
    return content.replace(pattern, replacement, 1)


def copy_khush_sources(kernel_dir: str, khush_dir: str) -> None:
    dst_inc = os.path.join(kernel_dir, "include", "linux", "khush.h")
    shutil.copyfile(os.path.join(khush_dir, "patches", "include", "linux", "khush.h"), dst_inc)

    dst_drv = os.path.join(kernel_dir, "drivers", "khush")
    dst_core = os.path.join(dst_drv, "core")
    if os.path.exists(dst_core):
        shutil.rmtree(dst_core)
    os.makedirs(dst_drv, exist_ok=True)
    shutil.copytree(os.path.join(khush_dir, "core"), dst_core)

    for fname in ("Kconfig", "Makefile", "khush_intree.c"):
        shutil.copyfile(os.path.join(khush_dir, "patches", fname), os.path.join(dst_drv, fname))

    mk_path = os.path.join(dst_drv, "Makefile")
    mk = read_text(mk_path)
    if "-I$(srctree)/$(src)/core" not in mk:
        if "-I$(src)/core" not in mk:
            raise RuntimeError("drivers/khush/Makefile: expected '-I$(src)/core' flag not found")
        mk = mk.replace("-I$(src)/core", "-I$(srctree)/$(src)/core -I$(src)/core", 1)
        write_text(mk_path, mk)


def wire_drivers_kbuild(kernel_dir: str) -> None:
    mk_path = os.path.join(kernel_dir, "drivers", "Makefile")
    mk = read_text(mk_path)
    if "khush/" not in mk:
        if not mk.endswith("\n"):
            mk += "\n"
        mk += "obj-$(CONFIG_KHUSH)\t\t+= khush/\n"
        write_text(mk_path, mk)

    kc_path = os.path.join(kernel_dir, "drivers", "Kconfig")
    kc = read_text(kc_path)
    if "drivers/khush/Kconfig" not in kc:
        idx = kc.rfind("endmenu")
        if idx == -1:
            raise RuntimeError("drivers/Kconfig: could not find 'endmenu'")
        kc = kc[:idx] + 'source "drivers/khush/Kconfig"\n' + kc[idx:]
        write_text(kc_path, kc)


def patch_ioprio(kernel_dir: str) -> None:
    rel = os.path.join("block", "ioprio.c")
    path = os.path.join(kernel_dir, rel)
    txt = read_text(path)
    txt = insert_once(
        txt, rel, "include", "#include <linux/khush.h>",
        "#include <linux/syscalls.h>\n",
        "#include <linux/syscalls.h>\n#include <linux/khush.h>\n",
    )
    txt = insert_once(
        txt, rel, "ioprio_set", "khush_ioprio_should_hide(which, who)",
        r"(SYSCALL_DEFINE3\(ioprio_set,.*?\n\tret = ioprio_check_cap\(ioprio\);)",
        r"\1",
        is_regex=True,
    ) if False else txt  # noop placeholder avoided below
    if txt.count("khush_ioprio_should_hide(which, who)") == 0:
        txt = insert_once(
            txt, rel, "ioprio_set", "__khush_set_never__",
            "(SYSCALL_DEFINE3\\(ioprio_set,.*?\\n)(\\tret = ioprio_check_cap\\(ioprio\\);)",
            "\\1#ifdef CONFIG_KHUSH\n\tif (khush_ioprio_should_hide(which, who))\n\t\treturn -ESRCH;\n#endif\n\\2",
            is_regex=True,
        )
    if txt.count("khush_ioprio_should_hide(which, who)") == 1:
        txt = insert_once(
            txt, rel, "ioprio_get", "__khush_get_never__",
            "(SYSCALL_DEFINE2\\(ioprio_get,.*?\\n)(\\trcu_read_lock\\(\\);\\n\\tswitch \\(which\\))",
            "\\1#ifdef CONFIG_KHUSH\n\tif (khush_ioprio_should_hide(which, who))\n\t\treturn -ESRCH;\n#endif\n\\2",
            is_regex=True,
        )
    write_text(path, txt)


def patch_binder_alloc(kernel_dir: str) -> None:
    rel = os.path.join("drivers", "android", "binder_alloc.c")
    path = os.path.join(kernel_dir, rel)
    txt = read_text(path)
    txt = insert_once(
        txt, rel, "include", "#include <linux/khush.h>",
        "#include <linux/uaccess.h>\n",
        "#include <linux/uaccess.h>\n#include <linux/khush.h>\n",
    )
    txt = insert_once(
        txt, rel, "copy_user_to_buffer_entry", "binder_size_t khush_off = buffer_offset;",
        "(binder_alloc_copy_user_to_buffer\\([^)]*\\)\\s*\\{\\n)(\\tif \\(!check_buffer\\(alloc, buffer, buffer_offset, bytes\\)\\))",
        "\\1#ifdef CONFIG_KHUSH\n\tbinder_size_t khush_off = buffer_offset;\n\tsize_t khush_bytes = bytes;\n#endif\n\\2",
        is_regex=True,
    )
    txt = insert_once(
        txt, rel, "copy_user_to_buffer_exit", "khush_binder_after_copy(",
        "(binder_alloc_copy_user_to_buffer\\(.*?\\n)(\\treturn 0;\\n\\})",
        "\\1#ifdef CONFIG_KHUSH\n\tkhush_binder_after_copy(alloc, buffer, khush_off, khush_bytes);\n#endif\n\\2",
        is_regex=True,
    )
    write_text(path, txt)


def patch_binder(kernel_dir: str) -> None:
    rel = os.path.join("drivers", "android", "binder.c")
    path = os.path.join(kernel_dir, rel)
    txt = read_text(path)
    txt = insert_once(
        txt, rel, "include", "#include <linux/khush.h>",
        "#include <linux/uaccess.h>\n",
        "#include <linux/uaccess.h>\n#include <linux/khush.h>\n",
    )
    txt = insert_once(
        txt, rel, "binder_transaction_entry", "khush_binder_on_tx(",
        "\tint t_debug_id = atomic_inc_return(&binder_last_id);\n",
        "\tint t_debug_id = atomic_inc_return(&binder_last_id);\n"
        "#ifdef CONFIG_KHUSH\n\tkhush_binder_on_tx(tr, reply);\n#endif\n",
    )
    if txt.count("khush_binder_on_tx_done()") == 0:
        txt = insert_once(
            txt, rel, "binder_transaction_normal_exit", "__khush_tx_done_1__",
            "\tsmp_wmb();\n\tWRITE_ONCE(e->debug_id_done, t_debug_id);\n\treturn;\n\nerr_dead_proc_or_thread:",
            "\tsmp_wmb();\n\tWRITE_ONCE(e->debug_id_done, t_debug_id);\n"
            "#ifdef CONFIG_KHUSH\n\tkhush_binder_on_tx_done();\n#endif\n\treturn;\n\nerr_dead_proc_or_thread:",
        )
    if txt.count("khush_binder_on_tx_done()") == 1:
        txt = insert_once(
            txt, rel, "binder_transaction_err_exit", "__khush_tx_done_2__",
            "\t\tthread->return_error.cmd = return_error;\n\t\tbinder_enqueue_thread_work(thread, &thread->return_error.work);\n\t}\n}",
            "\t\tthread->return_error.cmd = return_error;\n\t\tbinder_enqueue_thread_work(thread, &thread->return_error.work);\n\t}\n"
            "#ifdef CONFIG_KHUSH\n\tkhush_binder_on_tx_done();\n#endif\n}",
        )
    txt = insert_once(
        txt, rel, "binder_ioctl_ctx", "unsigned long khush_ctx[8] = { 0 };",
        "(static long binder_ioctl\\(.*?\\n\tstruct binder_thread \\*thread;\\n)",
        "\\1#ifdef CONFIG_KHUSH\n\tunsigned long khush_ctx[8] = { 0 };\n#endif\n",
        is_regex=True,
    )
    txt = insert_once(
        txt, rel, "binder_ioctl_enter", "khush_hook_binder_ioctl_enter(",
        "(static long binder_ioctl\\(.*?\\n)(\\tswitch \\(cmd\\) \\{\\n\\tcase BINDER_WRITE_READ:)",
        "\\1#ifdef CONFIG_KHUSH\n\tkhush_hook_binder_ioctl_enter(cmd, arg, khush_ctx, sizeof(khush_ctx));\n#endif\n\\2",
        is_regex=True,
    )
    txt = insert_once(
        txt, rel, "binder_ioctl_exit", "khush_hook_binder_ioctl_exit(",
        "(err_unlocked:\\n)(\\ttrace_binder_ioctl_done\\(ret\\);)",
        "\\1#ifdef CONFIG_KHUSH\n\tkhush_hook_binder_ioctl_exit(khush_ctx, sizeof(khush_ctx));\n#endif\n\\2",
        is_regex=True,
    )
    write_text(path, txt)


def patch_namei(kernel_dir: str) -> None:
    rel = os.path.join("fs", "namei.c")
    path = os.path.join(kernel_dir, rel)
    txt = read_text(path)
    txt = insert_once(
        txt, rel, "include", "#include <linux/khush.h>",
        "#include <linux/uaccess.h>\n",
        "#include <linux/uaccess.h>\n#include <linux/khush.h>\n",
    )
    txt = insert_once(
        txt, rel, "inode_permission", "khush_vfs_should_hide_inode(",
        "\tretval = sb_permission(inode->i_sb, inode, mask);\n\tif (retval)\n\t\treturn retval;",
        "#ifdef CONFIG_KHUSH\n\tif (khush_vfs_should_hide_inode(inode))\n\t\treturn -ENOENT;\n#endif\n\n"
        "\tretval = sb_permission(inode->i_sb, inode, mask);\n\tif (retval)\n\t\treturn retval;",
    )
    txt = insert_once(
        txt, rel, "complete_walk", "khush_vfs_should_hide_path(",
        "\tif (likely(!(nd->state & ND_JUMPED)))\n\t\treturn 0;",
        "#ifdef CONFIG_KHUSH\n\tif (khush_vfs_should_hide_path(&nd->path))\n\t\treturn -ENOENT;\n#endif\n"
        "\tif (likely(!(nd->state & ND_JUMPED)))\n\t\treturn 0;",
    )
    write_text(path, txt)


def patch_read_write(kernel_dir: str) -> None:
    rel = os.path.join("fs", "read_write.c")
    path = os.path.join(kernel_dir, rel)
    txt = read_text(path)
    txt = insert_once(
        txt, rel, "include", "#include <linux/khush.h>",
        "#include <linux/uaccess.h>\n",
        "#include <linux/uaccess.h>\n#include <linux/khush.h>\n",
    )
    txt = insert_once(
        txt, rel, "do_writev", "khush_writev_should_suppress(",
        "(static ssize_t do_writev\\([^)]*\\)\\s*\\{\\n)(\\tstruct fd f = fdget_pos\\(fd\\);)",
        "\\1#ifdef CONFIG_KHUSH\n\tlong khush_ret = khush_writev_should_suppress(vec, vlen);\n\tif (khush_ret > 0)\n\t\treturn khush_ret;\n#endif\n\\2",
        is_regex=True,
    )
    write_text(path, txt)


def patch_readdir(kernel_dir: str) -> None:
    rel = os.path.join("fs", "readdir.c")
    path = os.path.join(kernel_dir, rel)
    txt = read_text(path)
    txt = insert_once(
        txt, rel, "include", "#include <linux/khush.h>",
        "#include <linux/uaccess.h>\n",
        "#include <linux/uaccess.h>\n#include <linux/khush.h>\n",
    )
    txt = insert_once(
        txt, rel, "iterate_dir", "khush_vfs_enter_dir(",
        "\t\tctx->pos = file->f_pos;\n"
        "\t\tif (shared)\n"
        "\t\t\tres = file->f_op->iterate_shared(file, ctx);\n"
        "\t\telse\n"
        "\t\t\tres = file->f_op->iterate(file, ctx);\n"
        "\t\tfile->f_pos = ctx->pos;",
        "\t\tctx->pos = file->f_pos;\n"
        "#ifdef CONFIG_KHUSH\n\t\tkhush_vfs_enter_dir(file);\n#endif\n"
        "\t\tif (shared)\n"
        "\t\t\tres = file->f_op->iterate_shared(file, ctx);\n"
        "\t\telse\n"
        "\t\t\tres = file->f_op->iterate(file, ctx);\n"
        "#ifdef CONFIG_KHUSH\n\t\tkhush_vfs_exit_dir();\n#endif\n"
        "\t\tfile->f_pos = ctx->pos;",
    )
    if txt.count("khush_vfs_should_hide_dirent(") == 0:
        txt = insert_once(
            txt, rel, "filldir", "__khush_filldir_never__",
            "(static bool filldir\\(.*?buf->error = verify_dirent_name\\(name, namlen\\);\\n\\tif \\(unlikely\\(buf->error\\)\\)\\n\\t\\treturn false;\\n)",
            "\\1#ifdef CONFIG_KHUSH\n\tif (khush_vfs_should_hide_dirent(ino, name, namlen))\n\t\treturn true;\n#endif\n",
            is_regex=True,
        )
    if txt.count("khush_vfs_should_hide_dirent(") == 1:
        txt = insert_once(
            txt, rel, "filldir64", "__khush_filldir64_never__",
            "(static bool filldir64\\(.*?buf->error = verify_dirent_name\\(name, namlen\\);\\n\\tif \\(unlikely\\(buf->error\\)\\)\\n\\t\\treturn false;\\n)",
            "\\1#ifdef CONFIG_KHUSH\n\tif (khush_vfs_should_hide_dirent(ino, name, namlen))\n\t\treturn true;\n#endif\n",
            is_regex=True,
        )
    write_text(path, txt)


def patch_sys(kernel_dir: str) -> None:
    rel = os.path.join("kernel", "sys.c")
    path = os.path.join(kernel_dir, rel)
    txt = read_text(path)
    txt = insert_once(
        txt, rel, "include", "#include <linux/khush.h>",
        "#include <linux/syscalls.h>\n",
        "#include <linux/syscalls.h>\n#include <linux/khush.h>\n",
    )
    if txt.count("khush_prio_should_hide(which, who)") == 0:
        txt = insert_once(
            txt, rel, "setpriority", "__khush_setprio_never__",
            "(SYSCALL_DEFINE3\\(setpriority,.*?\\n)(\\tif \\(which > PRIO_USER \\|\\| which < PRIO_PROCESS\\))",
            "\\1#ifdef CONFIG_KHUSH\n\tif (khush_prio_should_hide(which, who))\n\t\treturn -ESRCH;\n#endif\n\\2",
            is_regex=True,
        )
    if txt.count("khush_prio_should_hide(which, who)") == 1:
        txt = insert_once(
            txt, rel, "getpriority", "__khush_getprio_never__",
            "(SYSCALL_DEFINE2\\(getpriority,.*?\\n)(\\tif \\(which > PRIO_USER \\|\\| which < PRIO_PROCESS\\))",
            "\\1#ifdef CONFIG_KHUSH\n\tif (khush_prio_should_hide(which, who))\n\t\treturn -ESRCH;\n#endif\n\\2",
            is_regex=True,
        )
    txt = insert_once(
        txt, rel, "prctl", "khush_handle_prctl(",
        "\terror = security_task_prctl(option, arg2, arg3, arg4, arg5);\n\tif (error != -ENOSYS)",
        "#ifdef CONFIG_KHUSH\n\tif (option == 0x4B485331)\n\t\treturn khush_handle_prctl(arg2, arg3, arg4);\n#endif\n"
        "\terror = security_task_prctl(option, arg2, arg3, arg4, arg5);\n\tif (error != -ENOSYS)",
    )
    write_text(path, txt)


def main() -> int:
    parser = argparse.ArgumentParser(description="Install RabehX/KHush in-tree for Linux 6.1")
    parser.add_argument("--kernel-dir", default=".", help="Kernel source root")
    parser.add_argument("--khush-dir", required=True, help="Cloned RabehX/KHush repo root")
    args = parser.parse_args()

    kernel_dir = os.path.abspath(args.kernel_dir)
    khush_dir = os.path.abspath(args.khush_dir)

    copy_khush_sources(kernel_dir, khush_dir)
    wire_drivers_kbuild(kernel_dir)
    patch_ioprio(kernel_dir)
    patch_binder_alloc(kernel_dir)
    patch_binder(kernel_dir)
    patch_namei(kernel_dir)
    patch_read_write(kernel_dir)
    patch_readdir(kernel_dir)
    patch_sys(kernel_dir)

    print("[+] KHush in-tree sources and all 11 Linux 6.1 hooks installed cleanly.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
