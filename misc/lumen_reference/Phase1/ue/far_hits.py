"""Compare the near and far reflection dispatches' signed hit distances on D3D12."""

import argparse
import json
from pathlib import Path
import sys

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from geometry import primary_hits
from ue_decode import Dump


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("probe", type=Path, help="Directory of the far_on probe")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    config = json.loads((args.probe / "config.json").read_text(encoding="utf-8"))
    if config["scene"]["id"] != "terrain_far_field" or config["settings"]["capture_frames"] != [0]:
        raise ValueError("Expected a terrain_far_field frame zero capture")
    dump = Dump(args.probe / "f000")
    suite = json.loads((HERE.parent / "suite.json").read_text(encoding="utf-8"))
    _, labels, ids = primary_hits(suite, config["scene"], 0)
    outputs = {}
    for p in dump.passes:
        name = p["EventName"]
        if not name.startswith("ReflectionHardwareRayTracing"):
            continue
        variant = name.rsplit(" ", 1)[-1]
        for ref in p.get("OutputResources", []):
            desc = dump.desc[ref.split(".")[0]]
            if desc["Name"] != "Lumen.Reflections.TraceHit":
                continue
            if variant in outputs or desc["Format"] != "PF_R16F" or not ref.endswith(".[0].mip0"):
                raise ValueError(f"Unexpected TraceHit layout or duplicate {variant}")
            path = dump.root / "Resources" / f"{ref}.v{dump.outputs[p['Pointer'], ref]}.bin"
            a = np.fromfile(path, dtype="<f2").reshape(desc["ExtentY"], desc["ExtentX"])
            if a.shape != labels.shape:
                raise ValueError("Camera registration requires full-res reflection tracing")
            outputs[variant] = (a, str(path), name, ref, p["Id"])
    near, near_path, near_event, near_ref, near_id = outputs["default"]
    far, far_path, far_event, far_ref, far_id = outputs["far-field"]
    if near_ref != far_ref or int(far_id) <= int(near_id):
        raise ValueError("Near/far passes did not write ordered versions of the same resource")
    # LumenReflectionCommon.ush::EncodeRayDistance stores hits with their sign
    # bit set. Exclude NaNs and ignore untouched misses/untraced zero pixels.
    mask = np.isfinite(near) & np.isfinite(far) & (near > 0) & (far < 0)
    changed = [{"xy": [int(x), int(y)], "receiver": ids[labels[y, x]], "near_miss_m": float(near[y, x]) * .01,
                "far_hit_m": -float(far[y, x]) * .01} for y, x in zip(*np.where(mask))]
    result = {"source_units": "signed centimetres, sign bit set for hit", "near_event": near_event,
              "far_event": far_event, "near_resource": near_path, "far_resource": far_path,
              "confirmed_miss_to_hit_count": len(changed), "hits": changed}
    args.output.write_text(json.dumps(result, indent=2), encoding="utf-8")
    print(f"{len(changed)} far-field hits")


if __name__ == "__main__":
    main()
