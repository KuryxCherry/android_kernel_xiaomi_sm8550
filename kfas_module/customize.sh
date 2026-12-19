#!/system/bin/sh
MODVER=$(grep '^version=' "$MODPATH/module.prop" 2>/dev/null | cut -d= -f2)
ui_print "- Installing KFAS Controller ${MODVER:-v1.6.4} (Game KFAS + 4-Mode Daily Scheduler + WebUI)"

# KernelSU hot install: replace the active module and run hotinstall.sh immediately.
# Older installers ignore these variables and fall back to the normal reboot flow.
export MODULE_HOT_INSTALL_REQUEST=true
export MODULE_HOT_RUN_SCRIPT=hotinstall.sh

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/kfas_ctl.sh" 0 0 0755
set_perm "$MODPATH/kfas_daily.sh" 0 0 0755
set_perm "$MODPATH/kfas_resolve_probes.sh" 0 0 0755
set_perm "$MODPATH/kfas_reload.sh" 0 0 0755
set_perm "$MODPATH/hotinstall.sh" 0 0 0755
set_perm "$MODPATH/kfas_watcher.sh" 0 0 0755
if [ -d /sys/kernel/kfas ]; then
    ui_print "- Detected KFAS kernel interface (/sys/kernel/kfas)"
else
    ui_print "! Note: Flash a KFAS-enabled kernel for /sys/kernel/kfas to activate"
fi
