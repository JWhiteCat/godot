"""Measure TutorialTPP animated bones and same-camera GPU depth in the special game map."""

import json
import os
from pathlib import Path
import traceback

import unreal as u


output = Path(os.environ["PHASE1_SKIN_OUT"])
tick_count = 0
samples = {}
bone_names = []
world = actor = skin = camera = walk = None
filters = "|".join(["*DiffuseIndirectComposite*@SceneDepthZ", "*RayTracingDynamic*@None",
                    "*SkinCache*@None", "*HardwareRayTracing*@None", "*AccelerationStructure*@None",
                    "*RayTracingGeometr*@None", "*BuildBLAS*@None"])


def command(value):
    u.SystemLibrary.execute_console_command(world, value)


def xyz(v):
    return [v.x, v.y, v.z]


def transform(t):
    q = t.rotation
    return {"position_cm": xyz(t.translation), "rotation_xyzw": [q.x, q.y, q.z, q.w], "scale": xyz(t.scale3d)}


def init():
    global world, actor, skin, camera, walk, bone_names
    world = next(w for w in u.ObjectIterator(u.World) if w.get_path_name().startswith(
        "/Game/Phase1Generated/foliage_skin_groom_special."))
    actor, = u.GameplayStatics.get_all_actors_of_class(world, u.SkeletalMeshActor)
    skin = actor.get_component_by_class(u.SkeletalMeshComponent)
    for groom in u.GameplayStatics.get_all_actors_of_class(world, u.GroomActor):
        groom.set_actor_hidden_in_game(True)
    camera, = [a for a in u.GameplayStatics.get_all_actors_of_class(world, u.CameraActor)
               if "Phase1_camera" in map(str, a.get_editor_property("tags"))]
    walk = u.load_asset("/Engine/Tutorial/SubEditors/TutorialAssets/Character/Tutorial_Walk_Fwd")
    skin.play_animation(walk, True)
    skin.set_play_rate(0)
    skin.set_position(0, False)
    bone_names = [str(skin.get_bone_name(i)) for i in range(skin.get_num_bones())]
    if len(bone_names) < 5:
        raise ValueError("Missing skeletal hierarchy")
    center, _, _ = u.SystemLibrary.get_component_bounds(skin)
    origin = center + u.Vector(-220, -125, 28)
    camera.set_actor_location(origin, False, False)
    camera.set_actor_rotation(u.MathLibrary.find_look_at_rotation(origin, center), False)
    u.GameplayStatics.get_player_controller(world, 0).set_view_target_with_blend(camera, 0)
    for c in ["Editor.AsyncAssetCompilationFinishAll", "r.SetNearClipPlane 10", "r.ScreenPercentage 100",
              "r.AntiAliasingMethod 0", "r.Lumen.HardwareRayTracing 1", "r.Lumen.ScreenProbeGather.ScreenTraces 0",
              "r.MotionBlurQuality 0", "r.EyeAdaptation.PreExposureOverride 1", "r.DumpGPU.Texture 2",
              "r.DumpGPU.Buffer 0", "r.DumpGPU.RedumpInputs 1", "r.DumpGPU.PassParameters 0",
              "r.DumpGPU.FrameDelay 0", "r.DumpGPU.CameraCut 0", "r.DumpGPU.Upload 0", "r.DumpGPU.Explore 0"]:
        command(c)


def observe(label):
    bones = {b: transform(skin.get_socket_transform(b, u.RelativeTransformSpace.RTS_COMPONENT)) for b in bone_names}
    samples[label] = {"actor": transform(actor.get_actor_transform()), "camera": transform(camera.get_actor_transform()),
                      "pose_seconds": skin.get_position(), "bones": bones,
                      "engine_frame_before": u.SystemLibrary.get_frame_count(), "mesh": skin.get_skeletal_mesh_asset().get_path_name(),
                      "animation": walk.get_path_name(), "duration_seconds": walk.get_play_length()}
    folder = output / label
    command(f'DumpGPU -noexplorer -path="{folder.as_posix()}" -unified_filter="{filters}"')


def tick(_dt):
    global tick_count
    tick_count += 1
    try:
        if tick_count == 1:
            init()
        if tick_count == 65:
            observe("pose_a")
        if tick_count == 78:
            skin.set_position(walk.get_play_length() * .43, False)
            observe("transition")
        if tick_count == 86:
            observe("pose_b")
        if tick_count == 98:
            actor.set_actor_hidden_in_game(True)
        if tick_count == 108:
            observe("hidden")
        if tick_count < 115:
            return
        record = {"samples": samples}
    except Exception:
        record = {"error": traceback.format_exc(), "samples": samples}
        u.log_error(record["error"])
    (output / "poses.json").write_text(json.dumps(record, indent=2), encoding="utf-8")
    u.unregister_slate_pre_tick_callback(handle)
    command("QUIT")


handle = u.register_slate_pre_tick_callback(tick)
