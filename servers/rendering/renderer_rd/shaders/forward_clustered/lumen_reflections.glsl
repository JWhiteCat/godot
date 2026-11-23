#[compute]

#version 460

#VERSION_DEFINES

#ifdef LUMEN_TRACE_HARDWARE
#extension GL_EXT_ray_query : enable
#endif

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#include "lumen_common_inc.glsl"
#if defined(MODE_REFLECTION_TRACE) && defined(LUMEN_TRACE_SOFTWARE)
#define LUMEN_SOFTWARE_SDF_BINDINGS
#include "lumen_sdf_trace_inc.glsl"
#endif

layout(set = 0, binding = 0, std140) uniform LumenReflUBO {
	mat4 inv_projection;
	mat4 projection;
	mat4 cam_transform;
	mat4 inv_cam_transform;
	mat4 prev_view_proj;
	vec4 cascade0_origin_cell;
	vec4 cascade1_origin_cell;
	vec4 sky_color_energy;
	vec4 sky_params; // x=border, y=ibl_exp, z=z_near, w=0
	uvec4 screen_params; // x=w, y=h, z=tile_size, w=columns
	uvec4 trace_params; // x=frame_index, y=light_count, z=max_bounces, w=refraction_max_bounces
	uvec4 flags; // x=feature_flags, y=lighting_mode (0=SC, 1=HitRefl, 2=HitAll), z=quality, w=0
} refl_ubo;

// flags.x bits:
// bit 0: has_tlas
// bit 1: sky_enabled
// bit 2: use_sky_octmap
// bit 3: screen_traces_enabled
// bit 4: radiance_cache_enabled
// bit 5: gi_enabled
// bit 6: reset_history

#ifdef MODE_REFLECTION_TRACE

layout(set = 0, binding = 2) uniform sampler2D deferred_normal_tex;
layout(set = 0, binding = 3) uniform sampler2D deferred_depth_tex;
layout(set = 0, binding = 4) uniform usampler2D deferred_instance_tex;
layout(set = 0, binding = 5) uniform sampler2D prev_scene_color_tex;
layout(set = 0, binding = 6) uniform sampler2D diffuse_indirect_tex;
layout(set = 0, binding = 7) uniform sampler2D world_radiance_cache;
layout(set = 0, binding = 8) uniform sampler2DArray sky_octmap;

layout(set = 0, binding = 9) uniform sampler2D radiance_atlas;
layout(set = 0, binding = 10) uniform sampler2D radiosity_atlas;
layout(set = 0, binding = 11) uniform sampler2D albedo_atlas;
layout(set = 0, binding = 12) uniform sampler2D normal_atlas;
layout(set = 0, binding = 13) uniform sampler2D orm_atlas;
layout(set = 0, binding = 14) uniform sampler2D emission_atlas;
layout(set = 0, binding = 15) uniform sampler2D depth_atlas;
layout(set = 0, binding = 16) uniform usampler2D owners_tex;
layout(set = 0, binding = 17) uniform sampler2D bounds_tex;
layout(set = 0, binding = 18, std430) readonly buffer Instances {
	LumenRTInstance data[];
} rt_instances;
#ifdef LUMEN_TRACE_HARDWARE
layout(set = 0, binding = 19, std430) readonly buffer Lights {
	LumenCardLight data[];
} lights;
layout(set = 0, binding = 20) uniform accelerationStructureEXT tlas;
#endif

layout(set = 0, binding = 21, rgba16f) uniform writeonly image2D raw_specular_out;
layout(set = 0, binding = 22, rgba8) uniform writeonly image2D shading_mode_out;
layout(set = 0, binding = 23, rgba32f) uniform writeonly image2D far_hit_evidence_out;
layout(set = 0, binding = 28) uniform usampler2D deferred_props_tex;
layout(set = 0, binding = 29) uniform sampler2D deferred_material_tex;

vec3 reconstruct_world_pos(ivec2 px, float device_depth, out float out_linear_depth) {
	vec2 uv = (vec2(px) + 0.5) / vec2(refl_ubo.screen_params.xy);
	vec4 h = refl_ubo.inv_projection * vec4(uv * 2.0 - 1.0, device_depth, 1.0);
	vec3 view_pos = h.xyz / h.w;
	out_linear_depth = -view_pos.z;
	return (refl_ubo.cam_transform * vec4(view_pos, 1.0)).xyz;
}

vec3 eval_sky(vec3 dir) {
	if ((refl_ubo.flags.x & 2u) == 0u) {
		return vec3(0.0);
	}
	if ((refl_ubo.flags.x & 4u) != 0u) {
		float b = refl_ubo.sky_params.x;
		vec2 uv = lumen_vec3_to_oct_with_border(dir, vec2(b, 1.0 - b * 2.0));
		return textureLod(sky_octmap, vec3(uv, 0.0), 0.0).rgb * refl_ubo.sky_color_energy.a * refl_ubo.sky_params.y;
	}
	return refl_ubo.sky_color_energy.rgb * refl_ubo.sky_color_energy.a;
}

bool sample_world_radiance_cache(vec3 pos, vec3 dir, out vec3 out_rad) {
	out_rad = vec3(0.0);
	if ((refl_ubo.flags.x & 16u) == 0u) {
		return false;
	}
	for (int c = 0; c < 2; c++) {
		vec4 orig_cell = c == 0 ? refl_ubo.cascade0_origin_cell : refl_ubo.cascade1_origin_cell;
		float cell = orig_cell.w;
		if (cell <= 0.0) {
			continue;
		}
		vec3 grid_min = round(orig_cell.xyz / cell) - vec3(8.0, 4.0, 8.0);
		vec3 local = pos / cell - grid_min - 0.5;
		if (all(greaterThanEqual(local, vec3(0.0))) && all(lessThan(local, vec3(15.0, 7.0, 15.0)))) {
			ivec3 base = clamp(ivec3(floor(local)), ivec3(0), ivec3(14, 6, 14));
			vec2 oct_uv = lumen_oct_encode(dir);
			ivec2 oct_px = clamp(ivec2(oct_uv * 8.0), ivec2(0), ivec2(7));
			uint pidx = uint((base.z * 8 + base.y) * 16 + base.x);
			ivec2 ptile = ivec2(int(pidx % 64u), int(pidx / 64u) + c * 32);
			vec4 val = texelFetch(world_radiance_cache, ptile * 8 + oct_px, 0);
			if (val.w > 0.0) {
				out_rad = val.rgb;
				return true;
			}
		}
	}
	return false;
}

bool trace_screen_reflection(vec3 origin, vec3 dir, float max_dist, float jitter, out vec3 out_rad, out float out_t) {
	out_rad = vec3(0.0);
	out_t = max_dist;
	if ((refl_ubo.flags.x & 8u) == 0u || (refl_ubo.flags.x & 64u) != 0u) {
		return false;
	}
	vec2 screen_size = vec2(refl_ubo.screen_params.xy);
	const int STEPS = 28;
	for (int s = 1; s <= STEPS; s++) {
		float frac = (float(s) - 0.5 + (jitter - 0.5) * 0.5) / float(STEPS);
		float t = max_dist * (0.03 + 0.97 * frac * frac);
		vec3 sample_world = origin + dir * t;
		vec3 sample_view = (refl_ubo.inv_cam_transform * vec4(sample_world, 1.0)).xyz;
		if (sample_view.z >= -refl_ubo.sky_params.z) {
			break;
		}
		vec4 clip = refl_ubo.projection * vec4(sample_view, 1.0);
		if (clip.w <= 0.0) {
			break;
		}
		vec3 ndc = clip.xyz / clip.w;
		vec2 uv = ndc.xy * 0.5 + 0.5;
		if (any(lessThan(uv, vec2(0.01))) || any(greaterThan(uv, vec2(0.99)))) {
			break;
		}
		ivec2 px = clamp(ivec2(uv * screen_size), ivec2(0), ivec2(refl_ubo.screen_params.xy) - 1);
		if (texelFetch(deferred_instance_tex, px, 0).r == 0u) {
			continue;
		}
		float scene_depth = texelFetch(deferred_depth_tex, px, 0).r;
		float scene_lin;
		reconstruct_world_pos(px, scene_depth, scene_lin);
		float ray_lin = -sample_view.z;
		float thickness = 0.05 + 0.03 * scene_lin;
		if (ray_lin > scene_lin && (ray_lin - scene_lin) < thickness) {
			vec3 hit_vn = texelFetch(deferred_normal_tex, px, 0).xyz;
			vec3 hit_wn = normalize((refl_ubo.cam_transform * vec4(hit_vn, 0.0)).xyz);
			if (dot(hit_wn, -dir) > 0.0) {
				vec4 prev_clip = refl_ubo.prev_view_proj * vec4(sample_world, 1.0);
				if (prev_clip.w > 0.0) {
					vec2 prev_uv = (prev_clip.xy / prev_clip.w) * 0.5 + 0.5;
					if (all(greaterThanEqual(prev_uv, vec2(0.005))) && all(lessThanEqual(prev_uv, vec2(0.995)))) {
						out_rad = textureLod(prev_scene_color_tex, prev_uv, 0.0).rgb;
						out_t = t;
						return true;
					}
				}
			}
		}
	}
	return false;
}

#ifdef LUMEN_TRACE_HARDWARE
bool trace_shadow_hw(vec3 origin, vec3 dir, float max_dist) {
	rayQueryEXT rq;
	rayQueryInitializeEXT(rq, tlas, gl_RayFlagsTerminateOnFirstHitEXT | gl_RayFlagsOpaqueEXT, 0x01u, origin, 0.02, dir, max(max_dist - 0.04, 0.02));
	while (rayQueryProceedEXT(rq)) {
	}
	return rayQueryGetIntersectionTypeEXT(rq, true) != gl_RayQueryCommittedIntersectionNoneEXT;
}

vec3 eval_hit_lighting(vec3 hit_pos, vec3 hit_n, vec3 view_dir, vec3 albedo, float roughness, float metallic, vec3 emission, vec3 radiosity, uint layers) {
	vec3 f0 = mix(vec3(0.04), albedo, metallic);
	vec3 direct_diff = vec3(0.0);
	vec3 direct_spec = vec3(0.0);
	vec3 shadow_orig = hit_pos + hit_n * 0.025;
	for (uint i = 0u; i < refl_ubo.trace_params.y; i++) {
		LumenCardLight light = lights.data[i];
		if ((light.layers & layers) == 0u) {
			continue;
		}
		vec3 ldir;
		float ldist;
		float w = lumen_diffuse_weight(light, hit_pos, hit_n, ldir, ldist);
		if (w <= 0.0) {
			continue;
		}
		if (!trace_shadow_hw(shadow_orig, ldir, ldist)) {
			direct_diff += light.color * w;
			// Scale specular by attenuation (diffuse_weight already includes NdotL * atten).
			float atten_only = w / max(dot(hit_n, ldir), 0.001);
			direct_spec += light.color * atten_only * lumen_ggx_direct_specular(hit_n, view_dir, ldir, f0, roughness);
		}
	}
	vec3 diff_term = max(direct_diff, vec3(0.0)) * albedo * (1.0 - metallic) / LUMEN_PI;
	vec3 indirect_term = radiosity * albedo * (1.0 - metallic);
	return emission + diff_term + direct_spec + indirect_term;
}
#endif

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 screen_size = ivec2(refl_ubo.screen_params.xy);
	if (any(greaterThanEqual(px, screen_size))) {
		return;
	}
	uint inst = texelFetch(deferred_instance_tex, px, 0).r;
	if (inst == 0u) {
		imageStore(raw_specular_out, px, vec4(0.0));
		imageStore(shading_mode_out, px, vec4(0.0));
		imageStore(far_hit_evidence_out, px, vec4(0.0));
		return;
	}

	float depth = texelFetch(deferred_depth_tex, px, 0).r;
	float linear_depth;
	vec3 world_pos = reconstruct_world_pos(px, depth, linear_depth);
	vec4 normal_rough = texelFetch(deferred_normal_tex, px, 0);
	vec3 view_n = normalize(normal_rough.xyz);
	vec3 world_n = normalize((refl_ubo.cam_transform * vec4(view_n, 0.0)).xyz);
	float roughness = clamp(normal_rough.a, 0.01, 1.0);
	vec3 cam_pos = refl_ubo.cam_transform[3].xyz;
	vec3 view_dir = normalize(cam_pos - world_pos);

	// Unpack special material BSDF properties (Clearcoat, Anisotropy, Multi-Closure).
	uint props_x = texelFetch(deferred_props_tex, px, 0).r;
	vec4 mat_props = texelFetch(deferred_material_tex, px, 0);
	bool has_clearcoat = (props_x & (1u << 14u)) != 0u;
	bool has_aniso = (props_x & (1u << 15u)) != 0u;
	float cc_rough = clamp(float((props_x >> 16u) & 15u) / 15.0, 0.015, 1.0);
	float cc_strength = float((props_x >> 20u) & 15u) / 15.0;
	float aniso_val = has_aniso ? clamp(mat_props.a * 2.0 - 1.0, -0.95, 0.95) : 0.0;
	vec3 world_t = vec3(1.0, 0.0, 0.0);
	vec3 world_b = vec3(0.0, 1.0, 0.0);
	if (has_aniso) {
		vec3 up_v = abs(view_n.z) < 0.999 ? vec3(0.0, 0.0, 1.0) : vec3(1.0, 0.0, 0.0);
		vec3 b_t = normalize(cross(up_v, view_n));
		vec3 b_b = cross(view_n, b_t);
		float ang = (float((props_x >> 24u) & 255u) / 255.0 - 0.5) * 6.28318530718;
		vec3 view_t = normalize(b_t * cos(ang) + b_b * sin(ang));
		world_t = normalize((refl_ubo.cam_transform * vec4(view_t, 0.0)).xyz);
		world_b = normalize(cross(world_n, world_t));
	}
	uint closure_count = has_clearcoat ? 2u : 1u;

	bool use_hit_lighting = (refl_ubo.flags.y >= 1u);
	bool far_field_enabled = (refl_ubo.flags.x & 128u) != 0u;
	uint max_bounces = max(1u, refl_ubo.trace_params.z);
	uint max_refractions = refl_ubo.trace_params.w;

	// High roughness can blend with Screen Probe GI for smooth rough specular without high ray noise.
	uint spp = (roughness < 0.04 && !has_aniso) ? 1u : (refl_ubo.flags.z >= 3u ? 2u : 1u);
	vec3 total_spec = vec3(0.0);
	vec3 mode_diag = vec3(0.0);
	float avg_hit_t = 0.0;
	vec4 far_ev = vec4(0.0);

	for (uint s = 0u; s < spp; s++) {
		vec2 rnd = lumen_rand2(uvec3(uint(px.x), uint(px.y), refl_ubo.trace_params.x * 7u + s * 31u + 19u));
		vec3 ray_dir = has_aniso
				? lumen_sample_anisotropic_ggx(view_dir, world_n, world_t, world_b, roughness, aniso_val, rnd)
				: lumen_sample_ggx_reflection(view_dir, world_n, roughness, rnd);
		vec3 ray_origin = world_pos + world_n * (0.02 + 0.003 * linear_depth);

		// Primary screen-space reflection trace only when refraction is not needed and single-bounce mirror isn't forced offscreen.
		vec3 ss_rad;
		float ss_t;
		bool ss_hit = false;
		if (max_bounces <= 1u && max_refractions == 0u && !has_clearcoat) {
			float ss_max = min(8.0, max(1.5, linear_depth * 0.8));
			ss_hit = trace_screen_reflection(ray_origin, ray_dir, ss_max, rnd.x, ss_rad, ss_t);
		}
		if (ss_hit) {
			total_spec += ss_rad;
			avg_hit_t += ss_t;
			mode_diag += vec3(1.0, 0.0, 0.0);
			continue;
		}

		vec3 sample_rad = vec3(0.0);
		vec3 throughput = vec3(1.0);
		float first_t = 200.0;
		bool did_multibounce_or_refract = false;
		uint refractions_left = max_refractions;
		uint bounces_left = max_bounces;

#ifdef LUMEN_TRACE_HARDWARE
		if ((refl_ubo.flags.x & 1u) != 0u) {
			uint ray_mask = (max_refractions > 0u) ? 0x03u : 0x01u;
			float near_t_max = far_field_enabled ? 100.0 : 300.0;
			for (uint step = 0u; step < 12u && bounces_left > 0u; step++) {
				rayQueryEXT rq;
				rayQueryInitializeEXT(rq, tlas, gl_RayFlagsOpaqueEXT, ray_mask, ray_origin, 0.015, ray_dir, near_t_max);
				while (rayQueryProceedEXT(rq)) {
				}
				if (rayQueryGetIntersectionTypeEXT(rq, true) != gl_RayQueryCommittedIntersectionTriangleEXT) {
					// Far-Field dedicated TLAS trace (mask 0x04, 60m..1000m) when near-field misses!
					bool far_hit = false;
					if (step == 0u && far_field_enabled) {
						rayQueryEXT rq_far;
						rayQueryInitializeEXT(rq_far, tlas, gl_RayFlagsOpaqueEXT, 0x04u, ray_origin, 40.0, ray_dir, 1000.0);
						while (rayQueryProceedEXT(rq_far)) {
						}
						if (rayQueryGetIntersectionTypeEXT(rq_far, true) == gl_RayQueryCommittedIntersectionTriangleEXT) {
							float ft = rayQueryGetIntersectionTEXT(rq_far, true);
							uint fidx = rayQueryGetIntersectionInstanceCustomIndexEXT(rq_far, true);
							LumenRTInstance finst = rt_instances.data[fidx];
							vec3 fpos = ray_origin + ray_dir * ft;
							vec3 frad, fradiosity, falb, fnrm, form, fem;
							if (lumen_sample_surface_cache_full(
									finst.card_slot, fpos, ray_dir,
									refl_ubo.screen_params.z, refl_ubo.screen_params.w,
									radiance_atlas, radiosity_atlas, albedo_atlas, normal_atlas, orm_atlas, emission_atlas, depth_atlas,
									owners_tex, bounds_tex, frad, fradiosity, falb, fnrm, form, fem)) {
								sample_rad += throughput * frad;
							} else {
								sample_rad += throughput * (finst.emission + finst.albedo * 0.35);
							}
							first_t = ft;
							far_hit = true;
							// Record UE-style far-hit evidence: r = near miss dist (+100), g = -far_hit_t (negative!), b = proxy idx, a = 1.0
							far_ev = vec4(near_t_max, -ft, float(fidx), 1.0);
						} else {
							far_ev = vec4(near_t_max, 0.0, 0.0, 0.0);
						}
					}
					if (!far_hit) {
						vec3 rc_rad;
						if (sample_world_radiance_cache(ray_origin + ray_dir * 4.0, ray_dir, rc_rad)) {
							sample_rad += throughput * rc_rad;
						} else {
							sample_rad += throughput * eval_sky(ray_dir);
						}
					}
					break;
				}

				float t = rayQueryGetIntersectionTEXT(rq, true);
				if (step == 0u) {
					first_t = t;
				}
				uint inst_idx = rayQueryGetIntersectionInstanceCustomIndexEXT(rq, true);
				LumenRTInstance rinst = rt_instances.data[inst_idx];
				vec3 hit_pos = ray_origin + ray_dir * t;

				// Check transparent / glass refraction surface (mask 0x02).
				if ((rinst.material_flags & LUMEN_MAT_FLAG_GLASS) != 0u && (rinst.material_flags & LUMEN_MAT_FLAG_OPAQUE) == 0u) {
					mat4x3 o2w = rayQueryGetIntersectionObjectToWorldEXT(rq, true);
					vec3 pane_n = normalize(mat3(o2w) * rinst.local_thin_axis);
					bool entering = dot(ray_dir, pane_n) < 0.0;
					vec3 n_eff = entering ? pane_n : -pane_n;
					float ior = max(rinst.ior, 1.01);
					float eta = entering ? (1.0 / ior) : ior;

					if (refractions_left > 0u) {
						refractions_left--;
						did_multibounce_or_refract = true;
						vec3 refr_dir = refract(ray_dir, n_eff, eta);
						if (length(refr_dir) > 0.001) {
							ray_dir = normalize(refr_dir);
							ray_origin = hit_pos + ray_dir * 0.012;
							throughput *= mix(vec3(1.0), rinst.albedo, 0.15);
						} else {
							// Total internal reflection.
							ray_dir = normalize(reflect(ray_dir, n_eff));
							ray_origin = hit_pos + n_eff * 0.015;
						}
						continue;
					} else {
						// Refraction budget exhausted: return subtle glass tint/sky reflection and stop.
						sample_rad += throughput * (rinst.albedo * 0.08 + eval_sky(reflect(ray_dir, n_eff)) * 0.05);
						break;
					}
				}

				// Opaque hit: sample Surface Cache material & radiance.
				vec3 surf_rad, surf_radiosity, surf_alb, surf_n, surf_orm, surf_em;
				bool has_sc = lumen_sample_surface_cache_full(
						rinst.card_slot, hit_pos, ray_dir,
						refl_ubo.screen_params.z, refl_ubo.screen_params.w,
						radiance_atlas, radiosity_atlas, albedo_atlas, normal_atlas, orm_atlas, emission_atlas, depth_atlas,
						owners_tex, bounds_tex,
						surf_rad, surf_radiosity, surf_alb, surf_n, surf_orm, surf_em);

				if (!has_sc) {
					surf_alb = rinst.albedo;
					surf_n = -ray_dir;
					surf_orm = vec3(1.0, rinst.roughness, rinst.metallic);
					surf_em = rinst.emission;
					surf_radiosity = vec3(0.0);
					surf_rad = rinst.emission;
				}

				float hit_rough = clamp(surf_orm.g, 0.01, 1.0);
				float hit_metal = clamp(surf_orm.b, 0.0, 1.0);

				vec3 hit_lit;
				if (use_hit_lighting) {
					hit_lit = eval_hit_lighting(hit_pos, surf_n, -ray_dir, surf_alb, hit_rough, hit_metal, surf_em, surf_radiosity, rinst.layers);
					mode_diag += vec3(0.0, 1.0, 0.0);
				} else {
					hit_lit = surf_rad;
					mode_diag += vec3(1.0, 0.0, 0.0);
				}

				sample_rad += throughput * hit_lit;
				bounces_left--;

				// Multi-bounce specular reflection when hitting a glossy/mirror surface.
				if (bounces_left > 0u && hit_rough < 0.35) {
					vec3 hit_f0 = mix(vec3(0.04), surf_alb, hit_metal);
					vec3 hit_f = lumen_fresnel_schlick(hit_f0, max(dot(surf_n, -ray_dir), 0.0));
					if (max(max(hit_f.r, hit_f.g), hit_f.b) > 0.05) {
						did_multibounce_or_refract = true;
						throughput *= hit_f;
						ray_dir = normalize(reflect(ray_dir, surf_n));
						ray_origin = hit_pos + surf_n * 0.025;
						continue;
					}
				}
				break;
			}
		} else {
			sample_rad = eval_sky(ray_dir);
		}
#else // LUMEN_TRACE_SOFTWARE
		{
			for (uint step = 0u; step < 6u && bounces_left > 0u; step++) {
				float sw_t;
				uint inst_idx;
				vec3 sw_n;
				bool used_g;
				if (!lumen_trace_software_ray(ray_origin, ray_dir, 0.03, 128.0, true, sw_t, inst_idx, sw_n, used_g)) {
					vec3 rc_rad;
					if (sample_world_radiance_cache(ray_origin + ray_dir * 4.0, ray_dir, rc_rad)) {
						sample_rad += throughput * rc_rad;
					} else {
						sample_rad += throughput * eval_sky(ray_dir);
					}
					break;
				}
				if (step == 0u) {
					first_t = sw_t;
				}
				LumenRTInstance rinst = rt_instances.data[inst_idx];
				vec3 hit_pos = ray_origin + ray_dir * sw_t;
				vec3 surf_rad, surf_radiosity, surf_alb, surf_n, surf_orm, surf_em;
				bool has_sc = lumen_sample_surface_cache_full(
						rinst.card_slot, hit_pos, ray_dir,
						refl_ubo.screen_params.z, refl_ubo.screen_params.w,
						radiance_atlas, radiosity_atlas, albedo_atlas, normal_atlas, orm_atlas, emission_atlas, depth_atlas,
						owners_tex, bounds_tex,
						surf_rad, surf_radiosity, surf_alb, surf_n, surf_orm, surf_em);
				if (!has_sc) {
					surf_alb = rinst.albedo;
					surf_n = sw_n;
					surf_orm = vec3(1.0, rinst.roughness, rinst.metallic);
					surf_em = rinst.emission;
					surf_radiosity = vec3(0.0);
					surf_rad = rinst.emission;
				}
				float hit_rough = clamp(surf_orm.g, 0.01, 1.0);
				float hit_metal = clamp(surf_orm.b, 0.0, 1.0);
				// Software reflections use Surface Cache shading (matching UE SW Lumen!).
				sample_rad += throughput * surf_rad;
				mode_diag += vec3(1.0, 0.0, 0.0);
				bounces_left--;

				if (bounces_left > 0u && hit_rough < 0.35) {
					vec3 hit_f0 = mix(vec3(0.04), surf_alb, hit_metal);
					vec3 hit_f = lumen_fresnel_schlick(hit_f0, max(dot(surf_n, -ray_dir), 0.0));
					if (max(max(hit_f.r, hit_f.g), hit_f.b) > 0.05) {
						did_multibounce_or_refract = true;
						throughput *= hit_f;
						ray_dir = normalize(reflect(ray_dir, surf_n));
						ray_origin = hit_pos + surf_n * 0.04;
						continue;
					}
				}
				break;
			}
		}
#endif

		if (did_multibounce_or_refract) {
			mode_diag.b += 1.0;
		}
		total_spec += sample_rad;
		avg_hit_t += first_t;
	}

	vec3 final_raw = total_spec / float(spp);

	// Clearcoat dual-lobe / multi-closure evaluation: trace crisp upper dielectric coat lobe & combine.
	if (has_clearcoat && cc_strength > 0.01) {
		vec2 cc_rnd = lumen_rand2(uvec3(uint(px.x), uint(px.y), refl_ubo.trace_params.x * 13u + 887u));
		vec3 cc_dir = lumen_sample_ggx_reflection(view_dir, world_n, cc_rough, cc_rnd);
		vec3 cc_origin = world_pos + world_n * (0.02 + 0.003 * linear_depth);
		vec3 coat_rad = eval_sky(cc_dir);
#ifdef LUMEN_TRACE_HARDWARE
		if ((refl_ubo.flags.x & 1u) != 0u) {
			rayQueryEXT rq_cc;
			rayQueryInitializeEXT(rq_cc, tlas, gl_RayFlagsOpaqueEXT, 0x01u, cc_origin, 0.015, cc_dir, 200.0);
			while (rayQueryProceedEXT(rq_cc)) {
			}
			if (rayQueryGetIntersectionTypeEXT(rq_cc, true) == gl_RayQueryCommittedIntersectionTriangleEXT) {
				float ct = rayQueryGetIntersectionTEXT(rq_cc, true);
				uint cidx = rayQueryGetIntersectionInstanceCustomIndexEXT(rq_cc, true);
				LumenRTInstance cinst = rt_instances.data[cidx];
				vec3 cpos = cc_origin + cc_dir * ct;
				vec3 crad, cradiosity, calb, cnrm, corm, cem;
				if (lumen_sample_surface_cache_full(
						cinst.card_slot, cpos, cc_dir,
						refl_ubo.screen_params.z, refl_ubo.screen_params.w,
						radiance_atlas, radiosity_atlas, albedo_atlas, normal_atlas, orm_atlas, emission_atlas, depth_atlas,
						owners_tex, bounds_tex, crad, cradiosity, calb, cnrm, corm, cem)) {
					coat_rad = crad;
				} else {
					coat_rad = cinst.emission;
				}
			}
		}
#else
		{
			float ct;
			uint cidx;
			vec3 cn;
			bool cg;
			if (lumen_trace_software_ray(cc_origin, cc_dir, 0.03, 128.0, true, ct, cidx, cn, cg)) {
				LumenRTInstance cinst = rt_instances.data[cidx];
				vec3 cpos = cc_origin + cc_dir * ct;
				vec3 crad, cradiosity, calb, cnrm, corm, cem;
				if (lumen_sample_surface_cache_full(
						cinst.card_slot, cpos, cc_dir,
						refl_ubo.screen_params.z, refl_ubo.screen_params.w,
						radiance_atlas, radiosity_atlas, albedo_atlas, normal_atlas, orm_atlas, emission_atlas, depth_atlas,
						owners_tex, bounds_tex, crad, cradiosity, calb, cnrm, corm, cem)) {
					coat_rad = crad;
				} else {
					coat_rad = cinst.emission;
				}
			}
		}
#endif
		// Energy-conserving ClearCoatLayerCombine (IOR 1.5 dielectric Fresnel F0 = 0.04).
		float n_dot_v_cc = max(dot(world_n, view_dir), 0.0);
		float f_coat = lumen_fresnel_schlick(vec3(0.04), n_dot_v_cc).r * cc_strength;
		// Weight clearcoat strongly in pre-material specular so both sharp coat & diffuse/aniso base are visible.
		float coat_mix = clamp(f_coat * 2.5 + 0.35 * cc_strength, 0.0, 0.92);
		final_raw = mix(final_raw, coat_rad, coat_mix);
	}

	// Smooth transition to diffuse GI on very rough surfaces (matching UE Lumen rough specular GI).
	if ((refl_ubo.flags.x & 32u) != 0u && roughness > 0.65 && !has_clearcoat) {
		vec4 gi_sample = texelFetch(diffuse_indirect_tex, px, 0);
		if (gi_sample.a > 0.5) {
			float blend = smoothstep(0.65, 0.92, roughness);
			final_raw = mix(final_raw, gi_sample.rgb, blend * 0.65);
		}
	}

	imageStore(raw_specular_out, px, vec4(max(final_raw, vec3(0.0)), avg_hit_t / float(spp)));
	imageStore(shading_mode_out, px, vec4(clamp(mode_diag / float(spp), 0.0, 1.0), closure_count >= 2u ? 1.0 : 0.5));
	imageStore(far_hit_evidence_out, px, far_ev);
}

#else // MODE_REFLECTION_RESOLVE

layout(set = 0, binding = 1) uniform sampler2D deferred_albedo_tex;
layout(set = 0, binding = 2) uniform sampler2D deferred_normal_tex;
layout(set = 0, binding = 3) uniform sampler2D deferred_emission_tex;
layout(set = 0, binding = 4) uniform sampler2D deferred_material_tex;
layout(set = 0, binding = 5) uniform sampler2D deferred_depth_tex;
layout(set = 0, binding = 6) uniform usampler2D deferred_instance_tex;
layout(set = 0, binding = 7) uniform sampler2D deferred_velocity_tex;
layout(set = 0, binding = 8) uniform sampler2D raw_specular_in;
layout(set = 0, binding = 9) uniform sampler2D prev_specular_in;
layout(set = 0, binding = 10) uniform sampler2D prev_normal_depth_in;

layout(set = 0, binding = 11, rgba16f) uniform writeonly image2D specular_indirect_out;
layout(set = 0, binding = 12, rgba16f) uniform writeonly image2D prev_specular_out;
layout(set = 0, binding = 13, rgba16f) uniform writeonly image2D normal_depth_out;
layout(set = 0, binding = 14, rgba16f) uniform image2D scene_color_io;
layout(set = 0, binding = 15, rgba16f) uniform writeonly image2D scene_color_copy_out;

vec3 reconstruct_world(ivec2 px, out float linear_depth) {
	vec2 uv = (vec2(px) + 0.5) / vec2(refl_ubo.screen_params.xy);
	float depth = texelFetch(deferred_depth_tex, px, 0).r;
	vec4 h = refl_ubo.inv_projection * vec4(uv * 2.0 - 1.0, depth, 1.0);
	vec3 view_pos = h.xyz / h.w;
	linear_depth = -view_pos.z;
	return (refl_ubo.cam_transform * vec4(view_pos, 1.0)).xyz;
}

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 screen_size = ivec2(refl_ubo.screen_params.xy);
	if (any(greaterThanEqual(px, screen_size))) {
		return;
	}
	uint inst = texelFetch(deferred_instance_tex, px, 0).r;
	if (inst == 0u) {
		imageStore(specular_indirect_out, px, vec4(0.0));
		imageStore(prev_specular_out, px, vec4(0.0));
		imageStore(normal_depth_out, px, vec4(0.0));
		imageStore(scene_color_copy_out, px, imageLoad(scene_color_io, px));
		return;
	}

	float center_depth;
	vec3 center_pos = reconstruct_world(px, center_depth);
	vec4 normal_rough = texelFetch(deferred_normal_tex, px, 0);
	vec3 center_n = normalize((refl_ubo.cam_transform * vec4(normal_rough.xyz, 0.0)).xyz);
	float roughness = clamp(normal_rough.a, 0.01, 1.0);

	vec4 center_raw = texelFetch(raw_specular_in, px, 0);
	vec3 filtered = center_raw.rgb;

	// Roughness-adaptive bilateral spatial filter: preserve razor-sharp mirror reflections (roughness < 0.04).
	if (roughness >= 0.04) {
		int radius = roughness > 0.3 ? 2 : 1;
		vec3 accum = center_raw.rgb;
		float w_sum = 1.0;
		for (int dy = -radius; dy <= radius; dy++) {
			for (int dx = -radius; dx <= radius; dx++) {
				if (dx == 0 && dy == 0) {
					continue;
				}
				ivec2 np = px + ivec2(dx, dy);
				if (any(lessThan(np, ivec2(0))) || any(greaterThanEqual(np, screen_size))) {
					continue;
				}
				if (texelFetch(deferred_instance_tex, np, 0).r == 0u) {
					continue;
				}
				float nd;
				vec3 npos = reconstruct_world(np, nd);
				vec4 nn_r = texelFetch(deferred_normal_tex, np, 0);
				vec3 nn = normalize((refl_ubo.cam_transform * vec4(nn_r.xyz, 0.0)).xyz);
				float nr = clamp(nn_r.a, 0.01, 1.0);
				float plane_dist = abs(dot(npos - center_pos, center_n));
				float w = exp(-plane_dist / (0.04 * center_depth + 0.02)) *
						pow(max(dot(center_n, nn), 0.0), 16.0) *
						exp(-abs(nr - roughness) * 10.0) *
						exp(-float(dx * dx + dy * dy) / (2.0 * max(roughness * 3.0, 0.5)));
				accum += texelFetch(raw_specular_in, np, 0).rgb * w;
				w_sum += w;
			}
		}
		filtered = accum / max(w_sum, 0.0001);
	}

	// Temporal accumulation (skip for mirror-smooth surfaces so moving reflected objects never smear).
	vec3 resolved = filtered;
	if ((refl_ubo.flags.x & 64u) == 0u && roughness >= 0.06) {
		vec2 uv = (vec2(px) + 0.5) / vec2(screen_size);
		vec2 vel = texelFetch(deferred_velocity_tex, px, 0).rg;
		vec2 prev_uv = uv + vel;
		if (all(greaterThanEqual(prev_uv, vec2(0.0))) && all(lessThanEqual(prev_uv, vec2(1.0)))) {
			vec4 prev_nd = textureLod(prev_normal_depth_in, prev_uv, 0.0);
			if (prev_nd.w > 0.0 && abs(prev_nd.w - center_depth) < 0.05 * center_depth + 0.02 && dot(prev_nd.xyz, center_n) > 0.9) {
				vec3 prev_spec = textureLod(prev_specular_in, prev_uv, 0.0).rgb;
				float alpha = mix(0.35, 0.14, clamp((roughness - 0.06) / 0.5, 0.0, 1.0));
				resolved = mix(prev_spec, filtered, alpha);
			}
		}
	}

	resolved = max(resolved, vec3(0.0));
	bool is_front_layer = (refl_ubo.flags.x & 256u) != 0u;
	imageStore(specular_indirect_out, px, vec4(resolved, 1.0));
	if (!is_front_layer) {
		imageStore(prev_specular_out, px, vec4(resolved, 1.0));
		imageStore(normal_depth_out, px, vec4(center_n, center_depth));
	}

	// Composite pre-material specular radiance via split-sum Environment BRDF into HDR scene color.
	vec4 alb_met = texelFetch(deferred_albedo_tex, px, 0);
	float mat_spec = texelFetch(deferred_emission_tex, px, 0).a;
	float mat_ao = texelFetch(deferred_material_tex, px, 0).r;
	vec3 f0 = is_front_layer ? vec3(0.04) : mix(vec3(0.08 * mat_spec), alb_met.rgb, alb_met.a);
	vec3 cam_pos = refl_ubo.cam_transform[3].xyz;
	vec3 view_dir = normalize(cam_pos - center_pos);
	float n_dot_v = max(dot(center_n, view_dir), 0.0);
	vec3 env_brdf = is_front_layer ? lumen_fresnel_schlick(vec3(0.04), n_dot_v) : lumen_env_brdf_approx(f0, roughness, n_dot_v);

	vec4 scene_col = imageLoad(scene_color_io, px);
	scene_col.rgb += resolved * env_brdf * (is_front_layer ? 1.0 : mat_ao);
	imageStore(scene_color_io, px, scene_col);
	if (!is_front_layer) {
		imageStore(scene_color_copy_out, px, scene_col);
	}
}

#endif
