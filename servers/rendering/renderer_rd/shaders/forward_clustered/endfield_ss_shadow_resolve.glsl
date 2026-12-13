#[compute]

#version 460

#VERSION_DEFINES

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#define MAX_CHAR_SLOTS 4

layout(set = 0, binding = 0, std140) uniform EndFieldShadowUBO {
	mat4 inv_projection;
	mat4 cam_transform;
	mat4 char_shadow_vp[MAX_CHAR_SLOTS];
	vec4 char_light_dir_bias[MAX_CHAR_SLOTS]; // xyz = world light dir (toward surface), w = bias
	mat4 scene_dir_shadow_vp;
	vec4 scene_dir_shadow_rect; // xy = atlas uv offset, zw = atlas uv scale
	uvec4 screen_size_flags; // xy = screen_size, z = active_char_mask, w = flags (bit0=has_scene_dir, bit1=has_lumen_gi, bit2=has_studio_matcap, bit3=has_sky_octmap)
	vec4 pcss_gi_params; // x = pcss_radius, y = gi_mode, z = gi_sat_clamp, w = sky_energy
	vec4 sky_color_border; // rgb = sky color, a = radiance_border_size
} ubo;

layout(set = 0, binding = 1) uniform sampler2D deferred_depth_tex;
layout(set = 0, binding = 2) uniform sampler2D deferred_normal_tex;
layout(set = 0, binding = 3) uniform usampler2D deferred_props_tex;
layout(set = 0, binding = 4) uniform sampler2DArray char_shadow_array;
layout(set = 0, binding = 5) uniform sampler2D scene_dir_shadow_atlas;
layout(set = 0, binding = 6) uniform sampler2D lumen_gi_tex;
layout(set = 0, binding = 7) uniform sampler2D sky_octmap_tex;
layout(set = 0, binding = 8) uniform sampler2D studio_matcap_tex;
layout(set = 0, binding = 9, rg16f) uniform writeonly image2D ss_shadow_out;
layout(set = 0, binding = 10, rgba16f) uniform writeonly image2D char_gi_out;

// 16-tap Poisson disk for 64-tap Gather4 PCSS (16 * 4 = 64 depth comparisons).
const vec2 POISSON_16[16] = vec2[16](
	vec2(-0.94201624, -0.39906216),
	vec2( 0.94558609, -0.76890725),
	vec2(-0.09418410, -0.92938870),
	vec2( 0.34495938,  0.29387760),
	vec2(-0.91588581,  0.45771432),
	vec2(-0.81544232, -0.87912464),
	vec2(-0.38277543,  0.27676845),
	vec2( 0.97484398,  0.75648379),
	vec2( 0.44323325, -0.97511554),
	vec2( 0.53742981, -0.47373420),
	vec2(-0.26496911, -0.41893023),
	vec2( 0.79197514,  0.19090188),
	vec2(-0.24188840,  0.99706507),
	vec2(-0.81409955,  0.91437590),
	vec2( 0.19984126,  0.78641367),
	vec2( 0.14383161, -0.14100790)
);

vec3 reconstruct_view_pos(vec2 uv, float depth) {
	vec4 clip = vec4(uv * 2.0 - 1.0, depth, 1.0);
	vec4 view = ubo.inv_projection * clip;
	return view.xyz / max(abs(view.w), 1e-6) * sign(view.w);
}

vec2 oct_encode_dir(vec3 n) {
	n /= (abs(n.x) + abs(n.y) + abs(n.z) + 1e-6);
	vec2 r = n.z >= 0.0 ? n.xy : (1.0 - abs(n.yx)) * vec2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
	return r * 0.5 + 0.5;
}

vec3 rgb_to_hsv(vec3 c) {
	vec4 K = vec4(0.0, -1.0 / 3.0, 2.0 / 3.0, -1.0);
	vec4 p = mix(vec4(c.bg, K.wz), vec4(c.gb, K.xy), step(c.b, c.g));
	vec4 q = mix(vec4(p.xyw, c.r), vec4(c.r, p.yzx), step(p.x, c.r));
	float d = q.x - min(q.w, q.y);
	float e = 1e-6;
	return vec3(abs(q.z + (q.w - q.y) / (6.0 * d + e)), d / (q.x + e), q.x);
}

vec3 hsv_to_rgb(vec3 c) {
	vec4 K = vec4(1.0, 2.0 / 3.0, 1.0 / 3.0, 3.0);
	vec3 p = abs(fract(c.xxx + K.xyz) * 6.0 - K.www);
	return c.z * mix(K.xxx, clamp(p - K.xxx, 0.0, 1.0), c.y);
}

// EndField 64-tap Rotated Poisson Gather4 Per-Character PCSS Self-Shadow +
// Nonlinear Cubic Contact-Hardening Curve.
float eval_char_shadow_64tap(vec3 world_pos, vec3 world_n, int char_idx, ivec2 px) {
	if ((ubo.screen_size_flags.z & (1u << uint(char_idx))) == 0u) {
		return 1.0;
	}
	vec3 l_dir = normalize(ubo.char_light_dir_bias[char_idx].xyz);
	float bias = ubo.char_light_dir_bias[char_idx].w;
	// Normal-slope offset to eliminate shadow acne on grazing anime surfaces.
	float n_dot_l = clamp(dot(world_n, -l_dir), 0.0, 1.0);
	vec3 biased_pos = world_pos + world_n * (bias * (1.2 + 1.8 * (1.0 - n_dot_l)));

	vec4 sc = ubo.char_shadow_vp[char_idx] * vec4(biased_pos, 1.0);
	vec3 ndc = sc.xyz / max(abs(sc.w), 1e-6);
	vec2 uv = ndc.xy * 0.5 + 0.5;
	float receiver_z = ndc.z; // Godot shadow pass uses reversed-Z [1 = near, 0 = far]

	if (any(lessThan(uv, vec2(0.002))) || any(greaterThan(uv, vec2(0.998))) || receiver_z <= 0.0 || receiver_z >= 1.0) {
		return 1.0;
	}

	// 4x4 pixel interleaved rotation angle (16 distinct angles).
	uint rot_idx = uint((px.x & 3) + ((px.y & 3) << 2));
	float angle = float(rot_idx) * (6.28318530718 / 16.0) + 0.39269908;
	float ca = cos(angle);
	float sa = sin(angle);
	mat2 rot = mat2(ca, -sa, sa, ca);

	float radius = max(ubo.pcss_gi_params.x, 0.0005);
	float occluded_count = 0.0;
	float depth_delta_sum = 0.0;

	for (int i = 0; i < 16; i++) {
		vec2 sample_uv = clamp(uv + (rot * POISSON_16[i]) * radius, vec2(0.001), vec2(0.999));
		vec4 depths = textureGather(char_shadow_array, vec3(sample_uv, float(char_idx)), 0);
		// Reversed-Z: larger stored depth means closer to the light (occluder!).
		vec4 diff = depths - vec4(receiver_z);
		vec4 occ = step(vec4(bias), diff);
		occluded_count += dot(occ, vec4(1.0));
		depth_delta_sum += dot(max(diff, vec4(0.0)) * occ, vec4(1.0));
	}

	float blocker_ratio = occluded_count * (1.0 / 64.0);
	if (blocker_ratio <= 1e-4) {
		return 1.0;
	}
	float avg_delta = (depth_delta_sum / max(occluded_count, 1.0));
	// Normalize depth delta into [0..1] contact softness range.
	float d = clamp(1.0 - avg_delta * 18.0, 0.0, 1.0);
	// EndField nonlinear cubic contact-hardening curve:
	// Crisp at contact (small avg_delta), smooth penumbra at distance, zero acne.
	float lit_ratio = 1.0 - blocker_ratio;
	float centered = lit_ratio * 2.0 - 1.0;
	float curve_w = mix(d * d * d, d, blocker_ratio);
	float hardened = 0.5 + 0.5 * sign(centered) * mix(abs(centered), 1.0 - pow(1.0 - abs(centered), 1.0 + 2.0 * curve_w), 0.75);
	return clamp(hardened, 0.0, 1.0);
}

// 5x5 Tent Filter on Scene Directional CSM Atlas (R channel of SSShadow).
float eval_scene_shadow_5x5(vec3 world_pos, vec3 world_n) {
	if ((ubo.screen_size_flags.w & 1u) == 0u) {
		return 1.0;
	}
	vec4 sc = ubo.scene_dir_shadow_vp * vec4(world_pos + world_n * 0.02, 1.0);
	vec3 ndc = sc.xyz / max(abs(sc.w), 1e-6);
	vec2 uv = ndc.xy * 0.5 + 0.5;
	float receiver_z = ndc.z;
	if (any(lessThan(uv, vec2(0.0))) || any(greaterThan(uv, vec2(1.0))) || receiver_z <= 0.0 || receiver_z >= 1.0) {
		return 1.0;
	}

	vec2 atlas_uv = ubo.scene_dir_shadow_rect.xy + uv * ubo.scene_dir_shadow_rect.zw;
	vec2 texel = 1.0 / vec2(textureSize(scene_dir_shadow_atlas, 0));
	float sum = 0.0;
	float wsum = 0.0;
	for (int y = -2; y <= 2; y++) {
		float wy = 3.0 - abs(float(y));
		for (int x = -2; x <= 2; x++) {
			float wx = 3.0 - abs(float(x));
			float w = wx * wy;
			float sd = textureLod(scene_dir_shadow_atlas, atlas_uv + vec2(float(x), float(y)) * texel, 0.0).r;
			// Reversed-Z: lit if receiver_z >= sd - bias.
			sum += ((receiver_z + 0.0015 >= sd) ? 1.0 : 0.0) * w;
			wsum += w;
		}
	}
	return sum / max(wsum, 1.0);
}

// EndField Character GI: Studio Matcap GI OR HSV-Clamped Scene Lumen/Sky GI.
vec3 eval_char_gi(vec2 uv, vec3 view_n, vec3 world_n) {
	int gi_mode = int(ubo.pcss_gi_params.y + 0.5);
	float sat_clamp = ubo.pcss_gi_params.z;

	if (gi_mode == 1) {
		// Studio Showcase Mode: view-space Matcap GI (char_diffuse_env_matcap).
		if ((ubo.screen_size_flags.w & 4u) != 0u) {
			vec2 muv = clamp(vec2(view_n.x * 0.5 + 0.5, 0.5 - view_n.y * 0.5), vec2(0.002), vec2(0.998));
			return textureLod(studio_matcap_tex, muv, 0.0).rgb;
		}
		// Clean procedural studio hemisphere fallback when no matcap texture is bound.
		float up = view_n.y * 0.5 + 0.5;
		return mix(vec3(0.42, 0.44, 0.48), vec3(0.82, 0.84, 0.88), up);
	}

	// Open-World Mode: Bridge Scene Lumen GI (diffuse_indirect) + Sky Irradiance.
	vec3 gi = vec3(0.0);
	if ((ubo.screen_size_flags.w & 2u) != 0u) {
		gi = textureLod(lumen_gi_tex, uv, 0.0).rgb;
	}
	if ((ubo.screen_size_flags.w & 8u) != 0u) {
		vec2 oct_uv = oct_encode_dir(normalize(world_n));
		float b = ubo.sky_color_border.a;
		oct_uv = oct_uv * (1.0 - 2.0 * b) + b;
		vec3 sky_irr = textureLod(sky_octmap_tex, oct_uv, 4.0).rgb * ubo.pcss_gi_params.w;
		gi = (dot(gi, vec3(1.0)) > 1e-4) ? mix(sky_irr * 0.65, gi, 0.75) : sky_irr;
	} else if (dot(gi, vec3(1.0)) <= 1e-4) {
		float up = world_n.y * 0.5 + 0.5;
		gi = ubo.sky_color_border.rgb * mix(0.45, 1.0, up) * max(ubo.pcss_gi_params.w, 0.35);
	}

	// Anti-muddy skin protection: HSV saturation clamp + 2 / (2 - S) luminance compensation!
	vec3 hsv = rgb_to_hsv(max(gi, vec3(0.0)));
	float s_orig = hsv.y;
	hsv.y = min(hsv.y, sat_clamp);
	float luma_comp = clamp(2.0 / max(2.0 - (s_orig - hsv.y), 1.0), 1.0, 1.6);
	return hsv_to_rgb(hsv) * luma_comp;
}

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 sz = ivec2(ubo.screen_size_flags.xy);
	if (any(greaterThanEqual(px, sz))) {
		return;
	}

	float depth = texelFetch(deferred_depth_tex, px, 0).r;
	if (depth <= 1e-6) {
		imageStore(ss_shadow_out, px, vec4(1.0, 1.0, 0.0, 1.0));
		imageStore(char_gi_out, px, vec4(0.5, 0.5, 0.5, 1.0));
		return;
	}

	vec2 uv = (vec2(px) + 0.5) / vec2(sz);
	vec3 view_pos = reconstruct_view_pos(uv, depth);
	vec3 world_pos = (ubo.cam_transform * vec4(view_pos, 1.0)).xyz;
	vec3 view_n = normalize(texelFetch(deferred_normal_tex, px, 0).xyz);
	vec3 world_n = normalize(mat3(ubo.cam_transform) * view_n);
	uvec2 props = texelFetch(deferred_props_tex, px, 0).rg;

	float scene_shadow = eval_scene_shadow_5x5(world_pos, world_n);
	float char_shadow = 1.0;

	// Decode one-hot character slot from visual layer bits 12..15 (Layers 13..16).
	uint ef_slot_mask = (props.y >> 12u) & 0xFu;
	if (ef_slot_mask != 0u) {
		int char_idx = findLSB(ef_slot_mask);
		char_shadow = eval_char_shadow_64tap(world_pos, world_n, char_idx, px);
	}

	vec3 char_gi = eval_char_gi(uv, view_n, world_n);

	imageStore(ss_shadow_out, px, vec4(scene_shadow, char_shadow, 0.0, 1.0));
	imageStore(char_gi_out, px, vec4(char_gi, 1.0));
}
