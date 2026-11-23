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

// World-Space Radiance Cache: 2 cascades, each 16x8x16 probes = 2048 probes/cascade (4096 total).
// Atlas layout: 64x64 probes of 8x8 octahedral texels = 512x512 RGBA16F.
// Cascade 0 uses probe rows 0..31 (y_px 0..255), Cascade 1 uses probe rows 32..63 (y_px 256..511).
// Within each cascade: probe_index = (z * 8 + y) * 16 + x -> tile = (probe_index % 64, probe_index / 64).

layout(set = 0, binding = 0) uniform sampler2D radiance_atlas;
layout(set = 0, binding = 1) uniform sampler2D albedo_atlas;
layout(set = 0, binding = 2) uniform sampler2D normal_atlas;
layout(set = 0, binding = 3) uniform sampler2D depth_atlas;
layout(set = 0, binding = 4) uniform usampler2D owners_tex;
layout(set = 0, binding = 5) uniform sampler2D bounds_tex;
layout(set = 0, binding = 6) uniform sampler2D prev_cache_tex;
layout(set = 0, binding = 7, rgba16f) uniform writeonly image2D cache_out;

layout(set = 0, binding = 8, std430) readonly buffer Instances {
	LumenRTInstance data[];
} rt_instances;

#ifdef LUMEN_TRACE_HARDWARE
layout(set = 0, binding = 9) uniform accelerationStructureEXT tlas;
#endif

layout(set = 0, binding = 10) uniform sampler2DArray sky_octmap;

layout(push_constant, std430) uniform Params {
	vec4 cascade0_origin_cell; // xyz = quantized world origin, w = cell_size
	vec4 cascade1_origin_cell;
	vec4 prev_cascade0_origin; // xyz = previous quantized origin
	vec4 prev_cascade1_origin;
	vec4 sky_color;
	uint tile_size;
	uint columns;
	uint frame_index;
	uint flags; // bit 0: reset, bit 1: sky_enabled, bit 2: use_sky_octmap, bit 3: has_tlas
	float sky_energy;
	float radiance_border_size;
	float ibl_exposure;
	uint update_slice;
} params;

vec3 eval_sky(vec3 dir) {
	if ((params.flags & 2u) == 0u) {
		return vec3(0.0);
	}
	if ((params.flags & 4u) != 0u) {
		vec2 uv = lumen_vec3_to_oct_with_border(dir, vec2(params.radiance_border_size, 1.0 - params.radiance_border_size * 2.0));
		return textureLod(sky_octmap, vec3(uv, 0.0), 0.0).rgb * params.sky_energy * params.ibl_exposure;
	}
	return params.sky_color.rgb * params.sky_energy;
}

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (px.x >= 512 || px.y >= 512) {
		return;
	}
	ivec2 probe_tile = px / 8;
	ivec2 oct_px = px % 8;
	uint cascade = probe_tile.y >= 32 ? 1u : 0u;
	uint local_tile_y = uint(probe_tile.y) - cascade * 32u;
	uint probe_idx = local_tile_y * 64u + uint(probe_tile.x);

	uint px_x = probe_idx % 16u;
	uint px_y = (probe_idx / 16u) % 8u;
	uint px_z = probe_idx / 128u;

	vec4 orig_cell = cascade == 0u ? params.cascade0_origin_cell : params.cascade1_origin_cell;
	vec3 prev_orig = cascade == 0u ? params.prev_cascade0_origin.xyz : params.prev_cascade1_origin.xyz;
	float cell = orig_cell.w;

	// World-space probe coordinate centered on quantized camera grid.
	ivec3 grid_min = ivec3(round(orig_cell.xyz / cell)) - ivec3(8, 4, 8);
	ivec3 prev_min = ivec3(round(prev_orig / cell)) - ivec3(8, 4, 8);
	ivec3 probe_grid = grid_min + ivec3(int(px_x), int(px_y), int(px_z));
	vec3 probe_world = (vec3(probe_grid) + 0.5) * cell;

	// Reproject previous toroidal slot if still inside previous clipmap bounds.
	bool reset = (params.flags & 1u) != 0u;
	ivec3 prev_rel = probe_grid - prev_min;
	bool valid_prev = !reset && all(greaterThanEqual(prev_rel, ivec3(0))) && all(lessThan(prev_rel, ivec3(16, 8, 16)));
	vec4 prev_val = vec4(0.0);
	if (valid_prev) {
		uint prev_idx = uint((prev_rel.z * 8 + prev_rel.y) * 16 + prev_rel.x);
		ivec2 prev_tile = ivec2(int(prev_idx % 64u), int(prev_idx / 64u) + int(cascade) * 32);
		prev_val = texelFetch(prev_cache_tex, prev_tile * 8 + oct_px, 0);
	}

	// Amortize probe tracing: update 1/4 of probes per frame unless newly scrolled in.
	bool do_trace = !valid_prev || ((probe_idx & 3u) == (params.update_slice & 3u));
	if (!do_trace) {
		imageStore(cache_out, px, prev_val);
		return;
	}

	vec2 jitter = lumen_rand2(uvec3(uint(px.x), uint(px.y), params.frame_index + 911u));
	vec2 oct_uv = (vec2(oct_px) + jitter) / 8.0;
	vec3 dir = lumen_oct_decode(oct_uv);

	vec3 rad = eval_sky(dir);
	float hit_t = 1000.0;

#ifdef LUMEN_TRACE_HARDWARE
	if ((params.flags & 8u) != 0u) {
		rayQueryEXT rq;
		rayQueryInitializeEXT(rq, tlas, gl_RayFlagsOpaqueEXT, 0x01u, probe_world, 0.05, dir, 250.0);
		while (rayQueryProceedEXT(rq)) {
		}
		if (rayQueryGetIntersectionTypeEXT(rq, true) == gl_RayQueryCommittedIntersectionTriangleEXT) {
			hit_t = rayQueryGetIntersectionTEXT(rq, true);
			uint inst_idx = rayQueryGetIntersectionInstanceCustomIndexEXT(rq, true);
			LumenRTInstance inst = rt_instances.data[inst_idx];
			vec3 hit_pos = probe_world + dir * hit_t;
			vec3 surf_rad, surf_alb, surf_nrm;
			if (lumen_sample_surface_cache(inst.card_slot, hit_pos, dir, params.tile_size, params.columns,
					radiance_atlas, albedo_atlas, normal_atlas, depth_atlas, owners_tex, bounds_tex, surf_rad, surf_alb, surf_nrm)) {
				rad = surf_rad;
			} else {
				rad = inst.emission;
			}
		}
	}
#else
	{
		float ht;
		uint inst_idx;
		vec3 hit_n;
		bool used_g;
		if (lumen_trace_software_ray(probe_world, dir, 0.08, 128.0, false, ht, inst_idx, hit_n, used_g)) {
			hit_t = ht;
			LumenRTInstance inst = rt_instances.data[inst_idx];
			vec3 hit_pos = probe_world + dir * ht;
			vec3 surf_rad, surf_alb, surf_nrm;
			if (lumen_sample_surface_cache(inst.card_slot, hit_pos, dir, params.tile_size, params.columns,
					radiance_atlas, albedo_atlas, normal_atlas, depth_atlas, owners_tex, bounds_tex, surf_rad, surf_alb, surf_nrm)) {
				rad = surf_rad;
			} else {
				rad = inst.emission;
			}
		}
	}
#endif

	float alpha = valid_prev ? 0.2 : 1.0;
	vec4 out_val = mix(prev_val, vec4(rad, hit_t), alpha);
	imageStore(cache_out, px, out_val);
}
