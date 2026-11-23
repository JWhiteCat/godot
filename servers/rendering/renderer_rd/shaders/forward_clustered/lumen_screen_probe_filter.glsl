#[compute]

#version 460

#VERSION_DEFINES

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

layout(set = 0, binding = 1) uniform sampler2D probe_radiance_in;
layout(set = 0, binding = 2) uniform sampler2D probe_pos_tex;
layout(set = 0, binding = 3) uniform sampler2D probe_normal_tex;

// Filtered irradiance + directional SH packed into 2x2 texels per probe (probe_grid * 2, RGBA16F):
// (0,0) = L0 (mean cosine-weighted diffuse_indirect RGB)
// (1,0) = L1x (directional X moment RGB)
// (0,1) = L1y (directional Y moment RGB)
// (1,1) = L1z (directional Z moment RGB)
layout(set = 0, binding = 4, rgba16f) uniform writeonly image2D probe_sh_out;

void main() {
	ivec2 probe_coord = ivec2(gl_GlobalInvocationID.xy);
	ivec2 probe_grid = ivec2(lumen_ubo.screen_probe_size.zw);
	if (any(greaterThanEqual(probe_coord, probe_grid))) {
		return;
	}

	vec4 center_pos_d = texelFetch(probe_pos_tex, probe_coord, 0);
	vec4 center_n_v = texelFetch(probe_normal_tex, probe_coord, 0);
	ivec2 out_base = probe_coord * 2;
	if (center_n_v.w < 0.5) {
		imageStore(probe_sh_out, out_base + ivec2(0, 0), vec4(0.0));
		imageStore(probe_sh_out, out_base + ivec2(1, 0), vec4(0.0));
		imageStore(probe_sh_out, out_base + ivec2(0, 1), vec4(0.0));
		imageStore(probe_sh_out, out_base + ivec2(1, 1), vec4(0.0));
		return;
	}

	vec3 c_pos = center_pos_d.xyz;
	float c_depth = center_pos_d.w;
	vec3 c_n = normalize(center_n_v.xyz);

	// 3x3 edge-stopping spatial gather across neighbor screen probes.
	vec3 sh_l0 = vec3(0.0);
	vec3 sh_lx = vec3(0.0);
	vec3 sh_ly = vec3(0.0);
	vec3 sh_lz = vec3(0.0);
	float total_probe_w = 0.0;

	for (int dy = -1; dy <= 1; dy++) {
		for (int dx = -1; dx <= 1; dx++) {
			ivec2 nc = probe_coord + ivec2(dx, dy);
			if (any(lessThan(nc, ivec2(0))) || any(greaterThanEqual(nc, probe_grid))) {
				continue;
			}
			vec4 n_pos_d = texelFetch(probe_pos_tex, nc, 0);
			vec4 n_n_v = texelFetch(probe_normal_tex, nc, 0);
			if (n_n_v.w < 0.5) {
				continue;
			}
			vec3 n_n = normalize(n_n_v.xyz);
			float n_dot = dot(c_n, n_n);
			if (n_dot < 0.7) {
				continue;
			}
			float plane_dist = abs(dot(n_pos_d.xyz - c_pos, c_n));
			float plane_tol = 0.06 * c_depth + 0.05;
			float spatial_w = (dx == 0 && dy == 0) ? 1.0 : 0.65;
			float w = spatial_w * exp(-plane_dist / plane_tol) * pow(n_dot, 4.0);
			if (w < 0.01) {
				continue;
			}

			// Integrate 8x8 cosine-weighted hemisphere cells of neighbor probe.
			vec3 p_l0 = vec3(0.0);
			vec3 p_lx = vec3(0.0);
			vec3 p_ly = vec3(0.0);
			vec3 p_lz = vec3(0.0);
			for (int oy = 0; oy < 8; oy++) {
				for (int ox = 0; ox < 8; ox++) {
					vec3 rad = texelFetch(probe_radiance_in, nc * 8 + ivec2(ox, oy), 0).rgb;
					vec2 cell_uv = (vec2(ox, oy) + 0.5) / 8.0;
					vec3 dir = lumen_concentric_cosine_hemisphere(cell_uv, n_n);
					p_l0 += rad;
					p_lx += rad * dir.x;
					p_ly += rad * dir.y;
					p_lz += rad * dir.z;
				}
			}
			p_l0 /= 64.0;
			p_lx /= 64.0;
			p_ly /= 64.0;
			p_lz /= 64.0;

			sh_l0 += p_l0 * w;
			sh_lx += p_lx * w;
			sh_ly += p_ly * w;
			sh_lz += p_lz * w;
			total_probe_w += w;
		}
	}

	if (total_probe_w > 0.0001) {
		sh_l0 /= total_probe_w;
		sh_lx /= total_probe_w;
		sh_ly /= total_probe_w;
		sh_lz /= total_probe_w;
	}

	imageStore(probe_sh_out, out_base + ivec2(0, 0), vec4(sh_l0, 1.0));
	imageStore(probe_sh_out, out_base + ivec2(1, 0), vec4(sh_lx, 0.0));
	imageStore(probe_sh_out, out_base + ivec2(0, 1), vec4(sh_ly, 0.0));
	imageStore(probe_sh_out, out_base + ivec2(1, 1), vec4(sh_lz, 0.0));
}
