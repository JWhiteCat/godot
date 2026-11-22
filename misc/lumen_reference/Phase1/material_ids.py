"""Check the material permutation actually written at the pixels of each test object."""
import argparse
import json
from pathlib import Path

import numpy as np

from geometry import primary_hits
from ue_decode import Dump


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("frames", type=Path)
    ap.add_argument("out", type=Path)
    args = ap.parse_args()
    suite = json.loads(Path(__file__).with_name("suite.json").read_text(encoding="utf-8"))
    scene = next(s for s in suite["scenes"] if s["id"] == "foliage_skin_groom")
    _, labels, names = primary_hits(suite, scene, 0)
    records = []
    for frame in map(json.loads, args.frames.read_text(encoding="utf-8").splitlines()):
        if frame["scene"] != scene["id"] or frame["frame"] != 0:
            continue
        d = Dump(Path(frame["dump"]))
        p = next(p for p in d.passes if frame["frame_scope"] in p["ParentEventScopes"]
                 and p["EventName"].startswith("DiffuseIndirectComposite"))
        g, src = d.texture(p, "GBufferB")
        packed = np.rint(g[..., 3]*255).astype(np.uint8)
        for obj, model in [("leaf", 6), ("clearcoat", 4), ("brushed_metal", 1), ("deforming_subject", 2)]:
            mask = labels == names.index(obj)
            for axis in (0,1):
                mask &= np.roll(mask,1,axis) & np.roll(mask,-1,axis)
            a = packed[mask]
            records.append(dict(backend=frame["backend"],repeat=frame["repeat"],object=obj,
                                interior_pixels=a.size, expected_id=model, matching=int(((a & 15)==model).sum()),
                                has_anisotropy=int(((a & 16)!=0).sum()),resource=src))
    args.out.write_text(json.dumps(records,indent=2),encoding="utf-8")


if __name__ == "__main__":
    main()
