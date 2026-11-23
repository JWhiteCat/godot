# Phase 5 · Software Distance Fields (Mesh SDF + Global SDF) Validation Results

- **Date**: 2026-11-23
- **GPU / Driver**: AMD Radeon RX 7900 XTX (`Vulkan 1.4.349`, Windows Forward+)
- **Binary**: `bin/godot.windows.template_debug.x86_64.exe`
- **Evidence**: `F:/LumenReferenceBuild/Evidence/Phase5/run4`
- **Tracing Mode**: Forced `Environment.LUMEN_TRACING_SOFTWARE` (zero `VK_KHR_ray_query` / `VK_KHR_acceleration_structure` BLAS/TLAS creation or binding!)

## Summary: 10 / 10 PASSED (0 Errors / 0 Vulkan Validation Errors)

| Check | Status | Key Measurements |
|---|---|---|
| `sw_offscreen_red_bleed_and_hit_source` | PASS | `f1_offscreen_rgb = [0.56068, 0.13213, 0.13216]`, `hit_source = [0.0000, 0.6826, 0.5136]` (0% screen, pure SDF + RC) |
| `sw_dynamic_door_occlusion_and_recovery` | PASS | `f1_open = 0.22324` → `f12_closed = 0.13254` → `f48_reopen = 0.20650` |
| `sw_thin_wall_occlusion_vs_gap` | PASS | `0.04m` thin wall blocked `0.00018` vs open gap `0.85027` (~4700× occlusion) |
| `sw_overlapping_instances` | PASS | `left = [1.23665, 0.03216, 0.84768]`, `right = [0.88300, 0.04237, 1.20187]`, `has_nan = false` |
| `sw_emitter_move_and_delete_decay` | PASS | `move_diff = 0.08335`, `lum_f0 = 0.27601` → `lum_f64 = 0.00866` (`decay = 3.14% < 5%`) |
| `sw_radiosity_multibounce` | PASS | `radiosity_on = 14.32349` vs `radiosity_off = 8.55649` (+67.4%) |
| `sw_dynamic_skinned_mesh_sdf` | PASS | `blocked = 0.01955` → `unblocked_after_bone_move = 0.63874` (32.7× jump on live bone deformation) |
| `sw_offscreen_reflection_tracking` | PASS | `f0: right 5.1003 vs left 0.0583` → `f16: left 0.6953 vs right 0.3113` |
| `sw_multibounce_mirror_reflection` | PASS | `bounce_1 = 0.00168` → `bounce_3 = 2.19534` (pure software recursive mirror-in-mirror) |
| `hw_vs_sw_red_bleed_consistency` | PASS | HW `[0.56666, 0.13265, 0.13264]` (`R/B=4.272`) vs SW `[0.56068, 0.13213, 0.13216]` (`R/B=4.242`), **SW/HW = 0.993 (99.3% match)** |

## Implementation Notes
- **`LumenSDF` (`lumen_sdf.{h,cpp}`)**: GPU compute triangle-mesh `16³` Mesh SDF generator (`lumen_mesh_sdf_gen.glsl`, 256-brick LRU streaming cache in `128×128×64` R16F 3D atlas, up to 8 brick builds/frame, dynamic skinned mesh rebuilds with tight posed AABB fitting) + 2-cascade `64×64×128` R16F Global SDF (`lumen_global_sdf_build.glsl`, `±16m` & `±64m` centered on camera).
- **Two-Level Software Tracer (`lumen_sdf_trace_inc.glsl`)**: Near-field per-instance AABB-pruned Mesh SDF detail tracing followed by far-field Global SDF cascade tracing, wired into all 5 Lumen ray-tracing passes (`lumen_card_radiosity`, `lumen_radiance_cache`, `lumen_screen_probe_trace`, `lumen_short_range_ao`, `lumen_reflections`).
- **Zero Hardware RT Dependency**: In `ENV_LUMEN_TRACING_SOFTWARE` mode (or on GPUs lacking `VK_KHR_ray_query`), `LumenSceneRT::update` skips all BLAS/TLAS creation and only populates the shared metadata/light SSBOs.
- **RenderingDevice Index Storage Buffer Support**: Enabled `index_buffer_owner` lookup in `RenderingDevice::uniform_set_create` for `UNIFORM_TYPE_STORAGE_BUFFER` when `BUFFER_CREATION_AS_STORAGE_BIT` is set, and unconditionally added `BUFFER_CREATION_AS_STORAGE_BIT` to mesh vertex/index buffers in `MeshStorage`.
