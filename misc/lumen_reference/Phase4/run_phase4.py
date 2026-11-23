"""Phase 4 Hardware Reflections validation suite on RX 7900 XTX."""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
SUITE_PATH = HERE.parent / "Phase1" / "suite.json"
READBACK_SRC = HERE.parent / "Phase3" / "readback.gd"

TEXTURES = [
    ["specular_indirect", "lumen_reflections", "specular_indirect"],
    ["shading_mode", "lumen_reflections", "shading_mode"],
    ["diffuse_indirect", "lumen_gi", "diffuse_indirect"],
]


def run_case(exe: Path, out_dir: Path, cfg: dict) -> dict:
    out_dir.mkdir(parents=True, exist_ok=True)
    project = out_dir / "project"
    project.mkdir(exist_ok=True)
    cache = project / ".godot"
    cache.mkdir(exist_ok=True)
    (cache / "global_script_class_cache.cfg").write_text("list=[]\n", encoding="utf-8")
    for name in ("project.godot", "capture.tscn", "capture.gd"):
        shutil.copyfile(HERE / name, project / name)
    shutil.copyfile(READBACK_SRC, project / "readback.gd")
    cfg = dict(cfg)
    cfg.setdefault("textures", TEXTURES)
    cfg_path = out_dir / "config.json"
    cfg_path.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    cmd = [
        str(exe),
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
        str(out_dir / "godot.log"),
        "--",
        str(SUITE_PATH),
        str(cfg_path),
        str(out_dir),
    ]
    startup = None
    if os.name == "nt":
        startup = subprocess.STARTUPINFO()
        startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
    with (out_dir / "console.log").open("wb") as console:
        subprocess.run(cmd, stdout=console, stderr=subprocess.STDOUT, check=True, timeout=300, startupinfo=startup)
    log = (out_dir / "godot.log").read_text(encoding="utf-8", errors="replace")
    errors = [line for line in log.splitlines() if "ERROR:" in line or "Vulkan validation error" in line]
    if errors:
        raise RuntimeError(f"Errors in {out_dir}:\n" + "\n".join(errors[:5]))
    return json.loads((out_dir / "run.json").read_text(encoding="utf-8"))


def load_raw(out_dir: Path, run: dict, frame_tag: str, key: str) -> np.ndarray:
    info = run["frames"][frame_tag][key]
    w, h = info["width"], info["height"]
    return np.fromfile(out_dir / f"{frame_tag}_{key}.raw", dtype=np.float32).reshape((h, w, 4))


def roi_patch(img: np.ndarray, rect: list) -> np.ndarray:
    h, w, _ = img.shape
    return img[round(rect[1] * h):round(rect[3] * h), round(rect[0] * w):round(rect[2] * w)]


def lum(rgb: np.ndarray) -> float:
    return float(rgb[0] * 0.2126 + rgb[1] * 0.7152 + rgb[2] * 0.0722)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--engine", type=Path, required=True)
    ap.add_argument("--output", type=Path, required=True)
    args = ap.parse_args()
    exe = args.engine.resolve(strict=True)
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)

    checks = []

    def record(name: str, ok: bool, detail: dict):
        checks.append({"name": name, "passed": bool(ok), "detail": detail})
        print(f"[{'PASS' if ok else 'FAIL'}] {name}: {json.dumps(detail)}")

    # 1. reflection_steps: Surface Cache vs Hit Lighting + offscreen card move + roughness steps
    sc_dir = out / "steps_surface_cache"
    sc = run_case(exe, sc_dir, {"mode": "reflection_steps", "lumen_reflection_lighting_mode": 0, "capture_frames": [0, 1, 32]})
    hl_dir = out / "steps_hit_lighting"
    hl = run_case(exe, hl_dir, {"mode": "reflection_steps", "lumen_reflection_lighting_mode": 1, "capture_frames": [0, 1, 32]})

    # Offscreen amber card moves from +X (right half of mirror) at f0 to -X (left half of mirror) at f1!
    sc_f0 = load_raw(sc_dir, sc, "f000", "specular_indirect")
    sc_f1 = load_raw(sc_dir, sc, "f001", "specular_indirect")
    mirror_left = [0.22, 0.22, 0.48, 0.50]
    mirror_right = [0.52, 0.22, 0.78, 0.50]
    # Amber card has strong R > B!
    f0_right_amber = float((roi_patch(sc_f0, mirror_right)[..., 0] - roi_patch(sc_f0, mirror_right)[..., 2]).max())
    f0_left_amber = float((roi_patch(sc_f0, mirror_left)[..., 0] - roi_patch(sc_f0, mirror_left)[..., 2]).max())
    f1_left_amber = float((roi_patch(sc_f1, mirror_left)[..., 0] - roi_patch(sc_f1, mirror_left)[..., 2]).max())
    f1_right_amber = float((roi_patch(sc_f1, mirror_right)[..., 0] - roi_patch(sc_f1, mirror_right)[..., 2]).max())
    record(
        "offscreen_card_reflection_tracking",
        f0_right_amber > f0_left_amber * 3.0 and f1_left_amber > f0_left_amber * 3.0 and f1_right_amber < f0_right_amber * 0.35 and f0_right_amber > 0.2,
        {"f0_right": f0_right_amber, "f0_left": f0_left_amber, "f1_left": f1_left_amber, "f1_right": f1_right_amber},
    )

    # Roughness steps: compare spatial sharpness (std / gradient) of ball_0 (0.015) vs ball_3 (0.78)
    hl_f0 = load_raw(hl_dir, hl, "f000", "specular_indirect")
    b0_patch = roi_patch(hl_f0, [0.25, 0.56, 0.37, 0.76])[..., :3]
    b1_patch = roi_patch(hl_f0, [0.38, 0.56, 0.49, 0.76])[..., :3]
    b2_patch = roi_patch(hl_f0, [0.51, 0.56, 0.62, 0.76])[..., :3]
    b3_patch = roi_patch(hl_f0, [0.63, 0.56, 0.75, 0.76])[..., :3]
    grads = [float(np.abs(np.diff(p, axis=1)).mean()) for p in (b0_patch, b1_patch, b2_patch, b3_patch)]
    record(
        "roughness_steps_sharpness_falloff",
        grads[0] > grads[3] * 1.25 and grads[0] > 0.01,
        {"ball_gradients_0_to_3": grads},
    )

    # Shading mode diagnostics + Surface Cache vs Hit Lighting measurable difference
    sm_sc = load_raw(sc_dir, sc, "f000", "shading_mode")
    sm_hl = load_raw(hl_dir, hl, "f000", "shading_mode")
    sc_r = float(roi_patch(sm_sc, [0.25, 0.25, 0.75, 0.75])[..., 0].mean())
    hl_g = float(roi_patch(sm_hl, [0.25, 0.25, 0.75, 0.75])[..., 1].mean())
    mode_diff = float(np.abs(hl_f0[..., :3] - sc_f0[..., :3]).mean())
    record(
        "surface_cache_vs_hit_lighting_modes",
        sc_r > 0.5 and hl_g > 0.5 and mode_diff > 0.01,
        {"sc_mode_r": sc_r, "hl_mode_g": hl_g, "mean_abs_diff": mode_diff},
    )

    # 2. Double mirror multi-bounce specular reflection (1 bounce vs 3 bounces)
    dm1_dir = out / "double_mirror_1bounce"
    dm1 = run_case(exe, dm1_dir, {"mode": "double_mirror", "lumen_reflection_lighting_mode": 1, "lumen_reflection_max_bounces": 1, "capture_frames": [0]})
    dm3_dir = out / "double_mirror_3bounce"
    dm3 = run_case(exe, dm3_dir, {"mode": "double_mirror", "lumen_reflection_lighting_mode": 1, "lumen_reflection_max_bounces": 3, "capture_frames": [0]})
    dm1_img = load_raw(dm1_dir, dm1, "f000", "specular_indirect")
    dm3_img = load_raw(dm3_dir, dm3, "f000", "specular_indirect")
    dm3_sm = load_raw(dm3_dir, dm3, "f000", "shading_mode")
    center = [0.35, 0.35, 0.65, 0.65]
    dm1_lum = lum(roi_patch(dm1_img, center)[..., :3].mean(axis=(0, 1)))
    dm3_lum = lum(roi_patch(dm3_img, center)[..., :3].mean(axis=(0, 1)))
    dm3_mb = float(roi_patch(dm3_sm, center)[..., 2].mean())
    record(
        "double_mirror_recursive_bounces",
        dm3_lum > dm1_lum + 1.0 and dm3_mb > 0.5,
        {"bounces_1_lum": dm1_lum, "bounces_3_lum": dm3_lum, "multibounce_diag_b": dm3_mb},
    )

    # 3. Ray-traced glass refraction bounces (0 vs 4, with glass vs without glass control)
    gr0_dir = out / "glass_refr_0"
    gr0 = run_case(exe, gr0_dir, {"mode": "glass_refraction", "include_glass": True, "lumen_refraction_max_bounces": 0, "capture_frames": [0]})
    gr4_dir = out / "glass_refr_4"
    gr4 = run_case(exe, gr4_dir, {"mode": "glass_refraction", "include_glass": True, "lumen_refraction_max_bounces": 4, "capture_frames": [0]})
    ng0_dir = out / "noglass_refr_0"
    ng0 = run_case(exe, ng0_dir, {"mode": "glass_refraction", "include_glass": False, "lumen_refraction_max_bounces": 0, "capture_frames": [0]})
    ng4_dir = out / "noglass_refr_4"
    ng4 = run_case(exe, ng4_dir, {"mode": "glass_refraction", "include_glass": False, "lumen_refraction_max_bounces": 4, "capture_frames": [0]})

    g0_spec = roi_patch(load_raw(gr0_dir, gr0, "f000", "specular_indirect"), center)[..., :3]
    g4_spec = roi_patch(load_raw(gr4_dir, gr4, "f000", "specular_indirect"), center)[..., :3]
    ng0_spec = roi_patch(load_raw(ng0_dir, ng0, "f000", "specular_indirect"), center)[..., :3]
    ng4_spec = roi_patch(load_raw(ng4_dir, ng4, "f000", "specular_indirect"), center)[..., :3]
    glass_diff = float(np.abs(g4_spec - g0_spec).mean())
    noglass_diff = float(np.abs(ng4_spec - ng0_spec).mean())
    record(
        "ray_traced_glass_refraction_ab",
        glass_diff > 0.5 and noglass_diff < 1e-4,
        {"glass_0_to_4_diff": glass_diff, "noglass_control_diff": noglass_diff, "glass_4_mean": g4_spec.mean(axis=(0, 1)).tolist()},
    )

    # 4. Standalone reflections with dynamic GI disabled + baked/ambient base lighting
    sa_dir = out / "standalone_reflection"
    sa = run_case(
        exe,
        sa_dir,
        {
            "mode": "reflection_steps",
            "lumen_gi_enabled": False,
            "lumen_reflection_enabled": True,
            "lumen_reflection_lighting_mode": 1,
            "baked_ambient": True,
            "capture_frames": [0],
        },
    )
    has_gi_buf = "diffuse_indirect" in sa["frames"]["f000"]
    sa_spec = load_raw(sa_dir, sa, "f000", "specular_indirect")
    sa_amber = float((roi_patch(sa_spec, mirror_right)[..., 0] - roi_patch(sa_spec, mirror_right)[..., 2]).max())
    sa_final = load_raw(sa_dir, sa, "f000", "final")
    sa_floor_lum = lum(roi_patch(sa_final, [0.1, 0.85, 0.25, 0.95])[..., :3].mean(axis=(0, 1)))
    record(
        "standalone_reflection_without_lumen_gi",
        (not has_gi_buf) and sa_amber > 0.2 and sa_floor_lum > 0.02,
        {"has_gi_buffer": has_gi_buf, "mirror_offscreen_amber": sa_amber, "ambient_floor_lum": sa_floor_lum},
    )

    with exe.open("rb") as f:
        sha = hashlib.file_digest(f, "sha256").hexdigest()
    summary = {
        "engine": str(exe),
        "sha256": sha,
        "adapter": sc["adapter"],
        "passed": sum(1 for c in checks if c["passed"]),
        "total": len(checks),
        "checks": checks,
    }
    (out / "summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(f"\nPhase 4 summary: {summary['passed']}/{summary['total']} checks passed.")
    if summary["passed"] != summary["total"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
