shader_type spatial;
// Arknights: Endfield HGRP_CharacterNPR_Skin (Face SDF + Body Skin)
// Writes Stencil = 36 (0x24 = 0x20 | 0x04) in Pre-Z/GBuffer, skips Deferred Lighting,
// shades in ForwardCharacterOnly with 64-tap PCSS self-shadow, 3-channel Face SDF,
// view-linked highlight map, skin rim falloff, 3D Shadow LUT, and Studio/Lumen GI.
render_mode endfield_character, cull_back, depth_draw_opaque, diffuse_lambert, specular_schlick_ggx, ambient_light_disabled;
stencil_mode write, prepass, opaque, compare_always, 36;

#include "endfield_character_common.gdshaderinc"

group_uniforms Albedo_And_Shadow;
uniform vec4 base_color : source_color = vec4(1.0);
uniform sampler2D base_map : source_color, filter_linear_mipmap, repeat_enable;
uniform bool use_shadow_lut = false;
uniform sampler2D shadow_lut_tex : source_color, filter_linear, repeat_disable;
uniform float shadow_color_brightness : hint_range(0.0, 1.5) = 0.55;
uniform float shadow_color_saturation : hint_range(0.0, 2.5) = 1.2;
uniform bool use_diff_ramp = false;
uniform sampler2D diff_ramp_map : filter_linear, repeat_disable;

group_uniforms PBR_And_Normal;
uniform bool use_bump_map = false;
uniform sampler2D bump_map : hint_normal, filter_linear_mipmap, repeat_enable;
uniform float bump_scale : hint_range(0.0, 2.0) = 1.0;
uniform float smoothness : hint_range(0.0, 1.0) = 0.35;
uniform float specular_scale : hint_range(0.0, 2.0) = 0.5;
uniform bool use_spec_ramp = false;
uniform sampler2D spec_ramp_map : source_color, filter_linear, repeat_disable;

group_uniforms Face_SDF;
uniform bool use_sdf_lightmap = false;
uniform sampler2D sdf_lightmap : filter_linear_mipmap, repeat_disable;
uniform sampler2D sdf_mask : filter_linear_mipmap, repeat_disable;
uniform vec3 head_forward_world = vec3(0.0, 0.0, 1.0);
uniform vec3 head_right_world = vec3(1.0, 0.0, 0.0);
uniform vec3 head_up_world = vec3(0.0, 1.0, 0.0);
uniform bool use_face_highlight = false;
uniform sampler2D face_highlight_map : source_color, filter_linear_mipmap, repeat_disable;
uniform float highlight_map_vector : hint_range(-0.2, 0.2) = 0.04;

group_uniforms Skin_Rim_And_Emotion;
uniform vec4 sdf_rim_color : source_color = vec4(1.0, 0.85, 0.78, 1.0);
uniform float skin_rim_scale : hint_range(0.0, 2.0) = 0.35;
uniform bool use_emotion_map = false;
uniform sampler2D emotion_map : source_color, filter_linear_mipmap, repeat_disable;
uniform int emotion_index : hint_range(0, 3) = 0;
uniform float emotion_blend : hint_range(0.0, 1.0) = 0.0;

group_uniforms Weather_And_GI;
uniform float rain_effect_intensity : hint_range(0.0, 1.0) = 0.0;
uniform float wet_effect_world_height = -1000.0;
uniform float wet_effect_intensity : hint_range(0.0, 1.0) = 0.0;
uniform float gi_intensity : hint_range(0.0, 2.0) = 0.65;
uniform float highlight_sat_strength : hint_range(0.0, 2.0) = 0.65;

varying vec3 v_world_pos;
varying vec3 v_world_normal;
varying vec3 v_shadow_albedo;
varying vec3 v_sdf_mask_val;
varying float v_wetness;
varying float v_roughness_eff;

void vertex() {
	v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_world_normal = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}

void fragment() {
	vec4 tex = texture(base_map, UV) * base_color;
	vec3 col = tex.rgb;

	// Optional 4-slot emotion blush/sweat/shadow overlay
	if (use_emotion_map && emotion_blend > 0.001) {
		vec2 euv = vec2((UV.x + float(emotion_index & 1)) * 0.5, (UV.y + float((emotion_index >> 1) & 1)) * 0.5);
		vec4 emo = texture(emotion_map, euv);
		col = mix(col, emo.rgb, emo.a * emotion_blend);
	}

	v_wetness = ef_compute_wetness(v_world_pos, rain_effect_intensity, wet_effect_world_height, wet_effect_intensity, ENDFIELD_RAIN_INTENSITY, ENDFIELD_WET_HEIGHT);
	col *= mix(1.0, 0.78, v_wetness);

	if (use_bump_map) {
		NORMAL_MAP = texture(bump_map, UV).rgb;
		NORMAL_MAP_DEPTH = bump_scale;
	}

	v_roughness_eff = mix(clamp(1.0 - smoothness, 0.08, 0.95), 0.25, v_wetness);
	v_shadow_albedo = ef_eval_shadow_color(col, use_shadow_lut, shadow_lut_tex, shadow_color_brightness, shadow_color_saturation);
	v_sdf_mask_val = use_sdf_lightmap ? texture(sdf_mask, UV).rgb : vec3(0.0, 0.0, 0.0);

	ALBEDO = col;
	ROUGHNESS = v_roughness_eff;
	METALLIC = 0.0;
	SPECULAR = specular_scale;

	// Inject EndField Character GI (Studio Matcap or HSV-clamped Scene Lumen GI) into ambient/emission
	// while keeping direct lighting inside light() for full clustered point/spot & 64-tap PCSS support.
	vec3 char_gi = ENDFIELD_CHAR_GI * gi_intensity;
	vec3 rim_v = normalize(VIEW);
	vec3 n_v = normalize(NORMAL);
	float ndotv = clamp(dot(n_v, rim_v), 0.0, 1.0);
	float rim_falloff = (1.0 - clamp(ndotv * 0.85 + 0.15, 0.0, 1.0)) * skin_rim_scale * (use_sdf_lightmap ? v_sdf_mask_val.r : 0.45);

	// Subtle wet skin specular IBL reflection boost
	vec3 wet_ibl = ef_multiscatter_ibl(vec3(0.04), v_roughness_eff, ndotv, char_gi * 1.4) * v_wetness * 0.85;
	// Modulate body GI by 64-tap character self-shadow + deep under-skirt ambient occlusion on upper thigh (y=0.55..0.95)
	float skirt_ao = use_sdf_lightmap ? 1.0 : mix(0.06, 1.0, smoothstep(0.70, 1.06, v_world_pos.y));
	float body_sh = use_sdf_lightmap ? 1.0 : min(ENDFIELD_SS_SHADOW.g, skirt_ao);
	float body_gi_sh = use_sdf_lightmap ? 1.0 : mix(0.14, 1.0, body_sh);
	vec3 gi_skin_albedo = use_sdf_lightmap ? col : mix(v_shadow_albedo, col, mix(0.10, 1.0, body_sh));
	EMISSION = mix(gi_skin_albedo * char_gi * 0.30 * body_gi_sh, sdf_rim_color.rgb * (col + 0.12), clamp(rim_falloff, 0.0, 0.20)) + wet_ibl;
}

void light() {
	vec3 N = normalize(NORMAL);
	vec3 L = normalize(LIGHT);
	vec3 V = normalize(VIEW);
	vec3 H = normalize(L + V);

	// Decoupled Shadow: R = Scene CSM, G = 64-tap Character PCSS Self-Shadow
	float shadow_term = ATTENUATION;
	if (LIGHT_IS_DIRECTIONAL) {
		float char_sh = ENDFIELD_SS_SHADOW.g;
		// Face FlatSHMask (sdf_mask.b) suppresses harsh nose/bang self-shadow on face core
		float flat_sh = use_sdf_lightmap ? max(v_sdf_mask_val.b, 0.72) : 0.0;
		char_sh = mix(char_sh, 1.0, flat_sh);
		if (!use_sdf_lightmap) {
			char_sh = min(char_sh, mix(0.08, 1.0, smoothstep(0.72, 1.05, v_world_pos.y)));
		}
		shadow_term = min(ATTENUATION, min(ENDFIELD_SS_SHADOW.r, char_sh));
	}

	float lit_factor = clamp(dot(N, L) * 0.45 + 0.56, 0.0, 1.0);
	float sdf_rim = 0.0;

	if (use_sdf_lightmap && LIGHT_IS_DIRECTIONAL) {
		// Project world light vector onto Head Right/Forward plane
		vec3 L_world = normalize((INV_VIEW_MATRIX * vec4(L, 0.0)).xyz);
		vec3 hf = normalize(head_forward_world);
		vec3 hr = normalize(head_right_world);
		vec2 l_proj = normalize(vec2(dot(L_world, hr), dot(L_world, hf)) + vec2(1e-5));
		float f_dot_l = l_proj.y;
		float r_dot_l = l_proj.x;

		// Horizontal mirror U based on light side
		vec2 sdf_uv = (r_dot_l >= 0.0) ? UV : vec2(1.0 - UV.x, UV.y);
		vec3 sdf_sample = texture(sdf_lightmap, sdf_uv).rgb;
		// R+G dual-channel averaged SDF threshold + smooth back-light XZ transition
		float sdf_thresh = 0.5 * (sdf_sample.r + sdf_sample.g);
		float angle_norm = acos(clamp(f_dot_l, -1.0, 1.0)) / 3.14159265;
		float sdf_lit = smoothstep(sdf_thresh - 0.08, sdf_thresh + 0.08, 1.0 - angle_norm);
		// Blend SDF softly with smooth anime face wrap lighting via sdf_mask.g
		lit_factor = mix(lit_factor, sdf_lit, v_sdf_mask_val.g * 0.65);
		// B channel 2D stylized face rim
		sdf_rim = sdf_sample.b * v_sdf_mask_val.r * clamp(1.0 - f_dot_l, 0.0, 1.0);
	}

	float sh_floor = use_sdf_lightmap ? 0.38 : 0.08;
	float shaded_t = lit_factor * mix(sh_floor, 1.0, shadow_term);
	vec3 diff_col = ef_eval_diffuse_ramp(ALBEDO * vec3(0.98, 0.96, 0.77), v_shadow_albedo, shaded_t, use_diff_ramp, diff_ramp_map);
	// Under-skirt deep cavity occlusion attenuates direct bounce on upper thighs (y < 1.02)
	float thigh_occ = use_sdf_lightmap ? 1.0 : mix(0.10, 1.0, smoothstep(0.72, 1.06, v_world_pos.y));
	// Godot 4 LIGHT_COLOR already includes * PI, so divide by PI (0.31831) for physically accurate exposure!
	float loc_ndotl = max(dot(N, L), 0.0);
	vec3 direct_diff = LIGHT_IS_DIRECTIONAL
			? (diff_col * thigh_occ * (LIGHT_COLOR * 0.31831) * 0.76)
			: (ALBEDO * loc_ndotl * thigh_occ * (LIGHT_COLOR * 0.31831) * ATTENUATION * 0.74);

	// GGX Specular + optional 2D SpecRamp + View-linked Face Highlight
	float ndoth = max(dot(N, H), 0.0);
	float ndotl = max(dot(N, L), 0.0);
	float ggx = ef_ggx_d(ndoth, v_roughness_eff) * 0.08 * specular_scale;
	vec3 spec_col = vec3(ggx * ndotl * shadow_term);

	if (use_face_highlight && LIGHT_IS_DIRECTIONAL) {
		vec3 V_world = normalize((INV_VIEW_MATRIX * vec4(V, 0.0)).xyz);
		vec2 v_off = vec2(dot(V_world, normalize(head_right_world)), dot(V_world, normalize(head_up_world))) * highlight_map_vector;
		vec3 fh = texture(face_highlight_map, clamp(UV + v_off, vec2(0.0), vec2(1.0))).rgb;
		spec_col += fh * 0.65 * shadow_term;
	}

	vec3 rim_add = sdf_rim_color.rgb * sdf_rim * LIGHT_COLOR * 0.4;
	vec3 total_diff = ef_highlight_sat_protect(direct_diff + rim_add, highlight_sat_strength);
	DIFFUSE_LIGHT += total_diff;
	SPECULAR_LIGHT += spec_col * (LIGHT_COLOR * 0.31831);
}
