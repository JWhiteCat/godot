"""Run individual feature probes on the pinned UE build. Writes raw pass and CVar evidence."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess

from capture import HERE, PROJECT, objects


# A matching event proves dispatch in a view. A hit, visual effect, or number of
# bounces needs additional pixel evidence, even when the dispatch is present.
PROBES = {
    "irradiance_field": ("emissive_room", "hw", False, ["r.Lumen.FinalGatherMethod 0"], ["LumenIrradianceFieldGather"]),
    "restir": ("emissive_room", "hw", False, ["r.Lumen.FinalGatherMethod 2"], ["LumenReSTIRGather", "InitialSampling"]),
    "restir_sw_fallback": ("emissive_room", "sw", False, ["r.Lumen.FinalGatherMethod 2"], ["LumenScreenProbeGather", "TraceMeshSDFs"]),
    "water_and_fog": ("glass_water_fog", "sw", False, [], ["SLW::LumenReflections", "LightScattering.*Lumen"]),
    "front_layer": ("glass_water_fog", "hw", False, ["r.Lumen.TranslucencyReflections.FrontLayer.Enable 1"], ["LumenFrontLayerTranslucencyReflections"]),
    "hit_lighting": ("reflection_steps", "hw", False, ["r.Lumen.HardwareRayTracing.LightingMode 2", "r.Lumen.Reflections.ScreenTraces 0"], ["ReflectionHardwareRayTracingRGS hit-lighting"]),
    "standalone_reflection": ("reflection_steps", "hw", False, ["r.DynamicGlobalIlluminationMethod 0", "r.Lumen.Reflections.ScreenTraces 0"], ["LumenReflections", "ReflectionHardwareRayTracingRGS hit-lighting"]),
    "sky_on": ("emissive_room", "hw", True, ["ShowFlag.SkyLighting 1"], ["LumenScreenProbeGather"]),
    "sky_off": ("emissive_room", "hw", True, ["ShowFlag.SkyLighting 0"], ["LumenScreenProbeGather"]),
    "strands": ("foliage_skin_groom", "sw", True, ["r.Lumen.ScreenProbeGather.ScreenTraces 0"], [r"TraceMeshSDFs\(Scene, HairStrands\)|TraceGlobalSDFAndApplyRadianceCache and HairStrands"]),
    "far_on": ("terrain_far_field", "hw", True, ["r.LumenScene.FarField 1", "r.LumenScene.FarField.OcclusionOnly 0", "r.Lumen.Reflections.ScreenTraces 0"], ["HardwareRayTracing(?:CS|RGS) far-field"]),
    "far_off": ("terrain_far_field", "hw", True, ["r.LumenScene.FarField 0", "r.Lumen.Reflections.ScreenTraces 0"], ["LumenReflections"]),
}

for count in (1, 3):
    PROBES[f"glass_in_mirror_{count}"] = (
        "reflection_steps", "hw", True,
        ["r.Lumen.HardwareRayTracing.LightingMode 2", "r.Lumen.Reflections.ScreenTraces 0",
         "r.RayTracing.Culling 0", f"r.Lumen.Reflections.HardwareRayTracing.Translucent.MaxRefractionBounces {count}"],
        ["ReflectionHardwareRayTracingRGS hit-lighting"],
    )
    PROBES[f"glass_in_mirror_clear_{count}"] = PROBES[f"glass_in_mirror_{count}"]
    for label, scene, setting in (
        ("mirror", "reflection_steps", "r.Lumen.Reflections.MaxBounces"),
        ("refraction", "glass_water_fog", "r.Lumen.Reflections.HardwareRayTracing.Translucent.MaxRefractionBounces"),
    ):
        PROBES[f"{label}_{count}"] = (
            scene, "hw", False, ["r.Lumen.HardwareRayTracing.LightingMode 2",
                                 "r.Lumen.Reflections.ScreenTraces 0", f"{setting} {count}"],
            ["ReflectionHardwareRayTracingRGS hit-lighting"],
        )


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--engine", type=Path, default=Path("D:/files/GitHub/UnrealEngine"))
    cli.add_argument("--output", required=True, type=Path)
    cli.add_argument("--author", action="store_true")
    cli.add_argument("--author-report", type=Path, help="Reuse an existing generated special map and its author.json")
    cli.add_argument("--probe", choices=list(PROBES), action="append")
    args = cli.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=True)
    engine = args.engine / "Engine/Binaries/Win64/UnrealEditor.exe"
    env = dict(os.environ, **{"UE-ZenDataPath": "D:/LumenReferenceBuild/ZenData"})
    common = ["-d3d12", "-sm6", "-RenderOffscreen", "-unattended", "-nosound", "-NoSplash", "-ForceEnablePython", "-culture=en"]
    suite = json.loads((HERE.parent / "suite.json").read_text(encoding="utf-8"))
    scenes = {s["id"]: s for s in suite["scenes"]}
    if args.author:
        report = root / "author.json"
        subprocess.run([str(engine), str(PROJECT), *common, "-ExecutePythonScript=" + str(HERE / "author_variants.py"),
                        "-abslog=" + str(root / "author.log")], env=dict(env, PHASE1_VARIANT_REPORT=str(report)),
                       cwd=engine.parent, check=True, timeout=1800)
        print(report.read_text(encoding="utf-8"), flush=True)
    for name in args.probe or ([] if args.author else PROBES):
        folder = root / name
        folder.mkdir()
        scene, backend, variant, cvars, patterns = PROBES[name]
        map_name = "/Game/Phase1Generated/" + scene + ("_special" if variant else "")
        result = {"probe": name, "map": map_name, "backend": backend, "requested": cvars}
        try:
            if variant:
                authored = json.loads((args.author_report or root / "author.json").read_text(encoding="utf-8"))
                if authored[scene].get("map") != map_name:
                    raise RuntimeError(f"Special map unavailable: {authored[scene]}")
            settings = dict(suite["settings"], capture_frames=[0])
            config = {"settings": settings, "scene": scenes[scene], "backend": backend,
                      "extra_cvars": cvars, "extra_filters": ["*@__MetadataOnly"]}
            if name in ("far_on", "far_off"):
                config["extra_filters"].append("*ReflectionHardwareRayTracing*@Lumen.Reflections.TraceHit")
            if name.startswith("glass_in_mirror_clear_"):
                config["initial_hidden_actors"] = ["pane_A", "pane_B"]
            (folder / "config.json").write_text(json.dumps(config, indent=2), encoding="utf-8")
            command = [str(engine), str(PROJECT), map_name, "-game", *common, "-windowed",
                       f"-ResX={settings['width']}", f"-ResY={settings['height']}", "-benchmark",
                       f"-fps={settings['fps']}", "-benchmarkseconds=45", "-UseFixedTimeStep", "-FixedSeed",
                       "-abslog=" + str(folder / "editor.log"), "-ExecCmds=py " + str(HERE / "replay.py")]
            subprocess.run(command, env=dict(env, PHASE1_REPLAY=str(folder)), cwd=engine.parent, check=True, timeout=1800)
            replay = json.loads((folder / "replay.json").read_text(encoding="utf-8"))
            if replay.get("error") or not replay.get("done") or not replay.get("map", "").startswith(map_name + "."):
                raise RuntimeError(f"Replay failed or used wrong map: {replay}")
            base = folder / "f000/Base"
            info = json.loads((base / "Infos.json").read_text(encoding="utf-8-sig"))
            if info["RHI"] != "D3D12" or info["RHIMaxFeatureLevel"] != "SM6" or "7900 XTX" not in info["GPUDeviceDescription"]:
                raise RuntimeError(f"Unexpected device: {info}")
            if (base / "Status.txt").read_text().strip() != "ok":
                raise RuntimeError("GPU dump did not complete")
            names = {s for p in objects(base / "Passes.json") for s in [p["EventName"], *p["ParentEventScopes"]]}
            matches = {pattern: sorted(s for s in names if re.search(pattern, s)) for pattern in patterns}
            result.update(matches=matches, dispatches_observed=all(matches.values()), adapter=info["GPUDeviceDescription"],
                          gi_gather_active=any("LumenScreenProbeGather" in s for s in names), dump=str(base))
        except (RuntimeError, OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
            result["error"] = str(exc)
        print(name, result.get("dispatches_observed"), result.get("error", ""), flush=True)
        (folder / "diagnostic.json").write_text(json.dumps(result, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()
