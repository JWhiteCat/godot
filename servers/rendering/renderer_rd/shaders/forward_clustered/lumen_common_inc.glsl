// Shared data structures, math, and Surface Cache lookup helpers for Lumen passes.

const float LUMEN_PI = 3.14159265359;
const float LUMEN_TWO_PI = 6.28318530718;

// Matches CardLight in lumen_card_lighting.cpp (96 bytes).
struct LumenCardLight {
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

// Matches LumenRTInstanceGPU in lumen_scene_rt.h (96 bytes).
struct LumenRTInstance {
	vec3 bounds_center;
	int card_slot;
	vec3 bounds_extent;
	uint layers;
	vec3 albedo;
	float metallic;
	vec3 emission;
	float roughness;
	vec3 local_thin_axis;
	float ior;
	uint material_flags;
	uint instance_id_lo;
	uint instance_id_hi;
	uint padding;
};

const uint LUMEN_MAT_FLAG_OPAQUE = 1u << 0u;
const uint LUMEN_MAT_FLAG_TWO_SIDED_FOLIAGE = 1u << 1u;
const uint LUMEN_MAT_FLAG_CLEARCOAT = 1u << 2u;
const uint LUMEN_MAT_FLAG_ANISOTROPIC = 1u << 3u;
const uint LUMEN_MAT_FLAG_SSS = 1u << 4u;
const uint LUMEN_MAT_FLAG_GLASS = 1u << 5u;
const uint LUMEN_MAT_FLAG_WATER = 1u << 6u;
const uint LUMEN_MAT_FLAG_HAIR = 1u << 7u;
const uint LUMEN_MAT_FLAG_FAR_FIELD = 1u << 8u;

uint lumen_pcg_hash(uint v) {
	uint state = v * 747796405u + 2891336453u;
	uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
	return (word >> 22u) ^ word;
}

vec2 lumen_rand2(uvec3 seed) {
	uint h0 = lumen_pcg_hash(seed.x + lumen_pcg_hash(seed.y + lumen_pcg_hash(seed.z)));
	uint h1 = lumen_pcg_hash(h0 ^ 0x9E3779B9u);
	return vec2(float(h0 & 0xFFFFFFu), float(h1 & 0xFFFFFFu)) / float(0x1000000u);
}

void lumen_build_onb(vec3 n, out vec3 t, out vec3 b) {
	vec3 up = abs(n.y) < 0.999 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
	t = normalize(cross(up, n));
	b = cross(n, t);
}

vec3 lumen_cosine_hemisphere(vec2 u, vec3 n) {
	float phi = LUMEN_TWO_PI * u.x;
	float cos_theta = sqrt(max(1.0 - u.y, 0.0));
	float sin_theta = sqrt(max(u.y, 0.0));
	vec3 t, b;
	lumen_build_onb(n, t, b);
	return normalize(t * (cos(phi) * sin_theta) + b * (sin(phi) * sin_theta) + n * cos_theta);
}

// Concentric square-to-disk mapping -> cosine-weighted hemisphere (low distortion for 8x8 grid).
vec3 lumen_concentric_cosine_hemisphere(vec2 u, vec3 n) {
	vec2 s = u * 2.0 - 1.0;
	vec2 d;
	if (s.x == 0.0 && s.y == 0.0) {
		d = vec2(0.0);
	} else {
		float r, theta;
		if (abs(s.x) > abs(s.y)) {
			r = s.x;
			theta = (LUMEN_PI * 0.25) * (s.y / s.x);
		} else {
			r = s.y;
			theta = (LUMEN_PI * 0.5) - (LUMEN_PI * 0.25) * (s.x / s.y);
		}
		d = r * vec2(cos(theta), sin(theta));
	}
	float z = sqrt(max(0.0, 1.0 - dot(d, d)));
	vec3 t, b;
	lumen_build_onb(n, t, b);
	return normalize(t * d.x + b * d.y + n * z);
}

vec2 lumen_oct_encode(vec3 v) {
	vec3 n = v / (abs(v.x) + abs(v.y) + abs(v.z) + 1e-7);
	if (n.z < 0.0) {
		vec2 sgn = vec2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
		n.xy = (1.0 - abs(n.yx)) * sgn;
	}
	return n.xy * 0.5 + 0.5;
}

vec3 lumen_oct_decode(vec2 uv) {
	vec2 f = uv * 2.0 - 1.0;
	vec3 n = vec3(f.x, f.y, 1.0 - abs(f.x) - abs(f.y));
	float t = max(-n.z, 0.0);
	n.x += n.x >= 0.0 ? -t : t;
	n.y += n.y >= 0.0 ? -t : t;
	return normalize(n);
}

vec2 lumen_vec3_to_oct_with_border(vec3 e, vec2 border_size) {
	e /= abs(e.x) + abs(e.y) + abs(e.z) + 1e-7;
	vec2 o = e.z >= 0.0 ? e.xy : (1.0 - abs(e.yx)) * vec2(e.x >= 0.0 ? 1.0 : -1.0, e.y >= 0.0 ? 1.0 : -1.0);
	return (o * 0.5 + 0.5) * border_size.y + border_size.x;
}

float lumen_point_attenuation(float d, float radius, float decay) {
	float x = d / max(radius, 0.0001);
	float falloff = max(1.0 - x * x * x * x, 0.0);
	return falloff * falloff * pow(max(d, 0.01), -decay);
}

float lumen_diffuse_weight(LumenCardLight light, vec3 p, vec3 n, out vec3 out_dir, out float out_dist) {
	if (light.type == 0u) {
		out_dir = normalize(-light.direction);
		out_dist = 1000.0;
		return max(dot(n, out_dir), 0.0);
	}
	if (light.type == 3u) {
		vec3 relative = p - light.position;
		vec3 a = light.area_x.xyz;
		vec3 b = light.area_y.xyz;
		vec3 closest = light.position + a * clamp(dot(relative, a) / max(dot(a, a), 0.000001), -0.5, 0.5) +
				b * clamp(dot(relative, b) / max(dot(b, b), 0.000001), -0.5, 0.5);
		vec3 to_closest = closest - p;
		float distance_to_rect = max(length(to_closest), 0.01);
		out_dir = to_closest / distance_to_rect;
		out_dist = distance_to_rect;
		float falloff = lumen_point_attenuation(distance_to_rect, light.range, light.attenuation) * distance_to_rect * distance_to_rect;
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
	out_dir = outgoing;
	out_dist = d;
	float weight = max(dot(n, outgoing), 0.0) * lumen_point_attenuation(d, light.range, light.attenuation);
	if (light.type == 2u) {
		float cone = max(dot(-outgoing, light.direction), light.cosine);
		float rim = max(0.0001, (1.0 - cone) / max(0.0001, 1.0 - light.cosine));
		weight *= 1.0 - pow(rim, light.inverse_spot_attenuation);
	}
	return weight;
}

void lumen_card_basis(uint face, out vec3 x, out vec3 y, out vec3 z, out uint axis) {
	axis = face / 2u;
	z = vec3(0.0);
	z[axis] = (face & 1u) == 0u ? 1.0 : -1.0;
	vec3 up = axis == 1u ? vec3(0.0, 0.0, 1.0) : vec3(0.0, 1.0, 0.0);
	x = cross(up, z);
	y = cross(z, x);
}

// Lookup hit point radiance from the 6-face orthographic Surface Cache cards of card_slot.
bool lumen_sample_surface_cache(
		int card_slot,
		vec3 hit_pos,
		vec3 ray_dir,
		uint tile_size,
		uint columns,
		sampler2D radiance_atlas,
		sampler2D albedo_atlas,
		sampler2D normal_atlas,
		sampler2D depth_atlas,
		usampler2D owners_tex,
		sampler2D bounds_tex,
		out vec3 out_radiance,
		out vec3 out_albedo,
		out vec3 out_normal) {
	out_radiance = vec3(0.0);
	out_albedo = vec3(0.5);
	out_normal = -ray_dir;
	if (card_slot < 0) {
		return false;
	}
	int base_page = card_slot * 6;
	uvec4 owner0 = texelFetch(owners_tex, ivec2(0, base_page), 0);
	if (owner0.w == 0u) {
		return false;
	}
	vec3 center = texelFetch(bounds_tex, ivec2(0, base_page), 0).xyz;
	vec3 extent = texelFetch(bounds_tex, ivec2(1, base_page), 0).xyz;
	vec3 rel = hit_pos - center;

	float best_score = 1e20;
	bool found = false;

	for (uint face = 0u; face < 6u; face++) {
		vec3 x, y, z;
		uint axis;
		lumen_card_basis(face, x, y, z, axis);
		float facing = dot(z, -ray_dir);
		// Prefer faces oriented toward the incoming ray, with slight tolerance for grazing.
		if (facing < -0.15) {
			continue;
		}
		float half_x = max(dot(abs(x), extent), 0.001);
		float half_y = max(dot(abs(y), extent), 0.001);
		float half_z = extent[axis];
		float margin = max(0.01, half_z * 0.01);
		vec2 ndc = vec2(dot(rel, x) / half_x, dot(rel, y) / half_y);
		if (any(greaterThan(abs(ndc), vec2(1.08)))) {
			continue;
		}
		vec2 tile_uv = clamp(ndc * 0.5 + 0.5, 0.0, 0.9999);
		ivec2 local_px = clamp(ivec2(tile_uv * float(tile_size)), ivec2(0), ivec2(int(tile_size) - 1));
		int page = base_page + int(face);
		ivec2 tile_origin = ivec2((page % int(columns)) * int(tile_size), (page / int(columns)) * int(tile_size));
		ivec2 px = tile_origin + local_px;

		vec4 alb = texelFetch(albedo_atlas, px, 0);
		if (alb.a <= 0.0) {
			// Check 4 immediate neighbors to avoid grazing edge cracks.
			const ivec2 offs[4] = ivec2[4](ivec2(1, 0), ivec2(-1, 0), ivec2(0, 1), ivec2(0, -1));
			for (int k = 0; k < 4; k++) {
				ivec2 nlocal = clamp(local_px + offs[k], ivec2(0), ivec2(int(tile_size) - 1));
				ivec2 npx = tile_origin + nlocal;
				vec4 nalb = texelFetch(albedo_atlas, npx, 0);
				if (nalb.a > 0.0) {
					px = npx;
					alb = nalb;
					break;
				}
			}
		}
		if (alb.a <= 0.0) {
			continue;
		}
		float card_depth = texelFetch(depth_atlas, px, 0).r;
		float expected_depth = half_z + margin - dot(rel, z);
		float depth_err = abs(card_depth - expected_depth);
		vec3 card_n = normalize(mat3(x, y, z) * (texelFetch(normal_atlas, px, 0).xyz * 2.0 - 1.0));
		float n_facing = dot(card_n, -ray_dir);
		// Score combines depth agreement and facing alignment.
		float score = depth_err + max(0.0, 0.5 - n_facing) * max(half_z, 0.25) + max(0.0, 0.5 - facing) * 0.2;
		if (score < best_score) {
			best_score = score;
			out_radiance = texelFetch(radiance_atlas, px, 0).rgb;
			out_albedo = alb.rgb;
			out_normal = card_n;
			found = true;
		}
	}
	return found;
}

vec3 lumen_fresnel_schlick(vec3 f0, float cos_theta) {
	float x = clamp(1.0 - cos_theta, 0.0, 1.0);
	float x2 = x * x;
	return f0 + (1.0 - f0) * (x2 * x2 * x);
}

// Karis / Unreal Engine analytical Environment BRDF approximation for specular split-sum composite.
vec3 lumen_env_brdf_approx(vec3 f0, float roughness, float n_dot_v) {
	const vec4 c0 = vec4(-1.0, -0.0275, -0.572, 0.022);
	const vec4 c1 = vec4(1.0, 0.0425, 1.04, -0.04);
	vec4 r = roughness * c0 + c1;
	float a004 = min(r.x * r.x, exp2(-9.28 * clamp(n_dot_v, 0.0, 1.0))) * r.x + r.y;
	vec2 ab = vec2(-1.04, 1.04) * a004 + r.zw;
	return f0 * ab.x + ab.y;
}

// GGX microfacet half-vector importance sampling in world space.
vec3 lumen_sample_ggx_reflection(vec3 v, vec3 n, float roughness, vec2 u) {
	if (roughness < 0.035) {
		return normalize(reflect(-v, n));
	}
	float a = max(roughness * roughness, 0.001);
	float phi = LUMEN_TWO_PI * u.x;
	float cos_theta = sqrt((1.0 - u.y) / (1.0 + (a * a - 1.0) * u.y));
	float sin_theta = sqrt(max(1.0 - cos_theta * cos_theta, 0.0));
	vec3 t, b;
	lumen_build_onb(n, t, b);
	vec3 h = normalize(t * (cos(phi) * sin_theta) + b * (sin(phi) * sin_theta) + n * cos_theta);
	vec3 r = reflect(-v, h);
	if (dot(r, n) <= 0.0) {
		r = normalize(reflect(-v, n));
	}
	return normalize(r);
}

// Direct GGX specular BRDF evaluation for Hit Lighting.
vec3 lumen_ggx_direct_specular(vec3 n, vec3 v, vec3 l, vec3 f0, float roughness) {
	float n_dot_l = max(dot(n, l), 0.0);
	float n_dot_v = max(dot(n, v), 0.001);
	if (n_dot_l <= 0.0) {
		return vec3(0.0);
	}
	vec3 h = normalize(v + l);
	float n_dot_h = max(dot(n, h), 0.0);
	float v_dot_h = max(dot(v, h), 0.0);
	float a = max(roughness * roughness, 0.002);
	float a2 = a * a;
	float denom = n_dot_h * n_dot_h * (a2 - 1.0) + 1.0;
	float d = a2 / (LUMEN_PI * denom * denom + 1e-6);
	float k = (roughness + 1.0);
	k = (k * k) * 0.125;
	float gv = n_dot_v / (n_dot_v * (1.0 - k) + k);
	float gl = n_dot_l / (n_dot_l * (1.0 - k) + k);
	vec3 f = lumen_fresnel_schlick(f0, v_dot_h);
	return (d * gv * gl * f) / (4.0 * n_dot_v * n_dot_l + 1e-5) * n_dot_l;
}

// Extended Surface Cache lookup returning full material properties for Hit Lighting & multi-bounce reflections.
bool lumen_sample_surface_cache_full(
		int card_slot,
		vec3 hit_pos,
		vec3 ray_dir,
		uint tile_size,
		uint columns,
		sampler2D radiance_atlas,
		sampler2D radiosity_atlas,
		sampler2D albedo_atlas,
		sampler2D normal_atlas,
		sampler2D orm_atlas,
		sampler2D emission_atlas,
		sampler2D depth_atlas,
		usampler2D owners_tex,
		sampler2D bounds_tex,
		out vec3 out_radiance,
		out vec3 out_radiosity,
		out vec3 out_albedo,
		out vec3 out_normal,
		out vec3 out_orm,
		out vec3 out_emission) {
	out_radiance = vec3(0.0);
	out_radiosity = vec3(0.0);
	out_albedo = vec3(0.5);
	out_normal = -ray_dir;
	out_orm = vec3(1.0, 0.5, 0.0);
	out_emission = vec3(0.0);
	if (card_slot < 0) {
		return false;
	}
	int base_page = card_slot * 6;
	uvec4 owner0 = texelFetch(owners_tex, ivec2(0, base_page), 0);
	if (owner0.w == 0u) {
		return false;
	}
	vec3 center = texelFetch(bounds_tex, ivec2(0, base_page), 0).xyz;
	vec3 extent = texelFetch(bounds_tex, ivec2(1, base_page), 0).xyz;
	vec3 rel = hit_pos - center;

	float best_score = 1e20;
	bool found = false;

	for (uint face = 0u; face < 6u; face++) {
		vec3 x, y, z;
		uint axis;
		lumen_card_basis(face, x, y, z, axis);
		float facing = dot(z, -ray_dir);
		if (facing < -0.15) {
			continue;
		}
		float half_x = max(dot(abs(x), extent), 0.001);
		float half_y = max(dot(abs(y), extent), 0.001);
		float half_z = extent[axis];
		float margin = max(0.01, half_z * 0.01);
		vec2 ndc = vec2(dot(rel, x) / half_x, dot(rel, y) / half_y);
		if (any(greaterThan(abs(ndc), vec2(1.08)))) {
			continue;
		}
		vec2 tile_uv = clamp(ndc * 0.5 + 0.5, 0.0, 0.9999);
		ivec2 local_px = clamp(ivec2(tile_uv * float(tile_size)), ivec2(0), ivec2(int(tile_size) - 1));
		int page = base_page + int(face);
		ivec2 tile_origin = ivec2((page % int(columns)) * int(tile_size), (page / int(columns)) * int(tile_size));
		ivec2 px = tile_origin + local_px;

		vec4 alb = texelFetch(albedo_atlas, px, 0);
		if (alb.a <= 0.0) {
			const ivec2 offs[4] = ivec2[4](ivec2(1, 0), ivec2(-1, 0), ivec2(0, 1), ivec2(0, -1));
			for (int k = 0; k < 4; k++) {
				ivec2 nlocal = clamp(local_px + offs[k], ivec2(0), ivec2(int(tile_size) - 1));
				ivec2 npx = tile_origin + nlocal;
				vec4 nalb = texelFetch(albedo_atlas, npx, 0);
				if (nalb.a > 0.0) {
					px = npx;
					alb = nalb;
					break;
				}
			}
		}
		if (alb.a <= 0.0) {
			continue;
		}
		float card_depth = texelFetch(depth_atlas, px, 0).r;
		float expected_depth = half_z + margin - dot(rel, z);
		float depth_err = abs(card_depth - expected_depth);
		vec3 card_n = normalize(mat3(x, y, z) * (texelFetch(normal_atlas, px, 0).xyz * 2.0 - 1.0));
		float n_facing = dot(card_n, -ray_dir);
		float score = depth_err + max(0.0, 0.5 - n_facing) * max(half_z, 0.25) + max(0.0, 0.5 - facing) * 0.2;
		if (score < best_score) {
			best_score = score;
			out_radiance = texelFetch(radiance_atlas, px, 0).rgb;
			out_radiosity = texelFetch(radiosity_atlas, px, 0).rgb;
			out_albedo = alb.rgb;
			out_normal = card_n;
			out_orm = texelFetch(orm_atlas, px, 0).rgb;
			out_emission = texelFetch(emission_atlas, px, 0).rgb;
			found = true;
		}
	}
	return found;
}
