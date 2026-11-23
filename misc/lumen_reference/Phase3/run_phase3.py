"""Phase 3 Hardware Dynamic GI validation suite on RX 7900 XTX."""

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
UE_INDEX = Path(r"F:\LumenReferenceBuild\Evidence\Phase1\analysis\ue\index.jsonl")

TEXTURES = [
    ["direct", "lumen_deferred", "direct"],
    ["diffuse_indirect", "lumen_gi", "diffuse_indirect"],
    ["short_range_ao", "lumen_gi", "short_range_ao"],
    ["hit_source", "lumen_gi", "hit_source"],
    ["radiance_cache", "lumen_gi", "radiance_cache"],
    ["card_radiosity", "lumen_surface_cache", "radiosity"],
    ["card_radiance", "lumen_surface_cache", "radiance"],
]


def run_case(exe: Path, out_dir: Path, cfg: dict) -> dict:
    out_dir.mkdir(parents=True, exist_ok=True)
    project = out_dir / "project"
    project.mkdir(exist_ok=True)
    cache = project / ".godot"
    cache.mkdir(exist_ok=True)
    (cache / "global_script_class_cache.cfg").write_text("list=[]\n", encoding="utf-8")
    for name in ("project.godot", "capture.tscn", "capture.gd", "readback.gd"):
        shutil.copyfile(HERE / name, project / name)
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
    data = np.fromfile(out_dir / f"{frame_tag}_{key}.raw", dtype=np.float32)
    return data.reshape((h, w, 4))


def roi_mean(img: np.ndarray, rect: list) -> np.ndarray:
    h, w, _ = img.shape
    x0, y0 = round(rect[0] * w), round(rect[1] * h)
    x1, y1 = round(rect[2] * w), round(rect[3] * h)
    patch = img[y0:y1, x0:x1]
    valid = patch[..., 3] > 0.5
    if not np.any(valid):
        return patch[..., :3].mean(axis=(0, 1))
    return patch[valid][..., :3].mean(axis=0)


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
    suite = json.loads(SUITE_PATH.read_text(encoding="utf-8"))
    rois = {s["id"]: s["rois"] for s in suite["scenes"]}

    checks = []

    def record(name: str, ok: bool, detail: dict):
        checks.append({"name": name, "passed": bool(ok), "detail": detail})
        status = "PASS" if ok else "FAIL"
        print(f"[{status}] {name}: {json.dumps(detail)}")

    # 1. red_wall_door (screen traces ON vs OFF)
    rwd_on_dir = out / "red_wall_door_hw"
    rwd_on = run_case(exe, rwd_on_dir, {"scene": "red_wall_door", "lumen_screen_traces_enabled": True})
    rwd_off_dir = out / "red_wall_door_hw_no_ss"
    rwd_off = run_case(exe, rwd_off_dir, {"scene": "red_wall_door", "lumen_screen_traces_enabled": False})

    wr = rois["red_wall_door"]["white_receiver"]
    ds = rois["red_wall_door"]["door_shadow"]

    f0_gi = roi_mean(load_raw(rwd_on_dir, rwd_on, "f000", "diffuse_indirect"), wr)
    f1_gi = roi_mean(load_raw(rwd_on_dir, rwd_on, "f001", "diffuse_indirect"), wr)
    f1_gi_noss = roi_mean(load_raw(rwd_off_dir, rwd_off, "f001", "diffuse_indirect"), wr)
    f4_gi = roi_mean(load_raw(rwd_on_dir, rwd_on, "f004", "diffuse_indirect"), wr)
    f32_gi = roi_mean(load_raw(rwd_on_dir, rwd_on, "f032", "diffuse_indirect"), wr)
    f1_dir_ds = roi_mean(load_raw(rwd_on_dir, rwd_on, "f001", "direct"), wr)
    f4_dir_ds = roi_mean(load_raw(rwd_on_dir, rwd_on, "f004", "direct"), wr)
    f32_dir_ds = roi_mean(load_raw(rwd_on_dir, rwd_on, "f032", "direct"), wr)

    record(
        "red_wall_onscreen_bleed",
        f0_gi[0] > 0.05 and f0_gi[0] > f0_gi[1] * 1.4,
        {"f0_white_receiver_rgb": f0_gi.tolist()},
    )
    record(
        "red_wall_offscreen_bleed_screen_on",
        f1_gi[0] > 0.03 and f1_gi[0] > f1_gi[1] * 1.35,
        {"f1_white_receiver_rgb": f1_gi.tolist()},
    )
    record(
        "red_wall_offscreen_bleed_hw_only_no_screen_traces",
        f1_gi_noss[0] > 0.03 and f1_gi_noss[0] > f1_gi_noss[1] * 1.35,
        {"f1_no_ss_white_receiver_rgb": f1_gi_noss.tolist()},
    )

    hs_on = load_raw(rwd_on_dir, rwd_on, "f001", "hit_source")
    hs_off = load_raw(rwd_off_dir, rwd_off, "f001", "hit_source")
    ss_ratio_on = float(hs_on[..., 0].mean())
    hw_ratio_off = float(hs_off[..., 1].mean())
    ss_ratio_off = float(hs_off[..., 0].mean())
    record(
        "hit_source_screen_vs_hw_isolation",
        ss_ratio_on > 0.01 and ss_ratio_off < 1e-4 and hw_ratio_off > 0.05,
        {"ss_on": ss_ratio_on, "ss_off": ss_ratio_off, "hw_off": hw_ratio_off},
    )

    record(
        "door_occlusion_and_recovery",
        lum(f4_dir_ds) < lum(f1_dir_ds) * 0.2 and lum(f32_dir_ds) > lum(f1_dir_ds) * 0.8 and lum(f4_gi) != lum(f1_gi),
        {"f1_dir": lum(f1_dir_ds), "f4_dir": lum(f4_dir_ds), "f32_dir": lum(f32_dir_ds), "f1_gi": lum(f1_gi), "f4_gi": lum(f4_gi), "f32_gi": lum(f32_gi)},
    )

    srao = load_raw(rwd_on_dir, rwd_on, "f004", "short_range_ao")
    ao_min = float(srao[..., 3].min())
    ao_mean = float(srao[..., 3].mean())
    record(
        "short_range_ao_contact_occlusion",
        ao_min < 0.65 and ao_mean > 0.7,
        {"ao_min": ao_min, "ao_mean": ao_mean},
    )

    # 2. emissive_room: emitter move + delete decay (sun off, matching UE diagnostics-emitter)
    em_dir = out / "emissive_decay"
    em = run_case(
        exe,
        em_dir,
        {
            "scene": "emissive_room",
            "disable_lights": True,
            "capture_frames": [0, 31, 32, 64, 96],
        },
    )
    old_p = rois["emissive_room"]["old_patch"]
    new_p = rois["emissive_room"]["new_patch"]
    e0_old = lum(roi_mean(load_raw(em_dir, em, "f000", "diffuse_indirect"), old_p))
    e0_new = lum(roi_mean(load_raw(em_dir, em, "f000", "diffuse_indirect"), new_p))
    e31_old = lum(roi_mean(load_raw(em_dir, em, "f031", "diffuse_indirect"), old_p))
    e31_new = lum(roi_mean(load_raw(em_dir, em, "f031", "diffuse_indirect"), new_p))
    e96_new = lum(roi_mean(load_raw(em_dir, em, "f096", "diffuse_indirect"), new_p))
    record(
        "emissive_move_propagation",
        e0_old > e0_new * 1.5 and e31_new > e31_old * 1.5 and e31_new > e0_new * 1.5,
        {"f0_old": e0_old, "f0_new": e0_new, "f31_old": e31_old, "f31_new": e31_new},
    )
    record(
        "emissive_delete_decay_below_5pct",
        e31_new > 0.1 and e96_new < e31_new * 0.05,
        {"f31_new": e31_new, "f96_new": e96_new, "ratio": e96_new / max(e31_new, 1e-6)},
    )

    # 3. Multi-bounce radiosity A/B + World Radiance Cache check on emissive_room (sun on)
    rad_on_dir = out / "emissive_radiosity_on"
    rad_on = run_case(exe, rad_on_dir, {"scene": "emissive_room", "lumen_radiosity_enabled": True, "capture_frames": [0]})
    rad_off_dir = out / "emissive_radiosity_off"
    rad_off = run_case(exe, rad_off_dir, {"scene": "emissive_room", "lumen_radiosity_enabled": False, "capture_frames": [0]})

    indoor_roi = rois["emissive_room"]["indoor"]
    ind_rad_on = lum(roi_mean(load_raw(rad_on_dir, rad_on, "f000", "diffuse_indirect"), indoor_roi))
    ind_rad_off = lum(roi_mean(load_raw(rad_off_dir, rad_off, "f000", "diffuse_indirect"), indoor_roi))
    card_rad_on = float(load_raw(rad_on_dir, rad_on, "f000", "card_radiosity")[..., :3].max())
    card_rad_off = float(load_raw(rad_off_dir, rad_off, "f000", "card_radiosity")[..., :3].max())
    rc_img = load_raw(rad_on_dir, rad_on, "f000", "radiance_cache")
    rc_c0_max = float(rc_img[:256, :, :3].max())
    rc_c1_max = float(rc_img[256:, :, :3].max())
    record(
        "multi_bounce_radiosity_ab",
        ind_rad_on > ind_rad_off * 1.05 and card_rad_on > 0.1 and card_rad_off < 1e-5,
        {"indoor_on": ind_rad_on, "indoor_off": ind_rad_off, "card_rad_max_on": card_rad_on, "card_rad_max_off": card_rad_off},
    )
    record(
        "world_radiance_cache_populated",
        rc_c0_max > 0.05 and rc_c1_max > 0.05,
        {"cascade0_max": rc_c0_max, "cascade1_max": rc_c1_max},
    )

    # 4. Sky light indoor/outdoor occlusion A/B
    sky_on_dir = out / "sky_on"
    sky_on = run_case(
        exe,
        sky_on_dir,
        {
            "scene": "emissive_room",
            "disable_lights": True,
            "hide_emitter": True,
            "sky_ambient_test": True,
            "lumen_sky_light_enabled": True,
            "capture_frames": [0],
        },
    )
    sky_off_dir = out / "sky_off"
    sky_off = run_case(
        exe,
        sky_off_dir,
        {
            "scene": "emissive_room",
            "disable_lights": True,
            "hide_emitter": True,
            "sky_ambient_test": True,
            "lumen_sky_light_enabled": False,
            "capture_frames": [0],
        },
    )
    outdoor_roi = rois["emissive_room"]["outdoor"]
    sky_in_on = roi_mean(load_raw(sky_on_dir, sky_on, "f000", "diffuse_indirect"), indoor_roi)
    sky_out_on = roi_mean(load_raw(sky_on_dir, sky_on, "f000", "diffuse_indirect"), outdoor_roi)
    sky_in_off = roi_mean(load_raw(sky_off_dir, sky_off, "f000", "diffuse_indirect"), indoor_roi)
    sky_out_off = roi_mean(load_raw(sky_off_dir, sky_off, "f000", "diffuse_indirect"), outdoor_roi)
    record(
        "sky_light_indoor_occlusion",
        lum(sky_out_on) > lum(sky_in_on) * 1.4 and lum(sky_in_on) > 0.02 and lum(sky_out_off) < 1e-4 and lum(sky_in_off) < 1e-4,
        {
            "indoor_on": sky_in_on.tolist(),
            "outdoor_on": sky_out_on.tolist(),
            "indoor_off": sky_in_off.tolist(),
            "outdoor_off": sky_out_off.tolist(),
        },
    )

    # 5. Skinned mesh dynamic BLAS update test
    skin_dir = out / "skinned_blas"
    skin = run_case(
        exe,
        skin_dir,
        {
            "scene": "red_wall_door",
            "skinned_test": True,
            "lumen_screen_traces_enabled": False,
            "warmup_frames": 24,
            "capture_frames": [0, 32],
        },
    )
    center_roi = [0.4, 0.4, 0.6, 0.6]
    s0 = lum(roi_mean(load_raw(skin_dir, skin, "f000", "diffuse_indirect"), center_roi))
    s32 = lum(roi_mean(load_raw(skin_dir, skin, "f032", "diffuse_indirect"), center_roi))
    record(
        "skinned_mesh_dynamic_blas_update",
        s32 > s0 * 1.5 and s32 > 0.1,
        {"blocked_f0": s0, "unblocked_f32": s32},
    )

    # 6. Compare against UE 5.8.4 HW reference if present on disk
    ue_comparison = {}
    if UE_INDEX.exists():
        ue_rows = [json.loads(line) for line in UE_INDEX.read_text(encoding="utf-8").splitlines() if line.strip()]
        ue_lookup = {
            (r["backend"], r["scene"], r["repeat"], r["frame"], r["channel"]): Path(r["path"])
            for r in ue_rows
        }
        for scene_name, run_dir, run_data, frame_num, roi_name in [
            ("red_wall_door", rwd_on_dir, rwd_on, 0, "white_receiver"),
            ("red_wall_door", rwd_on_dir, rwd_on, 1, "white_receiver"),
            ("emissive_room", rad_on_dir, rad_on, 0, "indoor"),
            ("emissive_room", rad_on_dir, rad_on, 0, "outdoor"),
        ]:
            key = ("hw", scene_name, 0, frame_num, "diffuse_indirect")
            if key in ue_lookup and ue_lookup[key].exists():
                ue_img = np.load(ue_lookup[key])
                if ue_img.ndim == 3 and ue_img.shape[2] == 3:
                    ue_img = np.concatenate([ue_img, np.ones((*ue_img.shape[:2], 1), dtype=np.float32)], axis=2)
                ue_rgb = roi_mean(ue_img, rois[scene_name][roi_name])
                gd_rgb = roi_mean(load_raw(run_dir, run_data, f"f{frame_num:03d}", "diffuse_indirect"), rois[scene_name][roi_name])
                ue_comparison[f"{scene_name}_f{frame_num}_{roi_name}"] = {
                    "ue_hw_rgb": ue_rgb.tolist(),
                    "godot_hw_rgb": gd_rgb.tolist(),
                    "ue_lum": lum(ue_rgb),
                    "godot_lum": lum(gd_rgb),
                }

    with exe.open("rb") as f:
        sha = hashlib.file_digest(f, "sha256").hexdigest()

    summary = {
        "engine": str(exe),
        "sha256": sha,
        "adapter": rwd_on["adapter"],
        "passed": sum(1 for c in checks if c["passed"]),
        "total": len(checks),
        "checks": checks,
        "ue_hw_comparison": ue_comparison,
    }
    (out / "summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(f"\nPhase 3 summary: {summary['passed']}/{summary['total']} checks passed.")
    if ue_comparison:
        print("UE 5.8.4 HW comparison:", json.dumps(ue_comparison, indent=2))
    if summary["passed"] != summary["total"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
