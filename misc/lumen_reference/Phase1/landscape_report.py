"""Check two independent heightfield on/off traversals of UE's OpenWorld template."""
import argparse
import json
from pathlib import Path

import numpy as np

from ue_decode import Dump


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("runs", type=Path, nargs=2, help="each contains probe-1 and probe-0")
    ap.add_argument("--out", type=Path, required=True)
    args = ap.parse_args()
    samples, images = [], {}
    for repeat, run in enumerate(args.runs, 1):
        for enabled in (1,0):
            folder = run / f"probe-{enabled}"
            state = json.loads((folder / "landscape.json").read_text(encoding="utf-8"))
            if state.get("error") or len(state["samples"]) != 3 or state["heightfield_tracing"] != enabled:
                raise ValueError(f"Incomplete OpenWorld run {folder}")
            start = set(state["samples"][0]["proxies"])
            for s in state["samples"]:
                dump = Dump(folder / s["dump"])
                p = next(p for p in dump.passes if p["EventName"].startswith("DiffuseIndirectComposite"))
                rgb, _ = dump.texture(p, "Lumen.ScreenProbeGather.DiffuseIndirect")
                z, _ = dump.texture(p, "SceneDepthZ")
                valid = (z > 0) & (rgb < [65024,65024,64512]).all(axis=2)
                images[repeat, enabled, s["frame"]] = (rgb, valid)
                proxies = set(s["proxies"])
                samples.append(dict(repeat=repeat,heightfields=enabled,frame=s["frame"],camera_cm=s["camera_cm"],
                                    loaded_proxies=len(proxies),entered=len(proxies-start),left=len(start-proxies),
                                    valid_pixels=int(valid.sum()),mean_rgb=rgb[valid].mean(axis=0).tolist()))
    comparisons = []
    def difference(a,b):
        left,ma = images[a]
        right,mb = images[b]
        return float(np.abs(left[ma & mb]-right[ma & mb]).mean())
    for frame in (120,250,380):
        comparisons.append(dict(frame=frame,on_off_mae=[difference((r,1,frame),(r,0,frame)) for r in (1,2)],
                                repeat_mae=[difference((1,e,frame),(2,e,frame)) for e in (1,0)]))
    args.out.write_text(json.dumps(dict(samples=samples,comparisons=comparisons),indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()
