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
render_mode endfield_character, endfield_hair, cull_back, depth_draw_opaque, diffuse_lambert, specular_schlick_ggx, ambient_light_disabled;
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
uniform sampler2D diff_ramp_map : filter_linear, repeat_disable;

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
uniform sampler2D spec_ramp_map : filter_linear, repeat_disable;
uniform float anisotropy_shift_1 : hint_range(-1.0, 1.0) = -0.02;
uniform float anisotropy_dir_x : hint_range(-1.0, 1.0) = 0.0;
uniform float anisotropy_intensity : hint_range(0.0, 3.0) = 1.35;
uniform float anisotropy_edge_fade : hint_range(0.1, 6.0) = 3.5;
uniform float anisotropy_shift_2 : hint_range(-1.0, 1.0) = 0.02;
uniform float anisotropy_range_2 : hint_range(0.0, 2.0) = 0.55;
uniform vec4 anisotropy_color_2 : source_color = vec4(0.95, 0.04, 0.06, 1.0);

group_uniforms Hair_Specular_Line;
uniform bool use_line_map = false;
uniform sampler2D line_map : filter_linear_mipmap, repeat_enable;
uniform vec2 line_uv_scale = vec2(9.3, 1.0);
uniform float line_intensity : hint_range(0.0, 2.0) = 0.55;
uniform float line_saturation : hint_range(0.0, 2.0) = 1.35;

group_uniforms Draw_Over_Hair_And_Depth_Rim;
uniform bool use_hair_brow_mask = false;
uniform sampler2D hair_brow_mask : filter_linear_mipmap, repeat_disable;
uniform float hair_brow_mask_threshold : hint_range(0.0, 1.0) = 0.5;
uniform vec4 depth_rim_color : source_color = vec4(1.0, 0.45, 0.42, 1.0);
uniform float depth_rim_intensity : hint_range(0.0, 2.0) = 0.22;

group_uniforms Weather_And_GI;
uniform float rain_effect_intensity : hint_range(0.0, 1.0) = 0.0;
uniform float wet_effect_world_height = -1000.0;
uniform float gi_intensity : hint_range(0.0, 2.0) = 0.65;

varying vec3 v_world_pos;
varying vec3 v_shadow_albedo;
varying vec3 v_deep_shadow_albedo;
varying vec3 v_spec_normal_view;
varying vec3 v_tangent_view;
varying vec3 v_binormal_view;
varying float v_line_mask;
varying float v_ao_mask;
varying float v_spec_mask;
varying float v_lobe2_mask;
varying float v_wetness;
varying float v_roughness_eff;

void vertex() {
	v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	// NOTE: Step 2 opaque hair yields over brows/eyes strictly via hardware stencil bit4
	// (stencil_mode compare_greater_or_equal, 36, read_mask 16), NEVER by discarding white pixels
	// of tex_21301 (which is 1.0 on 98% of solid hair and 0.0 only on soft bang tips).
	vec4 base_tex = texture(base_map, UV) * base_color;
	vec3 raw_col = base_tex.rgb * hair_base_tint.rgb + hair_add_tint.rgb;

	v_wetness = ef_compute_wetness(v_world_pos, rain_effect_intensity, wet_effect_world_height, 0.0, ENDFIELD_RAIN_INTENSITY, ENDFIELD_WET_HEIGHT);
	raw_col *= mix(1.0, 0.72, v_wetness);

	// Exact ps_hair_1015.txt hair_mg channels:
	// R = tangent blend, G = primary specular mask, B = hair lock AO, A = secondary sheen mask
	float mg_spec = specular_scale;
	float mg_ao = 1.0;
	float mg_lobe2 = 0.65;
	float mg_smooth = smoothness;
	if (use_metallic_gloss_map) {
		vec4 mg = texture(metallic_gloss_map, UV);
		mg_spec *= mg.g;
		mg_ao = mg.b;
		mg_lobe2 = mg.a;
		mg_smooth = mix(0.45, 0.78, mg.g);
	}
	v_ao_mask = mg_ao;
	v_spec_mask = mg_spec;
	v_lobe2_mask = mg_lobe2;
	v_roughness_eff = mix(clamp(1.0 - mg_smooth, 0.12, 0.85), 0.22, v_wetness);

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

	// Hair Specular Line stroke map tiled by cb5[49].xy = (9.3, 1.0)
	if (use_line_map) {
		v_line_mask = texture(line_map, UV * line_uv_scale + vec2(-0.32, 0.0)).r;
	} else {
		v_line_mask = 0.5 + 0.5 * sin(UV.x * 240.0 + sin(UV.y * 12.0) * 2.0);
	}

	// Exact ps_hair_1015.txt saturation-boosted pure scarlet lit albedo & deep ruby shadow/crevice albedos
	float raw_luma = ef_luma(raw_col);
	vec3 lit_col = max(mix(vec3(raw_luma), raw_col, 1.35), vec3(0.0));
	lit_col *= mix(1.0 - 0.18 * line_intensity, 1.0 + 0.08 * line_intensity, v_line_mask);

	vec3 sh_base = raw_col * 0.42;
	float sh_luma = ef_luma(sh_base);
	v_shadow_albedo = use_shadow_lut
			? ef_eval_shadow_color(raw_col, true, shadow_lut_tex, 0.42, 1.35)
			: max(mix(vec3(sh_luma), sh_base, 1.35), vec3(0.0));

	vec3 deep_base = v_shadow_albedo * 0.48;
	float deep_luma = ef_luma(deep_base);
	v_deep_shadow_albedo = max(mix(vec3(deep_luma), deep_base, 1.35), vec3(0.0));

	ALBEDO = lit_col;
	// All hair specular is computed explicitly via Dual-Lobe Kajiya-Kay in light();
	// keep built-in isotropic IBL specular off so backdrop accent colors (e.g. yellow studio stripe) don't tint hair strands.
	ROUGHNESS = 1.0;
	METALLIC = 0.0;
	SPECULAR = 0.0;

	// Subtle scarlet-tinted depth rim + AO-sculpted Character GI fill (preserves deep ruby strand crevices!)
	vec3 V = normalize(VIEW);
	float ndotv = clamp(dot(n_diff_v, V), 0.0, 1.0);
	float fresnel_rim = pow(1.0 - ndotv, 4.5) * 0.16;
	float depth_rim = ENDFIELD_DEPTH_RIM * depth_rim_intensity;
	vec3 char_gi = ENDFIELD_CHAR_GI * gi_intensity;
	vec3 gi_albedo = mix(v_deep_shadow_albedo, lit_col, mix(0.22, 1.0, mg_ao));
	vec3 rim_total = depth_rim_color.rgb * (depth_rim + fresnel_rim) * lit_col * 0.55;
	EMISSION = gi_albedo * char_gi * 0.28 + rim_total;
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

	// Strand-sculpted diffuse: rich deep-ruby crevices + pure vivid scarlet lit strands (zero coral wash-out!)
	float ndotl = dot(N_diff, L) * 0.5 + 0.5;
	float occ = min(v_ao_mask, shadow_term);
	float shaded_t = clamp(ndotl * mix(0.18, 1.0, shadow_term) * mix(0.45, 1.0, v_ao_mask), 0.0, 1.0);
	vec3 local_shadow = mix(v_deep_shadow_albedo, v_shadow_albedo, mix(0.20, 1.0, occ));
	vec3 diff_col = ef_eval_diffuse_ramp(ALBEDO, local_shadow, shaded_t, use_diff_ramp, diff_ramp_map);
	vec3 diff_contrib = diff_col * (LIGHT_COLOR * 0.31831) * (LIGHT_IS_DIRECTIONAL ? 0.94 : ATTENUATION * 0.90);

	// Dual-Lobe Kajiya-Kay Anisotropic Angel Ring matching ps_hair_1015.txt (F0 = 0.04 * mg.g * 5.0 * 1.3!)
	vec3 strand_t = normalize(mix(v_binormal_view, v_tangent_view, anisotropy_dir_x * 0.5));
	float shift_noise = (v_line_mask - 0.5) * 0.18;

	// Primary Lobe T1: silky crisp pink-white angel-ring highlight scaled by true dielectric F0 (0.04 * 5.0)
	vec3 T1 = normalize(strand_t + N_spec * (anisotropy_shift_1 + shift_noise));
	float t1_dot_h = dot(T1, H);
	float sin_t1_h = sqrt(max(1.0 - t1_dot_h * t1_dot_h, 0.0001));
	float kajiya_1 = pow(sin_t1_h, 200.0);

	// Horizontal view attenuation pow(saturate(Nspec.xz . V.xz), EdgeFade)
	float horiz_fade = pow(clamp(dot(normalize(N_spec.xz + vec2(1e-5)), normalize(V.xz + vec2(1e-5))), 0.0, 1.0), anisotropy_edge_fade);
	float spec_u = clamp(v_spec_mask * kajiya_1, 0.0, 1.0);
	float f0_hair = 0.04 * v_spec_mask;
	vec3 lobe1_col = vec3(0.0);
	if (use_spec_ramp) {
		float ramp_v = clamp((t1_dot_h > 0.0 ? 1.0 : 0.0) * horiz_fade * horiz_fade, 0.02, 0.98);
		vec3 ramp_c = texture(spec_ramp_map, vec2(clamp(spec_u, 0.002, 0.998), ramp_v)).rgb;
		lobe1_col = mix(ALBEDO * 1.8, vec3(1.0, 0.78, 0.80), 0.55) * ramp_c * spec_u * horiz_fade * (f0_hair * 9.0);
	} else {
		lobe1_col = mix(ALBEDO, vec3(1.0), 0.55) * kajiya_1 * horiz_fade * (f0_hair * 7.0);
	}

	// Secondary Lobe T2: pure vivid scarlet sheen weighted by hair_mg.a (matching cb5[25] = [0.409, 0, 0]!)
	vec3 T2 = normalize(strand_t + N_spec * (anisotropy_shift_2 - shift_noise * 0.5));
	float t2_dot_h = dot(T2, H);
	float sin_t2_h = sqrt(max(1.0 - t2_dot_h * t2_dot_h, 0.0001));
	float kajiya_2 = pow(sin_t2_h, 64.0) * anisotropy_range_2 * horiz_fade;
	vec3 lobe2_col = anisotropy_color_2.rgb * v_lobe2_mask * kajiya_2 * 0.38;

	float ndotl_mask = smoothstep(-0.15, 0.28, dot(N_diff, L)) * mix(0.20, 1.0, shadow_term);
	vec3 spec_total = (lobe1_col + lobe2_col) * anisotropy_intensity * (0.72 + 0.50 * v_line_mask) * ndotl_mask * (LIGHT_COLOR * 0.31831);

	// EndField ps_hair_1015.txt lines 525..531: preserve rich scarlet chroma without salmon wash-out
	float d_y = ef_luma(diff_contrib);
	float sat_k = 1.0 + clamp(d_y - 0.18, 0.0, 0.5) * clamp(d_y - 0.18, 0.0, 0.5) * 1.4;
	diff_contrib = max(mix(vec3(d_y), diff_contrib, sat_k), vec3(0.0));

	DIFFUSE_LIGHT += diff_contrib;
	SPECULAR_LIGHT += spec_total;
}
