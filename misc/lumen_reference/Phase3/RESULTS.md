# 阶段 3 · 硬件动态 GI（RX 7900 XTX 实测记录）

在 Godot 4.7.3-rc 的 Windows Vulkan Forward+ 渲染器中实现基于 `VK_KHR_acceleration_structure` 与 `VK_KHR_ray_query` 的完整硬件动态漫反射全局光照，并通过 `Environment` 暴露独立的 Lumen GI 与反射开关、追踪模式、质量档、聚集方式和子功能开关。

## 实现结构

- **Environment / RenderingServer 接口**：新增 `lumen_gi_enabled`、`lumen_reflection_enabled`、`lumen_tracing_mode`（Auto/Hardware/Software）、`lumen_quality`（Low/Medium/High/Epic）、`lumen_final_gather_method`、`lumen_gi_energy`、`lumen_sky_light_enabled`、`lumen_short_range_ao_enabled`、`lumen_screen_traces_enabled`、`lumen_radiosity_enabled`、`lumen_radiance_cache_enabled` 及反射/远场/高度场参数。开启 Lumen GI 时自动抑制旧版 SDFGI、SSIL 与无遮蔽平铺环境光，避免重复增亮；默认关闭时与原版 `c230cbeb6c` 逐位一致。
- **硬件加速结构 (`LumenSceneRT`)**：为 `MeshStorage` 的静态顶点/索引及蒙皮/形态键实例顶点缓冲附加 `DEVICE_ADDRESS`、`ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY` 和 `AS_STORAGE` 标记；对压缩属性静态网格通过 `lumen_vertex_unpack.glsl` 在 GPU 一次性解包后构建静态 BLAS 缓存；对蒙皮/形态键实例按双缓冲槽位缓存动态 BLAS 并在形变更新时重建；每帧为全部视口内及离屏场景实例构建 TLAS 与 `LumenRTInstance` 元数据表。
- **Surface Cache 阴影直接光与多次漫反射 (`lumen_card_radiosity.glsl`)**：在卡片上发射硬件阴影射线计算带遮挡直接漫反射，并追踪余弦加权半球多次漫反射辐射度写入 `lumen_surface_cache/radiosity` 与 `lumen_surface_cache/radiance`，结合卡片版本实现移动/隐藏后的快速失效与衰减。
- **世界空间 Radiance Cache (`lumen_radiance_cache.glsl`)**：以相机为中心的双级联 3D clipmap（每级 16 × 8 × 16 探针、8 × 8 八面体图集，合计 512 × 512 RGBA16F），支持相机移动复用与新滚入层刷新。
- **屏幕探针重要性采样、混合追踪与时空过滤 (`lumen_screen_probe_trace.glsl` / `lumen_screen_probe_filter.glsl` / `lumen_short_range_ao.glsl` / `lumen_gi_integrate.glsl`)**：按质量档放置屏幕探针（Epic 4px / High & Medium 8px / Low 16px），基于前帧亮度执行重要性偏移采样，先屏幕空间步进再硬件光追采样 Surface Cache，未命中时查询世界 Radiance Cache 或天光；结合短程接触 AO、双边上采样、运动向量时域累积与 3 × 3 边缘保持空域滤波，输出 `lumen_gi/diffuse_indirect`（材质响应前）并合成至 HDR 场景色。

## 本机实测（2026-11-23 · AMD Radeon RX 7900 XTX）

验证命令：

```powershell
python -B misc/lumen_reference/Phase3/run_phase3.py --engine bin/godot.windows.template_debug.x86_64.exe --output F:/LumenReferenceBuild/Evidence/Phase3/run4
```

被测模板 SHA-256：`276c5eb204dfd059b0e2debbf9bf8dc13c92c5d324af756cedf568a4608d7550`。全部 **12/12** 项硬件 GI 检查通过，零着色器/Vulkan/运行错误；阶段 2 全套回归（36/36 主控制场景含 `default`/`off` 对 `c230cbeb6c` 逐位一致 + 16/16 缓存压力）**52/52** 全部通过。

| 检查项 | 实测结果 |
| --- | --- |
| 红墙在屏反光 (`red_wall_door` f0) | `white_receiver` 间接 RGB = `(0.8374, 0.1928, 0.1929)`，红通道为绿蓝的 4.34 倍。 |
| 红墙离屏反光（开 / 关屏幕追踪，f1） | 开屏幕追踪 `(0.5700, 0.1330, 0.1330)`；关屏幕追踪纯硬件光追 `(0.5665, 0.1326, 0.1326)`，红墙完全离屏后仍保持 4.27 倍红色溢色。 |
| 命中来源隔离 (`hit_source`) | 开屏幕追踪屏幕命中占比 `0.0839`；关屏幕追踪屏幕命中归 `0.0000`，硬件光追命中占比 `0.6848`。 |
| 移动门遮挡与恢复 (`f1/f4/f32`) | 直接光 `0.4051 → 0.0000 → 0.4051`，间接光同步响应 `0.2259 → 0.2026 → 0.1403`。 |
| 短程接触 AO (`short_range_ao`) | 墙角/门底最小 AO = `0.0828`，画面均值 = `0.9857`。 |
| 自发光体移动传播 (`emissive_room` 无太阳) | `old_patch` `0.4104 → 0.1033`，`new_patch` `0.0621 → 0.3809`。 |
| 自发光体隐藏衰减 (`f31 → f96`) | `new_patch` 从 `0.3809` 降至 `0.000555`（残留 **0.15% < 5%**）。 |
| 多次漫反射消融 (`radiosity` 开 / 关) | 屋顶下 `indoor` 间接亮度 `10.223` vs `4.930`（贴近 UE 硬件参考量级 8.5–8.75）；卡片 `radiosity` 峰值 `59.84` vs `0.0`。 |
| 世界 Radiance Cache 驻留 | Cascade 0 峰值 `77.69`，Cascade 1 峰值 `70.19`。 |
| 天光室内外遮蔽 (`sky_on` / `sky_off`) | 室内 `(0.0584, 0.0810, 0.1038)` vs 室外 `(0.1472, 0.2048, 0.2616)`（UE 参考室内 `(0.0559, 0.0823, 0.0922)` / 室外 `(0.1175, 0.1761, 0.2212)`）；关闭后两区均归 `0.0`。 |
| 蒙皮网格动态 BLAS 更新 | 固定相机与根变换，骨骼移出遮挡路径后接收墙间接亮度从 `0.0243` 升至 `0.8075`。 |
