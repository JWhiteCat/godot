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

#if defined(MODE_PROBE_TRACE)
layout(set = 0, binding = 0) uniform sampler2D albedo_atlas;
layout(set = 0, binding = 1) uniform sampler2D normal_atlas;
layout(set = 0, binding = 4) uniform sampler2D depth_atlas;
layout(set = 0, binding = 5) uniform usampler2D owners_tex;
layout(set = 0, binding = 6) uniform sampler2D bounds_tex;
layout(set = 0, binding = 7) uniform sampler2D prev_radiance_atlas;
layout(set = 0, binding = 8) uniform sampler2D prev_probe_radiosity;
layout(set = 0, binding = 9) uniform usampler2D prev_probe_revisions;
layout(set = 0, binding = 10, rgba16f) uniform writeonly image2D probe_radiosity_out;
layout(set = 0, binding = 11, rgba16f) uniform writeonly image2D probe_normal_depth_out;
layout(set = 0, binding = 12, r32ui) uniform writeonly uimage2D probe_revisions_out;

layout(set = 0, binding = 15, std430) readonly buffer Instances {
	LumenRTInstance data[];
} rt_instances;

#ifdef LUMEN_TRACE_HARDWARE
layout(set = 0, binding = 16) uniform accelerationStructureEXT tlas;
#endif

layout(set = 0, binding = 17) uniform sampler2DArray sky_octmap;

#elif defined(MODE_PROBE_FILTER)
layout(set = 0, binding = 0) uniform sampler2D probe_radiosity_in;
layout(set = 0, binding = 1) uniform sampler2D probe_normal_depth_in;
layout(set = 0, binding = 2) uniform sampler2D bounds_tex;
layout(set = 0, binding = 3, rgba16f) uniform writeonly image2D probe_filtered_out;

#else // MODE_CARD_COMBINE
layout(set = 0, binding = 0) uniform sampler2D albedo_atlas;
layout(set = 0, binding = 1) uniform sampler2D normal_atlas;
layout(set = 0, binding = 2) uniform sampler2D orm_atlas;
layout(set = 0, binding = 3) uniform sampler2D emission_atlas;
layout(set = 0, binding = 4) uniform sampler2D depth_atlas;
layout(set = 0, binding = 5) uniform usampler2D owners_tex;
layout(set = 0, binding = 6) uniform sampler2D bounds_tex;
layout(set = 0, binding = 7) uniform sampler2D probe_filtered_in;
layout(set = 0, binding = 8) uniform sampler2D probe_normal_depth_in;
layout(set = 0, binding = 10, rgba16f) uniform writeonly image2D direct_diffuse_out;
layout(set = 0, binding = 11, rgba16f) uniform writeonly image2D radiosity_out;
layout(set = 0, binding = 12, rgba16f) uniform writeonly image2D radiance_out;
layout(set = 0, binding = 13, r32ui) uniform writeonly uimage2D revisions_out;

layout(set = 0, binding = 14, std430) readonly buffer Lights {
	LumenCardLight data[];
} lights;

#ifdef LUMEN_TRACE_HARDWARE
layout(set = 0, binding = 16) uniform accelerationStructureEXT tlas;
#endif
#endif

layout(push_constant, std430) uniform Params {
	uint light_count;
	uint tile_size;
	uint columns;
	uint frame_index;

	uint flags; // bit 0: radiosity_enabled, bit 1: sky_enabled, bit 2: use_sky_octmap, bit 3: has_tlas
	float sky_energy;
	float radiance_border_size;
	float ibl_exposure;

	vec4 sky_color; // linear sky/ambient color fallback
} params;

#if defined(MODE_PROBE_TRACE)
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

vec3 trace_radiance(vec3 origin, vec3 dir) {
#ifdef LUMEN_TRACE_HARDWARE
	if ((params.flags & 8u) == 0u) {
		return eval_sky(dir);
	}
	rayQueryEXT rq;
	rayQueryInitializeEXT(rq, tlas, gl_RayFlagsOpaqueEXT, 0x01u, origin, 0.02, dir, 200.0);
	while (rayQueryProceedEXT(rq)) {
	}
	if (rayQueryGetIntersectionTypeEXT(rq, true) == gl_RayQueryCommittedIntersectionTriangleEXT) {
		float t = rayQueryGetIntersectionTEXT(rq, true);
		uint inst_idx = rayQueryGetIntersectionInstanceCustomIndexEXT(rq, true);
		LumenRTInstance inst = rt_instances.data[inst_idx];
		vec3 hit_pos = origin + dir * t;
		vec3 rad, alb, nrm;
		if (lumen_sample_surface_cache(inst.card_slot, hit_pos, dir, params.tile_size, params.columns,
				prev_radiance_atlas, albedo_atlas, normal_atlas, depth_atlas, owners_tex, bounds_tex, rad, alb, nrm)) {
			return rad;
		}
		return inst.emission;
	}
	return eval_sky(dir);
#else
	float ht;
	uint inst_idx;
	vec3 hit_n;
	bool used_g;
	if (lumen_trace_software_ray(origin, dir, 0.04, 128.0, true, ht, inst_idx, hit_n, used_g)) {
		LumenRTInstance inst = rt_instances.data[inst_idx];
		vec3 hit_pos = origin + dir * ht;
		vec3 rad, alb, nrm;
		if (lumen_sample_surface_cache(inst.card_slot, hit_pos, dir, params.tile_size, params.columns,
				prev_radiance_atlas, albedo_atlas, normal_atlas, depth_atlas, owners_tex, bounds_tex, rad, alb, nrm)) {
			return rad;
		}
		return inst.emission;
	}
	return eval_sky(dir);
#endif
}

void main() {
	ivec2 p_px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 probe_size = imageSize(probe_radiosity_out);
	if (any(greaterThanEqual(p_px, probe_size))) {
		return;
	}

	const int PROBE_STEP = 4;
	ivec2 block_origin = p_px * PROBE_STEP;
	ivec2 tile = block_origin / int(params.tile_size);
	int page = tile.y * int(params.columns) + tile.x;
	uvec4 owner = texelFetch(owners_tex, ivec2(0, page), 0);
	if (owner.w == 0u || (params.flags & 1u) == 0u) {
		imageStore(probe_radiosity_out, p_px, vec4(0.0));
		imageStore(probe_normal_depth_out, p_px, vec4(0.0, 1.0, 0.0, 0.0));
		imageStore(probe_revisions_out, p_px, uvec4(0u));
		return;
	}

	// Pick a valid representative texel within the 4x4 probe footprint (prefer block center).
	ivec2 sample_px = ivec2(-1);
	const ivec2 center_order[4] = ivec2[4](ivec2(2, 2), ivec2(1, 1), ivec2(2, 1), ivec2(1, 2));
	for (int i = 0; i < 4; i++) {
		ivec2 cand = block_origin + center_order[i];
		if (texelFetch(albedo_atlas, cand, 0).a > 0.0) {
			sample_px = cand;
			break;
		}
	}
	if (sample_px.x < 0) {
		for (int dy = 0; dy < PROBE_STEP && sample_px.x < 0; dy++) {
			for (int dx = 0; dx < PROBE_STEP; dx++) {
				ivec2 cand = block_origin + ivec2(dx, dy);
				if (texelFetch(albedo_atlas, cand, 0).a > 0.0) {
					sample_px = cand;
					break;
				}
			}
		}
	}
	if (sample_px.x < 0) {
		imageStore(probe_radiosity_out, p_px, vec4(0.0));
		imageStore(probe_normal_depth_out, p_px, vec4(0.0, 1.0, 0.0, 0.0));
		imageStore(probe_revisions_out, p_px, uvec4(0u));
		return;
	}

	vec4 center_layers = texelFetch(bounds_tex, ivec2(0, page), 0);
	vec4 extent_layers = texelFetch(bounds_tex, ivec2(1, page), 0);
	vec3 x, y, z;
	uint axis;
	lumen_card_basis(owner.z, x, y, z, axis);

	vec2 uv = (vec2(sample_px % int(params.tile_size)) + 0.5) * (2.0 / float(params.tile_size)) - 1.0;
	float half_z = extent_layers[axis];
	float depth = texelFetch(depth_atlas, sample_px, 0).r;
	vec3 world = center_layers.xyz + x * uv.x * max(dot(abs(x), extent_layers.xyz), 0.001) +
			y * uv.y * max(dot(abs(y), extent_layers.xyz), 0.001) + z * (half_z + max(0.01, half_z * 0.01) - depth);
	vec3 normal = normalize(mat3(x, y, z) * (texelFetch(normal_atlas, sample_px, 0).xyz * 2.0 - 1.0));
	vec3 ray_origin = world + normal * 0.03;

	// UE-style stratified 4x2 cosine-weighted hemisphere tracing per 4x4 radiosity probe (8 stratified rays).
	vec3 accum = vec3(0.0);
	for (uint sy = 0u; sy < 2u; sy++) {
		for (uint sx = 0u; sx < 4u; sx++) {
			uint r = sy * 4u + sx;
			vec2 jitter = lumen_rand2(uvec3(uint(p_px.x), uint(p_px.y), params.frame_index * 8u + r + 17u));
			vec2 u = (vec2(float(sx), float(sy)) + jitter) / vec2(4.0, 2.0);
			vec3 dir = lumen_concentric_cosine_hemisphere(u, normal);
			accum += trace_radiance(ray_origin, dir);
		}
	}
	vec3 cur_rad = accum * 0.125;

	uint prev_rev = texelFetch(prev_probe_revisions, p_px, 0).r;
	vec4 prev_rad = texelFetch(prev_probe_radiosity, p_px, 0);
	float alpha = (prev_rev == owner.w && prev_rev != 0u && prev_rad.a > 0.5) ? 0.10 : 1.0;
	vec3 radiosity = mix(prev_rad.rgb, cur_rad, alpha);

	imageStore(probe_radiosity_out, p_px, vec4(radiosity, 1.0));
	imageStore(probe_normal_depth_out, p_px, vec4(normal, depth));
	imageStore(probe_revisions_out, p_px, uvec4(owner.w));
}

#elif defined(MODE_PROBE_FILTER)
// UE-style Radiosity Spatial Filter: 5x5 edge-aware bilateral filter clamped within each card tile's 8x8 probe grid.
void main() {
	ivec2 p_px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 probe_size = imageSize(probe_filtered_out);
	if (any(greaterThanEqual(p_px, probe_size))) {
		return;
	}

	vec4 c_rad = texelFetch(probe_radiosity_in, p_px, 0);
	if (c_rad.a < 0.5) {
		imageStore(probe_filtered_out, p_px, vec4(0.0));
		return;
	}

	int probes_per_tile = max(1, int(params.tile_size) / 4);
	ivec2 tile = p_px / probes_per_tile;
	ivec2 tile_min = tile * probes_per_tile;
	ivec2 tile_max = tile_min + ivec2(probes_per_tile - 1);
	int page = tile.y * int(params.columns) + tile.x;
	vec4 extent_layers = texelFetch(bounds_tex, ivec2(1, page), 0);
	float depth_scale = max(0.25, max(extent_layers.x, max(extent_layers.y, extent_layers.z)) * 0.2);

	vec4 c_nd = texelFetch(probe_normal_depth_in, p_px, 0);
	vec3 c_n = c_nd.xyz;
	float c_d = c_nd.w;

	vec3 sum = vec3(0.0);
	float w_sum = 0.0;
	for (int dy = -2; dy <= 2; dy++) {
		for (int dx = -2; dx <= 2; dx++) {
			ivec2 q = p_px + ivec2(dx, dy);
			if (any(lessThan(q, tile_min)) || any(greaterThan(q, tile_max))) {
				continue;
			}
			vec4 n_rad = texelFetch(probe_radiosity_in, q, 0);
			if (n_rad.a < 0.5) {
				continue;
			}
			vec4 n_nd = texelFetch(probe_normal_depth_in, q, 0);
			float w_spatial = exp(-float(dx * dx + dy * dy) / 4.5);
			float w_normal = pow(max(dot(c_n, n_nd.xyz), 0.0), 6.0);
			float w_depth = exp(-abs(c_d - n_nd.w) / depth_scale);
			float w = w_spatial * w_normal * w_depth;
			sum += n_rad.rgb * w;
			w_sum += w;
		}
	}

	vec3 filtered = (w_sum > 1e-5) ? (sum / w_sum) : c_rad.rgb;
	imageStore(probe_filtered_out, p_px, vec4(filtered, 1.0));
}

#else // MODE_CARD_COMBINE
bool trace_shadow(vec3 origin, vec3 dir, float max_dist) {
#ifdef LUMEN_TRACE_HARDWARE
	if ((params.flags & 8u) == 0u) {
		return false;
	}
	rayQueryEXT rq;
	rayQueryInitializeEXT(rq, tlas, gl_RayFlagsTerminateOnFirstHitEXT | gl_RayFlagsOpaqueEXT, 0x01u, origin, 0.02, dir, max(max_dist - 0.04, 0.02));
	while (rayQueryProceedEXT(rq)) {
	}
	return rayQueryGetIntersectionTypeEXT(rq, true) != gl_RayQueryCommittedIntersectionNoneEXT;
#else
	return lumen_trace_software_shadow(origin, dir, max_dist);
#endif
}

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 atlas_size = textureSize(albedo_atlas, 0);
	if (any(greaterThanEqual(px, atlas_size))) {
		return;
	}
	ivec2 tile = px / int(params.tile_size);
	int page = tile.y * int(params.columns) + tile.x;
	uvec4 owner = texelFetch(owners_tex, ivec2(0, page), 0);
	vec4 albedo = texelFetch(albedo_atlas, px, 0);
	if (owner.w == 0u || albedo.a <= 0.0) {
		imageStore(direct_diffuse_out, px, vec4(0.0));
		imageStore(radiosity_out, px, vec4(0.0));
		imageStore(radiance_out, px, vec4(0.0));
		imageStore(revisions_out, px, uvec4(0u));
		return;
	}

	vec4 center_layers = texelFetch(bounds_tex, ivec2(0, page), 0);
	vec4 extent_layers = texelFetch(bounds_tex, ivec2(1, page), 0);
	uint layers = uint(center_layers.w) | (uint(extent_layers.w) << 16u);
	vec3 x, y, z;
	uint axis;
	lumen_card_basis(owner.z, x, y, z, axis);

	ivec2 local_px = px % int(params.tile_size);
	vec2 uv = (vec2(local_px) + 0.5) * (2.0 / float(params.tile_size)) - 1.0;
	float half_z = extent_layers[axis];
	float depth = texelFetch(depth_atlas, px, 0).r;
	vec3 world = center_layers.xyz + x * uv.x * max(dot(abs(x), extent_layers.xyz), 0.001) +
			y * uv.y * max(dot(abs(y), extent_layers.xyz), 0.001) + z * (half_z + max(0.01, half_z * 0.01) - depth);
	vec3 normal = normalize(mat3(x, y, z) * (texelFetch(normal_atlas, px, 0).xyz * 2.0 - 1.0));
	float metallic = texelFetch(orm_atlas, px, 0).b;
	vec3 emission = texelFetch(emission_atlas, px, 0).rgb;

	// Exact per-texel shadowed direct diffuse lighting on Surface Cache cards.
	vec3 irradiance = vec3(0.0);
	vec3 ray_origin = world + normal * 0.03;
	for (uint i = 0u; i < params.light_count; i++) {
		LumenCardLight light = lights.data[i];
		if ((light.layers & layers) == 0u) {
			continue;
		}
		vec3 ldir;
		float ldist;
		float w = lumen_diffuse_weight(light, world, normal, ldir, ldist);
		if (w <= 0.0) {
			continue;
		}
		if (!trace_shadow(ray_origin, ldir, ldist)) {
			irradiance += light.color * w;
		}
	}
	vec3 direct_diffuse = max(irradiance, vec3(0.0)) * albedo.rgb * (1.0 - metallic) / LUMEN_PI;

	// Bilinear bilateral upsampling from filtered 4x4 Radiosity Probes (UE ConvertRadiosityToIndirectLighting).
	vec3 radiosity = vec3(0.0);
	if ((params.flags & 1u) != 0u) {
		int probes_per_tile = max(1, int(params.tile_size) / 4);
		ivec2 tile_p_min = tile * probes_per_tile;
		vec2 p_coord = (vec2(local_px) + 0.5) * 0.25 - 0.5;
		ivec2 p0 = clamp(ivec2(floor(p_coord)), ivec2(0), ivec2(probes_per_tile - 1));
		ivec2 p1 = min(p0 + ivec2(1), ivec2(probes_per_tile - 1));
		vec2 f = clamp(p_coord - floor(p_coord), vec2(0.0), vec2(1.0));

		float depth_scale = max(0.25, max(half_z, 0.25) * 0.25);
		ivec2 coords[4] = ivec2[4](
				tile_p_min + ivec2(p0.x, p0.y),
				tile_p_min + ivec2(p1.x, p0.y),
				tile_p_min + ivec2(p0.x, p1.y),
				tile_p_min + ivec2(p1.x, p1.y));
		float bweights[4] = float[4](
				(1.0 - f.x) * (1.0 - f.y),
				f.x * (1.0 - f.y),
				(1.0 - f.x) * f.y,
				f.x * f.y);

		vec3 r_sum = vec3(0.0);
		float w_sum = 0.0;
		for (int k = 0; k < 4; k++) {
			vec4 pr = texelFetch(probe_filtered_in, coords[k], 0);
			if (pr.a < 0.5) {
				continue;
			}
			vec4 pnd = texelFetch(probe_normal_depth_in, coords[k], 0);
			float wn = pow(max(dot(normal, pnd.xyz), 0.0), 4.0) + 0.05;
			float wd = exp(-abs(depth - pnd.w) / depth_scale);
			float w = bweights[k] * wn * wd;
			r_sum += pr.rgb * w;
			w_sum += w;
		}
		if (w_sum > 1e-5) {
			radiosity = r_sum / w_sum;
		} else {
			ivec2 nearest_p = tile_p_min + clamp(local_px / 4, ivec2(0), ivec2(probes_per_tile - 1));
			radiosity = texelFetch(probe_filtered_in, nearest_p, 0).rgb;
		}
	}

	vec3 total_radiance = direct_diffuse + emission + radiosity * albedo.rgb * (1.0 - metallic);
	imageStore(direct_diffuse_out, px, vec4(direct_diffuse, albedo.a));
	imageStore(radiosity_out, px, vec4(radiosity, albedo.a));
	imageStore(radiance_out, px, vec4(total_radiance, albedo.a));
	imageStore(revisions_out, px, uvec4(owner.w));
}
#endif
