using UnrealBuildTool;

public class LumenReferenceTarget : TargetRules
{
	public LumenReferenceTarget(TargetInfo target) : base(target)
	{
		Type = TargetType.Game;
		DefaultBuildSettings = BuildSettingsVersion.V7;
		IncludeOrderVersion = EngineIncludeOrderVersion.Unreal5_8;
		bBuildAllModules = false;
		bAllowEnginePluginsEnabledByDefault = false;
		ExtraModuleNames.Add("LumenReference");
	}
}
