"""Phase 5 Software Distance Fields (Mesh SDF + Global SDF) validation suite on RX 7900 XTX."""

import argparse
import json
import os
import shutil
import subprocess
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
SUITE_PATH = HERE.parent / "Phase1" / "suite.json"
READBACK_SRC = HERE.parent / "Phase3" / "readback.gd"

GI_TEXTURES = [
    ["diffuse_indirect", "lumen_gi", "diffuse_indirect"],
    ["hit_source", "lumen_gi", "hit_source"],
    ["short_range_ao", "lumen_gi", "short_range_ao"],
]

REFL_TEXTURES = [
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
    cfg.setdefault("textures", GI_TEXTURES)
    cfg.setdefault("lumen_tracing_mode", 2)  # Environment.LUMEN_TRACING_SOFTWARE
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
        subprocess.run(cmd, stdout=console, stderr=subprocess.STDOUT, check=True, timeout=180, startupinfo=startup)
    log = (out_dir / "godot.log").read_text(encoding="utf-8", errors="replace")
    errors = [line for line in log.splitlines() if "ERROR:" in line or "Vulkan validation error" in line]
    if errors:
        raise RuntimeError(f"Errors in {out_dir}:\n" + "\n".join(errors[:5]))
    return json.loads((out_dir / "run.json").read_text(encoding="utf-8"))


def load_raw(out_dir: Path, run: dict, frame_tag: str, key: str) -> np.ndarray:
    info = run["frames"][frame_tag][key]
    w, h = info["width"], info["height"]
    return np.fromfile(out_dir / f"{frame_tag}_{key}.raw", dtype=np.float32).reshape((h, w, 4))


def roi_mean(img: np.ndarray, rect: list) -> np.ndarray:
    h, w, _ = img.shape
    patch = img[round(rect[1] * h):round(rect[3] * h), round(rect[0] * w):round(rect[2] * w)]
    return patch.mean(axis=(0, 1))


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

    # 1. red_wall_door in forced SOFTWARE mode with screen_traces=false (pure SDF!)
    # Suite keyframes for red_wall_door: f0 open+onscreen, f1 camera looks offscreen (door open), f4 door closes, f32 door reopens.
    sw_rw_dir = out / "sw_red_wall_door"
    sw_rw = run_case(exe, sw_rw_dir, {
        "scene": "red_wall_door",
        "lumen_tracing_mode": 2,
        "lumen_screen_traces_enabled": False,
        "capture_frames": [0, 1, 12, 48],
    })
    f1_gi = load_raw(sw_rw_dir, sw_rw, "f001", "diffuse_indirect")
    f12_gi = load_raw(sw_rw_dir, sw_rw, "f012", "diffuse_indirect")
    f48_gi = load_raw(sw_rw_dir, sw_rw, "f048", "diffuse_indirect")
    f1_hs = load_raw(sw_rw_dir, sw_rw, "f001", "hit_source")

    wall_roi = [0.48, 0.36, 0.57, 0.49]
    f1_rgb = roi_mean(f1_gi, wall_roi)[:3]
    f12_rgb = roi_mean(f12_gi, wall_roi)[:3]
    f48_rgb = roi_mean(f48_gi, wall_roi)[:3]
    hs_mean = f1_hs[..., :3].mean(axis=(0, 1))

    record(
        "sw_offscreen_red_bleed_and_hit_source",
        bool(f1_rgb[0] > f1_rgb[2] * 1.4 and f1_rgb[0] > 0.02 and hs_mean[0] < 0.001 and hs_mean[1] > 0.2),
        {
            "f1_offscreen_rgb": [round(float(x), 5) for x in f1_rgb],
            "hit_source_rgb": [round(float(x), 4) for x in hs_mean],
        },
    )

    record(
        "sw_dynamic_door_occlusion_and_recovery",
        bool(lum(f12_rgb) < lum(f1_rgb) * 0.78 and lum(f48_rgb) > lum(f12_rgb) * 1.3),
        {
            "f1_open_lum": round(lum(f1_rgb), 5),
            "f12_closed_lum": round(lum(f12_rgb), 5),
            "f48_reopen_lum": round(lum(f48_rgb), 5),
        },
    )

    # 2. Thin wall (0.04m) occlusion vs open gap in Software SDF mode
    tw_on_dir = out / "sw_thin_wall_on"
    tw_on = run_case(exe, tw_on_dir, {"mode": "thin_wall", "include_thin_wall": True, "capture_frames": [0]})
    tw_off_dir = out / "sw_thin_wall_off"
    tw_off = run_case(exe, tw_off_dir, {"mode": "thin_wall", "include_thin_wall": False, "capture_frames": [0]})
    tw_on_lum = lum(roi_mean(load_raw(tw_on_dir, tw_on, "f000", "diffuse_indirect"), [0.30, 0.30, 0.70, 0.70])[:3])
    tw_off_lum = lum(roi_mean(load_raw(tw_off_dir, tw_off, "f000", "diffuse_indirect"), [0.30, 0.30, 0.70, 0.70])[:3])
    record(
        "sw_thin_wall_occlusion_vs_gap",
        bool(tw_off_lum > 0.10 and tw_on_lum < tw_off_lum * 0.20),
        {"thin_wall_blocked_lum": round(tw_on_lum, 5), "open_gap_lum": round(tw_off_lum, 5)},
    )

    # 3. Overlapping instances check (left side reddish, right side bluish, zero NaN)
    ov_dir = out / "sw_overlapping"
    ov = run_case(exe, ov_dir, {"mode": "overlapping_instances", "capture_frames": [0]})
    ov_gi = load_raw(ov_dir, ov, "f000", "diffuse_indirect")
    left_rgb = roi_mean(ov_gi, [0.15, 0.35, 0.42, 0.65])[:3]
    right_rgb = roi_mean(ov_gi, [0.58, 0.35, 0.85, 0.65])[:3]
    has_nan = bool(np.isnan(ov_gi).any() or np.isinf(ov_gi).any())
    record(
        "sw_overlapping_instances",
        bool((not has_nan) and left_rgb[0] > left_rgb[2] * 1.15 and right_rgb[2] > right_rgb[0] * 1.15 and lum(left_rgb) > 0.05),
        {
            "left_rgb": [round(float(x), 5) for x in left_rgb],
            "right_rgb": [round(float(x), 5) for x in right_rgb],
            "has_nan": has_nan,
        },
    )

    # 4. emissive_room in Software mode: emitter move + delete decay (< 5%, sun off) + multi-bounce radiosity A/B
    em_dir = out / "sw_emissive_room"
    em = run_case(exe, em_dir, {
        "scene": "emissive_room",
        "lumen_tracing_mode": 2,
        "lumen_screen_traces_enabled": False,
        "lumen_radiosity_enabled": True,
        "disable_lights": True,
        "capture_frames": [0, 8, 64],
    })
    em_rad_dir = out / "sw_emissive_rad_on"
    em_rad = run_case(exe, em_rad_dir, {
        "scene": "emissive_room",
        "lumen_tracing_mode": 2,
        "lumen_screen_traces_enabled": False,
        "lumen_radiosity_enabled": True,
        "capture_frames": [0],
    })
    em_no_rad_dir = out / "sw_emissive_no_radiosity"
    em_no_rad = run_case(exe, em_no_rad_dir, {
        "scene": "emissive_room",
        "lumen_tracing_mode": 2,
        "lumen_screen_traces_enabled": False,
        "lumen_radiosity_enabled": False,
        "capture_frames": [0],
    })
    em_f0 = load_raw(em_dir, em, "f000", "diffuse_indirect")
    em_f8 = load_raw(em_dir, em, "f008", "diffuse_indirect")
    em_f64 = load_raw(em_dir, em, "f064", "diffuse_indirect")
    em_r_on = load_raw(em_rad_dir, em_rad, "f000", "diffuse_indirect")
    em_nr = load_raw(em_no_rad_dir, em_no_rad, "f000", "diffuse_indirect")
    center_roi = [0.25, 0.25, 0.75, 0.75]
    move_diff = float(np.abs(em_f8[..., :3] - em_f0[..., :3]).mean())
    lum_f0 = lum(roi_mean(em_f0, center_roi)[:3])
    lum_f64 = lum(roi_mean(em_f64, center_roi)[:3])
    lum_rad_on = lum(roi_mean(em_r_on, center_roi)[:3])
    lum_nr = lum(roi_mean(em_nr, center_roi)[:3])
    decay_ratio = lum_f64 / max(lum_f0, 1e-6)
    record(
        "sw_emitter_move_and_delete_decay",
        bool(move_diff > 0.01 and lum_f0 > 0.05 and decay_ratio < 0.05),
        {"move_diff": round(move_diff, 5), "lum_f0": round(lum_f0, 5), "lum_f64": round(lum_f64, 5), "decay_ratio": round(decay_ratio, 5)},
    )
    record(
        "sw_radiosity_multibounce",
        bool(lum_rad_on > lum_nr * 1.15),
        {"radiosity_on_lum": round(lum_rad_on, 5), "radiosity_off_lum": round(lum_nr, 5)},
    )

    # 5. Dynamic skinned mesh Software SDF rebuild
    sk_dir = out / "sw_skinned_sdf"
    sk = run_case(exe, sk_dir, {
        "mode": "skinned_sdf",
        "capture_frames": [0, 32],
    })
    sk_f0_lum = lum(roi_mean(load_raw(sk_dir, sk, "f000", "diffuse_indirect"), [0.30, 0.30, 0.70, 0.70])[:3])
    sk_f32_lum = lum(roi_mean(load_raw(sk_dir, sk, "f032", "diffuse_indirect"), [0.30, 0.30, 0.70, 0.70])[:3])
    record(
        "sw_dynamic_skinned_mesh_sdf",
        bool(sk_f32_lum > sk_f0_lum * 3.0 and sk_f32_lum > 0.10),
        {"blocked_lum": round(sk_f0_lum, 5), "unblocked_after_bone_move_lum": round(sk_f32_lum, 5)},
    )

    # 6. Software reflections: offscreen card tracking + multi-bounce mirror
    refl_dir = out / "sw_reflection_steps"
    refl = run_case(exe, refl_dir, {
        "scene": "reflection_steps",
        "lumen_tracing_mode": 2,
        "lumen_reflection_enabled": True,
        "lumen_screen_traces_enabled": False,
        "textures": REFL_TEXTURES,
        "capture_frames": [0, 16],
    })
    r_f0 = load_raw(refl_dir, refl, "f000", "specular_indirect")
    r_f16 = load_raw(refl_dir, refl, "f016", "specular_indirect")
    mirror_left = [0.22, 0.22, 0.48, 0.50]
    mirror_right = [0.52, 0.22, 0.78, 0.50]
    f0_r = float((roi_patch(r_f0, mirror_right)[..., 0] - roi_patch(r_f0, mirror_right)[..., 2]).max())
    f0_l = float((roi_patch(r_f0, mirror_left)[..., 0] - roi_patch(r_f0, mirror_left)[..., 2]).max())
    f16_l = float((roi_patch(r_f16, mirror_left)[..., 0] - roi_patch(r_f16, mirror_left)[..., 2]).max())
    f16_r = float((roi_patch(r_f16, mirror_right)[..., 0] - roi_patch(r_f16, mirror_right)[..., 2]).max())
    record(
        "sw_offscreen_reflection_tracking",
        bool(f0_r > f0_l * 2.0 and f16_l > f16_r * 2.0 and f0_r > 0.3 and f16_l > 0.3),
        {"f0_right": round(f0_r, 4), "f0_left": round(f0_l, 4), "f16_left": round(f16_l, 4), "f16_right": round(f16_r, 4)},
    )

    dm1_dir = out / "sw_double_mirror_b1"
    dm1 = run_case(exe, dm1_dir, {
        "mode": "double_mirror_sw",
        "lumen_reflection_enabled": True,
        "lumen_reflection_max_bounces": 1,
        "textures": REFL_TEXTURES,
        "capture_frames": [0],
    })
    dm3_dir = out / "sw_double_mirror_b3"
    dm3 = run_case(exe, dm3_dir, {
        "mode": "double_mirror_sw",
        "lumen_reflection_enabled": True,
        "lumen_reflection_max_bounces": 3,
        "textures": REFL_TEXTURES,
        "capture_frames": [0],
    })
    b1_lum = lum(roi_mean(load_raw(dm1_dir, dm1, "f000", "specular_indirect"), [0.35, 0.35, 0.65, 0.65])[:3])
    b3_lum = lum(roi_mean(load_raw(dm3_dir, dm3, "f000", "specular_indirect"), [0.35, 0.35, 0.65, 0.65])[:3])
    record(
        "sw_multibounce_mirror_reflection",
        bool(b3_lum > 0.4 and b3_lum > b1_lum * 5.0),
        {"bounce_1_lum": round(b1_lum, 5), "bounce_3_lum": round(b3_lum, 5)},
    )

    # 7. HW vs SW comparison on red_wall_door (consistent offscreen red bleed direction & energy order)
    hw_rw_dir = out / "hw_red_wall_door_ref"
    hw_rw = run_case(exe, hw_rw_dir, {
        "scene": "red_wall_door",
        "lumen_tracing_mode": 1,  # HARDWARE
        "lumen_screen_traces_enabled": False,
        "capture_frames": [1],
    })
    hw_f1_rgb = roi_mean(load_raw(hw_rw_dir, hw_rw, "f001", "diffuse_indirect"), wall_roi)[:3]
    hw_rb = float(hw_f1_rgb[0] / max(hw_f1_rgb[2], 1e-5))
    sw_rb = float(f1_rgb[0] / max(f1_rgb[2], 1e-5))
    energy_ratio = lum(f1_rgb) / max(lum(hw_f1_rgb), 1e-5)
    record(
        "hw_vs_sw_red_bleed_consistency",
        bool(hw_rb > 1.4 and sw_rb > 1.4 and 0.35 <= energy_ratio <= 2.5),
        {
            "hw_f1_rgb": [round(float(x), 5) for x in hw_f1_rgb],
            "sw_f1_rgb": [round(float(x), 5) for x in f1_rgb],
            "hw_r_over_b": round(hw_rb, 3),
            "sw_r_over_b": round(sw_rb, 3),
            "sw_over_hw_lum": round(energy_ratio, 3),
        },
    )

    passed = sum(1 for c in checks if c["passed"])
    summary = {"passed": passed, "total": len(checks), "checks": checks}
    (out / "summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(f"\nPhase 5 Summary: {passed}/{len(checks)} PASSED")
    if passed != len(checks):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
