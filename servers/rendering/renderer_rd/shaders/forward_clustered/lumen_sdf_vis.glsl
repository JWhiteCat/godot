#[compute]

#version 450

#VERSION_DEFINES

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#include "lumen_sdf_trace_inc.glsl"

layout(set = 0, binding = 0) uniform sampler3D global_sdf_tex;
layout(set = 0, binding = 1, rgba16f) uniform writeonly image2D vis_out;

layout(push_constant, std430) uniform Params {
	vec4 cam_origin_inv_p00; // xyz = origin, w = 1/proj[0][0]
	vec4 cam_right_inv_p11;  // xyz = right, w = 1/proj[1][1]
	vec4 cam_up;             // xyz = up
	vec4 cam_fwd;            // xyz = forward (-Z basis)
	vec4 cascade0_origin_extent;
	vec4 cascade1_origin_extent;
	uvec4 screen_size;
} params;

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (px.x >= int(params.screen_size.x) || px.y >= int(params.screen_size.y)) {
		return;
	}
	vec2 ndc = ((vec2(px) + 0.5) / vec2(params.screen_size.xy)) * 2.0 - 1.0;
	vec3 origin = params.cam_origin_inv_p00.xyz;
	vec3 dir = normalize(
			params.cam_fwd.xyz +
			params.cam_right_inv_p11.xyz * (ndc.x * params.cam_origin_inv_p00.w) +
			params.cam_up.xyz * (-ndc.y * params.cam_right_inv_p11.w));

	float t = 0.2;
	bool hit = false;
	vec3 p = origin;
	for (int s = 0; s < 64 && t < 64.0; s++) {
		p = origin + dir * t;
		float d = lumen_sample_global_sdf(p, params.cascade0_origin_extent, params.cascade1_origin_extent, global_sdf_tex);
		if (d <= 0.04 + 0.004 * t) {
			hit = true;
			break;
		}
		t += max(d * 0.9, 0.05);
	}

	vec3 col = vec3(0.03, 0.05, 0.08);
	if (hit) {
		const float e = 0.08;
		float gx = lumen_sample_global_sdf(p + vec3(e, 0, 0), params.cascade0_origin_extent, params.cascade1_origin_extent, global_sdf_tex) -
				lumen_sample_global_sdf(p - vec3(e, 0, 0), params.cascade0_origin_extent, params.cascade1_origin_extent, global_sdf_tex);
		float gy = lumen_sample_global_sdf(p + vec3(0, e, 0), params.cascade0_origin_extent, params.cascade1_origin_extent, global_sdf_tex) -
				lumen_sample_global_sdf(p - vec3(0, e, 0), params.cascade0_origin_extent, params.cascade1_origin_extent, global_sdf_tex);
		float gz = lumen_sample_global_sdf(p + vec3(0, 0, e), params.cascade0_origin_extent, params.cascade1_origin_extent, global_sdf_tex) -
				lumen_sample_global_sdf(p - vec3(0, 0, e), params.cascade0_origin_extent, params.cascade1_origin_extent, global_sdf_tex);
		vec3 n = normalize(vec3(gx, gy, gz) + vec3(1e-5));
		float ndl = 0.25 + 0.75 * max(dot(n, normalize(vec3(0.4, 0.8, 0.5))), 0.0);
		vec3 band = t < 16.0 ? vec3(0.45, 0.85, 0.95) : vec3(0.95, 0.65, 0.35);
		col = band * ndl;
	}
	imageStore(vis_out, px, vec4(col, 1.0));
}
