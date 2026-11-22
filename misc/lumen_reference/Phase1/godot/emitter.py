"""Measure receiver response to moving/removing the only emitter, in separate runs."""

import argparse
from copy import deepcopy
import json
from pathlib import Path
import sys

import numpy as np

from run import PROJECT, capture_profile, read_layers, sha256

sys.path.insert(0, str(PROJECT.parent))
from geometry import primary_hits


FRAMES = [0, 1, 4, 12, 31, 32, 33, 40, 48, 64, 96, 128, 192, 256]


def make_suite(original, absent):
    suite = deepcopy(original)
    scene = next(s for s in suite["scenes"] if s["id"] == "emissive_room")
    suite["scenes"] = [scene]
    suite["settings"]["capture_frames"] = FRAMES
    for light in scene["lights"]:
        light["intensity"] = 0
    if absent:
        # Same receiver/background. Omitting the panel prevents it ever entering SDFGI.
        scene["objects"] = [o for o in scene["objects"] if o["id"] != "emissive_panel"]
        for key in scene["keyframes"]:
            key.get("objects", {}).pop("emissive_panel", None)
    return suite


def masks(suite):
    scene = suite["scenes"][0]
    settings = suite["settings"]
    width, height = settings["width"], settings["height"]
    y, x = np.mgrid[:height, :width]
    x, y = (x + .5) / width, (y + .5) / height
    mask = (x >= .37) & (x < .64) & (y >= .38) & (y < .68)
    for frame in (0, 1, 32):
        depth, labels, ids = primary_hits(suite, scene, frame)
        mask &= labels == ids.index("receiver")
    return depth, {"left": mask & (x < .5), "right": mask & (x >= .5)}


def receiver_means(folder, settings, expected, rois):
    result = {}
    for frame in FRAMES:
        raw = read_layers(folder / f"f{frame:03d}-opaque.f32", settings, 5)
        depth = raw[2, :, :, 3]
        gi = raw[3, :, :, :3] * raw[3, :, :, 3:4]
        beauty = read_layers(folder / f"f{frame:03d}-final.f32", settings, 1)[0, :, :, :3]
        result[frame] = {}
        for name, mask in rois.items():
            if mask.sum() < 16 or not np.allclose(depth[mask], expected[mask], atol=.02, rtol=.01):
                raise ValueError(f"Receiver depth mismatch: {folder}, frame {frame}, {name}")
            result[frame][name] = {key: pixels[mask].mean(axis=0, dtype=np.float64)
                                   for key, pixels in (("diffuse_indirect", gi), ("final", beauty))}
    return result


def response(runs, roi, channel):
    values = {}
    for frame in FRAMES:
        signal = np.stack([run[frame][roi][channel] for run in runs["signal"]])
        absent = np.stack([run[frame][roi][channel] for run in runs["absent"]])
        diff = signal - absent
        values[frame] = {"signal_rgb": signal.tolist(), "absent_rgb": absent.tolist(),
                         "net_rgb": diff.mean(axis=0).tolist(),
                         "max_abs_per_repeat": np.abs(diff).max(axis=1).tolist()}
    peak = max(max(v["max_abs_per_repeat"]) for f, v in values.items() if f < 32)
    # Use replicate variability over the clean control and a 5% pre-removal signal floor.
    spread = max(np.max(np.abs(np.diff(v["absent_rgb"], axis=0))) for v in values.values())
    limit = max(1e-4, 3 * spread, peak * .05)
    post = [f for f in FRAMES if f >= 32]
    within = next((f for i, f in enumerate(post[:-1])
                   if all(max(values[g]["max_abs_per_repeat"]) <= limit for g in post[i:])), None)
    return {"samples": values, "peak_before_removal": peak, "clean_repeat_spread": float(spread),
            "tolerance": limit, "signal_detected": peak > limit,
            "first_sample_stays_within_band": within if peak > limit else None}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    root = args.output.resolve()
    root.mkdir(parents=True, exist_ok=True)
    if any(root.iterdir()):
        raise ValueError("Select a fresh output directory for the paired experiment")
    suite_path = PROJECT.parent / "suite.json"
    original = json.loads(suite_path.read_text(encoding="utf-8"))
    depth, regions = masks(make_suite(original, False))
    runs = {}
    for label in ("signal", "absent"):
        suite = make_suite(original, label == "absent")
        filename = root / f"{label}.json"
        filename.write_text(json.dumps(suite, indent=2), encoding="utf-8")
        runs[label] = []
        for repeat in (1, 2):
            folder = root / label / f"r{repeat}"
            print(label, repeat, flush=True)
            capture_profile(args.engine.resolve(), filename, "emissive_room", "full", folder, suite["settings"])
            runs[label].append(receiver_means(folder, suite["settings"], depth, regions))
    report = {"original_suite_sha256": sha256(suite_path), "exe_sha256": sha256(args.engine),
              "test_sha256": sha256(Path(__file__)), "receiver_pixels": {n: int(m.sum()) for n, m in regions.items()},
              "frames": FRAMES, "remove_at": 32, "fps": original["settings"]["fps"],
              "curves": {n: {c: response(runs, n, c) for c in ("diffuse_indirect", "final")} for n in regions}}
    (root / "result.json").write_text(json.dumps(report, indent=2, allow_nan=False), encoding="utf-8")


if __name__ == "__main__":
    main()
