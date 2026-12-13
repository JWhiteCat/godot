#!/usr/bin/env python3
"""
Arknights: Endfield RenderDoc (.rdc) Asset Extractor for Godot 4.7 EndField Demo.

Uses local RenderDoc Python API (Python 3.10 + renderdoc.pyd) to extract:
  - Skinned character submeshes (PostVS world-space positions, normals, tangents, UV0/UV1)
  - Artist-baked tangent-space smooth outline normals (from IA TEXCOORD4 / TEXCOORD2 SNORM)
    packed into glTF COLOR_0 (RGB = smooth_normal * 0.5 + 0.5)
  - All bound character textures, 32x32x32 3D Shadow LUTs (1024x32), Diffuse/Specular Ramps,
    Face 3-channel SDF & Mask, Hair Split Normal & Brow Mask, Eye Matcap, Studio Env Matcap
  - Reference intermediate pass images (GBuffer OctNormal, SSShadow, Final Swapchain)
  - Output manifest.json for automatic 1:1 material binding in Godot endfield_demo

Extracted files are written into endfield_demo/rdc_extracted/ (gitignored).
"""

import argparse
import json
import math
import os
import struct
import subprocess
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple


def load_renderdoc(rd_dir: str):
    if sys.platform == "win32":
        if not os.path.isdir(rd_dir):
            raise FileNotFoundError(f"RenderDoc directory not found: {rd_dir}")
        os.add_dll_directory(rd_dir)
        pymod = os.path.join(rd_dir, "pymodules")
        if os.path.isdir(pymod):
            sys.path.insert(0, pymod)
        else:
            sys.path.insert(0, rd_dir)
    import renderdoc as rd
    return rd


def save_texture_png(rd, ctrl, res_id, out_path: Path, slice_idx: int = 0, mip: int = 0) -> bool:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    ts = rd.TextureSave()
    ts.resourceId = res_id
    ts.destType = rd.FileType.PNG
    ts.mip = mip
    ts.slice.sliceIndex = slice_idx
    ts.alpha = rd.AlphaMapping.Preserve
    res = ctrl.SaveTexture(ts, str(out_path))
    return res == rd.ResultCode.Succeeded


def decode_snorm8(b: int) -> float:
    s = b - 256 if b >= 128 else b
    return max(-1.0, s / 127.0)


def write_glb(
    out_path: Path,
    positions: List[Tuple[float, float, float]],
    normals: List[Tuple[float, float, float]],
    tangents: List[Tuple[float, float, float, float]],
    uv0: List[Tuple[float, float]],
    uv1: Optional[List[Tuple[float, float]]],
    colors0: List[Tuple[float, float, float, float]],
    indices: List[int],
    mesh_name: str,
):
    """Write a minimal valid GLB 2.0 file with POSITION, NORMAL, TANGENT, TEXCOORD_0, COLOR_0."""
    out_path.parent.mkdir(parents=True, exist_ok=True)
    nverts = len(positions)
    nidx = len(indices)

    min_p = [min(p[i] for p in positions) for i in range(3)]
    max_p = [max(p[i] for p in positions) for i in range(3)]

    bin_chunks = bytearray()
    buffer_views = []
    accessors = []

    def append_view(data: bytes, target: int) -> int:
        while len(bin_chunks) % 4 != 0:
            bin_chunks.append(0)
        offset = len(bin_chunks)
        bin_chunks.extend(data)
        idx = len(buffer_views)
        buffer_views.append({
            "buffer": 0,
            "byteOffset": offset,
            "byteLength": len(data),
            "target": target,
        })
        return idx

    # Indices (UINT32)
    idx_bytes = struct.pack(f"<{nidx}I", *indices)
    bv_idx = append_view(idx_bytes, 34963)
    acc_idx = len(accessors)
    accessors.append({
        "bufferView": bv_idx,
        "componentType": 5125,
        "count": nidx,
        "type": "SCALAR",
        "min": [min(indices)],
        "max": [max(indices)],
    })

    # Positions (VEC3)
    pos_bytes = b"".join(struct.pack("<3f", *p) for p in positions)
    bv_pos = append_view(pos_bytes, 34962)
    acc_pos = len(accessors)
    accessors.append({
        "bufferView": bv_pos,
        "componentType": 5126,
        "count": nverts,
        "type": "VEC3",
        "min": min_p,
        "max": max_p,
    })

    # Normals (VEC3)
    nrm_bytes = b"".join(struct.pack("<3f", *n) for n in normals)
    bv_nrm = append_view(nrm_bytes, 34962)
    acc_nrm = len(accessors)
    accessors.append({
        "bufferView": bv_nrm,
        "componentType": 5126,
        "count": nverts,
        "type": "VEC3",
    })

    # Tangents (VEC4)
    tan_bytes = b"".join(struct.pack("<4f", *t) for t in tangents)
    bv_tan = append_view(tan_bytes, 34962)
    acc_tan = len(accessors)
    accessors.append({
        "bufferView": bv_tan,
        "componentType": 5126,
        "count": nverts,
        "type": "VEC4",
    })

    # UV0 (VEC2)
    uv0_bytes = b"".join(struct.pack("<2f", *u) for u in uv0)
    bv_uv0 = append_view(uv0_bytes, 34962)
    acc_uv0 = len(accessors)
    accessors.append({
        "bufferView": bv_uv0,
        "componentType": 5126,
        "count": nverts,
        "type": "VEC2",
    })

    attrs = {
        "POSITION": acc_pos,
        "NORMAL": acc_nrm,
        "TANGENT": acc_tan,
        "TEXCOORD_0": acc_uv0,
    }

    if uv1 is not None:
        uv1_bytes = b"".join(struct.pack("<2f", *u) for u in uv1)
        bv_uv1 = append_view(uv1_bytes, 34962)
        acc_uv1 = len(accessors)
        accessors.append({
            "bufferView": bv_uv1,
            "componentType": 5126,
            "count": nverts,
            "type": "VEC2",
        })
        attrs["TEXCOORD_1"] = acc_uv1

    # COLOR_0 (VEC4) - carries smooth outline normal in tangent space: rgb = sn * 0.5 + 0.5
    col_bytes = b"".join(struct.pack("<4f", *c) for c in colors0)
    bv_col = append_view(col_bytes, 34962)
    acc_col = len(accessors)
    accessors.append({
        "bufferView": bv_col,
        "componentType": 5126,
        "count": nverts,
        "type": "VEC4",
    })
    attrs["COLOR_0"] = acc_col

    while len(bin_chunks) % 4 != 0:
        bin_chunks.append(0)

    gltf = {
        "asset": {"version": "2.0", "generator": "EndField RDC Extractor"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0, "name": mesh_name}],
        "meshes": [{
            "name": mesh_name,
            "primitives": [{
                "attributes": attrs,
                "indices": acc_idx,
                "mode": 4,
            }],
        }],
        "buffers": [{"byteLength": len(bin_chunks)}],
        "bufferViews": buffer_views,
        "accessors": accessors,
    }

    json_bytes = json.dumps(gltf, separators=(",", ":")).encode("utf-8")
    while len(json_bytes) % 4 != 0:
        json_bytes += b" "

    total_len = 12 + 8 + len(json_bytes) + 8 + len(bin_chunks)
    header = struct.pack("<III", 0x46546C67, 2, total_len)
    json_chunk = struct.pack("<II", len(json_bytes), 0x4E4F534A) + json_bytes
    bin_chunk = struct.pack("<II", len(bin_chunks), 0x004E4942) + bytes(bin_chunks)

    with open(out_path, "wb") as f:
        f.write(header)
        f.write(json_chunk)
        f.write(bin_chunk)


def find_action_by_eid(actions, eid: int):
    for a in actions:
        if a.eventId == eid:
            return a
        if a.children:
            hit = find_action_by_eid(a.children, eid)
            if hit is not None:
                return hit
    return None


def extract_draw_mesh(rd, ctrl, eid: int, part_name: str, is_overlay: bool = False, is_deferred_prop: bool = False, outline_eid: Optional[int] = None) -> Dict[str, Any]:
    ctrl.SetFrameEvent(eid, True)
    st = ctrl.GetPipelineState()
    vs_ref = st.GetShaderReflection(rd.ShaderStage.Vertex)
    postvs = ctrl.GetPostVSData(0, 0, rd.MeshDataStage.VSOut)

    # Determine PostVS offsets: SV_POSITION (systemValue == Position) is always placed first at offset 0.
    ordered_sigs = []
    for s in vs_ref.outputSignature:
        if s.systemValue == rd.ShaderBuiltin.Position:
            ordered_sigs.append(s)
    for s in vs_ref.outputSignature:
        if s.systemValue != rd.ShaderBuiltin.Position:
            ordered_sigs.append(s)

    offsets = {}
    ofs = 0
    for s in ordered_sigs:
        offsets[s.semanticIdxName] = (ofs, s.compCount, s.varType)
        ofs += s.compCount * 4

    stride = postvs.vertexByteStride
    nidx = postvs.numIndices

    # Read PostVS indices & vertices
    if postvs.indexResourceId != rd.ResourceId.Null() and postvs.indexByteStride > 0:
        idx_raw = ctrl.GetBufferData(postvs.indexResourceId, postvs.indexByteOffset, nidx * postvs.indexByteStride)
        fmt = f"<{nidx}H" if postvs.indexByteStride == 2 else f"<{nidx}I"
        raw_indices = list(struct.unpack(fmt, idx_raw))
        max_vert = max(raw_indices) + 1
    else:
        raw_indices = list(range(nidx))
        max_vert = nidx

    v_raw = ctrl.GetBufferData(postvs.vertexResourceId, postvs.vertexByteOffset, max_vert * stride)

    # Read artist-baked tangent-space smooth outline normal from the Outline drawcall's IA TEXCOORD2 (R8G8B8A8_SNORM)
    # Note: Main draws only bind TEXCOORD4 (prev-frame delta), NOT TEXCOORD2!
    ia_smooth = None
    if outline_eid is not None:
        try:
            ctrl.SetFrameEvent(outline_eid, True)
            ost = ctrl.GetPipelineState()
            v_inputs = ost.GetVertexInputs()
            vbs = ost.GetVBuffers()
            ib = ost.GetIBuffer()
            smooth_attr = None
            for attr in v_inputs:
                if attr.name == "TEXCOORD2" and "SNORM" in attr.format.Name():
                    smooth_attr = attr
                    break
            if smooth_attr is not None and smooth_attr.vertexBuffer < len(vbs):
                vb = vbs[smooth_attr.vertexBuffer]
                action = find_action_by_eid(ctrl.GetRootActions(), outline_eid)
                v_ofs = action.vertexOffset if action else 0
                ia_idx_count = action.numIndices if action else nidx
                ia_i_ofs = (action.indexOffset * ib.byteStride) if action else 0
                ia_idx_raw = ctrl.GetBufferData(ib.resourceId, ib.byteOffset + ia_i_ofs, ia_idx_count * ib.byteStride)
                ia_fmt = f"<{ia_idx_count}H" if ib.byteStride == 2 else f"<{ia_idx_count}I"
                ia_indices = struct.unpack(ia_fmt, ia_idx_raw)
                ia_min = min(ia_indices)
                ia_max = max(ia_indices)
                vb_start = vb.byteOffset + (ia_min + v_ofs) * vb.byteStride
                vb_len = (ia_max - ia_min + 1) * vb.byteStride
                vb_bytes = ctrl.GetBufferData(vb.resourceId, vb_start, vb_len)

                ia_smooth = [(0.0, 0.0, 1.0, 1.0)] * max_vert
                if len(ia_indices) == len(raw_indices):
                    for pv_idx, ia_v in zip(raw_indices, ia_indices):
                        base = (ia_v - ia_min) * vb.byteStride + smooth_attr.byteOffset
                        if base + 4 <= len(vb_bytes):
                            sx = decode_snorm8(vb_bytes[base + 0])
                            sy = decode_snorm8(vb_bytes[base + 1])
                            sz = math.sqrt(max(0.0, 1.0 - min(1.0, sx * sx + sy * sy)))
                            sw = decode_snorm8(vb_bytes[base + 3])
                            ia_smooth[pv_idx] = (sx, sy, sz, sw)
            ctrl.SetFrameEvent(eid, True)
        except Exception as e:
            print(f"  [warn] EID {eid} ({part_name}) outline TEXCOORD2 read skipped: {e}")
            ctrl.SetFrameEvent(eid, True)

    if is_deferred_prop:
        pos_ofs = offsets["TEXCOORD0"][0]
        uv0_ofs = offsets["TEXCOORD1"][0]
        uv1_ofs = None
        nrm_ofs = offsets["TEXCOORD5"][0] if "TEXCOORD5" in offsets else None
        tan_ofs = offsets["TEXCOORD6"][0] if "TEXCOORD6" in offsets else None
    else:
        pos_sem = "TEXCOORD2" if is_overlay else "TEXCOORD1"
        pos_ofs = offsets[pos_sem][0]
        uv0_ofs = offsets["TEXCOORD0"][0]
        # In EndField character shaders (cloth_03/cloth_04 EID 981/996), UV1 (TEXCOORD1) is output as
        # TEXCOORD5 (reg=0, mask=0b1100, compCount=2 -> v0.zw in PS)!
        uv1_ofs = offsets["TEXCOORD5"][0] if ("TEXCOORD5" in offsets and offsets["TEXCOORD5"][1] == 2) else None
        nrm_ofs = offsets["TEXCOORD2"][0] if (not is_overlay and "TEXCOORD2" in offsets) else None
        tan_ofs = offsets["TEXCOORD3"][0] if (not is_overlay and "TEXCOORD3" in offsets) else None

    positions = []
    normals = []
    tangents = []
    uv0 = []
    uv1 = [] if uv1_ofs is not None else None
    colors0 = []

    for vi in range(max_vert):
        base = vi * stride
        px, py, pz = struct.unpack_from("<3f", v_raw, base + pos_ofs)
        positions.append((px, py, pz))

        u, v = struct.unpack_from("<2f", v_raw, base + uv0_ofs)
        uv0.append((u, v))  # RenderDoc Unity D3D11 PNGs are stored bottom-up (row 0 = Unity v=0 = Godot UV.y=0)

        if uv1_ofs is not None:
            u2, v2 = struct.unpack_from("<2f", v_raw, base + uv1_ofs)
            uv1.append((u2, v2))

        if nrm_ofs is not None:
            nx, ny, nz = struct.unpack_from("<3f", v_raw, base + nrm_ofs)
            ln = math.sqrt(nx * nx + ny * ny + nz * nz)
            if ln > 1e-6:
                nx, ny, nz = nx / ln, ny / ln, nz / ln
            else:
                nx, ny, nz = 0.0, 1.0, 0.0
            normals.append((nx, ny, nz))
        else:
            normals.append((0.0, 0.0, 1.0))

        if tan_ofs is not None:
            tx, ty, tz, tw = struct.unpack_from("<4f", v_raw, base + tan_ofs)
            lt = math.sqrt(tx * tx + ty * ty + tz * tz)
            if lt > 1e-6:
                tx, ty, tz = tx / lt, ty / lt, tz / lt
            else:
                tx, ty, tz = 1.0, 0.0, 0.0
            tangents.append((tx, ty, tz, 1.0 if tw >= 0.0 else -1.0))
        else:
            tangents.append((1.0, 0.0, 0.0, 1.0))

        if ia_smooth is not None:
            sx, sy, sz, sw = ia_smooth[vi]
            colors0.append((sx * 0.5 + 0.5, sy * 0.5 + 0.5, sz * 0.5 + 0.5, 1.0))
        else:
            colors0.append((0.5, 0.5, 1.0, 1.0))

    return {
        "positions": positions,
        "normals": normals,
        "tangents": tangents,
        "uv0": uv0,
        "uv1": uv1,
        "colors0": colors0,
        "indices": raw_indices,
    }


def extract_frame2697(rd, rdc_path: Path, out_dir: Path):
    print(f"==> Opening {rdc_path}")
    cap = rd.OpenCaptureFile()
    st = cap.OpenFile(str(rdc_path), "", None)
    if st != rd.ResultCode.Succeeded:
        raise RuntimeError(f"OpenFile failed: {st}")
    st, ctrl = cap.OpenCapture(rd.ReplayOptions(), None)
    if st != rd.ResultCode.Succeeded:
        raise RuntimeError(f"OpenCapture failed: {st}")

    tex_map = {t.resourceId: t for t in ctrl.GetTextures()}

    # Known verified draw call mapping for frame2697.rdc (Laevatain studio showcase)
    parts = [
        {"name": "cloth_01_dress", "eid": 907, "outline_eid": 1076, "shader": "cloth", "cull": "disabled"},
        {"name": "skin_body", "eid": 926, "outline_eid": 1094, "shader": "skin", "cull": "back"},
        {"name": "face", "eid": 944, "outline_eid": 1112, "shader": "face", "cull": "back"},
        {"name": "cloth_02_coat", "eid": 963, "outline_eid": 1131, "shader": "cloth", "cull": "disabled"},
        {"name": "cloth_03_acc_a", "eid": 981, "outline_eid": 1149, "shader": "cloth", "cull": "disabled"},
        {"name": "cloth_04_acc_b", "eid": 996, "outline_eid": 1164, "shader": "cloth", "cull": "disabled"},
        {"name": "hair", "eid": 1015, "outline_eid": 1225, "shader": "hair", "cull": "back"},
        {"name": "brow", "eid": 1184, "shader": "brow", "cull": "back"},
        {"name": "eye", "eid": 1203, "shader": "eye", "cull": "back"},
        {"name": "overlay_shadow_a", "eid": 1315, "shader": "overlay_shadow", "cull": "back", "is_overlay": True},
        {"name": "overlay_shadow_b", "eid": 1329, "shader": "overlay_shadow", "cull": "back", "is_overlay": True},
        {"name": "prop_popsicle", "eid": 476, "shader": "prop_deferred", "cull": "back", "is_deferred_prop": True},
        {"name": "cloth_05_trans", "eid": 1391, "shader": "cloth_trans", "cull": "disabled"},
        {"name": "vfx_weapon_flame_a", "eid": 1426, "shader": "weapon_flame", "cull": "disabled", "is_deferred_prop": True},
        {"name": "vfx_weapon_flame_b", "eid": 1435, "shader": "weapon_flame", "cull": "disabled", "is_deferred_prop": True},
    ]

    extracted_meshes = {}
    all_positions = []
    for p in parts:
        print(f"  Extracting mesh: {p['name']} (EID {p['eid']}, outline={p.get('outline_eid')})")
        m = extract_draw_mesh(
            rd, ctrl, p["eid"], p["name"],
            is_overlay=p.get("is_overlay", False),
            is_deferred_prop=p.get("is_deferred_prop", False),
            outline_eid=p.get("outline_eid"),
        )
        extracted_meshes[p["name"]] = m
        if p["shader"] not in ("overlay_shadow", "prop_deferred", "weapon_flame", "cloth_trans"):
            all_positions.extend(m["positions"])

    # Compute character bounding box center (X, Z) and feet height (min Y) in Unity world space
    min_x = min(v[0] for v in all_positions)
    max_x = max(v[0] for v in all_positions)
    min_y = min(v[1] for v in all_positions)
    max_y = max(v[1] for v in all_positions)
    min_z = min(v[2] for v in all_positions)
    max_z = max(v[2] for v in all_positions)
    cx = 0.5 * (min_x + max_x)
    cz = 0.5 * (min_z + max_z)
    print(f"  Character bounds (Unity WS): X=[{min_x:.3f},{max_x:.3f}] Y=[{min_y:.3f},{max_y:.3f}] Z=[{min_z:.3f},{max_z:.3f}] height={max_y - min_y:.3f}m")

    # Convert Unity Left-Handed -> Godot Right-Handed (flip Z, flip winding) and save GLBs
    meshes_dir = out_dir / "meshes"
    textures_dir = out_dir / "textures"
    refs_dir = out_dir / "ref_passes"
    meshes_dir.mkdir(parents=True, exist_ok=True)
    textures_dir.mkdir(parents=True, exist_ok=True)
    refs_dir.mkdir(parents=True, exist_ok=True)

    saved_tex_cache: Dict[int, str] = {}
    srgb_png_paths = set()
    manifest_parts = []

    for p in parts:
        m = extracted_meshes[p["name"]]
        g_pos = [(x - cx, y - min_y, -(z - cz)) for (x, y, z) in m["positions"]]
        g_nrm = [(nx, ny, -nz) for (nx, ny, nz) in m["normals"]]
        g_tan = [(tx, ty, -tz, -tw) for (tx, ty, tz, tw) in m["tangents"]]

        # Flip triangle winding to keep front faces outward after Z-flip
        g_idx = []
        raw_i = m["indices"]
        for k in range(0, len(raw_i) - 2, 3):
            g_idx.extend((raw_i[k], raw_i[k + 2], raw_i[k + 1]))

        glb_rel = f"meshes/{p['name']}.glb"
        write_glb(
            out_dir / glb_rel,
            g_pos, g_nrm, g_tan, m["uv0"], m["uv1"], m["colors0"], g_idx, p["name"]
        )

        # Inspect & save bound PS textures for this part
        ctrl.SetFrameEvent(p["eid"], True)
        pipe = ctrl.GetPipelineState()
        ps_ref = pipe.GetShaderReflection(rd.ShaderStage.Pixel)
        ro = pipe.GetReadOnlyResources(rd.ShaderStage.Pixel)
        part_textures = {}
        for u in ro:
            tid = u.descriptor.resource
            if tid == rd.ResourceId.Null() or tid not in tex_map:
                continue
            t = tex_map[tid]
            # Skip render targets, depth targets, 3D GI volumes, 1x1 dummy textures, and cubemap arrays
            if t.dimension != 2 or t.arraysize != 1 or t.width <= 4:
                continue
            if (t.creationFlags & rd.TextureCategory.ColorTarget) or (t.creationFlags & rd.TextureCategory.DepthTarget):
                continue
            tid_int = int(tid)
            if tid_int not in saved_tex_cache:
                fname = f"tex_{tid_int}_{t.width}x{t.height}.png"
                ok = save_texture_png(rd, ctrl, tid, textures_dir / fname)
                if ok:
                    saved_tex_cache[tid_int] = f"textures/{fname}"
                    if "SRGB" in t.format.Name():
                        srgb_png_paths.add(str(textures_dir / fname))
            if tid_int in saved_tex_cache:
                slot = ps_ref.readOnlyResources[u.access.index].name if (ps_ref and u.access.index < len(ps_ref.readOnlyResources)) else f"t{u.access.index}"
                part_textures[slot] = {
                    "path": saved_tex_cache[tid_int],
                    "width": t.width,
                    "height": t.height,
                    "format": t.format.Name(),
                    "resource_id": tid_int,
                }

        # Also check hair brow mask from GBuffer pass (EID 427) if hair
        if p["name"] == "hair":
            ctrl.SetFrameEvent(427, True)
            pipe_gb = ctrl.GetPipelineState()
            for u in pipe_gb.GetReadOnlyResources(rd.ShaderStage.Pixel):
                tid = u.descriptor.resource
                if tid in tex_map:
                    t = tex_map[tid]
                    if t.dimension == 2 and t.arraysize == 1 and t.width >= 256 and not (t.creationFlags & (rd.TextureCategory.ColorTarget | rd.TextureCategory.DepthTarget)):
                        tid_int = int(tid)
                        if tid_int not in saved_tex_cache:
                            fname = f"tex_{tid_int}_{t.width}x{t.height}.png"
                            if save_texture_png(rd, ctrl, tid, textures_dir / fname):
                                saved_tex_cache[tid_int] = f"textures/{fname}"
                        if tid_int in saved_tex_cache:
                            part_textures[f"gbuffer_t{u.access.index}"] = {
                                "path": saved_tex_cache[tid_int],
                                "width": t.width,
                                "height": t.height,
                                "format": t.format.Name(),
                                "resource_id": tid_int,
                            }

        manifest_parts.append({
            "name": p["name"],
            "eid": p["eid"],
            "shader": p["shader"],
            "cull": p["cull"],
            "mesh": glb_rel,
            "vertex_count": len(g_pos),
            "triangle_count": len(g_idx) // 3,
            "textures": part_textures,
        })

    # Export reference intermediate passes (matching PDF Page 3)
    ref_eids = [
        ("01_gbuffer_octnormal", 427, 3),   # RT3 = OctNormal
        ("02_ss_shadow", 806, 0),           # SSShadow
        ("03_forward_body", 996, 0),        # Body + Face + Cloth
        ("04_forward_hair", 1015, 0),       # + Opaque Hair
        ("05_body_outline", 1164, 0),       # + Body Outlines
        ("06_eyes_brows", 1203, 0),         # + Eyes & Brows
        ("07_hair_outline", 1225, 0),       # + Hair Outline
        ("08_overlay_shadow", 1329, 0),     # + OverlayShadow
        ("09_semitrans_bangs", 1370, 0),    # + SemiTrans Bangs
    ]
    ref_outputs = {}
    for label, eid, rt_idx in ref_eids:
        ctrl.SetFrameEvent(eid, True)
        pipe = ctrl.GetPipelineState()
        om = pipe.GetOutputTargets()
        if rt_idx < len(om) and om[rt_idx].resource != rd.ResourceId.Null():
            out_png = refs_dir / f"{label}.png"
            if save_texture_png(rd, ctrl, om[rt_idx].resource, out_png):
                ref_outputs[label] = f"ref_passes/{label}.png"

    # Also save final swapchain backbuffer at last action
    def last_eid(actions):
        res = 0
        for a in actions:
            res = max(res, a.eventId)
            if a.children:
                res = max(res, last_eid(a.children))
        return res

    end_eid = last_eid(ctrl.GetRootActions())
    ctrl.SetFrameEvent(end_eid, True)
    om_end = ctrl.GetPipelineState().GetOutputTargets()
    if om_end and om_end[0].resource != rd.ResourceId.Null():
        out_png = refs_dir / "10_final_frame.png"
        if save_texture_png(rd, ctrl, om_end[0].resource, out_png):
            ref_outputs["10_final_frame"] = "ref_passes/10_final_frame.png"

    # Extract Studio Reflection Cubemap tex_13101 (128x128x6 BC6_UFLOAT) -> 6 faces -> equirectangular panorama
    cubemap_equirect_rel = ""
    cube_tid = None
    for tid, t in tex_map.items():
        if int(tid) == 13101 and t.cubemap:
            cube_tid = tid
            break
    if cube_tid is not None:
        face_paths = []
        ok_all = True
        for fi in range(6):
            fp = textures_dir / f"cube_13101_face{fi}.png"
            ts = rd.TextureSave()
            ts.resourceId = cube_tid
            ts.destType = rd.FileType.PNG
            ts.mip = 0
            ts.slice.sliceIndex = fi
            ts.alpha = rd.AlphaMapping.Discard
            if ctrl.SaveTexture(ts, str(fp)) == rd.ResultCode.Succeeded:
                face_paths.append(str(fp))
            else:
                ok_all = False
        if ok_all and len(face_paths) == 6:
            equi_path = textures_dir / "studio_env_cubemap_equirect.png"
            cube_conv = (
                "import sys, math, numpy as np; from PIL import Image\n"
                "faces = [np.array(Image.open(p).convert('RGB'), dtype=np.float32)/255.0 for p in sys.argv[1:7]]\n"
                "W, H = 512, 256\n"
                "u = (np.arange(W, dtype=np.float32) + 0.5) / W * 2.0 * math.pi - math.pi\n"
                "v = (np.arange(H, dtype=np.float32) + 0.5) / H * math.pi\n"
                "uu, vv = np.meshgrid(u, v)\n"
                "dx = np.sin(vv) * np.sin(uu); dy = np.cos(vv); dz = np.sin(vv) * np.cos(uu)\n"
                "ax, ay, az = np.abs(dx), np.abs(dy), np.abs(dz)\n"
                "out = np.zeros((H, W, 3), dtype=np.float32)\n"
                "S = faces[0].shape[0]\n"
                "def samp(fidx, sc, tc, ma):\n"
                "    fu = np.clip((sc / np.maximum(ma, 1e-6) * 0.5 + 0.5) * (S - 1), 0, S - 1).astype(np.int32)\n"
                "    fv = np.clip((tc / np.maximum(ma, 1e-6) * 0.5 + 0.5) * (S - 1), 0, S - 1).astype(np.int32)\n"
                "    return faces[fidx][fv, fu]\n"
                "m0 = (ax >= ay) & (ax >= az) & (dx > 0); out[m0] = samp(0, -dz, -dy, ax)[m0]\n"
                "m1 = (ax >= ay) & (ax >= az) & (dx <= 0); out[m1] = samp(1, dz, -dy, ax)[m1]\n"
                "m2 = (ay > ax) & (ay >= az) & (dy > 0); out[m2] = samp(2, dx, dz, ay)[m2]\n"
                "m3 = (ay > ax) & (ay >= az) & (dy <= 0); out[m3] = samp(3, dx, -dz, ay)[m3]\n"
                "m4 = (az > ax) & (az > ay) & (dz > 0); out[m4] = samp(4, dx, -dy, az)[m4]\n"
                "m5 = (az > ax) & (az > ay) & (dz <= 0); out[m5] = samp(5, -dx, -dy, az)[m5]\n"
                "# Linear BC6 PNG -> IEC sRGB so Godot :source_color restores exact HDR cubemap\n"
                "srgb = np.where(out <= 0.0031308, out * 12.92, 1.055 * np.power(np.clip(out, 1e-7, 1.0), 1.0/2.4) - 0.055)\n"
                "Image.fromarray((np.clip(srgb, 0, 1) * 255 + 0.5).astype(np.uint8)).save(sys.argv[7])\n"
            )
            try:
                subprocess.run(["py", "-3.14", "-c", cube_conv, *face_paths, str(equi_path)], check=True)
                cubemap_equirect_rel = "textures/studio_env_cubemap_equirect.png"
                print(f"==> Extracted Studio reflection cubemap tex_13101 -> {equi_path}")
            except Exception as e:
                print(f"  [warn] Cubemap equirect stitch failed: {e}")

    # Save semantic texture lookup table (by verified resource IDs for frame2697)
    semantic_textures = {
        "studio_env_matcap": saved_tex_cache.get(20930, ""),
        "studio_env_cubemap": cubemap_equirect_rel,
        "skin_shadow_3dlut": saved_tex_cache.get(21241, ""),
        "skin_diff_ramp": saved_tex_cache.get(12423, ""),
        "cloth_shadow_3dlut": saved_tex_cache.get(21291, ""),
        "cloth_diff_ramp": saved_tex_cache.get(12415, ""),
        "cloth_spec_ramp": saved_tex_cache.get(12409, ""),
        "face_albedo": saved_tex_cache.get(25967, ""),
        "face_sdf_lightmap": saved_tex_cache.get(12402, ""),
        "face_sdf_mask": saved_tex_cache.get(20601, ""),
        "face_highlight_map": saved_tex_cache.get(20596, ""),
        "skin_albedo": saved_tex_cache.get(25929, ""),
        "skin_normal": saved_tex_cache.get(25932, ""),
        "hair_albedo": saved_tex_cache.get(25945, ""),
        "hair_metallic_gloss": saved_tex_cache.get(25956, ""),
        "hair_split_normal": saved_tex_cache.get(25970, ""),
        "hair_line_or_stroke": saved_tex_cache.get(20572, ""),
        "hair_diff_ramp": saved_tex_cache.get(12380, ""),
        "hair_spec_ramp": saved_tex_cache.get(16659, ""),
        "eye_albedo": saved_tex_cache.get(25974, ""),
        "eye_matcap": saved_tex_cache.get(25966, ""),
        "eye_diff_ramp": saved_tex_cache.get(12384, ""),
        "overlay_shadow_a": saved_tex_cache.get(20608, ""),
        "overlay_shadow_b": saved_tex_cache.get(21260, ""),
    }

    manifest = {
        "source_rdc": str(rdc_path),
        "character_name": "Laevatain",
        "height_meters": round(max_y - min_y, 4),
        "unity_center": [cx, min_y, cz],
        "semantic_textures": semantic_textures,
        "parts": manifest_parts,
        "ref_passes": ref_outputs,
    }
    manifest_path = out_dir / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")

    # RenderDoc SaveTexture(PNG) on BC7_SRGB / R8G8B8A8_SRGB writes already-linearized values [0..1]
    # into 8-bit PNG. Re-encode RGB channels Linear -> exact IEC 61966-2-1 sRGB so Godot's :source_color
    # decodes back to the exact GPU linear albedo/LUT values with zero double-gamma!
    if srgb_png_paths:
        conv_code = (
            "import sys, numpy as np; from PIL import Image\n"
            "for p in sys.argv[1:]:\n"
            "    im = Image.open(p)\n"
            "    arr = np.array(im, dtype=np.float32) / 255.0\n"
            "    rgb = arr[..., :3]\n"
            "    srgb = np.where(rgb <= 0.0031308, rgb * 12.92, 1.055 * np.power(np.clip(rgb, 1e-7, 1.0), 1.0 / 2.4) - 0.055)\n"
            "    arr[..., :3] = np.clip(srgb, 0.0, 1.0)\n"
            "    Image.fromarray((arr * 255.0 + 0.5).astype(np.uint8), mode=im.mode).save(p)\n"
        )
        try:
            subprocess.run(["py", "-3.14", "-c", conv_code, *sorted(srgb_png_paths)], check=True)
            print(f"==> Re-encoded {len(srgb_png_paths)} SRGB textures from RenderDoc linear PNG -> IEC sRGB")
        except Exception as e:
            print(f"  [warn] SRGB re-encode skipped ({e})")

    print(f"==> Extracted {len(manifest_parts)} meshes, {len(saved_tex_cache)} unique textures, {len(ref_outputs)} ref passes -> {manifest_path}")

    ctrl.Shutdown()
    cap.Shutdown()


def main():
    parser = argparse.ArgumentParser(description="Extract EndField character assets from RenderDoc captures.")
    parser.add_argument(
        "--rdc",
        default=r"F:\BaiduNetdiskDownload\终末地 帧\Endfield_TBeta_OS_2025.02.14_17.38.16_frame2697.rdc",
        help="Path to frame2697.rdc",
    )
    parser.add_argument(
        "--out",
        default=r"endfield_demo\rdc_extracted\frame2697",
        help="Output directory (gitignored)",
    )
    parser.add_argument(
        "--renderdoc-dir",
        default=r"D:\files\GitHub\renderdoc\x64\Release",
        help="Path to local RenderDoc Release dir containing renderdoc.dll and pymodules/",
    )
    args = parser.parse_args()

    rd = load_renderdoc(args.renderdoc_dir)
    rd.InitialiseReplay(rd.GlobalEnvironment(), [])
    try:
        extract_frame2697(rd, Path(args.rdc), Path(args.out))
    finally:
        rd.ShutdownReplay()


if __name__ == "__main__":
    main()
