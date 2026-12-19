# KFAS Controller (`kfas_ctrl` · KernelSU Module)

配套内核内置驱动 `drivers/kfas/`（Kernel Frame-Aware Scheduler v1.4.0）的控制模块，分离管理游戏四档帧感知调度与日用四档触控状态调度，无持久挂载泄露且无需常驻第三方守护进程。

## 设计边界
- **游戏与日用独立四档**：
  - 游戏四档（省电 / 均衡 / 性能 / 极速）：仅控制内核 KFAS 游戏控帧参数，对 `/sdcard/Android/kfas/games.conf` 名单内游戏自动解锁全核上限、DDR/L3 带宽与前台核组；进入游戏时内核自动挂起并释放日用 QoS 约束，退出游戏恢复。
  - 日用四档（省电 / 均衡 / 性能 / 极速）：
    - 在内置内核日用状态机（`/sys/kernel/kfas/daily_sched_enable`）的新内核上，仅开机加载一次精简静态护栏版 PowerHAL 并立即卸载，此后所有日用切换、切档与游戏进出均由内核 `input_handler` + 独立 `FreqQoS` + WALT 桥接微秒级完成，零 PowerHAL 重启。
    - 在旧版内核上自动回退为基于瞬时挂载载入 PowerHAL 后立即卸载的兼容路径，保持零挂载暴露。
- **独立控制**：游戏档位、日用档位、名单与所有开关全部由内置 KernelSU WebUI 直接管理。

## 功能组成
- **`kfas_watcher.sh`**：基于单条 `logcat -b events` 流的前台事件哨兵（事件驱动零轮询 + 内存名单缓存 + 纯 shell 解析）。进入游戏时先校验真实前台、亮屏、KFAS 总开关和内核 `target`/`status.active`，挂载失败按 0.25/0.5/1/2 秒进行有次数上限的重试；切包、熄屏、事件流断开都会取消旧请求，启动/重连/亮屏主动同步内核目标与前台，失败后回滚日用场景。日常非游戏切换保持零常驻轮询，进出游戏自动切换全频/DDR/L3/cpuset 与 KFAS 挂载，息屏自动释放。
- **`kfas_daily.sh`**：日用四档调度适配核心。自动识别内核态日用调度接口与旧内核回退路径，管理显示合成器 `/dev/cpuset/sf` 核组隔离、DDR/L3 带宽上限与无挂载泄露的 PowerHAL 护栏配置。
- **`kfas_resolve_probes.sh`**：开机动态解析本机 `/system/lib64/libgui.so` 的 `Surface::hook_queueBuffer` 与 `Surface::hook_dequeueBuffer` ELF 偏移并写入 `/sys/kernel/kfas/probes`。
- **`kfas_ctl.sh` & `webroot/`**：KernelSU Manager 原生三栏管理 WebUI，支持游戏与日用独立四档切换、游戏名单及目标帧率管理、分档参数热调持久化及内核 `sched_bg_prio_filter` 阈值调节。

## 打包与刷入
将本目录内除 `*.zip` 外的全部文件打包为 zip（根目录包含 `module.prop`），在 KernelSU Manager 中安装。安装包通过 `customize.sh` 请求 KernelSU 热安装：支持热安装的版本会立即替换活动模块并执行 `hotinstall.sh` 自动重载脚本，无需重启即可使用新版脚本和 WebUI；旧安装器会自动回退为重启后生效。安装后也可在设置页的维护工具中点击“热重载模块”，重新应用日用基线、已保存参数和探针配置，并重启 watcher。热重载适用于 KFAS 控制模块，更新内核本身仍需重启。
