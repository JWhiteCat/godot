# UE 参考缓冲采集

从 `misc/lumen_reference` 在 PowerShell 中执行。使用阶段 0 构建的 UE
5.8.4 编辑器，保存的本机地图和材质位于 `Content/Phase1Generated`。两端的几何、
材质输入、光源和动作取自同一份 [suite.json](../suite.json)。

```powershell
$editor = 'D:\files\GitHub\UnrealEngine\Engine\Binaries\Win64\UnrealEditor.exe'
${env:UE-ZenDataPath} = 'D:\LumenReferenceBuild\ZenData'
$run = 'F:\LumenReferenceBuild\Evidence\Phase1\ue\my-run'
New-Item -Path $run -ItemType Directory -Force | Out-Null
$env:PHASE1_AUTHOR_RESULT = "$run\maps.json"
$author = (Resolve-Path .\Phase1\ue\author_maps.py).Path
$project = (Resolve-Path .\LumenReference.uproject).Path
Start-Process $editor -WindowStyle Hidden -Wait -ArgumentList @($project, '-d3d12', '-sm6', '-RenderOffscreen', '-unattended', '-nosound', '-ForceEnablePython', '-culture=en', "-ExecutePythonScript=$author", "-abslog=$run\author.log")
$result = Get-Content $env:PHASE1_AUTHOR_RESULT -Raw | ConvertFrom-Json
if (!$result.passed) { throw $result.error }
python -B .\Phase1\ue\capture.py --output $run
```

每个场景、追踪后端和重复编号使用独立游戏进程。可用 `--scene red_wall_door --backend hw --repeat 1` 限定采集范围。再次指定同一输出目录会校验已完成的序列并续跑。修改套件、渲染脚本或 UE 版本后使用新的输出目录。

**相机与采样。** 米制坐标 `(x,y,z)` 映射为 UE 厘米坐标 `(-100z,100x,100y)`。相机使用竖直 60° 视场，在 384 × 216 画面上对应水平 91.493°。每秒渲染 30 帧，固定近裁面 0.1 m，关闭动态分辨率、抗锯齿、自动曝光、景深、运动模糊、镜头光晕和泛光，设置 PreExposure 为 1。点光源使用流明，方向光使用勒克斯。UE 的 `-FixedSeed` 将内部 CPU 随机数种子置零。GPU 时间序列记录在 `frames.jsonl` 的 `frame_scope` 中。

**采集时刻。** 完成异步资产编译并切换到场景相机后预热 64 帧。逐帧应用关键帧并渲染所有中间状态，在逻辑帧 0、1、4、12、32、64 读取主视图。前两帧放在同一个两帧 DumpGPU 中，各自的资源版本和帧标识独立。每次运行的 `replay.json` 记录了实际相机、动作、请求导出的引擎帧和逻辑帧。根目录的 `frames.jsonl` 将每张图对应到 RDG 帧与原始目录。

**原始缓冲。** `Base/Passes.json` 记录渲染事件、父作用域、输入和输出资源 ID。对应的 `Base/ResourceDescs.json` 包含尺寸和像素格式，`Resources/*.bin` 保存按 pass 版本区分的未转换数据。`DiffuseIndirectComposite` 的输入含 Lumen 的不透明漫反射及镜面反射、深度和 G-buffer；`BasePassParallel` 与 `RenderLight` 提供直接光合成的参考；`Tonemap` 的输入为色调映射前的 HDR。导出的场景颜色可能包含自发光、天空、半透明或雾，解码时须根据通道选择对应的 pass。每个 dump 的 `Base/ConsoleVariables.csv`、`Infos.json`、`Status.txt` 记录生效设置、当次设备以及导出状态。

基础地图采用几何相同的控制物体。Groom、蒙皮以及远场代理的特殊用例由独立诊断地图验证，基础地图中的材质球和远处可见结构仅作为对齐参照。

## 自发光体移除后的衰减

在同一个 `emissive_room` 上将太阳照度设为零，使用黑色天空。实验组先预热 64 帧，第 1 帧移动发光板，第 32 帧将其从渲染场景中隐藏。配对控制组从预热前就隐藏发光板，两组均以新进程初始化历史。两种追踪后端分别独立重复两次。

```powershell
$emitter = "$run\emitter-control"
foreach ($state in 'signal','absent') {
    python -B .\Phase1\ue\capture.py --output "$emitter\$state" --emitter $state
    if ($LASTEXITCODE) { throw "Capture failed for $state" }
}
python -B .\Phase1\ue\check_emitter.py $emitter
```

脚本读取 14 个选定帧的 GPU 漫反射间接光缓冲，采样到第 256 帧。取归一化矩形 `[0.37,0.38,0.64,0.68)`，仅保留初始、移动、移除三种状态下首个交点都落在白色接收墙的像素，并逐帧用 GPU 深度交叉验证。比较实验与控制组的区域平均亮度。持续回到零附近要求两次重复采集从该采样点到最后一个采样点都在阈值内。阈值取移除前峰值的 5%、无源对照两次重复的最大差值和数值下限 1e-6 三者中的最大值。相邻采样点给出时间区间。此测试测量源从渲染场景消失后的照明衰减；游戏对象本身仍存在。

本机的 112 次采样覆盖硬件和软件模式以及两次独立重复。控制组 56 次采样的墙面区域均为零。移动发光板后，硬件路径左侧区域从 0.5712 降至 0.2145，右侧区域从 0.2072 增至 0.4877（帧 0 与 31，第一次重复）。两种后端整块墙面均在移除后第 32 至 64 帧之间降至阈值以内，到最后采样时残留亮度均为零。全部 3,752 个接收面像素和逐次数据见 `F:\LumenReferenceBuild\Evidence\Phase1\diagnostics-emitter\summary.json`。

## 烘焙体积光照与独立反射

同版本 UE 自带的 `NetworkPredictionExtras/Maps/ReallyEmpty` 包含静态地板和烘焙数据。脚本在游戏进程中挂载该内容目录、载入原地图，并关闭动态 GI。三个状态共用相机、地板和显卡。第一个状态同时启用烘焙体积光照与硬件命中点着色。第二个状态关闭烘焙体积光照。第三个状态恢复烘焙光照并关闭反射。启动该诊断前执行上面的地图生成步骤，以下命令沿用同一 PowerShell 会话中的 `$editor`、`$project` 和 `$run`。

```powershell
$env:PHASE1_BAKED_OUT = "$run\baked-pair"
New-Item -ItemType Directory -Path $env:PHASE1_BAKED_OUT -Force | Out-Null
$probe = (Resolve-Path .\Phase1\ue\baked_probe.py).Path
$arguments = @($project, '/Game/Phase1Generated/reflection_steps', '-game', '-d3d12', '-sm6', '-ForceEnablePython',
    '-RenderOffscreen', '-windowed', '-ResX=384', '-ResY=216', '-nosplash', '-unattended',
    '-nosound', '-culture=en', '-benchmark', '-fps=30', '-benchmarkseconds=25',
    "-abslog=$env:PHASE1_BAKED_OUT\editor.log", ('-ExecCmds="py ' + $probe + '"'))
Start-Process $editor -WindowStyle Hidden -ArgumentList $arguments -Wait
python -B .\Phase1\ue\check_baked.py $env:PHASE1_BAKED_OUT
```

本机采集在地板像素区域 `[140,100,244,168)` 测得，关闭烘焙体积光照使 BasePass 线性 RGB 平均绝对差达到 0.027327；恢复后与初始状态逐像素一致。单独关闭反射后，命中点着色调度消失，色调映射前 RGB 平均绝对差为 0.00040345。三种状态的该区域深度逐像素一致。此用例验证烘焙体积光照与独立反射的组合，表面纹理光照贴图的采样需要独立测量。原始证据见 `F:\LumenReferenceBuild\Evidence\Phase1\diagnostics-baked-paired\summary.json`。
