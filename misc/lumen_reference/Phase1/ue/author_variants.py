"""Generate additional UE-only scenes from the already authored common maps."""

import json
import os
from pathlib import Path
import sys
import traceback

import unreal as u


HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import ue_special


def create(scene):
    base = "/Game/Phase1Generated/" + scene["id"]
    world = u.EditorLoadingAndSavingUtils.load_map(base)
    if not world or world.get_path_name().split(".")[0] != base:
        raise RuntimeError("Failed to load source map " + base)
    actor_system = u.get_editor_subsystem(u.EditorActorSubsystem)
    actors = {str(tag)[7:]: a for a in actor_system.get_all_level_actors()
              for tag in a.get_editor_property("tags") if str(tag).startswith("Phase1_")}

    def spawn(cls, position):
        x, y, z = position
        return actor_system.spawn_actor_from_class(cls, u.Vector(-100*z, 100*x, 100*y), u.Rotator(), False)

    variant = base + "_special"
    if scene["id"] == "reflection_steps":
        # Place the transmission fixture behind the camera and face the bright
        # checkerboard toward the rear mirror. Only reflected rays see it.
        mesh = u.load_asset("/Engine/BasicShapes/Cube")
        folder = "/Game/Phase1Generated/Materials"
        lib = u.EditorAssetLibrary
        glass_path = folder + "/M_refraction_pane"
        glass = (lib.load_asset(glass_path) if lib.does_asset_exist(glass_path) else
                 lib.duplicate_asset(folder + "/M_glass", glass_path))
        glass.set_editor_property("refraction_method", u.RefractionMode.RM_INDEX_OF_REFRACTION)
        edit = u.MaterialEditingLibrary
        index = edit.create_material_expression(glass, u.MaterialExpressionConstant)
        index.set_editor_property("r", 1.5)
        if not edit.connect_material_property(index, "", u.MaterialProperty.MP_REFRACTION):
            raise RuntimeError("Could not set refractive index")
        edit.recompile_material(glass)
        lib.save_loaded_asset(glass, only_if_is_dirty=False)

        def box(name, xyz, size, mat, yaw=0):
            a = spawn(u.StaticMeshActor, xyz)
            a.set_actor_label(name)
            a.set_editor_property("tags", [u.Name("Phase1_" + name)])
            c = a.static_mesh_component
            c.set_mobility(u.ComponentMobility.MOVABLE)
            c.set_static_mesh(mesh)
            c.set_material(0, mat)
            x, y, z = size
            a.set_actor_scale3d(u.Vector(z, x, y))
            a.set_actor_rotation(u.Rotator(0, 0, yaw), False)
            return name

        panes = [box("pane_A", [0, 2, 5.8], [9, 6, .14], glass, 18),
                 box("pane_B", [0, 2, 7.5], [9, 6, .16], glass, -23)]
        checker = [u.load_asset(folder + "/M_emitter"), u.load_asset(folder + "/M_dark")]
        for i in range(16):
            for j in range(6):
                box(f"marker_{i}_{j}", [(i-7.5)*.7, .35+j*.7, 9.2], [.7,.7,.15], checker[(i+j)%2])
        details = {"panes": panes, "ior": 1.5, "checker": [16, 6], "behind_camera": True}
    elif scene["id"] == "emissive_room":
        sky = spawn(u.SkyLight, [0, 3, 0])
        comp = sky.get_component_by_class(u.SkyLightComponent)
        cube = u.load_asset("/Engine/MapTemplates/Sky/DaylightAmbientCubemap")
        if not isinstance(cube, u.TextureCube):
            raise RuntimeError("Expected fixed daylight cubemap")
        comp.set_mobility(u.ComponentMobility.MOVABLE)
        comp.set_editor_property("source_type", u.SkyLightSourceType.SLS_SPECIFIED_CUBEMAP)
        comp.set_cubemap(cube)
        comp.set_intensity(1.0)
        actors["sun"].get_component_by_class(u.DirectionalLightComponent).set_intensity(0.0)
        actors["emissive_panel"].set_actor_hidden_in_game(True)
        details = {"sky": cube.get_path_name(), "intensity": 1.0, "sun": 0, "emitter_hidden": True}
    else:
        details = ue_special.augment(scene, actors, spawn)
    if not u.EditorLoadingAndSavingUtils.save_map(world, variant):
        raise RuntimeError("Failed to save augmented map")
    return {"map": variant, "details": details}


suite = json.loads((HERE.parent / "suite.json").read_text(encoding="utf-8"))
result = {}
output = Path(os.environ["PHASE1_VARIANT_REPORT"])
for scene in suite["scenes"]:
    if scene["id"] not in ("foliage_skin_groom", "terrain_far_field", "emissive_room", "reflection_steps"):
        continue
    selected = os.environ.get("PHASE1_VARIANT_SCENE")
    if selected and scene["id"] != selected:
        continue
    try:
        result[scene["id"]] = create(scene)
    except Exception:
        result[scene["id"]] = {"error": traceback.format_exc()}
    output.write_text(json.dumps(result, indent=2), encoding="utf-8")
