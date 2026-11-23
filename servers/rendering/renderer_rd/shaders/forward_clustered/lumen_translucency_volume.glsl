#[compute]

#version 460

#VERSION_DEFINES

#ifdef LUMEN_TRACE_HARDWARE
#extension GL_EXT_ray_query : enable
#endif

layout(local_size_x = 4, local_size_y = 4, local_size_z = 4) in;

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
} lumen_ubo;

layout(set = 0, binding = 1) uniform sampler2D radiance_atlas;
layout(set = 0, binding = 2) uniform sampler2D albedo_atlas;
layout(set = 0, binding = 3) uniform sampler2D normal_atlas;
layout(set = 0, binding = 4) uniform sampler2D depth_atlas;
layout(set = 0, binding = 5) uniform usampler2D owners_tex;
layout(set = 0, binding = 6) uniform sampler2D bounds_tex;
layout(set = 0, binding = 7) uniform sampler2D world_radiance_cache;
layout(set = 0, binding = 8) uniform sampler2DArray sky_octmap;
layout(set = 0, binding = 9) uniform sampler3D prev_volume_tex;

layout(set = 0, binding = 10, std430) readonly buffer Instances {
	LumenRTInstance data[];
} rt_instances;

#ifdef LUMEN_TRACE_HARDWARE
layout(set = 0, binding = 11) uniform accelerationStructureEXT tlas;
#endif

layout(set = 0, binding = 12, rgba16f) uniform writeonly image3D volume_out;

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

vec3 trace_volume_ray(vec3 origin, vec3 dir) {
#ifdef LUMEN_TRACE_HARDWARE
	if ((lumen_ubo.flags.x & 8u) != 0u) {
		rayQueryEXT rq;
		rayQueryInitializeEXT(rq, tlas, gl_RayFlagsOpaqueEXT, 0x01u, origin, 0.05, dir, 48.0);
		while (rayQueryProceedEXT(rq)) {
		}
		if (rayQueryGetIntersectionTypeEXT(rq, true) == gl_RayQueryCommittedIntersectionTriangleEXT) {
			float ht = rayQueryGetIntersectionTEXT(rq, true);
			uint inst_idx = rayQueryGetIntersectionInstanceCustomIndexEXT(rq, true);
			LumenRTInstance inst = rt_instances.data[inst_idx];
			vec3 rad, alb, nrm;
			if (lumen_sample_surface_cache(inst.card_slot, origin + dir * ht, dir,
					lumen_ubo.card_frame_params.x, lumen_ubo.card_frame_params.y,
					radiance_atlas, albedo_atlas, normal_atlas, depth_atlas, owners_tex, bounds_tex, rad, alb, nrm)) {
				return rad;
			}
			return inst.emission;
		}
	}
#else
	float ht;
	uint inst_idx;
	vec3 hit_n;
	bool used_g;
	if (lumen_trace_software_ray(origin, dir, 0.08, 48.0, true, ht, inst_idx, hit_n, used_g)) {
		LumenRTInstance inst = rt_instances.data[inst_idx];
		vec3 rad, alb, nrm;
		if (lumen_sample_surface_cache(inst.card_slot, origin + dir * ht, dir,
				lumen_ubo.card_frame_params.x, lumen_ubo.card_frame_params.y,
				radiance_atlas, albedo_atlas, normal_atlas, depth_atlas, owners_tex, bounds_tex, rad, alb, nrm)) {
			return rad;
		}
		return inst.emission;
	}
#endif
	return eval_sky(dir);
}

void main() {
	ivec3 vox = ivec3(gl_GlobalInvocationID.xyz);
	if (vox.x >= 32 || vox.y >= 18 || vox.z >= 32) {
		return;
	}

	// Frustum-aligned voxel mapping matching Godot's Volumetric Fog depth distribution (pow(z, 2.0) * 64m).
	vec2 uv = (vec2(vox.xy) + 0.5) / vec2(32.0, 18.0);
	float z_norm = (float(vox.z) + 0.5) / 32.0;
	float linear_z = max(lumen_ubo.sky_params.w, z_norm * z_norm * 64.0);

	// Reconstruct view ray at uv and scale to linear_z.
	vec4 h = lumen_ubo.inv_projection * vec4(uv * 2.0 - 1.0, 0.5, 1.0);
	vec3 view_dir = h.xyz / h.w;
	vec3 view_pos = view_dir * (linear_z / max(-view_dir.z, 1e-4));
	vec3 world_pos = (lumen_ubo.cam_transform * vec4(view_pos, 1.0)).xyz;

	// Trace 4 stratified spherical directions per voxel for isotropic translucency / fog GI.
	vec3 accum = vec3(0.0);
	for (uint r = 0u; r < 4u; r++) {
		vec2 rnd = lumen_rand2(uvec3(uint(vox.x) + uint(vox.z) * 37u, uint(vox.y), lumen_ubo.card_frame_params.z * 4u + r + 1301u));
		float z = 1.0 - 2.0 * rnd.x;
		float phi = 6.28318530718 * rnd.y;
		float s = sqrt(max(1.0 - z * z, 0.0));
		vec3 dir = vec3(cos(phi) * s, sin(phi) * s, z);
		accum += trace_volume_ray(world_pos, dir);
	}
	vec3 cur_rad = accum * 0.25 * lumen_ubo.sky_params.z;

	// Temporal EMA reprojection.
	bool reset = (lumen_ubo.flags.x & 128u) != 0u;
	vec3 final_rad = cur_rad;
	if (!reset) {
		vec4 prev_clip = lumen_ubo.prev_view_proj * vec4(world_pos, 1.0);
		if (prev_clip.w > 1e-4) {
			vec2 prev_uv = (prev_clip.xy / prev_clip.w) * 0.5 + 0.5;
			float prev_z = sqrt(clamp(linear_z / 64.0, 0.0, 1.0));
			if (all(greaterThanEqual(prev_uv, vec2(0.0))) && all(lessThanEqual(prev_uv, vec2(1.0)))) {
				vec3 prev_rad = textureLod(prev_volume_tex, vec3(prev_uv, prev_z), 0.0).rgb;
				final_rad = mix(prev_rad, cur_rad, 0.2);
			}
		}
	}

	imageStore(volume_out, vox, vec4(final_rad, 1.0));
}
