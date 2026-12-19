// SPDX-License-Identifier: GPL-2.0-only
/*
 * Kernel Frame-Aware Scheduler (KFAS) - Multi-Cluster FreqQoS & DCVS Controller
 *
 * Implements closed-loop frame-time regulation over Linux FreqQoS & QCOM DCVS
 * with adaptive target-FPS locking, ARM Energy-Model (EM) OPP efficiency-knee
 * mapping, multiplicative capacity estimation, 5-frame sliding-window drift
 * detection, two-stage (dequeueBuffer pre-deadline + post-budget) hrtimer
 * ceiling rescue, CPU/SCHED/GPU bottleneck separation, and soft thermal guard.
 */
#include <linux/arch_topology.h>
#include <linux/cpufreq.h>
#include <linux/energy_model.h>
#include <linux/hrtimer.h>
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/pid.h>
#include <linux/pid_namespace.h>
#include <linux/pm_qos.h>
#include <linux/rcupdate.h>
#include <linux/sched/signal.h>
#include <linux/sched/task.h>
#include <linux/sort.h>
#include <linux/string.h>
#include <linux/thermal.h>
#include <linux/topology.h>

#include "kfas_internal.h"

static int cmp_u32_asc(const void *a, const void *b)
{
	u32 va = *(const u32 *)a;
	u32 vb = *(const u32 *)b;

	if (va < vb)
		return -1;
	if (va > vb)
		return 1;
	return 0;
}

static int cmp_u64_asc(const void *a, const void *b)
{
	u64 va = *(const u64 *)a;
	u64 vb = *(const u64 *)b;

	if (va < vb)
		return -1;
	if (va > vb)
		return 1;
	return 0;
}

static int cmp_cluster_cap(const void *a, const void *b)
{
	const struct kfas_cluster *ca = a;
	const struct kfas_cluster *cb = b;

	if (ca->cap_orig < cb->cap_orig)
		return -1;
	if (ca->cap_orig > cb->cap_orig)
		return 1;
	if (ca->policy_cpu < cb->policy_cpu)
		return -1;
	if (ca->policy_cpu > cb->policy_cpu)
		return 1;
	return 0;
}

static void kfas_cluster_init_em(struct kfas_cluster *cl)
{
	unsigned int min_f, max_f, span;
	u32 k;
#ifdef CONFIG_ENERGY_MODEL
	struct em_perf_domain *pd;
#endif

	if (cl->nr_opps == 0)
		return;

	min_f = cl->opps[0];
	max_f = cl->opps[cl->nr_opps - 1];
	if (max_f == 0)
		return;
	span = max_f > min_f ? (max_f - min_f) : 1;

	for (k = 0; k < cl->nr_opps; k++) {
		cl->opp_cap[k] = (unsigned int)div_u64(
			(u64)(cl->opps[k] - min_f) * 1000ULL + span / 2, span);
		cl->opp_cost[k] = 0;
	}
	cl->opp_eff_idx = cl->nr_opps > 2 ? (cl->nr_opps * 65U) / 100U :
			  (cl->nr_opps - 1);
	cl->em_ready = false;

#ifdef CONFIG_ENERGY_MODEL
	pd = em_cpu_get(cl->policy_cpu);
	if (pd && pd->nr_perf_states > 0) {
		u32 min_cost = U32_MAX;
		u32 knee = cl->opp_eff_idx;
		int m;

		for (k = 0; k < cl->nr_opps; k++) {
			unsigned long best_diff = ULONG_MAX;
			int best_m = -1;
			u64 cost = 0;

			for (m = 0; m < pd->nr_perf_states; m++) {
				unsigned long f = pd->table[m].frequency;
				unsigned long diff = f > cl->opps[k] ?
						     (f - cl->opps[k]) :
						     (cl->opps[k] - f);

				if (diff < best_diff) {
					best_diff = diff;
					best_m = m;
				}
			}
			if (best_m >= 0) {
				cost = pd->table[best_m].cost;
				if (cost == 0 &&
				    pd->table[best_m].frequency > 0)
					cost = div64_u64(
						(u64)pd->table[best_m].power *
						max_f,
						pd->table[best_m].frequency);
			}
			cl->opp_cost[k] = cost > U32_MAX ? U32_MAX : (u32)cost;
			if (cl->opp_cost[k] > 0 &&
			    (k > 0 || cl->nr_opps == 1) &&
			    cl->opp_cost[k] < min_cost)
				min_cost = cl->opp_cost[k];
		}

		if (min_cost > 0 && min_cost < U32_MAX) {
			cl->em_ready = true;
			knee = 0;
			/*
			 * Efficiency knee: highest OPP whose energy-per-work
			 * cost stays within 1.45x of the cluster's minimum.
			 */
			for (k = 0; k < cl->nr_opps; k++) {
				if (cl->opp_cost[k] > 0 &&
				    (u64)cl->opp_cost[k] * 100ULL <=
				    (u64)min_cost * 145ULL)
					knee = k;
			}
			if (cl->nr_opps >= 3)
				knee = clamp_t(u32, knee, cl->nr_opps / 3U,
					       cl->nr_opps - 2U);
			cl->opp_eff_idx = knee;
		}
	}
#endif
}

static void kfas_init_thermal_zone_locked(void)
{
	static const char *const tz_names[] = {
		"cpuss-0", "cpu-1-0", "cpu-0-0", "cpu-0-0-usr", "socd",
	};
	int i;

	if (g_kfas.tz_cpu)
		return;

	for (i = 0; i < ARRAY_SIZE(tz_names); i++) {
		struct thermal_zone_device *tz;

		tz = thermal_zone_get_zone_by_name(tz_names[i]);
		if (!IS_ERR(tz)) {
			g_kfas.tz_cpu = tz;
			pr_info("kfas: bound thermal zone '%s'\n", tz_names[i]);
			return;
		}
	}
}

static void kfas_dcvs_ensure_limits_locked(void)
{
	u32 l3_min = 0, l3_max = 0, ddr_min = 0, ddr_max = 0;

	lockdep_assert_held(&g_kfas.ctrl_mutex);
	if (g_kfas.dcvs_limits_ready || !g_kfas.dcvs_ops)
		return;

	if (g_kfas.dcvs_ops->get_limits(&l3_min, &l3_max, &ddr_min, &ddr_max))
		return;

	g_kfas.dcvs_l3_min_khz = l3_min;
	g_kfas.dcvs_l3_max_khz = l3_max;
	g_kfas.dcvs_ddr_min_khz = ddr_min;
	g_kfas.dcvs_ddr_max_khz = ddr_max;
	g_kfas.dcvs_limits_ready = true;
	pr_info("kfas: dcvs limits L3=%u..%u DDR=%u..%u kHz\n",
		l3_min, l3_max, ddr_min, ddr_max);
}

int kfas_freq_ensure_init_locked(void)
{
	int cpu;
	u32 i;

	if (smp_load_acquire(&g_kfas.freq_inited))
		return 0;

	g_kfas.nr_clusters = 0;
	memset(g_kfas.clusters, 0, sizeof(g_kfas.clusters));

	for_each_possible_cpu(cpu) {
		struct cpufreq_policy *policy;
		struct cpufreq_frequency_table *pos;
		struct kfas_cluster *cl;
		bool dup = false;
		u32 nr = 0;

		if (g_kfas.nr_clusters >= KFAS_MAX_CLUSTERS)
			break;

		policy = cpufreq_cpu_get(cpu);
		if (!policy)
			continue;

		for (i = 0; i < g_kfas.nr_clusters; i++) {
			if (g_kfas.clusters[i].policy_cpu == policy->cpu) {
				dup = true;
				break;
			}
		}
		if (dup) {
			cpufreq_cpu_put(policy);
			continue;
		}

		cl = &g_kfas.clusters[g_kfas.nr_clusters];
		cl->policy_cpu = policy->cpu;
		cpumask_copy(&cl->related_cpus, policy->related_cpus);
		cl->cap_orig = arch_scale_cpu_capacity(policy->cpu);

		if (policy->freq_table) {
			cpufreq_for_each_valid_entry(pos, policy->freq_table) {
				if (nr < KFAS_MAX_OPPS)
					cl->opps[nr++] = pos->frequency;
			}
		}
		if (nr == 0) {
			cl->opps[0] = policy->cpuinfo.min_freq;
			cl->opps[1] = policy->cpuinfo.max_freq;
			nr = 2;
		} else {
			u32 w = 0, r;

			sort(cl->opps, nr, sizeof(u32), cmp_u32_asc, NULL);
			for (r = 0; r < nr; r++) {
				if (w == 0 || cl->opps[r] != cl->opps[w - 1])
					cl->opps[w++] = cl->opps[r];
			}
			nr = w;
		}
		cl->nr_opps = nr;
		kfas_cluster_init_em(cl);
		cl->cur_max_khz = FREQ_QOS_MAX_DEFAULT_VALUE;
		cl->cur_min_khz = FREQ_QOS_MIN_DEFAULT_VALUE;
		cl->daily_max_khz = FREQ_QOS_MAX_DEFAULT_VALUE;
		cl->daily_min_khz = FREQ_QOS_MIN_DEFAULT_VALUE;

		cpufreq_cpu_put(policy);
		g_kfas.nr_clusters++;
	}

	if (g_kfas.nr_clusters == 0)
		return -EPROBE_DEFER;

	/* Sort clusters ascending by capacity: [0]=little, [1]=mid/gold, [2]=prime */
	sort(g_kfas.clusters, g_kfas.nr_clusters, sizeof(struct kfas_cluster),
	     cmp_cluster_cap, NULL);

	/* Register FreqQoS requests after sorting so plist pointers stay stable */
	for (i = 0; i < g_kfas.nr_clusters; i++) {
		struct kfas_cluster *cl = &g_kfas.clusters[i];
		struct cpufreq_policy *policy = cpufreq_cpu_get(cl->policy_cpu);
		int r1, r2, d1, d2;

		if (!policy)
			continue;

		r1 = freq_qos_add_request(&policy->constraints, &cl->max_req,
					  FREQ_QOS_MAX,
					  FREQ_QOS_MAX_DEFAULT_VALUE);
		r2 = freq_qos_add_request(&policy->constraints, &cl->min_req,
					  FREQ_QOS_MIN,
					  FREQ_QOS_MIN_DEFAULT_VALUE);
		d1 = freq_qos_add_request(&policy->constraints,
					  &cl->daily_max_req,
					  FREQ_QOS_MAX,
					  FREQ_QOS_MAX_DEFAULT_VALUE);
		d2 = freq_qos_add_request(&policy->constraints,
					  &cl->daily_min_req,
					  FREQ_QOS_MIN,
					  FREQ_QOS_MIN_DEFAULT_VALUE);
		cpufreq_cpu_put(policy);

		if (r1 >= 0 && r2 >= 0) {
			cl->qos_ready = true;
			pr_info("kfas: cluster[%u] policy%u cap=%lu opps=%u (%u..%u kHz) em=%d knee=%u kHz\n",
				i, cl->policy_cpu, cl->cap_orig, cl->nr_opps,
				cl->opps[0], cl->opps[cl->nr_opps - 1],
				cl->em_ready ? 1 : 0,
				cl->opps[cl->opp_eff_idx]);
		} else {
			if (r1 >= 0)
				freq_qos_remove_request(&cl->max_req);
			if (r2 >= 0)
				freq_qos_remove_request(&cl->min_req);
			pr_warn("kfas: cluster[%u] FreqQoS add failed (%d/%d)\n",
				i, r1, r2);
		}

		if (d1 >= 0 && d2 >= 0) {
			cl->daily_qos_ready = true;
		} else {
			if (d1 >= 0)
				freq_qos_remove_request(&cl->daily_max_req);
			if (d2 >= 0)
				freq_qos_remove_request(&cl->daily_min_req);
			pr_warn("kfas: cluster[%u] daily FreqQoS add failed (%d/%d)\n",
				i, d1, d2);
		}
	}

	kfas_init_thermal_zone_locked();
	kfas_dcvs_ensure_limits_locked();
	smp_store_release(&g_kfas.freq_inited, true);
	return 0;
}

static void kfas_cluster_set_limits(struct kfas_cluster *cl,
				    unsigned int min_khz,
				    unsigned int max_khz)
{
	if (!cl->qos_ready)
		return;

	if (max_khz != cl->cur_max_khz) {
		if (freq_qos_update_request(&cl->max_req, (s32)max_khz) >= 0)
			cl->cur_max_khz = max_khz;
	}
	if (min_khz != cl->cur_min_khz) {
		if (freq_qos_update_request(&cl->min_req, (s32)min_khz) >= 0)
			cl->cur_min_khz = min_khz;
	}
}

static void kfas_dcvs_set_locked(u32 l3_khz, u32 ddr_khz)
{
	lockdep_assert_held(&g_kfas.ctrl_mutex);
	if (!g_kfas.dcvs_ops)
		return;

	/* Only deduplicate a successful vote from this provider. */
	if (g_kfas.dcvs_vote_valid && l3_khz == g_kfas.cur_l3_khz &&
	    ddr_khz == g_kfas.cur_ddr_khz)
		return;

	if (!g_kfas.dcvs_ops->set_floor(l3_khz, ddr_khz)) {
		g_kfas.cur_l3_khz = l3_khz;
		g_kfas.cur_ddr_khz = ddr_khz;
		g_kfas.dcvs_vote_valid = true;
	} else {
		/* The slow path may have applied only one of the two votes. */
		g_kfas.dcvs_vote_valid = false;
	}
}

void kfas_freq_release_dcvs_locked(void)
{
	kfas_dcvs_set_locked(0, 0);
}

static void kfas_dcvs_update_locked(const struct kfas_mode_cfg *cfg,
				    bool rescue_or_severe)
{
	u32 budget_us, exec_pct, load_pct;
	bool real_pressure, heavy_pressure;
	u32 l3_pct = 0, ddr_pct = 0;
	u32 l3_khz = 0, ddr_khz = 0;

	if (!READ_ONCE(g_kfas.dcvs_enable) || !g_kfas.session_active ||
	    !g_kfas.rendering_active) {
		kfas_freq_release_dcvs_locked();
		return;
	}

	kfas_dcvs_ensure_limits_locked();
	if (!g_kfas.dcvs_limits_ready)
		return;

	/* Yield bus floors back to native memlat/bwmon under thermal pressure */
	if (cfg->temp_thresh_mc > 0 &&
	    g_kfas.last_cpu_temp_mc > cfg->temp_thresh_mc + 2000) {
		kfas_freq_release_dcvs_locked();
		return;
	}

	/*
	 * Gate L3/DDR floors on genuine CPU/frame pressure rather than
	 * perf_level alone, so light/moderate games leave bus frequency
	 * fully to Qualcomm's native memlat/bwmon hardware monitors.
	 */
	budget_us = (u32)div_u64(1000000ULL,
				 max_t(u32, 15U, g_kfas.locked_fps));
	exec_pct = budget_us > 0 ?
		   min_t(u32, 100U, (g_kfas.ema_exec_us * 100U) / budget_us) :
		   0;
	load_pct = max(exec_pct, g_kfas.max_crit_busy_pct);
	real_pressure = (load_pct >= 55U) || (g_kfas.jank_streak >= 2);
	heavy_pressure = (load_pct >= 68U) ||
			 (g_kfas.jank_streak >= 3 && load_pct >= 40U);

	if (g_kfas.mode == KFAS_MODE_POWERSAVE) {
		if (rescue_or_severe && real_pressure)
			l3_pct = 500;
	} else if (rescue_or_severe) {
		if (real_pressure || g_kfas.mode >= KFAS_MODE_PERFORMANCE)
			l3_pct = g_kfas.mode >= KFAS_MODE_PERFORMANCE ?
				 780 : 680;
		if (real_pressure)
			ddr_pct = g_kfas.mode == KFAS_MODE_FAST ? 650 :
				  (g_kfas.mode == KFAS_MODE_PERFORMANCE ?
				   550 : 500);
	} else {
		if (real_pressure &&
		    (g_kfas.perf_level >= 580 || g_kfas.jank_streak >= 2)) {
			u32 p = clamp_t(u32, g_kfas.perf_level, 580U, 950U);

			l3_pct = 400U + ((p - 580U) * 350U) / 370U;
		}
		if (heavy_pressure &&
		    (g_kfas.perf_level >= 750 || g_kfas.jank_streak >= 2)) {
			u32 p = clamp_t(u32, g_kfas.perf_level, 750U, 1000U);

			ddr_pct = 350U + ((p - 750U) * 200U) / 250U;
		}
	}

	/* Quantize into 5% steps to avoid redundant per-frame RPMh traffic */
	l3_pct = (l3_pct / 50U) * 50U;
	ddr_pct = (ddr_pct / 50U) * 50U;

	if (l3_pct > 0 && g_kfas.dcvs_l3_max_khz > g_kfas.dcvs_l3_min_khz) {
		l3_khz = g_kfas.dcvs_l3_min_khz +
			 (u32)div_u64((u64)(g_kfas.dcvs_l3_max_khz -
					    g_kfas.dcvs_l3_min_khz) * l3_pct,
				      1000U);
	}
	if (ddr_pct > 0 && g_kfas.dcvs_ddr_max_khz > g_kfas.dcvs_ddr_min_khz) {
		ddr_khz = g_kfas.dcvs_ddr_min_khz +
			  (u32)div_u64((u64)(g_kfas.dcvs_ddr_max_khz -
					     g_kfas.dcvs_ddr_min_khz) * ddr_pct,
				       1000U);
	}

	kfas_dcvs_set_locked(l3_khz, ddr_khz);
}

void kfas_freq_release_limits_locked(void)
{
	u32 i;

	for (i = 0; i < g_kfas.nr_clusters; i++) {
		kfas_cluster_set_limits(&g_kfas.clusters[i],
					FREQ_QOS_MIN_DEFAULT_VALUE,
					FREQ_QOS_MAX_DEFAULT_VALUE);
	}
	kfas_freq_release_dcvs_locked();
}

void kfas_freq_reset_session_locked(void)
{
	WRITE_ONCE(g_kfas.rendering_active, false);
	g_kfas.last_frame_ts_ns = 0;
	g_kfas.perf_level = 500;
	g_kfas.surplus_streak = 0;
	g_kfas.jank_streak = 0;
	memset(g_kfas.win5_ns, 0, sizeof(g_kfas.win5_ns));
	g_kfas.win5_idx = 0;
	g_kfas.win5_cnt = 0;
	g_kfas.rescue_armed_seq = 0;
	g_kfas.rescue_active = false;
	g_kfas.pre_frame_rescues = 0;
	g_kfas.mid_frame_rescues = 0;
	atomic_set(&g_kfas.frame_seq, 0);
	g_kfas.down_cooldown = 0;
	g_kfas.max_crit_busy_pct = 0;
	g_kfas.cur_fps_x10 = 0;
	g_kfas.ema_frame_us = 0;
	g_kfas.ema_exec_us = 0;
	g_kfas.ema_delay_us = 0;
	g_kfas.ema_dq_wait_us = 0;
	g_kfas.last_bn = KFAS_BN_OK;
	WRITE_ONCE(g_kfas.render_tid, 0);
	g_kfas.fps_ring_idx = 0;
	g_kfas.fps_ring_cnt = 0;
	g_kfas.fps_eval_cnt = 0;
	g_kfas.fps_down_streak = 0;

	if (g_kfas.nr_cand_fps > 0)
		WRITE_ONCE(g_kfas.locked_fps,
			   g_kfas.cand_fps[g_kfas.nr_cand_fps - 1]);
	else
		WRITE_ONCE(g_kfas.locked_fps, 60);

	kfas_freq_release_limits_locked();
}

static unsigned int kfas_pick_opp(const struct kfas_cluster *cl, u32 pct_1000,
				  unsigned int floor_khz, bool allow_em_skip)
{
	unsigned int min_f, max_f, target_khz;
	u32 idx;

	if (cl->nr_opps == 0)
		return FREQ_QOS_MAX_DEFAULT_VALUE;

	if (pct_1000 >= 1000)
		return cl->opps[cl->nr_opps - 1];

	/*
	 * Capacity-proportional OPP selection with optional ARM Energy-Model
	 * filtering: map pct_1000 linearly onto [min_freq..max_freq] matching
	 * opp_cap[], and optionally skip strictly inefficient sub-knee OPPs.
	 */
	min_f = cl->opps[0];
	max_f = cl->opps[cl->nr_opps - 1];
	target_khz = min_f + (unsigned int)div_u64(
		(u64)(max_f - min_f) * pct_1000, 1000U);
	if (floor_khz > target_khz)
		target_khz = floor_khz;

	for (idx = 0; idx < cl->nr_opps; idx++) {
		if (cl->opps[idx] >= target_khz)
			break;
	}
	if (idx >= cl->nr_opps)
		idx = cl->nr_opps - 1;

	if (allow_em_skip && cl->em_ready) {
		u32 limit = cl->opp_eff_idx < cl->nr_opps ?
			    cl->opp_eff_idx : (cl->nr_opps - 1);

		while (idx < limit &&
		       cl->opp_cost[idx] > 0 &&
		       cl->opp_cost[idx + 1] > 0 &&
		       cl->opp_cost[idx + 1] <= cl->opp_cost[idx])
			idx++;
	}

	return cl->opps[idx];
}

static void kfas_update_target_fps_locked(u64 frame_ns)
{
	u64 sorted[KFAS_FPS_WINDOW];
	u32 n, p35_idx, measured_fps, chosen;
	u32 i;

	g_kfas.fps_ring[g_kfas.fps_ring_idx] = frame_ns;
	g_kfas.fps_ring_idx = (g_kfas.fps_ring_idx + 1) % KFAS_FPS_WINDOW;
	if (g_kfas.fps_ring_cnt < KFAS_FPS_WINDOW)
		g_kfas.fps_ring_cnt++;

	if (g_kfas.nr_cand_fps <= 1) {
		if (g_kfas.nr_cand_fps == 1)
			WRITE_ONCE(g_kfas.locked_fps, g_kfas.cand_fps[0]);
		return;
	}

	g_kfas.fps_eval_cnt++;
	if (g_kfas.fps_ring_cnt < 12 || (g_kfas.fps_eval_cnt & 15) != 0)
		return;

	n = g_kfas.fps_ring_cnt;
	memcpy(sorted, g_kfas.fps_ring, n * sizeof(u64));
	sort(sorted, n, sizeof(u64), cmp_u64_asc, NULL);

	/*
	 * Use the 35th-percentile frame time (faster than median) so transient
	 * lag spikes do not pull the target FPS lock down, while genuine 30/60
	 * FPS cutscenes or in-game caps still settle cleanly.
	 */
	p35_idx = (n * 35) / 100;
	if (sorted[p35_idx] == 0)
		return;

	measured_fps = (u32)div64_u64(NSEC_PER_SEC + sorted[p35_idx] / 2,
				      sorted[p35_idx]);
	chosen = g_kfas.cand_fps[g_kfas.nr_cand_fps - 1];
	for (i = 0; i < g_kfas.nr_cand_fps; i++) {
		if (g_kfas.cand_fps[i] + 3 >= measured_fps) {
			chosen = g_kfas.cand_fps[i];
			break;
		}
	}

	if (chosen > g_kfas.locked_fps) {
		/* Step up immediately (e.g. exiting 30fps cutscene) */
		WRITE_ONCE(g_kfas.locked_fps, chosen);
		g_kfas.fps_down_streak = 0;
		g_kfas.win5_idx = 0;
		g_kfas.win5_cnt = 0;
	} else if (chosen < g_kfas.locked_fps) {
		/* Require 3 consecutive slow windows before stepping down */
		g_kfas.fps_down_streak++;
		if (g_kfas.fps_down_streak >= 3) {
			WRITE_ONCE(g_kfas.locked_fps, chosen);
			g_kfas.fps_down_streak = 0;
			g_kfas.win5_idx = 0;
			g_kfas.win5_cnt = 0;
		}
	} else {
		g_kfas.fps_down_streak = 0;
	}
}

static u32 kfas_sample_temp_mc_locked(u64 now_ns)
{
	static u64 last_ts;
	int temp = 0;

	if (!g_kfas.tz_cpu)
		return 0;

	if (now_ns > last_ts && (now_ns - last_ts) < 250ULL * NSEC_PER_MSEC)
		return g_kfas.last_cpu_temp_mc;

	last_ts = now_ns;
	if (thermal_zone_get_temp(g_kfas.tz_cpu, &temp) == 0 && temp > 0)
		g_kfas.last_cpu_temp_mc = (u32)temp;

	return g_kfas.last_cpu_temp_mc;
}

static void kfas_apply_perf_level_locked(const struct kfas_mode_cfg *cfg,
					 bool severe_spike)
{
	u32 perf = g_kfas.perf_level;
	u32 i;

	for (i = 0; i < g_kfas.nr_clusters; i++) {
		struct kfas_cluster *cl = &g_kfas.clusters[i];
		unsigned int max_khz;
		unsigned int min_khz = FREQ_QOS_MIN_DEFAULT_VALUE;
		u32 scaled;

		if (g_kfas.nr_clusters == 1) {
			scaled = 220 + (perf * 780) / 1000;
			max_khz = kfas_pick_opp(cl, scaled, 0, true);
		} else if (i == 0) {
			/*
			 * Little cluster (A510): anchor routine ceiling on the
			 * chip's EM efficiency knee (now exact over [min..max])
			 * so light frames track cleanly down to little_floor_khz.
			 */
			u32 knee_cap = (cl->em_ready &&
					cl->opp_eff_idx < cl->nr_opps) ?
				       cl->opp_cap[cl->opp_eff_idx] : 540U;
			u32 little_cap;

			if (g_kfas.mode == KFAS_MODE_POWERSAVE)
				little_cap = knee_cap > 100U ?
					     (knee_cap - 100U) : 360U;
			else if (g_kfas.mode == KFAS_MODE_BALANCE)
				little_cap = knee_cap;
			else if (g_kfas.mode == KFAS_MODE_PERFORMANCE)
				little_cap = knee_cap + 80U;
			else
				little_cap = knee_cap + 160U;
			little_cap = clamp_t(u32, little_cap, 350U, 860U);

			scaled = 200 + (perf * (little_cap - 200)) / 1000;
			if (severe_spike)
				scaled = min_t(u32, little_cap + 120,
					       scaled + 100);
			max_khz = kfas_pick_opp(cl, scaled,
						cfg->little_floor_khz, false);
		} else if (i == g_kfas.nr_clusters - 1 &&
			   g_kfas.nr_clusters >= 3) {
			/*
			 * Prime cluster (X3): keep capped low without EM upskip
			 * when unused by critical threads; when active, ramp
			 * smoothly across the EM knee (~1.59 GHz) up to peak.
			 */
			u32 knee_cap = (cl->em_ready &&
					cl->opp_eff_idx < cl->nr_opps) ?
				       clamp_t(u32,
					       cl->opp_cap[cl->opp_eff_idx],
					       350U, 700U) : 450U;
			bool prime_open = cfg->prime_enable &&
					  (g_kfas.prime_in_use ||
					   g_kfas.mode >= KFAS_MODE_PERFORMANCE ||
					   severe_spike);

			if (!prime_open) {
				scaled = 100 + (perf * 280) / 1000;
			} else if (severe_spike) {
				scaled = min_t(u32, 1000, perf + 140);
			} else if (perf < 550) {
				scaled = 140 + (perf * (knee_cap - 140)) / 550;
			} else {
				scaled = knee_cap +
					 ((perf - 550) * (1000 - knee_cap)) / 450;
			}
			max_khz = kfas_pick_opp(cl, scaled, 0, prime_open);
			if (g_kfas.jank_streak >= 3 && cfg->prime_enable &&
			    g_kfas.prime_in_use)
				min_khz = kfas_pick_opp(cl,
							min_t(u32, 600, scaled),
							0, false);
		} else {
			/* Mid/Gold cluster (A715+A710 primary FEAS workhorse) */
			scaled = 160 + (perf * 840) / 1000;
			if (severe_spike)
				scaled = min_t(u32, 1000, scaled + 100);
			max_khz = kfas_pick_opp(cl, scaled, 0, true);
			if (g_kfas.jank_streak >= 3)
				min_khz = kfas_pick_opp(cl,
							min_t(u32, 600,
							      scaled / 2 + 160),
							0, false);
		}

		if (min_khz > max_khz && max_khz != FREQ_QOS_MAX_DEFAULT_VALUE)
			min_khz = max_khz;

		kfas_cluster_set_limits(cl, min_khz, max_khz);
	}
}

static void kfas_freq_lift_ceilings_locked(const struct kfas_mode_cfg *cfg)
{
	u32 i;

	/*
	 * Immediately lift CPU max_khz ceilings WITHOUT forcing min_khz up
	 * or permanently mutating perf_level. If the game is CPU-stalled,
	 * WALT bursts immediately; if idle, clocks stay low with zero ratchet.
	 */
	for (i = 0; i < g_kfas.nr_clusters; i++) {
		struct kfas_cluster *cl = &g_kfas.clusters[i];
		unsigned int max_khz = FREQ_QOS_MAX_DEFAULT_VALUE;

		if (g_kfas.nr_clusters > 1 && i == 0) {
			u32 little_cap = (g_kfas.mode == KFAS_MODE_POWERSAVE) ? 550 :
					 (g_kfas.mode == KFAS_MODE_BALANCE) ? 680 :
					 (g_kfas.mode == KFAS_MODE_PERFORMANCE) ? 780 : 880;

			max_khz = kfas_pick_opp(cl, little_cap,
						cfg->little_floor_khz, false);
		} else if (i == g_kfas.nr_clusters - 1 &&
			   g_kfas.nr_clusters >= 3 && !cfg->prime_enable) {
			max_khz = kfas_pick_opp(cl, 450, 0, false);
		}

		kfas_cluster_set_limits(cl, cl->cur_min_khz, max_khz);
	}
}

/*
 * Caller must hold rcu_read_lock(). Only inspect managed Tier 0/1 threads
 * once frame pressure is already visible; the common idle path skips the
 * task scan entirely.
 */
static bool kfas_crit_thread_running_rcu(void)
{
	struct task_struct *t;
	u32 i;

	if (g_kfas.max_crit_busy_pct < 65U && g_kfas.jank_streak < 1)
		return false;

	for (i = 0; i < g_kfas.nr_managed; i++) {
		const struct kfas_managed_tid *m = &g_kfas.managed[i];

		if (m->tier > 1 || !m->pid_ref)
			continue;
		t = pid_task(m->pid_ref, PIDTYPE_PID);
		if (t && pid_alive(t) && READ_ONCE(t->__state) == TASK_RUNNING)
			return true;
	}
	return false;
}

void kfas_freq_on_pre_rescue_locked(void)
{
	const struct kfas_mode_cfg *cfg = &g_kfas.mode_cfg[g_kfas.mode];
	unsigned long flags;
	u64 start_exec_ns, cur_exec_ns = 0, exec_so_far, budget_ns;
	u64 pre_deadline_ns, now_ns;
	pid_t start_tid;
	u32 start_seq;
	bool alive = false, running = false;
	bool crit_running = false;
	struct task_struct *t;

	if (!g_kfas.freq_inited || !g_kfas.session_active ||
	    !g_kfas.rendering_active || g_kfas.rescue_active)
		return;

	raw_spin_lock_irqsave(&g_kfas.dq_lock, flags);
	start_tid = g_kfas.dq_start_tid;
	start_exec_ns = g_kfas.dq_start_exec_ns;
	start_seq = g_kfas.dq_start_seq;
	pre_deadline_ns = g_kfas.dq_pre_deadline_ns;
	raw_spin_unlock_irqrestore(&g_kfas.dq_lock, flags);

	if (start_tid <= 0 || start_tid != g_kfas.render_tid ||
	    start_seq != (u32)atomic_read(&g_kfas.frame_seq))
		return;

	/*
	 * A queued pre-rescue work can outlive its dequeue and run after the
	 * next frame started. Trust it only once the deadline recorded for the
	 * current dequeue has actually passed; this keeps an old work item
	 * from boosting the next frame too early.
	 */
	now_ns = ktime_get_mono_fast_ns();
	if (!pre_deadline_ns || now_ns < pre_deadline_ns)
		return;

	/* Respect soft thermal guardrail with hysteresis */
	if (cfg->temp_thresh_mc > 0 &&
	    g_kfas.last_cpu_temp_mc > cfg->temp_thresh_mc + 3000)
		return;

	/*
	 * Verify the render thread is genuinely burning CPU before lifting
	 * ceilings pre-deadline so idle/menu waits never trigger false boosts.
	 */
	rcu_read_lock();
	t = pid_task(find_pid_ns(start_tid, &init_pid_ns), PIDTYPE_PID);
	if (t && pid_alive(t) && READ_ONCE(t->__state) != TASK_DEAD) {
		cur_exec_ns = READ_ONCE(t->se.sum_exec_runtime);
		running = (READ_ONCE(t->__state) == TASK_RUNNING);
		alive = true;
	}
	crit_running = kfas_crit_thread_running_rcu();
	rcu_read_unlock();

	if (!alive)
		return;

	budget_ns = div_u64(NSEC_PER_SEC, max_t(u32, 15U, g_kfas.locked_fps));
	exec_so_far = cur_exec_ns >= start_exec_ns ?
		      (cur_exec_ns - start_exec_ns) : 0;

	/*
	 * Cumulative exec time alone is not evidence of a stalled frame: a
	 * render thread that already went to sleep waiting for GPU/queue can
	 * still show a normal amount of prior CPU work. Require the render
	 * thread to be runnable (or a critical worker to be runnable) before
	 * spending the rescue boost.
	 */
	if (!((running &&
	       exec_so_far >= div_u64(budget_ns * 15U, 100U)) ||
	      crit_running))
		return;

	g_kfas.rescue_active = true;
	g_kfas.pre_frame_rescues++;
	kfas_freq_lift_ceilings_locked(cfg);
	kfas_dcvs_update_locked(cfg, true);
}

/*
 * Verify whether the render thread is burning CPU in this frame or any
 * managed Tier 0/1 critical thread is currently runnable. Prevents idle
 * VSync phase skips (e.g. 16ms beats at 120Hz) from firing false rescues.
 */
static bool kfas_frame_cpu_busy_locked(u64 budget_ns, bool *out_render_heavy)
{
	unsigned long flags;
	u64 start_exec_ns, cur_exec_ns = 0, exec_so_far = 0;
	pid_t start_tid;
	u32 start_seq, cur_seq;
	bool render_heavy = false;
	bool crit_running = false;
	struct task_struct *t;

	cur_seq = (u32)atomic_read(&g_kfas.frame_seq);
	raw_spin_lock_irqsave(&g_kfas.dq_lock, flags);
	start_tid = g_kfas.dq_start_tid;
	start_exec_ns = g_kfas.dq_start_exec_ns;
	start_seq = g_kfas.dq_start_seq;
	raw_spin_unlock_irqrestore(&g_kfas.dq_lock, flags);

	rcu_read_lock();
	if (start_tid > 0 && start_tid == g_kfas.render_tid &&
	    start_seq == cur_seq) {
		t = pid_task(find_pid_ns(start_tid, &init_pid_ns), PIDTYPE_PID);
		if (t && pid_alive(t) && READ_ONCE(t->__state) != TASK_DEAD) {
			cur_exec_ns = READ_ONCE(t->se.sum_exec_runtime);
			if (cur_exec_ns >= start_exec_ns)
				exec_so_far = cur_exec_ns - start_exec_ns;
			if (READ_ONCE(t->__state) == TASK_RUNNING)
				crit_running = true;
			if (exec_so_far >= div_u64(budget_ns * 35U, 100U) ||
			    (crit_running &&
			     exec_so_far >= div_u64(budget_ns * 20U, 100U)))
				render_heavy = true;
		}
	} else if (g_kfas.render_tid > 0) {
		t = pid_task(find_pid_ns(g_kfas.render_tid, &init_pid_ns),
			     PIDTYPE_PID);
		if (t && pid_alive(t) &&
		    READ_ONCE(t->__state) == TASK_RUNNING)
			crit_running = true;
	}

	if (!crit_running)
		crit_running = kfas_crit_thread_running_rcu();
	rcu_read_unlock();

	if (out_render_heavy)
		*out_render_heavy = render_heavy;

	return render_heavy ||
	       (crit_running &&
		(g_kfas.max_crit_busy_pct >= 65U || g_kfas.jank_streak >= 1));
}

void kfas_freq_on_mid_rescue_locked(void)
{
	const struct kfas_mode_cfg *cfg = &g_kfas.mode_cfg[g_kfas.mode];
	u64 budget_ns;
	bool render_heavy = false;

	if (!g_kfas.freq_inited || !g_kfas.session_active ||
	    !g_kfas.rendering_active)
		return;

	/* Respect soft thermal guardrail with a narrow hysteresis band */
	if (cfg->temp_thresh_mc > 0 &&
	    g_kfas.last_cpu_temp_mc > cfg->temp_thresh_mc + 3000)
		return;

	budget_ns = div_u64(NSEC_PER_SEC, max_t(u32, 15U, g_kfas.locked_fps));
	if (!kfas_frame_cpu_busy_locked(budget_ns, &render_heavy))
		return;

	g_kfas.rescue_active = true;
	g_kfas.mid_frame_rescues++;
	kfas_freq_lift_ceilings_locked(cfg);
	if (render_heavy || g_kfas.max_crit_busy_pct >= 55U ||
	    g_kfas.jank_streak >= 1)
		kfas_dcvs_update_locked(cfg, true);
}

void kfas_freq_arm_rescue_locked(void)
{
	u64 budget_ns, margin_ns, deadline_ns, now_ns, elapsed_ns, rem_ns;

	if (!g_kfas.session_active || !g_kfas.rendering_active ||
	    g_kfas.last_frame_ts_ns == 0)
		return;

	budget_ns = div_u64(NSEC_PER_SEC, max_t(u32, 15, g_kfas.locked_fps));
	/*
	 * Target-FPS-adaptive intra-frame stall deadline:
	 *  - At high refresh rates (>= 90 FPS, budget <= 12ms), place the
	 *    deadline safely past a single normal VSync beat slip (2*budget +
	 *    1.5ms: ~15.4ms@144, ~18.2ms@120, ~23.7ms@90) so routine 1-beat
	 *    triple-buffer skips never rip open FEAS ceilings, while genuine
	 *    multi-beat stalls still rescue before missing a third scanout.
	 *  - At <= 60 FPS, keep 1.5x budget (~25ms@60, ~45ms@30).
	 */
	if (budget_ns <= 12000000ULL) {
		deadline_ns = budget_ns * 2U + 1500000ULL;
	} else {
		margin_ns = clamp_t(u64, budget_ns / 2, 5000000ULL, 12000000ULL);
		deadline_ns = budget_ns + margin_ns;
	}

	now_ns = ktime_get_mono_fast_ns();
	elapsed_ns = now_ns > g_kfas.last_frame_ts_ns ?
		     (now_ns - g_kfas.last_frame_ts_ns) : 0;

	g_kfas.rescue_armed_seq = (u32)atomic_read(&g_kfas.frame_seq);
	g_kfas.rescue_active = false;

	if (elapsed_ns >= deadline_ns) {
		hrtimer_cancel(&g_kfas.rescue_timer);
		kfas_freq_on_mid_rescue_locked();
		return;
	}

	rem_ns = deadline_ns - elapsed_ns;
	hrtimer_start(&g_kfas.rescue_timer, ns_to_ktime(rem_ns),
		      HRTIMER_MODE_REL);
}

void kfas_freq_on_frame_locked(const struct kfas_frame_sample *s)
{
	const struct kfas_mode_cfg *cfg = &g_kfas.mode_cfg[g_kfas.mode];
	struct kfas_gpu_snap gpu;
	u64 budget_ns, tol_ns, tol_min_ns, jank_ns, ema_jank_ns;
	u64 win5_budget_ns, win5_limit_ns, win5_sum_ns = 0;
	u64 exec_ceil_ns, exec_hold_ns, ema_exec_ns;
	u32 frame_us, exec_us, delay_us, dq_us, prev_ema_frame_us;
	u32 fps_x10, temp_mc, margin, tol_pct, ema_tol_pct, ema_jank_us;
	u32 win5_tol_pct, newest_slot;
	u32 exec_ceil_pct, exec_hold_pct, crit_busy;
	enum kfas_bottleneck bn = KFAS_BN_OK;
	bool severe = false, boosted = false;
	bool single_missed, win5_missed = false, frame_missed;
	bool exec_high, exec_hold;

	if (!g_kfas.freq_inited && kfas_freq_ensure_init_locked() != 0)
		return;

	WRITE_ONCE(g_kfas.rendering_active, true);
	g_kfas.rescue_active = false;
	g_kfas.last_frame_ts_ns = s->ts_ns;
	WRITE_ONCE(g_kfas.render_tid, s->tid);

	kfas_update_target_fps_locked(s->frame_ns);

	frame_us = (u32)div_u64(s->frame_ns, 1000U);
	exec_us = (u32)div_u64(s->exec_ns, 1000U);
	delay_us = (u32)div_u64(s->delay_ns, 1000U);
	dq_us = (u32)div_u64(s->dq_wait_ns, 1000U);
	prev_ema_frame_us = g_kfas.ema_frame_us;

	if (g_kfas.ema_frame_us == 0) {
		g_kfas.ema_frame_us = frame_us;
		g_kfas.ema_exec_us = exec_us;
		g_kfas.ema_delay_us = delay_us;
		g_kfas.ema_dq_wait_us = dq_us;
		prev_ema_frame_us = frame_us;
	} else {
		g_kfas.ema_frame_us = (g_kfas.ema_frame_us * 7 + frame_us) / 8;
		g_kfas.ema_exec_us = (g_kfas.ema_exec_us * 7 + exec_us) / 8;
		g_kfas.ema_delay_us = (g_kfas.ema_delay_us * 3 + delay_us) / 4;
		g_kfas.ema_dq_wait_us = (g_kfas.ema_dq_wait_us * 7 + dq_us) / 8;
	}

	if (g_kfas.ema_frame_us > 0) {
		fps_x10 = (u32)div64_u64(10000000ULL, g_kfas.ema_frame_us);
		g_kfas.cur_fps_x10 = fps_x10;
	}

	budget_ns = div_u64(NSEC_PER_SEC, max_t(u32, 15, g_kfas.locked_fps));
	margin = min_t(u32, 30U, cfg->margin_pct);

	/*
	 * VSync-aware single-frame + 5-frame sliding window classification:
	 *
	 * On triple-buffered VSync pipelines, Surface::queueBuffer intervals
	 * naturally oscillate +/-10-14% around budget_ns (e.g. 7.5ms / 9.1ms
	 * pairs at locked 120 FPS) without missing scanout:
	 *  - single_missed: frame_ns > budget_ns + mode-scaled phase tolerance
	 *  - win5_missed:   5-frame cumulative deficit catches sustained subtle
	 *                   FPS sag (even when alternating VSync jitter stays
	 *                   under single_missed) without false-triggering on
	 *                   symmetric VSync oscillation (concept adapted from
	 *                   open-source MiCode perfmgr FRAME_UNIT + load_reset)
	 *  - exec_ceil/hold: combines render-thread exec_ns AND heaviest
	 *                   critical thread (e.g. UnityMain) live busy%
	 */
	tol_pct = margin >= 14 ? 10 : (margin >= 10 ? 12 : (margin >= 6 ? 14 : 16));
	tol_min_ns = margin >= 14 ? 850000ULL :
		     (margin >= 10 ? 1000000ULL :
		      (margin >= 6 ? 1150000ULL : 1300000ULL));
	tol_ns = max_t(u64, div_u64(budget_ns * tol_pct, 100U), tol_min_ns);
	jank_ns = budget_ns + tol_ns;

	ema_tol_pct = margin >= 12 ? 2 : 3;
	ema_jank_ns = div_u64(budget_ns * (100U + ema_tol_pct), 100U);
	ema_jank_us = (u32)div_u64(ema_jank_ns, 1000U);

	newest_slot = g_kfas.win5_idx;
	g_kfas.win5_ns[newest_slot] = s->frame_ns;
	g_kfas.win5_idx = (newest_slot + 1) % KFAS_WIN5_SIZE;
	if (g_kfas.win5_cnt < KFAS_WIN5_SIZE)
		g_kfas.win5_cnt++;

	win5_tol_pct = margin >= 14 ? 4 :
		       (margin >= 10 ? 5 :
			(margin >= 6 ? 6 : 8));
	win5_budget_ns = budget_ns * KFAS_WIN5_SIZE;
	win5_limit_ns = div_u64(win5_budget_ns * (100U + win5_tol_pct), 100U);

	single_missed = (s->frame_ns > jank_ns);
	if (!single_missed && g_kfas.win5_cnt == KFAS_WIN5_SIZE) {
		u32 wi;

		for (wi = 0; wi < KFAS_WIN5_SIZE; wi++)
			win5_sum_ns += g_kfas.win5_ns[wi];
		win5_missed = (win5_sum_ns > win5_limit_ns) &&
			      (s->frame_ns > budget_ns);
	}

	exec_ceil_pct = clamp_t(u32, 84U - margin, 54U, 82U);
	exec_hold_pct = exec_ceil_pct - 10U;
	exec_ceil_ns = div_u64(budget_ns * exec_ceil_pct, 100U);
	exec_hold_ns = div_u64(budget_ns * exec_hold_pct, 100U);
	ema_exec_ns = (u64)g_kfas.ema_exec_us * 1000ULL;
	crit_busy = g_kfas.max_crit_busy_pct;

	frame_missed = single_missed || win5_missed;
	exec_high = (ema_exec_ns > exec_ceil_ns) ||
		    (crit_busy > exec_ceil_pct);
	exec_hold = (ema_exec_ns >= exec_hold_ns) ||
		    (crit_busy >= exec_hold_pct);

	kfas_gpu_get_snapshot(&gpu);

	/*
	 * Classify the dominant cause of frame-time pressure:
	 *  1. SCHED: render thread spent >10% of frame budget waiting in runqueue.
	 *  2. GPU:   frame slipped while GPU is saturated & CPU exec is light.
	 *  3. CPU:   frame slipped on CPU or render exec exceeded headroom cap.
	 *  4. OK:    frame finished cleanly inside target FPS & CPU headroom.
	 */
	if (s->delay_ns > div_u64(budget_ns, 10U) &&
	    (frame_missed || exec_high)) {
		bn = KFAS_BN_SCHED;
	} else if (frame_missed) {
		bool gpu_saturated = gpu.valid && gpu.busy_pct >= 88;
		bool cpu_light = s->exec_ns < div_u64(budget_ns * 45, 100U);
		bool wait_heavy = s->dq_wait_ns > div_u64(budget_ns * 30, 100U);

		if (gpu_saturated && cpu_light &&
		    (wait_heavy || (gpu.max_freq_mhz > 0 &&
				    gpu.freq_mhz * 100 >= gpu.max_freq_mhz * 85)))
			bn = KFAS_BN_GPU;
		else
			bn = KFAS_BN_CPU;
	} else if (exec_high) {
		bn = KFAS_BN_CPU;
	} else {
		bn = KFAS_BN_OK;
	}

	g_kfas.last_bn = bn;

	switch (bn) {
	case KFAS_BN_SCHED: {
		u32 bump = 24;

		g_kfas.surplus_streak = 0;
		g_kfas.down_cooldown = cfg->down_hold_frames * 2;
		g_kfas.jank_streak = min_t(u32, 10, g_kfas.jank_streak + 1);
		g_kfas.perf_level = min_t(u32, 1000, g_kfas.perf_level + bump);
		boosted = true;
		if (g_kfas.placement_enable)
			kfas_place_boost_urgent_locked();
		break;
	}
	case KFAS_BN_GPU: {
		/* Avoid futile CPU frequency spikes when GPU is the real wall */
		g_kfas.surplus_streak = 0;
		g_kfas.down_cooldown = cfg->down_hold_frames * 2;
		if (g_kfas.jank_streak > 0)
			g_kfas.jank_streak--;
		if (s->exec_ns > div_u64(budget_ns * 55, 100U))
			g_kfas.perf_level = min_t(u32, 1000,
						  g_kfas.perf_level + 12);
		break;
	}
	case KFAS_BN_CPU: {
		u32 delta = 0;

		if (frame_missed) {
			u64 cur_over_ns = s->frame_ns > budget_ns ?
					  (s->frame_ns - budget_ns) : 0;
			u64 avg_over_ns = (win5_missed &&
					   win5_sum_ns > win5_budget_ns) ?
					  div_u64(win5_sum_ns - win5_budget_ns,
						  KFAS_WIN5_SIZE) : 0;
			u64 over_ns = max(cur_over_ns, avg_over_ns);
			u32 over_pm = (u32)min_t(u64, 1500ULL,
						 div64_u64(over_ns * 1000ULL,
							   budget_ns));
			/*
			 * Multiplicative capacity estimation: scale required
			 * headroom directly by (measured_frame / target_frame)
			 * from current operating perf_level for 1-frame jump.
			 */
			u64 target_ns = div_u64(budget_ns *
						(100U - margin / 2U), 100U);
			u64 meas_ns = win5_missed ?
				      max(s->frame_ns,
					  div_u64(win5_sum_ns, KFAS_WIN5_SIZE)) :
				      s->frame_ns;
			u32 ratio_pm = (u32)clamp_t(u64,
						    div64_u64(meas_ns * 1000ULL,
							      max_t(u64, 1ULL,
								    target_ns)),
						    1000ULL, 2000ULL);
			u32 eff_base = max_t(u32, 220U, g_kfas.perf_level);
			u32 est_delta = (((eff_base * (ratio_pm - 1000U)) /
					  1000U) * cfg->up_gain) / 100U;
			u32 wi, prev_misses = 0;
			bool cpu_not_saturated =
				(s->exec_ns < div_u64(budget_ns * 68U, 100U)) &&
				(ema_exec_ns < div_u64(budget_ns * 65U, 100U)) &&
				(crit_busy < exec_ceil_pct);
			bool isolated_vsync_beat;
			bool isolated_tick;

			for (wi = 0; wi < g_kfas.win5_cnt; wi++) {
				if (wi != newest_slot &&
				    g_kfas.win5_ns[wi] > jank_ns)
					prev_misses++;
			}

			isolated_vsync_beat =
				(!win5_missed &&
				 g_kfas.jank_streak == 0 &&
				 prev_misses == 0 &&
				 cpu_not_saturated &&
				 s->frame_ns <= div_u64(budget_ns * 215U, 100U));
			isolated_tick =
				(!win5_missed &&
				 g_kfas.jank_streak == 0 &&
				 prev_misses == 0 &&
				 prev_ema_frame_us <= ema_jank_us &&
				 s->frame_ns <= div_u64(budget_ns * 215U, 100U));

			g_kfas.jank_streak = min_t(u32, 10,
						   g_kfas.jank_streak + 1);

			if (isolated_vsync_beat) {
				/*
				 * Isolated 1-beat VSync phase skip (e.g. single
				 * 16ms frame at 120Hz) while 5-frame window is
				 * on target and CPU is below exec_ceil_pct:
				 * hold perf_level steady without wiping descent
				 * progress or locking long cooldown. Any back-
				 * to-back miss sees jank_streak >= 1 and
				 * escalates immediately.
				 */
				g_kfas.surplus_streak =
					(g_kfas.surplus_streak * 3U) / 4U;
				g_kfas.down_cooldown = max_t(u32,
							     g_kfas.down_cooldown,
							     2U);
				delta = 0;
			} else if (s->frame_ns > div_u64(budget_ns * 215U, 100U) ||
				   g_kfas.jank_streak >= 3 ||
				   (!isolated_tick && !cpu_not_saturated &&
				    s->frame_ns > div_u64(budget_ns * 125U, 100U))) {
				severe = true;
				g_kfas.surplus_streak = 0;
				g_kfas.down_cooldown = cfg->down_hold_frames * 2;
				delta = clamp_t(u32,
						max(est_delta,
						    (over_pm * cfg->up_gain) / 110U),
						55, 220);
			} else if (isolated_tick) {
				g_kfas.surplus_streak = 0;
				g_kfas.down_cooldown = max_t(u32, 4U,
							     cfg->down_hold_frames / 2);
				delta = clamp_t(u32,
						(over_pm * cfg->up_gain) / 240U,
						12, 36);
			} else {
				/*
				 * Consecutive 2-frame slip or 5-frame window
				 * sag: step up proportionally with moderate
				 * cooldown so FEAS ceiling tracks smoothly and
				 * descends promptly once clean frames resume.
				 */
				g_kfas.surplus_streak = 0;
				g_kfas.down_cooldown = cfg->down_hold_frames;
				delta = clamp_t(u32,
						max(est_delta,
						    (over_pm * cfg->up_gain) / 160U),
						16, 85);
			}
		} else {
			/* Proactive headroom boost before an actual drop */
			u32 over_pm = 0;

			g_kfas.surplus_streak = 0;
			if (ema_exec_ns > exec_ceil_ns)
				over_pm = (u32)min_t(u64, 1000ULL,
						     div64_u64((ema_exec_ns - exec_ceil_ns) * 1000ULL,
							       budget_ns));
			if (crit_busy > exec_ceil_pct)
				over_pm = max_t(u32, over_pm,
						min_t(u32, 1000U,
						      (crit_busy - exec_ceil_pct) * 10U));

			g_kfas.down_cooldown = cfg->down_hold_frames;
			delta = clamp_t(u32, (over_pm * cfg->up_gain) / 200,
					8, 36);
		}
		if (delta > 0) {
			g_kfas.perf_level = min_t(u32, 1000,
						  g_kfas.perf_level + delta);
			boosted = true;
		}
		break;
	}
	case KFAS_BN_OK:
	default: {
		g_kfas.jank_streak = 0;
		if (exec_hold) {
			/* Inside CPU headroom deadband: hold frequency steady */
			g_kfas.surplus_streak = 0;
			break;
		}
		if (g_kfas.down_cooldown > 0) {
			g_kfas.down_cooldown--;
			break;
		}
		g_kfas.surplus_streak++;
		if (g_kfas.surplus_streak >= cfg->down_hold_frames) {
			u32 exec_pct = (u32)min_t(u64, 100ULL,
						  div64_u64(ema_exec_ns * 100ULL,
							    budget_ns));
			u32 load_pct = max(exec_pct, crit_busy);
			u32 head_pm = exec_ceil_pct > load_pct ?
				      (exec_ceil_pct - load_pct) * 10U : 0;
			u32 step = clamp_t(u32,
					   (head_pm * cfg->down_gain) / 300,
					   6, 22);
			u32 keep_streak;

			/*
			 * Level-adaptive FEAS ceiling descent: shed post-spike
			 * high-voltage headroom briskly when perf_level >= 650
			 * (~0.6s back to working band), and probe gently inside
			 * the steady-state band until load sits in exec_hold.
			 */
			if (g_kfas.perf_level >= 650) {
				step = clamp_t(u32, (step * 2U), 18U, 45U);
				keep_streak = (cfg->down_hold_frames * 3U) / 4U;
			} else if (g_kfas.perf_level < 350) {
				step = max_t(u32, 4U, (step * 3U) / 4U);
				keep_streak = cfg->down_hold_frames / 3U;
			} else {
				keep_streak = cfg->down_hold_frames / 2U;
			}

			if (g_kfas.perf_level > step)
				g_kfas.perf_level -= step;
			else
				g_kfas.perf_level = 0;

			g_kfas.surplus_streak = keep_streak;
		}
		break;
	}
	}

	/*
	 * Anti-windup load_reset after acting on a frame miss:
	 *  - win5_missed: reset the 5-frame integrator to budget_ns so stale
	 *    pre-boost frames cannot immediately re-trigger on the next frame.
	 *  - single_missed: replace the slot only when perf_level actually
	 *    stepped up; keep ignored isolated VSync beats in win5_ns so a
	 *    repeated alternating miss (e.g. 8ms/16ms/8ms/16ms) is caught.
	 */
	if (win5_missed || (single_missed && boosted)) {
		u32 wi;

		for (wi = 0; wi < KFAS_WIN5_SIZE; wi++)
			g_kfas.win5_ns[wi] = budget_ns;
	}

	/* Optional soft thermal guardrail */
	temp_mc = kfas_sample_temp_mc_locked(s->ts_ns);
	if (cfg->temp_thresh_mc > 0 && temp_mc > cfg->temp_thresh_mc) {
		u32 excess_c = (temp_mc - cfg->temp_thresh_mc) / 1000;
		u32 cap_perf = excess_c >= 10 ? 300 : (920 - excess_c * 60);

		if (g_kfas.perf_level > cap_perf)
			g_kfas.perf_level = cap_perf;
	}

	kfas_apply_perf_level_locked(cfg, severe);
	kfas_dcvs_update_locked(cfg, severe);
}
