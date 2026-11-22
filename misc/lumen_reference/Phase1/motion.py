"""Check camera registration and measure within-engine response to the shared step trajectory."""

import argparse
from itertools import groupby
import json
from pathlib import Path

import numpy as np

from compare import crop, inventory, pixels
from geometry import primary_hits


def bounds(rect, width, height):
    x, y, u, v = np.rint(np.array(rect) * [width, height, width, height]).astype(int)
    return np.s_[y:v, x:u]


def registration(measured, expected, labels):
    if measured.shape != expected.shape:
        raise ValueError(f"Depth size {measured.shape} differs from projection {expected.shape}")
    # Ignore the immediate silhouette ring when testing metric depth: raster meshes
    # approximate the analytic sphere and MSAA/jitter may choose the adjacent face.
    interior = np.zeros_like(labels, bool)
    core = labels[1:-1, 1:-1]
    interior[1:-1, 1:-1] = ((core == labels[:-2, 1:-1]) & (core == labels[2:, 1:-1]) &
                             (core == labels[1:-1, :-2]) & (core == labels[1:-1, 2:]) & (core > 0))
    visible = np.isfinite(measured) & (measured > 0)
    overlap = interior & visible
    result = {"opaque_interior_pixels": int(interior.sum()), "overlap_pixels": int(overlap.sum()),
              "missing_interior": int((interior & ~visible).sum()),
              "unexpected_foreground": int(((expected == 0) & visible).sum())}
    if overlap.any():
        delta = np.abs(measured[overlap] - expected[overlap])
        result.update(p50_abs_m=float(np.median(delta)), p95_abs_m=float(np.percentile(delta, 95)),
                      fraction_within_2cm_or_1pct=float(np.mean(delta <= np.maximum(0.02, .01 * expected[overlap]))))
    return result


def means(row, rect, shape):
    image, valid = crop(row, rect, shape)
    samples = image[valid]
    if len(samples) < 16:
        return None
    return np.atleast_1d(samples.mean(axis=0, dtype=np.float64))


def convergence(data, scene, backend, frames, shape):
    results = []
    steps = [0] + [k["frame"] for k in scene["keyframes"]]
    for start, group in groupby(frames, key=lambda f: max(s for s in steps if s <= f)):
        segment = list(group)
        end = segment[-1]
        for channel in ("diffuse_indirect", "reflection", "final"):
            for name, rect in scene["rois"].items():
                records = {f: [data.get((backend, scene["id"], f, channel, r)) for r in (1, 2)] for f in segment}
                if any(not all(rows) for rows in records.values()):
                    continue
                curves = {f: [means(row, rect, shape) for row in rows] for f, rows in records.items()}
                if any(any(q is None for q in pair) for pair in curves.values()):
                    continue
                anchor = np.mean(curves[end], axis=0)
                repeat_noise = float(np.max(np.abs(curves[end][0] - curves[end][1])))
                # Require two repeat runs and two samples in-band. There are no
                # observations between sparse sampled frames or beyond the endpoint.
                threshold = max(2 * repeat_noise, 0.01 * float(np.max(np.abs(anchor))), 1e-4)
                deltas = {f: float(np.max(np.abs(np.array(pair) - anchor))) for f, pair in curves.items()}
                onset = next((f for i, f in enumerate(segment[:-1])
                              if all(deltas[q] <= threshold for q in segment[i:])), None)
                results.append(dict(scene=scene["id"], backend=backend, segment_start=start, last_sample=end,
                                    roi=name, channel=channel, rgb_roi_means={f: [x.tolist() for x in pair]
                                    for f, pair in curves.items()}, tolerance_native=threshold, max_delta_native=deltas,
                                    first_sustained_sample=onset,
                                    interpretation="within_terminal_band" if onset is not None else "insufficient_plateau_samples"))
    return results


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--suite", type=Path, default=Path(__file__).with_name("suite.json"))
    cli.add_argument("--inventory", type=Path)
    cli.add_argument("--out", required=True, type=Path)
    args = cli.parse_args()
    suite = json.loads(args.suite.read_text(encoding="utf-8"))
    settings = suite["settings"]
    frames, w, h = (settings[k] for k in ("capture_frames", "width", "height"))
    data = inventory(args.inventory) if args.inventory else {}
    backends = sorted({k[0] for k in data})
    report = {"analytic_rois": [], "registration": [], "step_response": [], "door_shadow_check": []}
    for scene in suite["scenes"]:
        projections = {f: primary_hits(suite, scene, f) for f in frames}
        for frame, (depth, labels, ids) in projections.items():
            roi_stats = {}
            for name, rect in scene["rois"].items():
                tile = bounds(rect, w, h)
                names, counts = np.unique(labels[tile], return_counts=True)
                roi_stats[name] = {ids[i]: int(n) for i, n in zip(names, counts)}
            view_counts = {ids[i]: int(n) for i, n in zip(*np.unique(labels, return_counts=True))}
            report["analytic_rois"].append(dict(scene=scene["id"], frame=frame, pixels_by_object=roi_stats,
                                                full_view_pixel_counts=view_counts))
            if scene["id"] == "red_wall_door" and frame >= 1:
                # Selected from HW repetition 1. Hold fixed for SW, HW repeat 2 and Godot.
                for name, corners in {"shadow": (146, 51, 162, 63), "control": (163, 6, 179, 18)}.items():
                    rect = np.array(corners) / (384, 216, 384, 216)
                    if not np.all(labels[bounds(rect, w, h)] == ids.index("receiver")):
                        raise ValueError("Previously selected door ROI has lost receiver coverage")
                    for k, row in data.items():
                        if k[1:4] != (scene["id"], frame, "direct"):
                            continue
                        rgb = means(row, rect, (h, w))
                        if rgb is not None:
                            report["door_shadow_check"].append(dict(roi=name, rect=rect.tolist(), frame=frame,
                                backend=k[0], repeat=k[-1], luminance=float(rgb @ [.2126, .7152, .0722])))
            captures = [(key, row) for key, row in data.items() if key[1:4] == (scene["id"], frame, "depth")]
            for (backend, _, _, _, repeat), row in captures:
                measured = pixels(row["path"])
                if measured.shape == (h, w, 1):
                    measured = measured[:, :, 0]
                stats = registration(measured, depth, labels)
                # Where two commands predict distinguishable surface depths,
                # test which trajectory state actually explains those pixels.
                alternatives = []
                for other_frame, (other, _, _) in projections.items():
                    changed = (depth > 0) & (other > 0) & (measured > 0) & (np.abs(depth - other) > .1)
                    if changed.sum() >= 16:
                        e = np.abs(measured[changed] - depth[changed])
                        alt = np.abs(measured[changed] - other[changed])
                        alternatives.append(dict(other_frame=other_frame, pixels=int(changed.sum()),
                                                 fraction_closer_to_command=float(np.mean(e < alt))))
                report["registration"].append(dict(scene=scene["id"], frame=frame, backend=backend, repeat=repeat,
                                                   registration=stats, alternate_pose_tests=alternatives))
        for backend in backends:
            report["step_response"].extend(convergence(data, scene, backend, frames, (h, w)))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2, allow_nan=False), encoding="utf-8")
    print({name: len(rows) for name, rows in report.items()})


if __name__ == "__main__":
    main()
