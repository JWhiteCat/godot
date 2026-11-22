"""Replay the shared suite through the D3D12 SM6 reference editor and index RDG frames."""

import argparse
import csv
import hashlib
import itertools
import json
import os
import subprocess
from pathlib import Path


HERE = Path(__file__).resolve().parent
PROJECT = HERE.parents[1] / "LumenReference.uproject"


def objects(path):
    data = path.read_text(encoding="utf-8-sig").strip()
    decoder = json.JSONDecoder()
    index = 0
    while index < len(data):
        obj, index = decoder.raw_decode(data, index)
        yield obj
        while index < len(data) and data[index].isspace():
            index += 1


def checked_frames(out, config):
    replay = json.loads((out / "replay.json").read_text(encoding="utf-8"))
    if not replay.get("done") or replay.get("error"):
        raise RuntimeError(str(replay.get("error", "Replay stopped early")))
    frames = []
    for entry in replay["dumps"]:
        dump = Path(entry["path"])
        if (dump / "Base/Status.txt").read_text(encoding="utf-8-sig").strip() != "ok":
            raise RuntimeError(f"Incomplete dump {dump}")
        passes = list(objects(dump / "Base/Passes.json"))
        frame_groups = {}
        for p in passes:
            scopes = [s for s in p["ParentEventScopes"] if s.startswith("Frame ")]
            if scopes:
                frame_groups.setdefault(scopes[-1], []).append(p)
        if len(frame_groups) != entry["count"]:
            raise RuntimeError(f"Unexpected RDG frame groups at {dump}: {list(frame_groups)}")
        infos = json.loads((dump / "Base/Infos.json").read_text(encoding="utf-8-sig"))
        if infos["RHI"] != "D3D12" or infos["RHIMaxFeatureLevel"] != "SM6" or "7900 XTX" not in infos["GPUDeviceDescription"]:
            raise RuntimeError(f"Unexpected device at {dump}")
        descs = list(objects(dump / "Base/ResourceDescs.json"))
        with (dump / "Base/ConsoleVariables.csv").open(encoding="utf-8-sig", newline="") as stream:
            cvars = {row[0]: row[-1] for row in csv.reader(stream) if len(row) >= 4}
        for name, expected in {"r.EyeAdaptation.PreExposureOverride": 1,
                               "r.Lumen.HardwareRayTracing": int(config["backend"] == "hw"),
                               "r.ScreenPercentage": 100, "r.AntiAliasingMethod": 0}.items():
            if float(cvars[name]) != expected:
                raise RuntimeError(f"Unexpected {name}={cvars[name]} at {dump}")
        for i, (scope, ps) in enumerate(frame_groups.items()):
            expected_frame = entry["engine_frame_before"] + 1 + i
            if not scope.startswith(f"Frame {expected_frame} "):
                raise RuntimeError(f"RDG frame and replay clock differ: {scope}, expected {expected_frame}")
            names = [p["EventName"] for p in ps]
            if not all(any(part in name for name in names) for part in ["BasePass", "DiffuseIndirectComposite", "Tonemap"]):
                raise RuntimeError(f"Missing required pass at {dump}: {names}")
            gather = sorted({p["EventName"] for p in ps if "LumenScreenProbeGather" in p["ParentEventScopes"]
                             and (p["EventName"].startswith("TraceMeshSDFs(")
                                  or p["EventName"].startswith("HardwareRayTracingCS "))})
            expected = "HardwareRayTracingCS " if config["backend"] == "hw" else "TraceMeshSDFs("
            if not config.get("special") and (not gather or not all(name.startswith(expected) for name in gather)):
                raise RuntimeError(f"Unexpected screen-probe backend in frame {scope}: {gather}")
            if not any(d["Name"] == "SceneColor" and d.get("ExtentX") == config["settings"]["width"]
                       and d.get("ExtentY") == config["settings"]["height"] for d in descs):
                raise RuntimeError(f"Unexpected scene color extent at {dump}")
            frames.append({"engine": "ue", "backend": config["backend"], "repeat": config["repeat"],
                           "scene": config["scene"]["id"], "frame": entry["frame"] + i,
                           "dump": str(dump), "frame_index": i, "frame_scope": scope,
                           "near_m": 0.1, "pre_exposure": 1.0, "gather_dispatches": gather,
                           "suite_sha256": config["suite_sha256"]})
    if [r["frame"] for r in frames] != config["settings"]["capture_frames"]:
        raise RuntimeError(f"Incomplete sequence at {out}")
    return frames


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--engine", type=Path, default=Path("D:/files/GitHub/UnrealEngine"))
    cli.add_argument("--output", required=True, type=Path)
    cli.add_argument("--scene", action="append")
    cli.add_argument("--backend", action="append", choices=["hw", "sw"])
    cli.add_argument("--repeat", action="append", type=int)
    cli.add_argument("--special", action="store_true", help="Use separately generated special maps")
    cli.add_argument("--emitter", choices=("signal", "absent"), help="Run the matched emissive deletion diagnostic")
    cli.add_argument("--zen", type=Path, default=Path("D:/LumenReferenceBuild/ZenData"))
    args = cli.parse_args()
    suite_file = HERE.parent / "suite.json"
    suite = json.loads(suite_file.read_text(encoding="utf-8"))
    exe = args.engine / "Engine/Binaries/Win64/UnrealEditor.exe"
    output = args.output.resolve()
    output.mkdir(exist_ok=True, parents=True)
    settings = suite["settings"]
    scenes = {scene["id"]: scene for scene in suite["scenes"]}
    suite_hash = hashlib.sha256(suite_file.read_bytes()).hexdigest()
    if args.emitter:
        if args.special or (args.scene and args.scene != ["emissive_room"]):
            cli.error("--emitter uses the primary emissive_room map")
        args.scene = ["emissive_room"]
        settings = dict(settings, capture_frames=[0, 1, 4, 12, 31, 32, 33, 40, 48, 64, 96, 128, 192, 256])
    for scene_id, backend, repeat in itertools.product(args.scene or scenes, args.backend or ["hw", "sw"],
                                                       args.repeat or range(1, settings["repetitions"] + 1)):
        out = output / (scene_id + ("_special" if args.special else "")) / backend / f"r{repeat}"
        out.mkdir(exist_ok=True, parents=True)
        extra = ["r.LumenScene.FarField 1"] if args.special and scene_id == "terrain_far_field" else []
        config = {"scene": scenes[scene_id], "settings": settings, "suite_sha256": suite_hash,
                  "backend": backend, "repeat": repeat, "extra_cvars": extra, "special": args.special}
        if args.emitter:
            config.update(emitter=args.emitter, initial_light_intensities={"sun": 0},
                          initial_hidden_actors=["emissive_panel"] if args.emitter == "absent" else [])
        config_path = out / "config.json"
        if config_path.exists() and json.loads(config_path.read_text(encoding="utf-8")) != config:
            raise RuntimeError(f"Choose a new output directory for the changed configuration: {out}")
        config_path.write_text(json.dumps(config, indent=2), encoding="utf-8")
        if not (out / "frames.json").exists():
            map_name = "/Game/Phase1Generated/" + scene_id + ("_special" if args.special else "")
            argv = [str(exe), str(PROJECT), map_name, "-game", "-d3d12", "-sm6", "-ForceEnablePython", "-RenderOffscreen",
                    "-windowed", f'-ResX={settings["width"]}', f'-ResY={settings["height"]}', "-NoSplash", "-unattended",
                    "-nosound", "-culture=en", "-benchmark", f'-fps={settings["fps"]}', "-benchmarkseconds=45",
                    "-UseFixedTimeStep", "-FixedSeed"]
            command = subprocess.list2cmdline(argv) + f' -abslog="{out / "editor.log"}" -ExecCmds="py {HERE / "replay.py"}"'
            env = dict(os.environ, PHASE1_REPLAY=str(out), **{"UE-ZenDataPath": str(args.zen)})
            print("Capturing", out, flush=True)
            subprocess.run(command, cwd=exe.parent, env=env, timeout=1800, check=True, creationflags=subprocess.CREATE_NO_WINDOW)
        rows = checked_frames(out, config)
        (out / "frames.json").write_text(json.dumps(rows, indent=2), encoding="utf-8")
        inventories = sorted(output.glob("*/*/r*/frames.json"))
        merged = [row for path in inventories for row in json.loads(path.read_text(encoding="utf-8"))]
        tmp = output / "frames.tmp"
        tmp.write_text("".join(json.dumps(row) + "\n" for row in merged), encoding="utf-8")
        tmp.replace(output / "frames.jsonl")
        print("Validated", len(merged), "frames", flush=True)


if __name__ == "__main__":
    main()
