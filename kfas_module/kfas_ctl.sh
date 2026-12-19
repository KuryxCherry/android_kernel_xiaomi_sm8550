#!/system/bin/sh
# Standalone control backend for KFAS Controller WebUI & CLI.

MODDIR="${0%/*}"
KFAS_DIR="/sys/kernel/kfas"
USER_DIR="/sdcard/Android/kfas"
GAMES_CONF="$USER_DIR/games.conf"
TUNING_CONF="$USER_DIR/tuning.conf"
LOG_FILE="$USER_DIR/kfas_error.log"
BG_FILTER_NODE="/proc/sys/walt/sched_bg_prio_filter"
DAILY_SCHED_FLAG="/dev/.kfas_daily_sched"
DAILY_MODE_FLAG="/dev/.kfas_daily_mode"
LOCK_FILE="/dev/.kfas_reload.flock"
WATCHER_LOCK="/dev/.kfas_watcher.lock"
WATCHER_PID_FILE="/dev/.kfas_watcher.pid"
LOCK_HELD=0
WATCHER_STOPPED=0
STOP_PID=""

mkdir -p "$USER_DIR"
[ -f "$GAMES_CONF" ] || [ ! -f "$MODDIR/games.conf" ] || cp -af "$MODDIR/games.conf" "$GAMES_CONF"

read_node() {
    if [ -r "$KFAS_DIR/$1" ]; then
        cat "$KFAS_DIR/$1" 2>/dev/null
    fi
}

read_daily_sched_conf() {
    _ds="1"
    if [ -r "$TUNING_CONF" ]; then
        _v=$(awk '$1 == "daily_sched" { v = $2 } END { print v }' "$TUNING_CONF" 2>/dev/null)
        [ "$_v" = "0" ] && _ds="0"
    fi
    printf '%s' "$_ds"
}

read_daily_mode_conf() {
    _dm="powersave"
    if [ -r "$TUNING_CONF" ]; then
        _v=$(awk '$1 == "daily_mode" { v = $2 } END { print v }' "$TUNING_CONF" 2>/dev/null)
        case "$_v" in
            powersave|balance|performance|fast) _dm="$_v" ;;
        esac
    fi
    printf '%s' "$_dm"
}

persist_kv() {
    key="$1"
    val="$2"
    tmp="$TUNING_CONF.tmp"
    touch "$TUNING_CONF"
    awk -v k="$key" '$1 != k { print }' "$TUNING_CONF" > "$tmp"
    printf '%s %s\n' "$key" "$val" >> "$tmp"
    mv -f "$tmp" "$TUNING_CONF"
}

persist_tune() {
    mode="$1"
    param="$2"
    val="$3"
    key="tune:${mode}:${param}"
    tmp="$TUNING_CONF.tmp"
    touch "$TUNING_CONF"
    awk -v k="$key" '$1 != k { print }' "$TUNING_CONF" > "$tmp"
    printf '%s %s\n' "$key" "$val" >> "$tmp"
    mv -f "$tmp" "$TUNING_CONF"
}

runtime_lock_acquire() {
    if [ "${KFAS_INTERNAL_LOCK:-0}" = "1" ]; then
        return 0
    fi
    command -v flock >/dev/null 2>&1 || return 2
    if ! ( exec 9<>"$LOCK_FILE" ) 2>/dev/null; then
        echo "failed to open KFAS runtime lock: $LOCK_FILE" >&2
        return 2
    fi
    exec 9<>"$LOCK_FILE" || return 2
    _fl_err="/dev/.kfas_flock_ctl.$$"
    flock -n 0 <&9 2>"$_fl_err"
    _fl_rc=$?
    _fl_msg=$(cat "$_fl_err" 2>/dev/null)
    rm -f "$_fl_err" 2>/dev/null
    if [ "$_fl_rc" = "0" ]; then
        LOCK_HELD=1
        return 0
    fi
    exec 9>&-
    if [ "$_fl_rc" = "1" ] && [ -z "$_fl_msg" ]; then
        return 1
    fi
    [ -n "$_fl_msg" ] && printf '%s\n' "$_fl_msg" >&2
    return 2
}

runtime_lock_release() {
    if [ "$LOCK_HELD" = "1" ]; then
        exec 9>&-
        LOCK_HELD=0
    fi
}

runtime_lock_require() {
    runtime_lock_acquire
    _lock_rc=$?
    if [ "$_lock_rc" = "1" ]; then
        echo "KFAS runtime operation already in progress" >&2
        exit 1
    fi
    if [ "$_lock_rc" != "0" ]; then
        echo "failed to acquire KFAS runtime lock" >&2
        exit 1
    fi
}

watcher_cmd_matches() {
    _wc_pid="$1"
    [ -n "$_wc_pid" ] || return 1
    kill -0 "$_wc_pid" 2>/dev/null || return 1
    _wc_cmd=$(tr '\0' '\n' < "/proc/$_wc_pid/cmdline" 2>/dev/null)
    _wc_a0=$(printf '%s\n' "$_wc_cmd" | sed -n '1p')
    _wc_a1=$(printf '%s\n' "$_wc_cmd" | sed -n '2p')
    _wc_a2=$(printf '%s\n' "$_wc_cmd" | sed -n '3p')
    case "$_wc_a0" in
        sh|*/sh)
            _wc_script="$_wc_a1"
            ;;
        busybox|*/busybox)
            [ "$_wc_a1" = "sh" ] || return 1
            _wc_script="$_wc_a2"
            ;;
        *)
            return 1
            ;;
    esac
    [ "$_wc_script" = "$MODDIR/kfas_watcher.sh" ] || [ "$_wc_script" = "/data/adb/modules/kfas_ctrl/kfas_watcher.sh" ] || return 1
    return 0
}

watcher_pids() {
    _wp_found=""
    _wp_cands=""
    [ -r "$WATCHER_PID_FILE" ] && _wp_cands="$(cat "$WATCHER_PID_FILE" 2>/dev/null)"
    [ -r "$WATCHER_LOCK/pid" ] && _wp_cands="$_wp_cands $(cat "$WATCHER_LOCK/pid" 2>/dev/null)"
    _wp_ps=$(ps -ef 2>/dev/null | awk '/kfas_watcher\.sh/ {print $2}')
    _wp_cands="$_wp_cands $_wp_ps"
    for _wp_p in $_wp_cands; do
        [ -n "$_wp_p" ] || continue
        [ "$_wp_p" = "$$" ] && continue
        watcher_cmd_matches "$_wp_p" || continue
        case " $_wp_found " in
            *" $_wp_p "*) ;;
            *) _wp_found="$_wp_found $_wp_p" ;;
        esac
    done
    printf '%s\n' "${_wp_found# }"
}

watcher_running() {
    [ -n "$(watcher_pids)" ]
}

stop_watcher() {
    _wpids=$(watcher_pids)
    if [ -n "$_wpids" ]; then
        for _wpid in $_wpids; do
            [ "$_wpid" != "$$" ] && [ "$_wpid" != "$PPID" ] || continue
            for _child in $(ps -ef 2>/dev/null | awk -v pp="$_wpid" '$3 == pp {print $2}'); do
                kill "$_child" 2>/dev/null || true
            done
            kill "$_wpid" 2>/dev/null || true
        done
        _tries=0
        while [ "$_tries" -lt 20 ]; do
            sleep 0.1
            _wpids=$(watcher_pids)
            [ -z "$_wpids" ] && break
            _tries=$((_tries + 1))
        done
        if [ -n "$_wpids" ]; then
            for _wpid in $_wpids; do
                [ "$_wpid" != "$$" ] && [ "$_wpid" != "$PPID" ] && kill -9 "$_wpid" 2>/dev/null || true
            done
            sleep 0.2
            _wpids=$(watcher_pids)
        fi
    fi
    if [ -z "$_wpids" ]; then
        rm -f /dev/.kfas_ev_* /data/local/tmp/.kfas_ev_* /dev/.kfas_cfg_* /data/local/tmp/.kfas_cfg_* 2>/dev/null || true
    fi
    [ -z "$_wpids" ]
}

start_watcher() {
    [ -d "$KFAS_DIR" ] || { echo "KFAS kernel not active" >&2; return 1; }
    if watcher_running; then
        return 0
    fi
    _try=0
    while [ "$_try" -lt 3 ]; do
        _try=$((_try + 1))
        unset KFAS_INTERNAL_LOCK
        setsid sh "$MODDIR/kfas_watcher.sh" </dev/null >/dev/null 2>&1 9>&- &
        _wait=0
        while [ "$_wait" -lt 15 ]; do
            sleep 0.1
            _wait=$((_wait + 1))
            if watcher_running; then
                sleep 0.3
                if watcher_running; then
                    return 0
                fi
            fi
        done
    done
    echo "failed to start kfas_watcher.sh" >&2
    return 1
}

cleanup_ctl() {
    _code=$?
    trap '' INT TERM HUP
    if [ -n "$STOP_PID" ]; then
        wait "$STOP_PID" 2>/dev/null || true
        STOP_PID=""
    fi
    if [ "$WATCHER_STOPPED" = "1" ]; then
        trap - INT TERM HUP
        start_watcher >/dev/null 2>&1 || true
        WATCHER_STOPPED=0
    fi
    runtime_lock_release
    trap - EXIT INT TERM HUP
    exit "$_code"
}
trap 'exit 1' INT TERM HUP
trap cleanup_ctl EXIT

cmd="$1"
shift

case "$cmd" in
snapshot)
    echo "===META==="
    echo "kernel=$(uname -r)"
    if [ -d "$KFAS_DIR" ]; then
        echo "kfas_present=1"
    else
        echo "kfas_present=0"
    fi
    wpid=$(watcher_pids | awk '{print $1; exit}')
    echo "watcher_pid=${wpid:-0}"
    echo "enable=$(read_node enable)"
    echo "mode=$(read_node mode)"
    echo "placement_enable=$(read_node placement_enable)"
    echo "contain_workers=$(read_node contain_workers)"
    echo "unpause_big=$(read_node unpause_big)"
    echo "daily_enable=$(read_node daily_enable)"
    echo "daily_pid=$(read_node daily_pid)"
    echo "dcvs_enable=$(read_node dcvs_enable)"
    echo "vip_comms=$(read_node vip_comms)"
    echo "probes=$(read_node probes)"
    echo "target=$(read_node target)"
    echo "bg_prio_filter=$(cat "$BG_FILTER_NODE" 2>/dev/null)"
    echo "daily_sched=$(read_daily_sched_conf)"
    echo "daily_mode=$(read_daily_mode_conf)"
    echo "kernel_daily_sched=$([ -w /sys/kernel/kfas/daily_sched_enable ] && echo 1 || echo 0)"
    echo "powerhint_mounted=$(dumpsys android.hardware.power.IPower/default 2>/dev/null | awk '/SurfaceFlingerCpus|CPULittleClusterHispeedFreq/{ok=1} END{exit !ok}' && echo 1 || echo 0)"
    echo "===STATUS==="
    read_node status
    echo "===THREADS==="
    read_node threads
    echo "===TUNING==="
    read_node tuning
    echo "===GAMES==="
    [ -r "$GAMES_CONF" ] && cat "$GAMES_CONF"
    echo "===LOG==="
    [ -r "$LOG_FILE" ] && tail -n 30 "$LOG_FILE"
    echo "===END==="
    ;;

bg-filter)
    val="$1"
    case "$val" in
        ''|*[!0-9]*) echo "invalid value" >&2; exit 1 ;;
    esac
    if [ "$val" != "0" ] && { [ "$val" -lt 124 ] || [ "$val" -gt 139 ]; }; then
        echo "value must be 0 or 124..139" >&2
        exit 1
    fi
    if [ -w "$BG_FILTER_NODE" ]; then
        printf '%s\n' "$val" > "$BG_FILTER_NODE" || exit 1
    fi
    persist_kv "bg_prio_filter" "$val"
    echo "$val"
    ;;

daily-sched)
    val="$1"
    case "$val" in
        0|1) ;;
        *) echo "invalid daily-sched value (expected 0 or 1)" >&2; exit 1 ;;
    esac
    persist_kv "daily_sched" "$val"
    printf '%s\n' "$val" > "$DAILY_SCHED_FLAG" 2>/dev/null || true
    if [ "$val" = "1" ]; then
        dm=$(read_daily_mode_conf)
        printf '%s\n' "$dm" > "$DAILY_MODE_FLAG" 2>/dev/null || true
        sh "$MODDIR/kfas_daily.sh" apply-base "$dm"
    else
        sh "$MODDIR/kfas_daily.sh" restore
    fi
    echo "$val"
    ;;

daily-mode)
    val="$1"
    case "$val" in
        powersave|balance|performance|fast) ;;
        *) echo "invalid daily-mode value" >&2; exit 1 ;;
    esac
    persist_kv "daily_mode" "$val"
    printf '%s\n' "$val" > "$DAILY_MODE_FLAG" 2>/dev/null || true
    if [ "$(read_daily_sched_conf)" = "1" ]; then
        sh "$MODDIR/kfas_daily.sh" switch-mode "$val"
    fi
    echo "$val"
    ;;

set)
    key="$1"
    val="$2"
    case "$key" in
        daily_sched)
            case "$val" in
                0|1) ;;
                *) echo "invalid daily_sched value" >&2; exit 1 ;;
            esac
            persist_kv "daily_sched" "$val"
            printf '%s\n' "$val" > "$DAILY_SCHED_FLAG" 2>/dev/null || true
            if [ "$val" = "1" ]; then
                dm=$(read_daily_mode_conf)
                printf '%s\n' "$dm" > "$DAILY_MODE_FLAG" 2>/dev/null || true
                sh "$MODDIR/kfas_daily.sh" apply-base "$dm"
            else
                sh "$MODDIR/kfas_daily.sh" restore
            fi
            ;;
        daily_mode)
            case "$val" in
                powersave|balance|performance|fast) ;;
                *) echo "invalid daily_mode value" >&2; exit 1 ;;
            esac
            persist_kv "daily_mode" "$val"
            printf '%s\n' "$val" > "$DAILY_MODE_FLAG" 2>/dev/null || true
            if [ "$(read_daily_sched_conf)" = "1" ]; then
                sh "$MODDIR/kfas_daily.sh" switch-mode "$val"
            fi
            ;;
        daily_enable)
            if [ -w "$KFAS_DIR/daily_enable" ]; then
                printf '%s\n' "$val" > "$KFAS_DIR/daily_enable" || exit 1
            fi
            if [ -f "$TUNING_CONF" ]; then
                tmp="$TUNING_CONF.tmp"
                awk '$1 != "daily_enable" { print }' "$TUNING_CONF" > "$tmp" &&
                    mv -f "$tmp" "$TUNING_CONF"
            fi
            ;;
        enable|mode|placement_enable|contain_workers|unpause_big|dcvs_enable|vip_comms)
            if [ -w "$KFAS_DIR/$key" ]; then
                printf '%s\n' "$val" > "$KFAS_DIR/$key" || exit 1
            fi
            persist_kv "$key" "$val"
            ;;
        *)
            echo "invalid key: $key" >&2
            exit 1
            ;;
    esac
    ;;

tune)
    mode="$1"
    param="$2"
    val="$3"
    case "$mode" in
        powersave|balance|performance|fast) ;;
        *) echo "invalid mode" >&2; exit 1 ;;
    esac
    case "$param" in
        margin_pct|up_gain|down_gain|down_hold|little_floor_khz|temp_mc|worker_umax|crit_umin|prime) ;;
        *) echo "invalid param" >&2; exit 1 ;;
    esac
    case "$val" in
        ''|*[!0-9]*) echo "invalid value" >&2; exit 1 ;;
    esac
    if [ -w "$KFAS_DIR/tuning" ]; then
        printf '%s %s %s\n' "$mode" "$param" "$val" > "$KFAS_DIR/tuning" || exit 1
    fi
    persist_tune "$mode" "$param" "$val"
    ;;

reset-tuning)
    rm -f "$TUNING_CONF"
    echo "cleared"
    ;;

game-set)
    pkg="$1"
    fps="$2"
    [ -n "$pkg" ] && [ -n "$fps" ] || { echo "missing args" >&2; exit 1; }
    case "$pkg" in
        *[!a-zA-Z0-9._-]*) echo "invalid package" >&2; exit 1 ;;
    esac
    case "$fps" in
        *[!0-9,]*) echo "invalid fps list" >&2; exit 1 ;;
    esac
    tmp="$GAMES_CONF.tmp"
    touch "$GAMES_CONF"
    awk -F'=' -v p="$pkg" '
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { print; next }
        {
            k = $1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
            gsub(/"/, "", k)
            if (k != p) print
        }
    ' "$GAMES_CONF" > "$tmp"
    printf '%s = %s\n' "$pkg" "$fps" >> "$tmp"
    mv -f "$tmp" "$GAMES_CONF"
    ;;

game-del)
    pkg="$1"
    [ -n "$pkg" ] || exit 1
    [ -f "$GAMES_CONF" ] || exit 0
    tmp="$GAMES_CONF.tmp"
    awk -F'=' -v p="$pkg" '
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { print; next }
        {
            k = $1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
            gsub(/"/, "", k)
            if (k != p) print
        }
    ' "$GAMES_CONF" > "$tmp"
    mv -f "$tmp" "$GAMES_CONF"
    ;;

list-apps)
    pm list packages -3 2>/dev/null | sed 's/^package://' | sort
    ;;

resolve-probes)
    runtime_lock_require
    [ -d "$KFAS_DIR" ] || { echo "KFAS kernel not active" >&2; exit 1; }
    sh "$MODDIR/kfas_resolve_probes.sh"
    ;;

hot-reload)
    sh "$MODDIR/kfas_reload.sh" hot
    ;;

detach)
    [ -w "$KFAS_DIR/target" ] && echo 0 > "$KFAS_DIR/target"
    [ -w "$KFAS_DIR/daily_pid" ] && echo 0 > "$KFAS_DIR/daily_pid"
    echo "detached"
    ;;

restart-watcher)
    runtime_lock_require
    WATCHER_STOPPED=1
    ( stop_watcher ) &
    STOP_PID=$!
    wait "$STOP_PID"
    _restart_rc=$?
    STOP_PID=""
    if [ "$_restart_rc" -ne 0 ]; then
        exit 1
    fi
    start_watcher || exit 1
    WATCHER_STOPPED=0
    echo "restarted"
    ;;

stop-watcher)
    runtime_lock_require
    stop_watcher || exit 1
    echo "stopped"
    ;;

start-watcher)
    runtime_lock_require
    start_watcher || exit 1
    echo "started"
    ;;

apply-saved)
    [ -f "$TUNING_CONF" ] || exit 0
    _apply_failed=0
    _apply_keys=""
    while read -r k v rest; do
        [ -n "$k" ] || continue
        case "$k" in
            bg_prio_filter)
                if [ -w "$BG_FILTER_NODE" ]; then
                    printf '%s\n' "$v" > "$BG_FILTER_NODE" 2>/dev/null || {
                        _apply_failed=1
                        _apply_keys="$_apply_keys $k"
                    }
                fi
                ;;
            enable|mode|placement_enable|contain_workers|unpause_big|dcvs_enable|vip_comms)
                if [ -w "$KFAS_DIR/$k" ]; then
                    printf '%s\n' "$v" > "$KFAS_DIR/$k" 2>/dev/null || {
                        _apply_failed=1
                        _apply_keys="$_apply_keys $k"
                    }
                fi
                ;;
            tune:*)
                m=$(printf '%s' "$k" | cut -d: -f2)
                p=$(printf '%s' "$k" | cut -d: -f3)
                if [ -w "$KFAS_DIR/tuning" ]; then
                    printf '%s %s %s\n' "$m" "$p" "$v" > "$KFAS_DIR/tuning" 2>/dev/null || {
                        _apply_failed=1
                        _apply_keys="$_apply_keys $k"
                    }
                fi
                ;;
        esac
    done < "$TUNING_CONF"
    if [ "$_apply_failed" = "1" ]; then
        echo "apply-saved failed for:${_apply_keys}" >&2
        exit 1
    fi
    ;;

*)
    echo "usage: kfas_ctl.sh <snapshot|bg-filter|daily-sched|daily-mode|set|tune|reset-tuning|game-set|game-del|list-apps|resolve-probes|hot-reload|detach|restart-watcher|stop-watcher|start-watcher|apply-saved>" >&2
    exit 1
    ;;
esac
