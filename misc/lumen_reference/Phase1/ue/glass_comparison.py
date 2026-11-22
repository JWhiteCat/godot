"""Measure refractive bounce changes on the visible rear mirror, with pane-removal controls."""

import argparse
import json
from pathlib import Path
import sys

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from geometry import primary_hits
from ue_decode import decode


def load(root, probe):
    folder = root / ("glass_in_mirror_" + probe)
    record = json.loads((folder / "diagnostic.json").read_text(encoding="utf-8"))
    if not record.get("dispatches_observed"):
        raise ValueError(f"Hit-lighting dispatch missing: {folder}")
    rec = decode(folder / "f000", folder / "channels", .1, 1., (216, 384))["reflection"]
    return np.load(rec["path"]), np.load(rec["mask"])


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("first", type=Path)
    cli.add_argument("second", type=Path, help="Independent repeated exposures plus panes-hidden controls")
    cli.add_argument("--out", type=Path, required=True)
    args = cli.parse_args()
    images, masks = zip(*(load(root, probe) for root, probe in [
        (args.first, "1"), (args.first, "3"), (args.second, "1"), (args.second, "3"),
        (args.second, "clear_1"), (args.second, "clear_3")]))
    suite = json.loads((HERE.parent / "suite.json").read_text(encoding="utf-8"))
    scene = next(s for s in suite["scenes"] if s["id"] == "reflection_steps")
    _, labels, ids = primary_hits(suite, scene, 0)
    eligible = np.logical_and.reduce(masks) & (labels == ids.index("rear_mirror"))
    if not eligible.any():
        raise ValueError("No commonly valid rear-mirror pixels")
    a, b, c, d, e, f = [v[eligible] for v in images]
    delta1, delta2, clear_delta = b - a, d - c, f - e
    repeat_noise = np.maximum(np.abs(c-a), np.abs(d-b))
    # Require a consistent signed change on the same color channel in both
    # repeats, above repeat noise, the pane-removal control and an absolute floor.
    threshold = np.maximum.reduce([2 * repeat_noise, 2 * np.abs(clear_delta), np.full_like(c, .01)])
    above = (np.sign(delta1) == np.sign(delta2)) & (np.minimum(abs(delta1), abs(delta2)) > threshold)
    summary = dict(valid_mirror_pixels=int(eligible.sum()), reproduced_above_noise_and_controls=int(above.any(axis=1).sum()),
                   mean_abs_rgb_delta_r1=float(abs(delta1).mean()), mean_abs_rgb_delta_r2=float(abs(delta2).mean()),
                   mean_abs_rgb_delta_without_panes=float(abs(clear_delta).mean()),
                   mean_abs_repeat_noise=float(repeat_noise.mean()), absolute_floor=.01, noise_multiplier=2,
                   channel="native reflected RGB before material response", roi="analytic rear_mirror, common valid pixels")
    args.out.write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(summary)


if __name__ == "__main__":
    main()
