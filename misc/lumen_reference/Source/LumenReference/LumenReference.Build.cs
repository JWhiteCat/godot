using UnrealBuildTool;

public class LumenReference : ModuleRules
{
	public LumenReference(ReadOnlyTargetRules target) : base(target)
	{
		PrivateDependencyModuleNames.Add("Core");
	}
}
