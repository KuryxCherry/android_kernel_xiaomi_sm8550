# KFAS & Daily Scheduler (`kfas_ctrl` v2.0.0)

单模块整合 SM8550 日用用户层调度与内核 KFAS 游戏帧感知调度：

- **零常驻挂载**：不设 `system/` 目录，按需瞬时只读绑定并重启 `vendor.power-hal-aidl` 后立即卸载，全机 `/proc/*/mountinfo` 保持 0 残留。
- **日用 4 档位热切**：支持 `stock`（原厂直通）、`powersave`（深度续航）、`balance`（默认均衡）、`performance`（性能），通过 WebUI 或 `kfas_ctl.sh daily-profile <档位>` 实时切换并持久化。
- **游戏 ↔ 日用自动交接**：进入白名单游戏自动解除日用底频上限与保守预测限制，确保 KFAS 游戏 FreqQoS 全量程可控；退出游戏或息屏立即恢复日用护栏。
- **零轮询事件监听**：复用单条 `logcat -b events` 流，无额外常驻守护进程。
- **内核协同接口**：WebUI 设置页可直接调节 `/proc/sys/walt/sched_bg_prio_filter`（默认 `130`，写 `0` 关闭）。
