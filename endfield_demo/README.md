# Godot 4.7 《明日方舟：终末地》HGRP 渲染与大世界复刻工程 (`endfield_demo`)

本工程基于 `EndField` 分支（派生自 `Lumen` 分支），完整复刻《明日方舟：终末地》基于 Hybrid Deferred + Forward+ 的 **HGRP 角色渲染管线** 以及 **大世界特色模块（地形湿润积水、单层反射水体与雨滴涟漪、交互式植被、塔卫二大气、动态雨淋与屏幕雨滴、UberPost 色度保护后处理）**，并与 Godot 4.7 Lumen 动态 GI / 反射无缝融合。

## 1. 提取本地 `.rdc` 资产（可选，仅存本地且已被 `.gitignore` 隔离）

若本机拥有 `F:\BaiduNetdiskDownload\终末地 帧\Endfield_TBeta_OS_2025.02.14_17.38.16_frame2697.rdc` 与本地 RenderDoc Python 环境，运行：

```powershell
& "C:\Users\wanj\AppData\Local\Programs\Python\Python310\python.exe" tools/endfield/extract_rdc_assets.py
```

资产将输出至 `endfield_demo/rdc_extracted/frame2697/`（不会进入 Git）。若未提取，Demo 会自动启用内置程序化二次元角色回退模型。

## 2. 启动演示

```powershell
.\bin\godot.windows.editor.x86_64.endfield.exe --path .\endfield_demo
```

或在编辑器中打开检查 `WorldEnvironment` → **EndField** 分组与 3D 视口 **Display Advanced → EndField \*** 全部 6 项调试视图：

```powershell
.\bin\godot.windows.editor.x86_64.endfield.exe --editor --path .\endfield_demo
```

## 3. 交互快捷键

| 按键 | 功能 |
| --- | --- |
| `F1` / `F2` / `F3` | 切换场景：**棚拍展示 (`frame2697`)** / **大世界四人小队与天气 (`frame16851`)** / **材质扩展实验室** |
| `1`–`6` | 切换 6 项 EndField 调试视图（GBuffer 法线 / SS Shadow R:场景 G:角色64-tap / 胶囊体 AO / Stencil 位域 / 4切片角色阴影数组 / 角色 GI） |
| `7`–`9` | 切换 Lumen 调试视图（Diffuse Indirect / Reflections / Distance Field） |
| `0` | 恢复正常最终画面 |
| `G` | 切换角色 GI 模式：**Studio Matcap GI ↔ Scene Lumen GI (HSV 防脏色)** |
| `R` | 开关 **大雨 + 涉水湿润 + 地形积水 + 水面涟漪 + 屏幕雨滴折射** |
| `T` | 切换 Tonemapper：**EndField Filmic (高光色度保护) ↔ ACES** |
| `O` / `B` | 开关 **受光屏幕等宽描边** / **Step 4 半透刘海透眉眼** |
| `C` / `L` | 切换机位预设（全身/面部特写/小队俯瞰/水面低角） / 开关主光旋转 |
| `右键拖动 + WASD + QE` | 自由飞行相机 |
