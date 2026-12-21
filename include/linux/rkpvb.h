/* SPDX-License-Identifier: GPL-2.0 */
#ifndef _LINUX_RKPVB_H
#define _LINUX_RKPVB_H

struct cred;
struct task_struct;

#if defined(CONFIG_RKPVB) && !defined(CONFIG_KPROBES)
void rkpvb_on_commit_creds(struct cred *new);
void rkpvb_on_wake_up_new_task(struct task_struct *t);
#else
static inline void rkpvb_on_commit_creds(struct cred *new) {}
static inline void rkpvb_on_wake_up_new_task(struct task_struct *t) {}
#endif

#endif /* _LINUX_RKPVB_H */
