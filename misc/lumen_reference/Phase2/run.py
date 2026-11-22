"""Acquire the controlled Vulkan sequence on a baseline or modified Godot executable."""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFERRED = [
    "albedo_metallic",
    "normal_roughness",
    "emission_specular",
    "depth",
    "material",
    "instance",
    "instance_properties",
    "velocity",
    "direct",
]
CARDS = ["albedo", "albedo_valid", "normal", "orm", "emission", "depth", "owners", "bounds", "direct_diffuse"]


def capture(exe, output, mode):
    output.mkdir(parents=True, exist_ok=True)
    project = output / "project"
    project.mkdir(exist_ok=True)
    # A template opens the project without running the editor's importer.
    cache = project / ".godot"
    cache.mkdir(exist_ok=True)
    (cache / "global_script_class_cache.cfg").write_text("list=[]\n", encoding="utf-8")
    for name in ("project.godot", "capture.tscn", "capture.gd", "readback.gd"):
        shutil.copyfile(HERE / name, project / name)
    if mode in ("on", "off"):
        with (project / "project.godot").open("a", encoding="utf-8") as f:
            f.write("\nrenderer/lumen/deferred_enabled=" + ("true" if mode == "on" else "false") + "\n")
    spec = {
        "warmup": 72,
        "textures": [["gb_" + name, "lumen_deferred", name] for name in DEFERRED]
        + [["cards_" + name, "lumen_surface_cache", name] for name in CARDS],
    }
    config = output / "config.json"
    config.write_text(json.dumps(spec), encoding="utf-8")
    cmd = [
        str(exe),
        "--path",
        str(project),
        "--rendering-method",
        "forward_plus",
        "--rendering-driver",
        "vulkan",
        "--resolution",
        "320x180",
        "--fixed-fps",
        "30",
        "--single-window",
        "--audio-driver",
        "Dummy",
        "--log-file",
        str(output / "godot.log"),
        "--",
        str(output),
        str(config),
    ]
    startup = None
    if os.name == "nt":
        startup = subprocess.STARTUPINFO()
        startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    (output / "command.json").write_text(json.dumps(cmd, indent=2), encoding="utf-8")
    with (output / "console.log").open("wb") as console:
        subprocess.run(cmd, stdout=console, stderr=subprocess.STDOUT, check=True, timeout=300, startupinfo=startup)
    result = json.loads((output / "run.json").read_text(encoding="utf-8"))
    log = (output / "godot.log").read_text(encoding="utf-8", errors="replace")
    errors = [line for line in log.splitlines() if "ERROR:" in line]
    if errors or "Vulkan validation error" in log:
        raise ValueError(f"Capture logged errors: {output}: {errors[:3]}")
    if (
        len(result["frames"]) != (14 if mode == "on" else 11)
        or result["setting"] != (mode == "on")
        or result["driver"] != "vulkan"
        or result["method"] != "forward_plus"
        or "7900 XTX" not in result["adapter"]
    ):
        raise ValueError(f"Unexpected runtime: {result}")
    with exe.open("rb") as stream:
        binary_hash = hashlib.file_digest(stream, "sha256").hexdigest()
    (output / "executable.json").write_text(
        json.dumps({"path": str(exe), "sha256": binary_hash}, indent=2), encoding="utf-8"
    )
    print(mode, result["adapter"], result["version"]["string"], list(result["frames"]["initial"]))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--engine", type=Path, required=True)
    cli.add_argument("--output", type=Path, required=True)
    cli.add_argument("--mode", choices=("default", "off", "on"), required=True)
    args = cli.parse_args()
    capture(args.engine.resolve(strict=True), args.output.resolve(), args.mode)
