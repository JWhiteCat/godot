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

#ifdef MODE_INTEGRATE_TEMPORAL
layout(set = 0, binding = 2) uniform sampler2D deferred_normal_tex;
layout(set = 0, binding = 4) uniform sampler2D deferred_depth_tex;
layout(set = 0, binding = 5) uniform usampler2D deferred_instance_tex;
layout(set = 0, binding = 6) uniform sampler2D deferred_velocity_tex;
layout(set = 0, binding = 7) uniform sampler2D probe_sh_tex;
layout(set = 0, binding = 8) uniform sampler2D probe_pos_tex;
layout(set = 0, binding = 9) uniform sampler2D probe_normal_tex;
layout(set = 0, binding = 10) uniform sampler2D short_range_ao_tex;
layout(set = 0, binding = 11) uniform sampler2D prev_gi_tex;
layout(set = 0, binding = 12) uniform sampler2D prev_normal_depth_tex;
layout(set = 0, binding = 14, rgba16f) uniform writeonly image2D raw_gi_out;
#elif defined(MODE_INTEGRATE_IRRADIANCE_FIELD)
layout(set = 0, binding = 2) uniform sampler2D deferred_normal_tex;
layout(set = 0, binding = 4) uniform sampler2D deferred_depth_tex;
layout(set = 0, binding = 5) uniform usampler2D deferred_instance_tex;
layout(set = 0, binding = 6) uniform sampler2D deferred_velocity_tex;
layout(set = 0, binding = 7) uniform sampler2D world_radiance_cache;
layout(set = 0, binding = 10) uniform sampler2D short_range_ao_tex;
layout(set = 0, binding = 11) uniform sampler2D prev_gi_tex;
layout(set = 0, binding = 12) uniform sampler2D prev_normal_depth_tex;
layout(set = 0, binding = 14, rgba16f) uniform writeonly image2D raw_gi_out;
layout(set = 0, binding = 19) uniform usampler2D deferred_props_tex;
#else
layout(set = 0, binding = 1) uniform sampler2D deferred_albedo_tex;
layout(set = 0, binding = 2) uniform sampler2D deferred_normal_tex;
layout(set = 0, binding = 3) uniform sampler2D deferred_material_tex;
layout(set = 0, binding = 4) uniform sampler2D deferred_depth_tex;
layout(set = 0, binding = 5) uniform usampler2D deferred_instance_tex;
layout(set = 0, binding = 13) uniform sampler2D raw_gi_in;
layout(set = 0, binding = 15, rgba16f) uniform writeonly image2D diffuse_indirect_out;
layout(set = 0, binding = 16, rgba16f) uniform writeonly image2D normal_depth_out;
layout(set = 0, binding = 17, rgba16f) uniform image2D scene_color_io;
layout(set = 0, binding = 18, rgba16f) uniform writeonly image2D scene_color_copy_out;
layout(set = 0, binding = 19) uniform usampler2D deferred_props_tex;
layout(set = 0, binding = 20, rgba16f) uniform writeonly image2D foliage_backface_out;
layout(set = 0, binding = 21) uniform sampler2D world_radiance_cache;
#endif

vec3 reconstruct_world(ivec2 px, out float linear_depth) {
	vec2 uv = (vec2(px) + 0.5) / vec2(lumen_ubo.screen_probe_size.xy);
	float depth = texelFetch(deferred_depth_tex, px, 0).r;
	vec4 h = lumen_ubo.inv_projection * vec4(uv * 2.0 - 1.0, depth, 1.0);
	vec3 view_pos = h.xyz / h.w;
	linear_depth = -view_pos.z;
	return (lumen_ubo.cam_transform * vec4(view_pos, 1.0)).xyz;
}

#ifdef MODE_INTEGRATE_TEMPORAL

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

	// Bilateral upsample from 4 nearest screen probes.
	float spacing = float(lumen_ubo.card_frame_params.w);
	ivec2 probe_grid = ivec2(lumen_ubo.screen_probe_size.zw);
	vec2 pf = (vec2(px) + 0.5) / spacing - 0.5;
	ivec2 p0 = clamp(ivec2(floor(pf)), ivec2(0), probe_grid - 1);
	vec2 frac = clamp(pf - vec2(p0), vec2(0.0), vec2(1.0));

	vec3 gi_accum = vec3(0.0);
	float w_sum = 0.0;
	vec3 fallback_gi = vec3(0.0);
	float fallback_w = 0.0;

	for (int dy = 0; dy <= 1; dy++) {
		for (int dx = 0; dx <= 1; dx++) {
			ivec2 pc = clamp(p0 + ivec2(dx, dy), ivec2(0), probe_grid - 1);
			vec4 p_pos_d = texelFetch(probe_pos_tex, pc, 0);
			vec4 p_n_v = texelFetch(probe_normal_tex, pc, 0);
			if (p_n_v.w < 0.5) {
				continue;
			}
			vec3 p_n = normalize(p_n_v.xyz);
			float bilinear_w = (dx == 0 ? (1.0 - frac.x) : frac.x) * (dy == 0 ? (1.0 - frac.y) : frac.y);

			ivec2 sh_base = pc * 2;
			vec3 l0 = texelFetch(probe_sh_tex, sh_base + ivec2(0, 0), 0).rgb;
			vec3 lx = texelFetch(probe_sh_tex, sh_base + ivec2(1, 0), 0).rgb;
			vec3 ly = texelFetch(probe_sh_tex, sh_base + ivec2(0, 1), 0).rgb;
			vec3 lz = texelFetch(probe_sh_tex, sh_base + ivec2(1, 1), 0).rgb;

			// Directional shading preserves normal detail while staying exact when world_n == p_n.
			vec3 dir_probe = lx * p_n.x + ly * p_n.y + lz * p_n.z;
			vec3 dir_pixel = lx * world_n.x + ly * world_n.y + lz * world_n.z;
			vec3 probe_gi = max(l0 + (dir_pixel - dir_probe) * 0.5, vec3(0.0));

			float plane_dist = abs(dot(world_pos - p_pos_d.xyz, world_n));
			float plane_tol = 0.05 * linear_depth + 0.04;
			float n_dot = max(dot(world_n, p_n), 0.0);
			float geo_w = exp(-plane_dist / plane_tol) * pow(n_dot, 4.0);
			float w = max(bilinear_w, 0.05) * geo_w;

			gi_accum += probe_gi * w;
			w_sum += w;

			float fw = max(bilinear_w, 0.05) * (0.05 + n_dot);
			fallback_gi += probe_gi * fw;
			fallback_w += fw;
		}
	}

	vec3 cur_gi = (w_sum > 0.0001) ? (gi_accum / w_sum) : (fallback_w > 0.0001 ? fallback_gi / fallback_w : vec3(0.0));

	// Apply short-range contact AO & GI energy.
	if ((lumen_ubo.flags.x & 64u) != 0u) {
		float srao = texelFetch(short_range_ao_tex, px, 0).w;
		cur_gi *= mix(1.0, srao, 0.75);
	}
	cur_gi *= lumen_ubo.sky_params.z;

	// Temporal reprojection with disocclusion validation.
	vec3 out_gi = cur_gi;
	float history_len = 1.0;
	if ((lumen_ubo.flags.x & 128u) == 0u) {
		vec2 uv = (vec2(px) + 0.5) / vec2(screen_size);
		vec2 vel = texelFetch(deferred_velocity_tex, px, 0).rg;
		vec2 prev_uv = uv + vel;
		if (all(greaterThanEqual(prev_uv, vec2(0.0))) && all(lessThanEqual(prev_uv, vec2(1.0)))) {
			vec4 prev_nd = textureLod(prev_normal_depth_tex, prev_uv, 0.0);
			float depth_diff = abs(prev_nd.w - linear_depth);
			if (prev_nd.w > 0.0 && depth_diff < 0.06 * linear_depth + 0.03 && dot(prev_nd.xyz, world_n) > 0.85) {
				vec4 prev_gi = textureLod(prev_gi_tex, prev_uv, 0.0);
				// Responsive EMA: smooth in static frames, fast decay on sudden lighting/emitter changes.
				vec3 delta = abs(cur_gi - prev_gi.rgb);
				float rel_change = max(max(delta.r, delta.g), delta.b) / (max(max(prev_gi.r, prev_gi.g), prev_gi.b) + 0.05);
				float alpha = clamp(mix(0.10, 0.35, clamp(rel_change, 0.0, 1.0)), 0.08, 0.5);
				out_gi = mix(prev_gi.rgb, cur_gi, alpha);
				history_len = min(prev_gi.w + 1.0, 32.0);
			}
		}
	}

	imageStore(raw_gi_out, px, vec4(max(out_gi, vec3(0.0)), history_len));
}

#elif defined(MODE_INTEGRATE_IRRADIANCE_FIELD)

vec3 integrate_world_irradiance(vec3 world_pos, vec3 sample_n) {
	for (int c = 0; c < 2; c++) {
		vec4 orig_cell = c == 0 ? lumen_ubo.cascade0_origin_cell : lumen_ubo.cascade1_origin_cell;
		float cell = orig_cell.w;
		if (cell <= 0.0) {
			continue;
		}
		vec3 grid_min = round(orig_cell.xyz / cell) - vec3(8.0, 4.0, 8.0);
		vec3 local = world_pos / cell - grid_min - 0.5;
		if (all(greaterThanEqual(local, vec3(0.0))) && all(lessThan(local, vec3(15.0, 7.0, 15.0)))) {
			ivec3 base = clamp(ivec3(floor(local)), ivec3(0), ivec3(14, 6, 14));
			vec3 f = clamp(local - vec3(base), vec3(0.0), vec3(1.0));
			vec3 irr_accum = vec3(0.0);
			float pw_sum = 0.0;
			for (int dz = 0; dz <= 1; dz++) {
				for (int dy = 0; dy <= 1; dy++) {
					for (int dx = 0; dx <= 1; dx++) {
						ivec3 gp = base + ivec3(dx, dy, dz);
						float trilin = (dx == 0 ? (1.0 - f.x) : f.x) * (dy == 0 ? (1.0 - f.y) : f.y) * (dz == 0 ? (1.0 - f.z) : f.z);
						vec3 probe_world = (grid_min + vec3(gp) + 0.5) * cell;
						float vis_w = smoothstep(-0.2, 0.3, dot(normalize(probe_world - world_pos + vec3(1e-5)), sample_n));
						float pw = max(trilin * (0.2 + 0.8 * vis_w), 0.001);
						uint pidx = uint((gp.z * 8 + gp.y) * 16 + gp.x);
						ivec2 ptile = ivec2(int(pidx % 64u), int(pidx / 64u) + c * 32);
						vec3 p_irr = vec3(0.0);
						float cw_sum = 0.0;
						for (int oy = 0; oy < 8; oy += 2) {
							for (int ox = 0; ox < 8; ox += 2) {
								vec3 dir = lumen_oct_decode((vec2(ox, oy) + 1.0) / 8.0);
								float nd = max(dot(dir, sample_n), 0.0);
								if (nd > 0.0) {
									vec3 r = texelFetch(world_radiance_cache, ptile * 8 + ivec2(ox, oy), 0).rgb;
									p_irr += r * nd;
									cw_sum += nd;
								}
							}
						}
						if (cw_sum > 0.0) {
							irr_accum += (p_irr / cw_sum) * pw;
							pw_sum += pw;
						}
					}
				}
			}
			if (pw_sum > 0.0) {
				return irr_accum / pw_sum;
			}
		}
	}
	return vec3(0.0);
}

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

	// World-Space Irradiance Field Gather (bypassing Screen Probes).
	vec3 cur_gi = integrate_world_irradiance(world_pos + world_n * 0.15, world_n);
	if ((lumen_ubo.flags.x & 64u) != 0u) {
		float srao = texelFetch(short_range_ao_tex, px, 0).w;
		cur_gi *= mix(1.0, srao, 0.75);
	}
	cur_gi *= lumen_ubo.sky_params.z;

	vec3 out_gi = cur_gi;
	float history_len = 1.0;
	if ((lumen_ubo.flags.x & 128u) == 0u) {
		vec2 uv = (vec2(px) + 0.5) / vec2(screen_size);
		vec2 vel = texelFetch(deferred_velocity_tex, px, 0).rg;
		vec2 prev_uv = uv + vel;
		if (all(greaterThanEqual(prev_uv, vec2(0.0))) && all(lessThanEqual(prev_uv, vec2(1.0)))) {
			vec4 prev_nd = textureLod(prev_normal_depth_tex, prev_uv, 0.0);
			if (prev_nd.w > 0.0 && abs(prev_nd.w - linear_depth) < 0.06 * linear_depth + 0.03 && dot(prev_nd.xyz, world_n) > 0.85) {
				vec4 prev_gi = textureLod(prev_gi_tex, prev_uv, 0.0);
				out_gi = mix(prev_gi.rgb, cur_gi, 0.2);
				history_len = min(prev_gi.w + 1.0, 32.0);
			}
		}
	}
	imageStore(raw_gi_out, px, vec4(max(out_gi, vec3(0.0)), history_len));
}

#else // MODE_SPATIAL_AND_COMPOSITE

vec3 sample_backface_irradiance(vec3 world_pos, vec3 back_n) {
	vec4 orig_cell = lumen_ubo.cascade0_origin_cell;
	float cell = orig_cell.w;
	if (cell <= 0.0) {
		return vec3(0.0);
	}
	vec3 grid_min = round(orig_cell.xyz / cell) - vec3(8.0, 4.0, 8.0);
	vec3 local = (world_pos + back_n * 0.25) / cell - grid_min - 0.5;
	ivec3 base = clamp(ivec3(round(local)), ivec3(0), ivec3(15, 7, 15));
	uint pidx = uint((base.z * 8 + base.y) * 16 + base.x);
	ivec2 ptile = ivec2(int(pidx % 64u), int(pidx / 64u));
	vec3 accum = vec3(0.0);
	float wsum = 0.0;
	for (int oy = 0; oy < 8; oy += 2) {
		for (int ox = 0; ox < 8; ox += 2) {
			vec3 dir = lumen_oct_decode((vec2(ox, oy) + 1.0) / 8.0);
			float nd = max(dot(dir, back_n), 0.0);
			if (nd > 0.0) {
				accum += texelFetch(world_radiance_cache, ptile * 8 + ivec2(ox, oy), 0).rgb * nd;
				wsum += nd;
			}
		}
	}
	return wsum > 0.0 ? (accum / wsum) : vec3(0.0);
}

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 screen_size = ivec2(lumen_ubo.screen_probe_size.xy);
	if (any(greaterThanEqual(px, screen_size))) {
		return;
	}
	uint inst = texelFetch(deferred_instance_tex, px, 0).r;
	if (inst == 0u) {
		imageStore(diffuse_indirect_out, px, vec4(0.0));
		imageStore(foliage_backface_out, px, vec4(0.0));
		imageStore(normal_depth_out, px, vec4(0.0));
		imageStore(scene_color_copy_out, px, imageLoad(scene_color_io, px));
		return;
	}

	float center_depth;
	vec3 center_pos = reconstruct_world(px, center_depth);
	vec3 center_vn = texelFetch(deferred_normal_tex, px, 0).xyz;
	vec3 center_n = normalize((lumen_ubo.cam_transform * vec4(center_vn, 0.0)).xyz);
	vec4 center_raw = texelFetch(raw_gi_in, px, 0);

	// 3x3 edge-stopping spatial filter.
	const float kernel[3] = float[3](0.25, 0.5, 0.25);
	vec3 filtered = center_raw.rgb * 0.25;
	float w_sum = 0.25;

	for (int dy = -1; dy <= 1; dy++) {
		for (int dx = -1; dx <= 1; dx++) {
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
			vec3 nvn = texelFetch(deferred_normal_tex, np, 0).xyz;
			vec3 nn = normalize((lumen_ubo.cam_transform * vec4(nvn, 0.0)).xyz);
			float plane_dist = abs(dot(npos - center_pos, center_n));
			float w = kernel[dx + 1] * kernel[dy + 1] *
					exp(-plane_dist / (0.04 * center_depth + 0.02)) *
					pow(max(dot(center_n, nn), 0.0), 8.0);
			filtered += texelFetch(raw_gi_in, np, 0).rgb * w;
			w_sum += w;
		}
	}
	vec3 final_gi = max(filtered / max(w_sum, 0.0001), vec3(0.0));

	// Output pre-albedo diffuse indirect irradiance (alpha=1 for valid deferred pixel).
	imageStore(diffuse_indirect_out, px, vec4(final_gi, 1.0));
	imageStore(normal_depth_out, px, vec4(center_n, center_depth));

	// Evaluate special material diffuse indirect models (Two-Sided Foliage Backface & Subsurface Scattering).
	uint props_x = texelFetch(deferred_props_tex, px, 0).r;
	vec4 mat_props = texelFetch(deferred_material_tex, px, 0);
	vec4 alb_met = texelFetch(deferred_albedo_tex, px, 0);
	float mat_ao = mat_props.r;

	vec3 backface_gi = vec3(0.0);
	bool is_foliage = (props_x & (1u << 12u)) != 0u;
	bool is_sss = (props_x & (1u << 13u)) != 0u;
	if (is_foliage) {
		backface_gi = sample_backface_irradiance(center_pos, -center_n) * lumen_ubo.sky_params.z * mat_props.a;
	}
	imageStore(foliage_backface_out, px, vec4(backface_gi, is_foliage ? 1.0 : 0.0));

	vec3 diffuse_contrib = (final_gi + backface_gi) * alb_met.rgb * (1.0 - alb_met.a) * mat_ao;
	if (is_sss) {
		// Soft subsurface spherical wrap scatter for skin/translucent dielectric materials.
		vec3 wrap_gi = sample_backface_irradiance(center_pos, -center_n) * lumen_ubo.sky_params.z;
		vec3 sss_tint = vec3(1.0, 0.42, 0.24);
		diffuse_contrib += wrap_gi * alb_met.rgb * sss_tint * mat_props.a * 0.45 * mat_ao;
	}

	vec4 scene_col = imageLoad(scene_color_io, px);
	scene_col.rgb += diffuse_contrib;
	imageStore(scene_color_io, px, scene_col);
	imageStore(scene_color_copy_out, px, scene_col);
}

#endif
