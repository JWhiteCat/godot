"""UE Python -game probe of the pinned OpenWorld template's actual streamed landscapes."""
import json
import os
from pathlib import Path
import traceback

import unreal as u


out = Path(os.environ["PHASE1_LANDSCAPE"])
enabled = int(os.environ["PHASE1_HEIGHTFIELD"])
state = {"heightfield_tracing": enabled, "samples": []}
ticks = 0


def command(cmd):
    u.SystemLibrary.execute_console_command(world, cmd)


def move_camera(displacement):
    dest = anchor + u.Vector(displacement, 0, 0)
    cam.set_actor_location(dest, False, False)
    rot = u.MathLibrary.find_look_at_rotation(dest, dest + u.Vector(1600, 250, -600))
    cam.set_actor_rotation(rot, False)
    player.set_control_rotation(rot)


def tick(_delta):
    global ticks, world, cam, anchor, player
    ticks += 1
    try:
        if ticks == 1:
            world = next(w for w in u.ObjectIterator(u.World) if w.get_path_name().startswith("/Engine/Maps/Templates/OpenWorld."))
            player = u.GameplayStatics.get_player_controller(world, 0)
            cam = player.get_view_target()
            anchor = cam.get_actor_location() + u.Vector(0, 0, 550)
            move_camera(0)
            for cmd in ("r.Lumen.HardwareRayTracing 0", "r.Lumen.ScreenProbeGather.ScreenTraces 0",
                        "r.Lumen.Reflections.ScreenTraces 0", f"r.LumenScene.Heightfield.Tracing {enabled}",
                        "r.EyeAdaptation.PreExposureOverride 1", "r.ScreenPercentage 100", "r.AntiAliasingMethod 0",
                        "r.DumpGPU.Upload 0","r.DumpGPU.Explore 0","r.DumpGPU.Buffer 0",
                        "r.DumpGPU.PassParameters 0","r.DumpGPU.Texture 2", "r.DumpGPU.FrameDelay 0"):
                command(cmd)
        if ticks in (130, 260):
            move_camera(75000 if ticks == 130 else 0)
        if ticks in (120, 250, 380):
            proxies = u.GameplayStatics.get_all_actors_of_class(world, u.LandscapeStreamingProxy)
            position = u.GameplayStatics.get_player_camera_manager(world, 0).get_camera_location()
            name = f"f{ticks}"
            state["samples"].append({"frame": ticks, "camera_cm": [position.x,position.y,position.z],
                                     "proxies": sorted(p.get_path_name() for p in proxies), "dump": name})
            command(f'DumpGPU -oneframe -noexplorer -path="{(out/name).as_posix()}" '
                    '-unified_filter="*DiffuseIndirectComposite*@*|*TraceMeshSDFs*@NoResource"')
        if ticks < 388:
            return
    except Exception:
        state["error"] = traceback.format_exc()
        u.log_error(state["error"])
    (out / "landscape.json").write_text(json.dumps(state, indent=2), encoding="utf-8")
    command("QUIT")


handle = u.register_slate_pre_tick_callback(tick)
