"""Capture the fixed Godot Windows Vulkan baseline. Requires NumPy."""

import argparse
import hashlib
import json
import os
import subprocess
from pathlib import Path

import numpy as np


COMMIT = "c230cbeb6c3f4032055c7520db1747103157ebe1"
PROJECT = Path(__file__).resolve().parent
SEMANTICS = {
    "direct": "opaque_direct_diffuse_plus_specular_control_difference",
    "diffuse_indirect": "sdfgi_ambient_pre_material_times_coverage",
    "reflection": "sdfgi_reflection_pre_material_times_coverage",
    "depth": "linear_view_depth_m_zero_background",
    "normal": "world_normal_godot_xyz_zero_background",
    "final": "linear_scene_color_post_transparent_pre_tonemap",
}


def capture_profile(exe, suite_file, scene, profile, folder, settings):
    folder.mkdir(parents=True, exist_ok=True)
    log = folder / "engine.log"
    cmd = [str(exe), "--path", str(PROJECT), "--rendering-method", "forward_plus",
           "--rendering-driver", "vulkan", "--resolution", f"{settings['width']}x{settings['height']}",
           "--fixed-fps", str(settings["fps"]), "--single-window", "--audio-driver", "Dummy",
           "--log-file", str(log), "--", str(suite_file), scene, profile, str(folder)]
    (folder / "command.json").write_text(json.dumps(cmd, indent=2), encoding="utf-8")
    startup = None
    if os.name == "nt":
        startup = subprocess.STARTUPINFO()
        startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    with (folder / "console.log").open("wb") as console:
        subprocess.run(cmd, check=True, timeout=600, stdout=console,
                       stderr=subprocess.STDOUT, startupinfo=startup)
    metadata = json.loads((folder / "run.json").read_text(encoding="utf-8"))
    if (metadata["version"]["hash"] != COMMIT or metadata["adapter"] != "AMD Radeon RX 7900 XTX"
            or metadata["driver"] != "vulkan" or metadata["method"] != "forward_plus"
            or metadata["scene"] != scene or metadata["profile"] != profile
            or metadata["warmup_frames"] != settings["warmup_frames"]
            or metadata["capture_frames"] != settings["capture_frames"]):
        raise ValueError(f"Unexpected run configuration: {folder}")
    if "SCRIPT ERROR:" in log.read_text(encoding="utf-8", errors="replace"):
        raise ValueError(f"Script error: {log}")


def read_layers(path, settings, count):
    pixels = np.fromfile(path, dtype="<f4").reshape(count, settings["height"], settings["width"], 4)
    if not np.isfinite(pixels).all():
        raise ValueError(f"Non-finite pixels in {path}")
    return pixels


def collect(base, scene, repeat, settings):
    frames = settings["capture_frames"]
    for frame in frames:
        name = f"f{frame:03d}"
        opaque = f"{name}-opaque.f32"
        full = read_layers(base / "full" / opaque, settings, 5)
        control = read_layers(base / "control" / opaque, settings, 2)[:, :, :, :3]
        unlit = read_layers(base / "unlit" / opaque, settings, 2)[:, :, :, :3]
        geometry, ambient, reflection = full[2:]
        final = read_layers(base / "full" / f"{name}-final.f32", settings, 1)[0, :, :, :3]
        if not np.any(geometry[:, :, 3] > 0) or not np.any(final > 0):
            raise ValueError(f"Missing visible geometry or black beauty in {base}/{name}")
        channels = {
            "direct": (control - unlit).sum(axis=0),
            "diffuse_indirect": ambient[:, :, :3] * ambient[:, :, 3:4],
            "reflection": reflection[:, :, :3] * reflection[:, :, 3:4],
            "depth": geometry[:, :, 3], "normal": geometry[:, :, :3], "final": final,
        }
        for channel, pixels in channels.items():
            dest = base / f"{name}-{channel}.npy"
            np.save(dest, np.ascontiguousarray(pixels), allow_pickle=False)
            yield {"engine": "godot", "backend": "vulkan_sdfgi", "scene": scene, "repeat": repeat,
                   "frame": frame, "channel": channel, "path": str(dest), "semantic": SEMANTICS[channel],
                   "units": {"depth": "m", "normal": "unit_vector"}.get(channel, "scene_linear_rgb"),
                   "shape": list(pixels.shape), "dtype": "float32", "sha256": sha256(dest),
                   "min": float(pixels.min()),
                   "max": float(pixels.max()), "mean": float(np.mean(pixels, dtype=np.float64))}


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--engine", type=Path, required=True)
    cli.add_argument("--suite", type=Path, default=PROJECT.parent / "suite.json")
    cli.add_argument("--output", type=Path, required=True)
    args = cli.parse_args()
    suite_file, root = args.suite.resolve(), args.output.resolve()
    exe = args.engine.resolve(strict=True)
    suite = json.loads(suite_file.read_text(encoding="utf-8"))
    settings = suite["settings"]
    root.mkdir(parents=True, exist_ok=True)
    fingerprint = {"godot_commit": COMMIT, "binary": str(exe), "binary_sha256": sha256(exe),
                   "suite_sha256": sha256(suite_file), "project_sha256": {
                       p.name: sha256(p) for p in [PROJECT / "project.godot", PROJECT / "capture.tscn",
                           PROJECT / "capture.gd", PROJECT / "readback.gd", PROJECT / "readback.glsl.txt",
                           Path(__file__).resolve()]}}
    signature = root / "capture-config.json"
    if signature.exists() and fingerprint != json.loads(signature.read_text(encoding="utf-8")):
        raise ValueError(f"Configuration differs from {signature}. Select a fresh output folder.")
    signature.write_text(json.dumps(fingerprint, indent=2), encoding="utf-8")
    all_rows = []
    for scene in suite["scenes"]:
        for repeat in range(1, settings["repetitions"] + 1):
            base = root / scene["id"] / f"r{repeat}"
            marker = base / "complete.json"
            if marker.is_file():
                rows = json.loads(marker.read_text(encoding="utf-8"))
                if (len(rows) != len(settings["capture_frames"]) * len(SEMANTICS)
                        or not all(Path(row["path"]).is_file() and sha256(Path(row["path"])) == row["sha256"]
                                   for row in rows)):
                    raise ValueError(f"Incomplete prior capture: {marker}")
            else:
                for profile in ("full", "control", "unlit"):
                    print(f"{scene['id']} repeat {repeat}: {profile}", flush=True)
                    capture_profile(exe, suite_file, scene["id"], profile, base / profile, settings)
                rows = list(collect(base, scene["id"], repeat, settings))
                pending = marker.with_suffix(".partial")
                pending.write_text(json.dumps(rows, indent=2), encoding="utf-8")
                pending.replace(marker)
            all_rows.extend(rows)
            tmp = root / "index.partial"
            tmp.write_text("".join(json.dumps(row) + "\n" for row in all_rows), encoding="utf-8")
            tmp.replace(root / "index.jsonl")
    print(f"{len(all_rows)} channel images in {root}", flush=True)


if __name__ == "__main__":
    main()
