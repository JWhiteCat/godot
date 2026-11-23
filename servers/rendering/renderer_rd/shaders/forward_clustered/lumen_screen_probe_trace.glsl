#[compute]

#version 460

#VERSION_DEFINES

#ifdef LUMEN_TRACE_HARDWARE
#extension GL_EXT_ray_query : enable
#endif

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#include "lumen_common_inc.glsl"
#ifdef LUMEN_TRACE_SOFTWARE
#define LUMEN_SOFTWARE_SDF_BINDINGS
#include "lumen_sdf_trace_inc.glsl"
#endif

layout(set = 0, binding = 0, std140) uniform LumenUBO {
	mat4 inv_projection;
	mat4 projection;
	mat4 cam_transform;
	mat4 inv_cam_transform;
	mat4 prev_view_proj;
	vec4 cascade0_origin_cell;
	vec4 cascade1_origin_cell;
	vec4 sky_color_energy;
	vec4 sky_params;
	uvec4 screen_probe_size;
	uvec4 card_frame_params;
	uvec4 flags;
	vec4 hair_min_en;
	vec4 hair_inv_sz;
	vec4 hf_origin_inv_sz;
	vec4 hf_y_meta;
} lumen_ubo;

layout(set = 0, binding = 1) uniform sampler2D deferred_normal_tex;
layout(set = 0, binding = 2) uniform sampler2D deferred_depth_tex;
layout(set = 0, binding = 3) uniform usampler2D deferred_instance_tex;
layout(set = 0, binding = 4) uniform sampler2D prev_scene_color_tex;
layout(set = 0, binding = 5) uniform sampler2D radiance_atlas;
layout(set = 0, binding = 6) uniform sampler2D albedo_atlas;
layout(set = 0, binding = 7) uniform sampler2D normal_atlas;
layout(set = 0, binding = 8) uniform sampler2D depth_atlas;
layout(set = 0, binding = 9) uniform usampler2D owners_tex;
layout(set = 0, binding = 10) uniform sampler2D bounds_tex;
layout(set = 0, binding = 11) uniform sampler2D world_radiance_cache;
layout(set = 0, binding = 12) uniform sampler2DArray sky_octmap;
layout(set = 0, binding = 13) uniform sampler2D prev_probe_radiance;

layout(set = 0, binding = 14, std430) readonly buffer Instances {
	LumenRTInstance data[];
} rt_instances;

layout(set = 0, binding = 15, std430) readonly buffer Lights {
	LumenCardLight data[];
} lights;

#ifdef LUMEN_TRACE_HARDWARE
layout(set = 0, binding = 16) uniform accelerationStructureEXT tlas;
#endif

layout(set = 0, binding = 17, rgba16f) uniform writeonly image2D probe_radiance_out;
layout(set = 0, binding = 18, rgba32f) uniform writeonly image2D probe_pos_out;
layout(set = 0, binding = 19, rgba16f) uniform writeonly image2D probe_normal_out;
layout(set = 0, binding = 20, rgba8) uniform writeonly image2D probe_hit_source_out;
layout(set = 0, binding = 21) uniform sampler3D hair_voxels_tex;
layout(set = 0, binding = 22) uniform sampler2D heightfield_tex;

// flags.x bits:
// bit 0: radiosity_enabled
// bit 1: sky_enabled
// bit 2: use_sky_octmap
// bit 3: has_tlas
// bit 4: screen_traces_enabled
// bit 5: radiance_cache_enabled
// bit 6: short_range_ao_enabled
// bit 7: reset_history

shared vec3 s_probe_world_pos;
shared vec3 s_probe_world_normal;
shared float s_probe_linear_depth;
shared uint s_probe_valid;
shared float s_importance_weight[64];
shared vec3 s_hit_source[64];

vec3 reconstruct_world_pos(ivec2 px, float device_depth, out float out_linear_depth) {
	vec2 uv = (vec2(px) + 0.5) / vec2(lumen_ubo.screen_probe_size.xy);
	vec4 h = lumen_ubo.inv_projection * vec4(uv * 2.0 - 1.0, device_depth, 1.0);
	vec3 view_pos = h.xyz / h.w;
	out_linear_depth = -view_pos.z;
	return (lumen_ubo.cam_transform * vec4(view_pos, 1.0)).xyz;
}

vec3 eval_sky(vec3 dir) {
	if ((lumen_ubo.flags.x & 2u) == 0u) {
		return vec3(0.0);
	}
	if ((lumen_ubo.flags.x & 4u) != 0u) {
		float b = lumen_ubo.sky_params.x;
		vec2 uv = lumen_vec3_to_oct_with_border(dir, vec2(b, 1.0 - b * 2.0));
		return textureLod(sky_octmap, vec3(uv, 0.0), 0.0).rgb * lumen_ubo.sky_color_energy.a * lumen_ubo.sky_params.y;
	}
	return lumen_ubo.sky_color_energy.rgb * lumen_ubo.sky_color_energy.a;
}

bool sample_world_radiance_cache(vec3 pos, vec3 dir, out vec3 out_rad) {
	out_rad = vec3(0.0);
	if ((lumen_ubo.flags.x & 32u) == 0u) {
		return false;
	}
	for (int c = 0; c < 2; c++) {
		vec4 orig_cell = c == 0 ? lumen_ubo.cascade0_origin_cell : lumen_ubo.cascade1_origin_cell;
		float cell = orig_cell.w;
		vec3 grid_min = round(orig_cell.xyz / cell) - vec3(8.0, 4.0, 8.0);
		vec3 local = pos / cell - grid_min - 0.5;
		if (all(greaterThanEqual(local, vec3(0.0))) && all(lessThan(local, vec3(15.0, 7.0, 15.0)))) {
			ivec3 base = clamp(ivec3(floor(local)), ivec3(0), ivec3(14, 6, 14));
			vec3 f = clamp(local - vec3(base), vec3(0.0), vec3(1.0));
			vec2 oct_uv = lumen_oct_encode(dir);
			ivec2 oct_px = clamp(ivec2(oct_uv * 8.0), ivec2(0), ivec2(7));
			vec3 accum = vec3(0.0);
			float wsum = 0.0;
			for (int dz = 0; dz <= 1; dz++) {
				for (int dy = 0; dy <= 1; dy++) {
					for (int dx = 0; dx <= 1; dx++) {
						ivec3 p = base + ivec3(dx, dy, dz);
						float w = (dx == 0 ? (1.0 - f.x) : f.x) * (dy == 0 ? (1.0 - f.y) : f.y) * (dz == 0 ? (1.0 - f.z) : f.z);
						uint pidx = uint((p.z * 8 + p.y) * 16 + p.x);
						ivec2 ptile = ivec2(int(pidx % 64u), int(pidx / 64u) + c * 32);
						vec4 val = texelFetch(world_radiance_cache, ptile * 8 + oct_px, 0);
						if (val.w > 0.0) {
							accum += val.rgb * w;
							wsum += w;
						}
					}
				}
			}
			if (wsum > 0.001) {
				out_rad = accum / wsum;
				return true;
			}
		}
	}
	return false;
}

bool trace_screen_space(vec3 origin, vec3 dir, float max_dist, float jitter, out vec3 out_rad, out float out_t) {
	out_rad = vec3(0.0);
	out_t = max_dist;
	if ((lumen_ubo.flags.x & 16u) == 0u || (lumen_ubo.flags.x & 128u) != 0u) {
		return false;
	}
	vec2 screen_size = vec2(lumen_ubo.screen_probe_size.xy);
	const int STEPS = 18;
	float step_scale = max_dist / float(STEPS);
	for (int s = 1; s <= STEPS; s++) {
		float frac = (float(s) - 0.5 + (jitter - 0.5) * 0.5) / float(STEPS);
		float t = max_dist * (0.04 + 0.96 * frac * frac);
		vec3 sample_world = origin + dir * t;
		vec3 sample_view = (lumen_ubo.inv_cam_transform * vec4(sample_world, 1.0)).xyz;
		if (sample_view.z >= -lumen_ubo.sky_params.w) {
			break;
		}
		vec4 clip = lumen_ubo.projection * vec4(sample_view, 1.0);
		if (clip.w <= 0.0) {
			break;
		}
		vec3 ndc = clip.xyz / clip.w;
		vec2 uv = ndc.xy * 0.5 + 0.5;
		if (any(lessThan(uv, vec2(0.01))) || any(greaterThan(uv, vec2(0.99)))) {
			break;
		}
		ivec2 px = clamp(ivec2(uv * screen_size), ivec2(0), ivec2(lumen_ubo.screen_probe_size.xy) - 1);
		uint hit_inst = texelFetch(deferred_instance_tex, px, 0).r;
		if (hit_inst == 0u) {
			continue;
		}
		float scene_depth = texelFetch(deferred_depth_tex, px, 0).r;
		float scene_lin;
		reconstruct_world_pos(px, scene_depth, scene_lin);
		float ray_lin = -sample_view.z;
		float thickness = 0.06 + 0.035 * scene_lin + 0.15 * step_scale;
		if (ray_lin > scene_lin && (ray_lin - scene_lin) < thickness) {
			// Verify surface normal isn't strongly back-facing to avoid self-intersection leaks.
			vec3 hit_vn = texelFetch(deferred_normal_tex, px, 0).xyz;
			vec3 hit_wn = normalize((lumen_ubo.cam_transform * vec4(hit_vn, 0.0)).xyz);
			if (dot(hit_wn, -dir) > -0.15) {
				// Reproject hit point to previous frame's lit scene color.
				vec4 prev_clip = lumen_ubo.prev_view_proj * vec4(sample_world, 1.0);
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

vec3 shade_fallback_instance(LumenRTInstance inst, vec3 hit_pos, vec3 hit_n) {
	vec3 irr = vec3(0.0);
	for (uint i = 0u; i < lumen_ubo.flags.y; i++) {
		LumenCardLight light = lights.data[i];
		if ((light.layers & inst.layers) == 0u) {
			continue;
		}
		vec3 ldir;
		float ldist;
		float w = lumen_diffuse_weight(light, hit_pos, hit_n, ldir, ldist);
		if (w > 0.0) {
			irr += light.color * w;
		}
	}
	return inst.emission + max(irr, vec3(0.0)) * inst.albedo * (1.0 - inst.metallic) / LUMEN_PI;
}

void main() {
	ivec2 probe_coord = ivec2(gl_WorkGroupID.xy);
	ivec2 oct_coord = ivec2(gl_LocalInvocationID.xy);
	uint local_idx = gl_LocalInvocationIndex;
	ivec2 probe_grid = ivec2(lumen_ubo.screen_probe_size.zw);
	if (any(greaterThanEqual(probe_coord, probe_grid))) {
		return;
	}

	ivec2 screen_size = ivec2(lumen_ubo.screen_probe_size.xy);
	int spacing = int(lumen_ubo.card_frame_params.w);
	ivec2 tile_origin = probe_coord * spacing;

	// Thread 0 places the screen probe at a valid deferred surface pixel within the tile.
	if (local_idx == 0u) {
		s_probe_valid = 0u;
		s_probe_world_pos = vec3(0.0);
		s_probe_world_normal = vec3(0.0, 1.0, 0.0);
		s_probe_linear_depth = 0.0;

		uvec2 jitter_off = uvec2(
			(lumen_ubo.card_frame_params.z * 3u + uint(probe_coord.x) * 5u) % uint(spacing),
			(lumen_ubo.card_frame_params.z * 7u + uint(probe_coord.y) * 11u) % uint(spacing)
		);
		ivec2 primary_px = clamp(tile_origin + ivec2(jitter_off), ivec2(0), screen_size - 1);
		ivec2 chosen_px = primary_px;
		bool found = texelFetch(deferred_instance_tex, primary_px, 0).r != 0u;
		if (!found) {
			for (int dy = 0; dy < spacing && !found; dy += max(1, spacing / 4)) {
				for (int dx = 0; dx < spacing && !found; dx += max(1, spacing / 4)) {
					ivec2 cand = clamp(tile_origin + ivec2(dx, dy), ivec2(0), screen_size - 1);
					if (texelFetch(deferred_instance_tex, cand, 0).r != 0u) {
						chosen_px = cand;
						found = true;
					}
				}
			}
		}
		if (found) {
			float depth = texelFetch(deferred_depth_tex, chosen_px, 0).r;
			float lin_d;
			vec3 wpos = reconstruct_world_pos(chosen_px, depth, lin_d);
			vec3 vn = texelFetch(deferred_normal_tex, chosen_px, 0).xyz;
			vec3 wn = normalize((lumen_ubo.cam_transform * vec4(vn, 0.0)).xyz);
			s_probe_world_pos = wpos;
			s_probe_world_normal = wn;
			s_probe_linear_depth = lin_d;
			s_probe_valid = 1u;
		}
		imageStore(probe_pos_out, probe_coord, vec4(s_probe_world_pos, s_probe_linear_depth));
		imageStore(probe_normal_out, probe_coord, vec4(s_probe_world_normal, float(s_probe_valid)));
	}
	barrier();

	ivec2 out_px = probe_coord * 8 + oct_coord;
	if (s_probe_valid == 0u) {
		imageStore(probe_radiance_out, out_px, vec4(0.0));
		if (local_idx == 0u) {
			imageStore(probe_hit_source_out, probe_coord, vec4(0.0));
		}
		return;
	}

	// Build simple importance sampling weight from previous frame's probe luminance.
	vec4 prev_rad = texelFetch(prev_probe_radiance, out_px, 0);
	float lum = dot(prev_rad.rgb, vec3(0.2126, 0.7152, 0.0722));
	s_importance_weight[local_idx] = 0.25 + clamp(lum, 0.0, 16.0);
	barrier();

	// Stratified jitter within each 8x8 concentric hemisphere cell; bias jitter slightly toward brighter neighbor cell.
	vec2 rnd = lumen_rand2(uvec3(uint(out_px.x), uint(out_px.y), lumen_ubo.card_frame_params.z * 13u + 3u));
	float w_self = s_importance_weight[local_idx];
	float w_right = s_importance_weight[oct_coord.y * 8 + min(oct_coord.x + 1, 7)];
	float w_up = s_importance_weight[min(oct_coord.y + 1, 7) * 8 + oct_coord.x];
	vec2 imp_bias = vec2(
		clamp((w_right - w_self) / (w_right + w_self + 0.001), -0.25, 0.25),
		clamp((w_up - w_self) / (w_up + w_self + 0.001), -0.25, 0.25)
	);
	vec2 cell_uv = (vec2(oct_coord) + clamp(rnd + imp_bias * 0.35, 0.05, 0.95)) / 8.0;
	vec3 dir = lumen_concentric_cosine_hemisphere(cell_uv, s_probe_world_normal);

	vec3 ray_origin = s_probe_world_pos + s_probe_world_normal * (0.025 + 0.004 * s_probe_linear_depth);
	vec3 radiance = vec3(0.0);
	float hit_t = 200.0;
	vec3 hit_src = vec3(0.0, 0.0, 1.0); // B = sky/radiance_cache

	// 1. Screen-space trace for near-field detail.
	vec3 ss_rad;
	float ss_t;
	float ss_max = min(3.5, max(0.75, s_probe_linear_depth * 0.5));
	if (trace_screen_space(ray_origin, dir, ss_max, rnd.x, ss_rad, ss_t)) {
		radiance = ss_rad;
		hit_t = ss_t;
		hit_src = vec3(1.0, 0.0, 0.0); // R = screen
	} else {
		// 2. Hardware ray query offscreen trace.
		bool hit = false;
#ifdef LUMEN_TRACE_HARDWARE
		if ((lumen_ubo.flags.x & 8u) != 0u) {
			rayQueryEXT rq;
			rayQueryInitializeEXT(rq, tlas, gl_RayFlagsOpaqueEXT, 0x01u, ray_origin, 0.015, dir, 250.0);
			while (rayQueryProceedEXT(rq)) {
			}
			if (rayQueryGetIntersectionTypeEXT(rq, true) == gl_RayQueryCommittedIntersectionTriangleEXT) {
				hit = true;
				hit_t = rayQueryGetIntersectionTEXT(rq, true);
				uint inst_idx = rayQueryGetIntersectionInstanceCustomIndexEXT(rq, true);
				LumenRTInstance inst = rt_instances.data[inst_idx];
				vec3 hit_pos = ray_origin + dir * hit_t;
				vec3 surf_rad, surf_alb, surf_nrm;
				if (lumen_sample_surface_cache(inst.card_slot, hit_pos, dir,
						lumen_ubo.card_frame_params.x, lumen_ubo.card_frame_params.y,
						radiance_atlas, albedo_atlas, normal_atlas, depth_atlas, owners_tex, bounds_tex,
						surf_rad, surf_alb, surf_nrm)) {
					radiance = surf_rad;
				} else {
					radiance = shade_fallback_instance(inst, hit_pos, -dir);
				}
				hit_src = vec3(0.0, 1.0, 0.0); // G = hardware RT
			}
		}
#else
		{
			float sw_t;
			uint inst_idx;
			vec3 sw_n;
			bool used_global;
			if (lumen_trace_software_ray(ray_origin, dir, 0.03, 128.0, true, sw_t, inst_idx, sw_n, used_global)) {
				hit = true;
				hit_t = sw_t;
				LumenRTInstance inst = rt_instances.data[inst_idx];
				vec3 hit_pos = ray_origin + dir * sw_t;
				vec3 surf_rad, surf_alb, surf_nrm;
				if (lumen_sample_surface_cache(inst.card_slot, hit_pos, dir,
						lumen_ubo.card_frame_params.x, lumen_ubo.card_frame_params.y,
						radiance_atlas, albedo_atlas, normal_atlas, depth_atlas, owners_tex, bounds_tex,
						surf_rad, surf_alb, surf_nrm)) {
					radiance = surf_rad;
				} else {
					radiance = shade_fallback_instance(inst, hit_pos, sw_n);
				}
				// G = Mesh SDF detail trace; G=0.5,B=0.5 = Global SDF trace.
				hit_src = used_global ? vec3(0.0, 0.5, 0.5) : vec3(0.0, 1.0, 0.0);
			}
		}
#endif
		// 3. Heightfield terrain tracing (when lumen_heightfield_enabled & heightfield built).
		if (!hit && (lumen_ubo.flags.x & 512u) != 0u && lumen_ubo.hf_y_meta.w > 0.5) {
			float hf_t;
			vec3 hf_n;
			if (lumen_trace_heightfield(ray_origin, dir, 0.05, 160.0, heightfield_tex, lumen_ubo.hf_origin_inv_sz, lumen_ubo.hf_y_meta, hf_t, hf_n)) {
				hit = true;
				hit_t = hf_t;
				uint hf_idx = uint(lumen_ubo.hf_y_meta.z);
				LumenRTInstance inst = rt_instances.data[hf_idx];
				vec3 hit_pos = ray_origin + dir * hf_t;
				vec3 surf_rad, surf_alb, surf_nrm;
				if (lumen_sample_surface_cache(inst.card_slot, hit_pos, dir,
						lumen_ubo.card_frame_params.x, lumen_ubo.card_frame_params.y,
						radiance_atlas, albedo_atlas, normal_atlas, depth_atlas, owners_tex, bounds_tex,
						surf_rad, surf_alb, surf_nrm)) {
					radiance = surf_rad;
				} else {
					radiance = shade_fallback_instance(inst, hit_pos, hf_n);
				}
				hit_src = vec3(0.0, 0.75, 0.25);
			}
		}

#ifdef LUMEN_TRACE_HARDWARE
		// 4. Far-Field dedicated TLAS trace (mask 0x04, 60m..1000m) when near-field misses.
		if (!hit && (lumen_ubo.flags.x & 256u) != 0u && (lumen_ubo.flags.x & 8u) != 0u) {
			rayQueryEXT rq_far;
			rayQueryInitializeEXT(rq_far, tlas, gl_RayFlagsOpaqueEXT, 0x04u, ray_origin, 40.0, dir, 1000.0);
			while (rayQueryProceedEXT(rq_far)) {
			}
			if (rayQueryGetIntersectionTypeEXT(rq_far, true) == gl_RayQueryCommittedIntersectionTriangleEXT) {
				hit = true;
				hit_t = rayQueryGetIntersectionTEXT(rq_far, true);
				uint inst_idx = rayQueryGetIntersectionInstanceCustomIndexEXT(rq_far, true);
				LumenRTInstance inst = rt_instances.data[inst_idx];
				vec3 hit_pos = ray_origin + dir * hit_t;
				vec3 surf_rad, surf_alb, surf_nrm;
				if (lumen_sample_surface_cache(inst.card_slot, hit_pos, dir,
						lumen_ubo.card_frame_params.x, lumen_ubo.card_frame_params.y,
						radiance_atlas, albedo_atlas, normal_atlas, depth_atlas, owners_tex, bounds_tex,
						surf_rad, surf_alb, surf_nrm)) {
					radiance = surf_rad;
				} else {
					radiance = shade_fallback_instance(inst, hit_pos, -dir);
				}
				hit_src = vec3(0.0, 0.25, 0.75);
			}
		}
#endif

		// 5. World-Space Radiance Cache / Sky fallback.
		if (!hit) {
			vec3 rc_rad;
			if (sample_world_radiance_cache(ray_origin + dir * 4.0, dir, rc_rad)) {
				radiance = rc_rad;
				hit_src = vec3(0.0, 0.5, 1.0);
			} else {
				radiance = eval_sky(dir);
				hit_src = vec3(0.0, 0.0, 1.0);
			}
		}
	}

	// Hair/Groom strand voxel occlusion transmittance modulation.
	if (lumen_ubo.hair_min_en.w > 0.5) {
		float hair_vis = lumen_sample_hair_transmittance(ray_origin, dir, hit_t, hair_voxels_tex, lumen_ubo.hair_min_en, lumen_ubo.hair_inv_sz);
		radiance *= hair_vis;
	}

	imageStore(probe_radiance_out, out_px, vec4(max(radiance, vec3(0.0)), hit_t));

	// Store representative hit-source diagnostic per probe (R=screen, G=HW RT, B=radiance cache/sky).
	s_hit_source[local_idx] = hit_src;
	barrier();
	if (local_idx == 0u) {
		vec3 avg_src = vec3(0.0);
		for (uint i = 0u; i < 64u; i++) {
			avg_src += s_hit_source[i];
		}
		imageStore(probe_hit_source_out, probe_coord, vec4(avg_src / 64.0, 1.0));
	}
}
