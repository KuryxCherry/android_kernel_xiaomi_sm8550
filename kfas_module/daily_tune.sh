#!/system/bin/sh
# Unified SM8550 Daily Userland Scheduling & Zero-Mount PowerHAL Engine for KFAS Controller v2.0.0.
# Strictly leaves zero persistent bind mounts in PID 1 or zygote_next mount namespaces.

MODDIR="${0%/*}"
USER_DIR="/sdcard/Android/kfas"
TUNING_CONF="$USER_DIR/tuning.conf"
STATE_FILE="/dev/.kfas_daily_profile"
GAME_LOCK_FILE="/dev/.kfas_in_game"
DST_HINT="/vendor/etc/powerhint.json"

w() {
    [ -w "$1" ] && printf '%s\n' "$2" > "$1" 2>/dev/null || true
}

count_mount_leaks() {
    # Count distinct processes seeing any bind-mount on powerhint.json
    grep -l 'powerhint\.json' /proc/[0-9]*/mountinfo 2>/dev/null | wc -l | tr -dc '0-9'
}

read_saved_profile() {
    prof=""
    if [ -r "$STATE_FILE" ]; then
        prof=$(cat "$STATE_FILE" 2>/dev/null)
    fi
    if [ -z "$prof" ] && [ -r "$TUNING_CONF" ]; then
        prof=$(awk '$1 == "daily_profile" { print $2; exit }' "$TUNING_CONF" 2>/dev/null)
    fi
    case "$prof" in
        stock|powersave|balance|performance) printf '%s\n' "$prof" ;;
        *) printf 'balance\n' ;;
    esac
}

restart_powerhal() {
    stop vendor.power-hal-aidl 2>/dev/null || true
    i=0
    while [ "$i" -lt 20 ]; do
        [ "$(getprop init.svc.vendor.power-hal-aidl)" = "stopped" ] && break
        sleep 0.1
        i=$((i + 1))
    done
    start vendor.power-hal-aidl 2>/dev/null || true
    i=0
    while [ "$i" -lt 40 ]; do
        if [ "$(getprop init.svc.vendor.power-hal-aidl)" = "running" ]; then
            dump_out=$(dumpsys android.hardware.power.IPower/default 2>/dev/null)
            case "$dump_out" in
                *"HintManager Running: true"*)
                    return 0
                    ;;
            esac
        fi
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}

apply_powerhint_clean() {
    prof="$1"
    [ -f "$DST_HINT" ] || return 0

    # Ensure no leftover mount exists before starting
    nsenter -t 1 -m -- umount "$DST_HINT" 2>/dev/null || true

    if [ "$prof" = "stock" ]; then
        restart_powerhal
        return $?
    fi

    src="$MODDIR/profiles/powerhint_${prof}.json"
    [ -f "$src" ] || return 1

    chmod 0644 "$src" 2>/dev/null || true
    chcon u:object_r:vendor_configs_file:s0 "$src" 2>/dev/null || true

    rc=1
    if nsenter -t 1 -m -- mount -o bind,ro "$src" "$DST_HINT" 2>/dev/null; then
        restart_powerhal
        rc=$?
        nsenter -t 1 -m -- umount "$DST_HINT" 2>/dev/null || \
        nsenter -t 1 -m -- umount -l "$DST_HINT" 2>/dev/null || true
    fi

    # Final safety sweep for zero mount residue
    if grep -q 'powerhint\.json' /proc/1/mountinfo 2>/dev/null; then
        nsenter -t 1 -m -- umount -l "$DST_HINT" 2>/dev/null || true
    fi
    return $rc
}

reset_transient_hints() {
    # Clear any stale hint values left by a previous PowerHAL instance
    w /dev/cpuctl/top-app/cpu.uclamp.min 0
    w /dev/cpuctl/foreground/cpu.uclamp.min 0
    w /proc/sys/walt/sched_min_task_util_for_boost 51
    w /proc/sys/walt/sched_min_task_util_for_colocation 35
    w /proc/sys/walt/sched_min_task_util_for_uclamp 51
    w /proc/sys/walt/sched_busy_hyst_ns 3000000
    w /proc/sys/walt/sched_busy_hysteresis_enable_cpus 15
    w /sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us 500
    w /sys/devices/system/cpu/cpufreq/policy3/walt/up_rate_limit_us 500
    w /sys/devices/system/cpu/cpufreq/policy7/walt/up_rate_limit_us 500
    w /sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hyst_trigger_count 3
    w /sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hist_memory 20
    w /sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hyst_length 10
    w /sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hyst_trigger_count 3
    w /sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hist_memory 20
    w /sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hyst_length 10
}

apply_sysfs_profile() {
    prof="$1"
    reset_transient_hints

    case "$prof" in
        stock)
            w /proc/sys/walt/sched_conservative_pl 0
            w /proc/sys/kernel/sched_schedstats 1
            w /sys/devices/system/cpu/cpufreq/policy0/walt/rtg_boost_freq 1000000
            w /sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us 20000
            w /sys/devices/system/cpu/cpufreq/policy3/walt/down_rate_limit_us 10000
            w /sys/devices/system/cpu/cpufreq/policy7/walt/down_rate_limit_us 5000
            w /sys/devices/system/cpu/cpufreq/policy0/walt/target_load_thresh 1024
            w /sys/devices/system/cpu/cpufreq/policy3/walt/target_load_thresh 1024
            w /sys/devices/system/cpu/cpufreq/policy7/walt/target_load_thresh 1024
            w /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq_limit 0
            w /sys/devices/system/cpu/cpufreq/policy3/scaling_min_freq_limit 0
            w /sys/devices/system/cpu/cpufreq/policy7/scaling_min_freq_limit 0
            w /sys/devices/system/cpu/cpu3/core_ctl/min_cpus 3
            w /sys/devices/system/cpu/cpu7/core_ctl/busy_up_thres 60
            w /sys/devices/system/cpu/cpu7/core_ctl/busy_down_thres 30
            w /dev/cpuctl/background/cpu.uclamp.max max
            w /dev/cpuctl/system-background/cpu.uclamp.max max
            w /dev/cpuset/restricted/cpus 0-7
            w /proc/sys/walt/input_boost/input_boost_freq "1228800 0 0 0 0 0 0 0"
            w /proc/sys/walt/input_boost/input_boost_ms 100
            ;;
        powersave)
            w /proc/sys/walt/sched_conservative_pl 1
            w /proc/sys/kernel/sched_schedstats 0
            w /sys/devices/system/cpu/cpufreq/policy0/walt/rtg_boost_freq 0
            w /sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us 10000
            w /sys/devices/system/cpu/cpufreq/policy3/walt/down_rate_limit_us 10000
            w /sys/devices/system/cpu/cpufreq/policy7/walt/down_rate_limit_us 5000
            w /sys/devices/system/cpu/cpufreq/policy0/walt/target_load_thresh 200
            w /sys/devices/system/cpu/cpufreq/policy3/walt/target_load_thresh 500
            w /sys/devices/system/cpu/cpufreq/policy7/walt/target_load_thresh 600
            w /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq_limit 1113600
            w /sys/devices/system/cpu/cpufreq/policy3/scaling_min_freq_limit 1536000
            w /sys/devices/system/cpu/cpufreq/policy7/scaling_min_freq_limit 1593600
            w /sys/devices/system/cpu/cpu3/core_ctl/min_cpus 3
            w /sys/devices/system/cpu/cpu7/core_ctl/busy_up_thres 85
            w /sys/devices/system/cpu/cpu7/core_ctl/busy_down_thres 55
            w /dev/cpuctl/background/cpu.uclamp.max 30
            w /dev/cpuctl/system-background/cpu.uclamp.max 30
            w /dev/cpuset/restricted/cpus 0-2
            w /proc/sys/walt/input_boost/input_boost_freq "902400 0 0 0 0 0 0 0"
            w /proc/sys/walt/input_boost/input_boost_ms 60
            ;;
        balance)
            w /proc/sys/walt/sched_conservative_pl 1
            w /proc/sys/kernel/sched_schedstats 0
            w /sys/devices/system/cpu/cpufreq/policy0/walt/rtg_boost_freq 0
            w /sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us 10000
            w /sys/devices/system/cpu/cpufreq/policy3/walt/down_rate_limit_us 10000
            w /sys/devices/system/cpu/cpufreq/policy7/walt/down_rate_limit_us 5000
            w /sys/devices/system/cpu/cpufreq/policy0/walt/target_load_thresh 1024
            w /sys/devices/system/cpu/cpufreq/policy3/walt/target_load_thresh 1024
            w /sys/devices/system/cpu/cpufreq/policy7/walt/target_load_thresh 1024
            w /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq_limit 1344000
            w /sys/devices/system/cpu/cpufreq/policy3/scaling_min_freq_limit 1785600
            w /sys/devices/system/cpu/cpufreq/policy7/scaling_min_freq_limit 1843200
            w /sys/devices/system/cpu/cpu3/core_ctl/min_cpus 3
            w /sys/devices/system/cpu/cpu7/core_ctl/busy_up_thres 80
            w /sys/devices/system/cpu/cpu7/core_ctl/busy_down_thres 50
            w /dev/cpuctl/background/cpu.uclamp.max 45
            w /dev/cpuctl/system-background/cpu.uclamp.max 45
            w /dev/cpuset/restricted/cpus 0-2
            w /proc/sys/walt/input_boost/input_boost_freq "1017600 0 0 0 0 0 0 0"
            w /proc/sys/walt/input_boost/input_boost_ms 80
            ;;
        performance)
            w /proc/sys/walt/sched_conservative_pl 0
            w /proc/sys/kernel/sched_schedstats 0
            w /sys/devices/system/cpu/cpufreq/policy0/walt/rtg_boost_freq 0
            w /sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us 15000
            w /sys/devices/system/cpu/cpufreq/policy3/walt/down_rate_limit_us 10000
            w /sys/devices/system/cpu/cpufreq/policy7/walt/down_rate_limit_us 5000
            w /sys/devices/system/cpu/cpufreq/policy0/walt/target_load_thresh 1024
            w /sys/devices/system/cpu/cpufreq/policy3/walt/target_load_thresh 1024
            w /sys/devices/system/cpu/cpufreq/policy7/walt/target_load_thresh 1024
            w /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq_limit 1555200
            w /sys/devices/system/cpu/cpufreq/policy3/scaling_min_freq_limit 2054400
            w /sys/devices/system/cpu/cpufreq/policy7/scaling_min_freq_limit 2227200
            w /sys/devices/system/cpu/cpu3/core_ctl/min_cpus 3
            w /sys/devices/system/cpu/cpu7/core_ctl/busy_up_thres 65
            w /sys/devices/system/cpu/cpu7/core_ctl/busy_down_thres 35
            w /dev/cpuctl/background/cpu.uclamp.max 60
            w /dev/cpuctl/system-background/cpu.uclamp.max 60
            w /dev/cpuset/restricted/cpus 0-2
            w /proc/sys/walt/input_boost/input_boost_freq "1228800 0 0 0 0 0 0 0"
            w /proc/sys/walt/input_boost/input_boost_ms 100
            ;;
    esac
}

apply_game_handoff() {
    # Release daily caps so KFAS game FreqQoS + WALT have full-range authority
    printf '1\n' > "$GAME_LOCK_FILE" 2>/dev/null || true
    w /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq_limit 0
    w /sys/devices/system/cpu/cpufreq/policy3/scaling_min_freq_limit 0
    w /sys/devices/system/cpu/cpufreq/policy7/scaling_min_freq_limit 0
    w /proc/sys/walt/sched_conservative_pl 0
    w /sys/devices/system/cpu/cpufreq/policy0/walt/target_load_thresh 1024
    w /sys/devices/system/cpu/cpufreq/policy3/walt/target_load_thresh 1024
    w /sys/devices/system/cpu/cpufreq/policy7/walt/target_load_thresh 1024
    w /sys/devices/system/cpu/cpu7/core_ctl/busy_up_thres 60
    w /sys/devices/system/cpu/cpu7/core_ctl/busy_down_thres 30
}

cmd="$1"
shift

case "$cmd" in
    apply)
        prof="$1"
        [ -n "$prof" ] || prof=$(read_saved_profile)
        case "$prof" in
            stock|powersave|balance|performance) ;;
            *) echo "invalid daily_profile: $prof" >&2; exit 1 ;;
        esac
        apply_powerhint_clean "$prof" || true
        printf '%s\n' "$prof" > "$STATE_FILE" 2>/dev/null || true
        if [ -f "$GAME_LOCK_FILE" ]; then
            apply_game_handoff
        else
            apply_sysfs_profile "$prof"
        fi
        ;;
    apply-sysfs)
        prof="$1"
        [ -n "$prof" ] || prof=$(read_saved_profile)
        case "$prof" in
            stock|powersave|balance|performance) ;;
            *) echo "invalid daily_profile: $prof" >&2; exit 1 ;;
        esac
        printf '%s\n' "$prof" > "$STATE_FILE" 2>/dev/null || true
        apply_sysfs_profile "$prof"
        ;;
    game-enter)
        apply_game_handoff
        ;;
    game-exit)
        rm -f "$GAME_LOCK_FILE" 2>/dev/null || true
        prof=$(read_saved_profile)
        apply_sysfs_profile "$prof"
        ;;
    mount-check)
        leaks=$(count_mount_leaks)
        printf '%s\n' "${leaks:-0}"
        ;;
    status)
        prof=$(read_saved_profile)
        leaks=$(count_mount_leaks)
        in_game=0
        [ -f "$GAME_LOCK_FILE" ] && in_game=1
        l0=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq_limit 2>/dev/null)
        l3=$(cat /sys/devices/system/cpu/cpufreq/policy3/scaling_min_freq_limit 2>/dev/null)
        l7=$(cat /sys/devices/system/cpu/cpufreq/policy7/scaling_min_freq_limit 2>/dev/null)
        echo "daily_profile=$prof"
        echo "daily_in_game=$in_game"
        echo "mount_leaks=${leaks:-0}"
        echo "bg_prio_filter=$(cat /proc/sys/walt/sched_bg_prio_filter 2>/dev/null)"
        echo "conservative_pl=$(cat /proc/sys/walt/sched_conservative_pl 2>/dev/null)"
        echo "schedstats=$(cat /proc/sys/kernel/sched_schedstats 2>/dev/null)"
        echo "min_freq_limit=${l0:-0}/${l3:-0}/${l7:-0}"
        ;;
    *)
        echo "usage: daily_tune.sh <apply|apply-sysfs|game-enter|game-exit|mount-check|status> [profile]" >&2
        exit 1
        ;;
esac
