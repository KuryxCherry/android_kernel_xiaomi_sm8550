#!/system/bin/sh
MODDIR="${0%/*}"
wpids=$(ps -ef 2>/dev/null | awk '$NF ~ /kfas_watcher\.sh$/ {print $2}')
for p in $wpids; do
    kill "$p" 2>/dev/null || true
done
[ -w /sys/kernel/kfas/target ] && echo 0 > /sys/kernel/kfas/target 2>/dev/null
[ -w /sys/kernel/kfas/daily_pid ] && echo 0 > /sys/kernel/kfas/daily_pid 2>/dev/null
sh "$MODDIR/kfas_daily.sh" restore 2>/dev/null || true
rm -f /dev/.kfas_daily_sched /dev/.kfas_daily_mode 2>/dev/null || true
rm -rf /sdcard/Android/kfas
