"""UE game-mode probe for baked surface lighting and standalone Lumen reflections."""

import json
import os
import traceback
from pathlib import Path

import unreal as u


out = Path(os.environ["PHASE1_BAKED_OUT"])
content = Path(u.Paths.convert_relative_path_to_full(u.Paths.engine_plugins_dir())) / "Runtime/NetworkPredictionExtras/Content"
target_map = "/NetworkPredictionExtras/Maps/ReallyEmpty"
world = None
count = 0
result = {"map": target_map, "states": ["baked", "volumetric_lightmap_off", "reflection_off"]}
floor = None


def command(w, cmd):
    u.SystemLibrary.execute_console_command(w, cmd)


def tick(dt):
    global world, count, floor
    if "done" in result:
        return
    try:
        worlds = [w for w in u.ObjectIterator(u.World) if w.get_path_name() != "/Script/Engine.Default__World"]
        if "requested_travel" not in result:
            initial = next(w for w in worlds if "/Game/Phase1Generated/" in w.get_path_name())
            command(initial, f'PackageName.RegisterMountPoint /NetworkPredictionExtras/ "{content.as_posix()}/"')
            u.GameplayStatics.open_level(initial, target_map)
            result["requested_travel"] = True
            return
        if world is None:
            world = next((w for w in worlds if w.get_path_name().startswith(target_map + ".")), None)
            if world is None:
                return
        count += 1
        if count == 1:
            meshes = u.GameplayStatics.get_all_actors_of_class(world, u.StaticMeshActor)
            floor = next(a for a in meshes if "Floor" in a.static_mesh_component.static_mesh.get_name())
            component = floor.static_mesh_component
            result["receiver"] = component.get_path_name()
            result["receiver_mesh"] = component.static_mesh.get_path_name()
            result["receiver_initial_mobility"] = str(component.mobility)
            textures = [tex for tex in u.ObjectIterator(u.LightMapTexture2D)
                        if "ReallyEmpty_BuiltData" in tex.get_path_name()]
            result["loaded_lightmaps"] = [tex.get_path_name() for tex in textures]
            if not textures or component.mobility != u.ComponentMobility.STATIC:
                raise RuntimeError("Expected the source map's loaded surface lightmap and static floor")
            origin, extent, _ = u.SystemLibrary.get_component_bounds(component)
            top = origin + u.Vector(0, 0, extent.z)
            pos = top + u.Vector(-175, 0, 180)
            player = u.GameplayStatics.get_player_controller(world, 0)
            pawn = u.GameplayStatics.get_player_pawn(world, 0)
            if not pawn:
                pawn = player.get_spectator_pawn()
            pawn.set_actor_location(pos, False, True)
            player.set_control_rotation(u.MathLibrary.find_look_at_rotation(pos, top))
            for cmd in [
                "Editor.AsyncAssetCompilationFinishAll", "r.DynamicGlobalIlluminationMethod 0",
                "r.ReflectionMethod 1", "r.Lumen.HardwareRayTracing 1", "r.Lumen.HardwareRayTracing.LightingMode 2",
                "r.Lumen.Reflections.MaxRoughnessToTrace 1", "r.Lumen.Reflections.ScreenTraces 0",
                "r.EyeAdaptation.PreExposureOverride 1", "r.AntiAliasingMethod 0", "r.BloomQuality 0",
                "r.DepthOfFieldQuality 0", "r.MotionBlurQuality 0", "r.LensFlareQuality 0",
                "r.ScreenPercentage 100", "r.DumpGPU.Buffer 0", "r.DumpGPU.PassParameters 0",
                "r.DumpGPU.Explore 0", "r.DumpGPU.Upload 0", "r.DumpGPU.RedumpInputs 1",
                "ShowFlag.VolumetricLightmap 1",
            ]:
                command(world, cmd)
        if count == 85:
            command(world, "ShowFlag.VolumetricLightmap 0")
        if count == 169:
            command(world, "ShowFlag.VolumetricLightmap 1")
            command(world, "r.ReflectionMethod 0")
        if count in (80, 164, 248):
            mode = {80: "baked", 164: "volumetric_lightmap_off", 248: "reflection_off"}[count]
            cam = u.GameplayStatics.get_player_camera_manager(world, 0)
            result[mode + "_camera"] = str(cam.get_camera_location()) + " " + str(cam.get_camera_rotation())
            path = out / mode
            command(world, f'DumpGPU -noexplorer -path="{path.as_posix()}" -unified_filter="*@NoResource|*BasePassParallel*@SceneColor|*Tonemap*@*|*DiffuseIndirectComposite*@SceneDepthZ|*DiffuseIndirectComposite*@GBufferA|*@Lumen.Reflections.SpecularIndirect"')
        if count >= 254:
            result["done"] = True
    except Exception:
        result.update(done=False, error=traceback.format_exc())
    if "done" in result:
        (out / "probe.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
        command(world, "QUIT")


handle = u.register_slate_pre_tick_callback(tick)
