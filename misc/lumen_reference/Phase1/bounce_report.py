"""Compare matched recursion limits and repeat noise in native UE reflection buffers."""
import argparse
import json
from pathlib import Path

import numpy as np

from ue_decode import Dump


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("root", type=Path)
    args = ap.parse_args()
    report = {}
    for case in ("mirror", "refraction"):
        images = {}
        for repeat in (1, 2):
            for count in (1, 3):
                folder = args.root / f"r{repeat}" / f"{case}_{count}"
                result = json.loads((folder / "diagnostic.json").read_text(encoding="utf-8"))
                if not result.get("dispatches_observed"):
                    raise ValueError(f"Missing hit-lighting dispatch: {folder}")
                d = Dump(folder / "f000")
                p = next(p for p in d.passes if p["EventName"].startswith("DiffuseIndirectComposite"))
                images[repeat,count],_ = d.texture(p, "Lumen.Reflections.SpecularIndirect")
        valid = np.logical_and.reduce([(v < [65024,65024,64512]).all(axis=2) for v in images.values()])
        if not valid.any():
            report[case] = {"valid_pixels": 0}
            continue
        def delta(a,b):
            return np.max(abs(images[a]-images[b]),axis=2)[valid]
        change = [delta((r,1),(r,3)) for r in (1,2)]
        noise = np.maximum(delta((1,1),(2,1)), delta((1,3),(2,3)))
        support = np.minimum(*change) > np.maximum(2*noise, .01)
        report[case] = dict(valid_pixels=int(valid.sum()), stable_above_repeat_pixels=int(support.sum()),
                            repeat_p95=float(np.percentile(noise,95)),
                            effect_p95=[float(np.percentile(v,95)) for v in change])
    (args.root / "comparison.json").write_text(json.dumps(report,indent=2), encoding="utf-8")
    print(report)


if __name__ == "__main__":
    main()
