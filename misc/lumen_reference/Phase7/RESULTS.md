# 阶段 7 · 调试可视化、1080p 性能、旧项目回归与最终编辑器交付（RX 7900 XTX 实测记录）

- **日期**：2026-11-23
- **测试设备**：AMD Radeon RX 7900 XTX（Windows Vulkan 1.4.349 Forward+）
- **基线版本**：Godot 4.7.3-rc（基线提交 `c230cbeb6c`，分支 `4.7`）
- **模板测试二进制**：`bin/godot.windows.template_debug.x86_64.exe`（SHA-256: `6FC21251DF1091843ADDB294CE3AEA52A2D3E31BF3FCE5D6B1A444BBF3EA9C07`）
- **最终专用编辑器**：`bin/godot.windows.editor.x86_64.lumen.exe`（`165.93 MiB`，SHA-256: `78D65EEEA2ECFD972B650341E3B046E7168F61956F282A67DDB42D5035F9D440`）
- **原始证据目录**：
  - 调试视图、1080p 性能、显存回收与 600 帧压测：`F:\LumenReferenceBuild\Evidence\Phase7\run3`
  - 阶段 2 与阶段 1 全套旧项目回归：`F:\LumenReferenceBuild\Evidence\Phase7\regression`
  - 最终编辑器冒烟日志：`F:\LumenReferenceBuild\Evidence\Phase7\editor_smoke\editor.log`
- **完整功能结项矩阵**：[FINAL_MATRIX.md](FINAL_MATRIX.md)

---

## 一、9 项 Lumen 调试视图（9 / 9 通过）

在 `RenderingServer`（枚举 29–37）、`Viewport` 与 3D 编辑器 Display Advanced 菜单中完整暴露 9 项调试视图，并新增全屏 3D Global SDF 球体步进可视化着色器 `lumen_sdf_vis.glsl`（在硬件模式下开启距离场视图时自动按需刷新 Global SDF）：

| 调试视图 (`Viewport.DEBUG_DRAW_*`) | 均值亮度 (`mean_luma`) | 非零像素占比 | 状态 |
| --- | ---: | ---: | --- |
| `DEBUG_DRAW_LUMEN_ALBEDO` (29) | 0.4861 | 100.0% | PASS |
| `DEBUG_DRAW_LUMEN_DIRECT_LIGHT` (30) | 0.7510 | 94.2% | PASS |
| `DEBUG_DRAW_LUMEN_SURFACE_CACHE` (31) | 0.1126 | 18.1% | PASS |
| `DEBUG_DRAW_LUMEN_DIFFUSE_INDIRECT` (32) | 1.0000 | 100.0% | PASS |
| `DEBUG_DRAW_LUMEN_REFLECTIONS` (33) | 0.9920 | 99.6% | PASS |
| `DEBUG_DRAW_LUMEN_SHORT_RANGE_AO` (34) | 0.3527 | 89.6% | PASS |
| `DEBUG_DRAW_LUMEN_RADIANCE_CACHE` (35) | 0.3360 | 99.9% | PASS |
| `DEBUG_DRAW_LUMEN_HIT_SOURCE` (36) | 0.7325 | 100.0% | PASS |
| `DEBUG_DRAW_LUMEN_DISTANCE_FIELD` (37) | 0.5454 | 100.0% | PASS |

---

## 二、1080p（1920 × 1080）软 / 硬件质量档 GPU 性能与分阶段耗时

测试场景为多房间综合建筑基准（红/蓝溢色墙、镜面墙、4 档粗糙度金属球、在屏与离屏高能自发光体、平行光与带阴影点光；预热 30 帧，采样 60 帧，启用 `--gpu-profile` 采集硬件时间戳）：

| 配置档位 | GPU P50 (ms) | GPU P95 (ms) | CPU P50 (ms) | 峰值显存 (MiB) | Opaque + Direct (ms) | Surface Cards / AS / SDF (ms) | Lumen GI (ms) | Lumen Reflections (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Legacy OFF**（Lumen 全关） | **0.647** | **0.652** | 0.277 | 288.71 | 0.526 | 0.000 | 0.000 | 0.000 |
| **HW Low** | **2.902** | **3.280** | 0.297 | 624.40 | 0.312 | 0.071 | 1.217 | 1.267 |
| **HW Medium** | **4.193** | **4.655** | 0.302 | 649.38 | 0.314 | 0.073 | 2.433 | 1.292 |
| **HW High** | **4.181** | **4.664** | 0.289 | 649.38 | 0.319 | 0.073 | 2.447 | 1.274 |
| **HW Epic** | **11.631** | **15.874** | 0.292 | 751.72 | 0.336 | 0.076 | 9.386 | 2.092 |
| **SW Low** | **3.257** | **3.666** | 0.299 | 618.65 | 0.308 | 0.020 | 1.545 | 1.390 |
| **SW Medium** | **4.458** | **4.996** | 0.285 | 643.63 | 0.317 | 0.020 | 2.746 | 1.326 |
| **SW High** | **4.376** | **4.777** | 0.287 | 643.63 | 0.312 | 0.020 | 2.656 | 1.320 |
| **SW Epic** | **11.856** | **12.579** | 0.289 | 745.98 | 0.325 | 0.019 | 9.352 | 2.355 |

> 说明：1080p High 档位在 RX 7900 XTX 上硬件光追约 **4.18 ms（~239 FPS）**，纯软件距离场约 **4.38 ms（~228 FPS）**；Epic 档位使用 4px 密集屏幕探针与更高光线预算，硬件/软件均稳定在 ~11.6–11.9 ms（>80 FPS）。

---

## 三、关闭功能显存回收与 600 帧动态压测

1. **1080p 运行时开关显存回收（`vram_reclamation_on_lumen_disable`）**：
   - 在 `RenderForwardClustered` 中，当 `Environment` 关闭 Lumen GI / Reflections / SDF 时主动调用 `rb->clear_context(...)` 释放对应渲染缓冲上下文。
   - 实测显存：开启 **649.38 MiB** → 关闭 **313.04 MiB**（立即回收 **336.34 MiB**）→ 再次开启 **649.38 MiB**（精确对称恢复，零泄漏）。
2. **600 帧动态流送、对象生灭与相机绕飞压测（`soak_600_frames_stability_and_vram`）**：
   - 每 15 帧销毁并重建 3 个动态网格对象（共 120 次对象生灭），同步相机持续绕飞。
   - 期间定位并修复了 `LumenSceneRT` 过期 BLAS 回收问题：在 `RenderingDevice` 新增 `acceleration_structure_is_valid()`，在 `LumenSceneRT` 释放/复用 BLAS 与 TLAS 前校验有效性，避免缓冲依赖自动释放后重复调用 `free_rid`。
   - 实测结果：**零报错、零 Vulkan 校验错误**；显存 `f120=379.21` → `f240=379.21` → `f360=379.21` → `f480=379.21` → `f599=379.19 MiB`（480 稳定帧漂移仅 **0.017 MiB**）；GPU P50 **2.035 ms**、P95 **2.660 ms**。

---

## 四、旧项目与阶段 2 全套回归（124 / 124 通过）

使用最终阶段 7 构建重跑全部历史回归测试：

| 回归套件 | 检查项 | 结果 | 证据目录 |
| --- | ---: | --- | --- |
| 阶段 2 主控制场景（`default` / `off` 对基线 `c230cbeb6c` 逐位一致 + `on` G-buffer 与卡片校验） | 36 / 36 | **PASS**（`failed: []`, `errors: []`） | `Phase7/regression/comparison.json` |
| 阶段 2 离屏表面缓存与 72 实例淘汰 / 蒙皮 / 形态键 / 全光源类型压测 (`cache_stress.py`) | 16 / 16 | **PASS** | `Phase7/regression/cache-stress/result.json` |
| 阶段 1 原有 6 组 Vulkan 场景全量重放 (`legacy_project.py` vs `Phase1/godot/baseline`) | 72 / 72 | **PASS** | `Phase7/regression/phase1-replay` |

---

## 五、最终专用编辑器构建与冒烟验证

- **构建命令**：
  ```powershell
  D:\software\python314\python.exe -m SCons platform=windows arch=x86_64 target=editor extra_suffix=lumen vulkan=yes d3d12=no opengl3=no accesskit=no -j16
  ```
- **产物**：
  - `bin/godot.windows.editor.x86_64.lumen.exe`（`165.93 MiB`，SHA-256：`78D65EEEA2ECFD972B650341E3B046E7168F61956F282A67DDB42D5035F9D440`）
  - `bin/godot.windows.editor.x86_64.lumen.console.exe`
- **冒烟结果**：使用 `--editor --rendering-method forward_plus --rendering-driver vulkan --quit-after 30` 在开启 `deferred_enabled=true` 的项目中正常启动并渲染 30 帧后退出，`EXIT=0`，`editor.log` 零错误。
