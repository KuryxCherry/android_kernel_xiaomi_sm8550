// SPDX-License-Identifier: GPL-2.0-only
/*
 * Kernel Frame-Aware Scheduler (KFAS) - In-Tree GPU Devfreq Telemetry
 *
 * Hooks built-in devfreq tracepoints (zero cross-module CFI risk) to capture
 * Adreno/GPU utilization and frequency for CPU vs. GPU bottleneck separation.
 */
#include <linux/devfreq.h>
#include <linux/device.h>
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/string.h>
#include <trace/events/devfreq.h>

#include "kfas_internal.h"

static struct devfreq *g_gpu_df;

static inline u32 kfas_gpu_busy_pct(unsigned long busy, unsigned long total)
{
	u64 pct = div64_u64((u64)busy * 100ULL, (u64)total);

	return pct > 100ULL ? 100U : (u32)pct;
}

static inline bool kfas_is_gpu_devfreq(struct devfreq *df)
{
	const char *name;

	if (!df)
		return false;
	name = dev_name(&df->dev);
	if (!name)
		return false;

	if (strstr(name, "kgsl-3d0"))
		return true;
	if (strstr(name, "bw") || strstr(name, "bus"))
		return false;

	return strstr(name, "gpu") != NULL;
}

static void kfas_record_gpu_locked_update(struct devfreq *df,
					  unsigned long freq_hz)
{
	unsigned long busy = READ_ONCE(df->last_status.busy_time);
	unsigned long total = READ_ONCE(df->last_status.total_time);
	unsigned long max_hz = READ_ONCE(df->scaling_max_freq);
	unsigned long flags;
	u32 busy_pct = 0;

	if (total > 0)
		busy_pct = kfas_gpu_busy_pct(busy, total);

	raw_spin_lock_irqsave(&g_kfas.gpu_lock, flags);
	if (!g_gpu_df) {
		get_device(&df->dev);
		WRITE_ONCE(g_gpu_df, df);
	}
	g_kfas.gpu.busy_pct = busy_pct;
	g_kfas.gpu.freq_mhz = (u32)(freq_hz / 1000000UL);
	if (max_hz > 0)
		g_kfas.gpu.max_freq_mhz = (u32)(max_hz / 1000000UL);
	g_kfas.gpu.ts_ns = ktime_get_mono_fast_ns();
	g_kfas.gpu.valid = true;
	raw_spin_unlock_irqrestore(&g_kfas.gpu_lock, flags);
}

static void kfas_tp_devfreq_monitor(void *data, struct devfreq *df)
{
	struct devfreq *gpu_df = READ_ONCE(g_gpu_df);

	/*
	 * Once g_gpu_df is lazily bound on the first GPU devfreq event, filter
	 * by direct pointer equality and skip non-session updates with zero
	 * dev_name()/strstr() overhead.
	 */
	if (likely(gpu_df)) {
		if (df != gpu_df || !READ_ONCE(g_kfas.session_active))
			return;
	} else if (!kfas_is_gpu_devfreq(df)) {
		return;
	}

	kfas_record_gpu_locked_update(df, READ_ONCE(df->previous_freq));
}

static void kfas_tp_devfreq_freq(void *data, struct devfreq *df,
				 unsigned long freq, unsigned long prev_freq)
{
	struct devfreq *gpu_df = READ_ONCE(g_gpu_df);

	if (likely(gpu_df)) {
		if (df != gpu_df || !READ_ONCE(g_kfas.session_active))
			return;
	} else if (!kfas_is_gpu_devfreq(df)) {
		return;
	}

	kfas_record_gpu_locked_update(df, freq);
}

void kfas_gpu_init(void)
{
	int r1, r2;

	raw_spin_lock_init(&g_kfas.gpu_lock);
	r1 = register_trace_devfreq_monitor(kfas_tp_devfreq_monitor, NULL);
	r2 = register_trace_devfreq_frequency(kfas_tp_devfreq_freq, NULL);
	g_kfas.gpu_tp_active = (!r1 || !r2);
	if (r1 && r2)
		pr_warn("kfas: devfreq GPU tracepoints unavailable (%d/%d)\n",
			r1, r2);
}

void kfas_gpu_exit(void)
{
	struct devfreq *df;
	unsigned long flags;

	if (!g_kfas.gpu_tp_active)
		return;
	unregister_trace_devfreq_monitor(kfas_tp_devfreq_monitor, NULL);
	unregister_trace_devfreq_frequency(kfas_tp_devfreq_freq, NULL);
	g_kfas.gpu_tp_active = false;

	raw_spin_lock_irqsave(&g_kfas.gpu_lock, flags);
	df = g_gpu_df;
	WRITE_ONCE(g_gpu_df, NULL);
	raw_spin_unlock_irqrestore(&g_kfas.gpu_lock, flags);
	if (df)
		put_device(&df->dev);
}

void kfas_gpu_get_snapshot(struct kfas_gpu_snap *out)
{
	unsigned long flags;
	unsigned long busy = 0, total = 0, freq_hz = 0, max_hz = 0;
	bool sampled_live = false;
	u64 now = ktime_get_mono_fast_ns();

	raw_spin_lock_irqsave(&g_kfas.gpu_lock, flags);
	*out = g_kfas.gpu;
	/*
	 * Adreno's msm-adreno-tz updates df->last_status continuously but only
	 * emits devfreq_frequency when OPP changes. Refresh fields directly
	 * under gpu_lock when tracepoint timestamp ages past 150ms so steady
	 * GPU frequencies keep valid=true during gameplay.
	 */
	if (g_gpu_df && (!out->valid || now <= out->ts_ns ||
			 (now - out->ts_ns) > 150ULL * NSEC_PER_MSEC)) {
		busy = READ_ONCE(g_gpu_df->last_status.busy_time);
		total = READ_ONCE(g_gpu_df->last_status.total_time);
		freq_hz = READ_ONCE(g_gpu_df->previous_freq);
		max_hz = READ_ONCE(g_gpu_df->scaling_max_freq);
		sampled_live = true;
	}
	raw_spin_unlock_irqrestore(&g_kfas.gpu_lock, flags);

	if (sampled_live) {
		if (total > 0)
			out->busy_pct = kfas_gpu_busy_pct(busy, total);
		if (freq_hz > 0)
			out->freq_mhz = (u32)(freq_hz / 1000000UL);
		if (max_hz > 0)
			out->max_freq_mhz = (u32)(max_hz / 1000000UL);
		out->ts_ns = now;
		out->valid = (out->freq_mhz > 0);
		return;
	}

	if (out->valid && now > out->ts_ns &&
	    (now - out->ts_ns) > 2000ULL * NSEC_PER_MSEC)
		out->valid = false;
}
