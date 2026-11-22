"""Check recorded Godot axial depth against the scheduled opaque box faces."""

import argparse
import json
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from geometry import primary_hits


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("index", type=Path)
    cli.add_argument("--suite", type=Path, default=Path(__file__).resolve().parents[1] / "suite.json")
    args = cli.parse_args()
    suite = json.loads(args.suite.read_text(encoding="utf-8"))
    rows = [json.loads(line) for line in args.index.read_text(encoding="utf-8").splitlines()]
    result = []
    for scene in suite["scenes"]:
        for frame in suite["settings"]["capture_frames"]:
            expected, labels, ids = primary_hits(suite, scene, frame)
            box_ids = [ids.index(obj["id"]) for obj in scene["objects"] if obj["shape"] == "box"]
            mask = np.isin(labels, box_ids)
            for row in rows:
                if (row["scene"], row["frame"], row["channel"]) != (scene["id"], frame, "depth"):
                    continue
                actual = np.load(row["path"], allow_pickle=False)
                error = np.abs(actual[mask] - expected[mask])
                result.append({"scene": row["scene"], "frame": frame, "repeat": row["repeat"],
                               "tested_box_pixels": len(error), "median_m": float(np.median(error)),
                               "p95_m": float(np.quantile(error, 0.95))})
    if len(result) != len(suite["scenes"]) * len(suite["settings"]["capture_frames"]) * suite["settings"]["repetitions"]:
        raise ValueError("Incomplete depth sequence")
    print(json.dumps(result, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
