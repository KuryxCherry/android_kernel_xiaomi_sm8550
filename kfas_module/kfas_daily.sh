#!/system/bin/sh
# Daily scheduling helper for kfas_ctrl:
#   - On kernels with /sys/kernel/kfas/daily_sched_enable: loads a static lean
#     PowerHAL guardrail once (0 restarts on mode switches or game entry/exit)
#     and delegates millisecond touch/idle transitions to the kernel driver.
#   - On older kernels without kernel daily nodes: falls back to ephemeral
#     PowerHAL mount-load-umount per mode/game switch (zero persistent mounts).

MODDIR="${0%/*}"
PH_LIVE="/dev/.kfas_ph_tmp"
PH_TARGET="/vendor/etc/powerhint.json"
DAILY_MODE_FLAG="/dev/.kfas_daily_mode"
LOCK_FILE="/dev/.kfas_daily.flock"
LOCK_HELD=0
USER_DIR="/sdcard/Android/kfas"
SF_CPUSET_STATE="$USER_DIR/sf_cpuset_orig"
KFAS_DAILY_EN="/sys/kernel/kfas/daily_sched_enable"
KFAS_DAILY_MODE="/sys/kernel/kfas/daily_sched_mode"

w() {
    [ -w "$2" ] && printf '%s\n' "$1" > "$2" 2>/dev/null || true
}

log_daily() {
    printf 'kfas_daily: %s\n' "$*" >&2
}

# Unmount temporary PowerHAL bind mount(s) in init's mount namespace.
# Falls back to lazy umount; returns non-zero if a mount is still present.
unmount_powerhint_target() {
    while grep -q " $PH_TARGET " /proc/1/mountinfo 2>/dev/null; do
        if nsenter -t 1 -m -- umount "$PH_TARGET" 2>/dev/null; then
            continue
        fi
        log_daily "umount $PH_TARGET failed, trying lazy umount"
        if nsenter -t 1 -m -- umount -l "$PH_TARGET" 2>/dev/null; then
            continue
        fi
        log_daily "lazy umount $PH_TARGET failed, keeping $PH_LIVE"
        return 1
    done
    return 0
}

cleanup_daily() {
    trap - EXIT INT TERM HUP
    if unmount_powerhint_target; then
        rm -f "$PH_LIVE" 2>/dev/null || true
    else
        log_daily "cleanup left $PH_LIVE in place (still mounted)"
    fi
    if [ "$LOCK_HELD" = 1 ]; then
        exec 9>&- || true
        LOCK_HELD=0
    fi
}

acquire_lock() {
    if ! command -v flock >/dev/null 2>&1; then
        log_daily "flock unavailable, refusing to run without lock"
        exit 1
    fi
    exec 9<>"$LOCK_FILE" || {
        log_daily "failed to open lock file: $LOCK_FILE"
        exit 1
    }
    _lk_tries=0
    while ! flock -n 0 <&9; do
        if [ "$_lk_tries" -ge 50 ]; then
            exec 9>&- || true
            log_daily "failed to acquire lock ($LOCK_FILE, timed out after 10s)"
            exit 1
        fi
        _lk_tries=$((_lk_tries + 1))
        sleep 0.2
    done
    LOCK_HELD=1
    trap cleanup_daily EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

has_kernel_daily() {
    [ -w "$KFAS_DAILY_EN" ] && [ -w "$KFAS_DAILY_MODE" ]
}

lean_powerhint_loaded() {
    dumpsys android.hardware.power.IPower/default 2>/dev/null | awk '
        /SurfaceFlingerCpus/ { sf = 1 }
        /CPULittleClusterHispeedFreq/ { hi = 1 }
        END { exit !(sf && !hi) }
    '
}

resolve_mode() {
    _m="$1"
    if [ -z "$_m" ] && [ -r "$DAILY_MODE_FLAG" ]; then
        read -r _m < "$DAILY_MODE_FLAG" 2>/dev/null || true
    fi
    case "$_m" in
        powersave|balance|performance|fast) printf '%s' "$_m" ;;
        *) printf 'powersave' ;;
    esac
}

load_mode_params() {
    CUR_MODE=$(resolve_mode "$1")
    case "$CUR_MODE" in
        powersave)
            MAX0=1785600; MAX3=2188800; MAX7=2342400
            T0_MIN=1017600; T3_MIN=729600; T7_MIN=729600
            HI0_ACT=787200; HI0_IDLE=0
            HI3_ACT=902400; HI3_IDLE=0
            HI7_ACT=902400; HI7_IDLE=0
            TOUCH_BOOST=2
            LAUNCH_DUR=650; L0_MIN=1017600; L3_MIN=1401600; L7_MIN=1478400
            L_TA_UCLAMP=22; L_FG_UCLAMP=15
            L_DDR=1555000; L_LLCC=466000; L_L3=844800
            RTG0=787200; RTG3=614400; RTG7=0
            IB_FREQ="1017600 0 0 0 0 0 0 0"; IB_MS=80
            DDR_CAP=3187000; L3_CAP=1804800
            ;;
        balance)
            MAX0=1785600; MAX3=2592000; MAX7=2726400
            T0_MIN=1017600; T3_MIN=729600; T7_MIN=864000
            HI0_ACT=672000; HI0_IDLE=691200
            HI3_ACT=1555200; HI3_IDLE=499200
            HI7_ACT=1651200; HI7_IDLE=595200
            TOUCH_BOOST=2
            LAUNCH_DUR=800; L0_MIN=1344000; L3_MIN=1785600; L7_MIN=1843200
            L_TA_UCLAMP=30; L_FG_UCLAMP=20
            L_DDR=1555000; L_LLCC=600000; L_L3=1056000
            RTG0=787200; RTG3=729600; RTG7=0
            IB_FREQ="1017600 0 0 0 0 0 0 0"; IB_MS=100
            DDR_CAP=4224000; L3_CAP=1804800
            ;;
        performance)
            MAX0=2016000; MAX3=2707200; MAX7=2841600
            T0_MIN=1017600; T3_MIN=1056000; T7_MIN=1132800
            HI0_ACT=902400; HI0_IDLE=1075200
            HI3_ACT=1555200; HI3_IDLE=1324800
            HI7_ACT=1651200; HI7_IDLE=1286400
            TOUCH_BOOST=1
            LAUNCH_DUR=1000; L0_MIN=1459200; L3_MIN=1920000; L7_MIN=2092800
            L_TA_UCLAMP=35; L_FG_UCLAMP=25
            L_DDR=2092000; L_LLCC=600000; L_L3=1267200
            RTG0=902400; RTG3=768000; RTG7=0
            IB_FREQ="1228800 0 0 0 0 0 0 0"; IB_MS=100
            DDR_CAP=4224000; L3_CAP=1804800
            ;;
        fast)
            MAX0=2016000; MAX3=2803200; MAX7=3187200
            T0_MIN=1017600; T3_MIN=1056000; T7_MIN=1132800
            HI0_ACT=1017600; HI0_IDLE=1171200
            HI3_ACT=1555200; HI3_IDLE=1440000
            HI7_ACT=1651200; HI7_IDLE=1497600
            TOUCH_BOOST=1
            LAUNCH_DUR=1200; L0_MIN=1555200; L3_MIN=2188800; L7_MIN=2342400
            L_TA_UCLAMP=45; L_FG_UCLAMP=35
            L_DDR=2736000; L_LLCC=806000; L_L3=1574400
            RTG0=1017600; RTG3=844800; RTG7=0
            IB_FREQ="1344000 0 0 0 0 0 0 0"; IB_MS=120
            DDR_CAP=4224000; L3_CAP=1804800
            ;;
    esac
}

normalize_cpuset_path() {
    _ncp="$1"
    case "$_ncp" in
        '') printf '\n'; return 0 ;;
        /dev/cpuset) _ncp="/" ;;
        /dev/cpuset/*) _ncp="${_ncp#/dev/cpuset}" ;;
    esac
    case "$_ncp" in
        /*) ;;
        *) printf '\n'; return 0 ;;
    esac
    case "$_ncp" in
        *[!A-Za-z0-9_./-]*) printf '\n'; return 0 ;;
    esac
    case "/$_ncp/" in
        */../*) printf '\n'; return 0 ;;
    esac
    printf '%s\n' "$_ncp"
}

write_cpuset_task_logged() {
    _wt_tid="$1"
    _wt_file="$2"
    if [ ! -w "$_wt_file" ]; then
        log_daily "restore: cannot write tid $_wt_tid to $_wt_file"
        return 1
    fi
    if ! printf '%s\n' "$_wt_tid" > "$_wt_file" 2>/dev/null; then
        log_daily "restore: write failed: tid $_wt_tid -> $_wt_file"
        return 1
    fi
    return 0
}

sf_tid_matches_saved_pid() {
    _mt_tid="$1"
    _mt_pid="$2"
    if [ -n "$_mt_pid" ]; then
        [ -d "/proc/$_mt_pid" ] || return 1
        if [ -r "/proc/$_mt_tid/status" ]; then
            _mt_tgid=$(awk '/^Tgid:/ { print $2; exit }' "/proc/$_mt_tid/status" 2>/dev/null)
            [ -z "$_mt_tgid" ] || [ "$_mt_tgid" = "$_mt_pid" ] || return 1
        fi
        if [ -r "/proc/$_mt_pid/cmdline" ]; then
            _mt_cmd=$(tr '\000' ' ' < "/proc/$_mt_pid/cmdline" 2>/dev/null)
            case "$_mt_cmd" in
                "") ;;
                *surfaceflinger*|*composer-service*) ;;
                *) return 1 ;;
            esac
        fi
        return 0
    fi
    for _mt_vp in $(pidof surfaceflinger 2>/dev/null) $(pidof vendor.qti.hardware.display.composer-service 2>/dev/null); do
        [ -n "$_mt_vp" ] || continue
        [ -d "/proc/$_mt_vp/task/$_mt_tid" ] && return 0
    done
    return 1
}

setup_sf_cpuset() {
    _sf_cpus="${1:-0-6}"
    mkdir -p /dev/cpuset/sf 2>/dev/null || true
    w 0 /dev/cpuset/sf/mems
    w "$_sf_cpus" /dev/cpuset/sf/cpus
    chmod 0755 /dev/cpuset/sf 2>/dev/null || true
    chmod 0664 /dev/cpuset/sf/cpus /dev/cpuset/sf/tasks /dev/cpuset/sf/cgroup.procs 2>/dev/null || true
    _sf_pids="$(pidof surfaceflinger 2>/dev/null) $(pidof vendor.qti.hardware.display.composer-service 2>/dev/null)"
    # Save each thread's original cpuset before the first migration. Drop
    # stale entries so a restarted process is recorded from its live state.
    mkdir -p "$USER_DIR" 2>/dev/null || true
    if [ -f "$SF_CPUSET_STATE" ]; then
        _sf_tmp="$SF_CPUSET_STATE.tmp.$$"
        if : > "$_sf_tmp" 2>/dev/null; then
            while read -r _stid _sorig _spid _srest; do
                case "$_stid" in ''|*[!0-9]*) continue ;; esac
                case "$_sorig" in /*) ;; *) continue ;; esac
                [ "$_sorig" = "/sf" ] && continue
                [ -d "/proc/$_stid" ] || continue
                printf '%s %s %s\n' "$_stid" "$_sorig" "$_spid" >> "$_sf_tmp" 2>/dev/null || true
            done < "$SF_CPUSET_STATE"
            if [ -s "$_sf_tmp" ]; then
                if ! mv -f "$_sf_tmp" "$SF_CPUSET_STATE" 2>/dev/null; then
                    cat "$_sf_tmp" > "$SF_CPUSET_STATE" 2>/dev/null || true
                    rm -f "$_sf_tmp" 2>/dev/null || true
                fi
            else
                rm -f "$_sf_tmp" "$SF_CPUSET_STATE" 2>/dev/null || true
            fi
        fi
    fi
    for _p in $_sf_pids; do
        [ -n "$_p" ] || continue
        for _t in /proc/"$_p"/task/*; do
            _tid="${_t##*/}"
            [ -n "$_tid" ] || continue
            _orig=""
            if [ -r "$_t/cpuset" ]; then
                IFS= read -r _orig < "$_t/cpuset" 2>/dev/null || true
            fi
            _orig=$(printf '%s' "$_orig" | tr -d ' \t\r\n')
            if [ -z "$_orig" ]; then
                log_daily "setup: cannot read cpuset for tid $_tid, skip save"
                continue
            fi
            _orig=$(normalize_cpuset_path "$_orig")
            if [ -z "$_orig" ]; then
                log_daily "setup: invalid cpuset for tid $_tid, skip save"
                continue
            fi
            [ "$_orig" = "/sf" ] && continue
            if [ -f "$SF_CPUSET_STATE" ] && grep -q "^$_tid " "$SF_CPUSET_STATE" 2>/dev/null; then
                continue
            fi
            if ! printf '%s %s %s\n' "$_tid" "$_orig" "$_p" >> "$SF_CPUSET_STATE" 2>/dev/null; then
                log_daily "setup: failed to save cpuset for tid $_tid"
            fi
        done
    done
    for _p in $_sf_pids; do
        [ -n "$_p" ] || continue
        w "$_p" /dev/cpuset/sf/cgroup.procs
        for _t in /proc/"$_p"/task/*; do
            _tid="${_t##*/}"
            [ -n "$_tid" ] && w "$_tid" /dev/cpuset/sf/tasks
        done
    done
}

restore_sf_cpuset() {
    if [ -s "$SF_CPUSET_STATE" ] && grep -q '^[0-9][0-9]* /' "$SF_CPUSET_STATE" 2>/dev/null; then
        while read -r _tid _orig _opid _rest; do
            case "$_tid" in ''|*[!0-9]*) continue ;; esac
            case "$_orig" in /*) ;; *) continue ;; esac
            _orig=$(normalize_cpuset_path "$_orig")
            if [ "$_orig" = "/sf" ]; then
                log_daily "restore: skip tid $_tid with invalid saved cpuset /sf"
                continue
            fi
            if [ ! -d "/proc/$_tid" ] && { [ -z "$_opid" ] || [ ! -d "/proc/$_opid/task/$_tid" ]; }; then
                log_daily "restore: skip tid $_tid (process exited)"
                continue
            fi
            if ! sf_tid_matches_saved_pid "$_tid" "$_opid"; then
                log_daily "restore: skip tid $_tid (reused or no longer sf/composer)"
                continue
            fi
            if [ -z "$_orig" ]; then
                log_daily "restore: invalid saved cpuset for tid $_tid, fallback system-background"
                _tdir="/dev/cpuset/system-background"
            elif [ "$_orig" = "/" ]; then
                _tdir="/dev/cpuset"
            else
                _tdir="/dev/cpuset$_orig"
            fi
            if [ ! -d "$_tdir" ]; then
                log_daily "restore: saved cpuset $_orig missing for tid $_tid, fallback system-background"
                _tdir="/dev/cpuset/system-background"
            fi
            write_cpuset_task_logged "$_tid" "$_tdir/tasks" || true
        done < "$SF_CPUSET_STATE"
        # Any thread created after setup inherited /dev/cpuset/sf; move those
        # without a saved origin to the default system-background group.
        for _p in $(pidof surfaceflinger 2>/dev/null) $(pidof vendor.qti.hardware.display.composer-service 2>/dev/null); do
            [ -n "$_p" ] || continue
            for _t in /proc/"$_p"/task/*; do
                _tid="${_t##*/}"
                [ -n "$_tid" ] || continue
                _cur=""
                if [ -r "$_t/cpuset" ]; then
                    IFS= read -r _cur < "$_t/cpuset" 2>/dev/null || true
                fi
                _cur=$(printf '%s' "$_cur" | tr -d ' \t\r\n')
                [ -n "$_cur" ] || continue
                _cur=$(normalize_cpuset_path "$_cur")
                if [ "$_cur" = "/sf" ]; then
                    write_cpuset_task_logged "$_tid" /dev/cpuset/system-background/tasks || true
                fi
            done
        done
    else
        log_daily "restore: sf cpuset state missing or empty, fallback system-background"
        for _p in $(pidof surfaceflinger 2>/dev/null) $(pidof vendor.qti.hardware.display.composer-service 2>/dev/null); do
            [ -n "$_p" ] || continue
            w "$_p" /dev/cpuset/system-background/cgroup.procs
            for _t in /proc/"$_p"/task/*; do
                _tid="${_t##*/}"
                [ -n "$_tid" ] && w "$_tid" /dev/cpuset/system-background/tasks
            done
        done
    fi
    rm -f "$SF_CPUSET_STATE" 2>/dev/null || true
    rmdir /dev/cpuset/sf 2>/dev/null || true
}

write_powerhint_lean_json() {
    cat > "$PH_LIVE" <<EOF
{
  "Nodes": [
    {
      "Name": "CPULittleClusterMaxFreq",
      "Path": "/sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq",
      "Values": [
        "9999999",
        "1555200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPULittleClusterMinFreq",
      "Path": "/sys/devices/system/cpu/cpu0/cpufreq/scaling_min_freq",
      "Values": [
        "307200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterMaxFreq",
      "Path": "/sys/devices/system/cpu/cpu3/cpufreq/scaling_max_freq",
      "Values": [
        "9999999",
        "1651200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterMinFreq",
      "Path": "/sys/devices/system/cpu/cpu3/cpufreq/scaling_min_freq",
      "Values": [
        "499200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterMaxFreq",
      "Path": "/sys/devices/system/cpu/cpu7/cpufreq/scaling_max_freq",
      "Values": [
        "9999999",
        "1708800"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterMinFreq",
      "Path": "/sys/devices/system/cpu/cpu7/cpufreq/scaling_min_freq",
      "Values": [
        "595200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "SurfaceFlingerCpus",
      "Path": "/dev/cpuset/sf/cpus",
      "Values": [
        "3-6",
        "0-6"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "UclampTAMin",
      "Path": "/dev/cpuctl/top-app/cpu.uclamp.min",
      "Values": [
        "22",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "UclampTALatency",
      "Path": "/dev/cpuctl/top-app/cpu.uclamp.latency_sensitive",
      "Values": [
        "1",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "UclampFGMin",
      "Path": "/dev/cpuctl/foreground/cpu.uclamp.min",
      "Values": [
        "15",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "SchedBusyHystNs",
      "Path": "/proc/sys/walt/sched_busy_hyst_ns",
      "Values": [
        "0"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "SchedBusyHystEnableCPUs",
      "Path": "/proc/sys/walt/sched_busy_hysteresis_enable_cpus",
      "Values": [
        "0"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "SchedMinTaskUtilForBoost",
      "Path": "/proc/sys/walt/sched_min_task_util_for_boost",
      "Values": [
        "51"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "SchedMinTaskUtilForColoc",
      "Path": "/proc/sys/walt/sched_min_task_util_for_colocation",
      "Values": [
        "35"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "SchedMinTaskUtilForUclamp",
      "Path": "/proc/sys/walt/sched_min_task_util_for_uclamp",
      "Values": [
        "51"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "GPUMaxFreq",
      "Path": "/sys/class/kgsl/kgsl-3d0/devfreq/max_freq",
      "Values": [
        "680000000",
        "615000000",
        "550000000"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "GPUMinFreq",
      "Path": "/sys/class/kgsl/kgsl-3d0/devfreq/min_freq",
      "Values": [
        "550000000",
        "401000000",
        "220000000",
        "124800000"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "GPUForceRailOn",
      "Path": "/sys/class/kgsl/kgsl-3d0/force_rail_on",
      "Values": [
        "1",
        "0"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "GPUForceClkOn",
      "Path": "/sys/class/kgsl/kgsl-3d0/force_clk_on",
      "Values": [
        "1",
        "0"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "GPUIdleTimer",
      "Path": "/sys/class/kgsl/kgsl-3d0/idle_timer",
      "Values": [
        "10000",
        "80"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWHystTriggerCount",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hyst_trigger_count",
      "Values": [
        "0",
        "3"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWHistMemory",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hist_memory",
      "Values": [
        "0",
        "20"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWHystLength",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hyst_length",
      "Values": [
        "0",
        "10"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWMinFreq",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/boost_freq",
      "Values": [
        "1555000",
        "547000"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWHystTriggerCount",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hyst_trigger_count",
      "Values": [
        "0",
        "3"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWHistMemory",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hist_memory",
      "Values": [
        "0",
        "20"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWHystLength",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hyst_length",
      "Values": [
        "0",
        "10"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWMinFreq",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/boost_freq",
      "Values": [
        "466000",
        "300000"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "L3MinFreq",
      "Path": "/sys/devices/system/cpu/bus_dcvs/L3/boost_freq",
      "Values": [
        "844800",
        "307200"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "PowerHALMainState",
      "Path": "vendor.powerhal.state",
      "Values": [
        "SUSTAINED_PERFORMANCE",
        ""
      ],
      "Type": "Property"
    },
    {
      "Name": "PowerHALRenderingState",
      "Path": "vendor.powerhal.rendering",
      "Values": [
        "EXPENSIVE_RENDERING",
        ""
      ],
      "Type": "Property"
    }
  ],
  "Actions": [
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "PowerHALMainState",
      "Duration": 0,
      "Value": "SUSTAINED_PERFORMANCE"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "CPULittleClusterMaxFreq",
      "Duration": 0,
      "Value": "1555200"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "CPUBigClusterMaxFreq",
      "Duration": 0,
      "Value": "1651200"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "CPUBigPlusClusterMaxFreq",
      "Duration": 0,
      "Value": "1708800"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "GPUMaxFreq",
      "Duration": 0,
      "Value": "680000000"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "SurfaceFlingerCpus",
      "Duration": 0,
      "Value": "3-6"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "UclampTALatency",
      "Duration": 0,
      "Value": "1"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "SurfaceFlingerCpus",
      "Duration": 0,
      "Value": "0-6"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "SchedBusyHystNs",
      "Duration": 0,
      "Value": "0"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "SchedBusyHystEnableCPUs",
      "Duration": 0,
      "Value": "0"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "UclampTAMin",
      "Duration": 650,
      "Value": "22"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "UclampFGMin",
      "Duration": 650,
      "Value": "15"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "CPUBWMinFreq",
      "Duration": 650,
      "Value": "1555000"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "LLCCBWMinFreq",
      "Duration": 650,
      "Value": "466000"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "L3MinFreq",
      "Duration": 650,
      "Value": "844800"
    },
    {
      "PowerHint": "EXPENSIVE_RENDERING",
      "Node": "PowerHALRenderingState",
      "Duration": 0,
      "Value": "EXPENSIVE_RENDERING"
    },
    {
      "PowerHint": "EXPENSIVE_RENDERING",
      "Node": "GPUMinFreq",
      "Duration": 0,
      "Value": "550000000"
    },
    {
      "PowerHint": "Flipendo",
      "Node": "CPULittleClusterMaxFreq",
      "Duration": 0,
      "Value": "1555200"
    },
    {
      "PowerHint": "Flipendo",
      "Node": "CPUBigClusterMaxFreq",
      "Duration": 0,
      "Value": "1651200"
    },
    {
      "PowerHint": "Flipendo",
      "Node": "CPUBigPlusClusterMaxFreq",
      "Duration": 0,
      "Value": "1708800"
    }
  ]
}
EOF
}

write_powerhint_json() {
    cat > "$PH_LIVE" <<EOF
{
  "Nodes": [
    {
      "Name": "CPULittleClusterMaxFreq",
      "Path": "/sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq",
      "Values": [
        "$MAX0",
        "1555200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPULittleClusterMinFreq",
      "Path": "/sys/devices/system/cpu/cpu0/cpufreq/scaling_min_freq",
      "Values": [
        "1555200",
        "1459200",
        "1344000",
        "1017600",
        "672000",
        "307200"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPULittleClusterUpRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us",
      "Values": [
        "1000",
        "2000",
        "500"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "CPULittleClusterDownRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us",
      "Values": [
        "1000",
        "0",
        "2000"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "CPULittleClusterHispeedFreq",
      "Path": "/sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_freq",
      "Values": [
        "$HI0_ACT",
        "$HI0_IDLE"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterMaxFreq",
      "Path": "/sys/devices/system/cpu/cpu3/cpufreq/scaling_max_freq",
      "Values": [
        "$MAX3",
        "1651200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterMinFreq",
      "Path": "/sys/devices/system/cpu/cpu3/cpufreq/scaling_min_freq",
      "Values": [
        "2188800",
        "1920000",
        "1785600",
        "1401600",
        "1056000",
        "729600",
        "499200"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterUpRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy3/walt/up_rate_limit_us",
      "Values": [
        "1000",
        "2000",
        "500"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterDownRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy3/walt/down_rate_limit_us",
      "Values": [
        "1000",
        "0",
        "2000"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterHispeedFreq",
      "Path": "/sys/devices/system/cpu/cpufreq/policy3/walt/hispeed_freq",
      "Values": [
        "$HI3_ACT",
        "$HI3_IDLE"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterMaxFreq",
      "Path": "/sys/devices/system/cpu/cpu7/cpufreq/scaling_max_freq",
      "Values": [
        "$MAX7",
        "1708800"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterMinFreq",
      "Path": "/sys/devices/system/cpu/cpu7/cpufreq/scaling_min_freq",
      "Values": [
        "2342400",
        "2092800",
        "1843200",
        "1478400",
        "1132800",
        "864000",
        "729600",
        "595200"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterUpRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy7/walt/up_rate_limit_us",
      "Values": [
        "1000",
        "2000",
        "500"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterDownRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy7/walt/down_rate_limit_us",
      "Values": [
        "1000",
        "0",
        "2000"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterHispeedFreq",
      "Path": "/sys/devices/system/cpu/cpufreq/policy7/walt/hispeed_freq",
      "Values": [
        "$HI7_ACT",
        "$HI7_IDLE"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "SchedBoost",
      "Path": "/proc/sys/walt/sched_boost",
      "Values": [
        "1",
        "2",
        "0"
      ],
      "DefaultIndex": 2,
      "ResetOnInit": true
    },
    {
      "Name": "SurfaceFlingerCpus",
      "Path": "/dev/cpuset/sf/cpus",
      "Values": [
        "3-6",
        "0-6"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "UclampTAMin",
      "Path": "/dev/cpuctl/top-app/cpu.uclamp.min",
      "Values": [
        "45",
        "35",
        "30",
        "22",
        "15",
        "10",
        "0"
      ],
      "DefaultIndex": 6,
      "ResetOnInit": true
    },
    {
      "Name": "UclampTALatency",
      "Path": "/dev/cpuctl/top-app/cpu.uclamp.latency_sensitive",
      "Values": [
        "1",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "UclampFGMin",
      "Path": "/dev/cpuctl/foreground/cpu.uclamp.min",
      "Values": [
        "35",
        "25",
        "20",
        "15",
        "0"
      ],
      "DefaultIndex": 4,
      "ResetOnInit": true
    },
    {
      "Name": "SchedBusyHystNs",
      "Path": "/proc/sys/walt/sched_busy_hyst_ns",
      "Values": [
        "40000000",
        "30000000",
        "20000000",
        "15000000",
        "3000000",
        "0"
      ],
      "DefaultIndex": 5,
      "ResetOnInit": true
    },
    {
      "Name": "SchedBusyHystEnableCPUs",
      "Path": "/proc/sys/walt/sched_busy_hysteresis_enable_cpus",
      "Values": [
        "255",
        "127",
        "15",
        "0"
      ],
      "DefaultIndex": 3,
      "ResetOnInit": true
    },
    {
      "Name": "SchedMinTaskUtilForBoost",
      "Path": "/proc/sys/walt/sched_min_task_util_for_boost",
      "Values": [
        "51",
        "0"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "SchedMinTaskUtilForColoc",
      "Path": "/proc/sys/walt/sched_min_task_util_for_colocation",
      "Values": [
        "35",
        "0"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "SchedMinTaskUtilForUclamp",
      "Path": "/proc/sys/walt/sched_min_task_util_for_uclamp",
      "Values": [
        "51",
        "0"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "GPUMaxFreq",
      "Path": "/sys/class/kgsl/kgsl-3d0/devfreq/max_freq",
      "Values": [
        "680000000",
        "615000000",
        "550000000"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "GPUMinFreq",
      "Path": "/sys/class/kgsl/kgsl-3d0/devfreq/min_freq",
      "Values": [
        "550000000",
        "401000000",
        "220000000",
        "124800000"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "GPUForceRailOn",
      "Path": "/sys/class/kgsl/kgsl-3d0/force_rail_on",
      "Values": [
        "1",
        "0"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "GPUForceClkOn",
      "Path": "/sys/class/kgsl/kgsl-3d0/force_clk_on",
      "Values": [
        "1",
        "0"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "GPUIdleTimer",
      "Path": "/sys/class/kgsl/kgsl-3d0/idle_timer",
      "Values": [
        "10000",
        "80"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWHystTriggerCount",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hyst_trigger_count",
      "Values": [
        "0",
        "3"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWHistMemory",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hist_memory",
      "Values": [
        "0",
        "20"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWHystLength",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hyst_length",
      "Values": [
        "0",
        "10"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWMinFreq",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/boost_freq",
      "Values": [
        "2736000",
        "2092000",
        "1555000",
        "768000",
        "547000"
      ],
      "DefaultIndex": 4,
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWHystTriggerCount",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hyst_trigger_count",
      "Values": [
        "0",
        "3"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWHistMemory",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hist_memory",
      "Values": [
        "0",
        "20"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWHystLength",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hyst_length",
      "Values": [
        "0",
        "10"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWMinFreq",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/boost_freq",
      "Values": [
        "806000",
        "600000",
        "466000",
        "300000"
      ],
      "DefaultIndex": 3,
      "ResetOnInit": true
    },
    {
      "Name": "L3MinFreq",
      "Path": "/sys/devices/system/cpu/bus_dcvs/L3/boost_freq",
      "Values": [
        "1574400",
        "1267200",
        "1056000",
        "844800",
        "307200"
      ],
      "DefaultIndex": 4,
      "ResetOnInit": true
    },
    {
      "Name": "PowerHALMainState",
      "Path": "vendor.powerhal.state",
      "Values": [
        "SUSTAINED_PERFORMANCE",
        ""
      ],
      "Type": "Property"
    },
    {
      "Name": "PowerHALRenderingState",
      "Path": "vendor.powerhal.rendering",
      "Values": [
        "EXPENSIVE_RENDERING",
        ""
      ],
      "Type": "Property"
    }
  ],
  "Actions": [
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "PowerHALMainState",
      "Duration": 0,
      "Value": "SUSTAINED_PERFORMANCE"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "CPULittleClusterMaxFreq",
      "Duration": 0,
      "Value": "1555200"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "CPUBigClusterMaxFreq",
      "Duration": 0,
      "Value": "1651200"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "CPUBigPlusClusterMaxFreq",
      "Duration": 0,
      "Value": "1708800"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "GPUMaxFreq",
      "Duration": 0,
      "Value": "680000000"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPULittleClusterMinFreq",
      "Duration": 0,
      "Value": "$T0_MIN"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPUBigClusterMinFreq",
      "Duration": 0,
      "Value": "$T3_MIN"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPUBigPlusClusterMinFreq",
      "Duration": 0,
      "Value": "$T7_MIN"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPULittleClusterUpRateLimit",
      "Duration": 0,
      "Value": "1000"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPULittleClusterDownRateLimit",
      "Duration": 0,
      "Value": "1000"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPUBigClusterUpRateLimit",
      "Duration": 0,
      "Value": "1000"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPUBigClusterDownRateLimit",
      "Duration": 0,
      "Value": "1000"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPUBigPlusClusterUpRateLimit",
      "Duration": 0,
      "Value": "1000"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPUBigPlusClusterDownRateLimit",
      "Duration": 0,
      "Value": "1000"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPULittleClusterHispeedFreq",
      "Duration": 0,
      "Value": "$HI0_ACT"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPUBigClusterHispeedFreq",
      "Duration": 0,
      "Value": "$HI3_ACT"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "CPUBigPlusClusterHispeedFreq",
      "Duration": 0,
      "Value": "$HI7_ACT"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "SchedBoost",
      "Duration": 0,
      "Value": "$TOUCH_BOOST"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "SurfaceFlingerCpus",
      "Duration": 0,
      "Value": "3-6"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "UclampTALatency",
      "Duration": 0,
      "Value": "1"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPULittleClusterUpRateLimit",
      "Duration": 0,
      "Value": "2000"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPULittleClusterDownRateLimit",
      "Duration": 0,
      "Value": "0"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPUBigClusterUpRateLimit",
      "Duration": 0,
      "Value": "2000"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPUBigClusterDownRateLimit",
      "Duration": 0,
      "Value": "0"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPUBigPlusClusterUpRateLimit",
      "Duration": 0,
      "Value": "2000"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPUBigPlusClusterDownRateLimit",
      "Duration": 0,
      "Value": "0"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "SurfaceFlingerCpus",
      "Duration": 0,
      "Value": "0-6"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "SchedBusyHystNs",
      "Duration": 0,
      "Value": "0"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "SchedBusyHystEnableCPUs",
      "Duration": 0,
      "Value": "0"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "CPULittleClusterMinFreq",
      "Duration": $LAUNCH_DUR,
      "Value": "$L0_MIN"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "CPUBigClusterMinFreq",
      "Duration": $LAUNCH_DUR,
      "Value": "$L3_MIN"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "CPUBigPlusClusterMinFreq",
      "Duration": $LAUNCH_DUR,
      "Value": "$L7_MIN"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "UclampTAMin",
      "Duration": $LAUNCH_DUR,
      "Value": "$L_TA_UCLAMP"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "UclampFGMin",
      "Duration": $LAUNCH_DUR,
      "Value": "$L_FG_UCLAMP"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "CPUBWMinFreq",
      "Duration": $LAUNCH_DUR,
      "Value": "$L_DDR"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "LLCCBWMinFreq",
      "Duration": $LAUNCH_DUR,
      "Value": "$L_LLCC"
    },
    {
      "PowerHint": "LAUNCH",
      "Node": "L3MinFreq",
      "Duration": $LAUNCH_DUR,
      "Value": "$L_L3"
    },
    {
      "PowerHint": "EXPENSIVE_RENDERING",
      "Node": "PowerHALRenderingState",
      "Duration": 0,
      "Value": "EXPENSIVE_RENDERING"
    },
    {
      "PowerHint": "EXPENSIVE_RENDERING",
      "Node": "GPUMinFreq",
      "Duration": 0,
      "Value": "550000000"
    },
    {
      "PowerHint": "Flipendo",
      "Node": "CPULittleClusterMaxFreq",
      "Duration": 0,
      "Value": "1555200"
    },
    {
      "PowerHint": "Flipendo",
      "Node": "CPUBigClusterMaxFreq",
      "Duration": 0,
      "Value": "1651200"
    },
    {
      "PowerHint": "Flipendo",
      "Node": "CPUBigPlusClusterMaxFreq",
      "Duration": 0,
      "Value": "1708800"
    }
  ]
}
EOF
}

write_powerhint_game_json() {
    cat > "$PH_LIVE" <<EOF
{
  "Nodes": [
    {
      "Name": "CPULittleClusterMaxFreq",
      "Path": "/sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq",
      "Values": [
        "9999999",
        "1555200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPULittleClusterMinFreq",
      "Path": "/sys/devices/system/cpu/cpu0/cpufreq/scaling_min_freq",
      "Values": [
        "307200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPULittleClusterUpRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us",
      "Values": [
        "2000",
        "1000"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPULittleClusterDownRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us",
      "Values": [
        "2000",
        "0"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPULittleClusterHispeedFreq",
      "Path": "/sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_freq",
      "Values": [
        "902400",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterMaxFreq",
      "Path": "/sys/devices/system/cpu/cpu3/cpufreq/scaling_max_freq",
      "Values": [
        "9999999",
        "1651200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterMinFreq",
      "Path": "/sys/devices/system/cpu/cpu3/cpufreq/scaling_min_freq",
      "Values": [
        "499200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterUpRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy3/walt/up_rate_limit_us",
      "Values": [
        "2000",
        "1000"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterDownRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy3/walt/down_rate_limit_us",
      "Values": [
        "2000",
        "0"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigClusterHispeedFreq",
      "Path": "/sys/devices/system/cpu/cpufreq/policy3/walt/hispeed_freq",
      "Values": [
        "1113600",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterMaxFreq",
      "Path": "/sys/devices/system/cpu/cpu7/cpufreq/scaling_max_freq",
      "Values": [
        "9999999",
        "1708800"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterMinFreq",
      "Path": "/sys/devices/system/cpu/cpu7/cpufreq/scaling_min_freq",
      "Values": [
        "595200"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterUpRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy7/walt/up_rate_limit_us",
      "Values": [
        "2000",
        "1000"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterDownRateLimit",
      "Path": "/sys/devices/system/cpu/cpufreq/policy7/walt/down_rate_limit_us",
      "Values": [
        "2000",
        "0"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "CPUBigPlusClusterHispeedFreq",
      "Path": "/sys/devices/system/cpu/cpufreq/policy7/walt/hispeed_freq",
      "Values": [
        "1171200",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "SchedBoost",
      "Path": "/proc/sys/walt/sched_boost",
      "Values": [
        "1",
        "2",
        "0"
      ],
      "DefaultIndex": 2,
      "ResetOnInit": true
    },
    {
      "Name": "SurfaceFlingerCpus",
      "Path": "/dev/cpuset/sf/cpus",
      "Values": [
        "3-6",
        "0-6"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "UclampTAMin",
      "Path": "/dev/cpuctl/top-app/cpu.uclamp.min",
      "Values": [
        "45",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "UclampTALatency",
      "Path": "/dev/cpuctl/top-app/cpu.uclamp.latency_sensitive",
      "Values": [
        "1",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "UclampFGMin",
      "Path": "/dev/cpuctl/foreground/cpu.uclamp.min",
      "Values": [
        "35",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "SchedBusyHystNs",
      "Path": "/proc/sys/walt/sched_busy_hyst_ns",
      "Values": [
        "3000000",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "SchedBusyHystEnableCPUs",
      "Path": "/proc/sys/walt/sched_busy_hysteresis_enable_cpus",
      "Values": [
        "15",
        "0"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "SchedMinTaskUtilForBoost",
      "Path": "/proc/sys/walt/sched_min_task_util_for_boost",
      "Values": [
        "51",
        "0"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "SchedMinTaskUtilForColoc",
      "Path": "/proc/sys/walt/sched_min_task_util_for_colocation",
      "Values": [
        "35",
        "0"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "SchedMinTaskUtilForUclamp",
      "Path": "/proc/sys/walt/sched_min_task_util_for_uclamp",
      "Values": [
        "51",
        "0"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "GPUMaxFreq",
      "Path": "/sys/class/kgsl/kgsl-3d0/devfreq/max_freq",
      "Values": [
        "680000000",
        "615000000",
        "550000000"
      ],
      "DefaultIndex": 0,
      "ResetOnInit": true
    },
    {
      "Name": "GPUMinFreq",
      "Path": "/sys/class/kgsl/kgsl-3d0/devfreq/min_freq",
      "Values": [
        "550000000",
        "401000000",
        "220000000",
        "124800000"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "GPUForceRailOn",
      "Path": "/sys/class/kgsl/kgsl-3d0/force_rail_on",
      "Values": [
        "1",
        "0"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "GPUForceClkOn",
      "Path": "/sys/class/kgsl/kgsl-3d0/force_clk_on",
      "Values": [
        "1",
        "0"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "GPUIdleTimer",
      "Path": "/sys/class/kgsl/kgsl-3d0/idle_timer",
      "Values": [
        "10000",
        "80"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWHystTriggerCount",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hyst_trigger_count",
      "Values": [
        "0",
        "3"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWHistMemory",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hist_memory",
      "Values": [
        "0",
        "20"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWHystLength",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/hyst_length",
      "Values": [
        "0",
        "10"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "CPUBWMinFreq",
      "Path": "/sys/devices/system/cpu/bus_dcvs/DDR/boost_freq",
      "Values": [
        "1555000",
        "547000"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWHystTriggerCount",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hyst_trigger_count",
      "Values": [
        "0",
        "3"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWHistMemory",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hist_memory",
      "Values": [
        "0",
        "20"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWHystLength",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/240b6400.qcom,bwmon-llcc/hyst_length",
      "Values": [
        "0",
        "10"
      ],
      "ResetOnInit": true
    },
    {
      "Name": "LLCCBWMinFreq",
      "Path": "/sys/devices/system/cpu/bus_dcvs/LLCC/boost_freq",
      "Values": [
        "600000",
        "300000"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "L3MinFreq",
      "Path": "/sys/devices/system/cpu/bus_dcvs/L3/boost_freq",
      "Values": [
        "1056000",
        "307200"
      ],
      "DefaultIndex": 1,
      "ResetOnInit": true
    },
    {
      "Name": "PowerHALMainState",
      "Path": "vendor.powerhal.state",
      "Values": [
        "SUSTAINED_PERFORMANCE",
        ""
      ],
      "Type": "Property"
    },
    {
      "Name": "PowerHALRenderingState",
      "Path": "vendor.powerhal.rendering",
      "Values": [
        "EXPENSIVE_RENDERING",
        ""
      ],
      "Type": "Property"
    }
  ],
  "Actions": [
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "PowerHALMainState",
      "Duration": 0,
      "Value": "SUSTAINED_PERFORMANCE"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "CPULittleClusterMaxFreq",
      "Duration": 0,
      "Value": "1555200"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "CPUBigClusterMaxFreq",
      "Duration": 0,
      "Value": "1651200"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "CPUBigPlusClusterMaxFreq",
      "Duration": 0,
      "Value": "1708800"
    },
    {
      "PowerHint": "SUSTAINED_PERFORMANCE",
      "Node": "GPUMaxFreq",
      "Duration": 0,
      "Value": "680000000"
    },
    {
      "PowerHint": "INTERACTION",
      "Node": "UclampTALatency",
      "Duration": 0,
      "Value": "1"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPULittleClusterUpRateLimit",
      "Duration": 0,
      "Value": "2000"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPULittleClusterDownRateLimit",
      "Duration": 0,
      "Value": "2000"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPUBigClusterUpRateLimit",
      "Duration": 0,
      "Value": "2000"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPUBigClusterDownRateLimit",
      "Duration": 0,
      "Value": "2000"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPUBigPlusClusterUpRateLimit",
      "Duration": 0,
      "Value": "2000"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "CPUBigPlusClusterDownRateLimit",
      "Duration": 0,
      "Value": "2000"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "SurfaceFlingerCpus",
      "Duration": 0,
      "Value": "3-6"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "SchedBusyHystNs",
      "Duration": 0,
      "Value": "0"
    },
    {
      "PowerHint": "INTERACTIVE",
      "Node": "SchedBusyHystEnableCPUs",
      "Duration": 0,
      "Value": "0"
    },
    {
      "PowerHint": "EXPENSIVE_RENDERING",
      "Node": "PowerHALRenderingState",
      "Duration": 0,
      "Value": "EXPENSIVE_RENDERING"
    },
    {
      "PowerHint": "EXPENSIVE_RENDERING",
      "Node": "GPUMinFreq",
      "Duration": 0,
      "Value": "550000000"
    },
    {
      "PowerHint": "Flipendo",
      "Node": "CPULittleClusterMaxFreq",
      "Duration": 0,
      "Value": "1555200"
    },
    {
      "PowerHint": "Flipendo",
      "Node": "CPUBigClusterMaxFreq",
      "Duration": 0,
      "Value": "1651200"
    },
    {
      "PowerHint": "Flipendo",
      "Node": "CPUBigPlusClusterMaxFreq",
      "Duration": 0,
      "Value": "1708800"
    }
  ]
}
EOF
}

mount_powerhint() {
    _ph_profile="${1:-daily}"
    if [ "$_ph_profile" = "lean" ] && lean_powerhint_loaded; then
        return 0
    fi
    if ! unmount_powerhint_target; then
        return 1
    fi
    rm -f "$MODDIR/.kfas_powerhint.json" /data/local/tmp/.kfas_powerhint.json "$PH_LIVE"
    case "$_ph_profile" in
        lean) write_powerhint_lean_json ;;
        game) write_powerhint_game_json ;;
        *)    write_powerhint_json ;;
    esac
    chmod 0644 "$PH_LIVE"
    chown 0:0 "$PH_LIVE"
    chcon u:object_r:vendor_configs_file:s0 "$PH_LIVE" 2>/dev/null || true
    if ! nsenter -t 1 -m -- mount --bind "$PH_LIVE" "$PH_TARGET" 2>/dev/null; then
        log_daily "mount --bind $PH_LIVE -> $PH_TARGET failed"
        if ! grep -q " $PH_TARGET " /proc/1/mountinfo 2>/dev/null; then
            rm -f "$PH_LIVE" 2>/dev/null || true
        fi
        return 1
    fi
    stop vendor.power-hal-aidl 2>/dev/null || true
    _st_tries=0
    while [ "$(getprop init.svc.vendor.power-hal-aidl)" != "stopped" ] && [ "$_st_tries" -lt 20 ]; do
        _st_tries=$((_st_tries + 1))
        sleep 0.1
    done
    start vendor.power-hal-aidl 2>/dev/null || true
    _ph_tries=0
    while [ "$_ph_tries" -lt 25 ]; do
        if dumpsys android.hardware.power.IPower/default 2>/dev/null | awk '/SurfaceFlingerCpus|CPULittleClusterHispeedFreq/{ok=1} END{exit !ok}'; then
            break
        fi
        _ph_tries=$((_ph_tries + 1))
        sleep 0.2
    done
    if ! unmount_powerhint_target; then
        return 1
    fi
    rm -f "$PH_LIVE"
}

umount_powerhint() {
    _ph_um_rc=0
    if unmount_powerhint_target; then
        rm -f "$PH_LIVE" "$MODDIR/.kfas_powerhint.json" /data/local/tmp/.kfas_powerhint.json
    else
        log_daily "skipping removal of $PH_LIVE while still mounted"
        _ph_um_rc=1
    fi
    stop vendor.power-hal-aidl 2>/dev/null || true
    _st_tries=0
    while [ "$(getprop init.svc.vendor.power-hal-aidl)" != "stopped" ] && [ "$_st_tries" -lt 20 ]; do
        _st_tries=$((_st_tries + 1))
        sleep 0.1
    done
    start vendor.power-hal-aidl 2>/dev/null || true
    return "$_ph_um_rc"
}

apply_freq_daily() {
    w "$MAX0" /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq
    w "$MAX3" /sys/devices/system/cpu/cpufreq/policy3/scaling_max_freq
    w "$MAX7" /sys/devices/system/cpu/cpufreq/policy7/scaling_max_freq
}

apply_freq_game() {
    w 2016000 /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq
    w 2803200 /sys/devices/system/cpu/cpufreq/policy3/scaling_max_freq
    w 3187200 /sys/devices/system/cpu/cpufreq/policy7/scaling_max_freq
    w 0 /proc/sys/walt/sched_boost
}

apply_bus_daily() {
    w "$DDR_CAP" /sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/max_freq
    w "$DDR_CAP" /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:gold/max_freq
    w "$DDR_CAP" /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:prime/max_freq
    w "$DDR_CAP" /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:prime-latfloor/max_freq
    w 1555000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:gold-compute/max_freq
    w 1555000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:silver/max_freq
    w "$L3_CAP" /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:gold/max_freq
    w "$L3_CAP" /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:prime/max_freq
    w "$L3_CAP" /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:prime-compute/max_freq
    w "$L3_CAP" /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:silver/max_freq
    w 547000 /sys/devices/system/cpu/bus_dcvs/DDR/boost_freq
    w 300000 /sys/devices/system/cpu/bus_dcvs/LLCC/boost_freq
    w 307200 /sys/devices/system/cpu/bus_dcvs/L3/boost_freq
}

apply_bus_game() {
    w 4224000 /sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/max_freq
    w 4224000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:gold/max_freq
    w 4224000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:prime/max_freq
    w 4224000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:prime-latfloor/max_freq
    w 1555000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:gold-compute/max_freq
    w 1555000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:silver/max_freq
    w 1804800 /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:gold/max_freq
    w 1804800 /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:prime/max_freq
    w 1804800 /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:prime-compute/max_freq
    w 1804800 /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:silver/max_freq
    w 547000 /sys/devices/system/cpu/bus_dcvs/DDR/boost_freq
    w 300000 /sys/devices/system/cpu/bus_dcvs/LLCC/boost_freq
    w 307200 /sys/devices/system/cpu/bus_dcvs/L3/boost_freq
}

apply_cpuset_daily() {
    w 0-2 /dev/cpuset/background/cpus
    w 0-2 /dev/cpuset/system-background/cpus
    w 0-6 /dev/cpuset/foreground/cpus
    w 0-6 /dev/cpuset/foreground_window/cpus
    w 0-7 /dev/cpuset/top-app/cpus
}

apply_cpuset_game() {
    w 0-2 /dev/cpuset/background/cpus
    w 0-2 /dev/cpuset/system-background/cpus
    w 0-5 /dev/cpuset/foreground/cpus
    w 0-5 /dev/cpuset/foreground_window/cpus
    w 0-7 /dev/cpuset/top-app/cpus
}

apply_common_sysfs() {
    w "1 1 1 1 1 1 1 15" /proc/sys/walt/sched_util_busy_hyst_cpu_util
    w "4000000 4000000 4000000 4000000 4000000 4000000 4000000 2000000" /proc/sys/walt/sched_util_busy_hyst_cpu_ns
    w 0 /proc/sys/walt/sched_busy_hyst_ns
    w 0 /proc/sys/walt/sched_busy_hysteresis_enable_cpus
    w 0 /proc/sys/walt/sched_boost
    w 35 /proc/sys/walt/sched_min_task_util_for_colocation
    w 51 /proc/sys/walt/sched_min_task_util_for_uclamp
    w 51 /proc/sys/walt/sched_min_task_util_for_boost
    w 0 /proc/sys/walt/sched_conservative_pl
    w 1 /proc/sys/kernel/sched_pelt_multiplier

    for p in 0 3 7; do
        w 0 /sys/devices/system/cpu/cpufreq/policy$p/walt/adaptive_high_freq
        w 0 /sys/devices/system/cpu/cpufreq/policy$p/walt/adaptive_low_freq
        w 1024 /sys/devices/system/cpu/cpufreq/policy$p/walt/target_load_thresh
        w 4 /sys/devices/system/cpu/cpufreq/policy$p/walt/target_load_shift
    done

    w 0 /sys/devices/system/cpu/cpu3/core_ctl/enable
    w 1 /sys/devices/system/cpu/cpu7/core_ctl/enable
    w 1 /sys/devices/system/cpu/cpu7/core_ctl/max_cpus
    w 1 /sys/devices/system/cpu/cpu7/core_ctl/min_cpus
    w 0 /sys/devices/system/cpu/cpu7/core_ctl/enable

    for f in /sys/devices/system/cpu/bus_dcvs/LLCC/*/min_freq; do
        w 300000 "$f"
    done
    for f in /sys/devices/system/cpu/bus_dcvs/DDR/*/min_freq; do
        w 547000 "$f"
    done
    for f in /sys/devices/system/cpu/bus_dcvs/L3/*/min_freq; do
        w 307200 "$f"
    done
}

apply_base() {
    load_mode_params "$1"
    setup_sf_cpuset "0-6"

    if has_kernel_daily; then
        mount_powerhint lean || return 1
        apply_common_sysfs

        w "0 0 0 0 0 0 0 0" /proc/sys/walt/input_boost/input_boost_freq
        w 0 /proc/sys/walt/input_boost/input_boost_ms
        w 0 /proc/sys/walt/input_boost/sched_boost_on_input

        w 307200 /sys/devices/system/cpu/cpufreq/policy0/scaling_min_freq
        w 499200 /sys/devices/system/cpu/cpufreq/policy3/scaling_min_freq
        w 595200 /sys/devices/system/cpu/cpufreq/policy7/scaling_min_freq
        w 2016000 /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq
        w 2803200 /sys/devices/system/cpu/cpufreq/policy3/scaling_max_freq
        w 3187200 /sys/devices/system/cpu/cpufreq/policy7/scaling_max_freq

        apply_bus_daily
        apply_cpuset_daily
        w "$CUR_MODE" "$KFAS_DAILY_MODE"
        w 1 "$KFAS_DAILY_EN"
        return
    fi

    mount_powerhint daily || return 1
    apply_common_sysfs
    w "$IB_FREQ" /proc/sys/walt/input_boost/input_boost_freq
    w "$IB_MS" /proc/sys/walt/input_boost/input_boost_ms
    w 0 /proc/sys/walt/input_boost/sched_boost_on_input

    for p in 0 3 7; do
        w 2000 /sys/devices/system/cpu/cpufreq/policy$p/walt/up_rate_limit_us
        w 0 /sys/devices/system/cpu/cpufreq/policy$p/walt/down_rate_limit_us
    done
    w "$RTG0" /sys/devices/system/cpu/cpufreq/policy0/walt/rtg_boost_freq
    w "$RTG3" /sys/devices/system/cpu/cpufreq/policy3/walt/rtg_boost_freq
    w "$RTG7" /sys/devices/system/cpu/cpufreq/policy7/walt/rtg_boost_freq
    w "$HI0_IDLE" /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_freq
    w "$HI3_IDLE" /sys/devices/system/cpu/cpufreq/policy3/walt/hispeed_freq
    w "$HI7_IDLE" /sys/devices/system/cpu/cpufreq/policy7/walt/hispeed_freq

    apply_freq_daily
    apply_bus_daily
    apply_cpuset_daily
}

switch_mode() {
    load_mode_params "$1"
    if has_kernel_daily; then
        _cur_en=""
        read -r _cur_en < "$KFAS_DAILY_EN" 2>/dev/null || true
        if [ "$_cur_en" != "1" ]; then
            apply_base "$CUR_MODE"
            return
        fi
        w "$CUR_MODE" "$KFAS_DAILY_MODE"
        apply_bus_daily
    else
        apply_base "$CUR_MODE"
    fi
}

apply_game() {
    setup_sf_cpuset "3-6"
    if has_kernel_daily; then
        apply_bus_game
        apply_cpuset_game
        return
    fi

    mount_powerhint game || return 1
    apply_freq_game

    w "0 0 0 0 0 0 0 0" /proc/sys/walt/input_boost/input_boost_freq
    w 0 /proc/sys/walt/input_boost/input_boost_ms
    w 0 /proc/sys/walt/input_boost/sched_boost_on_input

    for p in 0 3 7; do
        w 2000 /sys/devices/system/cpu/cpufreq/policy$p/walt/up_rate_limit_us
        w 2000 /sys/devices/system/cpu/cpufreq/policy$p/walt/down_rate_limit_us
        w 0 /sys/devices/system/cpu/cpufreq/policy$p/walt/hispeed_freq
    done

    w 0 /sys/devices/system/cpu/cpu3/core_ctl/enable
    w 1 /sys/devices/system/cpu/cpu7/core_ctl/enable
    w 1 /sys/devices/system/cpu/cpu7/core_ctl/max_cpus
    w 1 /sys/devices/system/cpu/cpu7/core_ctl/min_cpus
    w 0 /sys/devices/system/cpu/cpu7/core_ctl/enable

    apply_bus_game
    apply_cpuset_game
}

apply_daily() {
    if has_kernel_daily; then
        load_mode_params "$1"
        setup_sf_cpuset "0-6"
        w "$CUR_MODE" "$KFAS_DAILY_MODE"
        w 1 "$KFAS_DAILY_EN"
        apply_bus_daily
        apply_cpuset_daily
        return
    fi
    apply_base "$1"
}

restore_stock() {
    _rs_rc=0
    if has_kernel_daily; then
        w 0 "$KFAS_DAILY_EN"
    fi
    if ! umount_powerhint; then
        log_daily "restore: umount_powerhint failed, continuing sysfs rollback"
        _rs_rc=1
    fi
    restore_sf_cpuset
    apply_freq_game

    w "1 1 1 1 1 1 1 15" /proc/sys/walt/sched_util_busy_hyst_cpu_util
    w "8500000 8500000 8500000 8500000 8500000 8500000 8500000 2000000" /proc/sys/walt/sched_util_busy_hyst_cpu_ns
    w 3000000 /proc/sys/walt/sched_busy_hyst_ns
    w 15 /proc/sys/walt/sched_busy_hysteresis_enable_cpus
    w 35 /proc/sys/walt/sched_min_task_util_for_colocation
    w 51 /proc/sys/walt/sched_min_task_util_for_uclamp
    w 51 /proc/sys/walt/sched_min_task_util_for_boost
    w 1 /proc/sys/walt/sched_conservative_pl
    w "1228800 0 0 0 0 0 0 0" /proc/sys/walt/input_boost/input_boost_freq
    w 100 /proc/sys/walt/input_boost/input_boost_ms
    w 0 /proc/sys/walt/input_boost/sched_boost_on_input

    w 787200 /sys/devices/system/cpu/cpufreq/policy0/walt/rtg_boost_freq
    w 768000 /sys/devices/system/cpu/cpufreq/policy3/walt/rtg_boost_freq
    w 0 /sys/devices/system/cpu/cpufreq/policy7/walt/rtg_boost_freq
    w 1267200 /sys/devices/system/cpu/cpufreq/policy0/walt/hispeed_freq
    w 1555200 /sys/devices/system/cpu/cpufreq/policy3/walt/hispeed_freq
    w 1728000 /sys/devices/system/cpu/cpufreq/policy7/walt/hispeed_freq

    w 500 /sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us
    w 20000 /sys/devices/system/cpu/cpufreq/policy0/walt/down_rate_limit_us
    w 500 /sys/devices/system/cpu/cpufreq/policy3/walt/up_rate_limit_us
    w 10000 /sys/devices/system/cpu/cpufreq/policy3/walt/down_rate_limit_us
    w 500 /sys/devices/system/cpu/cpufreq/policy7/walt/up_rate_limit_us
    w 5000 /sys/devices/system/cpu/cpufreq/policy7/walt/down_rate_limit_us

    w 1 /sys/devices/system/cpu/cpu3/core_ctl/enable
    w 1 /sys/devices/system/cpu/cpu7/core_ctl/enable
    w 0 /sys/devices/system/cpu/cpu7/core_ctl/min_cpus
    w 100 /sys/devices/system/cpu/cpu7/core_ctl/offline_delay_ms

    w 2736000 /sys/devices/system/cpu/bus_dcvs/DDR/24091000.qcom,bwmon-ddr/max_freq
    w 4224000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:gold/max_freq
    w 4224000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:prime/max_freq
    w 4224000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:prime-latfloor/max_freq
    w 1555000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:gold-compute/max_freq
    w 1555000 /sys/devices/system/cpu/bus_dcvs/DDR/soc:qcom,memlat:ddr:silver/max_freq
    w 1804800 /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:gold/max_freq
    w 1804800 /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:prime/max_freq
    w 1804800 /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:prime-compute/max_freq
    w 1804800 /sys/devices/system/cpu/bus_dcvs/L3/soc:qcom,memlat:l3:silver/max_freq
    w 547000 /sys/devices/system/cpu/bus_dcvs/DDR/boost_freq
    w 300000 /sys/devices/system/cpu/bus_dcvs/LLCC/boost_freq
    w 307200 /sys/devices/system/cpu/bus_dcvs/L3/boost_freq

    w 0-2 /dev/cpuset/background/cpus
    w 0-2 /dev/cpuset/system-background/cpus
    w 0-7 /dev/cpuset/foreground/cpus
    w 0-7 /dev/cpuset/foreground_window/cpus
    w 0-7 /dev/cpuset/top-app/cpus
    return "$_rs_rc"
}

case "$1" in
    apply-base)
        acquire_lock
        apply_base "$2"
        ;;
    switch-mode)
        acquire_lock
        switch_mode "$2"
        ;;
    mode-daily)
        acquire_lock
        apply_daily "$2"
        ;;
    mode-game)
        acquire_lock
        apply_game
        ;;
    restore)
        acquire_lock
        restore_stock
        ;;
    *)
        echo "usage: kfas_daily.sh <apply-base|switch-mode|mode-daily|mode-game|restore> [powersave|balance|performance|fast]" >&2
        exit 1
        ;;
esac
