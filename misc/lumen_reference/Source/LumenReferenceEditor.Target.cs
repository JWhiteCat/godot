using UnrealBuildTool;

public class LumenReferenceEditorTarget : TargetRules
{
	public LumenReferenceEditorTarget(TargetInfo target) : base(target)
	{
		Type = TargetType.Editor;
		OptedInModulePlatforms = new[] { UnrealTargetPlatform.Win64 };
		DefaultBuildSettings = BuildSettingsVersion.V7;
		IncludeOrderVersion = EngineIncludeOrderVersion.Unreal5_8;
		bBuildAllModules = false;
		bAllowEnginePluginsEnabledByDefault = false;
		ExtraModuleNames.Add("LumenReference");
	}
}
