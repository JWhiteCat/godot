"""Read UE 5.8 D3D12 DumpGPU resources. Float32 .npy retains signed HDR values."""
import argparse
import json
from pathlib import Path
import re

import numpy as np


def objects(path):
    # DumpGPU appends JSON objects without an enclosing JSON array.
    data = path.read_text(encoding="utf-8-sig").strip()
    index = 0
    decoder = json.JSONDecoder()
    while index < len(data):
        value, index = decoder.raw_decode(data, index)
        yield value
        while index < len(data) and data[index].isspace():
            index += 1


def unsigned_float(packed, bits):
    # R11G11B10_FLOAT stores five exponent bits and an unsigned significand.
    mask = (1 << bits) - 1
    exp = (packed >> bits) & 31
    mant = (packed & mask).astype(np.float32)
    value = np.ldexp(mant / (1 << bits) + (exp != 0), np.maximum(exp.astype(int), 1) - 15)
    return np.where(exp == 31, np.where(mant == 0, np.inf, np.nan), value).astype(np.float32)


class Dump:
    def __init__(self, root):
        self.root = root
        if (root / "Base/Status.txt").read_text().strip() != "ok":
            raise ValueError(f"Incomplete GPU dump: {root}")
        self.passes = list(objects(root / "Base/Passes.json"))
        self.desc = {d["UniqueResourceName"]: d for d in objects(root / "Base/ResourceDescs.json")}
        self.inputs = {}
        self.outputs = {}
        versions = {}
        for p in self.passes:
            for ref in p.get("InputResources", []):
                filename = root / "Resources" / f"{ref}.v{p['Pointer']}.bin"
                # A read/write target's version at the pass pointer is its OUTPUT.
                if ref not in p.get("OutputResources", []) and filename.exists():
                    version = p["Pointer"]
                else:
                    version = versions.get(ref, "0" * 20)
                self.inputs[p["Pointer"], ref] = version
            for ref in p.get("OutputResources", []):
                self.outputs[p["Pointer"], ref] = p["Pointer"]
                versions[ref] = p["Pointer"]

    def texture(self, p, name, *, output=False):
        group = "OutputResources" if output else "InputResources"
        refs = {ref for ref in p.get(group, []) if ref.endswith(".mip0") and
                self.desc[ref.split(".")[0]]["Name"] == name}
        if len(refs) != 1:
            raise ValueError(f"{p['EventName']}: expected exactly one {group} entry for {name}, got {refs}")
        ref = refs.pop()
        d = self.desc[ref.split(".")[0]]
        version = (self.outputs if output else self.inputs)[p["Pointer"], ref]
        file = self.root / "Resources" / f"{ref}.v{version}.bin"
        h, w, fmt = d["ExtentY"], d["ExtentX"], d["Format"]
        if fmt == "PF_FloatRGBA":
            data = np.fromfile(file, "<f2").reshape(h, w, 4)[:, :, :3].astype(np.float32)
        elif fmt in ("PF_FloatRGB", "PF_FloatR11G11B10"):
            n = np.fromfile(file, "<u4").reshape(h, w)
            data = np.stack([unsigned_float(n, 6), unsigned_float(n >> 11, 6),
                             unsigned_float(n >> 22, 5)], axis=-1)
        elif fmt == "PF_A2B10G10R10":
            n = np.fromfile(file, "<u4").reshape(h, w)
            data = np.stack([(n >> shift) & 1023 for shift in (0, 10, 20)], axis=-1).astype(np.float32) / 1023
        elif fmt == "PF_B8G8R8A8":
            data = np.fromfile(file, "u1").reshape(h, w, 4)[..., [2, 1, 0, 3]].astype(np.float32) / 255
        elif fmt in ("PF_DepthStencil", "PF_R32_FLOAT"):
            data = np.fromfile(file, "<f4").reshape(h, w)
        else:
            raise ValueError(f"Unsupported D3D12 format {fmt} for {file}")
        return data, {"event": p["EventName"], "texture": name, "format": fmt,
                      "binary": file.relative_to(self.root).as_posix()}


def decode(root, out, near_m, pre_exposure, dimensions, frame_index=0):
    d = Dump(root)
    def frame(p):
        for scope in p.get("ParentEventScopes", []):
            match = re.match(r"Frame (\d+)\b", scope)
            if match:
                return int(match[1])
        return None
    frames = sorted({frame(p) for p in d.passes if frame(p) is not None})
    view = [p for p in d.passes if frame(p) == frames[frame_index]]
    def selected(prefix):
        return [p for p in view if p["EventName"].startswith(prefix)]
    composites = selected("DiffuseIndirectComposite(")
    if len(composites) != 1:
        raise ValueError("Expected one main-view diffuse indirect composite")
    comp = composites[0]
    values = {}
    def save(channel, data, semantic, sources):
        if data.shape[:2] != dimensions or not np.isfinite(data).all():
            raise ValueError(f"{channel}: unexpected extent or nonfinite sample")
        out.mkdir(parents=True, exist_ok=True)
        path = out / (channel + ".npy")
        np.save(path, data.astype("<f4", copy=False))
        values[channel] = {"path": str(path.resolve()), "semantic": semantic, "sources": sources}

    z, src = d.texture(comp, "SceneDepthZ")
    depth = np.divide(near_m, z, out=np.zeros_like(z), where=z > 0)
    save("depth", depth, "linear_view_depth_m_zero_background", [src])
    packed, src = d.texture(comp, "GBufferA")
    n = 2 * packed - 1
    n /= np.maximum(np.linalg.norm(n, axis=2, keepdims=True), 1e-12)
    n[z == 0] = 0
    save("normal", np.stack([n[..., 1], n[..., 2], -n[..., 0]], axis=-1),
         "world_normal_godot_xyz_zero_background", [src])
    for channel, name, semantic in [
        ("diffuse_indirect", "Lumen.ScreenProbeGather.DiffuseIndirect", "ue_front_diffuse_lighting_before_material"),
        ("reflection", "Lumen.Reflections.SpecularIndirect", "ue_opaque_lumen_specular_before_material"),
    ]:
        data, src = d.texture(comp, name)
        valid = (data < [65024.0, 65024.0, 64512.0]).all(axis=2) & (z > 0)
        save(channel, np.where(valid[..., None], data, 0) / pre_exposure, semantic, [src])
        mask = out / (channel + "_valid.npy")
        np.save(mask, valid)
        values[channel]["mask"] = str(mask.resolve())
    tonemap = selected("Tonemap ")
    if len(tonemap) == 1:
        names = {d.desc[r.split(".")[0]]["Name"] for r in tonemap[0]["InputResources"]}
        candidates = names & {"SceneColor", "PostDOFTranslucency.SceneColor"}
        if len(candidates) != 1:
            raise ValueError(f"Unrecognized tonemap scene-color inputs: {names}")
        data, src = d.texture(tonemap[0], candidates.pop())
        save("final", data / pre_exposure, "linear_scene_rgb_before_tonemap", [src])
    # For these authored opaque scenes the base pass contains self-emission.
    # Difference across the direct light draws excludes that self-emission.
    lights = selected("RenderLight ")
    base = selected("BasePassParallel")
    if lights and base:
        a, before = d.texture(base[-1], "SceneColor", output=True)
        b, after = d.texture(lights[-1], "SceneColor", output=True)
        save("direct", (b - a) / pre_exposure, "opaque_scene_color_gain_base_to_last_deferred_light", [before, after])
    return values


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("dump", type=Path)
    ap.add_argument("output", type=Path)
    ap.add_argument("--near-m", type=float, required=True)
    ap.add_argument("--pre-exposure", type=float, required=True)
    ap.add_argument("--width", type=int, default=384)
    ap.add_argument("--height", type=int, default=216)
    ap.add_argument("--frame-index", type=int, default=0)
    args = ap.parse_args()
    if args.near_m <= 0 or args.pre_exposure <= 0:
        ap.error("near plane and pre-exposure must be positive")
    channels = decode(args.dump, args.output, args.near_m, args.pre_exposure, (args.height, args.width), args.frame_index)
    (args.output / "channels.json").write_text(json.dumps(channels, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()
