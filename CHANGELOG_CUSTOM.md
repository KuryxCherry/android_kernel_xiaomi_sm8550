# Custom Kernel Changelog (`android_kernel_xiaomi_sm8550`)

> **文档说明**
> - 本文件记录主内核仓库（`KuryxCherry/android_kernel_xiaomi_sm8550`，`lineage-24.0` 分支）相对 LineageOS 上游的全部自定义内核优化、驱动修复、配置改动与 CI 架构变更，配套外置驱动仓库见 [`KuryxCherry/android_kernel_xiaomi_sm8550-modules`](https://github.com/KuryxCherry/android_kernel_xiaomi_sm8550-modules)（见其 `CHANGELOG_MODULES.md`）。
> - **对编译零影响**：纯 Markdown 文档，不参与 Kbuild 编译，不影响内核镜像、`ccache` 命中率与后续上游合并（`sync_upstream.yml`），也不会触发任何自动构建。
> - **维护约定**：后续每次向本仓库提交优化或配置变更时，请在下方「详细变更日志」顶部按时间倒序同步追加记录（注明日期、Commit SHA、改动文件、目的与回退方法）。

---

## 一、当前生效定制特性速查

- **目标机型**：Redmi K60 Pro (`socrates`) 为主力，同时通过共享配置片段 `vendor/sm8550_custom_GKI.config` 一视同仁支持 `fuxi` / `nuwa` / `vermeer`（四款机型原生 `*_GKI.config` 均保持 100% 纯净 LineageOS 上游，合并零冲突）
- **内核基线**：`Linux 5.15.227`（LineageOS 24.0，最近合并 `lineage-24.0`，`1f5c17ccc2`）
- **工具链与安全特性**：AOSP Clang 22.0.2 (`r596125`) + `ThinLTO` + 完整保留 `CONFIG_CFI_CLANG` / `CONFIG_DEBUG_INFO_BTF`（无缝兼容 YukiSU / KernelSU LKM）
- **CI 构建架构**：唯一规范构建入口 `.github/workflows/build_full_kernel.yml` + 独立脚本 `.github/scripts/{stage_modules.py,pack_anykernel.sh}` + 上游同步 `.github/workflows/sync_upstream.yml`
- **打包方式**：三合一 AnyKernel3（按安全顺序同步刷入 `vendor_dlkm` EROFS + `boot` Image + `vendor_boot` ramdisk 模块，**不触碰 `init_boot`**，刷内核不掉 LKM Root）

| 分类 | 已启用定制项 | 核心入口 / 配置 |
| :--- | :--- | :--- |
| **网络** | TCP **BBRv3** + 默认 **FQ** qdisc；TTL/HL 修改支持 | `vendor/sm8550_custom_GKI.config`（`CONFIG_TCP_CONG_BBR3=y`、`CONFIG_DEFAULT_TCP_CONG="bbr3"`、`CONFIG_DEFAULT_NET_SCH="fq"`、`CONFIG_IP_NF_TARGET_TTL=y`） |
| **内存与 ZRAM** | **MGLRU** 默认启用且 `min_ttl_ms=1000`（修复 `inc_max_seq()` 遗留双重 `inc_min_seq()` 调用）；移植上游 **Linux 6.6 LTS `zsmalloc`**（12 级 fullness 分组、可配置页链 `CONFIG_ZSMALLOC_CHAIN_SIZE=8`、简化锁模型与 `local_lock_t` 每核映射锁）；纯上游 **LZ4 v1.11.1**（已移除树外 `lz4armv8` NEON，原地解压自动路由 `safe_decode`，兼顾 ZRAM 高速与 EROFS 零报错）；默认 ZRAM 压缩 `lz4`；**ZRAM Writeback** 与内存追踪接口（默认不挂载 `backing_dev`，按需启用） | `CONFIG_LRU_GEN_ENABLED=y`、`mm/vmscan.c`、`mm/zsmalloc.c`、`CONFIG_ZSMALLOC_CHAIN_SIZE=8`、`lib/lz4/`、`CONFIG_ZRAM_DEF_COMP="lz4"`、`CONFIG_ZRAM_WRITEBACK=y`、`CONFIG_ZRAM_MEMORY_TRACKING=y` |
| **省电与唤醒** | **RCU_LAZY** 默认启用；**`CONFIG_KFENCE_DEFERRABLE=y`** 避免每 500ms 强唤醒空闲核；**省电工作队列**默认开启；唤醒/定时/PCI PME 省电微调；静默 AVC audit 与 Binder 调试日志 | `# CONFIG_RCU_LAZY_DEFAULT_OFF is not set`、`CONFIG_KFENCE_DEFERRABLE=y`、`CONFIG_WQ_POWER_EFFICIENT_DEFAULT=y`、`security/lsm_audit.c`、`drivers/android/binder.c` |
| **存储与文件系统** | Kconfig 无损直接指定默认 I/O 调度器（`CONFIG_DEFAULT_IOSCHED="ssg"`）与块预读（`CONFIG_DEFAULT_READ_AHEAD_KB=128`，仅规范开机 `init`/`vendor_init` 非零写入，开机后完全自由调整）；内置 **Samsung SSG**（含 cgroup 前后台浅队列限流适配与完整 RCU/refcount 保护）与 **ADIOS v3.3.0** I/O 调度器（默认开机启用 **SSG**，与 `bfq` / `adios` 共存且随时可热切换）；F2FS 拥塞停顿缓解、增大最小 fsync 块数、缩短紧急 GC 休眠；EROFS `z_erofs_pcluster_readmore()` 越界扫描修复；NTFS3 读写支持 | `block/blk.h`、`block/elevator.c`、`block/blk-sysfs.c`、`block/ssg-*.{c,h}`、`block/adios.c`、`fs/erofs/zdata.c`、`fs/f2fs/`、`CONFIG_NTFS3_FS=y` |
| **调度优化** | 保持高通原生 `sched_walt` EAS 主干；合入 4 项 Linux 主线精准修复（去除 `do_idle()` 多余 `rmb()`、跳过 `rto_next_cpu()` 空推送、`migrate_misfit` 不污染均衡间隔、`_nohz_idle_balance` 升序小核优先）；移植高通上游 WALT 修复与增强（`scaling_min/max_freq` 立即生效、MVP `mutex` 锁队列插队、MVP 防饿死节流、跨核迁移无锁读 cycle counter 修复、`ttwu_pending` 跳过 `newidle` 扫描、`nohz` 定时器限定 active CPU、pipeline 负载均衡防碰撞与 RCU 修复）；下调小核 `DEFAULT_SILVER_RTG_BOOST_FREQ` 至 `787.2 MHz`、默认开启 `sched_conservative_pl=1` 并在 WALT 下锁定开机命令行 PELT 为 `1x`；保留原生同步 Binder `RTG<->RT` / `KFAS` MVP 继承并补齐空闲归还清理；新增运行时可调的后台优先级线程过滤（`/proc/sys/walt/sched_bg_prio_filter`，默认 `130` 即 `nice >= 10`），从 `uclamp_eff_get` 与 WALT 选核/均衡源头阻断 `top-app`/`foreground` cgroup 升压广播误伤后台杂项线程 | `kernel/sched/{idle,rt,fair,pelt}.c`、`kernel/sched/walt/{cpufreq_walt,mvp_locking,walt,walt_cfs,walt_lb,walt_halt,core_ctl,sysctl}.c`、`kernel/sched/walt/walt.h` |
| **游戏控帧与日用触控调度（KFAS）** | 内置 **KFAS v1.4.0**（Kernel Frame-Aware Scheduler）：游戏态默认对名单内前台游戏进程幂等挂载 `libgui` `queueBuffer`/`dequeueBuffer` uprobe，闭环协同三簇 `FreqQoS`、线程分层放核与高通 L3/DDR 总线 DCVS；日用态内置 `kfas_touch.c` 四档触控调度状态机（`powersave` / `balance` / `performance` / `fast`，开机默认 `daily_sched_enable=0` 关闭），通过内核 `input_handler` 监听触屏按下/移动/抬起及保持定时器直接切换独立 `daily_max_req`/`daily_min_req`、WALT `up/down_rate_limit_us`/`hispeed_freq` 与引用计数 `sched_boost`，进出游戏自动原子挂起与恢复日用策略；保留 `daily_enable` 开机强制归零 | `drivers/kfas/`、`include/linux/kfas.h`、`kernel/sched/walt/{walt,cpufreq_walt}.c`、`kfas_module/`（`v1.6.3`）、`CONFIG_KFAS=y` |
| **进程冻结（墓碑）** | 内建 **Re-Kernel v11.7**（Generic Netlink，已合入写完成无锁计数快路径、Binder 事务快速退出与栈清零下沉、Netfilter 空名单零开销直放行、GENL 监听者门控、异步清理降级容错，以及异步 Binder 清理运行时开关、状态查询与主动清理命令） | `drivers/rekernel/`、`CONFIG_REKERNEL=y` |
| **架构与指令微调** | ARM64 `clear_page` 16 字节对齐、`copy_template` 流式预取、`list_lru` 无锁快路径 | `arch/arm64/lib/`、`mm/list_lru.c` |

---

## 二、详细变更日志（按时间倒序）

### 2027-01-01（NFC 修复追加）

- **修复 NFC 漏打包与全机型驱动分拣缺陷**（`.github/workflows/build_full_kernel.yml`、`.github/scripts/{board_module_lists.py,stage_modules.py}`）：LineageOS `00c264ae99` 把 `nxp-nci.ko` 从公共列表挪入 `BoardConfigCommon.mk` 非-ST NFC 分支后，CI 仍只扫公共列表，导致模块编译但未装入 socrates 的 `vendor_dlkm`。现在拉取并结合 `BoardConfigCommon.mk` + 当前机型 `BoardConfig.mk`，统一计算外置驱动编译目标、vendor_dlkm/常驻/recovery 模块与加载文件，覆盖 ST/NXP NFC 分支，移除固定 extras 表；缺失模块、未知条件/表达式或落盘异常直接报错，另输出清单供审核。五款上游 BoardConfig 和缺模块/未知条件回归通过，云端构建待验证。回退：`git revert <本提交>`。

### 2027-01-01

- **KFAS 内核：救帧跨帧竞态闭合与受管线程 uclamp 原值恢复**：
  - **救帧**（`drivers/kfas/{kfas_internal.h,kfas_freq.c,kfas_main.c,kfas_uprobe.c}`）：新增 `rescue_deadline_ns`（会话重置\/idle\/session stop 清零），`kfas_freq_arm_rescue_locked()` 记录本帧 deadline，`kfas_freq_on_mid_rescue_locked()` 仅在到达本帧 deadline 后执行，防止上一帧入队的 `rescue_work` 在新帧重新 arm 后跨帧误触发 mid-rescue；`kfas_idle_work_fn()` 在 `ctrl_mutex`→`dq_lock` 下同步清 `rendering_active`\/`dq_pre_deadline_ns`；`kfas_dq_ret_handler()` 在 `dq_lock` 内复核 session\/target\/render_tid\/rendering_active 后再 `hrtimer_start`，闭合 idle\/stop 后重 arm 竞态。无数值\/阈值变动。
  - **uclamp 恢复**（`drivers/kfas/{kfas_internal.h,kfas_place.c,kfas_daily.c}`）：受管线程首次纳管前保存原 `uclamp_min`\/`uclamp_max` 与 user_defined 标志，恢复时按原值或传 `-1` 复位（内核 `uclamp_reset` 语义），停止\/空闲不再硬写 `0`\/`1024`；`reconcile` 补齐 `old uclamp_applied && !new uclamp_applied` 的恢复分支；`kfas_daily.c` 切换模式删除重复硬恢复；原 `kfas_internal.h` 的 `static inline` 辅助迁至 `kfas_place.c`（`kfas_managed_capture_orig`\/`kfas_task_restore_uclamp`）。目标 uclamp 公式零改动。
  - **验证**：仅 `git diff --check` 通过；本轮未执行内核编译、刷机或实机验证，uclamp `-1` 复位语义与 dq_lock 复核方案均属未验证项，需编译及真机复核。
  - **回退**：`git revert <本提交>`。

- **KFAS Controller 控制脚本加固（`v1.6.4`，未改版本号）**：
  - **改动文件**：`kfas_module/kfas_ctl.sh`、`kfas_module/kfas_watcher.sh`、`kfas_module/kfas_resolve_probes.sh`（未改 `module.prop` 版本号，未打包）。
  - **内容**：
    - `kfas_ctl.sh`：`set daily_enable` 改走 `config_begin`\/`config_commit` 事务，消除固定 `.tmp` 残留与失败漏检。
    - `kfas_watcher.sh`：`finish_detach()` 写 `daily_pid=0` 失败时记错误日志、保留 `CUR_*` 跟踪态、清 `PEND` 并返回 1；`detach_all`\/`cleanup_attempt`\/`sync_foreground` 传播失败返回值，阻断失败后穿透 `start_attach`\/`attach_daily`。
    - `kfas_resolve_probes.sh`：ELF 解析加固——符号需已定义（排除 `UND`\/`ABS`\/零值）、`PT_LOAD` 段需可执行，增加 hex\/数值溢出与文件\/段边界校验，失败不写 `probes` 节点。
  - **验证**：`sh -n`（dash）与 `git diff --check` 通过；未在真机 mksh\/KernelSU 环境运行，未编译、未刷机验证，脚本行为属未验证项。
  - **回退**：`git revert <本提交>`。

- **KFAS 内核侧重构整理（纯清理，无行为变化）**（`drivers/kfas/{kfas_internal.h,kfas_daily.c,kfas_freq.c,kfas_gpu.c,kfas_place.c,kfas_sysfs.c,kfas_touch.c}`）：`kfas_internal.h` 新增共享辅助 `kfas_cmp_u32_asc`/`kfas_sort_dedup_u32`（统一 `kfas_freq.c` 与 `kfas_sysfs.c` 的 OPP/FPS 排序去重）、`kfas_managed_orig_reset_on_fork`（统一 `kfas_daily.c`/`kfas_place.c` 的 reset_on_fork 保存逻辑）、`kfas_gpu.c` 抽出 `kfas_gpu_busy_pct`、`kfas_freq.c` 抽出 `spike_limit_ns`、`kfas_place.c` 抽出 `kfas_place_reset_state_locked`、`kfas_sysfs.c` 抽出 `kfas_store_bool`/`kfas_copy_trim`、`kfas_touch.c` 抽出 `kfas_touch_schedule_release_locked`；`daily_sched_hold_ms_store` 的 200–5000 范围校验交由 `kfas_touch_set_hold_ms` 内部钳制。无功能改动。回退：`git revert <本提交>`。

- **KFAS Controller 日用\/卸载路径加固（第二期）**：
  - **改动文件**：`kfas_module/kfas_daily.sh`、`kfas_module/uninstall.sh`（未改 `module.prop` 版本号，未打包）。
  - **内容**：
    - `kfas_daily.sh` 锁：`acquire_lock` 原为目录锁、超时强删且未持锁也会进入临界区，改为 `flock -n` + 有界重试（50×0.2s，总 10s 超时语义不变），超时记日志并退出、不再进入临界区；`cleanup` 幂等。注：toybox\/busybox 的 `flock` 无 `-w` 选项，初版 `-w` 写法已在独立复核中纠正。
    - `kfas_daily.sh` PowerHAL 挂载回滚：`mount --bind` 校验返回码；`umount` 失败记日志后改 `umount -l`，仍失败则保留挂载与 `PH_LIVE` 并返回 1（防止 `/proc/1/mountinfo` 出现 `(deleted)` 残留）；`restore_stock` 在完成全部 sysfs 回滚后传播非零返回值。
    - `kfas_daily.sh` cpuset：`setup` 迁移前逐线程保存原 cpuset 到状态文件（`$USER_DIR/sf_cpuset_orig`），`restore` 按 Tgid+cmdline 校验后恢复原组，目录缺失回退 `system-background`；状态路径做非法字符与 `..` 校验；停用后新合成线程不再被困在小核。
    - `uninstall.sh`：watcher 改为精确 argv 匹配（活动目录与 `modules_update`），`TERM` 后有界等待再 `kill -9`；reload\/config\/watcher\/daily 各锁先持锁再清理、忙则保留；`ph_tmp` 按挂载点\/root token 检测真实 bind 挂载，仍挂载则保留；`restore` 的 stderr 与非零 rc 记日志且卸载继续；补齐 `.kfas_*` 残留清理与 `daily_sched_enable=0` 兜底。
  - **验证边界**：`sh -n`\/`bash -n`、`git diff --check`、`/tmp` stub 用例与真实 tmpfs bind 用例通过；未在 Android 真机（mksh\/toybox\/cgroupfs\/nsenter\/Magisk 卸载器）验证，未编译、未刷机，脚本行为属未验证项。
  - **回退**：`git revert <本提交>`。

### 2026-12-31

- **SELinux：暴露 `security_sid_to_context_core` / `security_context_to_sid_core` 符号（Kora 0.3.403 selinux_clean 真正必需的符号）**（`security/selinux/ss/services.c`、`security/selinux/include/security.h`）：两函数由 `static` 改为 `__visible noinline` 并在头文件补声明，使其进入 kallsyms，不被 ThinLTO 内联/消除。无逻辑改动。回退：`git revert <本提交>`。

### 2026-12-30

- **SELinux：补齐 `selinux_lsm_setattr` 符号（供 Kora selinux_clean 启用）**（`security/selinux/hooks.c`）：原 `selinux_setprocattr` 主体改名为 `static noinline int selinux_lsm_setattr(const char *name, void *value, size_t size)`（逻辑不变，`noinline` 防 LTO 内联掉符号），`selinux_setprocattr` 保留为薄包装调用它。不改结构体布局、LSM hook 表与导出符号，对 GKI/KMI/BTF 零影响。回退：`git revert <本提交>`。

### 2026-12-29

- **CI 发布策略调整**（`.github/workflows/build_full_kernel.yml`）：`upload_release` 默认值改为 `true`（今后默认发布 GitHub Release）；仅当 `upload_release != true` 时才上传 Actions Artifact，产物放 Release 以避免占用 Actions 存储额度。本次未触发编译。

### 2026-12-27

- **上游同步（GitHub Actions `sync_upstream.yml`，`lineageos`，无冲突合并成功；未触发新的编译）**
  - `1f5c17ccc2` — 合并 `upstream/lineage-24.0`（`b446c33e5f`，`drivers: input: touchscreen: fts_spi: Delete useless ("Makefile.rej") file`，仅删除残留补丁失败文件 `drivers/input/touchscreen/fts_spi/fts_lib/Makefile.rej`，无逻辑改动）。
  - 其余上游检查无更新：ACK `android13-5.15` 仍为 `f0804c70c8`（已含）、LineageOS 模块 `05be5de690`、CLO `KAILUA` 各子系统最新标签与 Re-Kernel 上游均无新增。

### 2026-12-23

- **上游同步（GitHub Actions `sync_upstream.yml`，两次均无冲突合并成功；未触发新的编译）**
  - `9036488adf` — 合并 `upstream/lineage-24.0`（`3373cfe4d8`，`drivers: fts_spi: Add ("unlikely") to the condition ("touch_task == NULL")`）。
  - `0474b6fa89` — 合并 `upstream/android13-5.15`（`f0804c70c8`，含 `android13-5.15.227_r00` 合并；USB gadget `f_accessory`/`configfs` 加固与生命周期修复、`dma-buf heaps page_pool` 收缩器修复）；`Makefile` 基线保持 `5.15.227`，定制配置与 KFAS/Re-Kernel 源码未受影响。
  - 外置模块仓库检查：LineageOS 上游无新增（`05be5de690` 已在库），CLO `KAILUA` 各子系统最新标签均已在基线内（graphics `r1-10600`、display `r1-14200`、camera `r1-11600`、video `r1-10700`、eva `r1-06500`、dataipa/WLAN 三件套 `r1-28400`），无需同步。Re-Kernel fork 相对上游 `Sakion-Team/Re-Kernel` 领先 2 个提交、无落后。

### 2026-12-19（本地开发，未提交、未构建）

- **KFAS `1.4.1-dev`**（基于 `27bfe896953d` 和已有的 5 文件草稿；上表仍列已提交的 `1.4.0`，用户态模块仍为 `v1.6.0`）。
  - **总线**：`drivers/kfas/{kfas_main.c,kfas_freq.c,kfas_internal.h,kfas_sysfs.c}`、`include/linux/kfas.h`、`drivers/soc/qcom/dcvs/dcvs.c`。静态初始化 `ctrl_mutex`，使早期注册、帧内回调、撤销和缓存失效串行化；不同提供者须先注销再注册，注册失败只撤回本次创建的投票器。仅对成功的同值请求去重，失败后下次请求重试。未调整频率表、档位或温控阈值。
  - **进程与线程**：`drivers/kfas/{kfas_main.c,kfas_internal.h,kfas_daily.c,kfas_place.c}`。游戏和日用辅助互斥持有进程主线程引用，退出工作核对当前对象和退出状态，而非仅核对数字 PID。若退出跟踪注册失败，拒绝挂载进程，保留独立日用触控接口。日用扫描保持最多 192 个存活线程，先过滤调度策略、受保护线程及非候选线程，再读取负载；无候选时归还既有约束。`daily_enable` 默认仍关闭。
  - **验证边界**：仅补丁规范检查和 Python 模拟分支回归。待授权云端构建及刷入后，通过 `status` 的 `version=1.4.1-dev` 识别新代码，复核重复挂载、退出回收、游戏与触控切换、L3/DDR 释放。尚无实机帧率或功耗结论。
  - **本轮回退**：在与本轮输出一致的工作树中，先 `git apply -R --check KFAS-1.4.1-dev-incremental.patch`，确认后反向应用同一增量补丁；保留本轮开始时的 5 文件草稿。不要混用基于干净 HEAD 的完整补丁。

- **KFAS `1.4.1-dev` 续审修订（WALT 调频门控 / 触控状态机 / 游戏救帧路径）**：
  - **WALT 调频门控**（`kernel/sched/walt/cpufreq_walt.c`）：`min_rate_limit_ns` 改为在各自 `update_lock` 下纯计算；up/down 延迟、tunables 与派生速率字段在 sysfs 写入、`waltgov_start()` 与 `waltgov_set_kfas_params()` 中统一由 `update_lock` 发布；`waltgov_fast_switch()` 返回驱动实际结果，fast-switch 失败恢复 `next_freq`/时间戳/raw 缓存并置重试；新增 `force_freq_update` 仅在实际提交成功后清除，重试时绕过同目标早退和方向限速；`waltgov_limits()` 越界校正保留 `__cpufreq_driver_target()` 返回值，non-fast 分支按实际成功的 `policy->cur` 同步 confirmed 状态，`limits_changed` 读写纳入 `update_lock`；deferred 路径新增 `deferred_seq/pending` 与 `confirmed_*`，`waltgov_work()` 通过 `work_lock` 串行、提交前按最新 limits 重新解析，成功后确认、失败按序号回滚或重试；新增 `waltgov_apply_limits()` 保留 target 返回值，关系选择与 `cpufreq_policy_apply_limits()` 一致；不调整升降频数值、温控与 FreqQoS 约束。
  - **触控状态机**（`drivers/kfas/{kfas_touch.c,kfas_internal.h}`）：`apply_idle()` 不再清 `touch_finger_down`；新增 `touch_event_seq` 并在 BTN_TOUCH/坐标事件递增，release work 在序号未变时才清理过期 finger，新事件则重排 watchdog；UP 仅在 `was_down` 时触发；disable/exit/suspend 显式清理输入状态；新增 `touch_game_gov_active`，游戏期间关闭 `daily_sched_enable` 时由 `resume_from_game()` 按 stock 参数恢复，恢复失败保留标志并在后续恢复/挂起/关闭路径重试；stock 值沿用与 `kfas_daily.sh restore_stock` 一致的默认表（目标 SM8550 三簇）。
  - **游戏救帧**（`drivers/kfas/{kfas_freq.c,kfas_main.c,kfas_uprobe.c,kfas_internal.h}`）：新增独立 `WQ_HIGHPRI` `rescue_wq` 承载 pre/mid rescue work；dequeue 在 `dq_lock` 内记录 `dq_pre_deadline_ns`，pre-rescue 校验 deadline、TID、`frame_seq`，要求 render 线程 `TASK_RUNNING` 且已用 ≥15% 预算，或压力条件下 managed Tier0/1 线程可运行；抽出 `kfas_crit_thread_running_rcu()` 供 mid-rescue 复用；未增加连续救帧上限；session stop 的 timer/work 取消顺序与失败清理保持。
  - **验证**：`git diff --check` 与既有 `verify.py` 4 组 Python 分支回归通过（DCVS 注册/缓存/投票、游戏与日用挂载/退出交错、生命周期、日用过滤与 WALT 调用计数）；WALT、触控、救帧改动经 codex 多轮文本复核并获准提交，联合复核确认救帧只经 FreqQoS 触发 limits 校正、不直接清除 WALT 门控状态，触控游戏让位与恢复职责分离；未执行内核编译、刷机或实机测试，无帧率/功耗结论。
  - **回退**：本轮在 `e18ed5f06` 之上提交；需要回退时对本次提交执行 `git revert <本次提交>`，保留上一版 `1.4.1-dev` 状态。

- **KFAS `1.4.1-dev` deferred WALT 竞态追加修复**（按 codex 最终补丁复核）：
  - `waltgov_work()` 把请求快照移入 `work_lock` 后再读 `update_lock`，消除 limits 已取消旧 pending 后 work 仍提交旧目标的窗口；deferred 与 limits 统一采用 `work_lock -> update_lock` 顺序。
  - deferred 提交成功后无论请求序号是否变化都按实际生效频率和当前时间更新 `confirmed_*`；仅序号匹配时才更新当前请求的 `next_freq`、pending 与重试标志，旧请求失败且序号已变化时不覆盖新请求。
  - `waltgov_update_freq()` 与 `waltgov_limits()` 的 fast-switch 成功分支均使用驱动返回的实际频率更新 `confirmed_*`；非 fast 分支的原 helper 语义已核对为 `__cpufreq_driver_target()` 关系选择一致。
  - **验证**：`git diff --check`、既有 `verify.py` 4 组静态回归通过；尚无内核编译、刷机或实机数据。

- **KFAS Controller `v1.6.1` 挂载恢复修复**：
  - **改动文件**：`kfas_module/kfas_watcher.sh`、`kfas_module/kfas_resolve_probes.sh`、`kfas_module/module.prop`、`kfas_module/customize.sh`、`kfas_module/README.md`、`CHANGELOG_CUSTOM.md`。
  - **内容**：watcher 改为单主循环事件驱动，使用 FIFO + `read -t` 超时重试（0.25/0.5/1/2s，首次 + 4 次上限）；每次挂载/重试重新查询亮屏、真实前台、KFAS 总开关、内核 `target` 与 `status.active`；失败终局记录首次 PID、错误和尝试次数。切包、熄屏、事件流断开取消旧 attach；启动/重连/亮屏对照内核实际 target 与前台；清理失败或 target 读取失败保留待清理状态并限次重试，不误清新目标；未知 active 不清理现有目标，无清理快照时不把后来出现的新目标写零；当前前台游戏自己的活跃 target 直接接管复用；恢复 daily 场景不依赖 `CUR_KIND`；移除原 `wait_pid` 的阻塞等待；`kfas_resolve_probes.sh` 写入失败返回非 0。用户态修复，不修改内核挂载判定。
  - **验证**：`sh -n`、`bash -n`、`git diff --check` 通过；Android `/system/bin/sh` 隔离模拟 78 项断言通过，完整主循环集成测试 3 项通过，覆盖首次挂载、logcat 断流后重连清理；Codex 最终复核通过；真机未部署。
  - **回退**：回退本项提交即可恢复上一版 `kfas_module` 脚本与 `v1.6.0` 版本号。

- **KFAS Controller `v1.6.2` Android 16/17 前台识别修复**：
  - **兼容性原因**：v1.6.1 的现场日志为 `sync failed reason=focus_unknown attempts=5`，但现场未取得 dumpsys 原文，不能断言唯一根因。AOSP Android 16/17 的 `dumpsys activity activities` 使用 `ResumedActivity:` 行，v1.6.1 只匹配 `mResumedActivity|topResumedActivity`；锁屏/系统窗口时 `mCurrentFocus` 也可能没有 activity package。两者都可能导致 `focus_unknown` 连续重试并写入 `kfas_error.log`，并可能把游戏挂载推迟到下一次前台事件。
  - **改动**：`kfas_module/kfas_watcher.sh` 的 `query_focused_pkg()` 增加分级回退：`dumpsys window displays` → `dumpsys window` → `dumpsys activity activities`（`mResumedActivity|topResumedActivity|ResumedActivity`）→ `dumpsys activity top`；当窗口 dump 明确有 `mCurrentFocus` 但无 activity package（锁屏/系统窗口）时不回退到 activity，避免误挂后台游戏；`schedule_sync` 对正常的 `focus_unknown` 不再写错误日志；版本升至 `v1.6.2` / `10602`，`module.prop`、`customize.sh` 同步。
  - **验证**：`sh -n`、`bash -n`、`git diff --check` 通过；Android `/system/bin/sh` 隔离模拟 84 项断言通过（新增 API 36 `ResumedActivity`、系统窗口遮挡、静默无焦点回归）；主循环集成测试 3 项通过；Codex 复核通过；现场 dumpsys 未取得，真机未部署。
  - **回退**：回退本项提交即可恢复 `v1.6.1` 前台解析与版本号。

- **KFAS Controller `v1.6.3` 热重载与热安装**：
  - **改动文件**：`kfas_module/kfas_reload.sh`、`kfas_module/hotinstall.sh`、`kfas_module/kfas_watcher.sh`、`kfas_module/service.sh`、`kfas_module/kfas_ctl.sh`、`kfas_module/customize.sh`、`kfas_module/module.prop`、`kfas_module/webroot/index.html`、`kfas_module/README.md`。
  - **内容**：
    - `customize.sh` 请求 KernelSU 热安装（`MODULE_HOT_INSTALL_REQUEST=true`、`MODULE_HOT_RUN_SCRIPT=hotinstall.sh`）；从旧版升级时由 KernelSU 替换活动模块并立即运行 `hotinstall.sh`，新版脚本和 WebUI 无需重启即可使用；不支持热安装的环境仍走常规重启流程。
    - 启动服务与手动/安装期热重载共用 `kfas_reload.sh`；缺少 KFAS 内核接口时，开机路径恢复原有初始化：创建用户配置与日用标志、应用日用基线、记录 sysfs 缺失并以 0 正常退出；热重载路径则返回错误。热重载保留游戏名单、调度档位、调参配置与当前 `daily_enable`，开机路径继续将 `daily_enable` 归零。
    - watcher 单实例锁及 `kfas_ctl`/`kfas_reload` 互斥统一使用 `flock`（`exec 9<>` 配合 `flock -n 0 <&9`，规避 Android shell 不继承 FD 的问题），锁文件为 `/dev/.kfas_reload.flock` / `/dev/.kfas_watcher.flock`；缺少 `flock` 或锁文件打开失败时保留错误信息并非零退出。watcher 进程按 `/proc/$pid/cmdline` 的解释器与完整脚本路径识别，不误杀 `tail -f .../kfas_watcher.sh` 等同名参数进程，并兼容 v1.6.2 无 PID 锁升级；watcher 清理只执行一次且保留原退出码，重复启动与锁初始化失败区分处理；`stop-watcher` 失败时保留存活实例 FIFO，`restart-watcher` 中断由退出恢复机制恢复单实例。
    - `kfas_ctl.sh` 的 `start-watcher` 启动前清除继承的 `KFAS_INTERNAL_LOCK` 并关闭 flock FD9；清理阶段启动 watcher 前恢复默认信号处理，避免子进程继承忽略的 TERM/INT/HUP；`start-watcher` 启动后检查存活并最多重试 3 次；`apply-saved` 累计实际写入失败、记录对应配置键并最终返回非零，仍跳过旧内核缺失的可选节点。
    - WebUI 设置页保留“热重载模块”按钮，热重载调用超时 30 秒；探针/启动失败、锁冲突等返回非 0 并将原因显示在错误提示中。
  - **验证**：`sh -n`、`bash -n`、`git diff --check` 通过；既有 watcher 隔离断言 84 项、主循环集成测试 3 项通过；热重载状态/锁/开机兼容/混合 shell 并发/错误可见性/flock 70 故障测试 56 项、`kfas_ctl` 启动存活/单实例/同名参数进程/重启中断/恢复后再次停止/flock 70 故障测试 30 项、实际脚本热重载集成测试 11 项、停止期间 TERM 恢复与连续重载测试 7 项、`apply-saved` 首项失败但末项成功测试 6 项、watcher 混合 shell 并发/失效锁/SIGKILL 重启/锁失败/flock 70 故障测试 14 项、模拟 KernelSU 热安装升级链测试 11 项全部通过；`node --check` 校验 WebUI 内联脚本通过；`customize.sh` 热安装声明与 `hotinstall.sh` 成功/失败路径已验证。待 Codex 复核；真机未部署。
  - **回退**：回退本项改动即可移除热重载/热安装入口并恢复原启动服务实现。

- **KFAS Controller `v1.6.4` 控制端稳定性修复**：
  - **改动文件**：`kfas_module/kfas_ctl.sh`、`kfas_module/kfas_resolve_probes.sh`、`kfas_module/customize.sh`、`kfas_module/module.prop`、`kfas_module/webroot/index.html`、`kfas_module/README.md`。
  - **内容**：
    - 分档参数热调改为一次保存固定一个游戏档位：整组校验后只写有变化的内核节点，写入或配置提交失败时尝试还原原值；`tune` 保留原三参数形式并支持追加多组参数/值。
    - `reset-tuning` 仅清理游戏四档 `tune:*` 记录，不再删除开关、VIP、后台过滤与日用配置；共享配置写入统一使用 `flock` 与同目录临时文件。
    - 游戏名单支持 15–240 自定义帧率（排序去重、最多 8 项），保存不主动断开当前会话，下次挂载生效；编辑已有游戏时锁包名，保存中禁用按钮。
    - 手动解析探针时结果相同则跳过写入，游戏会话运行中或无法读取目标状态时拒绝覆盖；开机/热重载维持原流程。
    - WebUI 将并发刷新合并排队；控制端版本升至 `v1.6.4` / `10604`。日用调度、前台哨兵、热重载脚本与内核源码未改动。
  - **验证**：`sh -n`（mksh/dash）、本地模拟测试（配置并发读写、批量调参/回滚、帧率校验、探针保护、WebUI 交互）与安装包完整性检查通过；真机未部署。
  - **回退**：回退本项改动即可恢复 `v1.6.3` 控制端。

### 2026-12-17

- **`27bfe896953d`** — 合并 `upstream/android13-5.15`，当前 `Makefile` 基线为 `5.15.227`；`b88ce549` 在 `.github/workflows/sync_upstream.yml` 增加对应上游选项。本条仅补记已有提交，未执行新的合并或构建。

### 2026-12-08

- **`36ef84c0d4`** — `drivers: rekernel: add async binder cleanup runtime control and active flush (sync KuryxCherry/Re-Kernel@b6e38b9d7d)`
  - **改动文件**：`drivers/rekernel/rekernel.h`、`drivers/rekernel/rekernel_internal.h`、`drivers/rekernel/rekernel_binder.c`、`drivers/rekernel/rekernel_netlink.c`
  - **内容**：同步个人 fork [`KuryxCherry/Re-Kernel@b6e38b9d7d`](https://github.com/KuryxCherry/Re-Kernel/commit/b6e38b9d7d)（基于上游 `Sakion-Team/Re-Kernel`）的异步 Binder 缓存运行时控制与主动清理扩展：
    - `rekernel.h`：保持 Generic Netlink 命令 1 到 4 向后兼容，新增 `REKERNEL_C_SET_ASYNC_CLEANUP`（5）、`REKERNEL_C_GET_ASYNC_STATUS`（6）、`REKERNEL_C_FLUSH_ASYNC_BINDER`（7）与属性 `REKERNEL_A_ENABLE`（4）；
    - `rekernel_binder.c`：为 `CLEAN_UP_ASYNC_BINDER` 增加无锁原子开关 `binder_cleanup_enabled`、可用标记与累计清理计数；新增 `__nocfi` 标注的 `rekernel_async_cleanup_flush()`，按 `binder_procs_lock -> tmp_ref` 与红黑树游标 `spin_trylock` 顺序安全扫描冻结目标进程 `async_todo`，在锁外释放被覆盖的零偏移 `TF_UPDATE_TXN` 事务；
    - `rekernel_netlink.c`：接入上述三条 Generic Netlink 单播应答处理函数，并对修改开关与主动清理命令校验调用方 `UID <= MAX_SYSTEM_UID`。
  - **回退**：`git revert 36ef84c0d4`。

### 2026-12-07

- **`980f2cdf4f`** — `kfas_module: v1.6.0 kernel-native daily scheduler integration and one-time lean PowerHAL`
  - **改动文件**：`kfas_module/kfas_daily.sh`、`kfas_module/kfas_ctl.sh`、`kfas_module/kfas_watcher.sh`、`kfas_module/service.sh`、`kfas_module/uninstall.sh`、`kfas_module/customize.sh`、`kfas_module/module.prop`、`kfas_module/README.md`、`kfas_module/webroot/index.html`
  - **内容**：
    - `kfas_daily.sh`：自动检测 `/sys/kernel/kfas/daily_sched_enable`；在新内核上仅开机通过临时挂载载入即卸一次精简静态护栏 PowerHAL（保留 `/dev/cpuset/sf/cpus`、`UclampTALatency` 与短总线 `LAUNCH`，移除 CPU 速率/升频点/`sched_boost` 节点），后续切换档位与进出游戏不再重启 PowerHAL；在旧版内核上保留完整临时重载 PowerHAL 回退路径并保持 `/proc/1/mountinfo` 零残留；
    - `kfas_daily.sh` & `uninstall.sh`：建立 `/dev/cpuset/sf` 迁入 `surfaceflinger` 与显示合成器线程避免被困小核；退出/卸载时迁回 `system-background` 并清理目录与原厂状态；
    - `kfas_ctl.sh`、`service.sh`、`kfas_watcher.sh`、`webroot/index.html`：独立维护游戏四档与日用四档状态、新增 `kernel_daily_sched` 快照字段并升级模块至 `v1.6.0`（`10600`）。
  - **回退**：`git revert 980f2cdf4f`（或与 `3f1e7be5b0` 按逆序联合回退：`git revert 980f2cdf4f 3f1e7be5b0`）。

- **`3f1e7be5b0`** — `drivers: kfas: add built-in 4-mode touch-driven daily scheduler with game exclusion (v1.4.0)`
  - **改动文件**：`include/linux/kfas.h`、`kernel/sched/walt/walt.h`、`kernel/sched/walt/cpufreq_walt.c`、`kernel/sched/walt/walt.c`、`drivers/kfas/Makefile`、`drivers/kfas/kfas_internal.h`、`drivers/kfas/kfas_freq.c`、`drivers/kfas/kfas_touch.c`、`drivers/kfas/kfas_main.c`、`drivers/kfas/kfas_sysfs.c`
  - **内容**：
    - `include/linux/kfas.h` & `kernel/sched/walt/{walt.h,cpufreq_walt.c,walt.c}`：在 `kfas_walt_ops` 扩展 `set_sched_boost()` 与 `set_cluster_gov_params()`，于 `cpufreq_walt.c` 新增 `waltgov_set_kfas_params()` 在持锁规范下动态更新各簇 `up_rate_limit_us`/`down_rate_limit_us`、`hispeed_freq` 与 `rtg_boost_freq`；
    - `drivers/kfas/{kfas_internal.h,kfas_freq.c}`：为每簇新增独立于游戏 `max_req`/`min_req` 的 `daily_max_req`/`daily_min_req` `FreqQoS` 句柄，版本号升至 `1.4.0`；
    - `drivers/kfas/{kfas_touch.c,kfas_main.c,kfas_sysfs.c,Makefile}`：注册 `input_handler` `"kfas-touch"` 监听触屏按下/移动看门狗与松手延时回落，驱动 `powersave`/`balance`/`performance`/`fast` 四档配置及配对引用计数 `sched_boost`；在 `kfas_session_start_locked()` 自动挂起并释放全部日用约束，在 `kfas_session_stop_locked()` 无缝恢复；新增 `/sys/kernel/kfas/{daily_sched_enable,daily_sched_mode,daily_sched_hold_ms,daily_sched_status}` 节点（`daily_sched_enable` 默认 `0`）。
  - **回退**：`git revert 3f1e7be5b0`。

- **`4a02762f93`** — `drivers: rekernel: optimize hot paths and harden lifecycle (sync KuryxCherry/Re-Kernel@753c4fc04c)`
  - **改动文件**：`drivers/rekernel/rekernel_internal.h`、`drivers/rekernel/rekernel_main.c`、`drivers/rekernel/rekernel_binder.c`、`drivers/rekernel/rekernel_netfilter.c`、`drivers/rekernel/rekernel_netlink.c`、`drivers/rekernel/rekernel_signal.c`
  - **内容**：同步个人 fork [`KuryxCherry/Re-Kernel@753c4fc04c`](https://github.com/KuryxCherry/Re-Kernel/commit/753c4fc04c)（基于上游 `Sakion-Team/Re-Kernel@ac08296`）的热路径精简与生命周期加固：
    - `rekernel_binder.c`：为 `line_binder_write_done()` 增加待清理原子计数无锁快路径，空表时跳过全局 `binder_cleanup_lock` 自旋锁竞争；为 `line_binder_transaction()` 与 `line_binder_reply()` 增加前置冻结态快速返回，把 140 字节 RPC 令牌解析缓冲区下沉到命中的异步冻结分支并消除每次全量清零；
    - `rekernel_netfilter.c`：增加监控 UID 原子计数，空名单时在 `rekernel_pkg_ipv4_ipv6_in()` 入口直接返回 `NF_ACCEPT`，跳过逐包 socket/UID 反查与 RCU 哈希表探测；
    - `rekernel_netlink.c`：内置构建下 `rekernel_netlink_ready()` 通过 `genl_has_listeners()` 确认存在活跃用户态监听者再分配和构建消息；
    - `rekernel_signal.c`：在 `line_signal()` 中先筛致命信号掩码再读取目标任务冻结态；
    - `rekernel_internal.h` & `rekernel_main.c`：`line_is_frozen()` 在 `group_leader` 为空时返回 `false`；可选的异步 Binder 清理初始化失败时降级继续加载，并为卸载路径补充空工作队列保护。
  - **回退**：`git revert 4a02762f93`。

### 2026-12-05

- **`b3a17c049d`** — `kfas_module: v1.3.4 FIFO main-shell watcher, non-persistent daily_enable, and version sync`
  - **改动文件**：`kfas_module/module.prop`、`kfas_module/customize.sh`、`kfas_module/service.sh`、`kfas_module/kfas_ctl.sh`、`kfas_module/kfas_watcher.sh`
  - **内容**：
    - `kfas_watcher.sh`：将 `logcat | while` 管道子 shell 改为 `tmpfs` 命名管道（`/dev/.kfas_ev_$$`）重定向，使 `CUR_KIND`、`CUR_PKG`、`CUR_PID` 与 `LAST_PKG` 常驻主 shell 并在 `logcat` 重连时完整保留会话状态；亮屏事件优先复用主 shell 缓存的 `LAST_PKG`，消除每次亮屏执行重型 `dumpsys activity activities` 的开销；补齐信号退出清理钩子；
    - `service.sh` & `kfas_ctl.sh`：修正开机执行顺序（先回放 `apply-saved` 再强制写 `daily_enable=0`），并从 `tuning.conf` 持久化白名单移除 `daily_enable`，保证重启后非游戏日常应用严格维持 100% 原生 WALT；
    - `module.prop` & `customize.sh`：同步模块版本至 `v1.3.4`（`10304`），安装脚本改为动态读取 `module.prop`。
  - **回退**：`git revert b3a17c049d`。

- **`0b2cc7d26f`** — `sched: refine walt_is_bg_prio_task READ_ONCE and init-only PELT cmdline guard`
  - **改动文件**：`kernel/sched/walt/walt.h`、`kernel/sched/walt/walt_cfs.c`、`kernel/sched/pelt.c`
  - **内容**：`walt_is_bg_prio_task()` 改用 `READ_ONCE(p->prio)` 消除无锁 `uclamp_eff_value()` 路径的数据竞争风险，并补全 `walt.h` / `walt_cfs.c` 中核容量适配注释；将 `kernel/sched/pelt.c` 的 WALT `sched_pelt_multiplier!=1` 拦截条件由宽泛的 `PF_KTHREAD` 收窄为 `(current->flags & PF_KTHREAD) && is_global_init(current)`（仅精确拦截 PID 1 `kernel_init` 在 `execve("/init")` 前执行的 `do_sysctl_args()` 启动命令行注入）并补充 `pr_info_once` 日志。
  - **回退**：`git revert 0b2cc7d26f`。

- **`914f45477c`** — `kfas: v1.3.4 idempotent session attach, devfreq pointer fastpath, and daily refinements`
  - **改动文件**：`drivers/kfas/kfas_internal.h`、`drivers/kfas/kfas_main.c`、`drivers/kfas/kfas_gpu.c`、`drivers/kfas/kfas_daily.c`
  - **内容**：
    - `kfas_main.c`：在 `kfas_session_start_locked()` 增加同进程幂等重入快路径（同时校验 `target_pid == leader->tgid` 与 `get_task_mm(leader) == target_mm`），重复挂载同一存活游戏进程时仅按需原位更新候选帧率列表，避免拆卸重挂 `uprobe` 或清空 FEAS 历史窗口；
    - `kfas_gpu.c`：在 `devfreq` tracepoint 入口增加 `READ_ONCE(g_gpu_df)` 指针直比快路径，首次懒绑定 GPU `devfreq` 后对非 GPU 设备及非活跃游戏会话实现零 `dev_name()`/`strstr()` 开销早退，并在 `"gpu"` 兜底匹配前排除 `"bw"`/`"bus"` 总线设备；
    - `kfas_daily.c`：当手动开启 `daily_enable=1` 时，`powersave`/`balance` 档位下 Tier 0 保持被动追踪（`mvp=false`）以避免放大日常滑动/视频时的同步 Binder MVP 抢占，将 Tier 2 杂项限幅收紧为显式 SDK/埋点线程名（仅 `powersave` 档额外纳入 `nice >= 10`），并在定时校验中当已限幅 Tier 2 线程 `demand >= 240` 时自动触发重扫松绑；升级 `KFAS_VERSION` 至 `1.3.4`。
  - **回退**：`git revert 914f45477c`。

### 2026-12-03

- **`0e99485604`** — `sched/walt: tune silver rtg_boost_freq, conservative_pl, and WALT PELT default`
  - **改动文件**：`kernel/sched/walt/cpufreq_walt.c`、`kernel/sched/walt/sysctl.c`、`kernel/sched/pelt.c`
  - **内容**：将 SM8550 小核簇 `DEFAULT_SILVER_RTG_BOOST_FREQ` 由 `1000000` 下调至 `787200 kHz`（对齐高通 SM8650 与同平台量产 `post-boot` 配置，避免轻交互将 `policy0` 钳位在 `1017.6 MHz`）；默认开启 `sysctl_sched_conservative_pl = 1`（仍支持 `/proc/sys/walt/sched_conservative_pl` 实时热切）；在 `CONFIG_SCHED_WALT` 下忽略开机命令行 `sysctl.kernel.sched_pelt_multiplier=4` 注入，保持 WALT 下 `1x` PELT 默认值并保留用户态运行时自由修改。
  - **回退**：`git revert 0e99485604`。

- **`202587807e`** — `sched/walt: restrict WALT_BINDER_MVP to stock RTG/RT and KFAS paths`
  - **改动文件**：`kernel/sched/walt/walt_cfs.c`
  - **内容**：部分回退 `c92a22bda8`，移除对常规 `nice <= -4` CFS 线程的宽泛同步 Binder `WALT_LOW_LATENCY_BINDER` 扩展（消除短视频/流媒体高优线程池导致的过度 IPI 抢占与跨簇迁移），保留高通原生 `RTG <-> RT` 路径、`WALT_LOW_LATENCY_KFAS` 同步继承路径以及 `binder_restore_priority_hook()` 空闲归还清理修复。
  - **回退**：`git revert 202587807e`。

- **`5fd1bff5ff`** — `Revert "sched/walt: uclamp based frequency guidance"`
  - **改动文件**：`kernel/sched/walt/walt.c`、`kernel/sched/walt/walt.h`
  - **内容**：回退 `b2b9f26eb8`（`WALT_CPUFREQ_UCLAMP` 入队/出队即时调频回调），消除绕过 16ms WALT 窗口配合非对称升降频限速引起的高频点滞留与多余调频开销；原生 `cpufreq_walt` 基于 `uclamp_rq_util_with()` 的频率下限钳位与 EAS 放核完整保留。
  - **回退**：`git revert 5fd1bff5ff`。

### 2026-12-01

- **`ac16f6c768`** — `kfas: v1.3.3 fix 120Hz perf=1000 ceiling ratchet and false mid-frame rescues`
  - **改动文件**：`drivers/kfas/kfas_internal.h`、`drivers/kfas/kfas_main.c`、`drivers/kfas/kfas_place.c`、`drivers/kfas/kfas_freq.c`
  - **内容**：修复 120 FPS 实测中 `perf_level` 被单次 16ms VSync 跳拍顶死 `1000/1000` 且 `mid_frame_rescues` 在 12.5ms 反复误触导致中/超大核频率上限失效的问题：
    - 将孤立单拍 VSync 跳拍判定放宽至 `crit_busy < exec_ceil_pct` 并校验 `win5_ns` 其余 4 帧无历史超时（`prev_misses == 0`），避免常规单拍 16ms 棘轮顶满 `1000`，同时连续或交替掉帧（如 `8/16/8/16ms`）仍立刻升频；缩短高档回落冷却并加快 `perf >= 650` 退坡；
    - 高刷（`>=90 FPS`）帧中救帧定时器改为 `2*budget + 1.5ms`（120Hz 约 `18.2ms`），跨过单拍 VSync 跳拍并收紧 `kfas_frame_cpu_busy_locked()` 忙度门控；
    - 修正 `opp_cap[]` 按 `[min_f..max_f]` 区间归一化以对齐 `kfas_pick_opp()` 避免越过能效拐点，且闲置超大核限频不再被 EM 向上跳档；
    - 下调默认 `crit_uclamp_min`（`200/220/280/360`），在 WALT 放核生效时允许底频护栏下探至 `160`，由动态 `scaling_max_freq` 天花板主导稳态控频。
  - **回退**：`git revert ac16f6c768`。

- **`ad3756cf79`** — `arm64: configs: enable CONFIG_KFENCE_DEFERRABLE in sm8550_custom_GKI`
  - **改动文件**：`arch/arm64/configs/vendor/sm8550_custom_GKI.config`
  - **内容**：启用上游 `CONFIG_KFENCE_DEFERRABLE=y`（`lib/Kconfig.kfence`），将 KFENCE 500ms 采样定时器切换为可延迟模式，在保留活跃核内存抽检的同时避免周期性强制唤醒空闲 CPU；零 ABI/KMI 影响。
  - **回退**：`git revert ad3756cf79`。

- **`3d4e608b7d`** — `erofs: avoid useless loops in z_erofs_pcluster_readmore() when reading beyond EOF`
  - **改动文件**：`fs/erofs/zdata.c`
  - **上游来源**：Linux 主线提交 `936aa701d82d397c2d1afcd18ce2c739471d978d`（原作者：Chunhai Guo `<guochunhai@vivo.com>`，Reviewed-by：Gao Xiang、Yue Hu、Chao Yu）
  - **内容**：在 `z_erofs_pcluster_readmore()` 的逆向预读循环增加 `cur < i_size_read(inode)` 上界约束，避免偏移越过文件尾时对无效页索引空转。
  - **回退**：`git revert 3d4e608b7d`。

- **`37dcd39ea7`** — `mm/mglru: remove stale while-loop in inc_max_seq()`
  - **改动文件**：`mm/vmscan.c`
  - **上游来源**：对应 Android Common Kernel 提交 `12fb1c3ef509`（`mm: multi-gen LRU: fix a race in inc_max_seq()`）的完整逻辑清理
  - **内容**：移除 `inc_max_seq()` 中遗留在 `if (inc_min_seq()) continue; ... goto restart;` 上方的旧 `while (!inc_min_seq())` 循环，避免单次推进成功后重复调用 `inc_min_seq()`。
  - **回退**：`git revert 37dcd39ea7`。

- **`6bec1bc341`** — `sched/walt: filter background-priority threads from cgroup uclamp/boost inflation`（**可随时热关/单撤**）
  - **改动文件**：`kernel/sched/walt/walt.h`、`kernel/sched/walt/walt.c`、`kernel/sched/walt/walt_cfs.c`、`kernel/sched/walt/walt_lb.c`、`kernel/sched/walt/sysctl.c`
  - **内容**：针对 PowerHAL `INTERACTION`/`LAUNCH` 期间将 `top-app`/`foreground` `cpu.uclamp.min` 抬至 `30%~50%`、置 `latency_sensitive=1` 并清零 `sched_min_task_util_for_uclamp`，导致前台进程内 Android 后台优先级线程（`THREAD_PRIORITY_BACKGROUND`，`nice >= 10`，`prio >= 130`）被批量推上中大核/超大核并拉高小/中核频点地板的问题，在 `sched_walt` 模块内新增 `/proc/sys/walt/sched_bg_prio_filter`（默认 `130`，支持写 `0` 实时关闭或 `124..139` 调节）与动态优先级判定 `walt_is_bg_prio_task()`（读取动态 `p->prio`，发生 PI/Binder 优先级继承时自动恢复升压；显式逐线程设置 `uclamp_min` 时不干涉）：
    - 挂载 `android_rvh_uclamp_eff_get` 在源头剔除命中的 CFS 线程对 cgroup `UCLAMP_MIN` 的继承，避免回落小核后触发 A510 频点钳位或无效 `WALT_CPUFREQ_UCLAMP` 回调；
    - 在 WALT 选核与均衡路径跳过 cgroup `boost`、`uclamp` 升压、`latency_sensitive`、RTG `skip_min`、`sched_early_up/down` 提前迁移阈值与金核向超大核溢出，同时保留 `uclamp_max` 不变并在 `walt_lb` 放行轻载回迁小核，重负载仍由 EAS 自然溢出中核。
  - **运行时控制 / 回退**：`echo 0 > /proc/sys/walt/sched_bg_prio_filter` 实时关闭对照；源码回退 `git revert 6bec1bc341`。

### 2026-11-30

- **`6e7f16151c`** — `ci(ak3): preserve unified vendor_boot recovery modules and modules.load.recovery`
  - **改动文件**：`.github/scripts/stage_modules.py`、`.github/scripts/pack_anykernel.sh`
  - **根因与修复**：LineageOS 24.0 在 SM8550（`socrates`/`vermeer`/`fuxi`/`nuwa`）采用 `BOARD_EXCLUDE_KERNEL_FROM_RECOVERY_IMAGE := true`，`recovery` 分区不含任何 `.ko` 模块，而 `vendor_boot` 仅含单个 `platform` ramdisk，同时存放全部 326 个 `first_stage + recovery` 驱动以及 `modules.load`（101 行，正常开机）与 `modules.load.recovery`（326 行，Recovery/`fastbootd` 启动）。旧版 `pack_anykernel.sh` 仅按 `modules.load` 行数（`101 ≤ 200`）判定，误删了 `modules.load.recovery` 与 225 个 Recovery 必需驱动（UFS PHY、显示、触控、PMIC/GLINK 等），导致 Recovery 与 `fastbootd` 卡在第一屏。现改为在 `stage_modules.py` 统一构建含双加载清单的 `vendor_boot` 模块树，并在 `pack_anykernel.sh` 增设编译期断言与单目录自愈逻辑（兼顾分拆多 ramdisk 布局），彻底修复 Recovery/`fastbootd` 启动。
  - **回退说明（还原原厂内核正确姿势）**：`vendor_dlkm` 属 `super` 逻辑动态分区，不可在 Bootloader Fastboot 直接刷写，需在 `fastbootd` 下刷入（`fastboot flash boot boot.img && fastboot flash vendor_boot vendor_boot.img && fastboot reboot fastboot && fastboot flash vendor_dlkm vendor_dlkm.img`）。

### 2026-11-28

- **`c92a22bda8`** — `sched/walt: extend WALT_BINDER_MVP inheritance for sync UI IPC`（**后续已由 `202587807e` 收窄为原生 RTG/RT + KFAS 路径并保留归还清理**）
  - **改动文件**：`kernel/sched/walt/walt_cfs.c`
  - **内容**：针对 AOSP/LineageOS 中 `RenderThread`、`wmshell.*`、`ll.splashscreen` 与 `top-app` 高优 UI 线程运行在 `SCHED_NORMAL`（`nice -4..-10`）而非 `SCHED_FIFO` 导致原生 `walt_binder_low_latency_set()` 漏判同步 UI Binder IPC 的盲区，仅对同步事务（`sync == true`，不触碰 `oneway` 异步事务）扩展 `WALT_LOW_LATENCY_BINDER` 触发条件（覆盖任意 RT 线程本身及 `prio <= DEFAULT_PRIO - 4` 的 `top-app` RTG / 关键 UI 动画线程），复用高通原生 `WALT_BINDER_MVP`（自带 3ms `WALT_MVP_SLICE`、`task_util < 325` 与 500ms/100ms MVP 节流保护，不强改 `SCHED_FIFO`）；并在 `binder_restore_priority_hook()` 中当 Binder 线程结束全部事务回到空闲等待时精准清除借出的 `WALT_LOW_LATENCY_BINDER` 标签。
  - **回退**：`git revert c92a22bda8`（注：`202587807e` 已移除宽泛 CFS 触发分支）。

- **`b2b9f26eb8`** — `sched/walt: uclamp based frequency guidance`（**后续已由 `5fd1bff5ff` 回退**）
  - **改动文件**：`kernel/sched/walt/walt.h`、`kernel/sched/walt/walt.c`
  - **上游来源**：Qualcomm Innovation Center（CLO WALT，原作者：Ashay Jaiswal `<quic_ashayj@quicinc.com>`，`Change-Id: I2535a4327cb602859f51808ae9a2583624f1b2ab`）
  - **内容**：在 `struct walt_rq` 中追踪每运行队列 `uclamp_limit[UCLAMP_CNT]`，当 `enqueue`/`dequeue` 导致队列 `uclamp_min` 或 `uclamp_max` 变化时立刻触发 `waltgov_run_callback(rq, WALT_CPUFREQ_UCLAMP)` 通知 `cpufreq_walt` 调频（仍受 `waltgov` 升降频限速约束），不必等待 16ms 窗口 rollover。若后续实测发现回调过密或功耗不理想，可直接单独回退本提交。
  - **回退**：`git revert b2b9f26eb8`。

- **`96c41e2a06`** — `sched/walt: fix RCU pd access and prevent pipeline task collisions`
  - **改动文件**：`kernel/sched/walt/walt.c`、`kernel/sched/walt/walt_cfs.c`、`kernel/sched/walt/walt_lb.c`
  - **上游来源**：Qualcomm Innovation Center（`LineageOS/android_kernel_qcom_sm8650` 提交 `9b17ab90d42e`、`0f8077d65503`、`ab41af2f79b1`）
  - **内容**：`walt_init()` 中检查 `rd->pd` 改用 `rcu_access_pointer()` 避免非 RCU 读锁上下文误用 `rcu_dereference()`；`PIPELINE_FASTPATH` 放行 `p == rq->curr`；主动负载均衡 `need_active_lb()` 避免将 pipeline 任务迁移到当前正在跑另一 pipeline 任务的目标核。
  - **回退**：`git revert 96c41e2a06`。

- **`9ea92c4a77`** — `sched/walt: always return active cpu as nohz timer target`
  - **改动文件**：`kernel/sched/walt/core_ctl.c`、`kernel/sched/walt/walt.h`、`kernel/sched/walt/walt_halt.c`
  - **上游来源**：Qualcomm Innovation Center（`LineageOS/android_kernel_qcom_sm8650` 提交 `949b34305580`、`53e81c1e703e`，原作者：Ashay Jaiswal `<quic_ashayj@quicinc.com>`）
  - **内容**：导出 `cpus_paused_by_us` 并在 `android_rvh_get_nohz_timer_target()` 中将未暂停核集合与 `cpu_active_mask` 求交集，杜绝将 nohz 定时器分派到 offline 核；在全活动核暂停时优先选择 `core_ctl` 暂停核而非外部冻结核。
  - **回退**：`git revert 9ea92c4a77`。

- **`5d9578f62e`** — `sched/walt: Skip newidle balance if a wakeup is pending on a cpu`
  - **改动文件**：`kernel/sched/walt/walt_lb.c`
  - **上游来源**：Qualcomm Innovation Center（`LineageOS/android_kernel_qcom_sm8650` 提交 `b8c74e807ad4`，并修正原提交 `done = 0` 指针笔误为 `*done = 0`）
  - **内容**：当 `this_rq->ttwu_pending` 为真（当前核已有待唤醒任务）时跳过跨核 `walt_newidle_balance()` 扫描，降低唤醒延迟与无效空转开销。
  - **回退**：`git revert 5d9578f62e`。

- **`36879c4901`** — `sched/walt: Fix updating of task cpu cycles without rq lock`
  - **改动文件**：`kernel/sched/walt/walt.c`
  - **上游来源**：Qualcomm Technologies（`LineageOS/android_kernel_qcom_sm8650` 提交 `1c7d1d3a6b60`）
  - **内容**：修复 `migrate_busy_time_subtraction()` 在未持有目标核 `rq->lock` 时调用 `update_task_cpu_cycles()` 并发修改目标核 `wrq->cycles` 与 `last_cc_update` 的竞态，改为在 `use_cycle_counter` 启用时直接调用 `qcom_cpufreq_get_cpu_cycle_counter(new_cpu)`。
  - **回退**：`git revert 36879c4901`。

- **`7da13eeff9`** — `sched/walt: add support for throttling MVP tasks`
  - **改动文件**：`kernel/sched/walt/walt.h`、`kernel/sched/walt/walt.c`、`kernel/sched/walt/walt_cfs.c`
  - **上游来源**：Qualcomm Innovation Center（`LineageOS/android_kernel_qcom_sm8650` 提交 `74ce9568e59f`，原作者：Ashay Jaiswal `<quic_ashayj@quicinc.com>`）
  - **内容**：为每运行队列引入 MVP 防饿死节流机制（单核连续 MVP 执行超 `500ms` 时暂缓 MVP 抢占 `100ms` 放行普通 CFS 任务），并在 `walt_cfs_replace_next_task_fair()` 补齐节流到期自动解除检查，避免空闲唤醒场景下节流状态残留。
  - **回退**：`git revert 7da13eeff9`。

- **`6083cc6cfb`** — `sched/walt: move MVP task at front of mutex waiter`
  - **改动文件**：`kernel/sched/walt/Makefile`、`kernel/sched/walt/mvp_locking.c`、`kernel/sched/walt/walt.h`、`kernel/sched/walt/walt.c`
  - **上游来源**：Qualcomm Innovation Center（`LineageOS/android_kernel_qcom_sm8650` 提交 `23f22d68b272`）
  - **内容**：挂载 `android_vh_alter_mutex_list_add` vendor hook，使 WALT MVP 任务（含 `WALT_BINDER_MVP` 与 `WALT_LL_PIPE_MVP`）在内核 `mutex` 阻塞等待队列中直接排到非 MVP 等待者之前，缓解锁竞争导致的优先级反转掉帧。
  - **回退**：`git revert 6083cc6cfb`。

- **`e13b58d6c9`** — `sched/walt: Honor scaling_min_freq/scaling_max_freq`
  - **改动文件**：`kernel/sched/walt/cpufreq_walt.c`
  - **上游来源**：Qualcomm Innovation Center（`LineageOS/android_kernel_qcom_sm8650` 提交 `c7920924ec33`，原作者：Shivnandan Kumar `<quic_shivnand@quicinc.com>`）
  - **内容**：拆分 `__waltgov_update_next_freq()`，使 `waltgov_limits()` 在 `scaling_min_freq`/`scaling_max_freq` 变化时绕过 `up/down_rate_delay_ns` 限速立即执行频率切换。
  - **回退**：`git revert e13b58d6c9`。

### 2026-11-26

- **`6efadb0182` / `64b404b583`** — `mm/zsmalloc: backport upstream Linux 6.6 LTS zsmalloc for 5.15`
  - **改动文件**：`mm/zsmalloc.c`、`include/linux/zsmalloc.h`、`mm/Kconfig`、`arch/arm64/configs/vendor/sm8550_custom_GKI.config`、`.github/workflows/build_full_kernel.yml`
  - **内容**：
    - 移植上游 **Linux 6.6 LTS（`linux-6.6.y @ 6183c6579356`）** `mm/zsmalloc.c` 与 `include/linux/zsmalloc.h`（上游主要作者：Sergey Senozhatsky、Minchan Kim、Nhat Pham、Harry Yoo）：
      - 引入可配置 `zspage` 页链长度 `CONFIG_ZSMALLOC_CHAIN_SIZE`（范围 `4..16`，默认 `8`，同步在共享片段 `sm8550_custom_GKI.config` 显式设为 `8`）及 `calculate_zspage_chain_size()`、`ISOLATED_BITS=5`；
      - 引入 12 级细粒度占用率分组（`ZS_INUSE_RATIO_0` ~ `ZS_INUSE_RATIO_100`）提升压缩页拼接密度与整理效率；
      - 同步 6.6 `pool->lock` + 每 `zspage->lock` 简化锁模型（移除旧句柄位自旋锁与迁移期 `zspage` 列表隔离）、`local_lock_t` 每核映射区锁、`zspage->huge` 位域、`compaction_in_progress` 并发整理防护及 `zs_lookup_class_index()` 导出，并保留 `!CONFIG_COMPACTION` 下清除 `__GFP_MOVABLE` 的修复；
    - 极简 5.15 兼容适配：保留 5.15 `zsmalloc_mnt` 伪文件系统 + 模块级共享 `zsmalloc_inode` 与 `address_space_operations` 替代 6.x `movable_operations`，适配单参 `register_shrinker()`、`CONFIG_ZPOOL` 四参 `zs_zpool_create()` 与 `migrate_write_lock_nested()` 的 `write_lock()` 回退（5.15 无 `write_lock_nested()`），保持全部既有 `zs_*` 导出符号与 `zram.ko` 100% 二进制接口兼容。
  - **回退**：`git revert 64b404b583 6efadb0182`。

- **`a52e82d93f`** — `ci: unify full kernel build workflow, modularize packaging scripts, and remove obsolete workflows`
  - **改动文件**：删除 `.github/workflows/apply_patches.yml` 与 `.github/workflows/build_kernel.yml`；新增 `.github/scripts/stage_modules.py` 与 `.github/scripts/pack_anykernel.sh`；重构 `.github/workflows/build_full_kernel.yml` 与 `.github/workflows/sync_upstream.yml`
  - **内容**：
    - 移除高危遗留脚本 `apply_patches.yml`（原检测 `lib/lz4/lz4armv8` 存在性，在升级纯上游 LZ4 v1.11.1 后若误触会覆盖破坏源码）与冗余的旧版单刷 `Image` 工作流 `build_kernel.yml`；
    - 将 800 行巨型 YAML 内嵌的 Python 模块分拣脚本与 AnyKernel3 打包脚本抽离至 `.github/scripts/`，构建前自动执行 `python3 -m py_compile` 与 `bash -n` 静态校验；
    - 补齐 `vermeer`（Redmi K70）在 `vendor_dlkm` 中缺失的 `aw882xx_dlkm.ko` 功放驱动，四款机型模块清单与 LineageOS 24.0 `BoardConfig.mk` 100% 对齐，并对 `recovery` 模块缺失同样严格报错拦截；
    - `build_full_kernel.yml` 串联加载 `vendor/sm8550_custom_GKI.config`，校验 `default_iosched` 对应的 Kconfig 确已内置，并在 Step Summary 与 Release 正文补全调度器、预读值及外置驱动仓信息；
    - `sync_upstream.yml` 补充 `concurrency` 并发锁、安全数组解析 `prefer_theirs_paths` 与 `$GITHUB_STEP_SUMMARY` 报告。
  - **回退**：`git revert a52e82d93f`。

- **`ca421f6401`** — `arm64: configs: extract shared sm8550_custom_GKI.config and keep socrates_GKI.config upstream-clean`
  - **改动文件**：新增 `arch/arm64/configs/vendor/sm8550_custom_GKI.config`；还原 `arch/arm64/configs/vendor/socrates_GKI.config`
  - **内容**：将此前全部堆在 `socrates_GKI.config` 中的定制配置抽离至跨机型共享片段 `sm8550_custom_GKI.config`，使 `fuxi` / `nuwa` / `vermeer` 构建同样完整生效且 `socrates_GKI.config` 恢复为 100% 纯净 LineageOS 上游版本，避免日后合并冲突。
  - **回退**：`git revert ca421f6401`。

- **`ddc396dcb5`** — `block/rekernel: fix SSG and Re-Kernel RCU UAFs, harden default iosched/readahead, and tidy Kconfig`
  - **改动文件**：`block/blk.h`、`block/Kconfig`、`block/elevator.c`、`block/blk-sysfs.c`、`block/ssg-cgroup.h`、`block/ssg-cgroup.c`、`block/ssg-iosched.c`、`drivers/rekernel/rekernel_binder.c`、`include/linux/lz4.h`
  - **内容**：
    - 修复 `block/ssg-cgroup.c` 中 `ssg_blkcg_shallow_depth()` 在 `rcu_read_unlock()` 后解引用 `ssg_blkg` 的 RCU UAF 竞态，并将 `rqi->blkg` 的查找、引用计数（`blkg_tryget` / `blkg_put`）与增减计数完整封装进 `ssg-cgroup.c`，消除异步请求完成路径的 `blkg` UAF 隐患；同时补齐 `map_nr` / `root_blkg` / `rq_info_nr` 边界防御并将 `ssg_blkg_files` 设为 `static`；
    - 修复 `drivers/rekernel/rekernel_binder.c` 中 `line_binder_alloc_new_buf_locked()` 在 `rcu_read_unlock()` 后访问 `find_task_by_vpid()` 返回的 `task_struct` 的 RCU UAF 隐患；
    - 消除 `block/elevator.c` 与 `block/blk-sysfs.c` 中重复的 `is_init_or_init_child()`，统一抽至 `block/blk.h` 的 `blk_is_init_caller()`（使用内核标准 `is_global_init()`）；
    - 将 `block/elevator.c` 的 `default_iosched` 参数由 `charp` 改为固定缓冲区 `module_param_string` + `strim()` 去换行，消除运行时改写的并发 `kfree` UAF 与尾部换行匹配失败问题，顺手清除空 `#ifdef` 残留；
    - `block/blk-sysfs.c` 增加 `#ifdef CONFIG_DEFAULT_READ_AHEAD_KB` 保护及 `ra_kb > 0` 判定，避免 init 显式写 `0` 关闭预读（如 ZRAM）时被误拉高到 `128 KB`；
    - 将 `config DEFAULT_READ_AHEAD_KB` 移入 `block/Kconfig` 的 `if BLOCK` 块内，并为 `include/linux/lz4.h` 补齐文件末尾换行符。
  - **回退**：`git revert ddc396dcb5`。

### 2026-11-25

- **`1f96441463`** — `lib/lz4: route in-place decompression to safe_decode and disable LZ4_WILDCOPY64`
  - **改动文件**：`lib/lz4/lz4.c`、`lib/lz4/Makefile`
  - **内容**：修复上游 LZ4 `v1.11.1` 在 `aarch64` 默认启用 `LZ4_WILDCOPY64=1`（64B 快拷越界）超出 EROFS 48B 原地解压安全边距、导致 `/vendor` `/odm` 报 `z_erofs_lz4_decompress_mem: failed to decompress -3` 的问题；在 `LZ4_decompress_generic()` 中将重叠原地解压路由至 `safe_decode`（`8B wildcopy + memmove`）并设 `-DLZ4_WILDCOPY64=0`，同时保持 ZRAM/F2FS 满速 `LZ4_FAST_DEC_LOOP=1`。
  - **回退**：`git revert 1f96441463`。

- **`9b26dba603` / `3ae415be06`** — `block: elevator: match vendor_init subcontext (PPID 1) and expose default_iosched param`
  - **改动文件**：`block/elevator.c`
  - **内容**：暴露 `/sys/module/elevator/parameters/default_iosched` 参数消除 Clang 22 常量条件告警，并复用 `is_init_or_init_child()`（同时匹配 PID 1 与 Android Treble `vendor_init` PPID 1 子进程），确保开机无损直落 `[ssg]` 且开机后随时可自由热切。

- **`e28486f19a`** — `block: add Kconfig direct defaults for I/O scheduler and read_ahead_kb`
  - **改动文件**：`block/Kconfig.iosched`、`block/Kconfig`、`block/elevator.c`、`block/blk-sysfs.c`、`mm/backing-dev.c`、`block/blk-settings.c`、`arch/arm64/configs/vendor/socrates_GKI.config`、`.github/workflows/build_full_kernel.yml`
  - **内容**：
    - 新增 `CONFIG_DEFAULT_IOSCHED`（默认 `"ssg"`），用 Kconfig 通用无损指定默认调度器，替换原硬编码；`enforce_default_iosched_on_init` 仅对开机 init 写 `bfq` 生效，保留全部调度器随时热切；
    - 新增 `CONFIG_DEFAULT_READ_AHEAD_KB`（默认 `128`），在 `mm/backing-dev.c` 与 `block/blk-settings.c` 原生直接初始化 `ra_pages`，并将 `blk-sysfs.c` 由原先的全局硬上限 `max_read_ahead_kb` 改为仅规范 `init` 及 `init` 直属子服务（如 `kernel-post-boot`）的直接默认值 `default_read_ahead_kb`，开机后用户手动调整任意大小不再受限；
    - 在 GitHub Actions `build_full_kernel.yml` 暴露 `default_iosched` 与 `default_read_ahead_kb` 下拉菜单，构建时即可无损直选。
  - **运行时控制 / 回退**：`/sys/module/elevator/parameters/{default_iosched,enforce_default_iosched_on_init}`、`/sys/module/blk_sysfs/parameters/{default_read_ahead_kb,enforce_default_ra_on_init}`；源码回退 `git revert e28486f19a`。

- **`4e659c6a61`** — `block: elevator: default to Samsung SSG and keep it across init bfq override`
  - **改动文件**：`block/elevator.c`
  - **内容**：在 `elevator_get_default()` 与 `elv_iosched_store()` 初步引入 SSG 默认策略（后由 `e28486f19a` 通用化为 Kconfig 参数）。

- **`1cdd5b43f8` / `f429c9c707` / `4e7132d0d3`** — `lib/lz4: upgrade to pure upstream LZ4 v1.11.1 and drop lz4armv8 NEON`
  - **改动文件**：`lib/lz4/{Makefile,lz4.h,lz4.c,lz4hc.h,lz4hc.c}`、删除 `lib/lz4/lz4armv8/*`、`crypto/lz4.c`、`crypto/lz4hc.c`、`fs/f2fs/compress.c`、`fs/incfs/data_mgmt.c`
  - **内容**：切换为纯上游 **`lz4/lz4 v1.11.1`**（极简内核 `LZ4_FREESTANDING` / `wrkmem` / 19 个标准 `EXPORT_SYMBOL` 胶水与 `LZ4HC_HEAPMODE=1` 防内核栈溢出），彻底移除树外 `lz4armv8` NEON 汇编路径，消除 4KB ZRAM 解压的 FPU 切换/关抢占开销。

- **`1c3905a812`** — `block: port Samsung SSG I/O scheduler with cgroup support for Linux 5.15`
  - **改动文件**：`block/ssg-iosched.c`、`block/ssg-cgroup.c`、`block/ssg-cgroup.h`、`block/Kconfig.iosched`、`block/Makefile`、`arch/arm64/configs/vendor/socrates_GKI.config`
  - **内容**：移植三星 SM8550 同源 **SSG**（SamSung Generic）I/O 调度器及 `ssg-cgroup` 模块至 Linux `5.15.225`（零 `include/linux/` 结构体改动）；针对 LineageOS 原生 `/dev/blkio` 优化 `ssg_blkcg_cpd_init()`（根组 `100`，子组 `/dev/blkio/background` 默认 `25` 浅队列限流）。

- **`4b54adb8d8` / `7377105e85`** — `block: backport ADIOS v3.3.0 I/O scheduler for Linux 5.15`
  - **改动文件**：`block/adios.c`、`block/Kconfig.iosched`、`block/Makefile`、`arch/arm64/configs/vendor/socrates_GKI.config`
  - **内容**：引入单文件 **ADIOS v3.3.0**（Adaptive Deadline I/O Scheduler），适配 Linux 5.15 合并与比较回调，内置启用以供随时热切换对比。

- **`16841ec045`** — `sched: backport mainline idle/rt/misfit and asym-idle balance fixes`
  - **改动文件**：`kernel/sched/idle.c`、`kernel/sched/rt.c`、`kernel/sched/fair.c`
  - **内容**：保留高通原生 `sched_walt` EAS 主干，合入 4 项 Linux 主线精准修复（去除 `do_idle` 多余 `rmb()`、跳过 `rto_next_cpu` 空推送、`migrate_misfit` 不污染均衡计数与间隔、`_nohz_idle_balance` 升序小核优先）。

- **`71349d892e`** — `mm/block: set default MGLRU min_ttl_ms to 1000 and cap queue read_ahead_kb to 128`
  - **改动文件**：`mm/vmscan.c`、`block/blk-sysfs.c`
  - **内容**：将 MGLRU `lru_gen_min_ttl` 默认初始化为 `HZ`（`1000 ms`），并初步限制 `read_ahead_kb`（后由 `e28486f19a` 改为无损 init 默认值方案）。

- **`b6ae314955`** — `arm64: configs: socrates: enable WQ_POWER_EFFICIENT_DEFAULT and ZRAM writeback`
  - **改动文件**：`arch/arm64/configs/vendor/socrates_GKI.config`（现已迁移至 `sm8550_custom_GKI.config`）
  - **内容**：开启 `CONFIG_WQ_POWER_EFFICIENT_DEFAULT=y`、`CONFIG_ZRAM_WRITEBACK=y` 与 `CONFIG_ZRAM_MEMORY_TRACKING=y`。

- **`898d43cf65` / `57a323239e`** — `ci: fix ccache path, deduplicate dist artifacts, and optimize runner setup`
  - **内容**：修复 Ubuntu 24.04 `ccache` 路径、启用压缩与 sloppiness、消除 `dist/` 产物套娃、按需释放磁盘并输出 Step Summary。

- **`0a4a5ba1aa`** — `ci: fix AnyKernel3 vendor_dlkm flashing for Xiaomi SM8550 super layout`
  - **内容**：修复 SM8550 动态分区 `super` 下 `vendor_dlkm` 刷入逻辑，镜像不超分区大小时采用原位 `dd` + SHA256 逐字节校验。

- **`f855a05e6c`** — `arm64: configs: socrates: set LZ4 as default ZRAM compression algorithm`
  - **内容**：将默认 ZRAM 压缩算法设为 `lz4`。

### 2026-11-24

- **`fe4c103e68`** — `drivers: rekernel: integrate built-in Re-Kernel v11.7`
  - **内容**：源码内建 Re-Kernel v11.7（`CONFIG_REKERNEL=y`，Generic Netlink），配合墓碑模块实现内核级冻结通信。

- **`9f4c1cb614`** — `net: usb: ax88179_178a: restore vendor ASIX driver compatible with ax_main`
  - **内容**：修复合并上游 `5.15-lts` 后 `ax88179_178a` 与高通/厂商 `ax_main` 驱动符号不兼容问题。

- **`a9f9040f4f`** — `Merge remote-tracking branch 'upstream/android13-5.15-lts' into lineage-24.0`
  - **内容**：合并 Google Android Common Kernel `android13-5.15-lts` 上游安全与稳定性补丁至 `5.15.225`。

- **`15bd99870d` / `135e36be94` / `4242ee0558` / `4eb300f9bf`** — 三合一完整内核构建与上游同步工作流初版建立。

- **`d3d7d6a5eb`** — `arm64: socrates: enable RCU_LAZY by default and apply mm/f2fs micro-optimizations`
  - **内容**：默认开启 `RCU_LAZY`；`list_lru_count_one()` 快路径跳过多余 RCU 读锁；F2FS 紧急 GC 休眠由 500ms 缩至 50ms。

- **`49e2ddf0d9`** — 默认静默 AVC 审计与 Binder 调试日志
  - **内容**：默认静默 SELinux AVC audit 刷屏日志（保留 `disable_audit_log` 运行时模块参数可随时恢复）及 Binder debug 日志。

- **`4678a3a783`** — `kernel: backport safe ARM64 micro-opts and power/wakeup cleanups`
  - **内容**：ARM64 `clear_page` 16B 对齐、`copy_template` 流式预取；消除冗余 `s2idle_wake()`；最小化 `alarmtimer` 唤醒超时；PCI PME 轮询放宽至 4s；降级 IRQ affinity 日志级别。

- **`5ccf5ad45e` / `73d35f405f` / `54c1ff8226` / `6185ce2721` / `47fa49c155`** — TCP BBRv3 + FQ qdisc 与 F2FS 拥塞停顿 / 最小 fsync 块数优化。

---

## 三、可选项与后续可调整清单（支持单项快速回退/验证）

| 状态 | 特性 | Commit SHA | 说明与后续调整方式 |
| :--- | :--- | :--- | :--- |
| **已合入（可随时热关/单撤）** | WALT 后台优先级去 cgroup 升压过滤（`sched_bg_prio_filter`） | `6bec1bc341` / `0b2cc7d26f` | 过滤 `prio >= 130`（`nice >= 10`）且无逐线程 `uclamp_min` 的后台线程免受 `top-app`/`foreground` 升压广播误伤；运行时写 `0` 至 `/proc/sys/walt/sched_bg_prio_filter` 即时回退原版行为 |
| **已合入（支持运行时热调）** | 小核 `rtg_boost_freq=787.2MHz` 与 `sched_conservative_pl=1` | `0e99485604` | 可通过 `/sys/devices/system/cpu/cpufreq/policy0/walt/rtg_boost_freq` 与 `/proc/sys/walt/sched_conservative_pl` 实时切换对比，或 `git revert 0e99485604` 撤回 |
| **已回退（`5fd1bff5ff`）** | WALT `uclamp` 频导回调（`WALT_CPUFREQ_UCLAMP`） | `b2b9f26eb8` / `5fd1bff5ff` | 实测绕过 16ms 窗口在短视频等场景引发高频点滞留，已由 `5fd1bff5ff` 完整回退（A/B 热测滑动功耗显著下降） |
| **已收窄（`202587807e`）** | 同步 Binder `WALT_BINDER_MVP` 范围与归还清理 | `c92a22bda8` / `202587807e` | 已移除 `nice <= -4` 宽泛触发，仅保留原生 `RTG<->RT`、`WALT_LOW_LATENCY_KFAS` 与 `binder_restore_priority_hook()` 空闲清理修复 |
| **待观察（暂未合入）** | 同核竞争抢占优化（BORE / EEVDF 思路） | — | 仅影响同核 CFS 抢占顺序、不干涉 WALT 选核/调频；待当前版本实测确认重并发前台是否仍有痛点后再做 A/B 评估 |
| **待观察（暂未合入）** | `/vendor/etc/powerhint.json` `INTERACTION` 参数 | — | 仅在当前原生状态实测抓到明确耗电/掉帧 trace 证据后再评估，不做盲目覆盖 |

---

## 四、已评估但主动排除（未合入）的项（防重复踩坑）

1. **更换第三方魔改 Clang 工具链**：放弃。当前 ROM（LineageOS 24.0）与 `sm8550-modules` 及 YukiSU LKM（依赖 `vmlinux.btf` 与 `clang-cfi/.cfi_jt`）均针对 AOSP Clang 22.0.2 (`r596125`) 验证，换工具链易导致 CFI/BTF 不兼容不开机。
2. **源码内置 KernelSU/YukiSU**：放弃。保持主内核纯净，使用 `init_boot` LKM 方案实现内核与 Root 解耦，换内核不掉 Root 且便于上游 LTS 合并。
3. **高侵入内存回收魔改（如 `kshrink_slabd` / `kshrink_lruvecd` / `mi_rmap`）与 HyperOS 专属模块（`mi_sw_sync` / `unionpower` / `sew_audit`）**：放弃。侵入 `mm/` 核心代码极易引起上游合并冲突与记账/竞态问题，且 LineageOS 24.0 环境下原厂 MGLRU 已足够稳定。
4. **实验性调度大改（`launch_boost` / `sew_yield_penalty` / 强切 RT 的 Binder 调度 / 第三方覆盖式 sysfs 调度脚本）**：放弃。12 GB RAM + 骁龙 8 Gen 2 下原生 `vendor.power-hal-aidl` + 高通 `sched_walt` 已具备良好表现。

---

## 五、排错与快速回退速查

- **按单项精确回退**：在 Git 仓库中直接执行 `git revert <Commit SHA>` 即可干净撤销对应特性。
- **常见运行时验证命令（手机 Root 终端）**：
  ```sh
  uname -a                                                        # 核对内核版本与提交号
  cat /proc/sys/net/ipv4/tcp_congestion_control                   # 应为 bbr3
  cat /proc/sys/net/core/default_qdisc                            # 应为 fq
  cat /sys/kernel/mm/lru_gen/enabled                              # 应为 0x0003
  cat /sys/kernel/mm/lru_gen/min_ttl_ms                           # 应为 1000
  cat /sys/block/sda/queue/read_ahead_kb                          # 应为 128
  cat /sys/block/sda/queue/scheduler                              # 应为 [ssg]（同时包含 adios/bfq/kyber/mq-deadline 可热切）
  cat /sys/module/elevator/parameters/default_iosched             # 应为 ssg
  cat /sys/module/elevator/parameters/enforce_default_iosched_on_init # 应为 Y
  cat /sys/module/blk_sysfs/parameters/default_read_ahead_kb      # 应为 128（仅规范 init 开机非零写入，手动调整不受限）
  cat /sys/module/workqueue/parameters/power_efficient            # 应为 Y
  cat /sys/block/zram0/comp_algorithm                             # 应包含 [lz4]
  ls /sys/block/zram0/backing_dev                                 # 应存在（ZRAM Writeback 接口）
  cat /dev/blkio/background/blkio.ssg.max_available_ratio         # 应为 25
  cat /proc/sys/walt/sched_bg_prio_filter                         # 应为 130（写 0 实时关闭对照）
  ```
