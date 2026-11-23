# Phase 6 · Special Features, Large World & Alternative Final Gatherers Validation Results

- **Date**: 2026-11-23
- **GPU / Driver**: AMD Radeon RX 7900 XTX (`Vulkan 1.4.349`, Windows Forward+)
- **Binary**: `bin/godot.windows.template_debug.x86_64.exe`
- **Evidence**: `F:/LumenReferenceBuild/Evidence/Phase6/run3`

## Summary: 14 / 14 PASSED (0 Errors / 0 Vulkan Validation Errors)

| Check | Status | Key Measurements |
|---|---|---|
| `two_sided_foliage_backface_diffuse` | PASS | `foliage_backface` ON `6.71902` vs OFF `0.00000`; `final` ON `2.41283` vs OFF `0.00075` |
| `subsurface_scattering_skin` | PASS | SSS ON `[0.28021, 0.01470, 0.00142]` vs OFF `[0.00106, 0.00013, 0.00002]` (deferred Lumen preserved) |
| `clearcoat_dual_lobe_ab` | PASS | Cyan specular peak ON `10.4375` vs OFF `4.1992`; closure diag `1.000` (2 closures) vs `0.502` (1 closure) |
| `multi_closure_layered_material` | PASS | Clearcoat + Anisotropy layered closure diag `1.000`, mean abs diff vs single closure `0.6130` |
| `anisotropic_tangent_90deg_rotation` | PASS | Horizontal/Vertical reflection energy ratio `0° = 3.3116` → `90° = 0.2979` (11.1× axis rotation) |
| `hair_groom_voxel_occlusion_ab` | PASS | 64³ Hair Voxel grid ON `0.13975` vs OFF `1.28778` (9.2× voxel transmittance occlusion) |
| `front_layer_translucency_and_water_reflections` | PASS | `front_layer` HW Glass `18.0781` / Water `18.0938`; SW Glass `18.0781` / Water `20.6094` |
| `translucency_volume_gi_volumetric_fog_ab` | PASS | Volumetric Fog + Lumen 32×18×32 Translucency Volume ON `[2.85395, 0.02049, 0.00882]` vs OFF `[0, 0, 0]` |
| `heightfield_terrain_tracing_ab` | PASS | 128×128 World Heightfield (forced SW) ON `2.86174` vs OFF `3.23230` |
| `far_field_hidden_proxy_hit_evidence` | PASS | Hidden layer-20 proxy (`mask=0x04`): `5,220` far-hit pixels at `245.40–255.61 m` (`spec=2.8071`) vs `0` hits (`spec=0.0`) OFF |
| `large_world_teleport_and_return_convergence` | PASS | `f0` red `[1.6179, 0.0116, 0.0063]` → `f12` (+300 m) blue `[0.0070, 0.0590, 1.7923]` → `f36` returned red `[1.7026, 0.0122, 0.0066]` |
| `multi_view_subviewport_and_reflection_probe` | PASS | Main VP red GI `[1.6980, 0.0077, 0.0619]` + SubViewport blue GI `[0.0677, 0.0329, 1.6740]` + active ReflectionProbe |
| `irradiance_field_gather_vs_screen_probe` | PASS | `gather_diag`: ScreenProbe `[1,0,0]` (`15.2518`) vs IrradianceField `[0,1,0]` (`9.1014`) |
| `experimental_restir_gather_and_sw_fallback` | PASS | ReSTIR HW `[0,0,1]` (`14.1561`) vs forced-SW automatic fallback to ScreenProbe `[1,0,0]` (`15.0167`) |

## Key Architecture Additions
- **Special-Material Extended G-Buffer**: Preserves 100% of Godot's native forward direct lighting (`deferred_compatible` untouched), while a post-forward pass (`_render_lumen_special_gbuffer`) writes packed Backlight/Foliage, SSS, Clearcoat (strength + roughness), Anisotropy (signed strength + 8-bit tangent angle), and Multi-Closure metadata into `lumen_deferred/*`.
- **Front-Layer Translucency & Single-Layer Water**: Captures the closest transparent layer into `lumen_front_layer/*` seeded from opaque scene depth, then traces HW/SW reflections (`LumenReflections::render_front_layer`) and composites Fresnel-weighted reflections additively onto the HDR color buffer.
- **Translucency Volume GI + Volumetric Fog**: `lumen_translucency_volume.glsl` populates a frustum-aligned `32×18×32` RGBA16F irradiance grid, injected directly into Godot's `volumetric_fog_process.glsl` (binding 22) via `Fog::VolumetricFogSettings::lumen_translucency_volume`.
- **Large World**: `LumenSceneRT` assigns layer-20 hidden proxies / distant geometry to dedicated Far-Field TLAS `mask = 0x04` (recording per-pixel `far_hit_evidence` with UE-matching negative hit distance); `LumenSDF` builds `128×128` R32F terrain Heightfield (`lumen_heightfield_build.glsl`) and `64³` R16F Hair/Groom Voxel density grid (`lumen_hair_voxel_build.glsl`).
- **Alternative Final Gatherers**: `ENV_LUMEN_GATHER_IRRADIANCE_FIELD` integrates the 2-cascade World Radiance Cache directly; `ENV_LUMEN_GATHER_RESTIR` executes 2-pass spatiotemporal reservoir resampling (`lumen_restir_gather.glsl`) gated by Vulkan `SUPPORTS_RAY_QUERY` + hardware tracing mode, falling back automatically to Screen Probe Gather in Software mode.
