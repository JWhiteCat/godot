#[compute]

#version 450

#VERSION_DEFINES

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(set = 0, binding = 0) uniform sampler2D albedo_atlas;
layout(set = 0, binding = 1) uniform sampler2D normal_atlas;
layout(set = 0, binding = 2) uniform sampler2D orm_atlas;
layout(set = 0, binding = 3) uniform sampler2D depth_atlas;
layout(set = 0, binding = 4) uniform usampler2D owners;
layout(set = 0, binding = 5) uniform sampler2D bounds;
layout(set = 0, binding = 6, rgba16f) uniform writeonly image2D direct_diffuse;
layout(set = 0, binding = 7, rgba8) uniform writeonly image2D albedo_valid;

struct CardLight {
	vec3 position;
	uint type;
	vec3 direction;
	float range;
	vec3 color;
	float attenuation;
	float cosine;
	float inverse_spot_attenuation;
	uint layers;
	float padding;
	vec4 area_x;
	vec4 area_y;
};

layout(set = 0, binding = 8, std430) readonly buffer Lights {
	CardLight data[];
} lights;

layout(push_constant, std430) uniform Params {
	uint count;
	uint tile_size;
	uint columns;
	uint padding;
} params;

float point_attenuation(float d, float radius, float decay) {
	float x = d / max(radius, 0.0001);
	float falloff = max(1.0 - x * x * x * x, 0.0);
	return falloff * falloff * pow(max(d, 0.01), -decay);
}

float diffuse_weight(CardLight light, vec3 p, vec3 n) {
	if (light.type == 0u) {
		return max(dot(n, -light.direction), 0.0);
	}
	if (light.type == 3u) {
		// Four equal-area samples of a one-sided rectangular emitter.
		vec3 relative = p - light.position;
		vec3 a = light.area_x.xyz;
		vec3 b = light.area_y.xyz;
		vec3 closest = light.position + a * clamp(dot(relative, a) / max(dot(a, a), 0.000001), -0.5, 0.5) +
				b * clamp(dot(relative, b) / max(dot(b, b), 0.000001), -0.5, 0.5);
		float distance_to_rect = max(length(p - closest), 0.01);
		// The solid-angle integral already contains inverse-square attenuation.
		float falloff = point_attenuation(distance_to_rect, light.range, light.attenuation) * distance_to_rect * distance_to_rect;
		float result = 0.0;
		for (int i = 0; i < 4; i++) {
			vec3 to_light = light.position + light.area_x.xyz * ((i & 1) != 0 ? 0.25 : -0.25) +
					light.area_y.xyz * ((i & 2) != 0 ? 0.25 : -0.25) - p;
			float d = max(length(to_light), 0.01);
			vec3 outgoing = to_light / d;
			result += max(dot(n, outgoing), 0.0) * max(dot(light.direction, -outgoing), 0.0) / (d * d);
		}
		return result * light.area_x.w * 0.25 * falloff;
	}
	vec3 to_light = light.position - p;
	float d = max(length(to_light), 0.01);
	vec3 outgoing = to_light / d;
	float weight = max(dot(n, outgoing), 0.0) * point_attenuation(d, light.range, light.attenuation);
	if (light.type == 2u) {
		float cone = max(dot(-outgoing, light.direction), light.cosine);
		float rim = max(0.0001, (1.0 - cone) / max(0.0001, 1.0 - light.cosine));
		weight *= 1.0 - pow(rim, light.inverse_spot_attenuation);
	}
	return weight;
}

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 tile = px / int(params.tile_size);
	int page = tile.y * int(params.columns) + tile.x;
	uvec4 owner = texelFetch(owners, ivec2(0, page), 0);
	vec4 albedo = texelFetch(albedo_atlas, px, 0);
	if (owner.w == 0u || albedo.a <= 0.0) {
		imageStore(direct_diffuse, px, vec4(0.0));
		imageStore(albedo_valid, px, vec4(0.0));
		return;
	}

	vec4 center_layers = texelFetch(bounds, ivec2(0, page), 0);
	vec4 extent_layers = texelFetch(bounds, ivec2(1, page), 0);
	uint layers = uint(center_layers.w) | (uint(extent_layers.w) << 16);
	vec3 z = vec3(0.0);
	uint axis = owner.z / 2u;
	z[axis] = (owner.z & 1u) == 0u ? 1.0 : -1.0;
	vec3 up = axis == 1u ? vec3(0.0, 0.0, 1.0) : vec3(0.0, 1.0, 0.0);
	vec3 x = cross(up, z);
	vec3 y = cross(z, x);
	vec2 uv = (vec2(px % int(params.tile_size)) + 0.5) * (2.0 / float(params.tile_size)) - 1.0;
	float half_z = extent_layers[axis];
	float depth = texelFetch(depth_atlas, px, 0).r;
	vec3 world = center_layers.xyz + x * uv.x * max(dot(abs(x), extent_layers.xyz), 0.001) +
			y * uv.y * max(dot(abs(y), extent_layers.xyz), 0.001) + z * (half_z + max(0.01, half_z * 0.01) - depth);
	vec3 normal = normalize(mat3(x, y, z) * (texelFetch(normal_atlas, px, 0).xyz * 2.0 - 1.0));
	float metallic = texelFetch(orm_atlas, px, 0).b;
	vec3 irradiance = vec3(0.0);
	for (uint i = 0u; i < params.count; i++) {
		CardLight light = lights.data[i];
		if ((light.layers & layers) != 0u) {
			irradiance += light.color * diffuse_weight(light, world, normal);
		}
	}
	imageStore(direct_diffuse, px, vec4(max(irradiance, vec3(0.0)) * albedo.rgb * (1.0 - metallic) / 3.14159265, albedo.a));
	imageStore(albedo_valid, px, albedo);
}
