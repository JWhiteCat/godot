"""Analytic coverage of the shared opaque primitives, for camera/ROI registration."""
from copy import deepcopy

import numpy as np


def primary_hits(suite, scene, frame):
    scene = deepcopy(scene)
    settings = suite["settings"]
    camera = scene["camera"]
    objects = {o["id"]: o for o in scene["objects"]}
    for key in scene["keyframes"]:
        if key["frame"] <= frame:
            camera = key.get("camera", camera)
            for name, state in key.get("objects", {}).items():
                objects[name].update(state)
    pos = np.array(camera["position"], dtype=float)
    front = np.array(camera["target"]) - pos
    front /= np.linalg.norm(front)
    side = np.cross(front, [0, 1, 0])
    side /= np.linalg.norm(side)
    up = np.cross(side, front)
    w, h = settings["width"], settings["height"]
    y, x = np.mgrid[0:h, 0:w]
    t = np.tan(np.deg2rad(settings["vertical_fov_deg"]) * 0.5)
    ray = (front + side * ((2*x+1-w)*t/h)[..., None] + up * ((h-2*y-1)*t/h)[..., None])
    depth = np.full((h, w), np.inf)
    labels = np.zeros((h, w), dtype=np.int16)
    ids = ["background"] + list(objects)
    for i, o in enumerate(objects.values(), 1):
        if not o.get("visible", True) or suite["materials"][o["material"]]["model"] in ("glass", "water"):
            continue
        local = pos - np.array(o["position"])
        half = .5 * np.array(o["size"])
        if o["shape"] == "box":
            with np.errstate(divide="ignore", invalid="ignore"):
                lo, hi = (-half-local)/ray, (half-local)/ray
            enter = np.minimum(lo, hi).max(axis=2)
            leave = np.maximum(lo, hi).min(axis=2)
            dist = np.where((enter <= leave) & (leave > 0), np.where(enter > 0, enter, leave), np.inf)
        elif o["shape"] == "sphere":
            d, origin = ray / half, local / half
            a = np.sum(d*d, axis=2)
            b = np.sum(d*origin, axis=2)
            disc = b*b - a * (np.dot(origin, origin)-1)
            dist = np.where(disc >= 0, (-b-np.sqrt(np.maximum(disc, 0)))/a, np.inf)
        else:
            raise ValueError(o["shape"])
        hit = (dist > 0) & (dist < depth)
        depth[hit], labels[hit] = dist[hit], i
    return np.where(np.isfinite(depth), depth, 0), labels, ids
