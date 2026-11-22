"""Replay the unmodified Phase 1 Vulkan project with the new default executable."""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
from pathlib import Path

import numpy as np


def compare_buffer(a, b, actual, opaque):
    if a.shape != actual.shape or b.shape != actual.shape or not np.isfinite(actual).all():
        raise ValueError("Invalid HDR readback")
    delta = np.abs(actual - a)
    noise = np.abs(b - a)
    scale = max(0.01, float(np.percentile(np.abs(a), 95)))
    p999, noise_p999 = (float(np.percentile(x, 99.9)) for x in (delta, noise))
    # The sampled lighting fields include temporal SDFGI and SSR. One unstable
    # texel is recorded in max(), separately from the distribution criterion.
    geometry_matches = not opaque or np.array_equal(actual.reshape(5, 216, 384, 4)[2], a.reshape(5, 216, 384, 4)[2])
    return dict(
        identical=bool(np.array_equal(a, actual)),
        geometry_matches=geometry_matches,
        mae=float(delta.mean()),
        max=float(delta.max()),
        p999=p999,
        reference_mae=float(noise.mean()),
        reference_max=float(noise.max()),
        reference_p999=noise_p999,
        scale=scale,
        within_repeat_band=bool(
            geometry_matches
            and delta.mean() <= max(2 * noise.mean(), scale * 0.0005)
            and p999 <= max(2 * noise_p999, scale * 0.005)
        ),
    )


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--engine", type=Path, required=True)
    cli.add_argument("--baseline", type=Path, required=True)
    cli.add_argument("--output", type=Path, required=True)
    cli.add_argument("--scene", help="Replay just one Phase 1 scene by its suite ID.")
    args = cli.parse_args()
    phase1 = Path(__file__).resolve().parent.parent / "Phase1"
    suite = json.loads((phase1 / "suite.json").read_text(encoding="utf-8"))
    scenes = [s for s in suite["scenes"] if args.scene is None or s["id"] == args.scene]
    if not scenes:
        cli.error(f"Unknown scene: {args.scene}")
    out = args.output.resolve()
    project = out / "project"
    shutil.copytree(
        phase1 / "godot", project, dirs_exist_ok=True, ignore=shutil.ignore_patterns(".godot", "__pycache__")
    )
    cache = project / ".godot"
    cache.mkdir(exist_ok=True)
    (cache / "global_script_class_cache.cfg").write_text("list=[]\n", encoding="utf-8")
    executable = args.engine.resolve(strict=True)
    with executable.open("rb") as binary:
        sha256 = hashlib.file_digest(binary, "sha256").hexdigest()
    results = []
    startup = None
    if os.name == "nt":
        startup = subprocess.STARTUPINFO()
        startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    for scene in scenes:
        name = scene["id"]
        dest = out / name
        dest.mkdir(parents=True, exist_ok=True)
        cmd = [
            str(executable),
            "--path",
            str(project),
            "--rendering-method",
            "forward_plus",
            "--rendering-driver",
            "vulkan",
            "--resolution",
            "384x216",
            "--fixed-fps",
            "30",
            "--single-window",
            "--audio-driver",
            "Dummy",
            "--log-file",
            str(dest / "godot.log"),
            "--",
            str(phase1 / "suite.json"),
            name,
            "full",
            str(dest),
        ]
        (dest / "command.json").write_text(json.dumps(cmd, indent=2), encoding="utf-8")
        with (dest / "console.log").open("wb") as console:
            subprocess.run(cmd, stdout=console, stderr=subprocess.STDOUT, check=True, timeout=300, startupinfo=startup)
        log = (dest / "godot.log").read_text(encoding="utf-8", errors="replace")
        errors = [s for s in log.splitlines() if "ERROR:" in s]
        if errors:
            raise ValueError(f"Native errors during {name}: {errors[:3]}")
        meta = json.loads((dest / "run.json").read_text(encoding="utf-8"))
        if meta["driver"] != "vulkan" or meta["adapter"] != "AMD Radeon RX 7900 XTX":
            raise ValueError(f"Unexpected renderer: {meta}")
        for frame in suite["settings"]["capture_frames"]:
            for suffix in ("opaque", "final"):
                filename = f"f{frame:03d}-{suffix}.f32"
                a, b = [
                    np.fromfile(args.baseline / name / repeat / "full" / filename, "<f4") for repeat in ("r1", "r2")
                ]
                actual = np.fromfile(dest / filename, "<f4")
                results.append(
                    dict(scene=name, frame=frame, buffer=suffix, **compare_buffer(a, b, actual, suffix == "opaque"))
                )
    ok = all(row["within_repeat_band"] for row in results)
    (out / "comparison.json").write_text(
        json.dumps({"passed": ok, "executable": str(executable), "sha256": sha256, "buffers": results}, indent=2),
        encoding="utf-8",
    )
    print(len(results), "buffers;", sum(r["identical"] for r in results), "bit identical;", ok, flush=True)
    if not ok:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
