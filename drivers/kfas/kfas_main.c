// SPDX-License-Identifier: GPL-2.0-only
/*
 * Kernel Frame-Aware Scheduler (KFAS) - Core Lifecycle & WALT Bridge
 */
#include <linux/hrtimer.h>
#include <linux/init.h>
#include <linux/kfas.h>
#include <linux/module.h>
#include <linux/pid.h>
#include <linux/pid_namespace.h>
#include <linux/rcupdate.h>
#include <linux/sched/mm.h>
#include <linux/sched/signal.h>
#include <linux/sched/task.h>
#include <linux/string.h>
#include <linux/workqueue.h>
#include <trace/events/sched.h>

#include "kfas_internal.h"

#define KFAS_IDLE_TIMEOUT_MS	1000

/* A built-in qcom_dcvs can register before our late_initcall. */
struct kfas_state g_kfas = {
	.ctrl_mutex = __MUTEX_INITIALIZER(g_kfas.ctrl_mutex),
};

const char *kfas_mode_name(enum kfas_mode mode)
{
	switch (mode) {
	case KFAS_MODE_POWERSAVE:
		return "powersave";
	case KFAS_MODE_BALANCE:
		return "balance";
	case KFAS_MODE_PERFORMANCE:
		return "performance";
	case KFAS_MODE_FAST:
		return "fast";
	default:
		return "balance";
	}
}

const char *kfas_bn_name(enum kfas_bottleneck bn)
{
	switch (bn) {
	case KFAS_BN_OK:
		return "OK";
	case KFAS_BN_CPU:
		return "CPU";
	case KFAS_BN_SCHED:
		return "SCHED";
	case KFAS_BN_GPU:
		return "GPU";
	default:
		return "OK";
	}
}

int kfas_register_walt_ops(const struct kfas_walt_ops *ops)
{
	if (!ops)
		return -EINVAL;
	smp_store_release(&g_kfas.walt_ops, ops);
	pr_info("kfas: sched_walt bridge registered\n");
	return 0;
}
EXPORT_SYMBOL_GPL(kfas_register_walt_ops);

void kfas_unregister_walt_ops(void)
{
	smp_store_release(&g_kfas.walt_ops, NULL);
}
EXPORT_SYMBOL_GPL(kfas_unregister_walt_ops);

int kfas_register_dcvs_ops(const struct kfas_dcvs_ops *ops)
{
	int ret = 0;

	if (!ops || !ops->get_limits || !ops->set_floor)
		return -EINVAL;

	/* Unregister has no owner argument: never replace a live provider. */
	mutex_lock(&g_kfas.ctrl_mutex);
	if (!g_kfas.dcvs_ops) {
		g_kfas.dcvs_ops = ops;
		pr_info("kfas: qcom_dcvs bridge registered\n");
	} else if (g_kfas.dcvs_ops != ops) {
		ret = -EBUSY;
	}
	mutex_unlock(&g_kfas.ctrl_mutex);
	return ret;
}
EXPORT_SYMBOL_GPL(kfas_register_dcvs_ops);

void kfas_unregister_dcvs_ops(void)
{
	/* Drain callbacks and discard limits and votes in one critical section. */
	mutex_lock(&g_kfas.ctrl_mutex);
	kfas_freq_release_dcvs_locked();
	g_kfas.dcvs_ops = NULL;
	g_kfas.dcvs_limits_ready = false;
	g_kfas.dcvs_vote_valid = false;
	g_kfas.dcvs_l3_min_khz = 0;
	g_kfas.dcvs_l3_max_khz = 0;
	g_kfas.dcvs_ddr_min_khz = 0;
	g_kfas.dcvs_ddr_max_khz = 0;
	g_kfas.cur_l3_khz = 0;
	g_kfas.cur_ddr_khz = 0;
	mutex_unlock(&g_kfas.ctrl_mutex);
}
EXPORT_SYMBOL_GPL(kfas_unregister_dcvs_ops);

static void kfas_init_default_profiles(void)
{
	g_kfas.enabled = true;
	g_kfas.mode = KFAS_MODE_BALANCE;
	g_kfas.placement_enable = true;
	g_kfas.contain_workers = true;
	g_kfas.unpause_big = true;
	g_kfas.daily_enable = false;
	g_kfas.dcvs_enable = true;

	g_kfas.mode_cfg[KFAS_MODE_POWERSAVE] = (struct kfas_mode_cfg){
		.margin_pct = 4,
		.up_gain = 85,
		.down_gain = 150,
		.down_hold_frames = 12,
		.little_floor_khz = 844800,
		.temp_thresh_mc = 82000,
		.worker_uclamp_max = 280,
		.crit_uclamp_min = 200,
		.prime_enable = false,
	};

	g_kfas.mode_cfg[KFAS_MODE_BALANCE] = (struct kfas_mode_cfg){
		.margin_pct = 8,
		.up_gain = 115,
		.down_gain = 120,
		.down_hold_frames = 16,
		.little_floor_khz = 1017600,
		.temp_thresh_mc = 0,
		.worker_uclamp_max = 350,
		.crit_uclamp_min = 220,
		.prime_enable = true,
	};

	g_kfas.mode_cfg[KFAS_MODE_PERFORMANCE] = (struct kfas_mode_cfg){
		.margin_pct = 12,
		.up_gain = 150,
		.down_gain = 85,
		.down_hold_frames = 24,
		.little_floor_khz = 1228800,
		.temp_thresh_mc = 95000,
		.worker_uclamp_max = 420,
		.crit_uclamp_min = 280,
		.prime_enable = true,
	};

	g_kfas.mode_cfg[KFAS_MODE_FAST] = (struct kfas_mode_cfg){
		.margin_pct = 16,
		.up_gain = 190,
		.down_gain = 55,
		.down_hold_frames = 36,
		.little_floor_khz = 1344000,
		.temp_thresh_mc = 95000,
		.worker_uclamp_max = 480,
		.crit_uclamp_min = 360,
		.prime_enable = true,
	};
}

static bool kfas_pop_frame(struct kfas_frame_sample *out)
{
	unsigned long flags;
	bool ok = false;

	raw_spin_lock_irqsave(&g_kfas.frame_lock, flags);
	if (g_kfas.ring_tail != g_kfas.ring_head) {
		*out = g_kfas.ring[g_kfas.ring_tail];
		g_kfas.ring_tail = (g_kfas.ring_tail + 1) & KFAS_RING_MASK;
		ok = true;
	}
	raw_spin_unlock_irqrestore(&g_kfas.frame_lock, flags);
	return ok;
}

static void kfas_frame_work_fn(struct work_struct *work)
{
	struct kfas_frame_sample sample;
	bool was_rendering;
	bool processed = false;

	mutex_lock(&g_kfas.ctrl_mutex);
	if (!g_kfas.session_active) {
		mutex_unlock(&g_kfas.ctrl_mutex);
		return;
	}

	was_rendering = g_kfas.rendering_active;
	while (kfas_pop_frame(&sample)) {
		kfas_freq_on_frame_locked(&sample);
		processed = true;
	}

	if (processed) {
		kfas_freq_arm_rescue_locked();
		mod_delayed_work(g_kfas.wq, &g_kfas.idle_work,
				 msecs_to_jiffies(KFAS_IDLE_TIMEOUT_MS));
		if (!was_rendering && g_kfas.placement_enable)
			mod_delayed_work(g_kfas.wq, &g_kfas.place_work,
					 msecs_to_jiffies(20));
	}
	mutex_unlock(&g_kfas.ctrl_mutex);
}

static enum hrtimer_restart kfas_pre_rescue_timer_cb(struct hrtimer *timer)
{
	if (READ_ONCE(g_kfas.session_active) &&
	    READ_ONCE(g_kfas.rendering_active) &&
	    g_kfas.rescue_wq)
		queue_work(g_kfas.rescue_wq, &g_kfas.pre_rescue_work);
	return HRTIMER_NORESTART;
}

static void kfas_pre_rescue_work_fn(struct work_struct *work)
{
	mutex_lock(&g_kfas.ctrl_mutex);
	if (g_kfas.session_active && g_kfas.rendering_active &&
	    !g_kfas.rescue_active)
		kfas_freq_on_pre_rescue_locked();
	mutex_unlock(&g_kfas.ctrl_mutex);
}

static enum hrtimer_restart kfas_rescue_timer_cb(struct hrtimer *timer)
{
	if (READ_ONCE(g_kfas.session_active) &&
	    READ_ONCE(g_kfas.rendering_active) &&
	    g_kfas.rescue_wq)
		queue_work(g_kfas.rescue_wq, &g_kfas.rescue_work);
	return HRTIMER_NORESTART;
}

static void kfas_rescue_work_fn(struct work_struct *work)
{
	mutex_lock(&g_kfas.ctrl_mutex);
	if (g_kfas.session_active && g_kfas.rendering_active &&
	    !g_kfas.rescue_active &&
	    (u32)atomic_read(&g_kfas.frame_seq) == g_kfas.rescue_armed_seq)
		kfas_freq_on_mid_rescue_locked();
	mutex_unlock(&g_kfas.ctrl_mutex);
}

static void kfas_idle_work_fn(struct work_struct *work)
{
	unsigned long flags;

	mutex_lock(&g_kfas.ctrl_mutex);
	if (g_kfas.session_active && g_kfas.rendering_active) {
		raw_spin_lock_irqsave(&g_kfas.dq_lock, flags);
		WRITE_ONCE(g_kfas.rendering_active, false);
		g_kfas.dq_pre_deadline_ns = 0;
		raw_spin_unlock_irqrestore(&g_kfas.dq_lock, flags);
		g_kfas.rescue_deadline_ns = 0;
		hrtimer_cancel(&g_kfas.pre_rescue_timer);
		hrtimer_cancel(&g_kfas.rescue_timer);
		g_kfas.rescue_active = false;
		g_kfas.jank_streak = 0;
		g_kfas.win5_idx = 0;
		g_kfas.win5_cnt = 0;
		g_kfas.surplus_streak = 0;
		g_kfas.down_cooldown = 0;
		/* Relax ceilings, DCVS & core_ctl during loading/paused screens */
		kfas_freq_release_limits_locked();
		kfas_place_idle_relax_locked();
	}
	mutex_unlock(&g_kfas.ctrl_mutex);
}

static bool kfas_leader_live(struct task_struct *leader)
{
	return leader && pid_alive(leader) &&
	       !(READ_ONCE(leader->flags) & PF_EXITING);
}

struct task_struct *kfas_get_live_leader(pid_t pid)
{
	struct task_struct *task, *leader = NULL;

	rcu_read_lock();
	task = pid_task(find_pid_ns(pid, &init_pid_ns), PIDTYPE_PID);
	if (task && pid_alive(task))
		leader = READ_ONCE(task->group_leader);
	if (kfas_leader_live(leader))
		get_task_struct(leader);
	else
		leader = NULL;
	rcu_read_unlock();
	return leader;
}

bool kfas_watch_leader_locked(struct task_struct *leader)
{
	lockdep_assert_held(&g_kfas.session_mutex);
	lockdep_assert_held(&g_kfas.ctrl_mutex);
	if (WARN_ON_ONCE(g_kfas.watched_leader))
		return false;

	WRITE_ONCE(g_kfas.watched_leader, leader);
	/*
	 * Order publication before testing PF_EXITING. Pairs with do_exit()'s
	 * atomic_dec_and_test(&tsk->signal->live) between setting PF_EXITING
	 * and the tracepoint's watch lookup. Either we see exit or it sees us.
	 */
	smp_mb();
	if (!kfas_leader_live(leader)) {
		WRITE_ONCE(g_kfas.watched_leader, NULL);
		return false;
	}
	get_task_struct(leader);
	return true;
}

void kfas_unwatch_leader_locked(void)
{
	struct task_struct *leader = g_kfas.watched_leader;

	lockdep_assert_held(&g_kfas.session_mutex);
	lockdep_assert_held(&g_kfas.ctrl_mutex);
	WRITE_ONCE(g_kfas.watched_leader, NULL);
	if (leader)
		put_task_struct(leader);
}

static void kfas_exit_work_fn(struct work_struct *work)
{
	/* A queued exit can outlive its session, even across numeric PID reuse. */
	mutex_lock(&g_kfas.session_mutex);
	if (g_kfas.watched_leader && !kfas_leader_live(g_kfas.watched_leader)) {
		if (g_kfas.session_active)
			kfas_session_stop_locked();
		else if (g_kfas.daily_active)
			kfas_daily_stop_locked();
	}
	mutex_unlock(&g_kfas.session_mutex);
}

static void kfas_tp_process_exit(void *data, struct task_struct *p)
{
	/* Compare only; the worker rechecks the current watch under the lock. */
	if (unlikely(p == READ_ONCE(g_kfas.watched_leader)))
		queue_work(g_kfas.wq, &g_kfas.exit_work);
}

int kfas_session_start_locked(pid_t pid, const u32 *fps_list, u32 nr_fps)
{
	struct task_struct *leader;
	struct mm_struct *target_mm;
	u32 n_fps;
	int ret;

	if (!g_kfas.enabled)
		return -EPERM;
	if (!g_kfas.exit_tp_active)
		return -EOPNOTSUPP;

	leader = kfas_get_live_leader(pid);
	if (!leader)
		return -ESRCH;

	n_fps = min_t(u32, nr_fps, KFAS_MAX_TARGET_FPS);

	/*
	 * Idempotent fast path: if the exact same live process (verified by
	 * both tgid and mm_struct) is already attached, avoid tearing down and
	 * re-registering uprobes or resetting FEAS history on redundant attach
	 * events; update candidate FPS list in place if it changed.
	 */
	target_mm = READ_ONCE(g_kfas.target_mm);
	if (g_kfas.session_active && g_kfas.watched_leader == leader &&
	    target_mm && READ_ONCE(g_kfas.target_pid) == leader->tgid) {
		struct mm_struct *mm = get_task_mm(leader);
		bool same_mm = mm == target_mm;

		if (mm)
			mmput(mm);
		if (same_mm) {
			mutex_lock(&g_kfas.ctrl_mutex);
			if (g_kfas.nr_cand_fps != n_fps ||
			    memcmp(g_kfas.cand_fps, fps_list,
				   n_fps * sizeof(u32))) {
				g_kfas.nr_cand_fps = n_fps;
				memcpy(g_kfas.cand_fps, fps_list,
				       n_fps * sizeof(u32));
				WRITE_ONCE(g_kfas.locked_fps,
					   n_fps > 0 ?
					   g_kfas.cand_fps[n_fps - 1] : 60);
				g_kfas.fps_ring_idx = 0;
				g_kfas.fps_ring_cnt = 0;
				g_kfas.fps_eval_cnt = 0;
				g_kfas.fps_down_streak = 0;
			}
			mutex_unlock(&g_kfas.ctrl_mutex);
			put_task_struct(leader);
			return 0;
		}
	}

	/* Always yield daily app assist cleanly before starting a game session */
	kfas_daily_stop_locked();

	if (g_kfas.session_active)
		kfas_session_stop_locked();

	kfas_touch_suspend_for_game();

	mutex_lock(&g_kfas.ctrl_mutex);
	ret = kfas_freq_ensure_init_locked();
	if (!ret && !kfas_watch_leader_locked(leader))
		ret = -ESRCH;
	if (ret) {
		mutex_unlock(&g_kfas.ctrl_mutex);
		kfas_touch_resume_from_game();
		put_task_struct(leader);
		return ret;
	}

	g_kfas.nr_cand_fps = n_fps;
	memcpy(g_kfas.cand_fps, fps_list, g_kfas.nr_cand_fps * sizeof(u32));
	kfas_freq_reset_session_locked();
	kfas_place_session_start_locked();
	WRITE_ONCE(g_kfas.session_active, true);
	mutex_unlock(&g_kfas.ctrl_mutex);

	ret = kfas_uprobe_attach_locked(leader);
	put_task_struct(leader);
	if (ret)
		kfas_session_stop_locked();
	return ret;
}

void kfas_session_stop_locked(void)
{
	if (!g_kfas.session_active && !g_kfas.target_mm && !g_kfas.probe_inode)
		return;

	/*
	 * 1. Detach uprobes first so no new frame callbacks fire.
	 * 2. Mark session inactive & drain pending works/hrtimer outside
	 *    ctrl_mutex (frame_work -> rescue_timer -> rescue_work order).
	 * 3. Restore all FreqQoS, core_ctl, WALT pipeline, and uclamp state.
	 */
	if (g_kfas.target_mm || g_kfas.probe_inode)
		kfas_uprobe_detach_locked();

	mutex_lock(&g_kfas.ctrl_mutex);
	kfas_unwatch_leader_locked();
	WRITE_ONCE(g_kfas.session_active, false);
	WRITE_ONCE(g_kfas.rendering_active, false);
	g_kfas.rescue_deadline_ns = 0;
	g_kfas.rescue_active = false;
	mutex_unlock(&g_kfas.ctrl_mutex);

	cancel_work_sync(&g_kfas.frame_work);
	hrtimer_cancel(&g_kfas.pre_rescue_timer);
	cancel_work_sync(&g_kfas.pre_rescue_work);
	hrtimer_cancel(&g_kfas.rescue_timer);
	cancel_work_sync(&g_kfas.rescue_work);
	cancel_delayed_work_sync(&g_kfas.idle_work);
	cancel_delayed_work_sync(&g_kfas.place_work);

	mutex_lock(&g_kfas.ctrl_mutex);
	kfas_place_session_stop_locked();
	kfas_freq_release_limits_locked();
	WRITE_ONCE(g_kfas.render_tid, 0);
	g_kfas.cur_fps_x10 = 0;
	g_kfas.last_bn = KFAS_BN_OK;
	mutex_unlock(&g_kfas.ctrl_mutex);

	kfas_touch_resume_from_game();
}

static int __init kfas_init(void)
{
	int ret;

	mutex_init(&g_kfas.session_mutex);
	raw_spin_lock_init(&g_kfas.frame_lock);
	raw_spin_lock_init(&g_kfas.dq_lock);

	kfas_init_default_profiles();

	g_kfas.wq = alloc_workqueue("kfas_wq",
				    WQ_HIGHPRI | WQ_UNBOUND | WQ_MEM_RECLAIM,
				    1);
	if (!g_kfas.wq)
		return -ENOMEM;
	/*
	 * Rescue work must not queue behind the serialized control works
	 * (frame, placement, daily and touch) on the shared KFAS workqueue.
	 * Both queues still serialize state through ctrl_mutex.
	 */
	g_kfas.rescue_wq = alloc_workqueue("kfas_rescue_wq",
					   WQ_HIGHPRI | WQ_UNBOUND |
					   WQ_MEM_RECLAIM, 1);
	if (!g_kfas.rescue_wq) {
		destroy_workqueue(g_kfas.wq);
		return -ENOMEM;
	}

	INIT_WORK(&g_kfas.frame_work, kfas_frame_work_fn);
	INIT_WORK(&g_kfas.pre_rescue_work, kfas_pre_rescue_work_fn);
	INIT_WORK(&g_kfas.rescue_work, kfas_rescue_work_fn);
	INIT_WORK(&g_kfas.exit_work, kfas_exit_work_fn);
	INIT_DELAYED_WORK(&g_kfas.idle_work, kfas_idle_work_fn);
	INIT_DELAYED_WORK(&g_kfas.place_work, kfas_place_work_fn);
	INIT_DELAYED_WORK(&g_kfas.daily_work, kfas_daily_work_fn);
	hrtimer_init(&g_kfas.pre_rescue_timer, CLOCK_MONOTONIC,
		     HRTIMER_MODE_REL);
	g_kfas.pre_rescue_timer.function = kfas_pre_rescue_timer_cb;
	hrtimer_init(&g_kfas.rescue_timer, CLOCK_MONOTONIC, HRTIMER_MODE_REL);
	g_kfas.rescue_timer.function = kfas_rescue_timer_cb;
	atomic_set(&g_kfas.frame_seq, 0);

	kfas_gpu_init();
	kfas_place_init();
	kfas_daily_init();
	kfas_touch_init();

	ret = register_trace_sched_process_exit(kfas_tp_process_exit, NULL);
	g_kfas.exit_tp_active = !ret;
	if (ret)
		pr_warn("kfas: exit trace unavailable (%d), PID tracking disabled\n", ret);

	ret = kfas_sysfs_init();
	if (ret) {
		pr_err("kfas: sysfs init failed: %d\n", ret);
		if (g_kfas.exit_tp_active)
			unregister_trace_sched_process_exit(kfas_tp_process_exit, NULL);
		kfas_touch_exit();
		kfas_gpu_exit();
		destroy_workqueue(g_kfas.rescue_wq);
		destroy_workqueue(g_kfas.wq);
		return ret;
	}

	pr_info("kfas: initialized v%s (idle bypass active)\n", KFAS_VERSION);
	return 0;
}
late_initcall(kfas_init);
