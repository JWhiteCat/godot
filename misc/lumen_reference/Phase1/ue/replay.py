"""Run inside an uncooked -game process, with one scene and independent history."""

import json
import os
import traceback
from pathlib import Path

import unreal as u


out = Path(os.environ["PHASE1_REPLAY"])
config = json.loads((out / "config.json").read_text(encoding="utf-8"))
scene = config["scene"]
settings = config["settings"]
state = {"ticks": 0, "actions": [], "dumps": []}
world = None
actors = {}
samples = settings["capture_frames"]

# Include pass labels without dumping intermediate BVHs or probe atlases.
filters = [
    "*BasePassParallel*@SceneColor", "*RenderLight*@SceneColor",
    "*DiffuseIndirectComposite*@*", "*Tonemap*@*",
    "*TraceMeshSDFs*@NoSuchResource", "*HardwareRayTracing*@NoSuchResource",
    "*TraceGlobalSDF*@NoSuchResource", "*FarField*@NoSuchResource",
    "*HairStrands*@NoSuchResource", "*Voxelization*@NoSuchResource",
    "*SingleLayerWater*@NoSuchResource", "*VolumetricFog*@NoSuchResource",
] + config.get("extra_filters", [])


def vector(p):
    return u.Vector(-100 * p[2], 100 * p[0], 100 * p[1])


def console(command):
    u.SystemLibrary.execute_console_command(world, command)


def camera_pose(pose):
    camera = actors["camera"]
    origin = vector(pose["position"])
    camera.set_actor_location(origin, False, False)
    camera.set_actor_rotation(u.MathLibrary.find_look_at_rotation(origin, vector(pose["target"])), False)


def configure():
    global world
    world = next(w for w in u.ObjectIterator(u.World) if w.get_path_name().startswith("/Game/Phase1Generated/"))
    for actor in u.GameplayStatics.get_all_actors_of_class(world, u.Actor):
        for tag in actor.get_editor_property("tags"):
            if str(tag).startswith("Phase1_"):
                actors[str(tag)[7:]] = actor
    player = u.GameplayStatics.get_player_controller(world, 0)
    player.set_view_target_with_blend(actors["camera"], 0.0)
    camera_pose(scene["camera"])
    for name, intensity in config.get("initial_light_intensities", {}).items():
        actors[name].light_component.set_intensity(intensity)
    for name in config.get("initial_hidden_actors", []):
        actors[name].set_actor_hidden_in_game(True)
    for command in [
        "Editor.AsyncAssetCompilationFinishAll", "r.SetNearClipPlane 10",
        "sg.GlobalIlluminationQuality 3", "sg.ReflectionQuality 3",
        "r.Lumen.HardwareRayTracing " + str(int(config["backend"] == "hw")),
        "r.Lumen.TraceMeshSDFs 1", "r.Lumen.ScreenProbeGather.TraceMeshSDFs 1",
        "r.ScreenPercentage 100", "r.AntiAliasingMethod 0", "r.DynamicRes.OperationMode 0",
        "r.DefaultFeature.AutoExposure 0", "r.EyeAdaptation.PreExposureOverride 1",
        "r.EyeAdaptationQuality 0", "r.MotionBlurQuality 0", "r.DepthOfFieldQuality 0",
        "r.BloomQuality 0", "r.LensFlareQuality 0", "r.VSync 0",
        "r.DumpGPU.RedumpInputs 1", "r.DumpGPU.Texture 2", "r.DumpGPU.Buffer 0",
        "r.DumpGPU.Upload 0", "r.DumpGPU.Explore 0", "r.DumpGPU.PassParameters 0",
        "r.DumpGPU.CameraCut 0", "r.DumpGPU.FrameDelay 0", "r.DumpGPU.Delay 0",
    ] + config.get("extra_cvars", []):
        console(command)
    state["map"] = world.get_path_name()
    state["camera"] = player.get_view_target().get_path_name()
    if player.get_view_target() != actors["camera"]:
        raise RuntimeError("Tagged camera is not the player view")


def tick(dt):
    if state.get("done"):
        return
    try:
        state["ticks"] += 1
        if state["ticks"] == 1:
            configure()
        # Slate tick follows GEngine->Tick. Mutations and the newly armed RDG
        # dump both take effect on the subsequent game frame.
        frame = state["ticks"] - 1 - settings["warmup_frames"]
        for key in scene["keyframes"]:
            if key["frame"] != frame:
                continue
            if "camera" in key:
                camera_pose(key["camera"])
            for name, props in key.get("objects", {}).items():
                if "position" in props:
                    actors[name].set_actor_location(vector(props["position"]), False, False)
                if "visible" in props:
                    actors[name].set_actor_hidden_in_game(not props["visible"])
            for name, props in key.get("lights", {}).items():
                actors[name].light_component.set_intensity(props["intensity"])
            state["actions"].append({"frame": frame, "engine_frame_before": u.SystemLibrary.get_frame_count(), "keyframe": key})
        if frame in samples and frame - 1 not in samples:
            count = 1
            while frame + count in samples:
                count += 1
            console("r.DumpGPU.FrameCount " + str(count))
            dump = out / f"f{frame:03}"
            console(f'DumpGPU -noexplorer -path="{dump.as_posix()}" -unified_filter="{"|".join(filters)}"')
            state["dumps"].append({"frame": frame, "count": count, "path": dump.as_posix(),
                                   "engine_frame_before": u.SystemLibrary.get_frame_count()})
        if frame >= max(samples) + 5:
            state["done"] = True
    except Exception:
        state.update(done=True, error=traceback.format_exc())
        u.log_error(state["error"])
    if state.get("done"):
        (out / "replay.json").write_text(json.dumps(state, indent=2), encoding="utf-8")
        console("QUIT")


handle = u.register_slate_pre_tick_callback(tick)
