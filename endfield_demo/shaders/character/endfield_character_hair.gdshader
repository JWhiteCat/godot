shader_type spatial;
// Arknights: Endfield HGRP_CharacterNPR_Hair (Opaque Pass + 4-Step Draw-Over-Hair)
// Uses Split Normal (RG = smooth diffuse normal, BA = high-freq specular strand normal),
// Dual-Lobe Kajiya-Kay Anisotropic Angel Ring + 2D SpecRamp + Hair Specular Line,
// Screen-Space Depth-Offset Rim (ENDFIELD_DEPTH_RIM), and Hardware Stencil bit4 (0x10) skip!
//
// Stencil protocol (Step 2 Opaque Hair):
//   ref=36 (0x24), read_mask=16 (0x10), write_mask=239 (0xef), compare_greater_or_equal
//   On Brow/Eye pixels (Stencil=52 -> 52 & 0x10 = 16): (36 & 0x10 = 0) >= 16 FAILS,
//   so opaque hair automatically yields to brows/eyes! Step 4 semi-transparent bangs then
//   redraws bangs with depth_test_greater + blend_mix for seamless zero-artifact transparency!
render_mode endfield_character, endfield_hair, cull_back, depth_draw_opaque, diffuse_lambert, specular_schlick_ggx;
stencil_mode read, write, prepass, opaque, compare_greater_or_equal, 36, read_mask 16, write_mask 239;

#include "endfield_character_common.gdshaderinc"

group_uniforms Albedo_And_Shadow;
uniform vec4 base_color : source_color = vec4(1.0);
uniform sampler2D base_map : source_color, filter_linear_mipmap, repeat_enable;
uniform vec4 hair_base_tint : source_color = vec4(1.0);
uniform vec4 hair_add_tint : source_color = vec4(0.0, 0.0, 0.0, 1.0);
uniform bool use_shadow_lut = false;
uniform sampler2D shadow_lut_tex : source_color, filter_linear, repeat_disable;
uniform float shadow_color_brightness : hint_range(0.0, 1.5) = 0.5;
uniform float shadow_color_saturation : hint_range(0.0, 2.5) = 1.25;
uniform bool use_diff_ramp = false;
uniform sampler2D diff_ramp_map : source_color, filter_linear, repeat_disable;

group_uniforms Split_Normal_And_PBR;
uniform bool use_split_normal = false;
uniform sampler2D split_normal_map : filter_linear_mipmap, repeat_enable;
uniform float diff_bump_scale : hint_range(0.0, 2.0) = 0.6;
uniform float spec_bump_scale : hint_range(0.0, 2.0) = 1.0;
uniform bool use_metallic_gloss_map = false;
uniform sampler2D metallic_gloss_map : filter_linear_mipmap, repeat_enable;
uniform float smoothness : hint_range(0.0, 1.0) = 0.55;
uniform float specular_scale : hint_range(0.0, 2.0) = 1.0;

group_uniforms Kajiya_Kay_Angel_Ring;
uniform bool use_spec_ramp = false;
uniform sampler2D spec_ramp_map : source_color, filter_linear, repeat_disable;
uniform float anisotropy_shift_1 : hint_range(-1.0, 1.0) = 0.35;
uniform float anisotropy_dir_x : hint_range(-1.0, 1.0) = 0.0;
uniform float anisotropy_intensity : hint_range(0.0, 3.0) = 1.15;
uniform float anisotropy_edge_fade : hint_range(0.1, 4.0) = 1.0;
uniform float anisotropy_shift_2 : hint_range(-1.0, 1.0) = 0.45;
uniform float anisotropy_range_2 : hint_range(0.0, 2.0) = 0.5;
uniform vec4 anisotropy_color_2 : source_color = vec4(0.85, 0.25, 0.35, 1.0);

group_uniforms Hair_Specular_Line;
uniform bool use_line_map = false;
uniform sampler2D line_map : filter_linear_mipmap, repeat_enable;
uniform float line_intensity : hint_range(0.0, 2.0) = 0.45;
uniform float line_saturation : hint_range(0.0, 2.0) = 1.15;

group_uniforms Draw_Over_Hair_And_Depth_Rim;
uniform bool use_hair_brow_mask = false;
uniform sampler2D hair_brow_mask : filter_linear_mipmap, repeat_disable;
uniform float hair_brow_mask_threshold : hint_range(0.0, 1.0) = 0.5;
uniform vec4 depth_rim_color : source_color = vec4(1.0, 0.85, 0.82, 1.0);
uniform float depth_rim_intensity : hint_range(0.0, 2.0) = 0.65;

group_uniforms Weather_And_GI;
uniform float rain_effect_intensity : hint_range(0.0, 1.0) = 0.0;
uniform float wet_effect_world_height = -1000.0;
uniform float gi_intensity : hint_range(0.0, 2.0) = 0.65;

varying vec3 v_world_pos;
varying vec3 v_shadow_albedo;
varying vec3 v_spec_normal_view;
varying vec3 v_tangent_view;
varying vec3 v_binormal_view;
varying float v_line_mask;
varying float v_ao_mask;
varying float v_wetness;
varying float v_roughness_eff;

void vertex() {
	v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	// Step 2: pixel-level clip of bang region over brows when hair_brow_mask is bound
	if (use_hair_brow_mask) {
		float bmask = texture(hair_brow_mask, UV).r;
		if (bmask > hair_brow_mask_threshold) {
			discard;
		}
	}

	vec4 base_tex = texture(base_map, UV) * base_color;
	vec3 col = base_tex.rgb * hair_base_tint.rgb + hair_add_tint.rgb;

	v_wetness = ef_compute_wetness(v_world_pos, rain_effect_intensity, wet_effect_world_height, 0.0, ENDFIELD_RAIN_INTENSITY, ENDFIELD_WET_HEIGHT);
	col *= mix(1.0, 0.72, v_wetness);

	float mg_spec = specular_scale;
	float mg_ao = 1.0;
	float mg_smooth = smoothness;
	if (use_metallic_gloss_map) {
		vec4 mg = texture(metallic_gloss_map, UV);
		mg_spec *= mg.g;
		mg_ao = mg.b;
		mg_smooth = mg.a;
	}
	v_ao_mask = mg_ao;
	v_roughness_eff = mix(clamp(1.0 - mg_smooth, 0.08, 0.92), 0.22, v_wetness);

	// Split Normal: RG = smooth diffuse normal, BA = high-frequency strand specular normal
	vec3 n_diff_v = normalize(NORMAL);
	vec3 t_v = normalize(TANGENT);
	vec3 b_v = normalize(BINORMAL);
	vec3 n_spec_v = n_diff_v;
	if (use_split_normal) {
		vec4 sn = texture(split_normal_map, UV);
		vec2 d_xy = (sn.rg * 2.0 - 1.0) * diff_bump_scale;
		float d_z = sqrt(max(1.0 - dot(d_xy, d_xy), 0.0));
		n_diff_v = normalize(t_v * d_xy.x + b_v * d_xy.y + n_diff_v * d_z);

		vec2 s_xy = (sn.ba * 2.0 - 1.0) * spec_bump_scale;
		float s_z = sqrt(max(1.0 - dot(s_xy, s_xy), 0.0));
		n_spec_v = normalize(t_v * s_xy.x + b_v * s_xy.y + normalize(NORMAL) * s_z);
	}
	NORMAL = n_diff_v;
	v_spec_normal_view = n_spec_v;
	v_tangent_view = t_v;
	v_binormal_view = b_v;

	// Hair Specular Line stroke map (or procedural high-freq strands)
	if (use_line_map) {
		v_line_mask = texture(line_map, UV).r;
	} else {
		v_line_mask = 0.5 + 0.5 * sin(UV.x * 240.0 + sin(UV.y * 12.0) * 2.0);
	}

	// Modulate diffuse brightness & saturation slightly along hair stroke lines
	vec3 hsv = ef_rgb_to_hsv(max(col, vec3(1e-4)));
	hsv.y = clamp(hsv.y * mix(1.0, line_saturation, v_line_mask * line_intensity * 0.35), 0.0, 1.0);
	hsv.z *= mix(1.0 - 0.1 * line_intensity, 1.0 + 0.14 * line_intensity, v_line_mask);
	col = ef_hsv_to_rgb(hsv);

	v_shadow_albedo = ef_eval_shadow_color(col, use_shadow_lut, shadow_lut_tex, shadow_color_brightness, shadow_color_saturation);

	ALBEDO = col;
	ROUGHNESS = v_roughness_eff;
	METALLIC = 0.0;
	SPECULAR = mg_spec;

	// Screen-Space Depth-Offset Hair Rim (ENDFIELD_DEPTH_RIM) + Fresnel Back Rim + Character GI
	vec3 V = normalize(VIEW);
	float ndotv = clamp(dot(n_diff_v, V), 0.0, 1.0);
	float fresnel_rim = pow(1.0 - ndotv, 4.0) * 0.45;
	float depth_rim = ENDFIELD_DEPTH_RIM * depth_rim_intensity;
	vec3 char_gi = ENDFIELD_CHAR_GI * gi_intensity;
	vec3 rim_total = depth_rim_color.rgb * (depth_rim + fresnel_rim) * mix(vec3(1.0), col * 1.5, 0.45);
	EMISSION = col * char_gi * 0.5 * mg_ao + rim_total;
}

void light() {
	vec3 N_diff = normalize(NORMAL);
	vec3 N_spec = normalize(v_spec_normal_view);
	vec3 L = normalize(LIGHT);
	vec3 V = normalize(VIEW);
	vec3 H = normalize(L + V);

	float shadow_term = ATTENUATION;
	if (LIGHT_IS_DIRECTIONAL) {
		shadow_term = min(ATTENUATION, min(ENDFIELD_SS_SHADOW.r, ENDFIELD_SS_SHADOW.g));
	}

	// Smooth diffuse shading using smooth RG normal
	float ndotl = dot(N_diff, L) * 0.5 + 0.5;
	float shaded_t = ndotl * mix(0.28, 1.0, shadow_term) * mix(0.7, 1.0, v_ao_mask);
	vec3 diff_col = ef_eval_diffuse_ramp(ALBEDO, v_shadow_albedo, shaded_t, use_diff_ramp, diff_ramp_map);
	DIFFUSE_LIGHT += ef_highlight_sat_protect(diff_col * LIGHT_COLOR * (LIGHT_IS_DIRECTIONAL ? 0.85 : ATTENUATION * 0.9), 0.75);

	// Dual-Lobe Kajiya-Kay Anisotropic Angel Ring using high-freq BA normal
	vec3 strand_t = normalize(mix(v_binormal_view, v_tangent_view, anisotropy_dir_x * 0.5));
	float shift_noise = (v_line_mask - 0.5) * 0.25;

	// Primary Lobe T1: sin(T1, H)^200 + horizontal view fade + 2D hair_spec_ramp
	vec3 T1 = normalize(strand_t + N_spec * (anisotropy_shift_1 + shift_noise));
	float t1_dot_h = dot(T1, H);
	float sin_t1_h = sqrt(max(1.0 - t1_dot_h * t1_dot_h, 0.0));
	float kajiya_1 = pow(sin_t1_h, 200.0);

	// Horizontal view attenuation pow(saturate(Nspec.xz . V.xz), EdgeFade)
	float horiz_fade = pow(clamp(dot(normalize(N_spec.xz + vec2(1e-5)), normalize(V.xz + vec2(1e-5))), 0.0, 1.0), anisotropy_edge_fade);
	float spec_u = clamp(kajiya_1 * horiz_fade * 2.5, 0.0, 1.0);
	vec3 lobe1_col = vec3(kajiya_1 * horiz_fade);
	if (use_spec_ramp) {
		vec3 ramp_c = texture(spec_ramp_map, vec2(clamp(spec_u, 0.002, 0.998), 0.35)).rgb;
		lobe1_col = ramp_c * kajiya_1 * horiz_fade * 2.2;
	} else {
		lobe1_col = mix(ALBEDO, vec3(1.0), 0.55) * kajiya_1 * horiz_fade * 1.8;
	}

	// Secondary Lobe T2: independent offset + independent tint _AnisotropyColor2
	vec3 T2 = normalize(strand_t + N_spec * (anisotropy_shift_2 - shift_noise * 0.5));
	float t2_dot_h = dot(T2, H);
	float sin_t2_h = sqrt(max(1.0 - t2_dot_h * t2_dot_h, 0.0));
	float kajiya_2 = pow(sin_t2_h, 64.0) * anisotropy_range_2 * horiz_fade;
	vec3 lobe2_col = anisotropy_color_2.rgb * kajiya_2 * 0.85;

	float ndotl_mask = smoothstep(-0.15, 0.25, dot(N_diff, L)) * mix(0.25, 1.0, shadow_term);
	vec3 spec_total = (lobe1_col + lobe2_col) * anisotropy_intensity * (0.65 + 0.55 * v_line_mask) * ndotl_mask * LIGHT_COLOR;
	SPECULAR_LIGHT += ef_highlight_sat_protect(spec_total, 0.85);
}
