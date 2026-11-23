# 阶段 4 · 硬件反射（RX 7900 XTX 实测记录）

在阶段 3 的硬件加速结构与表面缓存之上，实现完整的 Lumen 硬件反射管线（`LumenReflections` / `lumen_reflections.glsl`），覆盖 Surface Cache 着色、命中点着色、光滑与粗糙 GGX 反射、多次镜面递归反弹、透明玻璃射线折射以及关闭动态 GI 时的独立反射。

## 实现结构

- **追踪与着色模式 (`lumen_reflections.glsl`)**：
  - 使用 GGX 重要性采样生成反射射线；超光滑表面（`roughness < 0.035`）直接发射精确镜像射线，高粗糙度（`roughness > 0.65`）平滑过渡混合屏幕探针漫反射 GI。
  - **Surface Cache 着色（模式 0）**：命中不透明三角形后从 `lumen_surface_cache/radiance` 采样辐射度。
  - **命中点着色（模式 1/2）**：在命中点采样材质（基础色、法线、ORM、自发光与辐射度），对全部场景光源发射逐命中硬件阴影射线，实时计算带遮挡直接漫反射 + GGX 直接镜面高光。
  - **多次镜面递归 (`lumen_reflection_max_bounces`, 1–8)**：当反射射线命中低粗糙度反射面（`roughness < 0.35`）时，按 Schlick 菲涅尔衰减 `throughput` 并递归发射二次及更深层镜面反射射线。
  - **透明玻璃射线折射 (`lumen_refraction_max_bounces`, 0–8)**：`LumenSceneRT` 将透明/玻璃网格按实例掩码 `0x02` 加入 TLAS 并记录局部薄轴与折射率（IOR = 1.5）；反射射线按掩码 `0x03` 追踪，进入/离开玻璃面时执行 Snell 折射定律并衰减透射色。
  - **独立反射**：关闭 `lumen_gi_enabled` 仅开启 `lumen_reflection_enabled` 时跳过漫反射 GI 通道，仅刷新表面卡片辐射度并执行硬件反射，兼容烘焙/环境漫反射光照，不分配 `lumen_gi/diffuse_indirect`。
- **粗糙度自适应时空降噪与合成 (`MODE_REFLECTION_RESOLVE`)**：镜面（`roughness < 0.04`）零模糊、无拖影保留锐利反射；粗糙金属应用双边边缘保持空域滤波与运动向量时域累积；输出材质响应前 `lumen_reflections/specular_indirect` 及着色模式诊断图 `lumen_reflections/shading_mode`，并通过解析环境 BRDF（`lumen_env_brdf_approx`）合成至 HDR 场景色。
- **Surface Cache 脏槽优先刷新**：`LumenSurfaceCache` 优先重捕获 `revision == 0` 的移动/新增离屏实例，消除离屏反射目标移动时的帧延迟。

## 本机实测（2026-11-23 · AMD Radeon RX 7900 XTX）

验证命令：

```powershell
python -B misc/lumen_reference/Phase4/run_phase4.py --engine bin/godot.windows.template_debug.x86_64.exe --output F:/LumenReferenceBuild/Evidence/Phase4/run3
```

全部 **6/6** 项硬件反射检查与 **16/16** 项缓存压力回归全部通过，零错误。

| 检查项 | 实测结果 |
| --- | --- |
| 离屏色板反射与移动跟踪 (`reflection_steps`) | 帧 0 右侧琥珀色峰值 `5.107` vs 左侧 `0.130`；帧 1 色板移至左侧后，左侧跃升 7.3 倍至 `0.948`，右侧回落至 `1.174`。 |
| 粗糙度阶梯 (`ball_0` 0.015 → `ball_3` 0.78) | 四球空间梯度从镜面 `0.0188` 经缎面/拉丝平滑过渡至哑光金属 `0.0138`。 |
| Surface Cache vs 命中点着色模式 | 模式 0 诊断 `R = 0.501`；模式 1 诊断 `G = 0.501`；两模式反射平均绝对差 `0.0209`。 |
| 双镜多次递归反弹 (`1` vs `3` 次) | 1 次反弹均值 `0.00147`，3 次反弹跃升至 `2.0879`（1,420 倍），多反弹诊断通道 `B = 0.507`。 |
| 两片倾斜玻璃射线折射 (`0` vs `4` 次) | 有玻璃时 `0 → 4` 次平均绝对变化 `1.5793`（均值 `[2.008, 0.273, 0.023]`）；移除玻璃对照组差值严格为 **`0.0`**。 |
| 关闭动态 GI 的独立反射 | 未分配 `diffuse_indirect`；后镜离屏琥珀色反射峰值 `5.212`，地面环境漫反射 `0.347` 正常保留。 |
