"""Validate the baked-lighting probe's paired GPU captures on a fixed receiver."""

import argparse
import csv
import json
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ue_decode import Dump


def analyze(root):
    probe = json.loads((root / "probe.json").read_text(encoding="utf-8"))
    if probe.get("done") is not True or not probe["loaded_lightmaps"]:
        raise ValueError(probe)
    roi = np.s_[100:168, 140:244]
    result = {"map": probe["map"], "receiver": probe["receiver"], "loaded_lightmaps": probe["loaded_lightmaps"],
              "roi_xyxy": [140, 100, 244, 168], "units": "linear scene RGB", "states": {}}
    images = {}
    for label in probe["states"]:
        d = Dump(root / label)
        passes = d.passes
        base = next(p for p in passes if p["EventName"] == "BasePassParallel")
        composite = next(p for p in passes if p["EventName"].startswith("DiffuseIndirectComposite"))
        tone = next(p for p in passes if p["EventName"].startswith("Tonemap "))
        depth = d.texture(composite, "SceneDepthZ")[0]
        color = d.texture(base, "SceneColor", output=True)[0]
        names = {d.desc[ref.split(".")[0]]["Name"] for ref in tone["InputResources"]}
        inputs = names & {"SceneColor", "PostDOFTranslucency.SceneColor"}
        if len(inputs) != 1:
            raise ValueError(f"Unrecognized HDR scene input to Tonemap: {names}")
        beauty = d.texture(tone, inputs.pop())[0]
        with (root / label / "Base/ConsoleVariables.csv").open(encoding="utf-8-sig", newline="") as f:
            cvars = {row[0]: row[-1] for row in csv.reader(f) if len(row) >= 4}
        rays = [p["EventName"] for p in passes if p["EventName"] == "ReflectionHardwareRayTracingRGS hit-lighting"]
        if ("DiffuseIndirect=Disabled" not in composite["EventName"] or int(cvars["r.DynamicGlobalIlluminationMethod"]) != 0
                or bool(rays) != (label != "reflection_off") or not np.all(depth[roi] > 0)):
            raise ValueError(f"Unexpected passes or receiver depth in {label}")
        result["states"][label] = {"hit_lighting_dispatches": len(rays), "basepass_rgb_mean": float(color[roi].mean()),
                                   "final_rgb_mean": float(beauty[roi].mean()), "diffuse_composite": composite["EventName"]}
        images[label] = (depth[roi], color[roi], beauty[roi])
    original, no_bake, no_reflection = (images[key] for key in probe["states"])
    if not all(np.array_equal(original[0], x[0]) for x in (no_bake, no_reflection)):
        raise ValueError("Depth changed in fixed comparison region")
    result["baked_basepass_rgb_mae"] = float(np.abs(original[1] - no_bake[1]).mean())
    result["restored_baked_basepass_rgb_mae"] = float(np.abs(original[1] - no_reflection[1]).mean())
    result["reflection_final_rgb_mae"] = float(np.abs(original[2] - no_reflection[2]).mean())
    if not (result["baked_basepass_rgb_mae"] > 1e-4 and result["restored_baked_basepass_rgb_mae"] < 1e-5
            and result["reflection_final_rgb_mae"] > 1e-4):
        raise ValueError(f"Inconclusive on/off controls: {result}")
    return result


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("directory", type=Path)
    out = cli.parse_args().directory
    report = analyze(out)
    (out / "summary.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    print(json.dumps(report, indent=2))
