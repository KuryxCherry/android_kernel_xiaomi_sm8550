#!/system/bin/sh
# Event-driven zero-poll foreground watcher for KFAS (Game Mode + Daily App Thread Assist).
# Sleeps at 0% CPU inside logcat -b events until top activity or screen state changes.
# Logs errors only to keep storage I/O at zero during normal operation.

MODDIR="${0%/*}"
CFG="/sdcard/Android/kfas/games.conf"
KFAS_DIR="/sys/kernel/kfas"
KFAS_TARGET="$KFAS_DIR/target"
KFAS_DAILY_PID="$KFAS_DIR/daily_pid"
KFAS_DAILY_EN="$KFAS_DIR/daily_enable"
DAILY_SCHED_FLAG="/dev/.kfas_daily_sched"
DAILY_MODE_FLAG="/dev/.kfas_daily_mode"
ERRLOG="/sdcard/Android/kfas/kfas_error.log"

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

cleanup_watcher() {
    [ -n "$LPID" ] && kill "$LPID" 2>/dev/null
    [ -n "$FIFO" ] && rm -f "$FIFO" 2>/dev/null
    [ -n "$CFG_STAMP" ] && rm -f "$CFG_STAMP" 2>/dev/null
    exit 0
}
trap cleanup_watcher INT TERM HUP EXIT

log_err() {
    [ -d /sdcard/Android/kfas ] && echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$ERRLOG" 2>/dev/null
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
    if [ "$DAILY_SCHED_VAL" = "1" ] && [ "$SCENE_STATE" = "game" ]; then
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

detach_all() {
    if [ "$CUR_KIND" = "game" ] && [ "$CUR_PID" != "0" ]; then
        echo 0 > "$KFAS_TARGET" 2>/dev/null
        enter_daily_scene
    elif [ "$CUR_KIND" = "daily" ] && [ "$CUR_PID" != "0" ]; then
        [ -w "$KFAS_DAILY_PID" ] && echo 0 > "$KFAS_DAILY_PID" 2>/dev/null
    fi
    CUR_KIND=""
    CUR_PID="0"
    CUR_PKG=""
}

wait_pid() {
    pkg="$1"
    tries=0
    while [ "$tries" -lt 8 ]; do
        pid=$(pidof "$pkg" 2>/dev/null | awk '{print $1}')
        if [ -n "$pid" ]; then
            printf '%s\n' "$pid"
            return 0
        fi
        tries=$((tries + 1))
        sleep 0.25
    done
    return 1
}

attach_game() {
    pkg="$1"
    fps="$2"
    [ "$CUR_KIND" = "daily" ] && detach_all
    pid=$(wait_pid "$pkg") || { log_err "watcher: pidof failed for $pkg"; return; }

    if [ "$CUR_KIND" = "game" ] && [ "$pid" = "$CUR_PID" ]; then
        return
    fi

    enter_game_scene
    if echo "$pid $fps" > "$KFAS_TARGET" 2>/dev/null; then
        CUR_KIND="game"
        CUR_PKG="$pkg"
        CUR_PID="$pid"
    else
        log_err "watcher: attach failed pkg=$pkg pid=$pid fps=$fps"
    fi
}

attach_daily() {
    pkg="$1"
    [ "$CUR_KIND" = "game" ] && detach_all
    [ -w "$KFAS_DAILY_PID" ] || { detach_all; return; }
    read_daily_enable
    [ "$DAILY_EN_VAL" = "1" ] || { detach_all; return; }

    if is_daily_excluded "$pkg"; then
        detach_all
        return
    fi

    pid=$(wait_pid "$pkg") || return
    if [ "$CUR_KIND" = "daily" ] && [ "$pid" = "$CUR_PID" ]; then
        return
    fi

    if echo "$pid" > "$KFAS_DAILY_PID" 2>/dev/null; then
        CUR_KIND="daily"
        CUR_PKG="$pkg"
        CUR_PID="$pid"
    fi
}

handle_pkg() {
    pkg="$1"
    [ -n "$pkg" ] || return
    [ "$pkg" = "$CUR_PKG" ] && [ "$CUR_PID" != "0" ] && [ -d "/proc/$CUR_PID" ] && return

    lookup_game_fps "$pkg"
    if [ -n "$FOUND_FPS" ]; then
        attach_game "$pkg" "$FOUND_FPS"
    else
        [ "$CUR_KIND" = "game" ] && detach_all
        read_daily_enable
        if [ "$DAILY_EN_VAL" != "1" ]; then
            [ "$CUR_PID" != "0" ] && detach_all
            return
        fi
        attach_daily "$pkg"
    fi
}

query_focused_pkg() {
    pkg=$(dumpsys window displays 2>/dev/null | awk '
        /mCurrentFocus=Window\{/ {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^[a-zA-Z0-9._-]+\//) {
                    sub(/\/.*/, "", $i)
                    print $i
                    exit
                }
            }
        }')
    if [ -z "$pkg" ]; then
        pkg=$(dumpsys activity activities 2>/dev/null | awk '
            /mResumedActivity|topResumedActivity/ {
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^[a-zA-Z0-9._-]+\//) {
                        sub(/\/.*/, "", $i)
                        print $i
                        exit
                    }
                }
            }')
    fi
    printf '%s\n' "$pkg"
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
    [ -d "$KFAS_DIR" ] || { sleep 5; continue; }

    if ! make_event_fifo; then
        sleep 5
        continue
    fi

    logcat -b events -v brief -T 1 -s \
        wm_set_resumed_activity:I \
        wm_resumed_activity:I \
        screen_toggled:I > "$FIFO" 2>/dev/null &
    LPID=$!

    while IFS= read -r line; do
        case "$line" in
            *screen_toggled*:*0*)
                detach_all
                ;;
            *screen_toggled*:*1*)
                if [ "$CUR_PID" = "0" ]; then
                    if [ -n "$LAST_PKG" ]; then
                        pkg="$LAST_PKG"
                    else
                        pkg=$(query_focused_pkg)
                        [ -n "$pkg" ] && LAST_PKG="$pkg"
                    fi
                    [ -n "$pkg" ] && handle_pkg "$pkg"
                fi
                ;;
            *wm_set_resumed_activity*:*|*wm_resumed_activity*:*)
                # Format: I/wm_set_resumed_activity( 2007): [0,com.pkg/.Activity,...]
                case "$line" in
                    *'['*','*'/'*)
                        _tmp=${line#*'['}
                        _tmp=${_tmp%%/*}
                        pkg=${_tmp##*,}
                        case "$pkg" in
                            ''|*[!a-zA-Z0-9._-]*) pkg="" ;;
                        esac
                        ;;
                    *) pkg="" ;;
                esac
                if [ -n "$pkg" ]; then
                    LAST_PKG="$pkg"
                    handle_pkg "$pkg"
                fi
                ;;
        esac
    done < "$FIFO"

    if [ -n "$LPID" ]; then
        kill "$LPID" 2>/dev/null || true
        wait "$LPID" 2>/dev/null || true
        LPID=""
    fi
    rm -f "$FIFO" 2>/dev/null || true
    FIFO=""

    sleep 2
done
