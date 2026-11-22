# 阶段 0 · UE 5.8.4 参考编辑器实测

本次从本地 `5.8` 分支的提交 `f97cae4acf019789ed431e0ac28d47e15422784c` 构建 `LumenReferenceEditor Win64 Development`。测试主机使用 Windows 11、i9-12900KF、64 GiB 内存和 Radeon RX 7900 XTX。首次构建在 `F:\LumenReferenceBuild\UE5.8.4` 完成。当前从 `D:\files\GitHub\UnrealEngine` 启动和重编。[复现步骤](README.md)

## 编译前裁剪与构建回执

| Clang 20.1.8 的 UBT 导出 | 模块 | 二进制目标 | 提供模块的插件 |
| --- | ---: | ---: | ---: |
| 项目专用编辑器 | 681 | 596 | 39 |
| ShaderCompileWorker | 163 | 67 | 0 |
| 原生 UnrealEditor | 2,469 | 2,297 | 845 |

专用目标比原生目标少 1,788 个模块。项目显式启用 HairStrands，编辑器回执中的 `BuildPlugins` 共 38 项，与 HairStrands 的 Win64 Editor 描述符闭包完全一致。第 39 个提供模块的插件是 `UnsavedAssetTracker`，其模块 `UnsavedAssetsTracker` 由编辑器状态栏等模块引用。原生目标仅导出构建图，因此此次对照能量化范围差异，全量编辑器的编译耗时与体积未实测。[依赖审计](Audit/README.md)

## 构建成本

| 项目 | 本机实测 |
| --- | ---: |
| GitDependencies 同步 | 134,157 个文件，下载约 30.38 GiB，2 小时 38 分 41 秒 |
| ShaderCompileWorker 续编 | 251 个动作，18 分 21 秒 |
| LumenReferenceEditor | 2,434 个动作，6 小时 21 分 1 秒 |
| 此次成功构建调用 | 6 小时 39 分 24 秒 |

MSVC 14.38 首次尝试在 Core 中报告 C7539，该次调用耗时 81.58 秒。随后改用独立的 LLVM/Clang 20.1.8，沿用本机 MSVC 库和 Windows SDK 10.0.22621。第一次 Clang 调用中断前有 6 分 10 秒的可核实日志。重新运行时，UBT 将 worker 的待执行动作从 281 个减到 251 个。引擎依赖下载与构建分别计时，两次先前尝试均单独留档。

| 两份回执的产物并集 | 文件数 | 逻辑大小 |
| --- | ---: | ---: |
| 编辑器及项目独有二进制 | 497 | 877.00 MiB |
| 插件二进制 | 128 | 252.65 MiB |
| Worker 独有二进制 | 68 | 114.77 MiB |
| 编辑器与 worker 共享二进制 | 4 | 9.72 MiB |
| 调试符号与映射 | 664 | 17.111 GiB |
| 其他回执产物 | 44 | 0.26 MiB |
| **总计** | **1,405** | **18.336 GiB** |

697 个可执行文件与动态库合计 1.225 GiB。表内按路径去重，涵盖 `.target` 列出的现存产物。引擎内容、外部运行库与派生数据缓存另计。构建刚完成时，已扫描的中间目录占 35.963 GiB，其中包含之前尝试留下的文件。

本机原始记录位于 `F:\LumenReferenceBuild\Evidence`。`Audit-20261121T131909772Z-242768` 保存三个目标的构建图和动作清单，`Build-20261121T133030380Z-167480` 保存两份 `.target`、编译日志、`run.json` 和逐项统计。`build-only-report.json` 记录编译结束时的快照。

## 编辑器启动与 GPU 验收

2026-11-22 在同一张 `/Engine/Maps/Templates/Template_Default` 地图完成三次独立进程验证，退出码均为 0。完整编辑器使用 D3D12 SM6，报告 RX 7900 XTX 支持 DXR Tier 1.1，实际挂载的 38 个插件与 `BuildPlugins` 逐项相符。首次启动耗时 1,774.257 秒，三个本地 worker 共编译 13,385 个着色器，随后编辑器加载指定地图并正常关闭。

| 单帧 GPU 捕获 | 软件距离场 | 硬件光追 |
| --- | --- | --- |
| 设备及后端 | RX 7900 XTX，D3D12 SM6 | RX 7900 XTX，D3D12 SM6 |
| `r.Lumen.HardwareRayTracing` | `0` | `1` |
| `LumenScreenProbeGather` 中的实际事件 | `TraceMeshSDFs(Scene)` | `HardwareRayTracingCS default` |
| 捕获状态 | `ok` | `ok` |

两次运行均启用 Lumen GI、Lumen 反射与网格距离场。采集在 960 × 540 的游戏视口中进行，等待资源异步编译完成再预热 240 帧。上述事件证明两种追踪后端均在该地图执行。后续功能矩阵中的画质与性能对照另行验收。

验证结束后，中间目录占 35.982 GiB。项目 DDC、引擎 DDC 与独立 Zen 数据目录的逻辑大小分别为 1.55、397.32、500.22 MiB，合计 899.10 MiB。Zen 目录统计包含其服务文件。编译器为独立的 LLVM 20.1.8，续编时并发上限为 3，在独立构建树中临时将 UBA 等待阈值设为 93%，构建和验证结束后已恢复配置。

通过记录位于上述 Build 目录的 `runtime/editor-20261122-041035-296788/summary.json`。同目录下 `software` 和 `hardware` 各自保存原始 `Base/Passes.json` 与捕获时的 CVar 清单。`build-report.json` 保存最终的体积、文件清单、收据 SHA-256 及插件挂载日志行号。

**启动自检记录。** 在本机默认中文环境下，完整编辑器的 UE Core 启动自检记录了 13 条 `Condition failed`。用相同地图、同一缓存和 `-LogCmds="LogAutomationTest VeryVerbose"` 复查，定位到 `FUnifiedErrorTest_CreateErrorMessage`、`FUnifiedErrorTest_CreateErrorMessageWithContext` 和 `FStructuredLogFormatTest`。仅在诊断进程追加 `-culture=en` 后，这三项均通过。两次复查均正常退出。详见上述 Build 目录内 `startup-diagnostics/editor.log` 和 `startup-diagnostics/editor-en.log`。

## 2026-11-22 · 迁移到 D 盘 NVMe

沿用同一提交的已编译产物。按两份 UBT 回执核对，1,405 项产物中有 3 项原本就在 D 盘的参考项目内。从 F 盘迁移了其余 1,402 项，另带上 `ShaderCompileWorker.target` 回执文件，共 1,403 个文件、19,687,164,525 字节（18.335 GiB）。逐文件比对了两盘的 SHA-256，包括编辑器、ShaderCompileWorker、插件 DLL 和调试符号。

D 盘引擎用 F 盘现有的 GitDependencies 包缓存补齐了引擎内容和第三方库，耗时 19 分 26 秒。两份回执共引用 5,531 个不同的运行时路径，其中 5,530 个在 D 盘存在。两棵源码树都缺少的唯一一项是可选调试符号 `ShaderConductor.pdb`。引擎 DDC 和本机 Zen 着色器缓存也已复制到 D 盘。本次迁移直接复用二进制，构建耗时表仍是首次在 F 盘编译的数据。

在同一项目和模板地图上，按 D、F、D、F 顺序交替启动完整编辑器。两盘均已有着色器缓存，每次启动使用对应磁盘的引擎及 Zen 数据目录。取 UE 日志的 `Total Editor Startup Time`，截止到编辑器就绪。四次均加载 38 个插件并正常退出。

| 存储位置 | 第一次温启动 | 第二次温启动 |
| --- | ---: | ---: |
| D 盘 · Samsung 970 EVO Plus NVMe | 11.505 秒 | 11.417 秒 |
| F 盘 · Seagate ST4000DM004 机械盘 | 47.396 秒 | 18.067 秒 |

这四个样本反映本机已有缓存时的启动表现。原始命令、日志和各次进程总耗时见 `F:\LumenReferenceBuild\Evidence\Relocation-20261122T045633Z\startup-comparison-133451\samples.json`。

移除 F 盘全部 1,403 个旧产物后，从 D 盘再次独立验收。完整编辑器在 27.799 秒后就绪，挂载了回执列出的全部 38 个插件。RX 7900 XTX 在 D3D12 SM6 上分别执行了软件距离场的 `TraceMeshSDFs(Scene)` 和硬件光追的 `HardwareRayTracingCS default`，三次进程退出码均为 0。上述迁移证据目录中的 `relocation-result.json` 汇总校验和启动记录，`post-move-runtime/editor-20261122-134718-844902/summary.json` 对应移除旧产物后的实测。
