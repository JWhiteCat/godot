# 阶段 1 · 双引擎基准

本目录记录同一输入在固定 UE 提交上的重复波动，以及 Godot 原版在这些画面和材质上的差异。Godot 后续新增的渲染路径也可以重放同一输入。[实测结果](RESULTS.md) · [功能矩阵](MATRIX.md)

## 回放约定

[场景清单](suite.json)给出六组场景的线性材质颜色、几何尺寸、光源、相机、状态变化和候选比较区域。世界单位为米，采用 Godot 右手坐标系，Y 向上。UE 对应坐标为 `100 × (−z, x, y)` 厘米。点光源强度取流明，方向光取勒克斯。相机使用 60° 垂直视场，两个引擎均以 384 × 216 原生分辨率渲染。方案中的 1080p 性能验收属于阶段 7。

每次独立回放以 30 Hz 推进，先预热 64 帧。第 0 帧记录初始状态。在指定帧绘制前直接应用关键帧，门、光源和相机的位置一直保持到下一次指令。运动采样取第 0、1、4、12、32、64 帧，中间帧也实际渲染。每个场景按相同输入从头运行两次。引擎内部采样序列随原始帧编号和命令行记录。两个引擎各自的采样器可产生不同的随机序列。

UE 回放使用阶段 0 已启用的 PythonScriptPlugin 驱动编辑器和主视图；项目本地地图由脚本生成。Godot 使用单独源码工作树内构建的固定版本和 Vulkan Forward+。[UE 场景生成](ue/author_maps.py) · [UE 回放](ue/replay.py) · [Godot 参考场景](godot/capture.gd)

## 数据与复算

原始 GPU 数据及图像清单位于 `F:\LumenReferenceBuild\Evidence\Phase1`。按场景、后端、重复编号、模拟帧和通道匹配图像。浮点图像保留线性值，显示预览另存。下列命令从本目录运行，使用 Python、NumPy 和 Pillow。读取第三方 EXR 清单时还需 OpenEXR。将变量指向同一次实验的实际输出目录。

本机此次 `$ueRun`、`$godotRun`、`$analysis` 分别指向证据根目录下的 `ue/run-1814`、`godot/baseline` 和 `analysis`，`$godotBackend` 为 `vulkan_sdfgi`。对照本次基线时，`--rules ./frozen-rules.json` 可直接使用仓库内的快照；重新建立其他版本的基线时，用该版本的 UE 重复帧生成新的规则。色调映射前的最终色和不透明直接光另用同一白墙量化曝光比例。

```powershell
python -B decode_sequence.py "$ueRun/frames.jsonl" "$analysis/ue"
python -B compare.py --reference "$analysis/ue/index.jsonl" --out "$analysis/rules.json"
python -B compare.py --reference "$analysis/ue/index.jsonl" --rules "$analysis/rules.json" --candidate "$godotRun/index.jsonl" --candidate-backend $godotBackend --out "$analysis/comparison.json"
python -B preview.py --reference "$analysis/ue/index.jsonl" --candidate "$godotRun/index.jsonl" --output "$analysis/preview"
python -B photometry.py --reference "$analysis/ue/index.jsonl" --candidate "$godotRun/index.jsonl" --candidate-backend $godotBackend --out "$analysis/photometry.json"
```

UE 解码器依据 pass 和资源版本找到各帧的 mip 0，按 D3D12 原始格式解包。漫反射间接光取 Screen Probe Gather 的正面漫反射输入，反射取不透明 Lumen 反射输入。二者在材质响应前取样，每张都有有效区域掩码，排除引擎写入的无光照样本标记。水面及玻璃的贡献应检查其专用 pass 和最终场景色。深度转换为沿相机前轴的米制深度，法线转回 Godot 世界坐标，背景约定为零。直接光记录 opaque base pass 与延迟光源累加后的场景色差值。最终画面另取色调映射前的线性场景色。每个通道在清单中保留具体语义及来源。

## 区域、波动与误差

以左上角为原点，区域边界取归一化坐标乘图像宽高、四舍五入后切片，右和下端点不含。先比较两次 UE 重放，在同一后端、场景、帧、通道、区域内记录差异。规则文件绑定场景配置和参考清单的 SHA-256。Godot 不参与定阈值。

| 通道 | 统计量 | 最小允许误差 |
| --- | --- | ---: |
| 线性光照与最终颜色 | 有效像素 RGB 绝对差的 P95，除以参考区域绝对 RGB 的 P95，分母下限为 0.001 | 0.05 |
| 深度 | 有效前景的绝对深度差 P95 | 0.02 米 |
| 法线 | 有效世界法线的夹角 P95 | 2° |
| 有效区域 | 两张图像掩码不一致的像素比例 | 0.02 |

逐项容差取表中下限与该项实测重复误差两倍之中的较大值。两次运行的公共有效像素少于 16 个时记录覆盖不足。若连续量误差超过下限的 5 倍，或掩码分歧超过 10%，该区域标记为不稳定。两个样本只提供本机这组重放的波动范围。候选端两个重复分别参与对照；通道提取阶段或量纲不同的项目记为语义不同。相机一致、像素在容差内以及目标 GPU 通路确实被触发，是三项独立的证据。

## 原生地形流送专项

使用同版本 UE 内容中的 `/Engine/Maps/Templates/OpenWorld`。以下示例从本目录运行，在新的证据目录中完成四次独立回放。读回工具、镜面反弹和其余专项的入口分别见 [UE 采集说明](ue/README.md) 和[矩阵中的专项复现步骤](MATRIX.md)。

```powershell
$editor = 'D:\files\GitHub\UnrealEngine\Engine\Binaries\Win64\UnrealEditor.exe'
${env:UE-ZenDataPath} = 'D:\LumenReferenceBuild\ZenData'
$project = (Resolve-Path ../LumenReference.uproject).Path
$script = (Resolve-Path ue/open_world.py).Path
$terrain = Join-Path 'F:\LumenReferenceBuild\Evidence\Phase1' ('terrain-' + (Get-Date -Format yyyyMMdd-HHmmss))
foreach ($run in 'r1','r2') {
    foreach ($flag in 1,0) {
        $dir = New-Item -ItemType Directory -Path "$terrain/$run/probe-$flag" -Force
        $env:PHASE1_LANDSCAPE = $dir.FullName
        $env:PHASE1_HEIGHTFIELD = "$flag"
        $arguments = @(('"'+$project+'"'), '/Engine/Maps/Templates/OpenWorld', '-game', '-d3d12', '-sm6',
            '-ForceEnablePython', '-RenderOffscreen', '-windowed', '-ResX=384', '-ResY=216',
            '-NoSplash', '-unattended', '-nosound', '-culture=en', '-benchmark', '-fps=30',
            '-benchmarkseconds=85', '-UseFixedTimeStep', '-FixedSeed',
            ('-abslog="'+$dir.FullName+'/editor.log"'), ('-ExecCmds="py '+$script+'"'))
        $process = Start-Process $editor -ArgumentList $arguments -WindowStyle Hidden -PassThru -Wait
        if ($process.ExitCode -ne 0) { throw "OpenWorld capture failed in $dir" }
    }
}
python -B landscape_report.py "$terrain/r1" "$terrain/r2" --out "$terrain/comparison.json"
```
