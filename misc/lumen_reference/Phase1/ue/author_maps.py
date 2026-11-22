"""Run inside the reference editor to build local packages from suite.json."""

import json
import math
import os
import sys
import traceback
from pathlib import Path

import unreal as u


HERE = Path(__file__).resolve().parent
ROOT = "/Game/Phase1Generated"
ASSETS = u.get_editor_subsystem(u.EditorAssetSubsystem)
ACTORS = u.get_editor_subsystem(u.EditorActorSubsystem)
EDIT = u.MaterialEditingLibrary


def vector(xyz):
    x, y, z = xyz
    return u.Vector(-100 * z, 100 * x, 100 * y)


def constant(mat, prop, value, row):
    is_vector = isinstance(value, list)
    cls = u.MaterialExpressionConstant3Vector if is_vector else u.MaterialExpressionConstant
    node = EDIT.create_material_expression(mat, cls, -300, row * 130)
    node.set_editor_property("constant" if is_vector else "r", u.LinearColor(*value, 1) if is_vector else value)
    if not EDIT.connect_material_property(node, "", getattr(u.MaterialProperty, "MP_" + prop)):
        raise RuntimeError("Cannot wire material input " + prop)


def build_material(name, spec):
    path = ROOT + "/Materials/M_" + name
    mat = ASSETS.load_asset(path) if ASSETS.does_asset_exist(path) else None
    if mat is None:
        mat = u.AssetToolsHelpers.get_asset_tools().create_asset("M_" + name, ROOT + "/Materials", u.Material, u.MaterialFactoryNew())
    EDIT.delete_all_material_expressions(mat)
    model = spec["model"]
    shading = {"foliage": "MSM_TWO_SIDED_FOLIAGE", "clearcoat": "MSM_CLEAR_COAT", "skin": "MSM_SUBSURFACE",
               "water": "MSM_SINGLE_LAYER_WATER"}.get(model, "MSM_DEFAULT_LIT")
    mat.set_editor_property("shading_model", getattr(u.MaterialShadingModel, shading))
    mat.set_editor_property("two_sided", model in ("foliage", "glass", "water"))
    mat.set_editor_property("blend_mode", u.BlendMode.BLEND_TRANSLUCENT if model == "glass" else u.BlendMode.BLEND_OPAQUE)
    if model == "glass":
        mat.set_editor_property("translucency_lighting_mode", u.TranslucencyLightingMode.TLM_SURFACE_PER_PIXEL_LIGHTING)
    for i, (prop, value) in enumerate([("BASE_COLOR", spec["color"]), ("ROUGHNESS", spec["roughness"]),
                                       ("METALLIC", spec["metallic"]), ("EMISSIVE_COLOR", spec["emission"])]):
        constant(mat, prop, value, i)
    if model in ("foliage", "skin"):
        constant(mat, "SUBSURFACE_COLOR", spec["color"], 4)
    # The editor-only ClearCoat and ClearCoatRoughness inputs default to 1 and 0.1.
    if model == "anisotropic":
        constant(mat, "ANISOTROPY", 0.7, 4)
    if model == "glass":
        constant(mat, "OPACITY", 0.18, 4)
    if model == "water":
        water = EDIT.create_material_expression(mat, u.MaterialExpressionSingleLayerWaterMaterialOutput, 0, 500)
        node = EDIT.create_material_expression(mat, u.MaterialExpressionConstant3Vector, -300, 520)
        node.set_editor_property("constant", u.LinearColor(0.015, 0.006, 0.004, 1))
        pins = EDIT.get_material_expression_input_names(water)
        if not EDIT.connect_material_expressions(node, "", water, pins[1]):
            raise RuntimeError("Cannot wire Single Layer Water absorption")
    EDIT.recompile_material(mat)
    if not ASSETS.save_loaded_asset(mat, only_if_is_dirty=False):
        raise RuntimeError("Cannot save " + path)
    return mat


def spawn(cls, position):
    return ACTORS.spawn_actor_from_class(cls, vector(position), u.Rotator(), False)


def tag(actor, name):
    actor.set_actor_label(name)
    actor.set_editor_property("tags", [u.Name("Phase1_" + name)])
    return actor


def configure_camera(actor, camera):
    actor.set_actor_location(vector(camera["position"]), False, False)
    actor.set_actor_rotation(u.MathLibrary.find_look_at_rotation(vector(camera["position"]), vector(camera["target"])), False)


def build_scene(scene, materials, settings, variants):
    world = u.EditorLoadingAndSavingUtils.new_blank_map(False)
    actors = {}
    for obj in scene["objects"]:
        actor = tag(spawn(u.StaticMeshActor, obj["position"]), obj["id"])
        actors[obj["id"]] = actor
        comp = actor.static_mesh_component
        comp.set_mobility(u.ComponentMobility.MOVABLE)
        mesh = u.load_asset("/Engine/BasicShapes/" + {"box": "Cube", "sphere": "Sphere"}[obj["shape"]])
        comp.set_static_mesh(mesh)
        comp.set_material(0, materials[obj["material"]])
        x, y, z = obj["size"]
        actor.set_actor_scale3d(u.Vector(z, x, y))
        comp.set_collision_enabled(u.CollisionEnabled.NO_COLLISION)
    for light in scene["lights"]:
        point = light["type"] == "point"
        actor = tag(spawn(u.PointLight if point else u.DirectionalLight, light["position"]), light["id"])
        comp = actor.light_component
        comp.set_mobility(u.ComponentMobility.MOVABLE)
        if point:
            comp.set_editor_property("intensity_units", u.LightUnits.LUMENS)
            comp.set_attenuation_radius(3000)
        else:
            actor.set_actor_rotation(u.MathLibrary.find_look_at_rotation(vector(light["position"]), vector(light["target"])), False)
        comp.set_intensity(light["intensity"])
        comp.set_light_color(u.LinearColor(*light["color"], 1), False)
    if scene["id"] == "glass_water_fog":
        fog = spawn(u.ExponentialHeightFog, [0, 0, 0]).component
        fog.set_volumetric_fog(True)
        fog.set_fog_density(0.02)
        fog.set_fog_height_falloff(0.2)
    camera = tag(spawn(u.CameraActor, scene["camera"]["position"]), "camera")
    configure_camera(camera, scene["camera"])
    cc = camera.camera_component
    cc.set_editor_property("constrain_aspect_ratio", False)
    hfov = math.degrees(2 * math.atan(math.tan(math.radians(settings["vertical_fov_deg"]) / 2) * settings["width"] / settings["height"]))
    cc.set_field_of_view(hfov)
    # No player pawn in the measured image; select this camera explicitly at runtime.
    spawn(u.PlayerStart, [0, 100, 0])
    path = ROOT + "/" + scene["id"]
    if not u.EditorLoadingAndSavingUtils.save_map(world, path):
        raise RuntimeError("Cannot save map " + path)
    result = {"map": path, "objects": len(actors), "horizontal_fov_deg": hfov}
    if variants and scene["id"] in ("foliage_skin_groom", "terrain_far_field"):
        sys.path.insert(0, str(HERE.parent))
        import ue_special
        result["special"] = ue_special.augment(scene, actors, spawn)
        if not u.EditorLoadingAndSavingUtils.save_map(world, path + "_special"):
            raise RuntimeError("Cannot save special map " + path)
    return result


def run():
    suite = json.loads((HERE.parent / "suite.json").read_text(encoding="utf-8"))
    materials = {name: build_material(name, spec) for name, spec in suite["materials"].items()}
    results = {}
    for scene in suite["scenes"]:
        results[scene["id"]] = build_scene(scene, materials, suite["settings"], os.environ.get("PHASE1_SPECIAL") == "1")
    return results


out = Path(os.environ["PHASE1_AUTHOR_RESULT"])
try:
    result = {"passed": True, "scenes": run()}
except Exception:
    result = {"passed": False, "error": traceback.format_exc()}
    u.log_error(result["error"])
out.write_text(json.dumps(result, indent=2), encoding="utf-8")
