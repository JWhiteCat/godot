"""Measure one exposure ratio on the white wall, then report held-out luminance errors."""
import argparse
import json
from pathlib import Path

import numpy as np

from compare import crop, inventory


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--reference", type=Path, required=True)
    cli.add_argument("--candidate", type=Path, required=True)
    cli.add_argument("--candidate-backend", required=True)
    cli.add_argument("--out", type=Path, required=True)
    args = cli.parse_args()
    suite = json.loads(Path(__file__).with_name("suite.json").read_text(encoding="utf-8"))
    shape = (suite["settings"]["height"], suite["settings"]["width"])
    ref, candidate = inventory(args.reference), inventory(args.candidate)
    weights = np.array([0.2126, 0.7152, 0.0722])
    def paired(scene, frame, channel, repeat, rect):
        a, ma = crop(ref["hw",scene,frame,channel,repeat], rect, shape)
        b, mb = crop(candidate[args.candidate_backend,scene,frame,channel,repeat], rect, shape)
        za, _ = crop(ref["hw",scene,frame,"depth",repeat], rect, shape)
        zb, _ = crop(candidate[args.candidate_backend,scene,frame,"depth",repeat], rect, shape)
        valid = ma & mb & (za > 0) & (zb > 0) & (abs(za-zb) <= np.maximum(.02, .01*za))
        return (a[valid] @ weights), (b[valid] @ weights)
    white = next(s["rois"]["white_receiver"] for s in suite["scenes"] if s["id"] == "red_wall_door")
    a,b = paired("red_wall_door", 0, "direct", 1, white)
    valid = (a > .001) & (b > 1e-8)
    if valid.sum() < 16:
        raise ValueError("White receiver is unlit or has insufficient registered foreground")
    gain = float(np.median(a[valid]/b[valid]))
    measurements = []
    for scene in suite["scenes"]:
        for frame in suite["settings"]["capture_frames"]:
            for channel in ("direct", "final"):
                for repeat in (1,2):
                    for name, rect in scene["rois"].items():
                        a,b = paired(scene["id"],frame,channel,repeat,rect)
                        row = dict(scene=scene["id"],frame=frame,channel=channel,repeat=repeat,roi=name,
                                   registered_pixels=int(a.size))
                        if a.size >= 16:
                            row.update(reference_mean=float(a.mean()), candidate_raw_mean=float(b.mean()),
                                       candidate_scaled_mean=float((b*gain).mean()),
                                       scaled_error_p95=float(np.percentile(abs(a-b*gain),95)))
                        measurements.append(row)
    result = {"calibration":"UE HW / Godot median direct luminance ratio, red_wall_door white_receiver f0 r1",
              "gain":gain, "fit_pixels":int(valid.sum()), "measurements":measurements}
    args.out.write_text(json.dumps(result,indent=2,allow_nan=False), encoding="utf-8")


if __name__ == "__main__":
    main()
