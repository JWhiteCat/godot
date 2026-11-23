#[compute]

#version 460

#VERSION_DEFINES

#extension GL_EXT_ray_query : enable

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#include "lumen_common_inc.glsl"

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
} lumen_ubo;

layout(set = 0, binding = 1) uniform sampler2D deferred_normal_tex;
layout(set = 0, binding = 2) uniform sampler2D deferred_depth_tex;
layout(set = 0, binding = 3) uniform usampler2D deferred_instance_tex;
layout(set = 0, binding = 4) uniform sampler2D deferred_velocity_tex;

#ifdef MODE_RESTIR_TEMPORAL
layout(set = 0, binding = 5) uniform sampler2D radiance_atlas;
layout(set = 0, binding = 6) uniform sampler2D albedo_atlas;
layout(set = 0, binding = 7) uniform sampler2D normal_atlas;
layout(set = 0, binding = 8) uniform sampler2D depth_atlas;
layout(set = 0, binding = 9) uniform usampler2D owners_tex;
layout(set = 0, binding = 10) uniform sampler2D bounds_tex;
layout(set = 0, binding = 11) uniform sampler2DArray sky_octmap;
layout(set = 0, binding = 12) uniform sampler2D prev_res_pos_m;
layout(set = 0, binding = 13) uniform sampler2D prev_res_rad_w;
layout(set = 0, binding = 14) uniform sampler2D prev_normal_depth;
layout(set = 0, binding = 15, std430) readonly buffer Instances {
	LumenRTInstance data[];
} rt_instances;
layout(set = 0, binding = 16) uniform accelerationStructureEXT tlas;
layout(set = 0, binding = 17, rgba32f) uniform writeonly image2D out_res_pos_m;
layout(set = 0, binding = 18, rgba16f) uniform writeonly image2D out_res_rad_w;
#else
layout(set = 0, binding = 5) uniform sampler2D in_res_pos_m;
layout(set = 0, binding = 6) uniform sampler2D in_res_rad_w;
layout(set = 0, binding = 7) uniform sampler2D short_range_ao_tex;
layout(set = 0, binding = 8, rgba16f) uniform writeonly image2D raw_gi_out;
#endif

vec3 reconstruct_world(ivec2 px, out float linear_depth) {
	vec2 uv = (vec2(px) + 0.5) / vec2(lumen_ubo.screen_probe_size.xy);
	float depth = texelFetch(deferred_depth_tex, px, 0).r;
	vec4 h = lumen_ubo.inv_projection * vec4(uv * 2.0 - 1.0, depth, 1.0);
	vec3 view_pos = h.xyz / h.w;
	linear_depth = -view_pos.z;
	return (lumen_ubo.cam_transform * vec4(view_pos, 1.0)).xyz;
}

float lumen_luma(vec3 c) {
	return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

float lumen_hash(uvec3 seed) {
	return lumen_rand2(seed).x;
}

float target_pdf(vec3 rad, vec3 world_pos, vec3 world_n, vec3 sample_pos) {
	vec3 wi = normalize(sample_pos - world_pos);
	float ndotl = max(dot(world_n, wi), 0.0);
	return max(lumen_luma(rad) * ndotl, 1e-4);
}

#ifdef MODE_RESTIR_TEMPORAL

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

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 screen_size = ivec2(lumen_ubo.screen_probe_size.xy);
	if (any(greaterThanEqual(px, screen_size))) {
		return;
	}
	uint inst = texelFetch(deferred_instance_tex, px, 0).r;
	if (inst == 0u) {
		imageStore(out_res_pos_m, px, vec4(0.0));
		imageStore(out_res_rad_w, px, vec4(0.0));
		return;
	}

	float linear_depth;
	vec3 world_pos = reconstruct_world(px, linear_depth);
	vec3 view_n = texelFetch(deferred_normal_tex, px, 0).xyz;
	vec3 world_n = normalize((lumen_ubo.cam_transform * vec4(view_n, 0.0)).xyz);

	// 1. Initial candidate sampling (HW Ray Query cosine-weighted hemisphere sample -> unbiased p_q = cos/PI).
	vec2 rnd = lumen_rand2(uvec3(uint(px.x), uint(px.y), lumen_ubo.card_frame_params.z * 3u + 17u));
	vec3 dir = lumen_cosine_hemisphere(rnd, world_n);
	vec3 origin = world_pos + world_n * (0.02 + 0.002 * linear_depth);

	vec3 hit_pos = origin + dir * 200.0;
	vec3 sample_rad = eval_sky(dir);
	if ((lumen_ubo.flags.x & 8u) != 0u) {
		rayQueryEXT rq;
		rayQueryInitializeEXT(rq, tlas, gl_RayFlagsOpaqueEXT, 0x01u, origin, 0.015, dir, 150.0);
		while (rayQueryProceedEXT(rq)) {
		}
		if (rayQueryGetIntersectionTypeEXT(rq, true) == gl_RayQueryCommittedIntersectionTriangleEXT) {
			float ht = rayQueryGetIntersectionTEXT(rq, true);
			hit_pos = origin + dir * ht;
			uint h_idx = rayQueryGetIntersectionInstanceCustomIndexEXT(rq, true);
			LumenRTInstance h_inst = rt_instances.data[h_idx];
			vec3 rad, alb, nrm;
			if (lumen_sample_surface_cache(h_inst.card_slot, hit_pos, dir,
					lumen_ubo.card_frame_params.x, lumen_ubo.card_frame_params.y,
					radiance_atlas, albedo_atlas, normal_atlas, depth_atlas, owners_tex, bounds_tex, rad, alb, nrm)) {
				sample_rad = rad;
			} else {
				sample_rad = h_inst.emission;
			}
		}
	}

	// Reservoir state: (hit_pos, M), (sample_rad, W)
	float p_cur = target_pdf(sample_rad, world_pos, world_n, hit_pos);
	float ndotl_cur = max(dot(world_n, dir), 1e-4);
	// Cosine PDF = ndotl / PI, irradiance integral factor = (1/PI) * ndotl -> ratio cancels to 1.0!
	float w_sum = p_cur / max(ndotl_cur, 1e-4);
	vec3 res_pos = hit_pos;
	vec3 res_rad = sample_rad;
	float res_M = 1.0;

	// 2. Temporal reservoir reuse via motion vectors.
	bool reset = (lumen_ubo.flags.x & 128u) != 0u;
	if (!reset) {
		vec2 uv = (vec2(px) + 0.5) / vec2(screen_size);
		vec2 vel = texelFetch(deferred_velocity_tex, px, 0).xy;
		vec2 prev_uv = uv + vel;
		if (all(greaterThanEqual(prev_uv, vec2(0.0))) && all(lessThanEqual(prev_uv, vec2(1.0)))) {
			ivec2 ppx = clamp(ivec2(prev_uv * vec2(screen_size)), ivec2(0), screen_size - 1);
			vec4 prev_nd = texelFetch(prev_normal_depth, ppx, 0);
			if (prev_nd.w > 0.0 && dot(world_n, prev_nd.xyz) > 0.85 && abs(linear_depth - prev_nd.w) / max(linear_depth, 0.1) < 0.08) {
				vec4 prev_pm = texelFetch(prev_res_pos_m, ppx, 0);
				vec4 prev_rw = texelFetch(prev_res_rad_w, ppx, 0);
				float prev_M = min(prev_pm.w, 16.0);
				if (prev_M > 0.5 && prev_rw.w > 0.0) {
					float p_prev = target_pdf(prev_rw.rgb, world_pos, world_n, prev_pm.xyz);
					float w_prev = p_prev * prev_rw.w * prev_M;
					w_sum += w_prev;
					res_M += prev_M;
					float u = lumen_hash(uvec3(uint(px.x), uint(px.y), lumen_ubo.card_frame_params.z * 7u + 113u));
					if (u * w_sum < w_prev) {
						res_pos = prev_pm.xyz;
						res_rad = prev_rw.rgb;
					}
				}
			}
		}
	}

	float p_final = target_pdf(res_rad, world_pos, world_n, res_pos);
	float W = (p_final > 1e-6 && res_M > 0.0) ? (w_sum / (p_final * res_M)) : 0.0;
	W = clamp(W, 0.0, 20.0);

	imageStore(out_res_pos_m, px, vec4(res_pos, res_M));
	imageStore(out_res_rad_w, px, vec4(res_rad, W));
}

#else // MODE_RESTIR_SPATIAL

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 screen_size = ivec2(lumen_ubo.screen_probe_size.xy);
	if (any(greaterThanEqual(px, screen_size))) {
		return;
	}
	uint inst = texelFetch(deferred_instance_tex, px, 0).r;
	if (inst == 0u) {
		imageStore(raw_gi_out, px, vec4(0.0));
		return;
	}

	float linear_depth;
	vec3 world_pos = reconstruct_world(px, linear_depth);
	vec3 view_n = texelFetch(deferred_normal_tex, px, 0).xyz;
	vec3 world_n = normalize((lumen_ubo.cam_transform * vec4(view_n, 0.0)).xyz);

	vec4 c_pm = texelFetch(in_res_pos_m, px, 0);
	vec4 c_rw = texelFetch(in_res_rad_w, px, 0);
	vec3 res_pos = c_pm.xyz;
	vec3 res_rad = c_rw.rgb;
	float res_M = max(c_pm.w, 1.0);
	float p_c = target_pdf(res_rad, world_pos, world_n, res_pos);
	float w_sum = p_c * c_rw.w * res_M;

	// Spatial reservoir reuse (4 neighbors in 10px disk).
	for (uint n = 0u; n < 4u; n++) {
		vec2 rnd = lumen_rand2(uvec3(uint(px.x), uint(px.y), lumen_ubo.card_frame_params.z * 5u + n + 701u));
		float ang = 6.2831853 * rnd.x;
		float rad = sqrt(rnd.y) * 10.0;
		ivec2 qpx = clamp(px + ivec2(round(vec2(cos(ang), sin(ang)) * rad)), ivec2(0), screen_size - 1);
		if (texelFetch(deferred_instance_tex, qpx, 0).r == 0u) {
			continue;
		}
		float q_depth;
		vec3 q_pos = reconstruct_world(qpx, q_depth);
		vec3 q_vn = texelFetch(deferred_normal_tex, qpx, 0).xyz;
		vec3 q_n = normalize((lumen_ubo.cam_transform * vec4(q_vn, 0.0)).xyz);
		if (dot(world_n, q_n) < 0.85 || abs(linear_depth - q_depth) / max(linear_depth, 0.1) > 0.08) {
			continue;
		}
		vec4 q_pm = texelFetch(in_res_pos_m, qpx, 0);
		vec4 q_rw = texelFetch(in_res_rad_w, qpx, 0);
		float q_M = min(q_pm.w, 8.0);
		if (q_M < 0.5 || q_rw.w <= 0.0) {
			continue;
		}
		float p_q = target_pdf(q_rw.rgb, world_pos, world_n, q_pm.xyz);
		float w_q = p_q * q_rw.w * q_M;
		w_sum += w_q;
		res_M += q_M;
		float u = lumen_hash(uvec3(uint(qpx.x), uint(qpx.y), lumen_ubo.card_frame_params.z * 11u + n + 997u));
		if (u * w_sum < w_q) {
			res_pos = q_pm.xyz;
			res_rad = q_rw.rgb;
		}
	}

	float p_final = target_pdf(res_rad, world_pos, world_n, res_pos);
	float W = (p_final > 1e-6 && res_M > 0.0) ? clamp(w_sum / (p_final * res_M), 0.0, 20.0) : 0.0;
	vec3 wi = normalize(res_pos - world_pos);
	float ndotl = max(dot(world_n, wi), 0.0);
	vec3 gi = res_rad * ndotl * W * lumen_ubo.sky_params.z;

	float ao = texelFetch(short_range_ao_tex, px, 0).a;
	imageStore(raw_gi_out, px, vec4(gi, ao));
}

#endif
