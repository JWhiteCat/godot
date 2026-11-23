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

layout(set = 0, binding = 0) uniform sampler2D albedo_atlas;
layout(set = 0, binding = 1) uniform sampler2D normal_atlas;
layout(set = 0, binding = 2) uniform sampler2D orm_atlas;
layout(set = 0, binding = 3) uniform sampler2D emission_atlas;
layout(set = 0, binding = 4) uniform sampler2D depth_atlas;
layout(set = 0, binding = 5) uniform usampler2D owners_tex;
layout(set = 0, binding = 6) uniform sampler2D bounds_tex;
layout(set = 0, binding = 7) uniform sampler2D prev_radiance_atlas;
layout(set = 0, binding = 8) uniform sampler2D prev_radiosity_atlas;
layout(set = 0, binding = 9) uniform usampler2D prev_revisions_tex;
layout(set = 0, binding = 10, rgba16f) uniform writeonly image2D direct_diffuse_out;
layout(set = 0, binding = 11, rgba16f) uniform writeonly image2D radiosity_out;
layout(set = 0, binding = 12, rgba16f) uniform writeonly image2D radiance_out;
layout(set = 0, binding = 13, r32ui) uniform writeonly uimage2D revisions_out;

layout(set = 0, binding = 14, std430) readonly buffer Lights {
	LumenCardLight data[];
} lights;

layout(set = 0, binding = 15, std430) readonly buffer Instances {
	LumenRTInstance data[];
} rt_instances;

#ifdef LUMEN_TRACE_HARDWARE
layout(set = 0, binding = 16) uniform accelerationStructureEXT tlas;
#endif

layout(set = 0, binding = 17) uniform sampler2DArray sky_octmap;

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

	vec2 uv = (vec2(px % int(params.tile_size)) + 0.5) * (2.0 / float(params.tile_size)) - 1.0;
	float half_z = extent_layers[axis];
	float depth = texelFetch(depth_atlas, px, 0).r;
	vec3 world = center_layers.xyz + x * uv.x * max(dot(abs(x), extent_layers.xyz), 0.001) +
			y * uv.y * max(dot(abs(y), extent_layers.xyz), 0.001) + z * (half_z + max(0.01, half_z * 0.01) - depth);
	vec3 normal = normalize(mat3(x, y, z) * (texelFetch(normal_atlas, px, 0).xyz * 2.0 - 1.0));
	float metallic = texelFetch(orm_atlas, px, 0).b;
	vec3 emission = texelFetch(emission_atlas, px, 0).rgb;

	// Shadowed direct diffuse lighting on Surface Cache cards.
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

	// Multi-bounce radiosity on Surface Cache cards.
	vec3 radiosity = vec3(0.0);
	if ((params.flags & 1u) != 0u) {
		vec3 accum = vec3(0.0);
		const uint RAY_COUNT = 2u;
		for (uint r = 0u; r < RAY_COUNT; r++) {
			vec2 rnd = lumen_rand2(uvec3(uint(px.x), uint(px.y), params.frame_index * RAY_COUNT + r + 17u));
			vec3 dir = lumen_cosine_hemisphere(rnd, normal);
			accum += trace_radiance(ray_origin, dir);
		}
		vec3 cur_rad = accum / float(RAY_COUNT);
		uint prev_rev = texelFetch(prev_revisions_tex, px, 0).r;
		vec3 prev_rad = texelFetch(prev_radiosity_atlas, px, 0).rgb;
		float alpha = (prev_rev == owner.w && prev_rev != 0u) ? 0.12 : 1.0;
		radiosity = mix(prev_rad, cur_rad, alpha);
	}

	vec3 total_radiance = direct_diffuse + emission + radiosity * albedo.rgb * (1.0 - metallic);
	imageStore(direct_diffuse_out, px, vec4(direct_diffuse, albedo.a));
	imageStore(radiosity_out, px, vec4(radiosity, albedo.a));
	imageStore(radiance_out, px, vec4(total_radiance, albedo.a));
	imageStore(revisions_out, px, uvec4(owner.w));
}
