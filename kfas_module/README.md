# KFAS Controller (`kfas_ctrl` · KernelSU Module)

配套本仓库内置内核驱动 `drivers/kfas/`（Kernel Frame-Aware Scheduler）的独立用户态游戏控制模块，不参与内核编译，**不接管 Scene、不改动系统分区挂载、不修改 PowerHAL 或全局日用 WALT/core_ctl/cgroup 参数**。

## 设计边界
- **游戏与日用严格隔离**：默认仅对 `/sdcard/Android/kfas/games.conf` 名单内的游戏启用帧感知控帧与游戏线程精准放核；非游戏日常应用 100% 交还原生系统与 WALT 调度（`daily_enable` 默认关闭）。
- **独立控制**：档位、名单与开关全部由内置 KernelSU WebUI 直接管理，不依赖或桥接 Scene `powercfg`。

## 功能组成
- **`kfas_watcher.sh`**：基于单条 `logcat -b events` 流的前台事件哨兵（零轮询 + 内存名单缓存 + 纯 shell 解析），日常非游戏切换零子进程派生、零存储读取，按游戏名单自动挂载/卸载 KFAS 帧感知会话，息屏自动释放。
- **`kfas_resolve_probes.sh`**：开机动态解析本机 `/system/lib64/libgui.so` 的 `Surface::hook_queueBuffer` 与 `Surface::hook_dequeueBuffer` ELF 偏移并写入 `/sys/kernel/kfas/probes`，系统升级无需重编内核。
- **`kfas_ctl.sh` & `webroot/`**：KernelSU Manager 原生三栏极简纯管理 WebUI（`控制` · `游戏` · `设置`），支持工作档位与功能开关控制、游戏名单及目标帧率管理、分档参数调优持久化及内核 `/proc/sys/walt/sched_bg_prio_filter` 阈值调节。

## 打包与刷入
可直接使用本目录下随版本同步更新的 `kfas_ctrl-v1.3.5.zip` 在 KernelSU Manager 中安装并重启生效；若自行重新打包，请将本目录内除 `*.zip` 外的全部文件打包为 zip（根目录包含 `module.prop`）。
