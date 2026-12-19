#!/system/bin/sh
# Executed by KernelSU after a hot install replaces the active module directory.
MODDIR="${0%/*}"
[ -f "$MODDIR/kfas_reload.sh" ] || MODDIR="/data/adb/modules/kfas_ctrl"

if sh "$MODDIR/kfas_reload.sh" hot; then
    echo "KFAS Controller hot-installed and reloaded."
    exit 0
fi

echo "KFAS Controller installed, but runtime hot reload failed. Reboot or use the WebUI hot-reload button." >&2
exit 1
