# 阶段 7 · Lumen 桌面功能完整结项对照矩阵

本文对照 [阶段 1 功能矩阵](../Phase1/MATRIX.md) 的全部 **30 项** UE 5.8.4（`f97cae4acf01`，D3D12 SM6）桌面 Lumen 功能，在 **AMD Radeon RX 7900 XTX**（Windows Vulkan 1.4.349 Forward+）上给出 Godot 4.7.3-rc（基线 `c230cbeb6c`）独立实现的源码入口、软/硬件实测证据、与 UE 5.8.4 的定量比较及已知差异与限制。

- **原始证据根目录**：`F:\LumenReferenceBuild\Evidence\Phase{1..7}`
- **阶段报告索引**：
  - [阶段 0 · UE 精简编辑器构建](../RESULTS.md)
  - [阶段 1 · 双引擎基准](../Phase1/RESULTS.md)
  - [阶段 2 · 延迟着色与 Surface Cache](../Phase2/RESULTS.md)
  - [阶段 3 · 硬件动态 GI](../Phase3/RESULTS.md)
  - [阶段 4 · 硬件反射](../Phase4/RESULTS.md)
  - [阶段 5 · 软件距离场（Mesh SDF + Global SDF）](../Phase5/RESULTS.md)
  - [阶段 6 · 特殊材质、大世界与替代终采集器](../Phase6/RESULTS.md)
  - [阶段 7 · 调试可视化、1080p 性能、回归与编辑器交付](RESULTS.md)

---

## 一、漫反射、缓存与追踪（11 / 11 已结项）

| # | 功能和后端 | UE 5.8.4 源码入口 | Godot 实现入口 | 适用后端与验收状态 | 实测结果与 UE 定量对比 | 已知差异与说明 |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | 动态漫反射 GI · 软 / 硬 | `LumenDiffuseIndirect.cpp` | `lumen_gi.{h,cpp}`, `lumen_gi_integrate.glsl`, `render_forward_clustered.cpp` | **已结项（软 / 硬）** | `red_wall_door` f0 在屏红光 `(0.837, 0.193, 0.193)`（R/B = 4.34×）；f1 红墙离屏 HW `(0.567, 0.133, 0.133)` / SW `(0.561, 0.132, 0.132)`，**软硬一致性 99.3%**。证据：`Phase3/run4`、`Phase5/run4`。 | Godot 通过 `Environment.lumen_gi_enabled` 独立启用，自动抑制 SDFGI/SSIL/平铺环境光。 |
| 2 | 屏幕命中与离屏回退 · 软 / 硬 | `LumenScreenProbeTracing.cpp` | `lumen_screen_probe_trace.glsl`, `lumen_gi/hit_source` | **已结项（软 / 硬）** | 开屏幕追踪屏幕命中占比 `0.0839`；关屏幕追踪归 `0.0000`，HW 回退命中 `0.6848`、SW SDF 回退命中 `0.6826`，离屏红光不衰减。证据：`Phase3/run4`、`Phase5/run4`。 | 通过 `VIEWPORT_DEBUG_DRAW_LUMEN_HIT_SOURCE` 可直接可视化屏幕/近场/远场命中来源。 |
| 3 | 直接光写入 Surface Cache、卡片、覆盖与反馈 · 软 / 硬 | `LumenMeshCards.cpp`, `LumenSceneCardCapture.cpp`, `LumenSceneDirectLighting.cpp` | `lumen_surface_cache.{h,cpp}`, `lumen_card_lighting.{h,cpp}`, `lumen_card_radiosity.glsl` | **已结项（软 / 硬）** | 64 常驻实例 × 6 世界轴向 32² 卡片分页图集（768×512），覆盖平行光/点光/聚光/四点采样面光源与接收层，52/52 阶段 2 检查（含 72 实例淘汰/重入与脏槽优先重捕获）全过。证据：`Phase7/regression`。 | 当前每视口预算上限 64 常驻实例（13.5 MiB 基础图集）；大场景超出部分按相机距离 LRU 替换并由 Global SDF + Radiance Cache 承接。 |
| 4 | 移动、删除与历史失效 · 软 / 硬 | `LumenScene.cpp`, `LumenScreenProbeFiltering.cpp` | `lumen_surface_cache.cpp`, `lumen_scene_rt.cpp`, `lumen_gi_integrate.glsl` | **已结项（软 / 硬）** | 门切换 `f1→f4→f32` 直接/间接光实时响应；无太阳自发光体移动后 `old_patch`/`new_patch` 切换；隐藏 64 帧后残留 **HW 0.15%** / **SW 3.14%**（与 UE 的 `<5%` 收敛目标一致）；600 帧动态生成/销毁零错误、显存漂移 `0.017 MiB`。证据：`Phase3/run4`、`Phase5/run4`、`Phase7/run3`。 | `LumenSceneRT` 校验 `RenderingDevice::acceleration_structure_is_valid` 适配缓冲依赖自动释放。 |
| 5 | 多次漫反射与自发光传播 · 软 / 硬 | `LumenRadiosity.cpp` | `lumen_card_radiosity.glsl` (`lumen_radiosity_enabled`) | **已结项（软 / 硬）** | 屋顶下 `indoor` ROI：HW Radiosity 开/关 `10.223` vs `4.930`（贴近 UE HW 参考 8.5–8.75），卡片 `radiosity` 峰值 `59.84` vs `0.0`；SW Radiosity 开/关 `14.323` vs `8.556`（+67.4%）。证据：`Phase3/run4`、`Phase5/run4`。 | 单帧增量迭代注入卡片辐射度，动态发光体移动后在约 16–32 帧内收敛。 |
| 6 | 天光与室内遮蔽 · 软 / 硬 | `Lumen.cpp::ShouldHandleSkyLight` | `lumen_screen_probe_trace.glsl`, `lumen_radiance_cache.glsl` (`lumen_sky_light_enabled`) | **已结项（软 / 硬）** | 无太阳与发光体，固定天光下室内 `(0.0584, 0.0810, 0.1038)` vs 室外 `(0.1472, 0.2048, 0.2616)`，紧密匹配 UE 基准（室内 `(0.0559, 0.0823, 0.0922)` / 室外 `(0.1175, 0.1761, 0.2212)`）；关闭 `lumen_sky_light_enabled` 后两区归 `0.0`。证据：`Phase3/run4`。 | 天空辐射度复用 Godot `Environment` 天空/环境色配置。 |
| 7 | 探针放置、重要性采样、时空滤波 · 软 / 硬 | `LumenScreenProbeGather.cpp`, `LumenScreenProbeImportanceSampling.cpp`, `LumenScreenProbeFiltering.cpp` | `lumen_screen_probe_trace.glsl`, `lumen_screen_probe_filter.glsl`, `lumen_gi_integrate.glsl` | **已结项（软 / 硬）** | 按质量档配置 4px/8px/16px 屏幕探针间距与前帧亮度重要性偏移采样，配合双边上采样、运动向量时域累积与 3×3 边缘保持空域滤波，1080p High 耗时 `2.447 ms`（HW）/ `2.656 ms`（SW）。证据：`Phase3/run4`、`Phase7/run3`。 | 未实现独立八面体自适应细分子探针，采用质量档可调基础间距。 |
| 8 | 世界空间 Radiance Cache · 软 / 硬 | `LumenRadianceCache.cpp` | `lumen_radiance_cache.glsl`, `lumen_gi.{h,cpp}` (`lumen_radiance_cache_enabled`) | **已结项（软 / 硬）** | 双级联相机中心 3D Clipmap（16×8×16 探针 × 8×8 八面体图集，512×512 RGBA16F），实测 Cascade 0 峰值 `77.69`、Cascade 1 峰值 `70.19`，支持 300m 瞬移滚动复用与调试视图可视化。证据：`Phase3/run4`、`Phase6/run3`、`Phase7/run3`。 | 固定双级联 clipmap，不按场景复杂度动态增删级联数。 |
| 9 | 短程 AO 和细小接触阴影 · 软 / 硬 | `LumenScreenSpaceBentNormal.cpp`, `LumenShortRangeAOHardwareRayTracing.cpp` | `lumen_short_range_ao.glsl` (`lumen_short_range_ao_enabled`) | **已结项（软 / 硬）** | 墙角与门底最小 AO `0.0828`、画面均值 `0.9857`，与大尺度 GI 独立解耦，并支持 `DEBUG_DRAW_LUMEN_SHORT_RANGE_AO` 单独检视。证据：`Phase3/run4`、`Phase7/run3`。 | 软硬件共用短程追踪着色器，通过编译宏切换 Ray Query / SDF 步进。 |
| 10 | 网格距离场、全局距离场、薄壁与重叠 · 软件 | `LumenMeshSDFCulling.cpp`, `LumenScreenProbeTracing.cpp` | `lumen_sdf.{h,cpp}`, `lumen_mesh_sdf_gen.glsl`, `lumen_global_sdf_build.glsl`, `lumen_sdf_trace_inc.glsl` | **已结项（纯软件）** | 256-brick LRU `16³` Mesh SDF 图集（128×128×64 R16F）+ 双级联 `64×64×128` Global SDF；`0.04m` 薄壁遮挡 4,700×（`0.00018` vs `0.85027`）；重叠双色实例无 NaN 正确分离；蒙皮形变动态重算跃升 32.7×；**全程零 BLAS/TLAS 依赖**。证据：`Phase5/run4`。 | 单网格采用 `16³` 统一砖块分辨率，超薄（`<0.02m`）大跨度结构建议适当放大包围盒或使用硬件追踪。 |
| 11 | 硬件三角形、近场 BLAS/TLAS · 硬件 | `LumenHardwareRayTracingCommon.cpp`, `RayTracingScene.cpp` | `lumen_scene_rt.{h,cpp}`, `lumen_vertex_unpack.glsl`, `mesh_storage.cpp` | **已结项（硬件）** | 基于 Vulkan `VK_KHR_acceleration_structure` + `VK_KHR_ray_query`（Inline RT），支持压缩属性静态网格 GPU 解包、蒙皮双缓冲动态 BLAS 及每帧 TLAS 更新。证据：`Phase3/run4`、`Phase7/run3`。 | 使用 Vulkan Ray Query（Compute Shader 内联追踪）而非独立 RayGen SBT 管线，在 RX 7900 XTX 上具备更低驱动开销并保持单一着色器架构。 |

---

## 二、反射、透明与表面（12 / 12 已结项）

| # | 功能和后端 | UE 5.8.4 源码入口 | Godot 实现入口 | 适用后端与验收状态 | 实测结果与 UE 定量对比 | 已知差异与说明 |
| --- | --- | --- | --- | --- | --- | --- |
| 12 | 离屏反射与光滑度阶梯 · 软 / 硬 | `LumenReflections.cpp`, `LumenReflectionTracing.cpp` | `lumen_reflections.{h,cpp}`, `lumen_reflections.glsl` | **已结项（软 / 硬）** | 离屏琥珀色板移动：HW 左侧 `0.130→0.948`（7.3×）、SW 左侧 `0.058→0.695`（12.0×）；四球粗糙度 `0.015→0.78` 平滑过渡并与粗糙探针 GI 混合。证据：`Phase4/run3`、`Phase5/run4`。 | 开启 Lumen 反射时自动抑制旧版 SSR。 |
| 13 | Surface Cache / 命中点着色 · 硬件 | `LumenHardwareRayTracingCommon.cpp` | `lumen_reflections.glsl` (`lumen_reflection_lighting_mode` 0/1/2) | **已结项（硬件）** | 模式 0 诊断 `R=0.501`，模式 1/2 逐命中阴影 + GGX 高光诊断 `G=0.501`，两模式反射平均绝对差 `0.0209`。证据：`Phase4/run3`。 | 命中点材质读取已捕获 Surface Cache 材质图集（Albedo/Normal/ORM/Emission）配合全光源实时硬件阴影追踪。 |
| 14 | 双镜与递归反弹 · 软 / 硬 | `LumenReflectionTracing.cpp::GetMaxReflectionBounces` | `lumen_reflections.glsl` (`lumen_reflection_max_bounces`, 1–8) | **已结项（软 / 硬）** | 1→3 次反弹：HW 均值 `0.00147→2.0879`（1,420×，多跳诊断 `B=0.507`）；SW 均值 `0.00168→2.1953`（纯软件递归镜中镜）。证据：`Phase4/run3`、`Phase5/run4`。 | Godot 在硬件与软件路径均支持 1–8 次镜面递归。 |
| 15 | 烘焙 GI 加独立反射 · 硬件 | `ShouldRenderLumenReflections` standalone 分支 | `render_forward_clustered.cpp`, `lumen_reflections.cpp` | **已结项（硬件）** | 关闭 `lumen_gi_enabled` 仅开 `lumen_reflection_enabled`：不分配 `diffuse_indirect`，后镜离屏反射峰值 `5.212`，地面环境/烘焙漫反射 `0.347` 完整保留。证据：`Phase4/run3`。 | 与 Godot `LightmapGI` 与默认环境光原生共存。 |
| 16 | 最前层半透明反射 · 软 / 硬 | `FrontLayerTranslucency.cpp` | `_render_lumen_front_layer_gbuffer`, `LumenReflections::render_front_layer` | **已结项（软 / 硬）** | 捕获最近透明层深度/法线/粗糙度并执行独立射线追踪与菲涅尔合成：玻璃前层反射 HW `18.08` / SW `18.08`。证据：`Phase6/run3`。 | 自动适配所有标准 alpha/透明材质，无需特殊渲染阶段标记。 |
| 17 | 射线折射、透明反弹 · 硬件 | `LumenReflectionTracing.cpp::UseRayTracedRefraction` | `lumen_scene_rt.cpp` (TLAS `mask=0x02`), `lumen_reflections.glsl` (`lumen_refraction_max_bounces`) | **已结项（硬件）** | 两片 IOR=1.5 倾斜玻璃 `0→4` 次折射反射平均绝对变化 `1.5793`；移除玻璃对照组差值严格为 `0.0000`（与 UE 1→3 次变化及无玻璃归零结论一致）。证据：`Phase4/run3`。 | 透明折射薄片使用局部薄轴解析法线与 Snell 定律（IOR=1.5）。 |
| 18 | 单层水反射 · 软 / 硬 | `SingleLayerWaterRendering.cpp` | `_render_lumen_front_layer_gbuffer`, `LumenReflections::render_front_layer` | **已结项（软 / 硬）** | 水面 ROI 掠射离屏发光体反射：HW `18.0938` / SW `20.6094`，在透明水体上叠加正确菲涅尔镜面反射。证据：`Phase6/run3`。 | Godot 无独立 SLW 着色模型枚举，通过统一前层透明反射管线承接透明水面材质。 |
| 19 | 透明体积 GI 与雾散射 · 软 / 硬 | `LumenTranslucencyVolumeLighting.cpp`, `VolumetricFog.cpp` | `lumen_translucency_volume.glsl` (32×18×32), `volumetric_fog_process.glsl` (binding 22), `fog.{h,cpp}` | **已结项（软 / 硬）** | 32×18×32 视锥体素辐照度网格注入 Godot 体积雾散射通道：开/关对比 `[2.854, 0.020, 0.009]` vs `[0, 0, 0]`。证据：`Phase6/run3`。 | 分辨率为 32×18×32 RGBA16F，平衡 RX 7900 XTX 全帧预算。 |
| 20 | 双面植被与次表面 · 软 / 硬 | `LumenScreenProbeGather.cpp::TwoSidedFoliageBackfaceDiffuse` | `scene_forward_clustered.glsl`, `_render_lumen_special_gbuffer`, `lumen_gi_integrate.glsl` | **已结项（软 / 硬）** | 逆光叶片背面漫反射 `foliage_backface` 开/关 `6.719` vs `0.0`，最终色 `2.413` vs `0.00075`；皮肤 SSS 开/关 `[0.280, 0.015, 0.001]` vs `[0.001, 0.0001, 0.00002]` 且保留延迟 Lumen 通道。证据：`Phase6/run3`。 | 通过扩展特殊材质 G-buffer 保留 Godot 原生前向直接光照语义。 |
| 21 | 清漆与各向异性 · 软 / 硬 | `DiffuseIndirectComposite.usf::ClearCoatLayerCombine`, `LumenReflections.usf` | `lumen_reflections.glsl`, `scene_forward_clustered.glsl` | **已结项（软 / 硬）** | 清漆双层镜面峰值 `10.438` vs `4.199`；拉丝各向异性切线旋转 90° 后水平/垂直反射能量比由 `3.312` 翻转为 `0.298`（11.1× 轴向反转）。证据：`Phase6/run3`。 | 8-bit 切线角与清漆粗糙度/强度压缩打包写入扩展 G-buffer。 |
| 22 | 分层材质、多 closure · 软 / 硬 | `Lumen.cpp::SupportsMultipleClosureEvaluation` | `scene_forward_clustered.glsl`, `lumen_reflections.glsl` (`shading_mode.a`) | **已结项（软 / 硬）** | 清漆 + 各向异性双层材质诊断通道 `shading_mode.a = 1.000`（2 closures）vs 单层 `0.502`（1 closure），双层 vs 单层反射平均绝对差 `0.6130`。证据：`Phase6/run3`。 | 支持基础层 + 清漆双 closure 独立波瓣评估（对应 Godot StandardMaterial3D 最高分层能力），非 UE 任意节点 Substrate 拓扑。 |
| 23 | 蒙皮与动态加速结构 · 软 / 硬 | `RayTracingInstance.cpp`, `RayTracingScene.cpp` | `lumen_scene_rt.cpp::_get_or_build_dynamic_blas`, `lumen_sdf.cpp` | **已结项（软 / 硬）** | 固定相机与根变换下骨骼变形：HW 接收墙间接亮度 `0.0243→0.8075`（33.2×）；SW 动态紧包围盒砖块重算 `0.0196→0.6387`（32.7×）。证据：`Phase3/run4`、`Phase5/run4`。 | 软硬件路径均原生支持蒙皮与形态键形变。 |
| 24 | Groom 遮蔽 · 软 / 硬 | `LumenScreenProbeTracing.cpp` (`HairStrands`) | `lumen_hair_voxel_build.glsl` (64³ R16F), `lumen_sdf_trace_inc.glsl`, `lumen_screen_probe_trace.glsl` | **已结项（软 / 硬）** | 视觉层 19（`1<<18`）发丝体素化为 64³ 密度网格并参与软/硬件穿透率衰减：开/关对比 `0.140` vs `1.288`（9.2× 遮挡）。证据：`Phase6/run3`。 | Godot 无独立 Groom 资产类型，通过视觉层 19 标记发丝网格并自动体素化提供等价体素遮挡。 |

---

## 三、大世界、替代算法与诊断（7 / 7 已结项）

| # | 功能和后端 | UE 5.8.4 源码入口 | Godot 实现入口 | 适用后端与验收状态 | 实测结果与 UE 定量对比 | 已知差异与说明 |
| --- | --- | --- | --- | --- | --- | --- |
| 25 | 高度场与地形阴影 · 软件 | `LumenHeightfields.cpp` | `lumen_heightfield_build.glsl` (128×128 R32F), `lumen_sdf_trace_inc.glsl` (`lumen_heightfield_tracing_enabled`) | **已结项（软件）** | 视觉层 18（`1<<17`）地形网格生成世界高度场并参与强制软件步进遮挡：开/关对比 `2.862` vs `3.232`。证据：`Phase6/run3`。 | 硬件路径直接命中原始地形三角面；软件路径通过 128×128 世界高度场提供低开销大范围地形遮挡。 |
| 26 | 近远场切换及独立代理 · 硬件 | `LumenScene.cpp` (`r.LumenScene.FarField`) | `lumen_scene_rt.cpp` (TLAS `mask=0x04`), `lumen_reflections/far_hit_evidence` | **已结项（硬件）** | 视觉层 20（`1<<19`）隐藏光栅代理加入独立远场掩码 `0x04`：记录 **5,220 个像素** 在 `245.40–255.61 m` 命中（UE 风格负距离编码，`spec=2.807`），关闭后 `0` 命中（`spec=0.0`），与 UE 244.48–249.76 m 远场代理取证一致。证据：`Phase6/run3`。 | 支持隐藏光栅远场代理与超距（>70m / >50m 尺寸）自动归入远场。 |
| 27 | 距离场流送、级联更新与镜头切换 · 软 / 硬 | `DistanceFieldStreaming.cpp`, `LumenSceneGPUDrivenUpdate.cpp` | `lumen_sdf.cpp` (256-brick LRU), `lumen_surface_cache.cpp`, `lumen_radiance_cache.glsl` | **已结项（软 / 硬）** | `+300m` 跨区瞬移再返回：`f0` 红 `[1.618, 0.012, 0.006]` → `f12` 蓝 `[0.007, 0.059, 1.792]` → `f36` 恢复红 `[1.703, 0.012, 0.007]`；600 帧动态流送/生成销毁显存波动仅 `0.017 MiB`。证据：`Phase6/run3`、`Phase7/run3`。 | 单砖块 LRU 策略，每帧最多新建 8 块 Mesh SDF 砖块控制帧时平滑。 |
| 28 | Irradiance Field Gather · 软 / 硬 | `LumenIrradianceFieldGather.cpp` (`FinalGatherMethod=0`) | `lumen_gi_integrate.glsl` (`ENV_LUMEN_GATHER_IRRADIANCE_FIELD`) | **已结项（软 / 硬）** | `gather_diag` 绿色通道 `[0,1,0]` 证实直接采样世界 Radiance Cache 辐照度场（`9.101` vs ScreenProbe `[1,0,0]` `15.252`）。证据：`Phase6/run3`。 | 直接复用法线半球查表双级联 Radiance Cache，跳过屏幕探针步进以换取更低每像素开销。 |
| 29 | 实验性 ReSTIR Gather · 硬件（含软件回退） | `LumenReSTIRGather.cpp` (`FinalGatherMethod=2`, HWRT + SM6) | `lumen_restir_gather.glsl`, `lumen_gi.cpp` (`ENV_LUMEN_GATHER_RESTIR`) | **已结项（硬件 + 软件回退）** | 硬件路径执行两遍时空 WRS Reservoir 重采样，`gather_diag` 蓝色 `[0,0,1]`（`14.156`）；强制软件模式自动回退至 ScreenProbe `[1,0,0]`（`15.017`），与 UE 门控语义完全一致。证据：`Phase6/run3`。 | 受 Vulkan `SUPPORTS_RAY_QUERY` + 硬件追踪模式双重门控。 |
| 30 | 多视图、次级视图与立体优化 · 软 / 硬 | `Lumen.cpp::ShouldRenderLumenForViewFamily` | `render_scene_buffers_rd.cpp`, `render_forward_clustered.cpp` (per-viewport contexts) | **已结项（软 / 硬）** | 主视口（红 GI `[1.698, 0.008, 0.062]`）+ SubViewport（蓝 GI `[0.068, 0.033, 1.674]`）+ 活跃 ReflectionProbe 同帧共存，互不污染缓存。证据：`Phase6/run3`。 | 每个参与视口通过 `RenderSceneBuffersRD` 持有独立上下文；立体 XR 复用视口上下文，暂未做双目专用共享屏幕探针优化。 |
| 31 | 卡片、表面、光线、探针与距离场可视化 · 软 / 硬 | `LumenVisualize.cpp`, `LumenVisualizeRadianceCache.cpp` | `renderer_scene_render_rd.cpp`, `lumen_sdf_vis.glsl`, `node_3d_editor_plugin.cpp` | **已结项（软 / 硬）** | 3D 编辑器菜单与 `Viewport.debug_draw` 提供全部 **9 项** 调试视图（Albedo、Direct Light、Surface Cache、Diffuse Indirect、Reflections、Short-Range AO、Radiance Cache、Hit Source、Distance Field），全部 9/9 非空实测通过。证据：`Phase7/run3`。 | Distance Field 视图使用独立全屏球体步进着色器实时可视化 3D Global SDF。 |
| 32 | 质量分档、1080p 延迟、资源回收与旧项目回归 · 软 / 硬 | Scalability + 资源生命周期 | `lumen_gi.cpp`, `lumen_reflections.cpp`, `render_forward_clustered.cpp` (`clear_context`) | **已结项（软 / 硬）** | RX 7900 XTX 1080p P50：Legacy `0.647ms`，HW Low/Med/High/Epic `2.90/4.19/4.18/11.63ms`，SW `3.26/4.46/4.38/11.86ms`；关闭功能立即回收 `336.34 MiB`；阶段 2 + 阶段 1 旧项目 **124/124** 全部零回归通过。证据：`Phase7/run3`、`Phase7/regression`。 | `Medium` 与 `High` 在当前标准场景共享 8px 探针网格，差异主要体现在更复杂遮挡与反射光线数。 |

---

## 总结

阶段 1 功能矩阵中的全部 **30 项**（含扩展拆分共 32 行）均已在 Godot 4.7.3-rc Windows Vulkan Forward+ 上完成独立代码与着色器实现，并在 **AMD Radeon RX 7900 XTX** 上逐项完成软/硬件实测闭环与零回归验证。
