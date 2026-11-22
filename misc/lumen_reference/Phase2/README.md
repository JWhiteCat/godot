# 阶段 2 · Vulkan 渲染验收

从本目录用 Python 3.11+、NumPy 和 Pillow 运行以下命令。测试使用 RX 7900 XTX 上的 Vulkan Forward+ 和同一个 320 × 180 主视图。每次启动在证据目录中复制项目，使“项目没有该设置”“显式关闭”“开启”分别从进程初始化开始生效。夹具使用 Dummy 物理和音频驱动，启动器为无全局脚本类的项目生成空脚本类缓存。旧版可执行文件由阶段 1 的固定提交构建。

```powershell
$evidence = 'F:/LumenReferenceBuild/Evidence/Phase2'
$old = 'D:/LumenReferenceBuild/Godot-c230cbeb6c/bin/godot.windows.template_debug.x86_64.exe'
$engine = 'D:/LumenReferenceBuild/Phase2/final8.exe'
python -B run.py --engine $old --output "$evidence/reference" --mode default
python -B run.py --engine $engine --output "$evidence/default" --mode default
python -B run.py --engine $engine --output "$evidence/off" --mode off
python -B run.py --engine $engine --output "$evidence/on" --mode on
python -B check.py --legacy "$evidence/reference" --default "$evidence/default" --off "$evidence/off" --on "$evidence/on" --report "$evidence/comparison.json"
python -B legacy_project.py --engine $engine --baseline 'F:/LumenReferenceBuild/Evidence/Phase1/godot/baseline' --output "$evidence/phase1-replay"
```

场景使用不透明网格、自发光网格、透明叠层、自定义 `light()` 材质，以及读取屏幕颜色的折射水面和使用透明度裁切的各向异性毛发材质。两个自定义着色网格分别位于标准网格前后，以检验回退绘制与延迟绘制共享深度时的遮挡。平行光、点光和只投影的遮挡体分别开关。光照全关后自发光仍可见。一块有独特颜色的盒子始终在视锥外，依次平移、修改材质、删除并重新实例化。旧版、默认和显式关闭各采集 11 个状态。开启时共采集 14 个状态，增加反向运动时的原生速度，以及光照接收层错开、重新匹配后的两次直接光测量。

| 检查 | 取值方法 |
| --- | --- |
| 默认与关闭 | 对照原版 11 个状态的完整线性 HDR 颜色和设备深度，逐位比较，并检查可选纹理是否分配。 |
| G-buffer 与光照 | 在不透明物体中心读取 5 × 5 像素窗，核对线性材质参数、深度、法线、实例标记、接收层和光源相加。使用速度将运动表面重投影到上一帧，通过实例与深度检验历史覆盖，并读取合成器请求的原生速度。 |
| 材质兼容 | 读取自定义着色、透明叠层和阴影区域，比较旧版画面。关闭光源、隐藏玻璃等状态用于区分实际绘制贡献。 |
| 离屏缓存 | 依据 GPU 上的世界包围盒、所有者、方向及版本定位六张卡片。核对被覆盖的图集像素、材质传播、离屏光照以及删除后的失效。 |
| 调试视图 | 实际切换 Viewport 调试选项并保存 PNG，用空间 RGB 相关系数验证输出是否显示对应的 GPU 缓冲。 |
| 既有项目 | 原样重放阶段 1 的六个 Vulkan 场景，比较主视图的 72 个最终颜色及不透明缓冲文件，并记录原版两轮重复差异。 |

原始 `.raw` 是按从上到下的行顺序保存的四通道 32 位读回值。实例、实例属性和所有者通道为无符号整数，其余为浮点数。每次运行的 `run.json` 包含每张图的尺寸、RenderingDevice 格式、实际 GPU、驱动和引擎版本。合并结果保存在 `comparison.json`，同时校验默认、关闭和开启使用的引擎 SHA-256 一致，并保留各项测量值。

六场景重放直接使用阶段 1 的原始项目文件与场景参数。几何缓冲逐位比较。含时间采样的 SDFGI 与 SSR 另计算平均绝对误差和绝对误差的 99.9 百分位。两项容差分别取阶段 1 两轮原版差异的两倍，或参考缓冲绝对值 95 百分位的 0.05% 和 0.5%，取较大者。每个缓冲的最大差异也列入报告。

如需复核单个时间采样场景，可给 `legacy_project.py` 加上 `--scene foliage_skin_groom`，对新旧可执行文件逐轮使用不同的输出目录。该场景第 32 帧将轮廓点光源强度从 1000 降到 250。

### 离屏实例与图集容量压力测试

从本目录运行独立场景。脚本把测试项目复制到输出目录，启用新设置，并记录引擎 SHA-256、启动参数、控制台日志和十六项 GPU 读回检查。退出码 0 表示全部通过。此测试使用 160 × 90 主视图，不要求预装 NumPy。

```powershell
python -B cache_stress.py $engine "$evidence/cache-stress"
```

场景放置 72 个实例，其中材质、骨骼和形态键探针都在初始视锥外。改变实例级着色器参数后，正 Z 卡片的中心像素从红色变为绿色。固定相同的世界包围盒，分别沿 Z 轴平移骨骼 0.24 和形态键 0.35，比较卡片上的深度差。这能检验离屏变形是否真的进入了光栅捕获。随后切换光源接收层和相机可见层，并把相机移到队列另一端再返回。由 GPU 所有者表验证六面齐全、旧页淘汰和重新入驻。每次运行的各状态实测值保存在 `result.json`。

最后让相机正视一个标准材质立方体。在关灯、聚光灯照射、聚光灯背向、矩形面光源照射、面光源衰减指数从 1 增至 3 及面光源背向六个状态下，同步读回主视图中央和正 Z 卡片中央的红通道直接光。对比各自的关灯值验证光源范围、衰减和朝向。主视图包含镜面项，卡片记录漫反射，两者独立判定。

当前每个参与的视口最多保留距离相机最近的 64 个可捕获 MeshInstance。每个实例有 6 张世界轴向卡片，各占一个 32 × 32 图块，图集尺寸为 768 × 512。每帧最多重新捕获 2 个实例，即 12 张卡片。蒙皮、形态键、使用 TIME、全局着色器参数或视口纹理的材质按轮次刷新。仅在原纹理 RID 上改写像素时，最早在距上次捕获 120 帧后进入刷新预算。

常驻材质图集每像素占 24 字节，直接漫反射与带覆盖的调试底色每像素合计 12 字节，按格式计算为每个已初始化视口 13.5 MiB。另有 18 KiB 的所有者与包围盒表、单张卡片的临时附件、光源缓冲和驱动分配开销。卡片直接漫反射支持平行光、点光、聚光和四点采样的矩形面光源，遵循光源接收层，当前阶段尚未加入卡片阴影可见性或投影纹理。
