#!/system/bin/sh
# Event-driven zero-poll foreground watcher for KFAS (Game Mode + Daily App Thread Assist).
# Sleeps at 0% CPU inside logcat -b events until top activity or screen state changes.
# Logs errors only to keep storage I/O at zero during normal operation.

MODDIR="${0%/*}"
CFG="/sdcard/Android/kfas/games.conf"
KFAS_DIR="/sys/kernel/kfas"
KFAS_TARGET="$KFAS_DIR/target"
KFAS_STATUS="$KFAS_DIR/status"
KFAS_ENABLE="$KFAS_DIR/enable"
KFAS_DAILY_PID="$KFAS_DIR/daily_pid"
KFAS_DAILY_EN="$KFAS_DIR/daily_enable"
DAILY_SCHED_FLAG="/dev/.kfas_daily_sched"
DAILY_MODE_FLAG="/dev/.kfas_daily_mode"
ERRLOG="/sdcard/Android/kfas/kfas_error.log"
WATCHER_LOCK_FILE="/dev/.kfas_watcher.flock"
WATCHER_PID_FILE="/dev/.kfas_watcher.pid"
WATCHER_LOCKED=0
WATCHER_CLEANED=0
WATCHER_LOCK_ERROR=""

CUR_KIND=""
CUR_PKG=""
CUR_PID="0"
LAST_PKG=""
SCENE_STATE="daily"
DAILY_SCHED_VAL="0"
DAILY_MODE_VAL="powersave"
FIFO=""
LPID=""
CFG_STAMP=""
GAMES_CACHE=""
GAMES_LOADED=0
FOUND_FPS=""
DAILY_EN_VAL="0"
SCREEN="unknown"
FG=""
PEND=""
WANT_PKG=""
WANT_FPS=""
FAILS=0
DELAY=""
FIRST_PID=""
LAST_PID=""
FIRST_ERR=""
WRITES=0
CLEAN_PID=""
CLEAN_FORCE=0
CLEAN_ERR=""
SYNC_REASON=""

cleanup_watcher() {
    [ "$WATCHER_CLEANED" = "1" ] && return 0
    WATCHER_CLEANED=1
    [ -n "$LPID" ] && kill "$LPID" 2>/dev/null
    [ -n "$FIFO" ] && rm -f "$FIFO" 2>/dev/null
    [ -n "$CFG_STAMP" ] && rm -f "$CFG_STAMP" 2>/dev/null
    if [ -f "$WATCHER_PID_FILE" ] && [ "$(cat "$WATCHER_PID_FILE" 2>/dev/null)" = "$$" ]; then
        rm -f "$WATCHER_PID_FILE" 2>/dev/null
    fi
    [ "$WATCHER_LOCKED" = "1" ] && exec 9>&-
}
trap cleanup_watcher EXIT
trap 'cleanup_watcher; exit 1' INT TERM HUP

log_err() {
    [ -d /sdcard/Android/kfas ] && echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$ERRLOG" 2>/dev/null
}

acquire_watcher_lock() {
    command -v flock >/dev/null 2>&1 || return 2
    if ! ( exec 9<>"$WATCHER_LOCK_FILE" ) 2>/dev/null; then
        return 2
    fi
    exec 9<>"$WATCHER_LOCK_FILE" || return 2
    _fl_err="/dev/.kfas_flock_watcher.$$"
    flock -n 0 <&9 2>"$_fl_err"
    _fl_rc=$?
    _fl_msg=$(cat "$_fl_err" 2>/dev/null)
    rm -f "$_fl_err" 2>/dev/null
    if [ "$_fl_rc" = "0" ]; then
        return 0
    fi
    exec 9>&-
    if [ "$_fl_rc" = "1" ] && [ -z "$_fl_msg" ]; then
        return 1
    fi
    WATCHER_LOCK_ERROR="$_fl_msg"
    [ -n "$_fl_msg" ] && printf '%s\n' "$_fl_msg" >&2
    return 2
}

trim_str() {
    _ts="$1"
    _ts="${_ts%$'\r'}"
    while :; do
        case "$_ts" in
            ' '*|'	'*) _ts=${_ts#?} ;;
            *) break ;;
        esac
    done
    while :; do
        case "$_ts" in
            *' '|*'	') _ts=${_ts%?} ;;
            *) break ;;
        esac
    done
}

make_cfg_stamp() {
    for d in /dev /data/local/tmp; do
        f="$d/.kfas_cfg_$$"
        if : > "$f" 2>/dev/null; then
            CFG_STAMP="$f"
            return 0
        fi
    done
    return 1
}

reload_games_if_needed() {
    if [ ! -f "$CFG" ]; then
        GAMES_CACHE=""
        GAMES_LOADED=0
        return
    fi
    [ -n "$CFG_STAMP" ] || make_cfg_stamp || true
    if [ "$GAMES_LOADED" = "1" ] && [ -n "$CFG_STAMP" ] && [ ! "$CFG" -nt "$CFG_STAMP" ]; then
        return
    fi

    _cache="|"
    while IFS= read -r _line || [ -n "$_line" ]; do
        trim_str "$_line"
        _line="$_ts"
        case "$_line" in
            ''|\#*) continue ;;
            *=*) ;;
            *) continue ;;
        esac
        _k=${_line%%=*}
        _v=${_line#*=}
        while :; do
            case "$_k" in
                *\"*) _k=${_k%%\"*}${_k#*\"} ;;
                *) break ;;
            esac
        done
        trim_str "$_k"; _k="$_ts"
        trim_str "$_v"; _v="$_ts"
        if [ -n "$_k" ] && [ -n "$_v" ]; then
            _cache="${_cache}${_k}=${_v}|"
        fi
    done < "$CFG"
    GAMES_CACHE="$_cache"
    GAMES_LOADED=1
    if [ -n "$CFG_STAMP" ]; then
        touch -r "$CFG" "$CFG_STAMP" 2>/dev/null || : > "$CFG_STAMP" 2>/dev/null || true
    fi
}

lookup_game_fps() {
    FOUND_FPS=""
    reload_games_if_needed
    case "$GAMES_CACHE" in
        *"|$1="*)
            _rest=${GAMES_CACHE#*"|$1="}
            FOUND_FPS=${_rest%%"|"*}
            ;;
    esac
}

read_daily_enable() {
    DAILY_EN_VAL="0"
    [ -r "$KFAS_DAILY_EN" ] && read -r DAILY_EN_VAL < "$KFAS_DAILY_EN" 2>/dev/null || true
}

read_daily_sched() {
    DAILY_SCHED_VAL="0"
    [ -r "$DAILY_SCHED_FLAG" ] && read -r DAILY_SCHED_VAL < "$DAILY_SCHED_FLAG" 2>/dev/null || true
    [ "$DAILY_SCHED_VAL" = "1" ] || DAILY_SCHED_VAL="0"
}

read_daily_mode() {
    DAILY_MODE_VAL="powersave"
    if [ -r "$DAILY_MODE_FLAG" ]; then
        read -r _dm < "$DAILY_MODE_FLAG" 2>/dev/null || true
        case "$_dm" in
            powersave|balance|performance|fast) DAILY_MODE_VAL="$_dm" ;;
        esac
    fi
}

enter_game_scene() {
    read_daily_sched
    if [ "$DAILY_SCHED_VAL" = "1" ] && [ "$SCENE_STATE" != "game" ]; then
        sh "$MODDIR/kfas_daily.sh" mode-game 2>/dev/null || true
        SCENE_STATE="game"
    fi
}

enter_daily_scene() {
    read_daily_sched
    if [ "$DAILY_SCHED_VAL" = "1" ] && { [ "$SCENE_STATE" = "game" ] || [ "$1" = "force" ]; }; then
        read_daily_mode
        sh "$MODDIR/kfas_daily.sh" mode-daily "$DAILY_MODE_VAL" 2>/dev/null || true
        SCENE_STATE="daily"
    fi
}

# Strictly exclude banking, payment, wallet, and critical system packages from daily assist.
is_daily_excluded() {
    case "$1" in
        android|com.android.systemui|com.android.settings|com.android.phone|\
        com.android.incallui|com.android.permissioncontroller|\
        com.android.packageinstaller|com.google.android.packageinstaller|\
        com.omarea.vtools|me.weishu.kernelsu|org.rouyashiki.yukisu|\
        *yukisu*|*kernelsu*|*magisk*|com.myagy.agent|com.foldagy.agent|\
        com.eg.android.AlipayGphone|com.unionpay*|cn.gov.pbc.*|\
        com.icbc*|com.ccb*|com.chinamworld.*|com.cmbchina*|com.abchina*|\
        com.boc*|com.psbc*|com.pingan*|com.citicbank*|com.spdb*|\
        com.cgbchina*|com.mybank*|com.webank*|com.cib.*|com.cebbank*|\
        com.hxb.*|com.cmbc.*|com.paypal.*|com.google.android.apps.walletnfcrel|\
        com.samsung.android.spay*|com.mipay.*|com.miui.tsmclient|\
        *bank*|*Bank*|*wallet*|*Wallet*|*alipay*|*Alipay*|*unionpay*|*UnionPay*|*payment*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

clear_pending() {
    PEND=""
    WANT_PKG=""
    WANT_FPS=""
    FAILS=0
    DELAY=""
    FIRST_PID=""
    LAST_PID=""
    FIRST_ERR=""
    WRITES=0
    CLEAN_PID=""
    CLEAN_FORCE=0
    CLEAN_ERR=""
    SYNC_REASON=""
}

kernel_enabled_state() {
    _kes=$(cat "$KFAS_ENABLE" 2>/dev/null)
    case "$_kes" in
        0|1) printf '%s\n' "$_kes" ;;
        *) printf 'unknown\n' ;;
    esac
}

kernel_target_pid() {
    _ktp=$(cat "$KFAS_TARGET" 2>/dev/null)
    _ktprc=$?
    if [ "$_ktprc" -ne 0 ]; then
        printf 'unknown\n'
        return
    fi
    _ktp=${_ktp%% *}
    case "$_ktp" in
        ''|*[!0-9]*) printf 'unknown\n' ;;
        *) printf '%s\n' "$_ktp" ;;
    esac
}

kernel_active_state() {
    _kas=$(awk '/^version=/ {
        for (i = 1; i <= NF; i++)
            if ($i ~ /^active=/) {
                sub(/^active=/, "", $i)
                print $i
                exit
            }
    }' "$KFAS_STATUS" 2>/dev/null)
    case "$_kas" in
        0|1) printf '%s\n' "$_kas" ;;
        *) printf 'unknown\n' ;;
    esac
}

kernel_game_attached() {
    [ "$(kernel_target_pid)" = "$1" ] || return 1
    [ "$(kernel_active_state)" = "1" ]
}

screen_query() {
    _sq=$(dumpsys power 2>/dev/null | awk '/mWakefulness=/{print; exit}')
    case "$_sq" in
        *mWakefulness=Awake*) printf 'on\n' ;;
        *mWakefulness=Asleep*|*mWakefulness=Dozing*) printf 'off\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

schedule_sync() {
    _ssr="$1"
    if [ "$PEND" = "cleanup" ]; then
        return
    fi
    if [ "$PEND" != "sync" ]; then
        PEND="sync"
        FAILS=0
        DELAY=""
        FIRST_PID=""
        LAST_PID=""
        FIRST_ERR=""
        WRITES=0
        CLEAN_PID=""
        CLEAN_FORCE=0
        CLEAN_ERR=""
    fi
    SYNC_REASON="$_ssr"
    if [ -n "$DELAY" ]; then
        return
    fi
    FAILS=$((FAILS + 1))
    if [ "$FAILS" -ge 5 ]; then
        if [ "$_ssr" != "focus_unknown" ]; then
            log_err "watcher: sync failed reason=$_ssr attempts=$FAILS"
        fi
        clear_pending
        return
    fi
    case "$FAILS" in
        1) DELAY=0.25 ;;
        2) DELAY=0.5 ;;
        3) DELAY=1 ;;
        4) DELAY=2 ;;
    esac
}

schedule_cleanup() {
    _scerr="$1"
    if [ "$PEND" != "cleanup" ]; then
        PEND="cleanup"
        FAILS=0
        DELAY=""
        CLEAN_ERR=""
        SYNC_REASON=""
        WANT_PKG=""
        WANT_FPS=""
        FIRST_PID=""
        LAST_PID=""
        FIRST_ERR=""
        WRITES=0
    fi
    if [ -z "$CLEAN_ERR" ] && [ -n "$_scerr" ]; then
        CLEAN_ERR="$_scerr"
    fi
    if [ -n "$DELAY" ]; then
        return
    fi
    FAILS=$((FAILS + 1))
    if [ "$FAILS" -ge 5 ]; then
        log_err "watcher: cleanup failed target=${CLEAN_PID:-unknown} attempts=$FAILS err=${CLEAN_ERR:-unknown}"
        clear_pending
        return
    fi
    case "$FAILS" in
        1) DELAY=0.25 ;;
        2) DELAY=0.5 ;;
        3) DELAY=1 ;;
        4) DELAY=2 ;;
    esac
}

try_clear_target() {
    _last_cleanup_err=""
    _tct=$(kernel_target_pid)
    case "$_tct" in
        unknown)
            CLEAN_FORCE=1
            _last_cleanup_err="target_unknown"
            return 1
            ;;
        0)
            return 0
            ;;
    esac
    if [ -n "$CLEAN_PID" ] && [ "$CLEAN_PID" != "$_tct" ]; then
        _last_cleanup_err="target_changed=$_tct"
        return 2
    fi
    if [ "$PEND" = "cleanup" ] && [ -z "$CLEAN_PID" ]; then
        _last_cleanup_err="target_without_snapshot=$_tct"
        return 2
    fi
    CLEAN_PID="$_tct"
    CLEAN_FORCE=1
    _twerr=$( { /system/bin/printf '0\n' > "$KFAS_TARGET"; } 2>&1 )
    _twrc=$?
    if [ "$_twrc" -ne 0 ]; then
        [ -n "$_twerr" ] || _twerr="write_rc=$_twrc"
        _last_cleanup_err="$_twerr"
        return 1
    fi
    _tafter=$(kernel_target_pid)
    case "$_tafter" in
        0)
            return 0
            ;;
        unknown)
            _last_cleanup_err="verify_unknown"
            return 1
            ;;
        *)
            if [ "$_tafter" = "$CLEAN_PID" ]; then
                _last_cleanup_err="not_cleared"
            else
                _last_cleanup_err="target_changed=$_tafter"
            fi
            return 1
            ;;
    esac
}

finish_detach() {
    if [ "$CLEAN_FORCE" = "1" ] || [ "$SCENE_STATE" = "game" ]; then
        enter_daily_scene force
    else
        enter_daily_scene
    fi
    if [ "$CUR_KIND" = "daily" ] && [ "$CUR_PID" != "0" ]; then
        _fd_err=""
        if [ ! -w "$KFAS_DAILY_PID" ]; then
            _fd_err="not_writable"
        else
            _fd_err=$( { /system/bin/printf '0\n' > "$KFAS_DAILY_PID"; } 2>&1 )
            _fd_rc=$?
            if [ "$_fd_rc" -eq 0 ]; then
                _fd_err=""
            elif [ -z "$_fd_err" ]; then
                _fd_err="write_rc=$_fd_rc"
            fi
        fi
        if [ -n "$_fd_err" ]; then
            log_err "watcher: daily detach failed pid=$CUR_PID pkg=$CUR_PKG err=$_fd_err"
            clear_pending
            return 1
        fi
    fi
    CUR_KIND=""
    CUR_PID="0"
    CUR_PKG=""
    clear_pending
}

detach_all() {
    if [ "$PEND" = "attach" ] || [ "$PEND" = "sync" ]; then
        clear_pending
    fi
    if [ "$PEND" = "cleanup" ]; then
        return 1
    fi
    try_clear_target
    _drc=$?
    if [ "$_drc" -eq 0 ]; then
        finish_detach || return 1
        return 0
    fi
    if [ "$_drc" -eq 2 ]; then
        clear_pending
        schedule_sync "target_changed"
        return 1
    fi
    schedule_cleanup "$_last_cleanup_err"
    return 1
}

cleanup_attempt() {
    [ "$PEND" = "cleanup" ] || return
    try_clear_target
    _carc=$?
    if [ "$_carc" -eq 0 ]; then
        finish_detach || return 1
        sync_foreground
        return
    fi
    if [ "$_carc" -eq 2 ]; then
        clear_pending
        sync_foreground
        return
    fi
    schedule_cleanup "$_last_cleanup_err"
}

fail_attach_attempt() {
    _fae="$1"
    if [ -z "$FIRST_ERR" ] && [ -n "$_fae" ]; then
        FIRST_ERR="$_fae"
    fi
    if [ -z "$FIRST_PID" ] && [ -n "$LAST_PID" ]; then
        FIRST_PID="$LAST_PID"
    fi
    FAILS=$((FAILS + 1))
    if [ "$FAILS" -ge 5 ]; then
        _flp="${LAST_PID:-0}"
        _fwrites="$WRITES"
        _flast="$LAST_PID"
        log_err "watcher: attach failed pkg=$WANT_PKG attempts=$FAILS writes=$WRITES first_pid=${FIRST_PID:-0} last_pid=$_flp err=${FIRST_ERR:-pidof_failed}"
        clear_pending
        _fat=$(kernel_target_pid)
        if [ "$_fwrites" -gt 0 ] && [ -n "$_flast" ] && [ "$_fat" = "$_flast" ]; then
            detach_all
        fi
        return
    fi
    case "$FAILS" in
        1) DELAY=0.25 ;;
        2) DELAY=0.5 ;;
        3) DELAY=1 ;;
        4) DELAY=2 ;;
    esac
}

start_attach() {
    [ "$PEND" = "cleanup" ] && return
    PEND="attach"
    WANT_PKG="$1"
    WANT_FPS="$2"
    FAILS=0
    DELAY=""
    FIRST_PID=""
    LAST_PID=""
    FIRST_ERR=""
    WRITES=0
    CLEAN_PID=""
    CLEAN_FORCE=0
    CLEAN_ERR=""
    attach_attempt
}

attach_attempt() {
    [ "$PEND" = "attach" ] || return
    _a_screen=$(screen_query)
    SCREEN="$_a_screen"
    if [ "$_a_screen" = "off" ]; then
        detach_all
        return
    fi
    if [ "$_a_screen" != "on" ]; then
        schedule_sync "screen_unknown"
        return
    fi
    _a_fg=$(query_focused_pkg)
    if [ -z "$_a_fg" ]; then
        schedule_sync "focus_unknown"
        return
    fi
    FG="$_a_fg"
    LAST_PKG="$_a_fg"
    if [ "$_a_fg" != "$WANT_PKG" ]; then
        clear_pending
        sync_foreground
        return
    fi
    _a_en=$(kernel_enabled_state)
    case "$_a_en" in
        0)
            clear_pending
            return
            ;;
        unknown)
            schedule_sync "enable_unknown"
            return
            ;;
    esac
    _a_tgt=$(kernel_target_pid)
    case "$_a_tgt" in
        unknown)
            schedule_sync "target_unknown"
            return
            ;;
        0)
            ;;
        *)
            if [ -z "$LAST_PID" ] || [ "$_a_tgt" != "$LAST_PID" ]; then
                schedule_sync "target_changed"
                return
            fi
            ;;
    esac
    _a_pid=$(pidof "$WANT_PKG" 2>/dev/null | awk '{print $1}')
    if [ -z "$_a_pid" ]; then
        fail_attach_attempt ""
        return
    fi
    LAST_PID="$_a_pid"
    _a_werr=$( { /system/bin/printf '%s %s\n' "$_a_pid" "$WANT_FPS" > "$KFAS_TARGET"; } 2>&1 )
    _a_wrc=$?
    WRITES=$((WRITES + 1))
    if [ "$_a_wrc" -ne 0 ]; then
        [ -n "$_a_werr" ] || _a_werr="write_rc=$_a_wrc"
        fail_attach_attempt "$_a_werr"
        return
    fi
    _a_tgt2=$(kernel_target_pid)
    _a_act=$(kernel_active_state)
    if [ "$_a_tgt2" = "$_a_pid" ] && [ "$_a_act" = "1" ]; then
        enter_game_scene
        CUR_KIND="game"
        CUR_PKG="$WANT_PKG"
        CUR_PID="$_a_pid"
        clear_pending
        return
    fi
    fail_attach_attempt "verify_target=$_a_tgt2,active=$_a_act"
}

attach_daily() {
    _dpkg="$1"
    [ -n "$_dpkg" ] || return
    [ -w "$KFAS_DAILY_PID" ] || return
    read_daily_enable
    if [ "$DAILY_EN_VAL" != "1" ] || is_daily_excluded "$_dpkg"; then
        if [ "$CUR_KIND" = "daily" ] && [ "$CUR_PID" != "0" ]; then
            if /system/bin/printf '0\n' > "$KFAS_DAILY_PID" 2>/dev/null; then
                CUR_KIND=""
                CUR_PID="0"
                CUR_PKG=""
            fi
        fi
        return
    fi
    _dpid=$(pidof "$_dpkg" 2>/dev/null | awk '{print $1}')
    [ -n "$_dpid" ] || return
    if [ "$CUR_KIND" = "daily" ] && [ "$CUR_PID" = "$_dpid" ]; then
        return
    fi
    if /system/bin/printf '%s\n' "$_dpid" > "$KFAS_DAILY_PID" 2>/dev/null; then
        CUR_KIND="daily"
        CUR_PKG="$_dpkg"
        CUR_PID="$_dpid"
    fi
}

sync_foreground() {
    if [ "$PEND" = "cleanup" ] || [ "$PEND" = "attach" ]; then
        return
    fi
    _s_screen=$(screen_query)
    SCREEN="$_s_screen"
    if [ "$_s_screen" = "off" ]; then
        if [ "$PEND" = "sync" ]; then
            clear_pending
        fi
        FG=""
        detach_all
        return
    fi
    if [ "$_s_screen" != "on" ]; then
        schedule_sync "screen_unknown"
        return
    fi
    _s_fg=$(query_focused_pkg)
    if [ -z "$_s_fg" ]; then
        schedule_sync "focus_unknown"
        return
    fi
    FG="$_s_fg"
    LAST_PKG="$_s_fg"
    _s_tgt=$(kernel_target_pid)
    if [ "$_s_tgt" = "unknown" ]; then
        schedule_sync "target_unknown"
        return
    fi
    lookup_game_fps "$_s_fg"
    if [ -n "$FOUND_FPS" ]; then
        _s_en=$(kernel_enabled_state)
        case "$_s_en" in
            0)
                if [ "$PEND" = "sync" ]; then
                    clear_pending
                fi
                if [ "$CUR_KIND" != "" ] || [ "$_s_tgt" != "0" ]; then
                    detach_all
                fi
                return
                ;;
            unknown)
                schedule_sync "enable_unknown"
                return
                ;;
        esac
        _s_act="0"
        if [ "$_s_tgt" != "0" ]; then
            _s_act=$(kernel_active_state)
            if [ "$_s_act" = "unknown" ]; then
                schedule_sync "active_unknown"
                return
            fi
        fi
        if [ "$CUR_KIND" = "game" ] && [ "$CUR_PKG" = "$_s_fg" ] && \
           [ "$CUR_PID" != "0" ] && [ -d "/proc/$CUR_PID" ] && \
           [ "$_s_tgt" = "$CUR_PID" ] && [ "$_s_act" = "1" ]; then
            if [ "$SCENE_STATE" != "game" ]; then
                enter_game_scene
            fi
            if [ "$PEND" = "sync" ]; then
                clear_pending
            fi
            return
        fi
        if [ "$_s_tgt" != "0" ] && [ "$_s_act" = "1" ]; then
            _s_pids=$(pidof "$_s_fg" 2>/dev/null)
            case " $_s_pids " in
                *" $_s_tgt "*)
                    if [ "$CUR_KIND" = "daily" ] && [ "$CUR_PID" != "0" ]; then
                        [ -w "$KFAS_DAILY_PID" ] && /system/bin/printf '0\n' > "$KFAS_DAILY_PID" 2>/dev/null
                    fi
                    CUR_KIND="game"
                    CUR_PKG="$_s_fg"
                    CUR_PID="$_s_tgt"
                    enter_game_scene
                    if [ "$PEND" = "sync" ]; then
                        clear_pending
                    fi
                    return
                    ;;
            esac
        fi
        if [ "$CUR_KIND" != "" ] || [ "$_s_tgt" != "0" ]; then
            detach_all || return 1
            if [ "$PEND" = "cleanup" ] || [ "$PEND" = "sync" ]; then
                return
            fi
        fi
        start_attach "$_s_fg" "$FOUND_FPS"
        return
    fi
    if [ "$CUR_KIND" = "game" ] || [ "$_s_tgt" != "0" ]; then
        detach_all || return 1
        if [ "$PEND" = "cleanup" ] || [ "$PEND" = "sync" ]; then
            return
        fi
    fi
    if [ "$PEND" = "sync" ]; then
        clear_pending
    fi
    attach_daily "$_s_fg"
}

run_pending() {
    case "$PEND" in
        attach) attach_attempt ;;
        sync) sync_foreground ;;
        cleanup) cleanup_attempt ;;
    esac
}

dispatch_event() {
    _ev="$1"
    case "$_ev" in
        *screen_toggled*:*0*)
            SCREEN="off"
            FG=""
            if [ "$PEND" = "attach" ] || [ "$PEND" = "sync" ]; then
                clear_pending
            fi
            if [ "$PEND" != "cleanup" ]; then
                detach_all
            fi
            ;;
        *screen_toggled*:*1*)
            SCREEN="on"
            sync_foreground
            ;;
        *wm_set_resumed_activity*:*|*wm_resumed_activity*:*)
            _epkg=""
            case "$_ev" in
                *'['*','*'/'*)
                    _etmp=${_ev#*'['}
                    _etmp=${_etmp%%/*}
                    _epkg=${_etmp##*,}
                    case "$_epkg" in
                        ''|*[!a-zA-Z0-9._-]*) _epkg="" ;;
                    esac
                    ;;
            esac
            [ -n "$_epkg" ] || return
            LAST_PKG="$_epkg"
            if [ "$SCREEN" = "off" ]; then
                return
            fi
            if [ "$PEND" = "cleanup" ]; then
                return
            fi
            if [ "$PEND" = "attach" ]; then
                if [ "$WANT_PKG" = "$_epkg" ]; then
                    return
                fi
                clear_pending
            fi
            sync_foreground
            ;;
    esac
}

query_focused_pkg() {
    _qf=$(dumpsys window displays 2>/dev/null | awk '
        /mCurrentFocus/ {
            found = 1
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^[a-zA-Z0-9._-]+\//) {
                    sub(/\/.*/, "", $i)
                    print $i
                    exit
                }
            }
        }
        END { if (!found) print "__QF_NO_FOCUS_LINE__" }')
    if [ "$_qf" = "__QF_NO_FOCUS_LINE__" ]; then
        _qf=$(dumpsys window 2>/dev/null | awk '
            /mCurrentFocus/ {
                found = 1
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^[a-zA-Z0-9._-]+\//) {
                        sub(/\/.*/, "", $i)
                        print $i
                        exit
                    }
                }
            }
            END { if (!found) print "__QF_NO_FOCUS_LINE__" }')
    fi
    if [ "$_qf" = "__QF_NO_FOCUS_LINE__" ]; then
        _qf=$(dumpsys activity activities 2>/dev/null | awk '
            /mResumedActivity|topResumedActivity|ResumedActivity/ {
                found = 1
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^[a-zA-Z0-9._-]+\//) {
                        sub(/\/.*/, "", $i)
                        print $i
                        exit
                    }
                }
            }
            END { if (!found) print "__QF_NO_FOCUS_LINE__" }')
    fi
    if [ "$_qf" = "__QF_NO_FOCUS_LINE__" ]; then
        _qf=$(dumpsys activity top 2>/dev/null | awk '
            /^[ \t]*ACTIVITY / {
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^[a-zA-Z0-9._-]+\//) {
                        sub(/\/.*/, "", $i)
                        print $i
                        exit
                    }
                }
            }')
    fi
    if [ "$_qf" = "__QF_NO_FOCUS_LINE__" ]; then
        _qf=""
    fi
    printf '%s\n' "$_qf"
}

make_event_fifo() {
    for d in /dev /data/local/tmp; do
        f="$d/.kfas_ev_$$"
        rm -f "$f" 2>/dev/null
        if mkfifo -m 600 "$f" 2>/dev/null; then
            FIFO="$f"
            return 0
        fi
    done
    return 1
}

while true; do
    if [ "$WATCHER_LOCKED" = "0" ]; then
        acquire_watcher_lock
        _watcher_lock_rc=$?
        if [ "$_watcher_lock_rc" = "1" ]; then
            exit 0
        fi
        if [ "$_watcher_lock_rc" != "0" ]; then
            if [ -n "$WATCHER_LOCK_ERROR" ]; then
                log_err "watcher: failed to acquire single-instance lock (rc=$_watcher_lock_rc): $WATCHER_LOCK_ERROR"
            else
                log_err "watcher: failed to acquire single-instance lock (rc=$_watcher_lock_rc)"
            fi
            exit 1
        fi
        WATCHER_LOCKED=1
        printf '%s\n' "$$" > "$WATCHER_PID_FILE" 2>/dev/null || log_err "watcher: failed to write pid file"
    fi
    [ -d "$KFAS_DIR" ] || { sleep 5; continue; }

    if ! make_event_fifo; then
        sleep 5
        continue
    fi

    logcat -b events -v brief -T 1 -s \
        wm_set_resumed_activity:I \
        wm_resumed_activity:I \
        screen_toggled:I > "$FIFO" 2>/dev/null 9>&- &
    LPID=$!

    exec 3<"$FIFO"
    sync_foreground

    while :; do
        line=""
        if [ -n "$DELAY" ]; then
            IFS= read -r -t "$DELAY" line <&3
        else
            IFS= read -r line <&3
        fi
        _rrc=$?
        case "$_rrc" in
            0)
                dispatch_event "$line"
                ;;
            142)
                [ -n "$DELAY" ] || break
                DELAY=""
                run_pending
                ;;
            *)
                break
                ;;
        esac
    done
    exec 3<&-

    clear_pending

    if [ -n "$LPID" ]; then
        kill "$LPID" 2>/dev/null || true
        wait "$LPID" 2>/dev/null || true
        LPID=""
    fi
    rm -f "$FIFO" 2>/dev/null || true
    FIFO=""

    sleep 2
done
