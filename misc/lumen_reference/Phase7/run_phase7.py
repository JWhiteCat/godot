"""Phase 7 Debug Views, 1080p Performance Benchmarks, VRAM Reclamation & 600-Frame Soak Suite."""

import argparse
import json
import os
import shutil
import subprocess
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent


def run_bench(exe: Path, out_dir: Path, cfg: dict, resolution: str = "1920x1080") -> dict:
    out_dir.mkdir(parents=True, exist_ok=True)
    project = out_dir / "project"
    project.mkdir(exist_ok=True)
    cache = project / ".godot"
    cache.mkdir(exist_ok=True)
    (cache / "global_script_class_cache.cfg").write_text("list=[]\n", encoding="utf-8")
    for name in ("project.godot", "bench.tscn", "bench.gd"):
        shutil.copyfile(HERE / name, project / name)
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
        resolution,
        "--single-window",
        "--audio-driver",
        "Dummy",
        "--log-file",
        str(out_dir / "godot.log"),
    ]
    if cfg.get("mode", "perf") == "perf":
        cmd.append("--gpu-profile")
    cmd += [
        "--",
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
    return json.loads((out_dir / "result.json").read_text(encoding="utf-8"))


def summarize_times(samples: list) -> dict:
    arr = np.array(samples, dtype=np.float64)
    return {
        "p50_ms": round(float(np.percentile(arr, 50)), 3),
        "p95_ms": round(float(np.percentile(arr, 95)), 3),
        "mean_ms": round(float(arr.mean()), 3),
    }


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

    # 1. All 9 Lumen Debug Visualizations
    dv_dir = out / "debug_views"
    dv = run_bench(exe, dv_dir, {"mode": "debug_views", "lumen_tracing_mode": 1, "lumen_quality": 2}, resolution="640x360")
    all_non_empty = all(v["non_zero_ratio"] > 0.05 for v in dv["views"].values())
    record("all_9_lumen_debug_views", all_non_empty, dv["views"])

    # 2. 1080p Performance Benchmarks across Legacy OFF + HW (Low/Med/High/Epic) + SW (Low/Med/High/Epic)
    perf_configs = [
        ("legacy_off", {"lumen_gi_enabled": False, "lumen_reflection_enabled": False}),
        ("hw_low", {"lumen_tracing_mode": 1, "lumen_quality": 0}),
        ("hw_medium", {"lumen_tracing_mode": 1, "lumen_quality": 1}),
        ("hw_high", {"lumen_tracing_mode": 1, "lumen_quality": 2}),
        ("hw_epic", {"lumen_tracing_mode": 1, "lumen_quality": 3}),
        ("sw_low", {"lumen_tracing_mode": 2, "lumen_quality": 0}),
        ("sw_medium", {"lumen_tracing_mode": 2, "lumen_quality": 1}),
        ("sw_high", {"lumen_tracing_mode": 2, "lumen_quality": 2}),
        ("sw_epic", {"lumen_tracing_mode": 2, "lumen_quality": 3}),
    ]
    perf_results = {}
    for label, cfg in perf_configs:
        c = dict(cfg)
        c["mode"] = "perf"
        r = run_bench(exe, out / f"perf_1080p_{label}", c, resolution="1920x1080")
        stats = summarize_times(r["gpu_ms_samples"])
        stats["cpu_p50_ms"] = summarize_times(r["cpu_ms_samples"])["p50_ms"]
        stats["peak_vram_mib"] = round(r["peak_vram_mib"], 2)
        # Extract all non-trivial GPU pass averages
        stages = r.get("stage_means_ms", {})
        stats["stages_ms"] = {k: round(v, 3) for k, v in stages.items() if (v >= 0.005 or "Lumen" in k or k == "__total_gpu_ms__")}
        perf_results[label] = stats
        print(f"  1080p {label:10s}: GPU P50={stats['p50_ms']:6.3f}ms P95={stats['p95_ms']:6.3f}ms VRAM={stats['peak_vram_mib']:6.2f}MiB")

    record(
        "perf_1080p_quality_presets_hw_and_sw",
        bool(perf_results["hw_high"]["p50_ms"] > 0.0 and perf_results["sw_high"]["p50_ms"] > 0.0 and perf_results["hw_low"]["p50_ms"] <= perf_results["hw_epic"]["p50_ms"] * 1.15),
        {k: {"p50_ms": v["p50_ms"], "p95_ms": v["p95_ms"], "vram_mib": v["peak_vram_mib"]} for k, v in perf_results.items()},
    )

    # 3. 1080p Resource Reclamation when toggling Lumen OFF
    rec_r = run_bench(exe, out / "vram_reclaim_1080p", {"mode": "reclaim", "lumen_tracing_mode": 1, "lumen_quality": 2}, resolution="1920x1080")
    record(
        "vram_reclamation_on_lumen_disable",
        bool(rec_r["reclaimed_mib"] > 40.0),
        {k: round(rec_r[k], 2) for k in ("vram_on_mib", "vram_off_mib", "vram_re_on_mib", "reclaimed_mib")},
    )

    # 4. 600-Frame Dynamic Streaming & Churn Soak Test
    soak_r = run_bench(exe, out / "soak_600f", {"mode": "soak", "soak_frames": 600, "lumen_tracing_mode": 1, "lumen_quality": 2}, resolution="1280x720")
    vram_map = soak_r["vram_mib_by_frame"]
    vram_delta = abs(vram_map["f599"] - vram_map["f120"])
    soak_stats = summarize_times(soak_r["gpu_ms_samples"])
    record(
        "soak_600_frames_stability_and_vram",
        bool(vram_delta < 8.0 and soak_stats["p95_ms"] < 33.3),
        {"vram_mib": {k: round(v, 2) for k, v in vram_map.items()}, "vram_delta_f120_to_f599_mib": round(vram_delta, 3), **soak_stats},
    )

    passed = sum(1 for c in checks if c["passed"])
    summary = {"passed": passed, "total": len(checks), "checks": checks, "perf_1080p": perf_results}
    (out / "summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(f"\nPhase 7 Summary: {passed}/{len(checks)} PASSED")
    if passed != len(checks):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
