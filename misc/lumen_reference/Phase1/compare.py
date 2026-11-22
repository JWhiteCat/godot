"""Freeze ROI bounds from repeated UE captures, then evaluate matching candidates."""
import argparse
from functools import lru_cache
import hashlib
import json
from pathlib import Path

import numpy as np


CHANNELS = ("direct", "diffuse_indirect", "reflection", "depth", "normal", "final")
METRICS = {
    "depth": ("p95_abs_m", 0.02), "normal": ("p95_angle_deg", 2.0),
}
# Different extraction methods can observe the same quantity. Compare these two
# pairs in their recorded linear units, without fitting a separate gain per ROI.
OBSERVABLES = {
    "opaque_scene_color_gain_base_to_last_deferred_light": "opaque_direct_light",
    "opaque_direct_diffuse_plus_specular_control_difference": "opaque_direct_light",
    "linear_scene_rgb_before_tonemap": "linear_scene_before_tonemap",
    "linear_scene_color_post_transparent_pre_tonemap": "linear_scene_before_tonemap",
}


@lru_cache(maxsize=16)
def pixels(path):
    if path.lower().endswith(".npy"):
        return np.load(path, allow_pickle=False)
    import OpenEXR
    channels = OpenEXR.File(path, separate_channels=True).channels()
    if set("RGB") <= channels.keys():
        return np.stack([channels[c].pixels for c in "RGB"], axis=-1).astype(np.float32)
    if len(channels) == 1:
        return next(iter(channels.values())).pixels.astype(np.float32)
    raise ValueError(f"Unrecognized EXR channels in {path}")


def inventory(path):
    result = {}
    for line in path.read_text(encoding="utf-8-sig").splitlines():
        if not line.strip():
            continue
        row = json.loads(line)
        key = tuple(row[k] for k in ("backend", "scene", "frame", "channel", "repeat"))
        if key in result:
            raise ValueError(f"Duplicate capture {key}")
        for attr in ("path", "mask"):
            if row.get(attr):
                row[attr] = str((path.parent / row[attr]).resolve(strict=True))
        result[key] = row
    return result


def crop(row, rect, shape):
    a = pixels(row["path"])
    h, w = shape
    if a.shape[:2] != shape:
        raise ValueError(f"{row['path']} has shape {a.shape}, expected {shape}")
    x, y, u, v = np.rint(np.asarray(rect) * [w, h, w, h]).astype(int)
    a = a[y:v, x:u]
    if a.ndim == 3 and a.shape[-1] == 1:
        a = a[..., 0]
    mask = np.isfinite(a) if a.ndim == 2 else np.isfinite(a).all(axis=-1)
    if row.get("mask"):
        mask &= pixels(row["mask"])[y:v, x:u].astype(bool)
    if row["channel"] == "depth":
        mask &= a > 0
    if row["channel"] == "normal":
        mask &= np.linalg.norm(a, axis=-1) > 0.5
    return a, mask


def metrics(first, second, rect, shape, reference_scale=None):
    a, ma = crop(first, rect, shape)
    b, mb = crop(second, rect, shape)
    if a.shape != b.shape:
        raise ValueError(f"Incompatible channel shapes: {a.shape}, {b.shape}")
    both = ma & mb
    result = {"samples": int(both.sum()), "mask_disagreement": float(np.mean(ma != mb))}
    if both.sum() < 16:
        return result
    left, right = a[both].astype(np.float64), b[both].astype(np.float64)
    channel = first["channel"]
    if channel == "depth":
        result["p95_abs_m"] = float(np.percentile(abs(left - right), 95))
    elif channel == "normal":
        sim = (left * right).sum(axis=-1) / (np.linalg.norm(left, axis=-1) * np.linalg.norm(right, axis=-1))
        result["p95_angle_deg"] = float(np.percentile(np.rad2deg(np.arccos(np.clip(sim, -1, 1))), 95))
    else:
        scale = max(float(np.percentile(np.abs(left), 95)), 0.001) if reference_scale is None else reference_scale
        result.update(p95_rgb_error=float(np.percentile(np.abs(left - right), 95) / scale),
                      scale=scale, mean_ref=left.mean(axis=0).tolist(), mean_other=right.mean(axis=0).tolist())
    return result


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def save_frozen_rules(report, path):
    if not report["coverage_complete"]:
        raise ValueError("A partial reference run cannot replace the frozen rules")
    header = {k: report[k] for k in ("suite_sha256", "reference_manifest_sha256")}
    with path.open("w", encoding="utf-8", newline="\n") as out:
        out.write(json.dumps(header)[:-1] + ',\n"rows":[\n')
        for i, row in enumerate(report["rows"]):
            small = {k: v for k, v in row.items() if k != "repeat_measurement"}
            measured = row["repeat_measurement"]
            small["repeat_measurement"] = {"scale": measured["scale"]} if "scale" in measured else {}
            out.write(json.dumps(small, separators=(",", ":")))
            out.write(",\n" if i+1 < len(report["rows"]) else "\n")
        out.write("]}\n")


def freeze(args, suite, records):
    shape = (suite["settings"]["height"], suite["settings"]["width"])
    rows, missing = [], []
    for backend in ("hw", "sw"):
        for scene in suite["scenes"]:
            for frame in suite["settings"]["capture_frames"]:
                for channel in CHANNELS:
                    k = (backend, scene["id"], frame, channel)
                    if any(k+(i,) not in records for i in (1, 2)):
                        missing.append(k)
                        continue
                    a, b = (records[k+(i,)] for i in (1, 2))
                    if a["semantic"] != b["semantic"]:
                        raise ValueError(f"Changing repeat semantics: {k}")
                    regions = dict(scene["rois"])
                    # Measured on UE HW repeat 1 after the camera cut. These rectangles
                    # stay on the white receiver in both door positions.
                    if scene["id"] == "red_wall_door" and frame >= 1:
                        regions["receiver_shadow"] = [146/384, 51/216, 162/384, 63/216]
                        regions["receiver_control"] = [163/384, 6/216, 179/384, 18/216]
                    for roi, rect in regions.items():
                        m = metrics(a, b, rect, shape)
                        metric, floor = METRICS.get(channel, ("p95_rgb_error", 0.05))
                        row = dict(key=k, roi=roi, rect=rect, semantic=a["semantic"], repeat_measurement=m)
                        if metric not in m:
                            row["reference_status"] = "insufficient_reference_support"
                        elif m[metric] > 5 * floor or m["mask_disagreement"] > 0.10:
                            row["reference_status"] = "unstable_between_repeats"
                        else:
                            row.update(metric=metric, tolerance=max(floor, 2*m[metric]),
                                       mask_tolerance=max(0.02, 2*m["mask_disagreement"]), reference_status="frozen")
                        rows.append(row)
    return {"suite_sha256": digest(args.suite), "reference_manifest_sha256": digest(args.reference),
            "coverage_complete": not missing, "missing": missing, "rows": rows}


def evaluate(args, suite, reference):
    frozen = json.loads(args.rules.read_text(encoding="utf-8"))
    if (frozen["suite_sha256"], frozen["reference_manifest_sha256"]) != (digest(args.suite), digest(args.reference)):
        raise ValueError("Reference measurements or suite changed. Generate new rules for that experiment.")
    candidates = inventory(args.candidate)
    shape = (suite["settings"]["height"], suite["settings"]["width"])
    rows = []
    for rule in frozen["rows"]:
        backend, scene, frame, channel = rule["key"]
        for repeat in (1, 2):
            result = dict(key=rule["key"], roi=rule["roi"], candidate_repeat=repeat)
            other = candidates.get((args.candidate_backend, scene, frame, channel, repeat))
            if other is None:
                result["status"] = "missing"
            elif OBSERVABLES.get(other["semantic"], other["semantic"]) != OBSERVABLES.get(rule["semantic"], rule["semantic"]):
                result.update(status="different_semantics", candidate_semantic=other["semantic"])
            elif "tolerance" not in rule:
                result["status"] = rule["reference_status"]
            else:
                m = metrics(reference[(backend, scene, frame, channel, 1)], other, rule["rect"], shape,
                            rule["repeat_measurement"].get("scale"))
                metric = rule["metric"]
                result["measurement"] = m
                result["status"] = ("within" if metric in m and m[metric] <= rule["tolerance"]
                                    and m["mask_disagreement"] <= rule["mask_tolerance"] else "outside")
            rows.append(result)
    return {"candidate_backend": args.candidate_backend, "rows": rows}


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--suite", type=Path, default=Path(__file__).with_name("suite.json"))
    ap.add_argument("--reference", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--candidate", type=Path)
    ap.add_argument("--candidate-backend")
    ap.add_argument("--rules", type=Path)
    ap.add_argument("--save-frozen-rules", type=Path, help="also publish the measured limits without image statistics")
    args = ap.parse_args()
    if any((args.candidate, args.candidate_backend, args.rules)) and not all((args.candidate, args.candidate_backend, args.rules)):
        ap.error("Candidate evaluation needs --candidate, --candidate-backend and --rules together")
    if args.candidate and args.save_frozen_rules:
        ap.error("Only a reference run can publish rules")
    suite = json.loads(args.suite.read_text(encoding="utf-8"))
    ref = inventory(args.reference)
    report = evaluate(args, suite, ref) if args.candidate else freeze(args, suite, ref)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2, allow_nan=False), encoding="utf-8")
    if args.save_frozen_rules:
        save_frozen_rules(report, args.save_frozen_rules)
    if report.get("coverage_complete") is False:
        raise SystemExit("Partial diagnostics written. Required reference pairs are missing.")


if __name__ == "__main__":
    main()
