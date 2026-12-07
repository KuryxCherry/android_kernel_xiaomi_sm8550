#!/system/bin/sh
MODDIR="${0%/*}"
KFAS_DIR="/sys/kernel/kfas"
USER_DIR="/sdcard/Android/kfas"
ERRLOG="$USER_DIR/kfas_error.log"

# 1. Wait for boot completion & storage mount
until [ "$(getprop sys.boot_completed)" = "1" ] && [ -d /sdcard/Android ]; do
    sleep 2
done

# Wait for Qualcomm post-boot script to finish before applying daily scheduling
_pb_tries=0
while [ "$(getprop vendor.post_boot.parsed)" != "1" ] && [ "$_pb_tries" -lt 30 ]; do
    _pb_tries=$((_pb_tries + 1))
    sleep 1
done

mkdir -p "$USER_DIR"
[ -f "$USER_DIR/games.conf" ] || cp -af "$MODDIR/games.conf" "$USER_DIR/games.conf"

# Apply integrated daily scheduling (defaults to enabled + powersave if not set in tuning.conf)
DS_VAL="1"
DM_VAL="powersave"
if [ -r "$USER_DIR/tuning.conf" ]; then
    _ds=$(awk '$1 == "daily_sched" { v = $2 } END { print v }' "$USER_DIR/tuning.conf" 2>/dev/null)
    [ "$_ds" = "0" ] && DS_VAL="0"
    _dm=$(awk '$1 == "daily_mode" { v = $2 } END { print v }' "$USER_DIR/tuning.conf" 2>/dev/null)
    case "$_dm" in
        powersave|balance|performance|fast) DM_VAL="$_dm" ;;
    esac
fi
printf '%s\n' "$DS_VAL" > /dev/.kfas_daily_sched 2>/dev/null || true
printf '%s\n' "$DM_VAL" > /dev/.kfas_daily_mode 2>/dev/null || true
if [ "$DS_VAL" = "1" ]; then
    sh "$MODDIR/kfas_daily.sh" apply-base "$DM_VAL" >/dev/null 2>>"$ERRLOG" || true
fi

if [ ! -d "$KFAS_DIR" ]; then
    echo "[$(date '+%m-%d %H:%M:%S')] KFAS sysfs (/sys/kernel/kfas) not present" >> "$ERRLOG"
    exit 0
fi

# 2. Configure libgui.so uprobe offsets dynamically (log errors only)
if ! sh "$MODDIR/kfas_resolve_probes.sh" >/dev/null 2>>"$ERRLOG"; then
    echo "[$(date '+%m-%d %H:%M:%S')] kfas_resolve_probes.sh failed" >> "$ERRLOG"
fi

# 3. Replay saved game tuning first, then strictly enforce daily_enable=0 on
#    every boot so non-game daily apps stay 100% on native WALT unless opted in
#    for the current boot session.
sh "$MODDIR/kfas_ctl.sh" apply-saved >/dev/null 2>>"$ERRLOG"
[ -w "$KFAS_DIR/daily_enable" ] && echo 0 > "$KFAS_DIR/daily_enable" 2>/dev/null

# 4. Ensure single watcher instance detached in its own session
wpids=$(ps -ef 2>/dev/null | awk '$NF ~ /kfas_watcher\.sh$/ {print $2}')
for p in $wpids; do
    [ "$p" != "$$" ] && [ "$p" != "$PPID" ] || continue
    for c in $(ps -ef 2>/dev/null | awk -v pp="$p" '$3 == pp {print $2}'); do
        kill "$c" 2>/dev/null || true
    done
    kill "$p" 2>/dev/null || true
done
sleep 0.2
for p in $(ps -ef 2>/dev/null | awk '$NF ~ /kfas_watcher\.sh$/ {print $2}'); do
    [ "$p" != "$$" ] && [ "$p" != "$PPID" ] && kill -9 "$p" 2>/dev/null || true
done
rm -f /dev/.kfas_ev_* /data/local/tmp/.kfas_ev_* /dev/.kfas_cfg_* /data/local/tmp/.kfas_cfg_* 2>/dev/null || true
setsid sh "$MODDIR/kfas_watcher.sh" </dev/null >/dev/null 2>&1 &
