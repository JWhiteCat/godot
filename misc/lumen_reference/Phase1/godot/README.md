# Godot Windows Vulkan 基线

用提交 `c230cbeb6c3f4032055c7520db1747103157ebe1` 的原生 Forward+ 构建运行参考项目。在该提交的源码目录中，用配置好的 Windows x64 C++ 工具链执行以下命令。

```powershell
python -m SCons platform=windows target=template_debug disable_path_overrides=no arch=x86_64 vulkan=yes d3d12=no opengl3=no accesskit=no modules_enabled_by_default=no module_gdscript_enabled=yes module_glslang_enabled=yes module_tinyexr_enabled=yes module_text_server_fb_enabled=yes -j14
```

在本目录中用安装了 NumPy 的 Python 3.11 或更高版本启动采集。每次完整采集包含六组场景、每组两次独立重复、六个采样帧和六个通道。工具逐次核验引擎提交、显卡、渲染器、预热及帧清单。传入相同配置和证据目录可续跑已完整写出的场景重复。

```powershell
python -B run.py --engine D:/LumenReferenceBuild/Godot-c230cbeb6c/bin/godot.windows.template_debug.x86_64.exe --output F:/LumenReferenceBuild/Evidence/Phase1/godot/baseline
```

场景脚本直接读取上一级的 `suite.json`。位置单位为米，点光源单位为流明，方向光单位为勒克斯。相机使用竖直视场角、固定分辨率和固定步长。第 0 帧之前渲染所有预热帧，状态变化在绘制对应帧之前应用。随机种子固定 GDScript 随机状态，GPU 内部采样和驱动调度的波动通过两个重复观察。

本机直接用调试模板运行源码项目。启动日志中的 dummy physics 提示对应这个模板的构建选项，物体全部由逐帧脚本驱动。首次运行未导入的源码项目时，模板还会记录 `Could not load global script cache`，随后使用空的全局脚本类表。本项目通过路径预加载脚本，两个脚本均未声明全局类。

每次重复启动三个独立进程。完整运行启用 SDFGI 和 SSR，保存透明阶段结束时的线性场景色。两个直接光对照关闭 GI、SSR、环境光、体积雾，分别按轨迹开启光源和将其强度设为零。两次运行保留自发光及同一材质。相减得到可见不透明表面由测试光源产生的漫反射和镜面直射贡献。点光源半径 30 米，背景黑色，相机使用引擎默认的固定曝光归一化。

| `index.jsonl` 通道 | 浮点值的来源和含义 |
| --- | --- |
| `direct` | 不透明阶段结束时，开灯与零强度各自的颜色及独立镜面附件之和的差。线性 RGB，保留半精度中间结果引入的误差。 |
| `diffuse_indirect` | 原生 SDFGI 的 `rbgi/ambient`，RGB 乘覆盖率，位于材质 BRDF 之前。 |
| `reflection` | 原生 SDFGI 的 `rbgi/reflection`，RGB 乘覆盖率，显示探针镜面光照。屏幕空间反射及透明层的最终效果见 `final`。 |
| `depth` | 可见不透明表面的相机轴向深度，由反向 Z 及近远裁剪面还原为米。背景为零。 |
| `normal` | Forward+ 法线纹理的着色法线，解码后由相机基向量变换为 Godot 世界坐标单位向量。背景为零。 |
| `final` | 完整运行的 `POST_TRANSPARENT` 线性 HDR 颜色附件，未经过色调映射或显示器色彩变换。 |

图像均为以左上为原点的 float32 NPY。每个场景重复的子目录还包含三次运行记录和未经通道转换的 GPU 读回数据。跨引擎逐像素比较应先核实相机与遮挡边界、材质、曝光和对应渲染阶段。SDFGI 初始体素化以及静态几何移动后的缓存响应属于观测对象。Godot 玻璃和水面使用透明材质，Groom、蒙皮和远场主体在共用几何测试中为代理模型，不能据此验证 UE 的专用渲染路径。

使用 `python -B check_projection.py <index.jsonl>` 可逐帧核验深度与相机轨迹。脚本从相机、视场角和变换独立求取光线与不透明盒体的交点，排除解析射线命中球体的像素和透明物体，对每个重复输出相机轴向深度绝对误差的中位数和 P95（米）。

2026-11-22 本机完成全部 36 次进程回放。AMD Radeon RX 7900 XTX 使用 Vulkan 1.4.349，实际运行版本为 `4.7.3.rc.custom_build.c230cbeb6`。432 张浮点图像共 382,261,248 字节，逐文件 SHA-256 校验通过。按每帧分别计算几何误差，五组室内或近景用例的最大 P95 为 0.159 毫米，地形远场用例为 4.26 厘米。运行和构建汇总位于 `F:\LumenReferenceBuild\Evidence\Phase1\godot\result.json`。

## 自发光移动与删除专项

用 `emitter.py --engine <exe> --output <新目录>` 重放 `emissive_room`。太阳强度置零，信号组在第 1 帧移动发光面、第 32 帧隐藏它。对照组从预热开始就没有发光面。两组各启动两个独立进程，采集至第 256 帧。左右测量区只包含三个几何状态下始终可见的白墙像素，各帧用实际 GPU 深度复核。

本机两个对照组重复的测量区均为黑色。取信号组减对照组的原生漫反射间接光，第 31 帧左、右区域的平均红通道分别为 0.47134、0.25562。第 256 帧分别为 0.47236、0.25642。移除后 224 帧（7.47 秒），两处仍超过各自删除前峰值 5% 的残留判据。几何体使用 `GI_MODE_STATIC`，这一结果记录了固定相机下此 SDFGI 配置的更新行为。完整 RGB 时间序列、两次重复及阈值保存在 `F:\LumenReferenceBuild\Evidence\Phase1\diagnostics-emitter\godot\result.json`。
