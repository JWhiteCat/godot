# 阶段 1 · Lumen 桌面功能对照矩阵

参考实现为 UE 5.8.4 `f97cae4acf01`，设备为 RX 7900 XTX，UE 使用 D3D12 SM6，Godot 基线为 `c230cbeb6c` 的 Windows Vulkan Forward+。下表把源码中存在的功能、可以重复的对照实验、足以判定该功能的观测分开记录。基线渲染器提供比较样本，后续阶段的 Lumen 实现另行验收。

## 实测结果的索引

| 结果标记 | 当前能够作出的结论 |
| --- | --- |
| 已验证后端 | 阶段 0 的独立进程在模板地图上分别捕获 `TraceMeshSDFs(Scene)` 与 `HardwareRayTracingCS default`。仅证明两条后端可用。[实测记录](../RESULTS.md) |
| 常规采集 | 在对应场景、后端、重复编号、帧和通道下查图像清单及比较报告。只有图像签名、ROI 和时间点都匹配的记录才能填入光度差异。 |
| 专项待验证 | 普通回放缺少区分该通路的资产、开关对照、事件、命中数据或视图组合。需补该行指定的实验才可结项。 |

场景名称和 ROI 取自 [suite.json](suite.json)。同一行要求开关、资产或视图发生变化时，应另建变体，保留原场景和相机轨迹。UE 原始记录归档在 `F:\LumenReferenceBuild\Evidence\Phase1\ue`，Godot 数据在同级 `godot` 目录。下文源码文件相对于 UE 的 `Engine/Source/Runtime/Renderer/Private/`，裸写的 `Lumen*.cpp` 位于其 `Lumen/` 子目录，`*.usf` 相对于 `Engine/Shaders/Private/`。

## 漫反射、缓存与追踪

| 功能和后端 | UE 源码入口及条件 | 场景、UE 输出与预期现象 | Godot 基线、差异与验收状态 |
| --- | --- | --- | --- |
| 动态漫反射 GI · 软 / 硬 | `LumenDiffuseIndirect.cpp::ShouldRenderLumenDiffuseGI` 要求 Lumen GI 设置、视图开关和适用追踪数据；不在 PathTracing、RayTracingDebug 下执行。 | `red_wall_door` 的白墙在红墙离屏后仍有红色间接光。读 `diffuse_indirect` 与 `final`，同时核对 `direct` 排除直接照明变化。 | 常规采集。Godot 使用 SDFGI。按线性通道分别比较，材质应用前后的量须先判明语义。 |
| 屏幕命中与离屏回退 · 软 / 硬 | `LumenScreenProbeTracing.cpp` 的 `TraceScreen`、`LumenScreenProbeHardwareRayTracing.cpp` 与软件追踪分支；在相同镜头关闭 Screen Probe 的 ScreenTraces 作对照。 | `red_wall_door` 帧 0、1 比较相机切换后的颜色持续性。关闭屏幕追踪后仍保留的效果结合 tracer 事件定位来源。 | 离屏着色常规采集；命中来源专项待验证。 |
| 直接光写入 Surface Cache、表面卡片、覆盖与反馈 · 软 / 硬 | `LumenMeshCards.cpp`、`LumenSceneCardCapture.cpp`、`LumenSurfaceCacheFeedback.cpp`、`LumenSceneDirectLighting.cpp`；活动几何需已进入 Lumen Scene 并有驻留的卡片页。 | `red_wall_door` 白墙、门、离屏红墙；保存卡片放置、已分配页和表面直接光调试输出，核对最终像素。 | Godot SDFGI 使用体素化场景。卡片覆盖和反馈专项待验证。 |
| 移动、删除与历史失效 · 软 / 硬 | `LumenScene.cpp`、`LumenSceneGPUDrivenUpdate.cpp` 更新场景，`LumenScreenProbeFiltering.cpp`、`LumenScreenProbeGather.cpp` 处理历史。 | `red_wall_door` 帧 4、32 门切换时检查新旧阴影区。`emissive_room` 帧 1 移动、帧 32 隐藏，比较旧区和新区直至帧 64。 | UE 无太阳、带发光面缺席对照的专项中，硬件和软件均在隐藏后第 32 到 64 帧之间降到 5% 以下，并维持至第 256 帧；Godot SDFGI 在这次实验仍有残留。当前记录的是隐藏操作；资源销毁、卸载和材质替换单列。 |
| 多次漫反射与自发光传播 · 软 / 硬 | `LumenRadiosity.cpp`，开关 `r.LumenScene.Radiosity`；`LumenScreenProbeGather.cpp` 终采集。发光面须有可更新的场景表示。 | `emissive_room` 比较受照面 `old_patch`、`new_patch` 的延迟，开关 radiosity 后检查二次受光区域。 | 发光体独立消融见 `diagnostics-emitter/summary.json`。单次 / 多次漫反射贡献仍需对 radiosity 开关单独测量。 |
| 天光与室内遮蔽 · 软 / 硬 | `Lumen.cpp::ShouldHandleSkyLight` 需要 SkyLight、处理后的纹理或实时捕获及 SkyLighting show flag。 | `emissive_room` 的室内外 ROI；单独添加固定辐亮度天光，关闭定向光和发光体，验证屋顶下天空贡献减弱。 | 黑色背景的共享场景保留为几何基线。UE 固定日光 cubemap 专项在关闭太阳与发光体后，室内 / 室外的间接 RGB 均值为 (0.0559, 0.0823, 0.0922) / (0.1175, 0.1761, 0.2212)；关闭 SkyLighting 后两处归零。 |
| 探针放置、重要性采样、时空滤波 · 软 / 硬 | `LumenScreenProbeGather.cpp`、`LumenScreenProbeImportanceSampling.cpp`、`LumenScreenProbeFiltering.cpp`；`r.Lumen.FinalGatherMethod=1`，记录 Temporal 与实际历史使用。 | `emissive_room` 和快速镜头：稳定帧噪声、突变后残影、光照恢复；保存屏幕探针采样/过滤事件与重复帧。 | 稳定与移动序列常规采集；单独采样策略专项待验证。 |
| 世界空间 Radiance Cache · 软 / 硬 | `LumenRadianceCache.cpp`，`r.Lumen.ScreenProbeGather.RadianceCache`、`r.Lumen.RadianceCache.Update`；另有硬件追踪实现。 | `emissive_room`、`terrain_far_field`；保存探针间接索引、更新/插值及光照贴图，分辨镜头移动后重新放置和已有探针复用。 | 与 Godot 的级联 SDFGI 探针做效果对比。世界缓存调试输出专项待验证。 |
| 短程 AO 和细小接触阴影 · 软 / 硬 | `LumenScreenSpaceBentNormal.cpp`、`LumenShortRangeAOHardwareRayTracing.cpp`；短程 AO 与额外 SSAO 的组合见 `ShouldRenderAOWithLumenGI`。 | `red_wall_door` 门底和墙角；对照开关，保存 ShortRangeAO 与最终色，避免把直接光阴影记作 GI。 | Godot 原有 SSAO / SSIL 单独控制。专项待验证。 |
| 网格距离场、全局距离场、薄壁与重叠 · 软件 | `Lumen.cpp::IsSoftwareRayTracingSupported`、`LumenMeshSDFCulling.cpp`、`LumenScreenProbeTracing.cpp`；项目须生成距离场，关闭 Lumen 硬件追踪；区分近场 mesh SDF 和 global SDF。 | `red_wall_door`、`foliage_skin_groom` 记录近处 `TraceMeshSDFs` 与远处全局追踪。薄壁、两重实例和关闭细节追踪的对照应展示漏光及遮挡差异。 | 已验证后端。Godot SDFGI 体素距离表示与 UE 的逐网格 SDF 不同；网格 SDF 流送和薄壁厚度扫描专项待验证。 |
| 硬件三角形、近场 BLAS/TLAS · 硬件 | `LumenHardwareRayTracingCommon.cpp`、`RayTracing/RayTracingScene.cpp`；运行时需要 RT 及 Inline 或 RayGen 能力。间接 RayGen 另要求 RT shader 与 indirect dispatch。 | `red_wall_door` 保存 ScreenProbeGather 内的 HW dispatch 和移动几何可见性；关闭屏幕追踪以隔离 BVH。 | 已验证后端。Godot Vulkan 基线走原有渲染器；其设备扩展和未来 Ray Query / pipeline 模式要各自核实。 |

## 反射、透明与表面

| 功能和后端 | UE 源码入口及条件 | 场景、UE 输出与预期现象 | Godot 基线、差异与验收状态 |
| --- | --- | --- | --- |
| 离屏反射与光滑度阶梯 · 软 / 硬 | `LumenReflections.cpp::ShouldRenderLumenReflections`、`LumenReflectionTracing.cpp`；反射方法选 Lumen 及相应 show flag。记录粗糙度阈值和粗糙镜面 GI 的混合。 | `reflection_steps` 四球、后镜与离屏色板。对照 `Lumen.Reflections.SpecularIndirect`、粗糙探针结果、最终色，检查离屏色板位置和轮廓宽度。 | 常规采集。Godot SSR 仅能追踪屏幕可见内容；其 GI 反射和 SSR 合成分别标记。 |
| Surface Cache / 命中点着色 · 硬件 | `LumenHardwareRayTracingCommon.cpp`：`r.Lumen.HardwareRayTracing.LightingMode` 的 0 使用缓存，1 对 GI 与反射做命中着色，2 仅反射；`IsHardwareRayTracedHitLightingSupported` 还要求 RayGen、间接 dispatch 和允许 HitLighting。 | `reflection_steps` 固定反射几何，切换模式并保存相应的 RayGen dispatch，镜中直接光与阴影应随命中点材质变化。 | UE 在模式 2、关闭屏幕反射追踪时实测 `ReflectionHardwareRayTracingRGS hit-lighting`。直接光开关、模式 1 对 GI 的作用另测。 |
| 双镜与递归反弹 · 硬件命中着色 | `LumenReflectionTracing.cpp::GetMaxReflectionBounces`、`LumenReflectionHardwareRayTracing.cpp`；检查 PostProcess 和 `r.Lumen.Reflections.MaxBounces` 的实际生效值。 | `reflection_steps` 中用仅在第二次反弹可见的标记，对比 1 与 2 次以上的同一 ROI；只有额外显出的标记才证明递归。 | UE 原生反射 AOV 中有 9,249 个像素在两次重复都超过反弹次数对照的局部噪声和 0.01 阈值。各像素命中链详见独立反弹对照记录。 |
| 烘焙 GI 加独立反射 · 硬件 | `ShouldRenderLumenReflections` 的 standalone 分支在 Lumen GI 关闭时要求 HWRT reflection 和 HitLighting 支持。 | `reflection_steps` 记录关 GI 后缺少相应 GI pass、镜中离屏标记；另用具备烘焙数据的 `ReallyEmpty` 检验组合。 | UE 已在关闭动态 GI 后捕获 `ReflectionHardwareRayTracingRGS hit-lighting`。`ReallyEmpty` 的烘焙 volumetric lightmap 开 / 关使地面 base-pass 均值从 0.02733 变为 0，两次均保留独立反射。双端等价场景的表面 lightmap 对照另测。 |
| 最前层半透明反射 · 软 / 硬，依反射条件 | `FrontLayerTranslucency.cpp::ShouldRenderFrontLayerTranslucency` 与 `UseFrontLayerTranslucencyReflections`；材质须写入 front layer 且不在 motion blur 后绘制。 | `glass_water_fog` 的重叠玻璃变体，检查 FrontLayerTranslucency G-buffer、`Lumen.Reflections.FrontLayer.*` 与后层结果。 | UE 的玻璃专项已捕获 `LumenFrontLayerTranslucencyReflections`；叠放两透明层时的光度归属仍需分层验证。 |
| 射线折射、透明反弹 · 硬件命中着色 | `LumenReflectionTracing.cpp` 的 `r.RayTracedTranslucency.Allowed`、`UseRayTracedRefraction` 与 `GetMaxRefractionBounces`。射线透明路径与前层反射分别运行。 | `glass_water_fog` 中分别观察前后折射标记，扫折射次数并记录实际走射线的证据。屏幕扭曲的大致形状不充分。 | UE 在后镜看见相机背后的两层折射率 1.5 玻璃及棋盘。1 → 3 次的两轮反射 RGB 平均绝对变化为 0.123484 和 0.123532；移除玻璃后切换次数的差为 0。5,816 个有效镜面像素中有 2,710 个在同一通道满足重复、方向和阈值要求。[计算脚本](ue/glass_comparison.py) |
| 单层水反射 · 软 / 硬，依水面管线 | `SingleLayerWaterRendering.cpp` 和 `LumenReflections.cpp` 的 `ELumenReflectionPass::SingleLayerWater`；使用 Single Layer Water 着色模型。 | `glass_water_fog` 的 water ROI；记录水面材质、`SLW::LumenReflections` 和水层合成后的图像，移动后方标记。 | 已在软件距离场配置捕获 `SLW::LumenReflections`。Godot 透明水材质保留模型差异。 |
| 透明体积 GI 与雾散射 · 软 / 硬 | `LumenTranslucencyVolumeLighting.cpp`、`LumenTranslucencyRadianceCache.cpp`、`VolumetricFog.cpp`；后者的 `bUseLumenGI` 取决于已生成的 translucency GI volume 和平台支持。 | `glass_water_fog`，分别关体积 GI、关雾；记录体积照明网格及标有 Lumen 的 LightScattering，比较空气、玻璃后的亮度。 | UE 实测 `LightScattering 48x27x128 SS:4  LF Lumen`，证明雾积分采用 Lumen GI 体积。透明体的独立透射量仍需拆分。 |
| 双面植被与次表面 · 软 / 硬 | `LumenScreenProbeGather.cpp` 的 `TwoSidedFoliageBackfaceDiffuse`、`DiffuseIndirectComposite.usf`。分别选择 Two Sided Foliage 与实际使用背面/次表面项的模型。 | `foliage_skin_groom` 的逆光叶片；记录背面漫反射纹理、正反面及开关差异，另测皮肤次表面。 | 叶片与类皮肤材质为常规样本；背面项和次表面透光分别验证。 |
| 清漆与各向异性 · 软 / 硬，按材质 | `DiffuseIndirectComposite.usf` 的 `ClearCoatLayerCombine`；`Lumen/LumenReflections.usf` 的射线生成使用材质 BSDF。记录切线和实际各向异性值。 | `foliage_skin_groom` 中对清漆开关和拉丝切线旋转 90°分别取样，检验上下层响应和反射长轴。 | Godot StandardMaterial3D 可提供对应参数。常规图像和材质模型专项判定分列。 |
| 分层材质、多 closure · 软 / 硬，依 G-buffer | `Lumen.cpp::SupportsMultipleClosureEvaluation` 需要 Substrate、非 Blendable GBuffer 和视图最大 closure 数大于 1。 | 在 `foliage_skin_groom` 另做多层变体，记录 closure 数与各层输出，对照简化单层。 | 清漆球不独立证明多 closure。专项待验证。 |
| 蒙皮与动态加速结构 · 硬件 | `RayTracing/RayTracingInstance.cpp`、`RayTracing/RayTracingScene.cpp`、`LumenScreenProbeHardwareRayTracing.cpp`；真正的变形几何须进入光追场景。 | `foliage_skin_groom_special` 加载骨架网格，在固定 actor 根变换下改变骨骼姿态，比较轮廓及加速结构更新。 | 固定相机和角色根变换，68 根骨骼中 65 根移动超过 1 cm，轮廓异或为 559 像素，共同覆盖像素的深度变化 P95 为 22.58 cm。两姿态与过渡都有 `RayTracingDynamicUpdateBuild`，隐藏角色后该事件消失。见 `diagnostics-skin/result.json`。 |
| Groom 遮蔽 · 依子路径 | `LumenScreenProbeTracing.cpp` 在 HairStrands 的视图体素可用时选择相应 permutation；屏幕上的发丝命中与 voxel tracing 分别取证。 | `foliage_skin_groom_special` 的实际 Groom；捕获 `TraceMeshSDFs(Scene, HairStrands)` 或 `TraceGlobalSDFAndApplyRadianceCache and HairStrands`，对比关闭体素后的遮蔽。 | UE 使用真实睫毛 Groom、刚体 strands LOD 并启用体素化。软件路径实测 `TraceMeshSDFs(Scene, HairStrands)`。Godot 共享球体仅作几何参照。[专项资产生成器](ue_special.py) |

## 大世界、替代算法与诊断

| 功能和后端 | UE 源码入口及条件 | 场景、UE 输出与预期现象 | Godot 基线、差异与验收状态 |
| --- | --- | --- | --- |
| 高度场与地形阴影 · 依子路径 | `LumenHeightfields.cpp`、`LumenMeshSDFCulling.cpp`；启用 `r.LumenScene.Heightfield.Tracing`，场景需提供高度场数据。硬件几何命中与软件高度场分开验证。 | `terrain_far_field` 的地形专项需实际 Landscape 或高度场，有坡度、遮挡和跨 tile 边缘。保存高度场对象数及参与计算的 trace。 | UE 原生 `/Engine/Maps/Templates/OpenWorld` 含 LandscapeStreamingProxy，已对软件高度场开 / 关各采两次，画面差幅与重复噪声重叠。保留逐射线高度场命中为待验证项。 |
| 近远场切换及独立代理 · 硬件 | `LumenScene.cpp` 的 `r.LumenScene.FarField`，screen probe / reflections 各有 HW FarField 开关；检查 `FarField.OcclusionOnly`、近场范围、远场最大追踪距离及代理的 RT 层。 | `terrain_far_field_special` 隐藏光栅代理；关闭屏幕追踪，对比远场开/关，需捕获专用结构的命中、代理 ID 或同等可追溯证据。区分有色命中和仅遮挡。 | UE 独立远场结构实测 4 条有效新命中。近场反射球上 4 个像素的 `TraceHit` 由约 199 m 正值 miss 变为 244.48–249.76 m 负值 hit。场景只有一个隐藏的远场代理。[命中解码](ue/far_hits.py) |
| 距离场流送、级联更新与镜头切换 · 软件 / 共用缓存 | `DistanceFieldStreaming.cpp`、`DistanceFieldObjectManagement.cpp`、`LumenSceneGPUDrivenUpdate.cpp`；切换视角与资源驻留是不同变量。 | `terrain_far_field` 帧 1 跳至远区、帧 32 返回，比较新视图、恢复历史和缓存缺失。专项强制流入/卸载不同区域并记录驻留状态。 | UE 原生 OpenWorld 移动 750 m 再返回，LandscapeStreamingProxy 计数为 44 → 30 → 44，第一段集合对称差为 30，返回后恢复原集合。这证明区域几何流送；逐网格距离场 mip 的驻留及显存回收需另采。 |
| Irradiance Field Gather · 依探针后端 | `Lumen.cpp::GetFinalGatherMethod` 与 `LumenIrradianceFieldGather.cpp`，`r.Lumen.FinalGatherMethod=0`。 | `emissive_room` 对照 1 与 0；记录对应终采集事件、辐照度场和输出，分别量化边界漏光。 | UE 硬件路径已捕获 `LumenIrradianceFieldGather`；与默认方法的定量漏光差异另计。 |
| 实验性 ReSTIR Gather · UE 硬件 | `LumenReSTIRGather.cpp::UseReSTIRGather` 需要 `r.Lumen.FinalGatherMethod=2`、HWRT、Lumen GI 与 `SP_PCD3D_SM6`。条件不满足时 `GetFinalGatherMethod` 会落入其他分支。 | `emissive_room` 记录 reservoir 实际更新、重用和收敛，另做不满足条件的回退对照。 | UE 硬件路径捕获 `LumenReSTIRGather` 与 `InitialSampling`。同一设置强制软件后观察到 `LumenScreenProbeGather` 及 `TraceMeshSDFs`。Godot Vulkan 实现待后续阶段。 |
| 多视图、次级视图与立体优化 · 依视图族 | `Lumen.cpp::ShouldRenderLumenForViewFamily` 检查视图数上限及 cube capture 例外；`IsLumenFeatureAllowedForView` 还要求 ViewState，排除 planar reflection 和 reflection capture。`LumenDiffuseIndirect.cpp::ShouldUseStereoLumenOptimizations` 单独控制立体优化。 | `terrain_far_field` 增加双视图、单独 capture 与超限组合，对每个 view 分别保存缓存、执行分支或回退。 | 基线为单视图。专项待验证。 |
| 卡片、表面、光线、探针可视化 · 依显示选项 | `LumenVisualize.cpp`、`LumenVisualizeHardwareRayTracing.cpp`、`LumenVisualizeRadianceCache.cpp`；分别使用 surface cache feedback、card placement、radiance cache 和追踪视图。 | 用红墙、远场镜头的同帧 beauty、调试图及 GPU 事件交叉检查缺页、探针与命中来源。 | 调试图有独立色标，亮度对比仍使用线性缓冲。专项待验证。 |
| 质量分档、延迟与资源回收 · 软 / 硬 | 记录实际有效的 GI / reflection scalability、缓存预算、探针分辨率、屏幕追踪和后端；固定内部分辨率后采集 GPU 时间。 | 六组场景。最终性能验收在 1080p 分开记录 GPU 阶段、P50、P95、显存峰值、TLAS / 缓存更新，另测禁用功能和长时间流送。 | 本阶段小分辨率图像用于逐像素参照。性能实测属于阶段 7。 |

## 专项证据与复现

本机专项原始文件位于 `F:\LumenReferenceBuild\Evidence\Phase1`。以下为该目录内的相对路径；GPU 捕获目录 `f000/Base` 保留实际设备、CVar 和 pass 列表。独立专项在 UE 上运行，使用与共享基线分开的地图或 CVar。

| 核对项 | 证据 |
| --- | --- |
| 终采集选择、折回屏幕探针、水与雾、首层玻璃 | `diagnostics/{irradiance_field,restir,restir_sw_fallback,water_and_fog,front_layer}/diagnostic.json` |
| 命中点着色、禁用动态 GI 的独立反射 | `diagnostics-strands/{hit_lighting,standalone_reflection}/diagnostic.json`；烘焙及独立反射的明暗开关、恢复试验见 `diagnostics-baked-paired/summary.json`。 |
| 天光室内外差异 | `diagnostics-variants/author.json`、`diagnostics-variants/{sky_on,sky_off}/channels/diffuse_indirect.npy`。两侧均使用共享的 indoor / outdoor ROI。 |
| 反射中的折射反弹 | `diagnostics-glass-ab/author.json`、`diagnostics-glass-repeat/comparison.json`。后者比较两次独立过程及移除两片玻璃后的结果。 |
| Groom 的实际体素参与 | `diagnostics-rigid/author.json`、`diagnostics-rigid/strands/diagnostic.json` |
| 远场独立命中 | `diagnostics-far-hits/far-hit-evidence.json` 中列出 GPU 资源及版本、像素坐标、近场 miss 与远场 hit 距离；开关对照的 pass 表分别在 `far_on` 与 `far_off` 子目录。 |
| 真实地形与跨区流送 | `landscape/comparison.json` |
| 双端镜头、几何对齐与步变响应 | `analysis/motion-ue.json`、`analysis/motion-godot.json`。每视图记录可见对象、各 ROI 的对象构成、渲染深度与解析深度的误差。时序结果记录两次重复落入末样本波动带的首个采样帧；样本不足时保留该状态。 |

在公共场景生成后，从本目录执行下列命令可复测专项。使用新的输出目录以保留上次的原始证据。

```powershell
python -B ue/diagnostics.py --output $newEvidence --author
python -B ue/diagnostics.py --output $newEvidence
python -B ue/far_hits.py "$newEvidence/far_on" --output "$newEvidence/far-hit-evidence.json"
python -B motion.py --inventory $imageIndex --out "$newEvidence/motion.json"
```

Godot 基线的实现入口为 [Forward+ 场景渲染](../../../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp)、[SDFGI 与 VoxelGI](../../../servers/rendering/renderer_rd/environment/gi.cpp)、[SSR 与其他屏幕效果](../../../servers/rendering/renderer_rd/effects/ss_effects.cpp) 和[体积雾](../../../servers/rendering/renderer_rd/environment/fog.cpp)。比较报告应注明直接光的提取方法、GI 和反射位于材质响应前还是后、法线坐标系、深度单位和最终色的曝光。对不可换算的通道保留各端原始值，画质判定使用语义已对齐的输出。
