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
layout(set = 0, binding = 4) uniform sampler2D deferred_velocity_tex;
layout(set = 0, binding = 5) uniform sampler2D prev_ao_tex;
layout(set = 0, binding = 6) uniform sampler2D prev_normal_depth_tex;

#ifdef LUMEN_TRACE_HARDWARE
layout(set = 0, binding = 7) uniform accelerationStructureEXT tlas;
#endif

layout(set = 0, binding = 8, rgba16f) uniform writeonly image2D short_range_ao_out;
layout(set = 0, binding = 9) uniform sampler3D hair_voxels_tex;

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 screen_size = ivec2(lumen_ubo.screen_probe_size.xy);
	if (any(greaterThanEqual(px, screen_size))) {
		return;
	}
	uint inst = texelFetch(deferred_instance_tex, px, 0).r;
	if (inst == 0u) {
		imageStore(short_range_ao_out, px, vec4(0.0, 1.0, 0.0, 1.0));
		return;
	}

	vec2 uv = (vec2(px) + 0.5) / vec2(screen_size);
	float depth = texelFetch(deferred_depth_tex, px, 0).r;
	vec4 h = lumen_ubo.inv_projection * vec4(uv * 2.0 - 1.0, depth, 1.0);
	vec3 view_pos = h.xyz / h.w;
	float linear_depth = -view_pos.z;
	vec3 world_pos = (lumen_ubo.cam_transform * vec4(view_pos, 1.0)).xyz;
	vec3 view_n = texelFetch(deferred_normal_tex, px, 0).xyz;
	vec3 world_n = normalize((lumen_ubo.cam_transform * vec4(view_n, 0.0)).xyz);

	if ((lumen_ubo.flags.x & 64u) == 0u) {
		imageStore(short_range_ao_out, px, vec4(world_n, 1.0));
		return;
	}

	vec3 origin = world_pos + world_n * (0.015 + 0.002 * linear_depth);
	const uint RAYS = 4u;
	const float AO_RADIUS = 0.55;
	vec3 bent_n = vec3(0.0);
	float unoccluded = 0.0;

	for (uint r = 0u; r < RAYS; r++) {
		vec2 rnd = lumen_rand2(uvec3(uint(px.x), uint(px.y), lumen_ubo.card_frame_params.z * RAYS + r + 521u));
		vec3 dir = lumen_cosine_hemisphere(rnd, world_n);
		bool hit = false;
		float hit_t = AO_RADIUS;
#ifdef LUMEN_TRACE_HARDWARE
		if ((lumen_ubo.flags.x & 8u) != 0u) {
			rayQueryEXT rq;
			rayQueryInitializeEXT(rq, tlas, gl_RayFlagsOpaqueEXT, 0x01u, origin, 0.01, dir, AO_RADIUS);
			while (rayQueryProceedEXT(rq)) {
			}
			if (rayQueryGetIntersectionTypeEXT(rq, true) == gl_RayQueryCommittedIntersectionTriangleEXT) {
				hit = true;
				hit_t = rayQueryGetIntersectionTEXT(rq, true);
			}
		}
#else
		{
			float sw_t;
			uint sw_inst;
			vec3 sw_n;
			bool sw_g;
			if (lumen_trace_software_ray(origin, dir, 0.03, AO_RADIUS, true, sw_t, sw_inst, sw_n, sw_g)) {
				hit = true;
				hit_t = sw_t;
			}
		}
#endif
		// Smooth distance falloff so very close contact occludes strongly, grazing far hits gently.
		float vis = hit ? smoothstep(0.05, AO_RADIUS, hit_t) : 1.0;
		if (lumen_ubo.hair_min_en.w > 0.5) {
			vis *= lumen_sample_hair_transmittance(origin, dir, hit_t, hair_voxels_tex, lumen_ubo.hair_min_en, lumen_ubo.hair_inv_sz);
		}
		unoccluded += vis;
		bent_n += dir * vis;
	}
	float ao = unoccluded / float(RAYS);
	bent_n = length(bent_n) > 0.001 ? normalize(bent_n) : world_n;

	// Temporal smoothing via motion vectors.
	if ((lumen_ubo.flags.x & 128u) == 0u) {
		vec2 vel = texelFetch(deferred_velocity_tex, px, 0).rg;
		vec2 prev_uv = uv + vel;
		if (all(greaterThanEqual(prev_uv, vec2(0.0))) && all(lessThanEqual(prev_uv, vec2(1.0)))) {
			vec4 prev_nd = textureLod(prev_normal_depth_tex, prev_uv, 0.0);
			float depth_diff = abs(prev_nd.w - linear_depth);
			if (prev_nd.w > 0.0 && depth_diff < 0.06 * linear_depth + 0.03 && dot(prev_nd.xyz, world_n) > 0.85) {
				vec4 prev_ao = textureLod(prev_ao_tex, prev_uv, 0.0);
				ao = mix(prev_ao.w, ao, 0.25);
				bent_n = normalize(mix(prev_ao.xyz, bent_n, 0.25));
			}
		}
	}

	imageStore(short_range_ao_out, px, vec4(bent_n, clamp(ao, 0.0, 1.0)));
}
