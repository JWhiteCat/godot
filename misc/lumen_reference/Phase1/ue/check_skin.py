"""Run or verify the skeletal pose/depth/RT-build control in the generated UE special map."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

import numpy as np

from capture import PROJECT

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ue_decode import Dump


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--run", action="store_true")
    parser.add_argument("--engine", type=Path, default=Path("D:/files/GitHub/UnrealEngine"))
    args = parser.parse_args()
    out = args.output.resolve()
    if args.run:
        out.mkdir(parents=True, exist_ok=True)
        if any(out.iterdir()):
            raise ValueError("Use a fresh directory for the capture")
        exe = args.engine / "Engine/Binaries/Win64/UnrealEditor.exe"
        argv = [str(exe), str(PROJECT), "/Game/Phase1Generated/foliage_skin_groom_special", "-game", "-d3d12",
                "-sm6", "-ForceEnablePython", "-RenderOffscreen", "-windowed", "-ResX=384", "-ResY=216",
                "-ForceRes", "-nosplash", "-unattended", "-nosound", "-benchmark", "-fps=30"]
        script = Path(__file__).with_name("skin_probe.py").resolve()
        cmd = subprocess.list2cmdline(argv) + f' -abslog="{out}/editor.log" -ExecCmds="py {script}"'
        (out / "command.json").write_text(json.dumps(cmd), encoding="utf-8")
        env = dict(os.environ, PHASE1_SKIN_OUT=str(out), **{"UE-ZenDataPath": "D:/LumenReferenceBuild/ZenData"})
        subprocess.run(cmd, env=env, check=True, timeout=240, creationflags=subprocess.CREATE_NO_WINDOW)
    poses = json.loads((out / "poses.json").read_text(encoding="utf-8"))
    if "error" in poses:
        raise ValueError(poses["error"])
    poses = poses["samples"]
    build = {}
    depths = {}
    for label, sample in poses.items():
        if sample["camera"] != poses["pose_a"]["camera"] or sample["actor"] != poses["pose_a"]["actor"]:
            raise ValueError("Actor or camera moved during the pose test")
        folder = out / label
        dump = Dump(folder)
        info = json.loads((folder / "Base/Infos.json").read_text(encoding="utf-8-sig"))
        if (folder.joinpath("Base/Status.txt").read_text(encoding="utf-8-sig").strip() != "ok"
                or info["RHI"] != "D3D12" or info["RHIMaxFeatureLevel"] != "SM6" or "7900 XTX" not in info["GPUDeviceDescription"]):
            raise ValueError(f"Unexpected GPU or incomplete dump at {folder}")
        passes = [p for p in dump.passes if any(scope.startswith(f"Frame {sample['engine_frame_before'] + 1} ")
                                               for scope in p["ParentEventScopes"])]
        composite, = [p for p in passes if p["EventName"].startswith("DiffuseIndirectComposite(")]
        if not any(p["EventName"].startswith("HardwareRayTracingCS default") for p in passes):
            raise ValueError(f"Hardware ray tracing absent at {label}")
        build[label] = [p["EventName"] for p in passes if p["EventName"] == "RayTracingDynamicUpdateBuild"]
        z, _ = dump.texture(composite, "SceneDepthZ")
        depths[label] = np.divide(.1, z, out=np.zeros_like(z), where=z > 0)
        np.save(folder / "depth_m.npy", depths[label], allow_pickle=False)
    a, b, hidden = (depths[k] for k in ("pose_a", "pose_b", "hidden"))
    mask_a = (a > 0) & ((hidden == 0) | (a < hidden - .01))
    mask_b = (b > 0) & ((hidden == 0) | (b < hidden - .01))
    affected = mask_a | mask_b
    y, x = np.where(affected)
    common = mask_a & mask_b
    pa, pb = poses["pose_a"], poses["pose_b"]
    names = list(pa["bones"])
    ap, bp = (np.array([p["bones"][n]["position_cm"] for n in names]) for p in (pa, pb))
    displacement = np.linalg.norm(bp - ap, axis=-1)
    # Body landmark distances change under joint deformation, but not under a rigid transform.
    pair_delta = np.abs(np.linalg.norm(ap[:, None] - ap, axis=-1) - np.linalg.norm(bp[:, None] - bp, axis=-1))
    i, j = np.unravel_index(pair_delta.argmax(), pair_delta.shape)
    report = {"mesh": pa["mesh"], "animation": pa["animation"], "times_seconds": [pa["pose_seconds"], pb["pose_seconds"]],
              "actor_and_camera_transforms_fixed": True, "bone_count": len(names),
              "moved_bones_over_1cm": int(np.sum(displacement > 1)),
              "landmark_motion_cm": {n: float(displacement[names.index(n)]) for n in
                                     ("pelvis", "hand_l", "hand_r", "foot_l", "foot_r") if n in names},
              "largest_interbone_distance_change_cm": float(pair_delta[i, j]), "landmarks": [names[i], names[j]],
              "subject_union_pixels": int(affected.sum()), "silhouette_xor_pixels": int(np.sum(mask_a ^ mask_b)),
              "subject_bbox_xyxy": [int(x.min()), int(y.min()), int(x.max())+1, int(y.max())+1],
              "shared_subject_pixels": int(common.sum()), "shared_abs_delta_p95_m": float(np.percentile(abs(a[common] - b[common]), 95)),
              "rt_dynamic_build_events": build}
    if not (report["moved_bones_over_1cm"] >= 3 and pair_delta[i, j] > 1 and
            report["silhouette_xor_pixels"] > 10 and all(build[k] for k in ("pose_a", "transition", "pose_b"))
            and not build["hidden"]):
        raise ValueError(f"Missing deformation or dynamic-geometry evidence: {report}")
    (out / "result.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
