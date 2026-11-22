"""Verify editor startup and capture both Lumen tracing paths on Win64 Development."""

import argparse
import csv
import json
import math
import os
import re
import subprocess
import sys
from datetime import datetime
from pathlib import Path


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def check_receipt(path, name, kind, engine, project, products):
    data = read_json(path)
    expected = {"TargetName": name, "TargetType": kind, "Platform": "Win64", "Configuration": "Development"}
    for key, value in expected.items():
        if data.get(key) != value:
            raise ValueError(f"{path}: expected {key}={value}, found {data.get(key)!r}")
    version = data["Version"]
    if [version[k] for k in ("MajorVersion", "MinorVersion", "PatchVersion")] != [5, 8, 4]:
        raise ValueError(f"{path}: expected UE 5.8.4")

    def expand(value):
        file = Path(value.replace("$(EngineDir)", str(engine)).replace("$(ProjectDir)", str(project)))
        if not file.is_absolute():
            raise ValueError(f"{path}: unresolved receipt path {value}")
        return file

    launch = expand(data["Launch"])
    binaries = set()
    for item in data["BuildProducts"]:
        file = expand(item["Path"])
        if item["Type"] in ("Executable", "DynamicLibrary"):
            binaries.add(file)
            if not file.is_file():
                raise FileNotFoundError(file)
        if file.is_file():
            products[file] = file.stat().st_size
    if launch not in binaries:
        raise ValueError(f"{path}: launch executable absent from binary products")
    return launch, {"receipt": str(path), "launch": str(launch), "binary_count": len(binaries)}


def gather_passes(path):
    # UE appends pretty-printed JSON objects without delimiters to Base/Passes.json.
    contents = path.read_text(encoding="utf-8-sig")
    decoder = json.JSONDecoder()
    offset = 0
    names = set()
    while offset < len(contents):
        if contents[offset].isspace():
            offset += 1
            continue
        entry, offset = decoder.raw_decode(contents, offset)
        if any("LumenScreenProbeGather" in scope for scope in entry["ParentEventScopes"]):
            names.add(entry["EventName"])
    return sorted(names)


def read_editor_evidence(log):
    lines = log.read_text(encoding="utf-8-sig", errors="replace").splitlines()
    mounted = set()
    persistent_maps = []
    for index, line in enumerate(lines):
        mount = re.search(r"\bLogPluginManager:\s+(?:(?:Log|Display):\s+)?Mounting \S+ plugin (\S+)\s*$", line)
        if mount:
            mounted.add(mount[1])
        # LOGOUTSTATLEVELS prints the current world's persistent package first.
        if re.search(r"(?:^|[\]:]\s*)Levels:\s*$", line) and index + 1 < len(lines):
            package = re.search(r"(?:^|[\]\s:])(?:->\s+)?(/\S+)\s*$", lines[index + 1])
            if package:
                persistent_maps.append(package[1])
    return {
        "startup_log": next((line for line in lines if "LogUnrealEdMisc: Total Editor Startup Time, took " in line), None),
        "d3d12_sm6_log": next((line for line in lines if re.search(
            r"LogD3D12RHI:\s+(?:Display:\s+)?Creating D3D12 RHI with Max Feature Level SM6\b", line)), None),
        "persistent_maps": persistent_maps,
        "mounted_plugins": sorted(mounted),
        "shutdown_log": next((line for line in lines if
            "LogCore: Engine exit requested (reason: UUnrealEdEngine::CloseEditor())" in line), None),
    }


def run_editor(executable, project, out, args, result):
    out.mkdir()
    log = out / "editor.log"
    console = out / "console.log"
    basic = [str(executable), str(project), args.map, "-unattended", "-nosplash",
             "-nosound", "-RenderOffscreen", "-d3d12", "-sm6", "-stdout", "-FullStdOutLogOutput"]
    command = subprocess.list2cmdline(basic) + f' -abslog="{log}" -ExecCmds="LOGOUTSTATLEVELS,QUIT_EDITOR"'
    result.update(command=command, log=str(log), console_log=str(console), exit_code=None)
    try:
        with console.open("wb") as output:
            proc = subprocess.run(command, shell=False, cwd=executable.parent, stdout=output,
                                  stderr=subprocess.STDOUT, creationflags=subprocess.CREATE_NO_WINDOW,
                                  timeout=args.timeout_seconds)
        result["exit_code"] = proc.returncode
    finally:
        if log.is_file():
            result.update(read_editor_evidence(log))
    if result["exit_code"] != 0 or not log.is_file():
        raise RuntimeError(f"editor startup exited with {result['exit_code']}; see {out}")
    if not result["startup_log"] or not result["shutdown_log"] or not result["d3d12_sm6_log"]:
        raise ValueError("expected editor initialization, D3D12 SM6 creation and editor shutdown in the log")
    if args.map not in result["persistent_maps"]:
        raise ValueError(f"active editor world did not report the requested map {args.map}")
    if "HairStrands" not in result["mounted_plugins"]:
        raise ValueError("editor startup did not report mounting HairStrands")


def run_mode(mode, executable, project, out, args, result):
    out.mkdir()
    log = out / "editor.log"
    hardware = int(mode == "hardware")
    setting = "r.Lumen.HardwareRayTracing"
    commands = [
        "sg.GlobalIlluminationQuality 3", "sg.ReflectionQuality 3", f"{setting} {hardware}",
        "r.Lumen.TraceMeshSDFs 1", "r.Lumen.ScreenProbeGather.TraceMeshSDFs 1",
        "Editor.AsyncAssetCompilationFinishAll",
        "r.DumpGPU.Texture 0", "r.DumpGPU.Buffer 0", "r.DumpGPU.PassParameters 0",
        "r.DumpGPU.Upload 0", "r.DumpGPU.Explore 0", "r.DumpGPU.ConsoleVariables 1",
        f"r.DumpGPU.FrameDelay {args.warmup_frames}", "DumpGPU -oneframe -noexplorer",
    ]
    # The game viewport runs in the editor executable with uncooked content and an active RHI.
    basic = [str(executable), str(project), args.map, "-game", "-unattended", "-nosplash",
             "-nosound", "-RenderOffscreen", "-d3d12", "-sm6", "-windowed", "-ResX=960",
             "-ResY=540", "-benchmark", "-fps=30", f"-benchmarkseconds={math.ceil((args.warmup_frames + 180) / 30)}"]
    command = subprocess.list2cmdline(basic) + f' -abslog="{log}" -ExecCmds="{",".join(commands)}"'
    env = dict(os.environ, **{"UE-DumpGPUPath": str(out)})
    result.update(requested_hwrt=hardware, log=str(log), command=command)
    # A wall-clock timeout covers hangs before the engine frame counter starts.
    proc = subprocess.run(command, shell=False, env=env, cwd=executable.parent,
                          creationflags=subprocess.CREATE_NO_WINDOW, timeout=args.timeout_seconds)
    result["exit_code"] = proc.returncode
    if proc.returncode != 0:
        raise RuntimeError(f"editor exited with {proc.returncode}; see {log}")
    dumps = list(out.glob("*/Base/Passes.json"))
    if len(dumps) != 1:
        raise ValueError(f"expected one fresh GPU capture in {out}, found {len(dumps)}")
    base = dumps[0].parent
    info = read_json(base / "Infos.json")
    result["dump"] = str(base)
    result["rhi"] = info["RHI"]
    result["feature_level"] = info["RHIMaxFeatureLevel"]
    result["gpu"] = info["GPUDeviceDescription"]
    if (base / "Status.txt").read_text(encoding="utf-8-sig").strip() != "ok":
        raise ValueError("GPU capture did not finish")
    if info["RHI"].upper() != "D3D12" or info["RHIMaxFeatureLevel"].upper() != "SM6":
        raise ValueError("capture did not use D3D12 SM6")
    if args.expected_adapter and args.expected_adapter.casefold() not in result["gpu"].casefold():
        raise ValueError(f"expected adapter containing {args.expected_adapter!r}, captured {result['gpu']!r}")
    with (base / "ConsoleVariables.csv").open(encoding="latin-1", newline="") as stream:
        values = {row["CVar"]: row["Value"] for row in csv.DictReader(stream)}
    result["captured_cvars"] = {k: values.get(k) for k in (
        setting, "r.GenerateMeshDistanceFields", "r.RayTracing", "r.DynamicGlobalIlluminationMethod",
        "r.ReflectionMethod", "r.Lumen.TraceMeshSDFs", "r.Lumen.TraceMeshSDFs.Allow",
        "r.Lumen.ScreenProbeGather.TraceMeshSDFs", "r.Lumen.ScreenProbeGather.HardwareRayTracing")}
    names = gather_passes(dumps[0])
    mesh = [name for name in names if "TraceMeshSDFs(" in name]
    hw = [name for name in names if re.search(r"\bHardwareRayTracing(?:CS|RGS)\s", name)]
    result["mesh_sdf_passes"] = mesh
    result["hardware_dispatches"] = hw
    log_text = log.read_text(encoding="utf-8-sig", errors="replace")
    result["dxr_support_log"] = [line for line in log_text.splitlines() if
        "D3D12 ray tracing tier 1.1 and bindless resources are supported" in line]
    if values.get(setting) != str(hardware):
        raise ValueError(f"{setting} was not applied")
    # The global SDF/radiance-cache pass is emitted for both modes, so its name is insufficient.
    if not ((hardware and hw and not mesh) or (not hardware and mesh and not hw)):
        raise ValueError("screen-probe dispatch evidence missing or inconsistent; inspect map coverage and GPU capture")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--engine-root", type=Path, required=True, help="checkout directory containing Engine/")
    cli.add_argument("--project", type=Path, default=Path(__file__).resolve().parents[1] / "LumenReference.uproject")
    cli.add_argument("--evidence-root", type=Path, default=Path("F:/LumenReferenceBuild/Evidence"))
    cli.add_argument("--map", default="/Engine/Maps/Templates/Template_Default")
    cli.add_argument("--expected-adapter", help="require this substring in the GPU name of both frame captures")
    cli.add_argument("--warmup-frames", type=int, default=240)
    cli.add_argument("--timeout-seconds", type=int, default=3600)
    args = cli.parse_args()
    if os.name != "nt" or args.warmup_frames < 1 or args.timeout_seconds < 1:
        cli.error("requires Windows and positive warmup/timeout values")
    project = args.project.resolve(strict=True)
    engine = (args.engine_root.resolve(strict=True) / "Engine").resolve(strict=True)
    root = args.evidence_root.resolve() / datetime.now().strftime("editor-%Y%m%d-%H%M%S-%f")
    root.mkdir(parents=True)
    report = {"project": str(project), "engine": str(engine), "map": args.map, "expected_adapter": args.expected_adapter,
              "receipts": {}, "runs": {}}
    try:
        products = {}
        target = project.stem + "Editor"
        for name, directory, kind in [(target, project.parent, "Editor"), ("ShaderCompileWorker", engine, "Program")]:
            receipt = directory / "Binaries" / "Win64" / (name + ".target")
            launch, summary = check_receipt(receipt, name, kind, engine, project.parent, products)
            report["receipts"][name] = summary
            if kind == "Editor":
                editor_exe = launch
        report["unique_existing_receipt_product_bytes"] = sum(products.values())
        report["unique_existing_receipt_product_count"] = len(products)
        for mode in ("editor", "software", "hardware"):
            result = report["runs"][mode] = {}
            try:
                if mode == "editor":
                    run_editor(editor_exe, project, root / mode, args, result)
                else:
                    run_mode(mode, editor_exe, project, root / mode, args, result)
                result["passed"] = True
            except (KeyError, OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
                result.update(passed=False, error=str(error))
    except (KeyError, OSError, ValueError) as error:
        report["error"] = str(error)
    report["passed"] = len(report["runs"]) == 3 and all(run["passed"] for run in report["runs"].values())
    summary_path = root / "summary.json"
    summary_path.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
    print(summary_path)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
