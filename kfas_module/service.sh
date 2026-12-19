#!/system/bin/sh
MODDIR="${0%/*}"

# 1. Wait for boot completion & storage mount
until [ "$(getprop sys.boot_completed)" = "1" ] && [ -d /sdcard/Android ]; do
    sleep 2
done

# Wait for Qualcomm post-boot script to finish before applying runtime settings
_pb_tries=0
while [ "$(getprop vendor.post_boot.parsed)" != "1" ] && [ "$_pb_tries" -lt 30 ]; do
    _pb_tries=$((_pb_tries + 1))
    sleep 1
done

sh "$MODDIR/kfas_reload.sh" boot
