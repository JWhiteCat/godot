shader_type spatial;
// Arknights: Endfield HGRP_CharacterNPR_Eye (Parallax Iris Refraction + Spherical-Cap Cornea)
// Writes Stencil = 52 (0x34 = 0x20 | 0x10 | 0x04) in Pre-Z/GBuffer so opaque hair (bit4 skip)
// yields cleanly to eyes & brows, while semi-transparent bangs draw on top with Depth=Greater!
render_mode endfield_character, cull_back, depth_draw_opaque, diffuse_lambert, specular_schlick_ggx, ambient_light_disabled;
stencil_mode write, prepass, opaque, compare_always, 52;

#include "endfield_character_common.gdshaderinc"

group_uniforms Eye_Textures;
uniform bool is_brow = false;
uniform vec4 base_color : source_color = vec4(1.0);
uniform vec4 eye_tint_color : source_color = vec4(1.0);
uniform sampler2D base_map : source_color, filter_linear_mipmap, repeat_disable;
uniform bool use_diff_ramp = false;
uniform sampler2D diff_ramp_map : filter_linear, repeat_disable;
uniform bool use_shadow_lut = false;
uniform sampler2D shadow_lut_tex : source_color, filter_linear, repeat_disable;
uniform bool use_matcap = false;
uniform sampler2D matcap_tex : source_color, filter_linear_mipmap, repeat_disable;
uniform vec4 matcap_color : source_color = vec4(1.0);
uniform float matcap_normal_scale : hint_range(0.0, 2.0) = 1.0;

group_uniforms Iris_Parallax_And_Highlight;
uniform float parallax_scale : hint_range(0.0, 0.4) = 0.15;
uniform vec2 iris_uv_center = vec2(0.5, 0.5);
uniform vec4 eye_highlight_color : source_color = vec4(2.0, 1.95, 1.9, 1.0);
uniform float eye_highlight_strength : hint_range(0.0, 2.0) = 0.85;
uniform float gi_intensity : hint_range(0.0, 2.0) = 0.8;

varying vec3 v_shadow_albedo;

void fragment() {
	// 1. Tangent-Space Iris Parallax Refraction with radial circular mask
	// smoothstep(0.20, 0.15, distSq) keeps sclera completely distortion-free!
	vec3 T = normalize(TANGENT);
	vec3 B = normalize(BINORMAL);
	vec3 N = normalize(NORMAL);
	vec3 V = normalize(VIEW);
	vec3 v_ts = vec3(dot(V, T), dot(V, B), max(dot(V, N), 0.15));

	vec2 parallax_uv = UV;
	if (!is_brow) {
		vec2 duv = UV - iris_uv_center;
		float dist_sq = dot(duv, duv);
		float iris_mask = smoothstep(0.20, 0.15, dist_sq);
		parallax_uv = UV - (v_ts.xy / v_ts.z) * vec2(parallax_scale, parallax_scale * 0.25) * iris_mask;
	}

	vec4 eye_tex = texture(base_map, clamp(parallax_uv, vec2(0.001), vec2(0.999))) * base_color * eye_tint_color;
	vec3 col = eye_tex.rgb;

	v_shadow_albedo = ef_eval_shadow_color(col, use_shadow_lut, shadow_lut_tex, 0.65, 1.15);

	ALBEDO = col;
	METALLIC = 0.0;

	if (is_brow) {
		// Matte eyebrows & eyelashes: zero cornea glare or white specular stripes!
		ROUGHNESS = 0.85;
		SPECULAR = 0.05;
		EMISSION = col * ENDFIELD_CHAR_GI * gi_intensity * 0.38;
	} else {
		vec2 duv = UV - iris_uv_center;
		// 2. Analytical Spherical-Cap Cornea Normal for soft Matcap & IBL reflections
		vec2 cornea_xy = clamp(duv * 2.2 * matcap_normal_scale, vec2(-0.9), vec2(0.9));
		float cornea_z = sqrt(max(1.0 - dot(cornea_xy, cornea_xy), 0.05));
		vec3 cornea_n_view = normalize(T * cornea_xy.x + B * cornea_xy.y + N * cornea_z);

		vec3 matcap_add = vec3(0.0);
		if (use_matcap) {
			vec2 muv = clamp(vec2(cornea_n_view.x * 0.5 + 0.5, 0.5 - cornea_n_view.y * 0.5), vec2(0.002), vec2(0.998));
			matcap_add = texture(matcap_tex, muv).rgb * matcap_color.rgb * eye_highlight_strength * 0.65;
		}

		// Multi-scatter IBL glint across glossy cornea
		float c_ndotv = clamp(dot(cornea_n_view, V), 0.0, 1.0);
		vec3 cornea_ibl = ef_multiscatter_ibl(vec3(0.05), 0.12, c_ndotv, ENDFIELD_CHAR_GI * 1.1) * 0.35;

		ROUGHNESS = 0.08;
		SPECULAR = 1.0;

		// Camera fill light guarantees bright lively glowing eyes without washing out royal violet iris
		vec3 cam_fill_dir = normalize(vec3(0.0, 0.25, 1.0));
		float fill_l = clamp(dot(cornea_n_view, cam_fill_dir) * 0.5 + 0.5, 0.0, 1.0);
		EMISSION = col * (ENDFIELD_CHAR_GI * gi_intensity * 0.12 + vec3(0.03 * fill_l)) + matcap_add * 0.16 + cornea_ibl * 0.14;
	}
}

void light() {
	vec3 N = normalize(NORMAL);
	vec3 L = normalize(LIGHT);
	vec3 V = normalize(VIEW);

	// Horizontal-projected main light eliminates "dead fish eye" shadows under overhead sun
	vec3 L_horiz = normalize(vec3(L.x, L.y * 0.25, L.z) + vec3(0.0, 0.0, 1e-4));
	float ndotl = dot(N, L_horiz) * 0.5 + 0.5;
	float sh = LIGHT_IS_DIRECTIONAL ? mix(0.65, 1.0, min(ATTENUATION, ENDFIELD_SS_SHADOW.r)) : ATTENUATION;
	vec3 diff_col = ef_eval_diffuse_ramp(ALBEDO, v_shadow_albedo, ndotl * sh, use_diff_ramp, diff_ramp_map);
	DIFFUSE_LIGHT += diff_col * (LIGHT_COLOR * 0.31831) * (LIGHT_IS_DIRECTIONAL ? 0.44 : ATTENUATION * 0.58);

	if (!is_brow) {
		// Crisp cornea specular highlight (eyes only, never on brows!)
		vec3 H = normalize(L_horiz + V);
		float spec = pow(max(dot(N, H), 0.0), 110.0) * 0.28 * sh;
		SPECULAR_LIGHT += eye_highlight_color.rgb * spec * (LIGHT_COLOR * 0.31831);
	}
}
