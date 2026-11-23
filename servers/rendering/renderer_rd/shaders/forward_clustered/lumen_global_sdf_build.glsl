#[compute]

#version 450

#VERSION_DEFINES

layout(local_size_x = 4, local_size_y = 4, local_size_z = 4) in;

#include "lumen_sdf_trace_inc.glsl"

layout(set = 0, binding = 0) uniform sampler3D mesh_sdf_atlas;
layout(set = 0, binding = 1, std430) readonly buffer SDFInstances {
	LumenSDFInstance data[];
} sdf_instances;
layout(set = 0, binding = 2, r16f) uniform writeonly image3D global_sdf_out;

layout(push_constant, std430) uniform Params {
	vec4 cascade0_origin_extent; // xyz = center, w = half_extent
	vec4 cascade1_origin_extent;
	uint instance_count;
	uint pad0;
	uint pad1;
	uint pad2;
} params;

void main() {
	ivec3 coord = ivec3(gl_GlobalInvocationID.xyz);
	if (coord.x >= 64 || coord.y >= 64 || coord.z >= 128) {
		return;
	}
	bool is_c1 = coord.z >= 64;
	ivec3 local_coord = ivec3(coord.x, coord.y, is_c1 ? (coord.z - 64) : coord.z);
	vec4 orig_ext = is_c1 ? params.cascade1_origin_extent : params.cascade0_origin_extent;
	vec3 uvw = (vec3(local_coord) + 0.5) / 64.0;
	vec3 world_p = orig_ext.xyz + (uvw * 2.0 - 1.0) * orig_ext.w;

	float min_d = orig_ext.w * 2.0;
	for (uint i = 0u; i < params.instance_count; i++) {
		LumenSDFInstance inst = sdf_instances.data[i];
		if ((inst.flags & 1u) == 0u) {
			continue; // Skip non-opaque in global opaque SDF.
		}
		// Fast world AABB lower-bound rejection.
		vec3 clamped = clamp(world_p, inst.world_aabb_min, inst.world_aabb_max);
		float box_d = length(world_p - clamped);
		if (box_d >= min_d) {
			continue;
		}
		float d = lumen_eval_instance_sdf(inst, world_p, mesh_sdf_atlas);
		min_d = min(min_d, d);
	}
	imageStore(global_sdf_out, coord, vec4(min_d, 0.0, 0.0, 0.0));
}
