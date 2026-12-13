# Godot 4.7 Lumen 示例项目 (`lumen_demo`)

本示例项目展示 Godot 4.7 Windows Vulkan Forward+ 完整 Lumen 管线（硬件光追 / 纯软件距离场、动态漫反射 GI、离屏与多跳镜面反射、透明玻璃折射与前层/水面反射、清漆与各向异性材质、体积雾透明体积 GI、全部 9 项调试视图）。

## 快速启动

以下命令默认在仓库根目录（`godot/`）下执行：

### 1. 在专用 Lumen 编辑器中打开（推荐）

```powershell
.\bin\godot.windows.editor.x86_64.lumen.exe --editor --path .\lumen_demo
```

打开后：
- 在 3D 视口中即可直接实时看到红/蓝墙溢色、镜面多跳反射与移动自发光体的动态 GI。
- 点击场景树中的 `WorldEnvironment`，在右侧 **Inspector → Environment → Lumen** 分组中可实时调整全部参数。
- 点击 3D 视口左上角 **Perspective → Display Advanced**，可直接切换全部 **9 项 Lumen 调试视图**（Albedo / Direct Light / Surface Cache / Diffuse Indirect / Reflections / Short-Range AO / Radiance Cache / Hit Source / Distance Field）。
- 按 **F5** 运行交互场景。

### 2. 直接运行交互演示

```powershell
.\bin\godot.windows.editor.x86_64.lumen.exe --path .\lumen_demo
```

### 交互快捷键

| 按键 | 功能 |
| --- | --- |
| `右键拖动` + `W/A/S/D` + `E/C`（`Shift` 加速） | 自由飞行相机 |
| `G` / `R` / `V` | 开关 Lumen GI / Lumen 反射 / 体积雾（含透明体积 GI） |
| `T` | 循环切换追踪后端：`Auto` → `Hardware RT` → `Software SDF` |
| `Q` | 循环切换质量档：`Low` → `Medium` → `High` → `Epic` |
| `0`–`9` | 切换正常画面与全部 9 项 Lumen 调试视图 |
| `Space` / `L` | 暂停/继续动态发光体与滑门动画 / 开关太阳光旋转 |
| `H` | 隐藏/显示左上角控制台 |

---

## 在你自己的 Godot 项目中启用 Lumen

只需 **两步**：

1. **开启项目级延迟 Lumen 路径（需重启编辑器生效）**
   在 **Project → Project Settings → Rendering → Renderer → Lumen** 中勾选 `Deferred Enabled`（或在 `project.godot` 的 `[rendering]` 下加入）：
   ```ini
   renderer/rendering_method="forward_plus"
   rendering_device/driver.windows="vulkan"
   renderer/lumen/deferred_enabled=true
   ```
2. **在 `WorldEnvironment` 的 `Environment` 资源中开启 Lumen**
   在 Inspector 展开 **Lumen** 分组：
   - 勾选 `Lumen Gi Enabled`（动态漫反射 GI）与 `Lumen Reflection Enabled`（反射）。
   - `Lumen Tracing Mode` 保持 `Auto`（支持 `VK_KHR_ray_query` 的 GPU 自动用硬件光追，否则自动走纯软件距离场），也可手动强制 `Hardware` 或 `Software`。
   - **大世界可选视觉层约定**：地形高度场（软件追踪）置于 **Layer 18**，发丝体素遮挡置于 **Layer 19**，隐藏远场几何代理置于 **Layer 20**。
