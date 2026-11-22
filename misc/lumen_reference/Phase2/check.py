"""Check the actual renderer outputs of the default, disabled and enabled paths."""

import argparse
import hashlib
import json
from pathlib import Path

import numpy as np
from PIL import Image


class Capture:
    def __init__(self, root):
        self.root = root
        self.meta = json.loads((root / "run.json").read_text(encoding="utf-8"))
        self.centers = self.meta["screen_centers"]

    def image(self, frame, channel):
        spec = self.meta["frames"][frame][channel]
        dtype = "<u4" if channel in ("gb_instance", "gb_instance_properties", "cards_owners") else "<f4"
        a = np.fromfile(self.root / f"{frame}-{channel}.raw", dtype=dtype)
        a = a.reshape(spec["height"], spec["width"], 4)
        if not np.isfinite(a).all():
            raise ValueError(f"Nonfinite values in {self.root}/{frame}-{channel}")
        return a

    def center(self, frame, channel, name):
        x, y = map(int, self.centers[name])
        return np.median(self.image(frame, channel)[y - 2 : y + 3, x - 2 : x + 3], axis=(0, 1))


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    for name in ("legacy", "default", "off", "on", "report"):
        ap.add_argument("--" + name, required=True, type=Path)
    args = ap.parse_args()
    old, default, off, on = [Capture(getattr(args, key)) for key in ("legacy", "default", "off", "on")]
    checks = {}

    def check(name, passed, observed):
        checks[name] = {"passed": bool(passed), "observed": observed}

    executables = {
        name: json.loads((capture.root / "executable.json").read_text(encoding="utf-8"))
        for name, capture in (("reference", old), ("default", default), ("off", off), ("on", on))
    }
    hashes = [executables[k]["sha256"] for k in ("default", "off", "on")]
    check(
        "same_candidate_executable",
        len(set(hashes)) == 1 and hashes[0] != executables["reference"]["sha256"],
        executables,
    )
    for name, other in (("default", default), ("off", off)):
        mismatch = []
        hashes = {}
        for frame in old.meta["frames"]:
            for channel in ("final", "depth"):
                a, b = old.image(frame, channel), other.image(frame, channel)
                if not np.array_equal(a, b):
                    mismatch.append([frame, channel, int(np.any(a != b, axis=2).sum()), float(abs(a - b).max())])
                hashes[frame + "-" + channel] = hashlib.sha256(b.tobytes()).hexdigest()
        check(name + "_equals_legacy", not mismatch, {"mismatches": mismatch, "sha256": hashes})
        extras = {f: sorted(set(c) - {"final", "depth"}) for f, c in other.meta["frames"].items()}
        check(name + "_allocates_no_optional_textures", not any(extras.values()), extras)
    # The post-transparent main view must preserve both shader-supplied lighting
    # and alpha blending even when the scene also contains deferred geometry.
    for obj in ("opaque", "emissive", "custom", "behind", "front", "glass", "water", "hair"):
        samples = {}
        for frame in ("initial", "sun_only", "shadowed", "lamp_only", "lighting_off", "glass_hidden"):
            a, b = old.center(frame, "final", obj)[:3], on.center(frame, "final", obj)[:3]
            samples[frame] = [a.tolist(), b.tolist(), float(abs(a - b).max())]
        good = all(np.allclose(a, b, atol=0.02, rtol=0.06) for a, b, _ in samples.values())
        check(obj + "_preserves_lighting", good, samples)
    errors = []
    gbuffer = {}
    try:
        for key in (
            "gb_albedo_metallic",
            "gb_normal_roughness",
            "gb_emission_specular",
            "gb_material",
            "gb_instance",
            "gb_instance_properties",
            "gb_depth",
            "gb_velocity",
            "gb_direct",
        ):
            gbuffer[key] = on.center("initial", key, "opaque").tolist()
        a = np.array(gbuffer["gb_albedo_metallic"])
        n = np.array(gbuffer["gb_normal_roughness"])
        e = on.center("initial", "gb_emission_specular", "emissive")[:3]
        ids = {k: on.center("initial", "gb_instance", k)[0] for k in ("opaque", "emissive", "custom", "water", "hair")}
        check(
            "surface_parameters",
            np.allclose(a, [0.68, 0.20, 0.06, 0.18], atol=0.015)
            and np.allclose(n, [0, 0, 1, 0.37], atol=0.015)
            and np.allclose(e, [0.1, 0.03, 0.75], atol=0.015),
            dict(gbuffer, emissive_rgb=e.tolist()),
        )
        check(
            "eligible_and_forward_only_coverage",
            ids["opaque"] > 0 and ids["emissive"] > 0 and all(ids[k] == 0 for k in ("custom", "water", "hair")),
            {k: int(v) for k, v in ids.items()},
        )
        layers = [
            int(on.center("initial", "gb_instance_properties", "opaque")[1]),
            int(on.center("layer_matched", "gb_instance_properties", "opaque")[1]),
        ]
        excluded = on.center("initial", "gb_instance_properties", "custom")[:2].astype(int).tolist()
        check(
            "stored_receiver_flags_and_layers",
            layers == [1, 2] and excluded == [0, 0],
            {"receiver_layers": layers, "excluded_flags_and_layers": excluded},
        )
        direct = {
            f: on.center(f, "gb_direct", "opaque")[:3] for f in ("initial", "sun_only", "lamp_only", "lighting_off")
        }
        check(
            "deferred_direct_light",
            max(direct["sun_only"]) > 0.1
            and max(direct["lamp_only"]) > 0.05
            and max(abs(direct["lighting_off"])) < 0.005
            and np.allclose(direct["initial"], direct["sun_only"] + direct["lamp_only"], atol=0.015, rtol=0.03),
            {k: v.tolist() for k, v in direct.items()},
        )
        masked = on.center("layer_masked", "gb_direct", "opaque")[:3]
        matched = on.center("layer_matched", "gb_direct", "opaque")[:3]
        check(
            "direct_receiver_layer_mask",
            max(abs(masked)) < 0.005 and np.allclose(matched, direct["initial"], atol=0.015, rtol=0.03),
            {"different_layers": masked.tolist(), "matching_layers": matched.tolist()},
        )
        scene_depth = on.center("initial", "depth", "opaque")[0]
        check(
            "device_depth",
            abs(gbuffer["gb_depth"][0] - scene_depth) < 1e-4,
            [float(scene_depth), gbuffer["gb_depth"][0]],
        )
        velocity = on.center("in_motion", "gb_velocity", "opaque")
        check("moving_surface_velocity", abs(velocity[0]) > 0.001 and abs(velocity[1]) < 0.001, velocity.tolist())
        # Validate the sign, units and geometric history, including disocclusion
        # at the stationary custom object in front of this moving face.
        frame, prior = "in_motion", "restored"
        previous_id = on.image(prior, "gb_instance")[..., 0]
        previous_z = on.image(prior, "gb_depth")[..., 0]
        prior_object = on.center(prior, "gb_instance", "opaque")[0]
        moving_face = on.image(frame, "gb_instance")[..., 0] == on.center(frame, "gb_instance", "opaque")[0]
        y, x = np.nonzero(moving_face & (on.image(frame, "gb_normal_roughness")[..., 2] > 0.995))
        current_z = on.image(frame, "gb_depth")[y, x, 0]
        motion = on.image(frame, "gb_velocity")[y, x, :2]
        height, width = previous_z.shape
        px = np.clip(np.rint(x + width * motion[:, 0]).astype(int), 0, width - 1)
        py = np.clip(np.rint(y + height * motion[:, 1]).astype(int), 0, height - 1)
        valid = (previous_id[py, px] == prior_object) & (np.abs(previous_z[py, px] - current_z) < 1e-5)
        stale = (previous_id[y, x] == prior_object) & (np.abs(previous_z[y, x] - current_z) < 1e-5)
        check(
            "previous_surface_reprojection",
            len(x) > 500 and valid.mean() > 0.90 and valid.sum() > stale.sum(),
            {"pixels": len(x), "valid": int(valid.sum()), "zero_velocity_control": int(stale.sum())},
        )
        native = on.center("native_motion", "native_velocity", "opaque")[:2]
        own = on.center("native_motion", "gb_velocity", "opaque")[:2]
        check(
            "native_compositor_velocity",
            abs(own[0]) > 0.001 and np.allclose(native, own, atol=0.0005),
            [native.tolist(), own.tolist()],
        )
    except (KeyError, OSError, ValueError) as e:
        errors.append("G-buffer: " + str(e))
    try:
        cards = {}
        for f, x in (("initial", 7), ("remote_moved", -7), ("material_changed", -7), ("removed", -7), ("restored", 7)):
            owners = on.image(f, "cards_owners")[:, 0, :]
            bounds = on.image(f, "cards_bounds")
            rows = np.flatnonzero((owners[:, 3] > 0) & (abs(bounds[:, 0, 0] - x) < 0.03))
            values = {"pages": rows.tolist()}
            if len(rows):
                values.update(
                    rids=np.unique(owners[rows, :2], axis=0).tolist(),
                    faces=owners[rows, 2].tolist(),
                    versions=owners[rows, 3].tolist(),
                    bounds=bounds[rows[0]].tolist(),
                )
                atlas = on.image(f, "cards_albedo")
                normals = on.image(f, "cards_normal")
                orm = on.image(f, "cards_orm")
                z = on.image(f, "cards_depth")
                emission = on.image(f, "cards_emission")
                tiles = []
                for page in rows:
                    y, u = divmod(int(page), atlas.shape[1] // 32)
                    rect = np.s_[y * 32 : y * 32 + 32, u * 32 : u * 32 + 32]
                    valid = atlas[rect][..., 3] > 0.5
                    tile = {"covered": int(valid.sum())}
                    if valid.any():
                        for name, tex in (
                            ("albedo", atlas),
                            ("normal", normals),
                            ("orm", orm),
                            ("depth", z),
                            ("emission", emission),
                        ):
                            tile[name] = np.median(tex[rect][valid], axis=0).tolist()
                    tiles.append(tile)
                values["tiles"] = tiles
            cards[f] = values
        for f in ("initial", "remote_moved", "material_changed", "restored"):
            c = cards[f]
            target = [0.8, 0.02, 0.78] if f == "material_changed" else [0.02, 0.85, 0.65]
            okay = len(c["pages"]) == 6 and len(c["rids"]) == 1 and sorted(c["faces"]) == list(range(6))
            okay = okay and all(
                t["covered"] >= 64
                and np.allclose(t["albedo"][:3], target, atol=0.035)
                and t["normal"][2] > 0.94
                and abs(t["orm"][1] - 0.61) < 0.035
                and t["orm"][2] < 0.03
                and max(abs(np.array(t["emission"][:3]))) < 0.01
                and 0 < t["depth"][0] < 0.1
                for t in c["tiles"]
            )
            check("offscreen_cards_" + f, okay, c)
        check("deletion_retires_pages", not cards["removed"]["pages"], cards["removed"])
        if all(cards[f]["pages"] for f in ("initial", "remote_moved", "material_changed", "restored")):
            check(
                "preserve_owner_then_retire",
                cards["initial"]["rids"]
                == cards["remote_moved"]["rids"]
                == cards["material_changed"]["rids"]
                != cards["restored"]["rids"],
                {k: v.get("rids") for k, v in cards.items()},
            )
            check(
                "material_edit_refreshes_versions",
                cards["remote_moved"]["versions"] != cards["material_changed"]["versions"],
                [cards["remote_moved"]["versions"], cards["material_changed"]["versions"]],
            )
            rid = cards["initial"]["rids"][0]
            retired = on.image("removed", "cards_owners")[:, 0, :]
            check(
                "removed_rid_has_no_live_pages",
                not np.any((retired[:, :2] == rid).all(axis=1) & (retired[:, 3] > 0)),
                rid,
            )
            cache_lighting = {}
            for frame in ("initial", "lighting_off"):
                atlas = on.image(frame, "cards_direct_diffuse")
                owners = on.image(frame, "cards_owners")[:, 0, :]
                rows = np.flatnonzero((owners[:, :2] == rid).all(axis=1) & (owners[:, 3] > 0))
                peaks = []
                for page in rows:
                    v, u = divmod(int(page), atlas.shape[1] // 32)
                    tile = atlas[v * 32 : v * 32 + 32, u * 32 : u * 32 + 32]
                    samples = tile[tile[..., 3] > 0.5, :3]
                    if samples.size:
                        peaks.append(float(samples.max()))
                cache_lighting[frame] = peaks
            check(
                "offscreen_direct_follows_lights",
                all(len(vals) == 6 for vals in cache_lighting.values())
                and max(cache_lighting["initial"]) > 0.05
                and max(cache_lighting["lighting_off"]) < 0.005,
                cache_lighting,
            )
        retired = on.image("removed", "cards_owners")[:, 0, 3] == 0
        masked = on.image("removed", "cards_albedo_valid")
        free = retired.reshape(masked.shape[0] // 32, masked.shape[1] // 32).repeat(32, axis=0).repeat(32, axis=1)
        peak = float(np.abs(masked[free, :3]).max())
        check("invalid_atlas_pages_black_for_debug", peak == 0.0, peak)
        for f, mode, key in [
            ("initial", "ALBEDO", "gb_albedo_metallic"),
            ("initial", "DIRECT_LIGHT", "gb_direct"),
            ("initial", "SURFACE_CACHE", "cards_albedo"),
            ("removed", "SURFACE_CACHE", "cards_albedo"),
        ]:
            img = np.asarray(Image.open(on.root / f"{f}-debug-{mode}.png").convert("RGB"), dtype=np.float32) / 255
            source = on.image(f, key)[..., :3].clip(0, 1)
            if mode == "SURFACE_CACHE":
                owners = on.image(f, "cards_owners")[:, 0, 3]
                tiles = owners.reshape(source.shape[0] // 32, source.shape[1] // 32)
                source = source * (tiles.repeat(32, axis=0).repeat(32, axis=1) > 0)[..., None]
            src = (
                np.asarray(
                    Image.fromarray(np.uint8(source * 255)).resize(
                        (img.shape[1], img.shape[0]), Image.Resampling.BILINEAR
                    ),
                    dtype=np.float32,
                )
                / 255
            )
            rho = float(np.corrcoef(img.ravel(), src.ravel())[0, 1]) if img.std() > 1e-6 and src.std() > 1e-6 else 0.0
            check("debug_" + f + "_" + mode, rho > 0.90, {"spatial_rgb_correlation": rho})
    except (KeyError, OSError, ValueError) as e:
        errors.append("surface cache: " + str(e))
    status = not errors and all(c["passed"] for c in checks.values())
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(
        json.dumps({"passed": status, "checks": checks, "errors": errors}, indent=2, allow_nan=False), encoding="utf-8"
    )
    print(json.dumps({"passed": status, "failed": [k for k, v in checks.items() if not v["passed"]], "errors": errors}))
    if not status:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
