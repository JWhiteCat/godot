# UE 5.8.4 Lumen 参考编辑器

六组双引擎场景、相机轨迹、UE 软硬件参考缓冲和 Godot Vulkan 对照已在本机采集。[阶段 1 复现说明](Phase1/README.md) · [阶段 1 实测结果](Phase1/RESULTS.md)

`LumenReference.uproject` 是 Windows D3D12 SM6 对照项目。主项目的[完整实施方案](../../LUMEN_IMPLEMENTATION_PLAN.md)以 Godot Windows Vulkan 为交付端。参考项目只显式启用 `HairStrands`，保留硬件光追和软件距离场所需资源，两种模式分别运行。

## 本机阶段 0

本机已完成编译、完整编辑器启动和两种 GPU 追踪路径的单帧验证。两份构建回执、实际启动参数与逐项体积统计见[阶段 0 实测记录](RESULTS.md)。

| 项目 | 位置或结果 |
| --- | --- |
| UE 版本 | 本地 `5.8` 提交 `f97cae4acf01`，版本 5.8.4 |
| 启动与重编 | `D:\files\GitHub\UnrealEngine`。编辑器和 ShaderCompileWorker 位于 `Engine\Binaries\Win64`，插件 DLL 位于各插件自己的 `Binaries\Win64`。 |
| 本机缓存 | Zen 数据目录为 `D:\LumenReferenceBuild\ZenData`，UBA 编译缓存默认为 `D:\LumenReferenceBuild\UBA`。 |
| 引擎依赖 | GitDependencies 下载包缓存在 `F:\LumenReferenceBuild\PackCache`。首次在 `F:\LumenReferenceBuild\UE5.8.4` 构建时同步了 134,157 个文件，下载量约 30.38 GiB，耗时 2 小时 38 分 41 秒，详见证据目录下的 `gitdeps-status.json`。 |
| 证据目录 | `F:\LumenReferenceBuild\Evidence`，包括 GitDependencies 预检、同步日志和各次 UBT 运行记录 |
| 插件静态审计 | HairStrands 描述符闭包共 38 项，包含根插件、5 个直接依赖和 32 个仅间接依赖。详见[依赖来源与核查方法](Audit/README.md)。 |
| 平台裁剪 | 专用 Editor Target 使用 `OptedInModulePlatforms` 限定 Win64，移除了 Android 设备探测间接引入的 TcpMessaging。编辑器状态栏依赖 UnsavedAssetsTracker，保留该模块。 |
| UBT 模块图 | Clang 20.1.8 审计中，参考编辑器包含 681 个模块、596 个二进制目标；通用编辑器包含 2,469 个模块、2,297 个二进制目标。模块归属和依赖边见 `Audit-20261121T131909772Z-242768/plugin-module-owners.json`。 |
| 编译器 | MSVC 14.38.33135 虽通过 UBT 的最低版本检查，但在 Core 的 `ContainerAllocationPolicies.h` 报 C7539。以下命令使用独立的常规 LLVM/Clang 20.1.8 和已安装的 MSVC 库、Windows SDK。 |

从本目录用 PowerShell 启动本机已编译的参考编辑器。指定 D 盘 Zen 数据目录可复用着色器缓存。

```powershell
$engineRoot = 'D:\files\GitHub\UnrealEngine'
${env:UE-ZenDataPath} = 'D:\LumenReferenceBuild\ZenData'
& "$engineRoot\Engine\Binaries\Win64\UnrealEditor.exe" (Resolve-Path .\LumenReference.uproject).Path -d3d12 -sm6
```

## 审计、编译与运行

从本目录使用 PowerShell 7.2 或更高版本执行。原构建的 `Intermediate` 目录留在 F 盘。首次在 D 盘重编时，UBT 会在 D 盘重新生成引擎中间文件，工作量以该次审计导出的待执行动作为准。脚本支持通过 `-EngineRoot`、`-EvidenceRoot` 和环境变量 `UBA_ROOT` 覆盖本机默认路径。

```powershell
$engineRoot = 'D:\files\GitHub\UnrealEngine'
$evidenceRoot = 'F:\LumenReferenceBuild\Evidence'
$llvmRoot = 'D:\LumenReferenceToolchains\LLVM-20.1.8'
${env:UE-ZenDataPath} = 'D:\LumenReferenceBuild\ZenData'
```

新检出源码或引擎依赖清单更新后，在同一 PowerShell 会话中同步依赖，复用 F 盘的下载包。

```powershell
& "$engineRoot\Engine\Binaries\DotNET\GitDependencies\win-x64\GitDependencies.exe" "--root=$engineRoot" '--cache=F:\LumenReferenceBuild\PackCache'
```

编译前先导出 D 盘源码树对应的构建图。

```powershell
.\Audit\Invoke-ReferenceBuild.ps1 -Mode Audit -EngineRoot $engineRoot -EvidenceRoot $evidenceRoot -LlvmRoot $llvmRoot
```

审计导出参考编辑器、ShaderCompileWorker 和通用编辑器的模块图，以及前两个目标的待执行动作。在最新 Audit 运行目录检查 `run.json`、`editor-comparison.json` 和 `plugin-module-owners.json`。为超出 Groom 闭包的编译项核实引入来源，移除无关根引用后重新审计。

```powershell
.\Audit\Invoke-ReferenceBuild.ps1 -Mode Build -EngineRoot $engineRoot -EvidenceRoot $evidenceRoot -LlvmRoot $llvmRoot
python -B .\Audit\verify_editor.py --engine-root $engineRoot --evidence-root $evidenceRoot --expected-adapter '7900 XTX'
```

构建模式先编译 ShaderCompileWorker，再编译参考编辑器，保存两个目标的回执、命令、退出码和耗时。验证脚本先启动完整编辑器，核对当前地图、D3D12 SM6、挂载的插件及正常退出。随后分别在 `-game` 模式下捕获软件和硬件追踪的实际 GPU pass。三次运行各自保留日志，结果汇总在证据目录的 `summary.json`。项目的 `Binaries`、`Intermediate`、`Saved` 与 `DerivedDataCache` 由本地构建生成。

将审计、构建和验证的实际运行目录传给下列命令，生成按文件去重的 `build-report.json`。如使用独立 Zen 缓存，可用 `--ddc-dir` 指定实际位置。`--previous-build-dir` 可重复传入，以保留失败和中断尝试的耗时记录。

```powershell
python -B .\Audit\report_build.py --audit-dir $auditDirectory --build-dir $buildDirectory --validation-dir $validationDirectory --ddc-dir ${env:UE-ZenDataPath}
```
