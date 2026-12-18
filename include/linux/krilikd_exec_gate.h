/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef _LINUX_KRILIKD_EXEC_GATE_H
#define _LINUX_KRILIKD_EXEC_GATE_H

#include <linux/types.h>

struct task_struct;
struct linux_binprm;

#if defined(CONFIG_KRILIKD_EXEC_GATE) && defined(CONFIG_ANDROID_ONLY_VH_TRACING)
void krilikd_exec_gate_on_exec(struct task_struct *p, pid_t old_pid,
			       struct linux_binprm *bprm);
#else
static inline void krilikd_exec_gate_on_exec(struct task_struct *p,
					     pid_t old_pid,
					     struct linux_binprm *bprm)
{
}
#endif

#endif /* _LINUX_KRILIKD_EXEC_GATE_H */
