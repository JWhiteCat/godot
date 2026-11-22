"""Author UE-only diagnostic maps after saving the shared geometric controls."""

from pathlib import Path

import unreal


def _asset(path, expected_class):
    name = path.rsplit("/", 1)[-1]
    asset = unreal.load_object(None, f"{path}.{name}")
    if not isinstance(asset, expected_class):
        raise RuntimeError(f"Expected {expected_class.__name__} at {path}")
    return asset


def _fit_actor(actor, component, anchor, target_size_cm):
    # Source meshes and grooms may have imported pivots well outside their bounds.
    unreal.SystemLibrary.execute_console_command(actor, "Editor.AsyncAssetCompilationFinishAll")
    actor.set_actor_location(actor.get_actor_location() + unreal.Vector(0, 0, 0.01), False, True)
    center, extent, _ = unreal.SystemLibrary.get_component_bounds(component)
    source_size = 2 * max(extent.x, extent.y, extent.z)
    if source_size <= 0:
        raise RuntimeError(f"No mesh bounds for {actor.get_actor_label()}")
    scale = target_size_cm / source_size
    location = actor.get_actor_location()
    actor.set_actor_scale3d(unreal.Vector(scale, scale, scale))
    actor.set_actor_location(anchor - (center - location) * scale, False, False)


def _strands():
    target = "/Game/Phase1Generated/Phase1RigidStrands"
    # The optional content ships in the pinned checkout. Mount just its packages;
    # all classes used by the strands asset are in the existing HairStrands plugin.
    root = Path(unreal.Paths.convert_relative_path_to_full(unreal.Paths.engine_dir()))
    content = root / "Plugins/MetaHuman/MetaHumanCharacter/Content"
    package = "/MetaHumanCharacter/Optional/Grooms/GroomAssets/Eyelashes/Eyelashes_S_Sparse/Eyelashes_S_Sparse"
    if not (content / (package.removeprefix("/MetaHumanCharacter/") + ".uasset")).is_file():
        raise FileNotFoundError(package)
    unreal.SystemLibrary.execute_console_command(
        None, f'PackageName.RegisterMountPoint /MetaHumanCharacter/ "{content.as_posix()}/"'
    )
    library = unreal.EditorAssetLibrary
    try:
        folder, name = target.rsplit("/", 1)
        if not library.does_directory_exist(folder):
            library.make_directory(folder)
        if library.does_asset_exist(target):
            groom = _asset(target, unreal.GroomAsset)
        else:
            source = _asset(package, unreal.GroomAsset)
            groom = unreal.AssetToolsHelpers.get_asset_tools().duplicate_asset(name, folder, source)
        if not isinstance(groom, unreal.GroomAsset):
            raise RuntimeError("Could not create the project-local strands asset")
        material = _asset("/HairStrands/Materials/HairDefaultMaterial", unreal.MaterialInterface)
        slots = list(groom.get_editor_property("hair_groups_materials"))
        for slot in slots:
            slot.set_editor_property("material", material)
        groom.set_editor_property("hair_groups_materials", slots)
        groups = list(groom.get_editor_property("hair_groups_lod"))
        for group in groups:
            lods = list(group.get_editor_property("LODs"))
            for lod in lods:
                lod.set_editor_property("visible", True)
                lod.set_editor_property("binding_type", unreal.GroomBindingType.RIGID)
                lod.set_editor_property("geometry_type", unreal.GroomGeometryType.STRANDS)
            group.set_editor_property("LODs", lods)
        groom.set_editor_property("hair_groups_lod", groups)
        rendering = list(groom.get_editor_property("hair_groups_rendering"))
        for group in rendering:
            shadow = group.get_editor_property("shadow_settings")
            shadow.set_editor_property("voxelize", True)
            group.set_editor_property("shadow_settings", shadow)
        groom.set_editor_property("hair_groups_rendering", rendering)
        if not library.save_loaded_asset(groom, only_if_is_dirty=False):
            raise RuntimeError("Could not save the project-local strands asset")
        return groom
    finally:
        unreal.SystemLibrary.execute_console_command(
            None, f'PackageName.UnregisterMountPoint /MetaHumanCharacter/ "{content.as_posix()}/"'
        )


def augment(scene, actors, spawn):
    """Return authored inputs; the capture must separately establish GPU participation."""
    if scene["id"] == "foliage_skin_groom":
        positions = {obj["id"]: obj["position"] for obj in scene["objects"]}
        groom = _strands()
        strands_actor = spawn(unreal.GroomActor, positions["groom_anchor"])
        strands_actor.set_actor_label("Phase1_Strands")
        strands = strands_actor.get_component_by_class(unreal.GroomComponent)
        strands.set_groom_asset(groom)
        # A freshly spawned component may still have the placeholder actor's
        # bounds until recreation after the groom's async resources are ready.
        unreal.SystemLibrary.execute_console_command(strands_actor, "Editor.AsyncAssetCompilationFinishAll")
        strands.set_visibility(True)
        _fit_actor(strands_actor, strands, actors["groom_anchor"].get_actor_location(), 100.0)
        actors["groom_anchor"].set_actor_hidden_in_game(True)

        folder = "/Engine/Tutorial/SubEditors/TutorialAssets/Character"
        mesh = _asset(f"{folder}/TutorialTPP", unreal.SkeletalMesh)
        walk = _asset(f"{folder}/Tutorial_Walk_Fwd", unreal.AnimSequence)
        skinned_actor = spawn(unreal.SkeletalMeshActor, positions["deforming_subject"])
        skinned_actor.set_actor_label("Phase1_SkeletalWalk")
        skin = skinned_actor.get_component_by_class(unreal.SkeletalMeshComponent)
        skin.set_skeletal_mesh_asset(mesh)
        skin.override_animation_data(walk, True, True, 0.0, 1.0)
        _fit_actor(skinned_actor, skin, actors["deforming_subject"].get_actor_location(), 145.0)
        actors["deforming_subject"].set_actor_hidden_in_game(True)
        return {
            "groom": groom.get_path_name(),
            "skeletal_mesh": mesh.get_path_name(),
            "animation": walk.get_path_name(),
            "animation_seconds_at_start": 0.0,
        }

    if scene["id"] == "terrain_far_field":
        proxy = actors["far_proxy"]
        mesh = proxy.get_component_by_class(unreal.StaticMeshComponent)
        mesh.set_editor_property("ray_tracing_far_field", True)
        if not mesh.get_editor_property("ray_tracing_far_field"):
            raise RuntimeError("Ray tracing far field flag was not applied")
        # UE admits hidden far-field primitives to the far TLAS. Hide the raster
        # copy so screen traces cannot accidentally reproduce the intended marker.
        proxy.set_actor_hidden_in_game(True)
        return {"far_field_actor": proxy.get_actor_label(), "hidden_in_game": True}

    return {}
