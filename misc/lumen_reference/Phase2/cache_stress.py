"""Run the Vulkan surface-cache lifecycle test. Use python cache_stress.py ENGINE OUTPUT."""

import argparse
import hashlib
import json
import subprocess
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    engine = args.engine.resolve(strict=True)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    project = output / "project"
    project.mkdir(exist_ok=True)
    # The debug template loads the editor-generated class list. The fixture has no global script classes.
    imports = project / ".godot"
    imports.mkdir(exist_ok=True)
    (imports / "global_script_class_cache.cfg").write_text("list=[]\n", encoding="utf-8")
    here = Path(__file__).resolve().parent
    for name in ("cache_stress.gd", "cache_stress.tscn"):
        (project / name).write_bytes((here / name).read_bytes())
    config = (
        (here / "project.godot").read_text(encoding="utf-8").replace("res://capture.tscn", "res://cache_stress.tscn")
    )
    config += (
        '\nrenderer/lumen/deferred_enabled=true\n\n[physics]\n2d/physics_engine="Dummy"\n3d/physics_engine="Dummy"\n'
    )
    (project / "project.godot").write_text(config, encoding="utf-8")
    result = output / "result.json"
    result.unlink(missing_ok=True)
    command = [
        str(engine),
        "--path",
        str(project),
        "--rendering-driver",
        "vulkan",
        "--rendering-method",
        "forward_plus",
        "--resolution",
        "160x90",
        "--fixed-fps",
        "30",
        "--single-window",
        "--audio-driver",
        "Dummy",
        "--log-file",
        str(output / "godot.log"),
        "--",
        str(result),
    ]
    with engine.open("rb") as exe:
        digest = hashlib.file_digest(exe, "sha256").hexdigest()
    (output / "command.json").write_text(json.dumps({"command": command, "sha256": digest}, indent=2), encoding="utf-8")
    startup = subprocess.STARTUPINFO()
    startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    with (output / "console.log").open("wb") as log:
        proc = subprocess.run(
            command, stdout=log, stderr=subprocess.STDOUT, startupinfo=startup, timeout=240, check=False
        )
    if result.exists():
        print(result.read_text(encoding="utf-8"))
    errors = any(
        line.startswith(("ERROR:", "SCRIPT ERROR:"))
        for line in (output / "console.log").read_text(encoding="utf-8", errors="replace").splitlines()
    )
    if proc.returncode or not result.exists() or errors:
        raise SystemExit(f"Surface cache test failed (exit {proc.returncode}); see {output / 'godot.log'}")


if __name__ == "__main__":
    main()
