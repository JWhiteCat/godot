# Groom 插件静态审计

参考目标是 `LumenReferenceEditor Win64 Development`，引擎为 UE 5.8.4，提交 `f97cae4acf019789ed431e0ac28d47e15422784c`。项目只显式开启 HairStrands。沿当前引擎描述符中的已启用引用递归展开后，共得到 **38 个插件，含 HairStrands 自身**。其中 5 个是直接依赖，其余 32 个是间接依赖。38 个节点均有一条全程必需的引用路径，本快照中没有标为 `Optional: true` 的引用。结果描述的是为测试真实 Groom 而引入的编辑器依赖；Lumen 的 GI 和反射代码在 Renderer 模块内。

## 依赖来源

[groom-win64-editor.json](groom-win64-editor.json) 包含每个节点的引擎相对路径和完整出边，可沿 `descriptors.<名称>.references` 复核。直接依赖来自 `Engine/Plugins/Runtime/HairStrands/HairStrands.uplugin`。

| Groom 的直接依赖 | 引入编辑器或运行时插件的示例 |
| --- | --- |
| Niagara | 声明依赖 PythonScriptPlugin，其编辑器路径再引入 ContentBrowserFileDataSource。 |
| GeometryCache | 声明依赖 Niagara，与上一路径重合。 |
| DeformerGraph | 引入 ComputeFramework 和 ControlRig。ControlRig 再引入 RigVM、LevelSequenceEditor、PropertyAccessEditor、SequencerScripting、TweeningUtils。 |
| Dataflow | 在 Editor 目标下引入 ModelingToolsEditorMode、SkeletalMeshModelingTools 等。ChaosCaching 经 Takes 和 NamingTokens 引入 EngineAssetDefinitions。 |
| ComputeFramework | 当前描述符没有插件出边。 |

这些引用必须随 Groom 编辑器测试保留，即使场景不主动使用 Python、建模工具或控制绑定。Water 和 PCG 均未出现在这份闭包中。涉及外部文件导入时应独立检查导入器。例如通用导入配置指向 Interchange 管线资源（`Engine/Config/BaseEngine.ini:3786`），运行已经构造好的测试场景与从外部格式导入资产有不同的依赖。

## 编辑器目标与构建验证

项目在 `Source/LumenReferenceEditor.Target.cs` 关闭引擎默认插件及 `bBuildAllModules`，并在 `LumenReference.uproject` 中设置 `DisableEnginePluginsByDefault`。通用 `UnrealEditor.Target.cs` 启用了 `bBuildAllModules`，使用它构建会改变审计范围。标准引擎编辑器模块与插件是两种不同的依赖；例如 `EditorEngine.cpp:3355` 会加载 ContentBrowser 引擎模块，由此不能推出必须启用所有 Content Browser 数据源插件。

UBT 还会处理命令行、目标规则中的 EnablePlugins / OptionalPlugins / BuildPlugins、平台扩展、程序化的依赖过滤以及模块的 Build.cs。实际产生的额外构建或加载项，应沿 UBT 日志的引用链确认。源码入口为 `Engine/Source/Programs/UnrealBuildTool/Configuration/UEBuildTarget.cs` 的 SetupPlugins、AddPlugin 和构建收据写入逻辑。平台、目标与配置过滤可在同目录 `Descriptors/PluginReferenceDescriptor.cs` 查阅。UE 的 Editor 默认启用 `bIncludePluginsForTargetPlatforms`，因此不能仅因为描述符含 SupportedTargetPlatforms 就直接剔除其插件。

在本目录运行。第一次命令复算静态 JSON；第二次命令须等项目编辑器构建产出 `.target` 收据后使用，路径按实际产物替换。

```powershell
python audit_groom.py D:/files/GitHub/UnrealEngine --output groom-win64-editor.json
python audit_groom.py D:/files/GitHub/UnrealEngine --receipt ../Binaries/Win64/LumenReferenceEditor.target --output groom-receipt-comparison.json
```

以收据 `BuildPlugins` 核对 38 项并列出额外项。收据的 `Plugins` 字段只记录 TargetRules 显式启用和禁用的覆盖项。`report_build.py` 对照构建收据和编辑器启动日志中的实际挂载列表。真实发丝数据的渲染质量由后续 Groom 场景验收。

本机 Win64 的 Clang 构建图中，参考编辑器涉及 681 个模块、39 个提供模块的插件。38 个来自上述闭包，另一个是编辑器状态栏引用的 `UnsavedAssetTracker`。ShaderCompileWorker 涉及 163 个模块，全部来自插件以外的路径。通用 UnrealEditor 图中对应 2,469 个模块、845 个提供模块的插件。

### 编译前核对插件归属

`Invoke-ReferenceBuild.ps1 -Mode Audit` 默认从 `D:\files\GitHub\UnrealEngine` 导出三个 UBT 目标，在 `F:\LumenReferenceBuild\Evidence` 下的本次 Audit 目录写入 `plugin-module-owners.json`。如需重算，将 `$runDirectory` 指向该次 Audit 目录，把导出时使用的 UE 工作树传给脚本。

```powershell
python -B audit_module_owners.py --engine-root D:/files/GitHub/UnrealEngine --inventory-dir $runDirectory --output "$runDirectory/plugin-module-owners.json"
```

首次 Clang 审计 `Audit-20261121T131909772Z-242768` 使用的是 `F:\LumenReferenceBuild\UE5.8.4`。原始 UBT 导出中的规则文件为绝对路径，重算这次历史审计时应传入 `--engine-root F:/LumenReferenceBuild/UE5.8.4` 和此次历史 Audit 目录。

在 `targets.LumenReferenceEditor` 中查看 `extra_plugin_descriptors`。每个插件的模块条目保留 UBT 的 Build.cs 路径及关联二进制。额外插件的 `incoming_module_edges` 记录引用方、被引用模块与依赖类型；实际启用原因仍需结合 UBT 日志判断。无法从现存规则文件确认归属的模块列入 `unresolved_module_ownership`。必需 Groom 插件没有出现在导出的模块中时，先核查其是否提供代码模块，再与构建收据对照。worker 和通用编辑器可各自展开，同名插件按描述符路径区分。
