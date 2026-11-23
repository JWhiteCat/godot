"""Phase 6 Special Materials, Large World & Alternative Final Gatherers validation suite on RX 7900 XTX."""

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

GI_TEX = [
    ["diffuse_indirect", "lumen_gi", "diffuse_indirect"],
    ["foliage_backface", "lumen_gi", "foliage_backface"],
    ["gather_diag", "lumen_gi", "gather_diag"],
    ["hit_source", "lumen_gi", "hit_source"],
    ["short_range_ao", "lumen_gi", "short_range_ao"],
]

REFL_TEX = [
    ["specular_indirect", "lumen_reflections", "specular_indirect"],
    ["shading_mode", "lumen_reflections", "shading_mode"],
    ["far_hit_evidence", "lumen_reflections", "far_hit_evidence"],
]

FL_TEX = [
    ["front_layer", "lumen_reflections", "front_layer"],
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
    cfg.setdefault("textures", GI_TEX)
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


def load_raw(out_dir: Path, run: dict, frame_tag: str, key: str, sub: bool = False) -> np.ndarray:
    frame_info = run["frames"][frame_tag]["sub"] if sub else run["frames"][frame_tag]
    info = frame_info[key]
    w, h = info["width"], info["height"]
    fname = f"{frame_tag}_sub_{key}.raw" if sub else f"{frame_tag}_{key}.raw"
    return np.fromfile(out_dir / fname, dtype=np.float32).reshape((h, w, 4))


def roi_mean(img: np.ndarray, rect: list) -> np.ndarray:
    h, w, _ = img.shape
    return img[round(rect[1] * h):round(rect[3] * h), round(rect[0] * w):round(rect[2] * w)].mean(axis=(0, 1))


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

    center = [0.35, 0.35, 0.65, 0.65]

    # 1. Two-Sided Foliage Backface Diffuse
    fol_on_d = out / "foliage_on"
    fol_on = run_case(exe, fol_on_d, {"mode": "foliage_backface", "backlight_on": True})
    fol_off_d = out / "foliage_off"
    fol_off = run_case(exe, fol_off_d, {"mode": "foliage_backface", "backlight_on": False})
    bf_on = lum(roi_mean(load_raw(fol_on_d, fol_on, "f000", "foliage_backface"), center)[:3])
    bf_off = lum(roi_mean(load_raw(fol_off_d, fol_off, "f000", "foliage_backface"), center)[:3])
    fin_on = lum(roi_mean(load_raw(fol_on_d, fol_on, "f000", "final"), center)[:3])
    fin_off = lum(roi_mean(load_raw(fol_off_d, fol_off, "f000", "final"), center)[:3])
    record(
        "two_sided_foliage_backface_diffuse",
        bool(bf_on > 0.05 and bf_off < 0.001 and fin_on > fin_off + 0.02),
        {"backface_on": round(bf_on, 5), "backface_off": round(bf_off, 5), "final_on": round(fin_on, 5), "final_off": round(fin_off, 5)},
    )

    # 2. Subsurface Scattering (Skin)
    sss_on_d = out / "sss_on"
    sss_on = run_case(exe, sss_on_d, {"mode": "sss_skin", "sss_on": True})
    sss_off_d = out / "sss_off"
    sss_off = run_case(exe, sss_off_d, {"mode": "sss_skin", "sss_on": False})
    s_on_rgb = roi_mean(load_raw(sss_on_d, sss_on, "f000", "final"), [0.40, 0.40, 0.60, 0.60])[:3]
    s_off_rgb = roi_mean(load_raw(sss_off_d, sss_off, "f000", "final"), [0.40, 0.40, 0.60, 0.60])[:3]
    record(
        "subsurface_scattering_skin",
        bool(s_on_rgb[0] > s_off_rgb[0] + 0.01 and lum(s_on_rgb) > lum(s_off_rgb)),
        {"sss_on_rgb": [round(float(x), 5) for x in s_on_rgb], "sss_off_rgb": [round(float(x), 5) for x in s_off_rgb]},
    )

    # 3. Clearcoat Dual-Lobe + Multi-Closure Layered Material
    cc_on_d = out / "clearcoat_on"
    cc_on = run_case(exe, cc_on_d, {"mode": "clearcoat_layered", "lumen_reflection_enabled": True, "clearcoat_on": True, "aniso_on": False, "textures": REFL_TEX})
    cc_off_d = out / "clearcoat_off"
    cc_off = run_case(exe, cc_off_d, {"mode": "clearcoat_layered", "lumen_reflection_enabled": True, "clearcoat_on": False, "aniso_on": False, "textures": REFL_TEX})
    mc_d = out / "multi_closure_layered"
    mc = run_case(exe, mc_d, {"mode": "clearcoat_layered", "lumen_reflection_enabled": True, "clearcoat_on": True, "aniso_on": True, "textures": REFL_TEX})
    cc_on_spec = roi_patch(load_raw(cc_on_d, cc_on, "f000", "specular_indirect"), [0.42, 0.30, 0.58, 0.70])
    cc_off_spec = roi_patch(load_raw(cc_off_d, cc_off, "f000", "specular_indirect"), [0.42, 0.30, 0.58, 0.70])
    cc_on_mode_a = float(roi_mean(load_raw(cc_on_d, cc_on, "f000", "shading_mode"), center)[3])
    cc_off_mode_a = float(roi_mean(load_raw(cc_off_d, cc_off, "f000", "shading_mode"), center)[3])
    mc_mode_a = float(roi_mean(load_raw(mc_d, mc, "f000", "shading_mode"), center)[3])
    cc_on_peak = float(cc_on_spec[..., 2].max())
    cc_off_peak = float(cc_off_spec[..., 2].max())
    mc_diff = float(np.abs(roi_patch(load_raw(mc_d, mc, "f000", "specular_indirect"), center)[..., :3] - roi_patch(load_raw(cc_off_d, cc_off, "f000", "specular_indirect"), center)[..., :3]).mean())
    record(
        "clearcoat_dual_lobe_ab",
        bool(cc_on_peak > cc_off_peak * 1.5 and cc_on_peak > 1.0 and cc_on_mode_a > 0.9 and cc_off_mode_a < 0.6),
        {"cc_on_cyan_peak": round(cc_on_peak, 4), "cc_off_cyan_peak": round(cc_off_peak, 4), "closures_on_a": round(cc_on_mode_a, 3), "closures_off_a": round(cc_off_mode_a, 3)},
    )
    record(
        "multi_closure_layered_material",
        bool(mc_mode_a > 0.9 and mc_diff > 0.05),
        {"multi_closure_diag_a": round(mc_mode_a, 3), "diff_vs_single_closure": round(mc_diff, 4)},
    )

    # 4. Anisotropic Tangent 90-degree Rotation
    an0_d = out / "aniso_0"
    an0 = run_case(exe, an0_d, {"mode": "anisotropic_rotation", "lumen_reflection_enabled": True, "tangent_rot_deg": 0.0, "textures": REFL_TEX})
    an90_d = out / "aniso_90"
    an90 = run_case(exe, an90_d, {"mode": "anisotropic_rotation", "lumen_reflection_enabled": True, "tangent_rot_deg": 90.0, "textures": REFL_TEX})
    s0 = load_raw(an0_d, an0, "f000", "specular_indirect")[..., 0]
    s90 = load_raw(an90_d, an90, "f000", "specular_indirect")[..., 0]
    # Compare horizontal wing energy vs vertical wing energy around center reflection!
    h_wing = [0.30, 0.45, 0.70, 0.55]
    v_wing = [0.46, 0.25, 0.54, 0.75]
    ratio_0 = float(roi_patch(s0[..., None], h_wing).mean() / max(roi_patch(s0[..., None], v_wing).mean(), 1e-5))
    ratio_90 = float(roi_patch(s90[..., None], h_wing).mean() / max(roi_patch(s90[..., None], v_wing).mean(), 1e-5))
    record(
        "anisotropic_tangent_90deg_rotation",
        bool((ratio_0 > 1.15 and ratio_90 < 0.88) or (ratio_90 > 1.15 and ratio_0 < 0.88)),
        {"h_over_v_0deg": round(ratio_0, 4), "h_over_v_90deg": round(ratio_90, 4)},
    )

    # 5. Hair / Groom Voxel Occlusion A/B
    hr_on_d = out / "hair_on"
    hr_on = run_case(exe, hr_on_d, {"mode": "hair_groom_voxels", "hair_on": True})
    hr_off_d = out / "hair_off"
    hr_off = run_case(exe, hr_off_d, {"mode": "hair_groom_voxels", "hair_on": False})
    hr_on_lum = lum(roi_mean(load_raw(hr_on_d, hr_on, "f000", "diffuse_indirect"), center)[:3])
    hr_off_lum = lum(roi_mean(load_raw(hr_off_d, hr_off, "f000", "diffuse_indirect"), center)[:3])
    record(
        "hair_groom_voxel_occlusion_ab",
        bool(hr_off_lum > 0.15 and hr_on_lum < hr_off_lum * 0.70),
        {"hair_voxels_on_lum": round(hr_on_lum, 5), "hair_voxels_off_lum": round(hr_off_lum, 5)},
    )

    # 6. Front-Layer Translucency (Glass) & Single-Layer Water Reflections (HW & SW!)
    fl_hw_d = out / "front_layer_hw"
    fl_hw = run_case(exe, fl_hw_d, {"mode": "front_layer_glass_water", "lumen_reflection_enabled": True, "lumen_tracing_mode": 1, "textures": FL_TEX})
    fl_sw_d = out / "front_layer_sw"
    fl_sw = run_case(exe, fl_sw_d, {"mode": "front_layer_glass_water", "lumen_reflection_enabled": True, "lumen_tracing_mode": 2, "textures": FL_TEX})
    fl_hw_img = load_raw(fl_hw_d, fl_hw, "f000", "front_layer")
    fl_sw_img = load_raw(fl_sw_d, fl_sw, "f000", "front_layer")
    glass_roi = [0.22, 0.30, 0.44, 0.65]
    water_roi = [0.56, 0.50, 0.80, 0.78]
    hw_glass = float(roi_patch(fl_hw_img, glass_roi)[..., 0].max())
    hw_water = float(roi_patch(fl_hw_img, water_roi)[..., 2].max())
    sw_glass = float(roi_patch(fl_sw_img, glass_roi)[..., 0].max())
    sw_water = float(roi_patch(fl_sw_img, water_roi)[..., 2].max())
    record(
        "front_layer_translucency_and_water_reflections",
        bool(hw_glass > 0.5 and hw_water > 0.5 and sw_glass > 0.5 and sw_water > 0.5),
        {"hw_glass_amber": round(hw_glass, 4), "hw_water_cyan": round(hw_water, 4), "sw_glass_amber": round(sw_glass, 4), "sw_water_cyan": round(sw_water, 4)},
    )

    # 7. Translucency Volume GI & Volumetric Fog Integration A/B
    fog_on_d = out / "fog_lumen_on"
    fog_on = run_case(exe, fog_on_d, {"mode": "volumetric_fog_gi", "volumetric_fog_enabled": True, "lumen_gi_enabled": True, "textures": []})
    fog_off_d = out / "fog_lumen_off"
    fog_off = run_case(exe, fog_off_d, {"mode": "volumetric_fog_gi", "volumetric_fog_enabled": True, "lumen_gi_enabled": False, "textures": []})
    fog_on_rgb = roi_mean(load_raw(fog_on_d, fog_on, "f000", "final"), center)[:3]
    fog_off_rgb = roi_mean(load_raw(fog_off_d, fog_off, "f000", "final"), center)[:3]
    record(
        "translucency_volume_gi_volumetric_fog_ab",
        bool(fog_on_rgb[0] > fog_off_rgb[0] + 0.02 and fog_on_rgb[0] > fog_on_rgb[2] * 2.0),
        {"fog_lumen_on_rgb": [round(float(x), 5) for x in fog_on_rgb], "fog_lumen_off_rgb": [round(float(x), 5) for x in fog_off_rgb]},
    )

    # 8. Heightfield / Terrain Tracing A/B (forced SW mode so heightfield is isolated from Mesh SDF!)
    hf_on_d = out / "heightfield_on"
    hf_on = run_case(exe, hf_on_d, {"mode": "heightfield_terrain", "lumen_tracing_mode": 2, "lumen_heightfield_enabled": True})
    hf_off_d = out / "heightfield_off"
    hf_off = run_case(exe, hf_off_d, {"mode": "heightfield_terrain", "lumen_tracing_mode": 2, "lumen_heightfield_enabled": False})
    hf_on_lum = lum(roi_mean(load_raw(hf_on_d, hf_on, "f000", "diffuse_indirect"), center)[:3])
    hf_off_lum = lum(roi_mean(load_raw(hf_off_d, hf_off, "f000", "diffuse_indirect"), center)[:3])
    record(
        "heightfield_terrain_tracing_ab",
        bool(hf_on_lum > 0.15 and abs(hf_on_lum - hf_off_lum) > 0.01),
        {"heightfield_on_lum": round(hf_on_lum, 5), "heightfield_off_lum": round(hf_off_lum, 5)},
    )

    # 9. Far-Field Hidden Proxy & Dedicated Hit Evidence (matching UE far-hit-evidence.json!)
    ff_on_d = out / "far_field_on"
    ff_on = run_case(exe, ff_on_d, {"mode": "far_field_proxy", "lumen_reflection_enabled": True, "lumen_far_field_enabled": True, "camera_cull_mask": 1, "textures": REFL_TEX})
    ff_off_d = out / "far_field_off"
    ff_off = run_case(exe, ff_off_d, {"mode": "far_field_proxy", "lumen_reflection_enabled": True, "lumen_far_field_enabled": False, "camera_cull_mask": 1, "textures": REFL_TEX})
    fe_on = roi_patch(load_raw(ff_on_d, ff_on, "f000", "far_hit_evidence"), center)
    fe_off = roi_patch(load_raw(ff_off_d, ff_off, "f000", "far_hit_evidence"), center)
    far_hits = fe_on[fe_on[..., 3] > 0.5]
    far_hits_off = fe_off[fe_off[..., 3] > 0.5]
    min_far_dist = float(-far_hits[..., 1].max()) if len(far_hits) > 0 else 0.0
    max_far_dist = float(-far_hits[..., 1].min()) if len(far_hits) > 0 else 0.0
    spec_on = lum(roi_mean(load_raw(ff_on_d, ff_on, "f000", "specular_indirect"), center)[:3])
    spec_off = lum(roi_mean(load_raw(ff_off_d, ff_off, "f000", "specular_indirect"), center)[:3])
    record(
        "far_field_hidden_proxy_hit_evidence",
        bool(len(far_hits) > 100 and len(far_hits_off) == 0 and 200.0 <= min_far_dist <= 300.0 and spec_on > spec_off + 0.1),
        {"far_hit_pixels_on": int(len(far_hits)), "far_hit_pixels_off": int(len(far_hits_off)), "hit_dist_range_m": [round(min_far_dist, 2), round(max_far_dist, 2)], "spec_on": round(spec_on, 4), "spec_off": round(spec_off, 4)},
    )

    # 10. Large-World Camera Teleport & Return Convergence (300m jump -> return)
    tp_d = out / "teleport_convergence"
    tp = run_case(exe, tp_d, {"mode": "teleport_convergence", "capture_frames": [0, 12, 36]})
    tp_f0 = roi_mean(load_raw(tp_d, tp, "f000", "diffuse_indirect"), center)[:3]
    tp_f12 = roi_mean(load_raw(tp_d, tp, "f012", "diffuse_indirect"), center)[:3]
    tp_f36 = roi_mean(load_raw(tp_d, tp, "f036", "diffuse_indirect"), center)[:3]
    record(
        "large_world_teleport_and_return_convergence",
        bool(tp_f0[0] > tp_f0[2] * 2.0 and tp_f12[2] > tp_f12[0] * 2.0 and tp_f36[0] > tp_f36[2] * 2.0),
        {"f0_red_room": [round(float(x), 4) for x in tp_f0], "f12_far_blue_room": [round(float(x), 4) for x in tp_f12], "f36_returned_red": [round(float(x), 4) for x in tp_f36]},
    )

    # 11. Multi-View (Main Viewport + Secondary SubViewport + Active ReflectionProbe coexistence)
    mv_d = out / "multi_view"
    mv = run_case(exe, mv_d, {"mode": "multi_view"})
    main_rgb = roi_mean(load_raw(mv_d, mv, "f000", "diffuse_indirect", sub=False), center)[:3]
    sub_rgb = roi_mean(load_raw(mv_d, mv, "f000", "diffuse_indirect", sub=True), center)[:3]
    record(
        "multi_view_subviewport_and_reflection_probe",
        bool(main_rgb[0] > main_rgb[2] * 2.0 and sub_rgb[2] > sub_rgb[0] * 2.0),
        {"main_vp_red_gi": [round(float(x), 4) for x in main_rgb], "secondary_subvp_blue_gi": [round(float(x), 4) for x in sub_rgb]},
    )

    # 12 & 13. Alternative Final Gather Methods: Screen Probe vs Irradiance Field vs ReSTIR + SW Fallback
    sp_d = out / "gather_screen_probe"
    sp = run_case(exe, sp_d, {"scene": "emissive_room", "lumen_final_gather_method": 0, "lumen_tracing_mode": 1})
    if_d = out / "gather_irradiance_field"
    if_r = run_case(exe, if_d, {"scene": "emissive_room", "lumen_final_gather_method": 1, "lumen_tracing_mode": 1})
    rs_d = out / "gather_restir_hw"
    rs = run_case(exe, rs_d, {"scene": "emissive_room", "lumen_final_gather_method": 2, "lumen_tracing_mode": 1})
    rs_sw_d = out / "gather_restir_sw_fallback"
    rs_sw = run_case(exe, rs_sw_d, {"scene": "emissive_room", "lumen_final_gather_method": 2, "lumen_tracing_mode": 2})

    sp_diag = load_raw(sp_d, sp, "f000", "gather_diag")[0, 0, :3]
    if_diag = load_raw(if_d, if_r, "f000", "gather_diag")[0, 0, :3]
    rs_diag = load_raw(rs_d, rs, "f000", "gather_diag")[0, 0, :3]
    rs_sw_diag = load_raw(rs_sw_d, rs_sw, "f000", "gather_diag")[0, 0, :3]

    sp_lum = lum(roi_mean(load_raw(sp_d, sp, "f000", "diffuse_indirect"), center)[:3])
    if_lum = lum(roi_mean(load_raw(if_d, if_r, "f000", "diffuse_indirect"), center)[:3])
    rs_lum = lum(roi_mean(load_raw(rs_d, rs, "f000", "diffuse_indirect"), center)[:3])
    rs_sw_lum = lum(roi_mean(load_raw(rs_sw_d, rs_sw, "f000", "diffuse_indirect"), center)[:3])

    record(
        "irradiance_field_gather_vs_screen_probe",
        bool(sp_diag[0] > 0.9 and if_diag[1] > 0.9 and sp_lum > 1.0 and if_lum > 0.5),
        {"sp_diag": [round(float(x), 2) for x in sp_diag], "if_diag": [round(float(x), 2) for x in if_diag], "sp_lum": round(sp_lum, 4), "if_lum": round(if_lum, 4)},
    )
    record(
        "experimental_restir_gather_and_sw_fallback",
        bool(rs_diag[2] > 0.9 and rs_sw_diag[0] > 0.9 and rs_lum > 1.0 and rs_sw_lum > 1.0),
        {"restir_hw_diag": [round(float(x), 2) for x in rs_diag], "restir_sw_fallback_diag": [round(float(x), 2) for x in rs_sw_diag], "restir_hw_lum": round(rs_lum, 4), "restir_sw_fallback_lum": round(rs_sw_lum, 4)},
    )

    passed = sum(1 for c in checks if c["passed"])
    summary = {"passed": passed, "total": len(checks), "checks": checks}
    (out / "summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(f"\nPhase 6 Summary: {passed}/{len(checks)} PASSED")
    if passed != len(checks):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
