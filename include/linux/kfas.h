/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Kernel Frame-Aware Scheduler (KFAS) - WALT Scheduler Bridge Interface
 */
#ifndef _LINUX_KFAS_H
#define _LINUX_KFAS_H

#include <linux/types.h>

struct task_struct;

struct kfas_walt_ops {
	int (*set_core_ctl_boost)(bool boost);
	int (*set_task_placement)(struct task_struct *p, int target_cpu,
				  bool mvp, int boost, u64 boost_period_ns);
	void (*clear_task_placement)(struct task_struct *p);
	u32 (*get_task_demand_scaled)(struct task_struct *p);
	int (*set_sched_boost)(int type);
	int (*set_cluster_gov_params)(unsigned int cpu, unsigned int up_us,
				      unsigned int down_us,
				      unsigned int hispeed_freq,
				      int rtg_boost_freq);
};

/*
 * Single provider; register/unregister may sleep. Both callbacks are required.
 * After a successful registration keep the table, code and data alive until
 * unregister returns. Callbacks run under the KFAS control mutex and must not
 * re-enter KFAS. Do not hold callback locks while registering/unregistering.
 */
struct kfas_dcvs_ops {
	int (*get_limits)(u32 *l3_min, u32 *l3_max,
			  u32 *ddr_min, u32 *ddr_max);
	int (*set_floor)(u32 l3_khz, u32 ddr_khz);
};

#if IS_ENABLED(CONFIG_KFAS)
int kfas_register_walt_ops(const struct kfas_walt_ops *ops);
void kfas_unregister_walt_ops(void);
int kfas_register_dcvs_ops(const struct kfas_dcvs_ops *ops);
void kfas_unregister_dcvs_ops(void);
#else
static inline int kfas_register_walt_ops(const struct kfas_walt_ops *ops)
{
	return 0;
}
static inline void kfas_unregister_walt_ops(void)
{
}
static inline int kfas_register_dcvs_ops(const struct kfas_dcvs_ops *ops)
{
	return 0;
}
static inline void kfas_unregister_dcvs_ops(void)
{
}
#endif

#endif /* _LINUX_KFAS_H */
