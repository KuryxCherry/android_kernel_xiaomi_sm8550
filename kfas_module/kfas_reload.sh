#!/system/bin/sh
# Reapply KFAS module runtime settings without rebooting.

MODDIR="${0%/*}"
MODE="$1"
KFAS_DIR="/sys/kernel/kfas"
USER_DIR="/sdcard/Android/kfas"
ERRLOG="$USER_DIR/kfas_error.log"
TUNING_CONF="$USER_DIR/tuning.conf"
LOCK_DIR="/dev/.kfas_reload.lock"
WATCHER_STOPPED=0
WARNINGS=0
ERRORS=""
LOCK_HELD=0

case "$MODE" in
    boot|hot) ;;
    *) echo "usage: kfas_reload.sh <boot|hot>" >&2; exit 2 ;;
esac

log_error() {
    mkdir -p "$USER_DIR" 2>/dev/null || true
    printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$ERRLOG" 2>/dev/null || true
}

note_warning() {
    WARNINGS=1
    if [ -z "$ERRORS" ]; then
        ERRORS="$1"
    else
        ERRORS="$ERRORS; $1"
    fi
    log_error "$1"
}

lock_acquire() {
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || { rm -rf "$LOCK_DIR" 2>/dev/null; return 1; }
        LOCK_HELD=1
        return 0
    fi
    _rlpid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    if [ -z "$_rlpid" ]; then
        sleep 0.1
        _rlpid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    fi
    if [ -n "$_rlpid" ] && kill -0 "$_rlpid" 2>/dev/null; then
        _rlcmd=$(tr '\0' ' ' < "/proc/$_rlpid/cmdline" 2>/dev/null)
        case "$_rlcmd" in
            *kfas_reload.sh*|*kfas_ctl.sh*) return 1 ;;
        esac
    fi
    rm -rf "$LOCK_DIR" 2>/dev/null
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || { rm -rf "$LOCK_DIR" 2>/dev/null; return 1; }
        LOCK_HELD=1
        return 0
    fi
    return 1
}

lock_release() {
    if [ "$LOCK_HELD" = "1" ]; then
        _rlpid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
        [ "$_rlpid" = "$$" ] && rm -rf "$LOCK_DIR" 2>/dev/null
        LOCK_HELD=0
    fi
}

cleanup_reload() {
    _code=$?
    if [ "$WATCHER_STOPPED" = "1" ]; then
        if KFAS_INTERNAL_LOCK=1 sh "$MODDIR/kfas_ctl.sh" start-watcher >/dev/null 2>&1; then
            WATCHER_STOPPED=0
        else
            log_error "failed to restore kfas_watcher.sh during $MODE reload cleanup"
        fi
    fi
    lock_release
    trap - EXIT INT TERM HUP
    exit "$_code"
}

trap 'exit 1' INT TERM HUP
lock_acquire || { echo "KFAS reload already in progress" >&2; exit 1; }
trap cleanup_reload EXIT
export KFAS_INTERNAL_LOCK=1

mkdir -p "$USER_DIR" || { echo "failed to create $USER_DIR" >&2; exit 1; }
[ -f "$USER_DIR/games.conf" ] || cp -af "$MODDIR/games.conf" "$USER_DIR/games.conf"

DS_VAL="1"
DM_VAL="powersave"
if [ -r "$TUNING_CONF" ]; then
    _ds=$(awk '$1 == "daily_sched" { v = $2 } END { print v }' "$TUNING_CONF" 2>/dev/null)
    [ "$_ds" = "0" ] && DS_VAL="0"
    _dm=$(awk '$1 == "daily_mode" { v = $2 } END { print v }' "$TUNING_CONF" 2>/dev/null)
    case "$_dm" in
        powersave|balance|performance|fast) DM_VAL="$_dm" ;;
    esac
fi

printf '%s\n' "$DS_VAL" > /dev/.kfas_daily_sched 2>/dev/null || true
printf '%s\n' "$DM_VAL" > /dev/.kfas_daily_mode 2>/dev/null || true

if [ "$MODE" = "boot" ]; then
    # Preserve the original boot behavior on kernels without the KFAS interface:
    # initialize user config and daily baseline, log the missing sysfs, then exit cleanly.
    if [ "$DS_VAL" = "1" ]; then
        sh "$MODDIR/kfas_daily.sh" apply-base "$DM_VAL" >/dev/null 2>>"$ERRLOG" || true
    fi
    if [ ! -d "$KFAS_DIR" ]; then
        log_error "KFAS sysfs (/sys/kernel/kfas) not present"
        exit 0
    fi
else
    if [ ! -d "$KFAS_DIR" ]; then
        log_error "KFAS sysfs (/sys/kernel/kfas) not present"
        echo "KFAS kernel interface (/sys/kernel/kfas) is not active." >&2
        exit 1
    fi
fi

if ! sh "$MODDIR/kfas_ctl.sh" stop-watcher >/dev/null; then
    note_warning "failed to stop kfas_watcher.sh during $MODE reload"
    echo "failed to stop existing kfas_watcher.sh" >&2
    exit 1
fi
WATCHER_STOPPED=1

if [ "$MODE" = "hot" ] && [ "$DS_VAL" = "1" ]; then
    if ! sh "$MODDIR/kfas_daily.sh" apply-base "$DM_VAL" >/dev/null 2>>"$ERRLOG"; then
        note_warning "kfas_daily.sh apply-base failed during hot reload"
    fi
fi

if ! sh "$MODDIR/kfas_resolve_probes.sh" >/dev/null 2>>"$ERRLOG"; then
    note_warning "kfas_resolve_probes.sh failed during $MODE reload"
fi

if ! sh "$MODDIR/kfas_ctl.sh" apply-saved >/dev/null 2>>"$ERRLOG"; then
    note_warning "kfas_ctl.sh apply-saved failed during $MODE reload"
fi

if [ "$MODE" = "boot" ] && [ -w "$KFAS_DIR/daily_enable" ]; then
    printf '0\n' > "$KFAS_DIR/daily_enable" 2>/dev/null || true
fi

if ! sh "$MODDIR/kfas_ctl.sh" start-watcher >/dev/null; then
    note_warning "failed to start kfas_watcher.sh during $MODE reload"
    echo "failed to start kfas_watcher.sh; check $ERRLOG" >&2
    exit 1
fi
WATCHER_STOPPED=0

if [ "$WARNINGS" = "1" ]; then
    if [ "$MODE" = "hot" ]; then
        echo "KFAS hot reload failed: $ERRORS" >&2
        exit 1
    fi
    exit 0
fi

if [ "$MODE" = "hot" ]; then
    echo "KFAS runtime reloaded."
fi
exit 0
