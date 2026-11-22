"""Attribute UBT JsonExport modules to plugin descriptors before compiling."""

import argparse
from collections import defaultdict
from functools import lru_cache
import json
from pathlib import Path

from audit_groom import inspect_descriptors


TARGETS = ("LumenReferenceEditor", "ShaderCompileWorker", "UnrealEditor")
EDGE_FIELDS = ("PublicDependencyModules", "PrivateDependencyModules", "DynamicallyLoadedModules",
               "PublicIncludePathModules", "PrivateIncludePathModules")


@lru_cache(maxsize=None)
def nearest_descriptors(directory):
    descriptors = sorted(directory.glob("*.uplugin"))
    if descriptors or directory == directory.parent:
        return descriptors
    return nearest_descriptors(directory.parent)


def inspect_graph(file, target, engine_root, groom):
    with file.open(encoding="utf-8-sig") as stream:
        graph = json.load(stream)
    if (graph["Name"], graph["Platform"], graph["Configuration"]) != (target, "Win64", "Development"):
        raise ValueError(f"unexpected target, platform or configuration in {file}")
    modules = graph["Modules"]
    if not modules or not graph["Binaries"]:
        raise ValueError(f"empty UBT module or binary inventory in {file}")
    binary_files = defaultdict(list)
    for binary in graph["Binaries"]:
        for module in binary["Modules"]:
            binary_files[module].append(binary["File"])

    expected = {str((engine_root / entry["source"]).resolve()): name for name, entry in groom["descriptors"].items()}
    required = set(groom["required_including_root"])
    project = Path(graph["ProjectFile"]).parent if graph.get("ProjectFile") else None
    engine = engine_root / "Engine"
    sources = [engine / "Source", engine / "Shaders", *(engine / "Platforms").glob("*/Source")]
    if project:
        sources.append(project / "Source")

    owners = {}
    unresolved = {}
    plugins = {}
    for name, module in sorted(modules.items()):
        if module.get("Name") != name:
            raise ValueError(f"{file}: invalid Modules[{name!r}].Name")
        rules = Path(module.get("Rules") or "")
        if not rules.is_absolute() or not rules.is_file():
            unresolved[name] = {"rules": str(rules), "reason": "missing or inaccessible Rules file"}
            continue
        # Rules can live in an external or platform-specific plugin directory.
        descriptors = nearest_descriptors(rules.parent)
        if len(descriptors) != 1:
            if not descriptors and any(rules.is_relative_to(root) for root in sources):
                continue
            unresolved[name] = {
                "rules": str(rules), "reason": "ambiguous descriptors" if descriptors else "unclassified source root",
                "candidates": [str(path) for path in descriptors],
            }
            continue
        descriptor = str(descriptors[0].resolve())
        owners[name] = descriptor
        plugin = plugins.setdefault(descriptor, {"name": descriptors[0].stem, "modules": {}})
        plugin["modules"][name] = {"rules": str(rules), "binaries": sorted(binary_files[name])}

    for source, module in modules.items():
        for field in EDGE_FIELDS:
            for dest in module.get(field, []):
                owner = owners.get(dest)
                if owner and owner != owners.get(source) and owner not in expected and target != "UnrealEditor":
                    edge = {"from": source, "from_rules": module["Rules"], "field": field, "to": dest}
                    plugins[owner].setdefault("incoming_module_edges", []).append(edge)

    matches = set()
    extra = []
    for descriptor, plugin in plugins.items():
        if descriptor in expected:
            matches.add(expected[descriptor])
            plugin["groom_relation"] = "required" if expected[descriptor] in required else "optional"
        else:
            extra.append(descriptor)
            plugin["groom_relation"] = "outside_editor_descriptor_closure"
            if target != "UnrealEditor":
                plugin["inclusion_reason"] = ("incoming UBT module references; enablement chain unconfirmed"
                                              if plugin.get("incoming_module_edges") else
                                              "unconfirmed by this module inventory")
    binary_unknown = sorted(set(binary_files) - modules.keys())
    if binary_unknown:
        raise ValueError(f"{file}: binary members absent from Modules: {binary_unknown}")
    return {
        "inventory": str(file), "module_count": len(modules), "binary_count": len(graph["Binaries"]),
        "plugin_count": len(plugins), "plugin_module_count": len(owners),
        "known_nonplugin_module_count": len(modules) - len(owners) - len(unresolved),
        "unresolved_module_ownership": unresolved,
        "groom_required_without_observed_module": sorted(required - matches) if target == TARGETS[0] else None,
        "extra_plugin_descriptors": sorted(extra), "plugins_by_descriptor": dict(sorted(plugins.items())),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine-root", type=Path, required=True)
    parser.add_argument("--inventory-dir", type=Path, required=True, help="directory of Target.modules.json exports")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    engine_root = args.engine_root.resolve(strict=True)
    groom = inspect_descriptors(engine_root)
    targets = {name: inspect_graph(args.inventory_dir / (name + ".modules.json"), name, engine_root, groom)
               for name in TARGETS}
    reference, worker, stock = (set(targets[name]["plugins_by_descriptor"]) for name in TARGETS)
    report = {
        "engine_commit": groom["engine_commit"],
        "scope": "UBT target setup before compilation. A module may have no associated binary.",
        "groom_editor_closure": groom,
        "targets": targets,
        "stock_only_vs_reference_editor": sorted(stock - reference),
        "reference_editor_only_vs_stock": sorted(reference - stock),
        "worker_only_vs_reference_editor": sorted(worker - reference),
    }
    args.output.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
