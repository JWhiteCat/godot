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
		vec2 fcoord = tile_uv * float(tile_size) - 0.5;
		ivec2 p0 = clamp(ivec2(floor(fcoord)), ivec2(0), ivec2(int(tile_size) - 1));
		ivec2 p1 = min(p0 + ivec2(1), ivec2(int(tile_size) - 1));
		vec2 f = clamp(fcoord - floor(fcoord), vec2(0.0), vec2(1.0));
		int page = base_page + int(face);
		ivec2 tile_origin = ivec2((page % int(columns)) * int(tile_size), (page / int(columns)) * int(tile_size));
		float expected_depth = half_z + margin - dot(rel, z);
		float depth_sigma = max(0.18, half_z * 0.18);

		ivec2 taps[4] = ivec2[4](
				tile_origin + ivec2(p0.x, p0.y),
				tile_origin + ivec2(p1.x, p0.y),
				tile_origin + ivec2(p0.x, p1.y),
				tile_origin + ivec2(p1.x, p1.y));
		float bw[4] = float[4](
				(1.0 - f.x) * (1.0 - f.y),
				f.x * (1.0 - f.y),
				(1.0 - f.x) * f.y,
				f.x * f.y);

		vec3 rad_sum = vec3(0.0);
		vec3 alb_sum = vec3(0.0);
		vec3 nrm_sum = vec3(0.0);
		float d_err_sum = 0.0;
		float w_sum = 0.0;
		for (int k = 0; k < 4; k++) {
			vec4 tap_alb = texelFetch(albedo_atlas, taps[k], 0);
			if (tap_alb.a <= 0.0) {
				continue;
			}
			float tap_d = texelFetch(depth_atlas, taps[k], 0).r;
			float tap_err = abs(tap_d - expected_depth);
			float w = bw[k] * exp(-tap_err / depth_sigma) + 1e-4 * bw[k];
			rad_sum += texelFetch(radiance_atlas, taps[k], 0).rgb * w;
			alb_sum += tap_alb.rgb * w;
			nrm_sum += normalize(mat3(x, y, z) * (texelFetch(normal_atlas, taps[k], 0).xyz * 2.0 - 1.0)) * w;
			d_err_sum += tap_err * w;
			w_sum += w;
		}

		if (w_sum <= 1e-6) {
			// Fallback immediate neighbors to avoid grazing edge cracks.
			ivec2 local_px = clamp(ivec2(tile_uv * float(tile_size)), ivec2(0), ivec2(int(tile_size) - 1));
			const ivec2 offs[4] = ivec2[4](ivec2(1, 0), ivec2(-1, 0), ivec2(0, 1), ivec2(0, -1));
			for (int k = 0; k < 4; k++) {
				ivec2 npx = tile_origin + clamp(local_px + offs[k], ivec2(0), ivec2(int(tile_size) - 1));
				vec4 nalb = texelFetch(albedo_atlas, npx, 0);
				if (nalb.a > 0.0) {
					float nd = texelFetch(depth_atlas, npx, 0).r;
					rad_sum = texelFetch(radiance_atlas, npx, 0).rgb;
					alb_sum = nalb.rgb;
					nrm_sum = normalize(mat3(x, y, z) * (texelFetch(normal_atlas, npx, 0).xyz * 2.0 - 1.0));
					d_err_sum = abs(nd - expected_depth);
					w_sum = 1.0;
					break;
				}
			}
		}
		if (w_sum <= 1e-6) {
			continue;
		}
		float depth_err = d_err_sum / w_sum;
		vec3 card_n = normalize(nrm_sum);
		float n_facing = dot(card_n, -ray_dir);
		// Score combines depth agreement and facing alignment.
		float score = depth_err + max(0.0, 0.5 - n_facing) * max(half_z, 0.25) + max(0.0, 0.5 - facing) * 0.2;
		if (score < best_score) {
			best_score = score;
			out_radiance = rad_sum / w_sum;
			out_albedo = alb_sum / w_sum;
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
		vec2 fcoord = tile_uv * float(tile_size) - 0.5;
		ivec2 p0 = clamp(ivec2(floor(fcoord)), ivec2(0), ivec2(int(tile_size) - 1));
		ivec2 p1 = min(p0 + ivec2(1), ivec2(int(tile_size) - 1));
		vec2 f = clamp(fcoord - floor(fcoord), vec2(0.0), vec2(1.0));
		int page = base_page + int(face);
		ivec2 tile_origin = ivec2((page % int(columns)) * int(tile_size), (page / int(columns)) * int(tile_size));
		float expected_depth = half_z + margin - dot(rel, z);
		float depth_sigma = max(0.18, half_z * 0.18);

		ivec2 taps[4] = ivec2[4](
				tile_origin + ivec2(p0.x, p0.y),
				tile_origin + ivec2(p1.x, p0.y),
				tile_origin + ivec2(p0.x, p1.y),
				tile_origin + ivec2(p1.x, p1.y));
		float bw[4] = float[4](
				(1.0 - f.x) * (1.0 - f.y),
				f.x * (1.0 - f.y),
				(1.0 - f.x) * f.y,
				f.x * f.y);

		vec3 rad_sum = vec3(0.0);
		vec3 rds_sum = vec3(0.0);
		vec3 alb_sum = vec3(0.0);
		vec3 nrm_sum = vec3(0.0);
		vec3 orm_sum = vec3(0.0);
		vec3 em_sum = vec3(0.0);
		float d_err_sum = 0.0;
		float w_sum = 0.0;
		for (int k = 0; k < 4; k++) {
			vec4 tap_alb = texelFetch(albedo_atlas, taps[k], 0);
			if (tap_alb.a <= 0.0) {
				continue;
			}
			float tap_d = texelFetch(depth_atlas, taps[k], 0).r;
			float tap_err = abs(tap_d - expected_depth);
			float w = bw[k] * exp(-tap_err / depth_sigma) + 1e-4 * bw[k];
			rad_sum += texelFetch(radiance_atlas, taps[k], 0).rgb * w;
			rds_sum += texelFetch(radiosity_atlas, taps[k], 0).rgb * w;
			alb_sum += tap_alb.rgb * w;
			nrm_sum += normalize(mat3(x, y, z) * (texelFetch(normal_atlas, taps[k], 0).xyz * 2.0 - 1.0)) * w;
			orm_sum += texelFetch(orm_atlas, taps[k], 0).rgb * w;
			em_sum += texelFetch(emission_atlas, taps[k], 0).rgb * w;
			d_err_sum += tap_err * w;
			w_sum += w;
		}

		if (w_sum <= 1e-6) {
			ivec2 local_px = clamp(ivec2(tile_uv * float(tile_size)), ivec2(0), ivec2(int(tile_size) - 1));
			const ivec2 offs[4] = ivec2[4](ivec2(1, 0), ivec2(-1, 0), ivec2(0, 1), ivec2(0, -1));
			for (int k = 0; k < 4; k++) {
				ivec2 npx = tile_origin + clamp(local_px + offs[k], ivec2(0), ivec2(int(tile_size) - 1));
				vec4 nalb = texelFetch(albedo_atlas, npx, 0);
				if (nalb.a > 0.0) {
					float nd = texelFetch(depth_atlas, npx, 0).r;
					rad_sum = texelFetch(radiance_atlas, npx, 0).rgb;
					rds_sum = texelFetch(radiosity_atlas, npx, 0).rgb;
					alb_sum = nalb.rgb;
					nrm_sum = normalize(mat3(x, y, z) * (texelFetch(normal_atlas, npx, 0).xyz * 2.0 - 1.0));
					orm_sum = texelFetch(orm_atlas, npx, 0).rgb;
					em_sum = texelFetch(emission_atlas, npx, 0).rgb;
					d_err_sum = abs(nd - expected_depth);
					w_sum = 1.0;
					break;
				}
			}
		}
		if (w_sum <= 1e-6) {
			continue;
		}
		float depth_err = d_err_sum / w_sum;
		vec3 card_n = normalize(nrm_sum);
		float n_facing = dot(card_n, -ray_dir);
		float score = depth_err + max(0.0, 0.5 - n_facing) * max(half_z, 0.25) + max(0.0, 0.5 - facing) * 0.2;
		if (score < best_score) {
			best_score = score;
			out_radiance = rad_sum / w_sum;
			out_radiosity = rds_sum / w_sum;
			out_albedo = alb_sum / w_sum;
			out_normal = card_n;
			out_orm = orm_sum / w_sum;
			out_emission = em_sum / w_sum;
			found = true;
		}
	}
	return found;
}

// Anisotropic GGX microfacet reflection sampling using explicit world-space tangent/bitangent.
vec3 lumen_sample_anisotropic_ggx(vec3 v, vec3 n, vec3 t, vec3 b, float roughness, float aniso, vec2 u) {
	float a = max(roughness * roughness, 0.002);
	float ax = max(a * (1.0 + aniso), 0.002);
	float ay = max(a * (1.0 - aniso), 0.002);
	float phi = atan(ay * sin(LUMEN_TWO_PI * u.x), ax * cos(LUMEN_TWO_PI * u.x));
	float cos_p = cos(phi);
	float sin_p = sin(phi);
	float r_term = sqrt(u.y / max(1.0 - u.y, 1e-4));
	vec3 h_local = normalize(vec3(ax * cos_p * r_term, ay * sin_p * r_term, 1.0));
	vec3 h = normalize(t * h_local.x + b * h_local.y + n * h_local.z);
	vec3 l = reflect(-v, h);
	if (dot(l, n) <= 0.01) {
		l = normalize(reflect(-v, n));
	}
	return l;
}

// Hair/Groom strand voxel transmittance march (matches UE HairStrands voxel occlusion).
float lumen_sample_hair_transmittance(vec3 origin, vec3 dir, float t_max, sampler3D hair_voxels, vec4 hair_min_en, vec4 hair_inv_sz) {
	if (hair_min_en.w < 0.5) {
		return 1.0;
	}
	vec3 bmin = hair_min_en.xyz;
	vec3 bmax = bmin + 1.0 / max(hair_inv_sz.xyz, vec3(1e-5));
	vec3 inv_d = 1.0 / mix(dir, vec3(1e-6), lessThan(abs(dir), vec3(1e-6)));
	vec3 t0v = (bmin - origin) * inv_d;
	vec3 t1v = (bmax - origin) * inv_d;
	vec3 tmn = min(t0v, t1v);
	vec3 tmx = max(t0v, t1v);
	float t0 = max(0.02, max(tmn.x, max(tmn.y, tmn.z)));
	float t1 = min(t_max, min(tmx.x, min(tmx.y, tmx.z)));
	if (t1 <= t0) {
		return 1.0;
	}
	float dt = (t1 - t0) / 8.0;
	float optical_depth = 0.0;
	for (int s = 0; s < 8; s++) {
		vec3 p = origin + dir * (t0 + (float(s) + 0.5) * dt);
		vec3 uvw = clamp((p - bmin) * hair_inv_sz.xyz, vec3(0.0), vec3(1.0));
		float dens = textureLod(hair_voxels, uvw, 0.0).r;
		optical_depth += dens * dt * hair_inv_sz.w;
	}
	return exp(-optical_depth);
}

// Heightfield ray march (128x128 world-space terrain R32F height texture).
bool lumen_trace_heightfield(
		vec3 origin,
		vec3 dir,
		float t_min,
		float t_max,
		sampler2D hf_tex,
		vec4 hf_origin_inv_size,
		vec4 hf_y_meta,
		out float out_t,
		out vec3 out_normal) {
	out_t = t_max;
	out_normal = vec3(0.0, 1.0, 0.0);
	if (hf_y_meta.w < 0.5) {
		return false;
	}
	vec2 bmin_xz = hf_origin_inv_size.xy;
	vec2 size_xz = 1.0 / max(hf_origin_inv_size.zw, vec2(1e-6));
	vec3 bmin = vec3(bmin_xz.x, hf_y_meta.x - 0.5, bmin_xz.y);
	vec3 bmax = vec3(bmin_xz.x + size_xz.x, hf_y_meta.y + 0.5, bmin_xz.y + size_xz.y);

	vec3 inv_d = 1.0 / mix(dir, vec3(1e-6), lessThan(abs(dir), vec3(1e-6)));
	vec3 t0v = (bmin - origin) * inv_d;
	vec3 t1v = (bmax - origin) * inv_d;
	vec3 tmn = min(t0v, t1v);
	vec3 tmx = max(t0v, t1v);
	float t0 = max(t_min, max(tmn.x, max(tmn.y, tmn.z)));
	float t1 = min(t_max, min(tmx.x, min(tmx.y, tmx.z)));
	if (t1 <= t0) {
		return false;
	}
	const int STEPS = 32;
	float dt = (t1 - t0) / float(STEPS);
	float prev_t = t0;
	float prev_diff = 1.0;
	for (int s = 0; s <= STEPS; s++) {
		float t = t0 + float(s) * dt;
		vec3 p = origin + dir * t;
		vec2 uv = clamp((p.xz - bmin_xz) * hf_origin_inv_size.zw, vec2(0.004), vec2(0.996));
		float h = textureLod(hf_tex, uv, 0.0).r;
		float diff = p.y - h;
		if (h > -1e5 && diff <= 0.0) {
			// Refine crossing with linear interpolation.
			float frac = (s > 0 && prev_diff > 0.0) ? clamp(prev_diff / max(prev_diff - diff, 1e-5), 0.0, 1.0) : 0.0;
			out_t = mix(prev_t, t, frac);
			vec3 hp = origin + dir * out_t;
			vec2 huv = clamp((hp.xz - bmin_xz) * hf_origin_inv_size.zw, vec2(0.01), vec2(0.99));
			vec2 eps_uv = vec2(1.0 / 128.0);
			float hx0 = textureLod(hf_tex, huv - vec2(eps_uv.x, 0.0), 0.0).r;
			float hx1 = textureLod(hf_tex, huv + vec2(eps_uv.x, 0.0), 0.0).r;
			float hz0 = textureLod(hf_tex, huv - vec2(0.0, eps_uv.y), 0.0).r;
			float hz1 = textureLod(hf_tex, huv + vec2(0.0, eps_uv.y), 0.0).r;
			float dx = (hx1 > -1e5 && hx0 > -1e5) ? (hx1 - hx0) / (2.0 * size_xz.x / 128.0) : 0.0;
			float dz = (hz1 > -1e5 && hz0 > -1e5) ? (hz1 - hz0) / (2.0 * size_xz.y / 128.0) : 0.0;
			out_normal = normalize(vec3(-dx, 1.0, -dz));
			return true;
		}
		prev_t = t;
		prev_diff = diff;
	}
	return false;
}
