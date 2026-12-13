#[compute]

#version 460

#VERSION_DEFINES

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#define MAX_ENDFIELD_CAPSULES 64

layout(set = 0, binding = 0, std140) uniform EndFieldCapsuleUBO {
	mat4 inv_projection;
	mat4 cam_transform;
	uvec4 screen_size_count; // xy = screen_size, z = capsule_count, w = flags
	vec4 params; // x = capsule_intensity, y = max_dist, z = softness, w = pad
	vec4 capsules[MAX_ENDFIELD_CAPSULES * 2]; // [2*i] = (posA.xyz, radius), [2*i+1] = (posB.xyz, strength)
} ubo;

layout(set = 0, binding = 1) uniform sampler2D deferred_depth_tex;
layout(set = 0, binding = 2) uniform sampler2D deferred_normal_tex;
layout(set = 0, binding = 3) uniform usampler2D deferred_props_tex;
layout(set = 0, binding = 4, r16f) uniform writeonly image2D capsule_ao_out;

vec3 reconstruct_view_pos(vec2 uv, float depth) {
	vec4 clip = vec4(uv * 2.0 - 1.0, depth, 1.0);
	vec4 view = ubo.inv_projection * clip;
	return view.xyz / max(abs(view.w), 1e-6) * sign(view.w);
}

// EndField HGRP_CapsuleShadowCaster:
// Multi-sphere stepping along each bone capsule axis at 1.5 * radius, accumulating analytic
// spherical solid-angle occlusion saturate(dot(N, d) * (r / l)^2) with neighbor overlap
// subtraction via smoothstep. Skips character pixels (bit 30 == Stencil & 7 == 4).
void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 sz = ivec2(ubo.screen_size_count.xy);
	if (any(greaterThanEqual(px, sz))) {
		return;
	}

	float depth = texelFetch(deferred_depth_tex, px, 0).r;
	if (depth <= 1e-6) {
		imageStore(capsule_ao_out, px, vec4(1.0));
		return;
	}

	// Skip character pixels (equivalent to hardware Stencil & 0x07 != 4).
	uvec2 props = texelFetch(deferred_props_tex, px, 0).rg;
	if ((props.y & (1u << 30u)) != 0u) {
		imageStore(capsule_ao_out, px, vec4(1.0));
		return;
	}

	uint count = min(ubo.screen_size_count.z, uint(MAX_ENDFIELD_CAPSULES));
	float intensity = ubo.params.x;
	if (count == 0u || intensity <= 1e-4) {
		imageStore(capsule_ao_out, px, vec4(1.0));
		return;
	}

	vec2 uv = (vec2(px) + 0.5) / vec2(sz);
	vec3 view_pos = reconstruct_view_pos(uv, depth);
	vec3 world_pos = (ubo.cam_transform * vec4(view_pos, 1.0)).xyz;
	vec3 view_n = normalize(texelFetch(deferred_normal_tex, px, 0).xyz);
	vec3 world_n = normalize(mat3(ubo.cam_transform) * view_n);

	float total_occ = 0.0;
	for (uint i = 0u; i < count; i++) {
		vec4 cap_a = ubo.capsules[i * 2u];
		vec4 cap_b = ubo.capsules[i * 2u + 1u];
		vec3 pos_a = cap_a.xyz;
		float radius = max(cap_a.w, 0.02);
		vec3 pos_b = cap_b.xyz;
		float strength = cap_b.w;
		if (strength <= 1e-4) {
			continue;
		}

		// Quick bounding reject around capsule midpoint.
		vec3 seg = pos_b - pos_a;
		float seg_len = length(seg);
		vec3 mid = 0.5 * (pos_a + pos_b);
		float max_reach = seg_len * 0.5 + radius * 14.0;
		vec3 to_mid = mid - world_pos;
		if (dot(to_mid, to_mid) > max_reach * max_reach) {
			continue;
		}

		// Multi-sphere stepping at 1.5 * radius along capsule axis.
		float step_dist = 1.5 * radius;
		int steps = clamp(int(ceil(seg_len / max(step_dist, 0.01))) + 1, 1, 6);
		float prev_occ = 0.0;
		float cap_occ = 0.0;

		for (int s = 0; s < steps; s++) {
			float t = (steps > 1) ? (float(s) / float(steps - 1)) : 0.5;
			vec3 sphere_pos = mix(pos_a, pos_b, t);
			vec3 delta = sphere_pos - world_pos;
			float dist_sq = dot(delta, delta);
			float dist = sqrt(max(dist_sq, 1e-5));
			vec3 dir = delta / dist;

			float n_dot_d = max(dot(world_n, dir), 0.0);
			float r_over_l = radius / max(dist, radius);
			// Solid-angle sphere occlusion with soft distance attenuation.
			float occ = clamp(n_dot_d * (r_over_l * r_over_l) * 1.35, 0.0, 1.0);
			occ *= smoothstep(radius * 12.0, radius * 1.5, dist);

			// Subtract overlap with previous adjacent sphere via smoothstep.
			float overlap = smoothstep(0.0, 1.0, min(prev_occ, occ)) * 0.42;
			cap_occ += max(occ - overlap, 0.0);
			prev_occ = occ;
		}

		total_occ += clamp(cap_occ, 0.0, 1.0) * strength;
	}

	float ao = clamp(1.0 - clamp(total_occ * intensity, 0.0, 0.92), 0.08, 1.0);
	imageStore(capsule_ao_out, px, vec4(ao, 0.0, 0.0, 1.0));
}
