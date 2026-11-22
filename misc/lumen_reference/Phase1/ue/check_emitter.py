"""Measure receiver-only diffuse GI after moving and removing the sole emissive source."""

import argparse
import json
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from geometry import primary_hits
from ue_decode import Dump


def analyze(root):
    suite = json.loads(Path(__file__).resolve().parents[1].joinpath("suite.json").read_text(encoding="utf-8"))
    scene = next(s for s in suite["scenes"] if s["id"] == "emissive_room")
    geometry = [primary_hits(suite, scene, frame) for frame in (0, 1, 32)]
    mask = np.logical_and.reduce([labels == ids.index("receiver") for _, labels, ids in geometry])
    height, width = mask.shape
    y, x = np.mgrid[:height, :width]
    u, v = (x + .5) / width, (y + .5) / height
    mask &= (u >= .37) & (u < .64) & (v >= .38) & (v < .68)
    rois = {"old_side": mask & (u < .5), "new_side": mask & (u >= .5), "wall": mask}
    report = {"channel": "Lumen.ScreenProbeGather.DiffuseIndirect", "receiver": "receiver",
              "roi_xyxy_normalized": [.37, .38, .64, .68], "split_x": .5,
              "mask": "intersection of first-hit receiver at initial, moved and hidden emitter states",
              "pixels": {key: int(value.sum()) for key, value in rois.items()}, "runs": {}, "summary": {}}
    rec709 = np.array([.2126, .7152, .0722])
    rows_by_mode = {}
    for mode in ("signal", "absent"):
        entries = [json.loads(line) for line in (root / mode / "frames.jsonl").read_text().splitlines()]
        if len(entries) != 56:
            raise ValueError(f"{mode} capture is incomplete: {len(entries)} frames")
        readings = {}
        for row in entries:
            d = Dump(Path(row["dump"]))
            comp, = [p for p in d.passes if p["EventName"].startswith("DiffuseIndirectComposite(")
                     and row["frame_scope"] in p["ParentEventScopes"]]
            rgb = d.texture(comp, report["channel"])[0]
            z = d.texture(comp, "SceneDepthZ")[0]
            expected = geometry[0][0][mask]
            if not np.allclose(.1 / z[mask], expected, rtol=.01):
                raise ValueError(f"Unexpected receiver depth at {row['dump']} frame {row['frame']}")
            key = row["backend"], row["repeat"], row["frame"]
            luminance = rgb @ rec709
            readings[key] = {roi: float(luminance[region].mean()) for roi, region in rois.items()}
        rows_by_mode[mode] = readings
        report["runs"][mode] = [{"backend": b, "repeat": r, "frame": f, "mean_luminance": meas}
                                for (b, r, f), meas in sorted(readings.items())]
    for backend in ("hw", "sw"):
        frames = sorted({f for b, _, f in rows_by_mode["signal"] if b == backend})
        for roi in rois:
            traces, dark = [], []
            for repeat in (1, 2):
                control = np.array([rows_by_mode["absent"][backend, repeat, f][roi] for f in frames])
                active = np.array([rows_by_mode["signal"][backend, repeat, f][roi] for f in frames])
                traces.append(active - control)
                dark.append(control)
            values = np.asarray(traces)
            peak = float(np.max(values[:, np.array(frames) < 32]))
            control_spread = float(np.max(np.abs(dark[0] - dark[1])))
            threshold = max(1e-6, 0.05 * peak, control_spread)
            acceptable = np.all(np.abs(values) <= threshold, axis=0)
            first = next((i for i, f in enumerate(frames) if f >= 32 and peak > threshold
                          and np.all(acceptable[i:])), None)
            report["summary"][backend + "/" + roi] = {
                "frames": frames, "signal_minus_control_luminance": values.tolist(),
                "peak_before_removal": peak, "dark_repeat_max_spread": control_spread,
                "threshold": threshold, "last_sample_after_removal": frames[-1] - 32,
                "last_sample_residual_range": [float(values[:, -1].min()), float(values[:, -1].max())],
                "first_observed_sustained_sample_after_removal": None if first is None else frames[first] - 32,
                "previous_sample_after_removal": None if first is None or frames[first-1] < 32 else frames[first-1] - 32,
            }
    return report


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("root", type=Path)
    root = cli.parse_args().root
    report = analyze(root)
    (root / "summary.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    for name in ("hw/wall", "sw/wall"):
        print(name, report["summary"][name])
