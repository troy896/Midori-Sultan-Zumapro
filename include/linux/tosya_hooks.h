/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef _LINUX_TOSYA_HOOKS_H
#define _LINUX_TOSYA_HOOKS_H

#include <linux/types.h>

struct task_struct;
struct linux_binprm;

#if defined(CONFIG_TOSYA) && defined(CONFIG_ANDROID_ONLY_VH_TRACING)
void tosya_auth_hook_exit(struct task_struct *task, bool group_dead);
void tosya_auth_hook_exec(struct task_struct *task, pid_t old_pid,
			  struct linux_binprm *bprm);
#else
static inline void tosya_auth_hook_exit(struct task_struct *task,
					bool group_dead)
{
}
static inline void tosya_auth_hook_exec(struct task_struct *task,
					pid_t old_pid,
					struct linux_binprm *bprm)
{
}
#endif

#endif /* _LINUX_TOSYA_HOOKS_H */
