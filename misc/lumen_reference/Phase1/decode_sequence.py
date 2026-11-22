"""Decode the measured main-view UE frames and preserve their source-pass provenance."""
import argparse
import hashlib
import json
from pathlib import Path

from ue_decode import decode


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("frames", type=Path)
    cli.add_argument("output", type=Path)
    args = cli.parse_args()
    suite = Path(__file__).with_name("suite.json")
    sha = hashlib.sha256(suite.read_bytes()).hexdigest()
    cfg = json.loads(suite.read_text(encoding="utf-8"))
    shape = tuple(cfg["settings"][axis] for axis in ("height", "width"))
    args.output.mkdir(parents=True, exist_ok=True)
    seen = set()
    result, issues = [], []
    for line in args.frames.read_text(encoding="utf-8").splitlines():
        row = json.loads(line)
        if row["suite_sha256"] != sha:
            raise ValueError("Inputs reference a different scene suite")
        key = (row["scene"], row["backend"], row["repeat"], row["frame"])
        if key in seen:
            raise ValueError(f"Duplicate {key}")
        seen.add(key)
        out = args.output / key[0] / key[1] / f"r{key[2]}" / f"f{key[3]:03d}"
        try:
            layers = decode(Path(row["dump"]), out, row["near_m"], row["pre_exposure"], shape, row["frame_index"])
            for name, layer in layers.items():
                path = Path(layer["path"])
                result.append(dict(row, **layer, channel=name, sha256=hashlib.sha256(path.read_bytes()).hexdigest()))
            absent = set(("direct", "diffuse_indirect", "reflection", "depth", "normal", "final")) - layers.keys()
            if absent:
                issues.append([key, "Missing " + ", ".join(sorted(absent))])
        except (OSError, ValueError, IndexError, KeyError) as exc:
            issues.append([key, str(exc)])
    (args.output / "decode-issues.json").write_text(json.dumps(issues, indent=2), encoding="utf-8")
    temp = args.output / "index.tmp"
    temp.write_text("".join(json.dumps(row) + "\n" for row in result), encoding="utf-8")
    temp.replace(args.output / "index.jsonl")
    print(f"{len(seen)} frames, {len(result)} channel images, {len(issues)} issues")
    if issues:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
