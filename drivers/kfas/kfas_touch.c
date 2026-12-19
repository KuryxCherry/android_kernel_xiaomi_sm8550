// SPDX-License-Identifier: GPL-2.0-only
/*
 * Kernel Frame-Aware Scheduler (KFAS) - Touch-Driven Daily Scheduler
 *
 * Subscribes directly to touchscreen input events via kernel input_handler
 * and transitions CPU FreqQoS limits, WALT governor rate limits/hispeed_freq,
 * and sched_boost cleanly between active touch interaction and idle rest.
 *
 * Strictly isolated from active game sessions:
 *   - Uses dedicated per-cluster daily_max_req / daily_min_req FreqQoS handles.
 *   - Automatically suspends and releases all daily limits on game entry,
 *     then restores the selected daily mode on game exit.
 *   - Tracks sched_boost reference count accurately so disable/suspend never
 *     leaks global boost counts.
 */
#include <linux/atomic.h>
#include <linux/cpumask.h>
#include <linux/input.h>
#include <linux/jiffies.h>
#include <linux/ktime.h>
#include <linux/pm_qos.h>
#include <linux/slab.h>
#include <linux/workqueue.h>

#include "kfas_internal.h"

#define KFAS_TOUCH_KICK_INTERVAL_NS	150000000ULL
#define KFAS_TOUCH_WATCHDOG_MS		5000U
#define KFAS_TOUCH_STALE_EVENT_NS	4500000000ULL

static const unsigned int kfas_touch_stock_up[3] = { 500U, 500U, 500U };
static const unsigned int kfas_touch_stock_down[3] = { 20000U, 10000U,
						       5000U };
static const unsigned int kfas_touch_stock_hi[3] = { 1267200U, 1555200U,
						     1728000U };
static const int kfas_touch_stock_rtg[3] = { 787200, 768000, 0 };

static void kfas_touch_init_profiles(void)
{
	g_kfas.daily_profiles[KFAS_MODE_POWERSAVE] = (struct kfas_daily_profile){
		.max_khz = { 1785600, 2188800, 2342400 },
		.min_act_khz = { 1017600, 729600, 729600 },
		.hi_act_khz = { 787200, 902400, 902400 },
		.hi_idle_khz = { 0, 0, 0 },
		.rtg_khz = { 787200, 614400, 0 },
		.act_up_us = 1000,
		.act_down_us = 1000,
		.idle_up_us = 2000,
		.idle_down_us = 0,
		.touch_boost = 2,
	};

	g_kfas.daily_profiles[KFAS_MODE_BALANCE] = (struct kfas_daily_profile){
		.max_khz = { 1785600, 2592000, 2726400 },
		.min_act_khz = { 1017600, 729600, 864000 },
		.hi_act_khz = { 672000, 1555200, 1651200 },
		.hi_idle_khz = { 691200, 499200, 595200 },
		.rtg_khz = { 787200, 729600, 0 },
		.act_up_us = 1000,
		.act_down_us = 1000,
		.idle_up_us = 2000,
		.idle_down_us = 0,
		.touch_boost = 2,
	};

	g_kfas.daily_profiles[KFAS_MODE_PERFORMANCE] = (struct kfas_daily_profile){
		.max_khz = { 2016000, 2707200, 2841600 },
		.min_act_khz = { 1017600, 1056000, 1132800 },
		.hi_act_khz = { 902400, 1555200, 1651200 },
		.hi_idle_khz = { 1075200, 1324800, 1286400 },
		.rtg_khz = { 902400, 768000, 0 },
		.act_up_us = 1000,
		.act_down_us = 1000,
		.idle_up_us = 2000,
		.idle_down_us = 0,
		.touch_boost = 1,
	};

	g_kfas.daily_profiles[KFAS_MODE_FAST] = (struct kfas_daily_profile){
		.max_khz = { 2016000, 2803200, 3187200 },
		.min_act_khz = { 1017600, 1056000, 1132800 },
		.hi_act_khz = { 1017600, 1555200, 1651200 },
		.hi_idle_khz = { 1171200, 1440000, 1497600 },
		.rtg_khz = { 1017600, 844800, 0 },
		.act_up_us = 1000,
		.act_down_us = 1000,
		.idle_up_us = 2000,
		.idle_down_us = 0,
		.touch_boost = 1,
	};
}

static void kfas_touch_set_active_state_locked(bool active)
{
	unsigned long flags;

	raw_spin_lock_irqsave(&g_kfas.touch_lock, flags);
	g_kfas.touch_active = active;
	raw_spin_unlock_irqrestore(&g_kfas.touch_lock, flags);
}

static void kfas_touch_clear_input_locked(void)
{
	unsigned long flags;

	raw_spin_lock_irqsave(&g_kfas.touch_lock, flags);
	g_kfas.touch_finger_down = false;
	g_kfas.touch_event_seq++;
	raw_spin_unlock_irqrestore(&g_kfas.touch_lock, flags);
}

static void kfas_touch_set_boost_locked(int want)
{
	const struct kfas_walt_ops *ops;

	if (g_kfas.touch_held_boost == want)
		return;

	ops = smp_load_acquire(&g_kfas.walt_ops);
	if (g_kfas.touch_held_boost > 0) {
		if (ops && ops->set_sched_boost)
			ops->set_sched_boost(-g_kfas.touch_held_boost);
		g_kfas.touch_held_boost = 0;
	}

	if (want > 0 && ops && ops->set_sched_boost) {
		if (ops->set_sched_boost(want) == 0)
			g_kfas.touch_held_boost = want;
	}
}

static void kfas_touch_update_cluster_qos(struct kfas_cluster *cl,
					  unsigned int min_khz,
					  unsigned int max_khz)
{
	if (!cl->daily_qos_ready)
		return;

	if (max_khz >= cl->daily_max_khz) {
		if (max_khz != cl->daily_max_khz &&
		    freq_qos_update_request(&cl->daily_max_req,
					    (s32)max_khz) >= 0)
			cl->daily_max_khz = max_khz;
		if (min_khz != cl->daily_min_khz &&
		    freq_qos_update_request(&cl->daily_min_req,
					    (s32)min_khz) >= 0)
			cl->daily_min_khz = min_khz;
	} else {
		if (min_khz != cl->daily_min_khz &&
		    freq_qos_update_request(&cl->daily_min_req,
					    (s32)min_khz) >= 0)
			cl->daily_min_khz = min_khz;
		if (max_khz != cl->daily_max_khz &&
		    freq_qos_update_request(&cl->daily_max_req,
					    (s32)max_khz) >= 0)
			cl->daily_max_khz = max_khz;
	}
}

static void kfas_touch_apply_active_locked(void)
{
	const struct kfas_daily_profile *prof;
	const struct kfas_walt_ops *ops;
	bool first_entry;
	u32 i, n;

	if (!smp_load_acquire(&g_kfas.freq_inited))
		return;

	prof = &g_kfas.daily_profiles[g_kfas.daily_sched_mode];
	ops = smp_load_acquire(&g_kfas.walt_ops);
	n = min_t(u32, g_kfas.nr_clusters, 3U);

	for (i = 0; i < n; i++) {
		struct kfas_cluster *cl = &g_kfas.clusters[i];

		kfas_touch_update_cluster_qos(cl, prof->min_act_khz[i],
					      prof->max_khz[i]);
		if (ops && ops->set_cluster_gov_params)
			ops->set_cluster_gov_params(cl->policy_cpu,
						    prof->act_up_us,
						    prof->act_down_us,
						    prof->hi_act_khz[i],
						    prof->rtg_khz[i]);
	}

	kfas_touch_set_boost_locked(prof->touch_boost);

	first_entry = !g_kfas.touch_active;
	kfas_touch_set_active_state_locked(true);
	if (first_entry)
		g_kfas.touch_activations++;
}

static void kfas_touch_apply_idle_locked(void)
{
	const struct kfas_daily_profile *prof;
	const struct kfas_walt_ops *ops;
	u32 i, n;

	kfas_touch_set_boost_locked(0);
	kfas_touch_set_active_state_locked(false);

	if (!smp_load_acquire(&g_kfas.freq_inited))
		return;

	prof = &g_kfas.daily_profiles[g_kfas.daily_sched_mode];
	ops = smp_load_acquire(&g_kfas.walt_ops);
	n = min_t(u32, g_kfas.nr_clusters, 3U);

	for (i = 0; i < n; i++) {
		struct kfas_cluster *cl = &g_kfas.clusters[i];

		kfas_touch_update_cluster_qos(cl, FREQ_QOS_MIN_DEFAULT_VALUE,
					      prof->max_khz[i]);
		if (ops && ops->set_cluster_gov_params)
			ops->set_cluster_gov_params(cl->policy_cpu,
						    prof->idle_up_us,
						    prof->idle_down_us,
						    prof->hi_idle_khz[i],
						    prof->rtg_khz[i]);
	}
}

static void kfas_touch_apply_game_gov_locked(void)
{
	const struct kfas_walt_ops *ops = smp_load_acquire(&g_kfas.walt_ops);
	u32 i, n;

	if (!smp_load_acquire(&g_kfas.freq_inited) ||
	    !ops || !ops->set_cluster_gov_params)
		return;

	n = min_t(u32, g_kfas.nr_clusters, 3U);
	for (i = 0; i < n; i++)
		ops->set_cluster_gov_params(g_kfas.clusters[i].policy_cpu,
					    2000U, 2000U, 0U, -1);
	g_kfas.touch_game_gov_active = true;
}

static bool kfas_touch_restore_stock_gov_locked(void)
{
	const struct kfas_walt_ops *ops = smp_load_acquire(&g_kfas.walt_ops);
	bool restored = true;
	u32 i, n;

	if (!smp_load_acquire(&g_kfas.freq_inited) ||
	    !ops || !ops->set_cluster_gov_params)
		return false;

	n = min_t(u32, g_kfas.nr_clusters, 3U);
	for (i = 0; i < n; i++) {
		if (ops->set_cluster_gov_params(g_kfas.clusters[i].policy_cpu,
						kfas_touch_stock_up[i],
						kfas_touch_stock_down[i],
						kfas_touch_stock_hi[i],
						kfas_touch_stock_rtg[i]))
			restored = false;
	}
	return restored;
}

static void kfas_touch_release_all_locked(bool restore_stock_gov)
{
	u32 i, n;

	kfas_touch_set_boost_locked(0);
	kfas_touch_set_active_state_locked(false);
	kfas_touch_clear_input_locked();

	if (!smp_load_acquire(&g_kfas.freq_inited))
		return;

	n = min_t(u32, g_kfas.nr_clusters, 3U);
	for (i = 0; i < n; i++) {
		struct kfas_cluster *cl = &g_kfas.clusters[i];

		kfas_touch_update_cluster_qos(cl, FREQ_QOS_MIN_DEFAULT_VALUE,
					      FREQ_QOS_MAX_DEFAULT_VALUE);
	}
	if (restore_stock_gov &&
	    kfas_touch_restore_stock_gov_locked())
		g_kfas.touch_game_gov_active = false;
}

static void kfas_touch_work_fn(struct work_struct *work)
{
	unsigned long flags;
	bool finger_down;
	u32 hold_ms, delay_ms;

	mutex_lock(&g_kfas.touch_mutex);
	if (!READ_ONCE(g_kfas.daily_sched_enable) ||
	    READ_ONCE(g_kfas.touch_suspended) ||
	    READ_ONCE(g_kfas.session_active)) {
		mutex_unlock(&g_kfas.touch_mutex);
		return;
	}

	raw_spin_lock_irqsave(&g_kfas.touch_lock, flags);
	finger_down = g_kfas.touch_finger_down;
	raw_spin_unlock_irqrestore(&g_kfas.touch_lock, flags);

	if (!g_kfas.touch_active)
		kfas_touch_apply_active_locked();

	hold_ms = clamp_t(u32, READ_ONCE(g_kfas.daily_sched_hold_ms),
			  200U, 5000U);
	delay_ms = finger_down ? max_t(u32, hold_ms * 2U,
				       KFAS_TOUCH_WATCHDOG_MS) : hold_ms;
	if (g_kfas.wq)
		mod_delayed_work(g_kfas.wq, &g_kfas.touch_release_work,
				 msecs_to_jiffies(delay_ms));
	mutex_unlock(&g_kfas.touch_mutex);
}

static void kfas_touch_release_work_fn(struct work_struct *work)
{
	unsigned long flags;
	bool finger_down;
	u64 last_ns, now_ns;
	u32 event_seq;
	u32 hold_ms;

	mutex_lock(&g_kfas.touch_mutex);
	if (!READ_ONCE(g_kfas.daily_sched_enable) ||
	    READ_ONCE(g_kfas.touch_suspended) ||
	    READ_ONCE(g_kfas.session_active)) {
		mutex_unlock(&g_kfas.touch_mutex);
		return;
	}

	raw_spin_lock_irqsave(&g_kfas.touch_lock, flags);
	finger_down = g_kfas.touch_finger_down;
	last_ns = g_kfas.touch_last_event_ns;
	event_seq = g_kfas.touch_event_seq;
	raw_spin_unlock_irqrestore(&g_kfas.touch_lock, flags);

	now_ns = ktime_get_mono_fast_ns();
	if (finger_down && now_ns >= last_ns &&
	    (now_ns - last_ns) < KFAS_TOUCH_STALE_EVENT_NS) {
		hold_ms = clamp_t(u32, READ_ONCE(g_kfas.daily_sched_hold_ms),
				  200U, 5000U);
		if (g_kfas.wq)
			mod_delayed_work(g_kfas.wq,
					 &g_kfas.touch_release_work,
					 msecs_to_jiffies(max_t(u32,
								hold_ms * 2U,
								KFAS_TOUCH_WATCHDOG_MS)));
		mutex_unlock(&g_kfas.touch_mutex);
		return;
	}

	if (finger_down) {
		bool new_event;

		/*
		 * Stuck finger_down (lost UP or backwards fast clock): clear it
		 * only when no newer input event arrived. If input did arrive,
		 * leave the new state alone and reschedule instead of applying
		 * an idle transition over it.
		 */
		raw_spin_lock_irqsave(&g_kfas.touch_lock, flags);
		new_event = g_kfas.touch_event_seq != event_seq;
		if (!new_event) {
			g_kfas.touch_finger_down = false;
			g_kfas.touch_event_seq++;
		}
		raw_spin_unlock_irqrestore(&g_kfas.touch_lock, flags);

		if (new_event) {
			hold_ms = clamp_t(u32,
					  READ_ONCE(g_kfas.daily_sched_hold_ms),
					  200U, 5000U);
			if (g_kfas.wq)
				mod_delayed_work(g_kfas.wq,
						 &g_kfas.touch_release_work,
						 msecs_to_jiffies(max_t(u32,
									hold_ms * 2U,
									KFAS_TOUCH_WATCHDOG_MS)));
			mutex_unlock(&g_kfas.touch_mutex);
			return;
		}
	}

	if (g_kfas.touch_active)
		kfas_touch_apply_idle_locked();
	else
		kfas_touch_set_active_state_locked(false);
	mutex_unlock(&g_kfas.touch_mutex);
}

#if IS_ENABLED(CONFIG_INPUT)
static void kfas_touch_input_event(struct input_handle *handle,
				   unsigned int type, unsigned int code,
				   int value)
{
	unsigned long flags;
	bool should_kick = false;
	u64 now_ns;

	if (!READ_ONCE(g_kfas.daily_sched_enable) ||
	    READ_ONCE(g_kfas.touch_suspended) ||
	    READ_ONCE(g_kfas.session_active) ||
	    !g_kfas.wq)
		return;

	if (type == EV_KEY && code == BTN_TOUCH) {
		bool down = !!value;
		bool was_down;

		now_ns = ktime_get_mono_fast_ns();
		raw_spin_lock_irqsave(&g_kfas.touch_lock, flags);
		was_down = g_kfas.touch_finger_down;
		g_kfas.touch_finger_down = down;
		g_kfas.touch_last_event_ns = now_ns;
		g_kfas.touch_event_seq++;
		if (down && (!g_kfas.touch_active || !was_down ||
			     (now_ns >= g_kfas.touch_last_kick_ns &&
			      now_ns - g_kfas.touch_last_kick_ns >=
			      KFAS_TOUCH_KICK_INTERVAL_NS))) {
			g_kfas.touch_last_kick_ns = now_ns;
			should_kick = true;
		} else if (!down && was_down) {
			should_kick = true;
		}
		raw_spin_unlock_irqrestore(&g_kfas.touch_lock, flags);
		if (should_kick)
			queue_work(g_kfas.wq, &g_kfas.touch_work);
		return;
	}

	if (type == EV_ABS &&
	    (code == ABS_MT_POSITION_X || code == ABS_MT_POSITION_Y ||
	     code == ABS_X || code == ABS_Y)) {
		now_ns = ktime_get_mono_fast_ns();
		raw_spin_lock_irqsave(&g_kfas.touch_lock, flags);
		g_kfas.touch_last_event_ns = now_ns;
		g_kfas.touch_event_seq++;
		if (!g_kfas.touch_active ||
		    (now_ns >= g_kfas.touch_last_kick_ns &&
		     now_ns - g_kfas.touch_last_kick_ns >=
		     KFAS_TOUCH_KICK_INTERVAL_NS)) {
			g_kfas.touch_last_kick_ns = now_ns;
			should_kick = true;
		}
		raw_spin_unlock_irqrestore(&g_kfas.touch_lock, flags);
		if (should_kick)
			queue_work(g_kfas.wq, &g_kfas.touch_work);
	}
}

static int kfas_touch_input_connect(struct input_handler *handler,
				    struct input_dev *dev,
				    const struct input_device_id *id)
{
	struct input_handle *handle;
	int err;

	handle = kzalloc(sizeof(*handle), GFP_KERNEL);
	if (!handle)
		return -ENOMEM;

	handle->dev = dev;
	handle->handler = handler;
	handle->name = "kfas-touch";

	err = input_register_handle(handle);
	if (err)
		goto err_free;

	err = input_open_device(handle);
	if (err)
		goto err_unreg;

	atomic_inc(&g_kfas.touch_input_devs);
	return 0;

err_unreg:
	input_unregister_handle(handle);
err_free:
	kfree(handle);
	return err;
}

static void kfas_touch_input_disconnect(struct input_handle *handle)
{
	atomic_dec(&g_kfas.touch_input_devs);
	input_close_device(handle);
	input_unregister_handle(handle);
	kfree(handle);
}

static const struct input_device_id kfas_touch_ids[] = {
	/* Multi-touch touchscreen */
	{
		.flags = INPUT_DEVICE_ID_MATCH_EVBIT |
			INPUT_DEVICE_ID_MATCH_ABSBIT,
		.evbit = { BIT_MASK(EV_ABS) },
		.absbit = { [BIT_WORD(ABS_MT_POSITION_X)] =
			BIT_MASK(ABS_MT_POSITION_X) |
			BIT_MASK(ABS_MT_POSITION_Y)
		},
	},
	/* Single-touch / touchpad */
	{
		.flags = INPUT_DEVICE_ID_MATCH_KEYBIT |
			INPUT_DEVICE_ID_MATCH_ABSBIT,
		.keybit = { [BIT_WORD(BTN_TOUCH)] = BIT_MASK(BTN_TOUCH) },
		.absbit = { [BIT_WORD(ABS_X)] =
			BIT_MASK(ABS_X) | BIT_MASK(ABS_Y)
		},
	},
	{ },
};

static struct input_handler kfas_touch_input_handler = {
	.event		= kfas_touch_input_event,
	.connect	= kfas_touch_input_connect,
	.disconnect	= kfas_touch_input_disconnect,
	.name		= "kfas-touch",
	.id_table	= kfas_touch_ids,
};

static bool g_kfas_touch_handler_registered;
#endif

void kfas_touch_suspend_for_game(void)
{
	bool apply_game_gov;

	mutex_lock(&g_kfas.touch_mutex);
	WRITE_ONCE(g_kfas.touch_suspended, true);
	mutex_unlock(&g_kfas.touch_mutex);

	cancel_work_sync(&g_kfas.touch_work);
	cancel_delayed_work_sync(&g_kfas.touch_release_work);

	mutex_lock(&g_kfas.touch_mutex);
	apply_game_gov = READ_ONCE(g_kfas.daily_sched_enable);
	kfas_touch_release_all_locked(false);
	if (apply_game_gov) {
		g_kfas.touch_game_gov_active = false;
		kfas_touch_apply_game_gov_locked();
	} else if (g_kfas.touch_game_gov_active &&
		   kfas_touch_restore_stock_gov_locked()) {
		g_kfas.touch_game_gov_active = false;
	}
	mutex_unlock(&g_kfas.touch_mutex);
}

void kfas_touch_resume_from_game(void)
{
	mutex_lock(&g_kfas.touch_mutex);
	WRITE_ONCE(g_kfas.touch_suspended, false);
	if (READ_ONCE(g_kfas.daily_sched_enable)) {
		kfas_touch_apply_idle_locked();
		g_kfas.touch_game_gov_active = false;
	} else if (g_kfas.touch_game_gov_active &&
		   kfas_touch_restore_stock_gov_locked()) {
		g_kfas.touch_game_gov_active = false;
	}
	mutex_unlock(&g_kfas.touch_mutex);
}

int kfas_touch_set_enable_locked(bool val)
{
	int ret;

	if (val) {
		mutex_lock(&g_kfas.ctrl_mutex);
		ret = kfas_freq_ensure_init_locked();
		mutex_unlock(&g_kfas.ctrl_mutex);
		if (ret)
			return ret;

		mutex_lock(&g_kfas.touch_mutex);
		WRITE_ONCE(g_kfas.daily_sched_enable, true);
		WRITE_ONCE(g_kfas.touch_suspended, g_kfas.session_active);
		if (!g_kfas.touch_suspended)
			kfas_touch_apply_idle_locked();
		mutex_unlock(&g_kfas.touch_mutex);
		return 0;
	}

	mutex_lock(&g_kfas.touch_mutex);
	WRITE_ONCE(g_kfas.daily_sched_enable, false);
	mutex_unlock(&g_kfas.touch_mutex);

	cancel_work_sync(&g_kfas.touch_work);
	cancel_delayed_work_sync(&g_kfas.touch_release_work);

	mutex_lock(&g_kfas.touch_mutex);
	kfas_touch_release_all_locked(!g_kfas.touch_suspended);
	mutex_unlock(&g_kfas.touch_mutex);
	return 0;
}

int kfas_touch_set_mode(enum kfas_mode mode)
{
	if (mode >= KFAS_MODE_COUNT)
		return -EINVAL;

	mutex_lock(&g_kfas.touch_mutex);
	g_kfas.daily_sched_mode = mode;
	if (READ_ONCE(g_kfas.daily_sched_enable) && !g_kfas.touch_suspended) {
		if (g_kfas.touch_active)
			kfas_touch_apply_active_locked();
		else
			kfas_touch_apply_idle_locked();
	}
	mutex_unlock(&g_kfas.touch_mutex);
	return 0;
}

int kfas_touch_set_hold_ms(u32 hold_ms)
{
	if (hold_ms < 200 || hold_ms > 5000)
		return -EINVAL;

	WRITE_ONCE(g_kfas.daily_sched_hold_ms, hold_ms);
	return 0;
}

ssize_t kfas_touch_format_status(char *buf, size_t size)
{
	unsigned long flags;
	bool finger_down;
	ssize_t len = 0;
	u32 i;

	mutex_lock(&g_kfas.touch_mutex);
	raw_spin_lock_irqsave(&g_kfas.touch_lock, flags);
	finger_down = g_kfas.touch_finger_down;
	raw_spin_unlock_irqrestore(&g_kfas.touch_lock, flags);

	len += scnprintf(buf + len, size - len,
			 "enabled=%d mode=%s active=%d suspended=%d down=%d held_boost=%d hold_ms=%u activations=%llu input_devs=%d walt_bridge=%d\n",
			 READ_ONCE(g_kfas.daily_sched_enable) ? 1 : 0,
			 kfas_mode_name(g_kfas.daily_sched_mode),
			 g_kfas.touch_active ? 1 : 0,
			 g_kfas.touch_suspended ? 1 : 0,
			 finger_down ? 1 : 0,
			 g_kfas.touch_held_boost,
			 READ_ONCE(g_kfas.daily_sched_hold_ms),
			 (unsigned long long)g_kfas.touch_activations,
			 atomic_read(&g_kfas.touch_input_devs),
			 smp_load_acquire(&g_kfas.walt_ops) ? 1 : 0);

	if (smp_load_acquire(&g_kfas.freq_inited)) {
		for (i = 0; i < g_kfas.nr_clusters && len < (ssize_t)size - 64; i++) {
			const struct kfas_cluster *cl = &g_kfas.clusters[i];

			len += scnprintf(buf + len, size - len,
					 "cluster%u(policy%u): daily_min=%u daily_max=%u\n",
					 i, cl->policy_cpu, cl->daily_min_khz,
					 cl->daily_max_khz == FREQ_QOS_MAX_DEFAULT_VALUE ?
						0 : cl->daily_max_khz);
		}
	}
	mutex_unlock(&g_kfas.touch_mutex);
	return len;
}

void kfas_touch_init(void)
{
	int ret;

	mutex_init(&g_kfas.touch_mutex);
	raw_spin_lock_init(&g_kfas.touch_lock);
	INIT_WORK(&g_kfas.touch_work, kfas_touch_work_fn);
	INIT_DELAYED_WORK(&g_kfas.touch_release_work,
			   kfas_touch_release_work_fn);

	kfas_touch_init_profiles();
	WRITE_ONCE(g_kfas.daily_sched_enable, false);
	g_kfas.daily_sched_mode = KFAS_MODE_POWERSAVE;
	WRITE_ONCE(g_kfas.daily_sched_hold_ms, 1500U);
	g_kfas.touch_event_seq = 0;
	atomic_set(&g_kfas.touch_input_devs, 0);

#if IS_ENABLED(CONFIG_INPUT)
	ret = input_register_handler(&kfas_touch_input_handler);
	if (ret)
		pr_warn("kfas: touch input_register_handler failed: %d\n", ret);
	else
		g_kfas_touch_handler_registered = true;
#endif
}

void kfas_touch_exit(void)
{
	mutex_lock(&g_kfas.touch_mutex);
	WRITE_ONCE(g_kfas.daily_sched_enable, false);
	mutex_unlock(&g_kfas.touch_mutex);

#if IS_ENABLED(CONFIG_INPUT)
	if (g_kfas_touch_handler_registered) {
		input_unregister_handler(&kfas_touch_input_handler);
		g_kfas_touch_handler_registered = false;
	}
#endif
	cancel_work_sync(&g_kfas.touch_work);
	cancel_delayed_work_sync(&g_kfas.touch_release_work);

	mutex_lock(&g_kfas.touch_mutex);
	kfas_touch_release_all_locked(false);
	mutex_unlock(&g_kfas.touch_mutex);
}
