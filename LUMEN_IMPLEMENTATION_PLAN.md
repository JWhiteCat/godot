# Godot 完整 Lumen 技术实现方案

在 Godot 4.7.3-rc 源码分支中独立实现 UE 5.8.4 Lumen 的桌面功能。交付平台为 **Windows Vulkan**，以 **AMD Radeon RX 7900 XTX** 验收。首先从本地 UE 5.8 源码构建精简参考编辑器，编译前关闭与对照测试无关的插件。随后在 Godot 增加桌面延迟着色路径，依次实现硬件动态 GI、硬件反射和软件距离场，最后逐项验收特殊材质、大世界、替代算法和调试能力。

**阶段 0 和阶段 1 的双引擎基准已完成。** RX 7900 XTX 上已采集 UE 硬件光追、UE 软件距离场和固定提交的 Godot Vulkan 基线，覆盖六组场景。后续实现可直接重放这些场景并使用已冻结的区域容差对照，专项功能的证据和开放项记录在矩阵中。[阶段 0 实测记录](misc/lumen_reference/RESULTS.md) · [阶段 1 实测记录](misc/lumen_reference/Phase1/RESULTS.md)

**阶段 2 已实现并通过 Windows Vulkan 验收。** 延迟直接光、材质回退、离屏表面卡片、实例生命周期和调试输出通过 36 项主场景检查与 16 项专项检查。既有六场景首次重放为 70/72，独立重放为 72/72；同一帧在原版上的重复性波动已单独留档。专用编辑器位于 `bin/godot.windows.editor.x86_64.lumen.exe`。[阶段 2 实测记录](misc/lumen_reference/Phase2/RESULTS.md)

**阶段 3 已实现并通过 RX 7900 XTX 硬件动态 GI 验收。** 新增 `Environment` Lumen 接口、`LumenSceneRT` 静/动态（蒙皮）BLAS/TLAS 管理、Surface Cache 阴影直接光与多次漫反射 Radiosity、双级联世界空间 Radiance Cache、屏幕探针重要性采样与混合追踪、短程接触 AO 及双边时空滤波。12/12 项硬件 GI 专项检查（红墙离屏反光、纯硬件路径隔离、开关门、自发光移动与 0.15% 删除衰减、多次漫反射消融、天光室内外遮蔽、蒙皮动态 BLAS）与 52/52 项阶段 2 回归全部通过（提交 `56050a46d5`）。[阶段 3 实测记录](misc/lumen_reference/Phase3/RESULTS.md)

**阶段 4 已实现并通过 RX 7900 XTX 硬件反射验收。** 新增 `LumenReflections`（Surface Cache 着色、逐命中阴影与 GGX 命中点着色、光滑/粗糙度阶梯与粗糙 GI 过渡、镜中镜多次递归反弹、透明玻璃射线折射、关闭动态 GI 的独立反射及粗糙度自适应时空降噪）。6/6 项硬件反射专项与 16/16 项缓存压力回归全部通过（提交 `ec622be6f9`）。[阶段 4 实测记录](misc/lumen_reference/Phase4/RESULTS.md)

**阶段 5 已实现并通过 RX 7900 XTX 纯软件距离场验收。** 新增 `LumenSDF`（256-brick LRU `16³` Mesh SDF 硬件计算生成 + 双级联 `64×64×128` Global SDF）与两级软件追踪，强制软件模式零硬件加速结构依赖，10/10 项软件专项（99.3% 软硬光度一致、4,700× 薄壁遮挡、32.7× 蒙皮动态重算、纯软件多跳镜面）全部通过（提交 `74abc6b47b`）。[阶段 5 实测记录](misc/lumen_reference/Phase5/RESULTS.md)

**阶段 6 已实现并通过 RX 7900 XTX 特殊材质、大世界与替代终采集器验收。** 完整覆盖双面植被、次表面、清漆、各向异性、多 closure、前层半透明/单层水反射、透明体积 GI 注入体积雾、128×128 高度场、64³ 发丝体素、隐藏远场代理取证、300m 跨区收敛、多视图与探针共存，以及 Irradiance Field 与实验性 ReSTIR Gather（含软件自动回退），14/14 项专项全过（提交 `66e0cf3794`）。[阶段 6 实测记录](misc/lumen_reference/Phase6/RESULTS.md)

**阶段 7 已全部完成并结项交付。** 提供全部 9 项 Lumen 调试可视化（含 3D Global SDF 步进视图），在 RX 7900 XTX 上实测 1080p 软/硬件四档质量分阶段 GPU 耗时（High 档 HW 4.18 ms / SW 4.38 ms）、关闭功能即时回收 336.34 MiB 显存、600 帧动态流送/生灭压测零错误且显存漂移仅 0.017 MiB，重跑阶段 2 与阶段 1 旧项目 124/124 零回归，并构建冒烟验证最终专用编辑器 `bin/godot.windows.editor.x86_64.lumen.exe`。[阶段 7 实测记录](misc/lumen_reference/Phase7/RESULTS.md) · [完整功能结项矩阵](misc/lumen_reference/Phase7/FINAL_MATRIX.md)

每完成一个可独立验证的阶段性成果，就将对应改动和验证记录提交到当前开发分支，并在进度汇报中注明提交号。

## 1. 基线与交付范围

| 项目 | 固定基线 |
| --- | --- |
| UE 参考端 | `D:\files\GitHub\UnrealEngine`，分支 `5.8`，版本 5.8.4，提交 `f97cae4acf01` |
| Godot 交付端 | `D:\files\GitHub\MyGame\godot`，分支 `4.7`，版本 4.7.3-rc，提交 `c230cbeb6c` |
| 对照环境 | 同一 RX 7900 XTX 上运行 UE Windows D3D12 SM6 与 Godot Windows Vulkan。Godot 使用原生 AMD Vulkan 驱动，按设备能力区分 Ray Query 与光追管线。 |
| 功能边界 | 以此 UE 提交在桌面端的实际行为为准，覆盖默认功能、可选功能和实验路径；记录各自的材质、视图和后端条件。 |

逐项建立功能矩阵，字段为「功能、UE 源码入口与启用条件、测试场景、预期现象、UE 参考输出、Godot 实现、适用后端、实测结果、差异」。涉及其他引擎系统时，交付 Lumen 所需要的数据与效果，例如远场几何代理、地形高度场、分层材质数据和真实发丝遮挡。Godot 可用自己的资产和场景系统提供这些数据。两端分别保留运行所需源码，Godot 侧代码与着色器独立编写。

## 2. 阶段 0 · 从本地 UE 5.8 构建精简参考编辑器

本机从 `D:\files\GitHub\UnrealEngine` 启动和重编参考编辑器。Zen 与 UBA 缓存分别位于 `D:\LumenReferenceBuild\ZenData` 和 `D:\LumenReferenceBuild\UBA`。GitDependencies 包缓存与构建、验证记录分别放在 `F:\LumenReferenceBuild\PackCache` 和 `F:\LumenReferenceBuild\Evidence`。首次构建记录中的 `F:\LumenReferenceBuild\UE5.8.4` 为当时使用的同版本工作树。[本机启动和重编命令](misc/lumen_reference/README.md)

### 2.1 构建目标与插件白名单

创建最小 C++ 参考项目 `LumenReference`，将场景生成、相机轨迹和采集代码放入项目模块。用项目专用 `LumenReferenceEditor` 构建并启动编辑器。原生 `Engine/Source/UnrealEditor.Target.cs` 显式设置了 `bBuildAllModules = true`，构建范围大于本项目所需。

| 位置 | 配置与核查项 |
| --- | --- |
| `LumenReference.uproject` | 设置 `"DisableEnginePluginsByDefault": true`。在 `Plugins` 数组显式启用必要根插件。项目的 `Plugins` 目录初始为空，防止项目插件另行默认启用。 |
| `LumenReferenceEditor.Target.cs` | 使用 `TargetType.Editor`、`BuildSettingsVersion.V7`、`EngineIncludeOrderVersion.Unreal5_8`。设置 `bBuildAllModules = false`、`bAllowEnginePluginsEnabledByDefault = false`。`ExtraModuleNames` 加入参考项目模块，`BuildPlugins` 保持为空。 |
| 引擎与辅助程序 | 使用现有编辑器启动模块和 Win64 编辑器依赖。单独核查 `ShaderCompileWorker` 的构建图。全局插件描述符保持原样，让裁剪规则仅随参考项目生效。 |

**选择根插件的依据是参考场景能否触发目标渲染路径。**

- 常规 GI、反射、远场与可视化使用 Renderer 内部实现。水面参考使用平面和 Single Layer Water 材质，可直接验证该材质的 Lumen 反射。
- 发丝用例需要 Groom 资产与真实发丝数据，显式启用 `HairStrands`。本分支描述符直接声明 `Niagara`、`GeometryCache`、`DeformerGraph`、`Dataflow` 和 `ComputeFramework` 五项依赖。最终插件清单还须包括 UBT 实际解析的传递依赖和编辑器启动依赖。
- 每个保留项标明引入链、目标和用途。场景生成和缓冲采集使用项目 C++ 模块，省去仅为测试脚本或录制视频引入的一组插件。裁剪后重新打开每类参考资产，防止插件缺失使毛发等路径悄然降级。

### 2.2 先审计，再编译

1. **准备依赖。** 首次准备源码树或更新引擎版本时，用仓库自带 GitDependencies 的 `--dry-run` 盘点相对于 `Engine/Build/Commit.gitdeps.xml` 缺失或过期的文件，再同步该提交所需依赖。记录下载量，和 C++ 编译体积分开统计。
2. **导出构建范围。** 对 `LumenReferenceEditor Win64 Development` 指定同一绝对 `-Project=…` 路径，分别以 `-Mode=JsonExport -OutputFile=…` 导出目标模块与二进制，以 `-WriteOutdatedActions=…` 导出本次待执行动作。后者受现有缓存影响，用完整模块图核查插件覆盖；工具引导与构建图生成可能产生中间文件。
3. **关闭剩余无关插件。** 将插件模块映射回其 `.uplugin`，连同仅含内容的插件核对。对用途不明的项追溯根引用，移除无关根项后重新导出。保存必要根插件、传递闭包和保留原因，完成审计后再开始引擎 C++ 编译。
4. **编译与启动。** 使用本地 `Engine/Build/BatchFiles/Build.bat` 编译上述项目 Editor Target 和 `ShaderCompileWorker Win64 Development`。使用指定 `.uproject` 启动项目编辑器，验证 D3D12、SM6、硬件光追、软件距离场及着色器编译可用。分开运行软硬件配置。
5. **验证裁剪成果。** 对照构建目标回执的 `BuildPlugins`、输出二进制和运行日志中的挂载插件。保存动作数、耗时、编辑器及插件二进制体积，将符号、中间产物和 DDC 分项记录。导出原生 Editor 的构建图，用于说明裁剪差异，无需额外编译一份全量编辑器。

**阶段交付物：** 可启动的匹配版本参考编辑器、可复现的项目与 Target 配置、插件审计清单、构建回执，以及构建成本记录。

## 3. 阶段 1 · 功能矩阵与双引擎基准

共用场景、相机轨迹、GPU 缓冲解码和区域比较规则见[阶段 1 基准](misc/lumen_reference/Phase1/README.md)。各项功能触发条件和需要的专项证据见[功能矩阵](misc/lumen_reference/Phase1/MATRIX.md)。

两端使用等价几何、材质、光源单位、曝光、相机轨迹、内部分辨率及预热序列。Godot 从指定源码提交构建基线。固定随机种子或记录采样序列，采集重复运行数据；保存色调映射前的线性 HDR 直接光、漫反射间接光、反射、深度、法线及最终画面。先记录 UE 的稳定帧、运动序列和波动，再冻结每个用例的比较区域、指标与允许误差。

| 场景 | 必须观察的现象 |
| --- | --- |
| 红墙、白墙与移动门 | 红墙离开主画面后白墙仍有红色反光。固定相机开关门，旧位置和新位置应分别恢复受光或产生遮挡。 |
| 室内外与移动自发光体 | 天光遮蔽、多次漫反射、照明传播速度、光源删除后的残留衰减。 |
| 光滑度阶梯、镜面与双镜 | 离屏反射、粗糙反射、命中点着色、多次镜面反射、烘焙 GI 搭配独立反射。 |
| 玻璃、水面与雾 | 最前层半透明反射、受支持的折射反弹、单层水反射、透明体积间接光与体积雾。 |
| 植被、清漆、拉丝金属、蒙皮与 Groom | 背面照明、清漆层与各向异性、变形几何更新和发丝体素遮挡。 |
| 地形、远场代理与快速镜头 | 验证近远场切换、独立远场结构实际命中、跨区域流送、缓存失效和镜头切换后的收敛。 |

**阶段交付物：** 逐项功能矩阵、可重复的场景与轨迹、参考缓冲、运动序列及比较规则。

## 4. Godot 渲染架构

### 桌面延迟着色与材质接入

在 RenderingDevice 桌面渲染器中增加可选的不透明延迟路径。G-buffer 提供深度、法线、基础色、粗糙度、金属度、自发光、运动向量与额外材质属性。定义材质写入、直接光、间接光、反射及合成的顺序，让屏幕射线能取得来源明确的命中点光照。深度命中、当前帧直接光、有效的重投影历史和离屏缓存分别验证。透明、水面、毛发以及自定义 `light()` 材质使用相应适配路径，并测试其原有着色语义。

阶段 2 的项目开关为 `rendering/renderer/lumen/deferred_enabled`，默认关闭，修改后重启。Windows Vulkan 的桌面 Forward+ 渲染器承载新的材质写入与全屏光照通道，共用原有深度、光源分簇和阴影。3D 编辑器的高级调试视图中可分别选择 **Lumen Albedo**、**Lumen Direct Light** 和 **Lumen Surface Cache**。自动验收直接读取 GPU 纹理，同时切换这三个视图检查最终显示。[阶段 2 验收工具](misc/lumen_reference/Phase2/README.md)

### 共享场景、表面缓存与探针

- 光照场景独立于主相机可见列表。网格导入、运行时创建、材质替换、实例变换、蒙皮、卸载和删除均触发相应更新。硬件路径维护几何 BLAS、实例 TLAS 和远场代理；软件路径维护网格距离场、实例变换与级联全局距离场。
- **Surface Cache** 用表面卡片捕获离屏几何的材质，将数据写入分页图集，处理覆盖反馈、直接光注入、失效与分帧刷新。**Radiance Cache** 维护世界空间探针的入射辐射度、放置、更新与插值。分开检查两类缓存，定位材质覆盖缺失、漏光和滞后。可复用 Godot 的正交材质捕获与 SDFGI 距离场步进。[Forward+ 材质捕获](servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [SDFGI 距离场步进](servers/rendering/renderer_rd/shaders/environment/sdfgi_integrate.glsl)
- 以当前帧屏幕追踪覆盖细节，失效或离屏时进入所选后端。硬件与软件共享命中表面查询、光照数据和最终合成。运动物体和删除操作需要处理旧位置、新位置以及关联历史，固定相机时也能正确更新。

### 用户接口与旧项目

通过 `Environment` 独立设置动态 GI、反射、自动／硬件／软件追踪、反射光照模式和质量档。支持动态 GI 与反射联合使用，以及 LightmapGI 搭配独立反射。明确 SDFGI、VoxelGI、SSIL、SSR 和 ReflectionProbe 的参与与回退顺序，避免同一贡献重复增亮。已有项目默认沿用原渲染设置。

## 5. 阶段 2 至 7 · 实现顺序

| 阶段 | 实现内容 | 验收与交付 |
| --- | --- | --- |
| **2 · 延迟路径与场景缓存** | 已实现 G-buffer、直接光、材质兼容、卡片生成与捕获、图集管理、实例生命周期和调试输出。 | 已在 RX 7900 XTX 验证材质缓冲、卡片覆盖、离屏表面和缓存失效，完成关闭开关的旧项目对照。[实测记录](misc/lumen_reference/Phase2/RESULTS.md) |
| **3 · 硬件动态 GI** | 已建立 BLAS/TLAS、蒙皮更新和离屏追踪，接入屏幕探针重要性采样与最终聚集、时空滤波、天光和短程遮蔽、世界辐射缓存、多次漫反射。 | 已在 RX 7900 XTX 通过 12/12 硬件 GI 实测与 52/52 阶段 2 回归。[实测记录](misc/lumen_reference/Phase3/RESULTS.md) |
| **4 · 硬件反射** | 已实现 Surface Cache 着色、命中点着色、光滑与粗糙反射、独立反射、多次镜面与受支持的折射反弹。 | 已在 RX 7900 XTX 通过 6/6 硬件反射实测与缓存压测回归。[实测记录](misc/lumen_reference/Phase4/RESULTS.md) |
| **5 · 软件距离场** | 已实现网格距离场生成与流送、几何实例变换、全局级联、近场细节追踪与全局追踪，接入共用光照和反射。 | 已在 RX 7900 XTX 强制软件模式通过 10/10 实测（含薄墙、重叠、蒙皮动态重算、软件多跳镜面及 99.3% 软硬一致性），确认无硬件加速结构依赖。[实测记录](misc/lumen_reference/Phase5/RESULTS.md) |
| **6 · 特殊功能与替代路径** | 已覆盖双面植被与次表面、清漆、各向异性、分层多 closure、毛发体素、前层半透明/单层水、透明体积 GI 与体积雾；实现高度场、隐藏远场代理与命中取证、300m 瞬移收敛、多视图与探针共存；实现 Irradiance Field Gather 与受 Vulkan HW RT 门控的实验性 ReSTIR Gather（含软件自动回退）。 | 已在 RX 7900 XTX 通过 14/14 专项实测，零报错。[实测记录](misc/lumen_reference/Phase6/RESULTS.md) |
| **7 · 工具、性能与回归** | 已实现全部 9 项 Lumen 调试视图（含 3D 距离场步进可视化）、四档质量预设、关闭功能主动显存回收与 `LumenSceneRT` 动态 BLAS 生命周期加固，并完成 1080p 基准、600 帧动态压测与专用编辑器构建。 | 已在 RX 7900 XTX 通过 4/4 阶段 7 专项（9/9 视图、1080p HW/SW 四档、336.34 MiB 回收、600 帧零错误）与 124/124 旧项目零回归，交付最终编辑器。[实测记录](misc/lumen_reference/Phase7/RESULTS.md) · [结项矩阵](misc/lumen_reference/Phase7/FINAL_MATRIX.md) |

## 6. 最终验收与交付物

1. **可复现构建。** 从固定 UE 提交及参考项目配置重建并启动精简编辑器。每个编译或挂载的插件均有保留理由。
2. **功能逐项验收。** 每个适用项目均有实现、参考配置、UE 输出、Godot 输出和差异结论。用调试数据证明实际执行了目标路径。例如，远场测试要有专用结构的命中记录，独立反射要在关闭动态 GI 后仍然工作。
3. **画质与运动。** 按固定区域比较间接光亮度、颜色、遮挡及反射轮廓；在开关灯、相机切换、实例移除、蒙皮运动和跨区流送后记录收敛帧数、漏光与拖影。
4. **软硬件独立通过。** 在同一 GPU 上强制选择两种追踪方式，分别对比 UE 对应配置。单列硬件专属和实验路径的结果。
5. **报告成本。** 以 1080p 内部分辨率采集各质量档的 GPU 分阶段耗时、帧时中位数与 P95、显存峰值、加速结构更新和缓存刷新开销。另测关闭新功能时的性能与资源回收。
6. **按矩阵关闭项目。** 保存构建回执、插件审计清单、测试资产、采集配置、功能矩阵、对比结果、性能报告和已知限制。待验证项保持开放，阶段 3 或阶段 4 完成只关闭对应里程碑。
