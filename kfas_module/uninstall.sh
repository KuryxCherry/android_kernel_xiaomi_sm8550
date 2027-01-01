#!/system/bin/sh
MODDIR="${0%/*}"
KFAS_DIR="/sys/kernel/kfas"
KFAS_DEV="/dev"
KFAS_TMP="/data/local/tmp"
KFAS_USER_DIR="/sdcard/Android/kfas"
RELOAD_LOCK="$KFAS_DEV/.kfas_reload.flock"
CONFIG_LOCK="$KFAS_DEV/.kfas_config.flock"
WATCHER_LOCK="$KFAS_DEV/.kfas_watcher.flock"
DAILY_LOCK="$KFAS_DEV/.kfas_daily.flock"
PH_TMP="$KFAS_DEV/.kfas_ph_tmp"
PH_TARGET="/vendor/etc/powerhint.json"
LOCK_HELD=0
RELOAD_LOCK_BUSY=0

log_msg() {
    printf 'kfas uninstall: %s\n' "$*" >&2
    if [ -d "$KFAS_USER_DIR" ]; then
        printf '[%s] kfas uninstall: %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$KFAS_USER_DIR/kfas_error.log" 2>/dev/null || true
    fi
}

# Acquire the same runtime lock kfas_reload.sh/kfas_ctl.sh use, retrying
# briefly before falling back to best-effort cleanup with a logged warning.
lock_try() {
    command -v flock >/dev/null 2>&1 || return 2
    if ! ( exec 9<>"$RELOAD_LOCK" ) 2>/dev/null; then
        log_msg "failed to open KFAS reload lock: $RELOAD_LOCK"
        return 2
    fi
    exec 9<>"$RELOAD_LOCK" || return 2
    _fl_err="$KFAS_DEV/.kfas_flock_uninstall.$$"
    flock -n 0 <&9 2>"$_fl_err"
    _fl_rc=$?
    _fl_msg=$(cat "$_fl_err" 2>/dev/null)
    rm -f "$_fl_err" 2>/dev/null || true
    if [ "$_fl_rc" = "0" ]; then
        LOCK_HELD=1
        return 0
    fi
    exec 9>&-
    if [ "$_fl_rc" = "1" ] && [ -z "$_fl_msg" ]; then
        return 1
    fi
    [ -n "$_fl_msg" ] && log_msg "flock error: $_fl_msg"
    return 2
}

lock_acquire() {
    _la_try=0
    while :; do
        lock_try
        _la_rc=$?
        [ "$_la_rc" = "0" ] && return 0
        if [ "$_la_rc" != "1" ]; then
            return 2
        fi
        if [ "$_la_try" -ge 10 ]; then
            RELOAD_LOCK_BUSY=1
            log_msg "reload lock busy after wait; continuing best-effort cleanup"
            return 1
        fi
        _la_try=$((_la_try + 1))
        sleep 0.2
    done
}

lock_release() {
    if [ "$LOCK_HELD" = "1" ]; then
        exec 9>&-
        LOCK_HELD=0
    fi
}

# Match sh|busybox sh .../kfas_watcher.sh exactly by argv, never by grep/awk.
watcher_cmd_matches() {
    _wc_pid="$1"
    [ -n "$_wc_pid" ] || return 1
    [ -r "/proc/$_wc_pid/cmdline" ] || return 1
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
    [ "$_wc_script" = "$MODDIR/kfas_watcher.sh" ] ||
        [ "$_wc_script" = "/data/adb/modules/kfas_ctrl/kfas_watcher.sh" ] ||
        [ "$_wc_script" = "/data/adb/modules_update/kfas_ctrl/kfas_watcher.sh" ] ||
        return 1
    return 0
}

proc_scan_pids() {
    for _ps_dir in /proc/[0-9]*; do
        [ -d "$_ps_dir" ] || continue
        printf '%s\n' "${_ps_dir#/proc/}"
    done
}

watcher_pids() {
    _wp_found=""
    _wp_cands=""
    if [ -r "$KFAS_DEV/.kfas_watcher.pid" ]; then
        _wp_cands=$(cat "$KFAS_DEV/.kfas_watcher.pid" 2>/dev/null)
    fi
    _wp_ps_ok=0
    if command -v ps >/dev/null 2>&1; then
        _wp_ps_out=$(ps -ef 2>/dev/null)
        _wp_ps_rc=$?
        if [ "$_wp_ps_rc" = "0" ] && [ -n "$_wp_ps_out" ]; then
            _wp_ps_ok=1
            _wp_ps=$(printf '%s\n' "$_wp_ps_out" | awk '/kfas_watcher\.sh/ {print $2}')
            _wp_cands="$_wp_cands $_wp_ps"
        fi
    fi
    if [ "$_wp_ps_ok" != "1" ]; then
        _wp_cands="$_wp_cands $(proc_scan_pids)"
    fi
    for _wp_p in $_wp_cands; do
        case "$_wp_p" in ''|*[!0-9]*) continue ;; esac
        [ "$_wp_p" = "$$" ] && continue
        [ "$_wp_p" = "$PPID" ] && continue
        watcher_cmd_matches "$_wp_p" || continue
        case " $_wp_found " in
            *" $_wp_p "*) ;;
            *) _wp_found="${_wp_found:+$_wp_found }$_wp_p" ;;
        esac
    done
    printf '%s\n' "$_wp_found"
}

stop_watcher() {
    _sw_pids=$(watcher_pids)
    [ -n "$_sw_pids" ] || return 0
    for _sw_p in $_sw_pids; do
        kill "$_sw_p" 2>/dev/null || true
    done
    _sw_tries=0
    while :; do
        _sw_rem=""
        for _sw_p in $_sw_pids; do
            watcher_cmd_matches "$_sw_p" && _sw_rem="${_sw_rem:+$_sw_rem }$_sw_p"
        done
        [ -z "$_sw_rem" ] && break
        [ "$_sw_tries" -ge 10 ] && break
        _sw_tries=$((_sw_tries + 1))
        sleep 0.2
    done
    if [ -n "$_sw_rem" ]; then
        for _sw_p in $_sw_rem; do
            kill -9 "$_sw_p" 2>/dev/null || true
        done
        sleep 0.2
        _sw_rem=""
        for _sw_p in $_sw_pids; do
            watcher_cmd_matches "$_sw_p" && _sw_rem="${_sw_rem:+$_sw_rem }$_sw_p"
        done
        [ -n "$_sw_rem" ] && log_msg "failed to stop kfas_watcher.sh pid(s): $_sw_rem"
    fi
    return 0
}

# True if the PowerHAL bind mount is still present in init's or current mount
# table. Bind-mounting the tmpfs file exposes $PH_TARGET as the mount point
# (field 5 of mountinfo / field 2 of mounts) and "/.kfas_ph_tmp" as the
# mountinfo root (field 4); /proc/mounts only shows the tmpfs source, so the
# full $PH_TMP path never appears. Match exact fields to avoid prefix decoys.
ph_tmp_mounted() {
    _pm_checked=0
    if [ -r /proc/1/mountinfo ]; then
        _pm_checked=1
        awk -v t="$PH_TARGET" -v r="/.kfas_ph_tmp" '
            $5 == t || $4 == r { found = 1; exit }
            END { exit !found }
        ' /proc/1/mountinfo 2>/dev/null && return 0
    fi
    if [ -r /proc/mounts ]; then
        _pm_checked=1
        awk -v t="$PH_TARGET" '
            $2 == t { found = 1; exit }
            END { exit !found }
        ' /proc/mounts 2>/dev/null && return 0
    fi
    [ "$_pm_checked" = "1" ] || return 0
    return 1
}

cleanup_ph_tmp() {
    [ -e "$PH_TMP" ] || return 0
    if ph_tmp_mounted; then
        log_msg "$PH_TMP still mounted; leaving in place"
        return 0
    fi
    if ! rm -f "$PH_TMP" 2>/dev/null; then
        log_msg "failed to remove $PH_TMP"
    fi
}

# Remove a lock file only while this process holds it; otherwise leave it.
remove_lock_file() {
    _rl_file="$1"
    [ -e "$_rl_file" ] || return 0
    if ! command -v flock >/dev/null 2>&1 || [ ! -f "$_rl_file" ]; then
        log_msg "cannot verify lock ownership, leaving $_rl_file"
        return 1
    fi
    ( exec 8<>"$_rl_file" || exit 2
      flock -n 0 <&8 || exit 1
      rm -f "$_rl_file" || exit 3
    ) 2>/dev/null
    _rl_rc=$?
    if [ "$_rl_rc" = "0" ]; then
        return 0
    fi
    if [ "$_rl_rc" = "1" ]; then
        log_msg "lock busy, leaving $_rl_file"
    elif [ "$_rl_rc" = "3" ]; then
        log_msg "failed to remove $_rl_file"
    else
        log_msg "failed to open lock for removal: $_rl_file"
    fi
    return 1
}

lock_acquire
_lock_rc=$?
if [ "$_lock_rc" != "0" ]; then
    [ "$RELOAD_LOCK_BUSY" = "1" ] || log_msg "reload lock unavailable; continuing best-effort cleanup"
fi

stop_watcher

[ -w "$KFAS_DIR/target" ] && printf '0\n' > "$KFAS_DIR/target" 2>/dev/null || true
[ -w "$KFAS_DIR/daily_pid" ] && printf '0\n' > "$KFAS_DIR/daily_pid" 2>/dev/null || true
# Preserve restore diagnostics in the uninstall log; a non-zero exit flags a
# possibly leftover PowerHAL mount/config but must not stop uninstall.
_restore_out=$(sh "$MODDIR/kfas_daily.sh" restore 2>&1)
_restore_rc=$?
if [ -n "$_restore_out" ]; then
    printf '%s\n' "$_restore_out" | while IFS= read -r _restore_line; do
        [ -n "$_restore_line" ] && log_msg "kfas_daily.sh restore: $_restore_line"
    done
fi
if [ "$_restore_rc" != "0" ]; then
    log_msg "kfas_daily.sh restore failed (rc=$_restore_rc); PowerHAL mount/config may remain"
fi
cleanup_ph_tmp

if [ -e "$KFAS_DIR/daily_sched_enable" ]; then
    if ! printf '0\n' > "$KFAS_DIR/daily_sched_enable" 2>/dev/null; then
        log_msg "failed to write 0 to $KFAS_DIR/daily_sched_enable"
    fi
fi

remove_lock_file "$CONFIG_LOCK" || true
remove_lock_file "$WATCHER_LOCK" || true
remove_lock_file "$DAILY_LOCK" || true

if [ "$_restore_rc" = "0" ]; then
    rm -f "$KFAS_DEV/.kfas_daily_sched" "$KFAS_DEV/.kfas_daily_mode" \
        "$KFAS_DEV/.kfas_watcher.pid" 2>/dev/null || true
    rm -rf "$KFAS_DEV/.kfas_daily.lock" "$KFAS_DEV/.kfas_watcher.lock" 2>/dev/null || true
    rm -f "$KFAS_DEV/.kfas_ev_"* "$KFAS_DEV/.kfas_cfg_"* "$KFAS_DEV/.kfas_flock_"* 2>/dev/null || true
    rm -f "$KFAS_TMP/.kfas_ev_"* "$KFAS_TMP/.kfas_cfg_"* "$KFAS_TMP/.kfas_flock_"* \
        "$KFAS_TMP/.kfas_powerhint.json" "$MODDIR/.kfas_powerhint.json" 2>/dev/null || true
else
    log_msg "kfas_daily.sh restore failed; keeping runtime temp files for inspection"
fi

if ! rm -rf "$KFAS_USER_DIR" 2>/dev/null; then
    log_msg "failed to remove $KFAS_USER_DIR"
fi

# Unlink only while this instance holds the reload lock. Unlinking keeps the
# held flock valid on the old inode until lock_release; new lockers create a
# fresh inode, which is the accepted safe cleanup pattern.
if [ "$LOCK_HELD" = "1" ]; then
    if ! rm -f "$RELOAD_LOCK" 2>/dev/null; then
        log_msg "failed to remove $RELOAD_LOCK"
    fi
fi
lock_release
