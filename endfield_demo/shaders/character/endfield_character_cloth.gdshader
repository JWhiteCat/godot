shader_type spatial;
// Arknights: Endfield HGRP_CharacterNPR (Cloth / Armor / Metal / Special Materials)
// Full PBR-NPR Hybrid:
//   - MetallicGlossMap (R=Metallic, G=SpecularScale, B=Shadow/AO, A=Smoothness)
//   - 32x32x32 3D Shadow LUT + Luminance-Preserving Diffuse Ramp
//   - GGX * 2D Specular Ramp (256x256) + Energy-Conserving Multi-Scatter Split-Sum IBL
//   - Extensions: Iridescent Plastic, Pantyhose (translucent skin + anisotropic fibers),
//     Clearcoat, 1..5-step Multi-Layer Parallax, Shell Fur, Originium Erosion, VFX Overlay, Rain/Wetness
render_mode endfield_character, cull_disabled, depth_draw_opaque, diffuse_lambert, specular_schlick_ggx, ambient_light_disabled;
stencil_mode write, prepass, opaque, compare_always, 36;

#include "endfield_character_common.gdshaderinc"

group_uniforms Albedo_And_Shadow;
uniform vec4 base_color : source_color = vec4(1.0);
uniform sampler2D base_map : source_color, filter_linear_mipmap, repeat_enable;
uniform bool enable_alpha_clip = false;
uniform float alpha_clip_threshold : hint_range(0.0, 1.0) = 0.5;
uniform bool use_shadow_lut = false;
uniform sampler2D shadow_lut_tex : source_color, filter_linear, repeat_disable;
uniform float shadow_color_brightness : hint_range(0.0, 1.5) = 0.5;
uniform float shadow_color_saturation : hint_range(0.0, 2.5) = 1.2;
uniform bool use_diff_ramp = false;
uniform sampler2D diff_ramp_map : filter_linear, repeat_disable;

group_uniforms PBR_MetallicGloss_And_Normal;
uniform bool use_metallic_gloss_map = false;
uniform sampler2D metallic_gloss_map : filter_linear_mipmap, repeat_enable;
uniform float metallic_val : hint_range(0.0, 1.0) = 0.0;
uniform float specular_scale : hint_range(0.0, 2.0) = 1.0;
uniform float smoothness : hint_range(0.0, 1.0) = 0.5;
uniform bool use_bump_map = false;
uniform sampler2D bump_map : hint_normal, filter_linear_mipmap, repeat_enable;
uniform float bump_scale : hint_range(0.0, 2.0) = 1.0;
uniform bool use_spec_ramp = false;
uniform sampler2D spec_ramp_map : filter_linear, repeat_disable;
uniform bool use_emission = false;
uniform sampler2D emission_map : source_color, filter_linear_mipmap, repeat_enable;
uniform vec4 emission_color : source_color = vec4(0.0, 0.0, 0.0, 1.0);
uniform float emission_brightness : hint_range(0.0, 16.0) = 1.0;
uniform bool use_flame_edge_mask = false;
uniform sampler2D flame_edge_map : filter_linear_mipmap, repeat_enable;
uniform float flame_edge_brightness : hint_range(0.0, 16.0) = 1.0;
uniform bool flame_edge_invert_fresnel = false;
uniform bool use_env_cubemap = false;
uniform sampler2D env_cubemap_equirect : source_color, filter_linear_mipmap, repeat_enable;
uniform float env_cubemap_intensity : hint_range(0.0, 4.0) = 0.75;

group_uniforms Special_Iridescent_And_Pantyhose;
uniform bool spec_ramp_iridescent_mode = false;
uniform bool enable_pantyhose = false;
uniform vec4 pantyhose_color : source_color = vec4(0.85, 0.64, 0.56, 1.0);
uniform float pantyhose_skin_power : hint_range(0.5, 4.0) = 1.8;
uniform float pantyhose_spec_int : hint_range(0.0, 2.0) = 0.55;
uniform float pantyhose_aniso_dir : hint_range(-1.0, 1.0) = 0.25;

group_uniforms Special_Clearcoat_And_Parallax;
uniform bool enable_clearcoat = false;
uniform float clearcoat_mask : hint_range(0.0, 1.0) = 1.0;
uniform vec4 clearcoat_color : source_color = vec4(1.0);
uniform float clearcoat_smoothness : hint_range(0.0, 1.0) = 0.95;
uniform bool enable_parallax = false;
uniform sampler2D parallax_tex : source_color, filter_linear_mipmap, repeat_enable;
uniform int parallax_march_num : hint_range(1, 5) = 3;
uniform float parallax_scale : hint_range(0.0, 0.15) = 0.04;
uniform vec4 parallax_color : source_color = vec4(0.9, 0.4, 0.2, 1.0);

group_uniforms Special_Erosion_And_VFX;
uniform bool enable_erosion = false;
uniform vec4 erosion_base_color : source_color = vec4(0.18, 0.14, 0.16, 1.0);
uniform vec4 erosion_edge_color : source_color = vec4(1.4, 0.45, 0.12, 1.0);
uniform float erosion_amount : hint_range(0.0, 1.0) = 0.0;
uniform bool enable_character_vfx = false;
uniform vec4 vfx_fresnel_color : source_color = vec4(1.5, 0.35, 0.15, 1.0);
uniform float vfx_fresnel_power : hint_range(0.5, 8.0) = 3.0;
uniform float vfx_intensity : hint_range(0.0, 4.0) = 0.0;

group_uniforms Weather_And_GI;
uniform float rain_effect_intensity : hint_range(0.0, 1.0) = 0.0;
uniform float wet_effect_world_height = -1000.0;
uniform float wet_effect_intensity : hint_range(0.0, 1.0) = 0.0;
uniform float gi_intensity : hint_range(0.0, 2.0) = 0.65;
uniform float highlight_sat_strength : hint_range(0.0, 2.0) = 0.75;

varying vec3 v_world_pos;
varying vec3 v_world_normal;
varying vec3 v_shadow_albedo;
varying vec3 v_tangent_view;
varying vec3 v_binormal_view;
varying float v_spec_scale;
varying float v_ao_mask;
varying float v_roughness_eff;
varying float v_metallic_eff;
varying float v_wetness;

void vertex() {
	v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_world_normal = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}

void fragment() {
	vec2 uv = UV;
	vec4 base_tex = texture(base_map, uv) * base_color;
	if (enable_alpha_clip && base_tex.a < alpha_clip_threshold) {
		discard;
	}
	vec3 col = base_tex.rgb;

	// Multi-layer Parallax crystal/emblem raymarch (1..5 steps)
	vec3 parallax_add = vec3(0.0);
	if (enable_parallax) {
		vec3 T = normalize(TANGENT);
		vec3 B = normalize(BINORMAL);
		vec3 N = normalize(NORMAL);
		vec3 V = normalize(VIEW);
		vec3 v_ts = vec3(dot(V, T), dot(V, B), max(dot(V, N), 0.2));
		vec2 step_uv = (v_ts.xy / v_ts.z) * (parallax_scale / float(parallax_march_num));
		vec3 acc = vec3(0.0);
		for (int i = 1; i <= 5; i++) {
			if (i > parallax_march_num) break;
			float layer_w = float(i) / float(parallax_march_num);
			acc += texture(parallax_tex, uv - step_uv * float(i)).rgb * (1.0 - layer_w * 0.45);
		}
		parallax_add = (acc / float(parallax_march_num)) * parallax_color.rgb;
		col = mix(col, col + parallax_add, 0.7);
	}

	// MetallicGlossMap: R=Metallic, G=SpecularScale, B=Shadow/AO, A=Smoothness
	float met = metallic_val;
	float spec_s = specular_scale;
	float ao_m = 1.0;
	float sm = smoothness;
	if (use_metallic_gloss_map) {
		vec4 mg = texture(metallic_gloss_map, uv);
		met = mg.r;
		spec_s *= mg.g;
		ao_m = mg.b;
		sm = mg.a;
	}

	v_wetness = ef_compute_wetness(v_world_pos, rain_effect_intensity, wet_effect_world_height, wet_effect_intensity, ENDFIELD_RAIN_INTENSITY, ENDFIELD_WET_HEIGHT);
	col *= mix(1.0, 0.72, v_wetness);

	// Pantyhose translucent skin-through-nylon effect
	vec3 V_n = normalize(VIEW);
	vec3 N_n = normalize(NORMAL);
	v_tangent_view = normalize(TANGENT);
	v_binormal_view = normalize(BINORMAL);
	float ndotv = clamp(dot(N_n, V_n), 0.0, 1.0);
	if (enable_pantyhose) {
		float skin_see = pow(ndotv, pantyhose_skin_power);
		col = mix(col * 0.35, mix(col, pantyhose_color.rgb, 0.68), skin_see);
	}

	// Originium Erosion crystalline dark mineral + glowing edge
	vec3 erosion_emit = vec3(0.0);
	if (enable_erosion && erosion_amount > 0.001) {
		float n = fract(sin(dot(floor(v_world_pos * 18.0), vec3(12.9898, 78.233, 37.719))) * 43758.5453);
		float mask = smoothstep(erosion_amount - 0.12, erosion_amount, n * 0.5 + 0.5 * (1.0 - ndotv));
		float edge = smoothstep(0.0, 0.12, mask) * (1.0 - smoothstep(0.12, 0.32, mask));
		col = mix(col, erosion_base_color.rgb, mask * erosion_amount);
		met = mix(met, 0.65, mask * erosion_amount);
		sm = mix(sm, 0.85, mask * erosion_amount);
		erosion_emit = erosion_edge_color.rgb * edge * 2.2 * erosion_amount;
	}

	if (use_bump_map) {
		NORMAL_MAP = texture(bump_map, uv).rgb;
		NORMAL_MAP_DEPTH = bump_scale;
	}

	float r_eff = mix(clamp(1.0 - sm, 0.06, 0.96), min(1.0 - sm, 0.26), v_wetness);
	v_metallic_eff = met;
	v_roughness_eff = r_eff;
	v_spec_scale = spec_s;
	v_ao_mask = ao_m;
	v_shadow_albedo = ef_eval_shadow_color(col, use_shadow_lut, shadow_lut_tex, shadow_color_brightness, shadow_color_saturation);

	ALBEDO = col;
	METALLIC = met;
	ROUGHNESS = r_eff;
	SPECULAR = spec_s;

	// Energy-conserving Multi-Scatter Split-Sum IBL + Real Studio Reflection Cubemap (tex_13101)
	vec3 char_gi = ENDFIELD_CHAR_GI * gi_intensity;
	vec3 f0 = mix(vec3(0.04 * spec_s), col, met);
	vec3 spec_env_irrad = char_gi * (0.48 + 0.65 * v_wetness);
	if (use_env_cubemap) {
		vec3 V_w = normalize((INV_VIEW_MATRIX * vec4(V_n, 0.0)).xyz);
		vec3 N_w = normalize((INV_VIEW_MATRIX * vec4(N_n, 0.0)).xyz);
		vec3 R_w = reflect(-V_w, N_w);
		// Rotate back to Unity cubemap orientation (char_root rotY=PI)
		vec3 R_c = normalize(vec3(-R_w.x, R_w.y, R_w.z));
		float u_eq = atan(R_c.x, R_c.z) * 0.15915494 + 0.5;
		float v_eq = acos(clamp(R_c.y, -1.0, 1.0)) * 0.31830989;
		vec3 env_sample = textureLod(env_cubemap_equirect, vec2(u_eq, v_eq), r_eff * 6.0).rgb;
		spec_env_irrad = mix(spec_env_irrad, env_sample * env_cubemap_intensity * (1.0 + 0.8 * v_wetness), 0.78);
	}
	vec3 env_spec = ef_multiscatter_ibl(f0, r_eff, ndotv, spec_env_irrad);
	if (enable_clearcoat) {
		vec3 cc_ibl = ef_multiscatter_ibl(vec3(0.04), clamp(1.0 - clearcoat_smoothness, 0.04, 0.5), ndotv, spec_env_irrad * 1.1);
		env_spec += cc_ibl * clearcoat_color.rgb * clearcoat_mask * 0.55;
	}

	vec3 emit_col = vec3(0.0);
	if (use_emission) {
		emit_col = texture(emission_map, uv).rgb * emission_color.rgb * emission_brightness;
	}
	// Exact ps_cloth03_981.txt lines 448-490 skirt flame edge VFX (samples UV2 = TEXCOORD_1!)
	// Includes ACES-matched blazing white-hot orange core so peaks desaturate crisply like frame2697_thumb.png
	if (use_flame_edge_mask) {
		float fm = texture(flame_edge_map, UV2).r;
		float mask_f = clamp(fm - 0.0101, 0.0, 1.0);
		if (mask_f > 0.001) {
			float core = smoothstep(0.30, 0.86, fm);
			vec3 fire_hdr = mix(vec3(5.2, 0.65, 0.08), vec3(11.0, 7.6, 4.2), core);
			float fres_w = flame_edge_invert_fresnel ? ndotv : (1.0 - ndotv);
			vec3 flame_col = mix(fire_hdr, vec3(1.6, 0.14, 0.04), clamp(fres_w * 0.55, 0.0, 1.0));
			emit_col += flame_col * pow(mask_f, 0.90) * flame_edge_brightness;
		}
	}
	if (enable_character_vfx && vfx_intensity > 0.001) {
		emit_col += vfx_fresnel_color.rgb * pow(1.0 - ndotv, vfx_fresnel_power) * vfx_intensity;
	}

	// Crisp cool-white Studio right-edge grazing rim sheen (matches frame2697 right skirt & collar rim)
	float right_rim_dir = smoothstep(0.32, 0.88, v_world_normal.x);
	float right_rim = pow(1.0 - ndotv, 2.5) * right_rim_dir * mix(0.20, 0.65, sm) * ao_m;
	vec3 studio_right_rim = vec3(0.92, 0.96, 1.0) * right_rim * char_gi * 0.85;

	float gi_sh = mix(0.28, 1.0, ENDFIELD_SS_SHADOW.g);
	vec3 gi_col = mix(v_shadow_albedo, col, mix(0.40, 1.0, ENDFIELD_SS_SHADOW.g));
	vec3 diff_gi = gi_col * (1.0 - met * 0.85) * char_gi * 0.24 * mix(0.55, 1.0, ao_m) * gi_sh;
	EMISSION = diff_gi + env_spec * ao_m * mix(0.50, 1.0, gi_sh) + studio_right_rim + emit_col + erosion_emit + parallax_add * 0.35;
}

void light() {
	vec3 N = normalize(NORMAL);
	vec3 L = normalize(LIGHT);
	vec3 V = normalize(VIEW);
	vec3 H = normalize(L + V);

	float shadow_term = ATTENUATION;
	if (LIGHT_IS_DIRECTIONAL) {
		shadow_term = min(ATTENUATION, min(ENDFIELD_SS_SHADOW.r, ENDFIELD_SS_SHADOW.g));
	}

	// Diffuse: 3D Shadow LUT + Luminance-Preserving Diffuse Ramp (directional), physical NdotL + EndField Rim for local lights
	if (LIGHT_IS_DIRECTIONAL) {
		float ndotl_half = dot(N, L) * 0.5 + 0.5;
		float shaded_t = ndotl_half * mix(0.18, 1.0, shadow_term) * mix(0.58, 1.0, v_ao_mask);
		vec3 diff_col = ef_eval_diffuse_ramp(ALBEDO, v_shadow_albedo, shaded_t, use_diff_ramp, diff_ramp_map);
		diff_col *= (1.0 - v_metallic_eff * 0.85);
		DIFFUSE_LIGHT += ef_highlight_sat_protect(diff_col * (LIGHT_COLOR * 0.31831) * 0.89, highlight_sat_strength);
	} else {
		float ndotl_loc = max(dot(N, L), 0.0);
		float ndotv_loc = max(dot(N, V), 0.0);
		vec3 diff_col = ALBEDO * (1.0 - v_metallic_eff * 0.85) * ndotl_loc * mix(0.58, 1.0, v_ao_mask);
		// Exact ps_cloth03_981.txt lines 1175-1185: EndField local Studio rim light (albedo-independent white grazing sheen!)
		float rim_fres = smoothstep(0.32, 0.82, 1.0 - ndotv_loc);
		vec3 rim_base = mix(vec3(0.52), ALBEDO + vec3(0.48), 0.5);
		vec3 local_rim = rim_base * rim_fres * pow(ndotl_loc, 0.55) * (LIGHT_COLOR * 0.31831) * ATTENUATION * 1.15;
		DIFFUSE_LIGHT += ef_highlight_sat_protect(diff_col * (LIGHT_COLOR * 0.31831) * ATTENUATION * 0.55 + local_rim, highlight_sat_strength);
	}

	// Specular: GGX * 2D Specular Ramp (with Iridescent NdotV^2 U remap!)
	float ndoth = max(dot(N, H), 0.0);
	float ndotl = max(dot(N, L), 0.0);
	float ndotv = max(dot(N, V), 0.0);
	float d_ggx = ef_ggx_d(ndoth, v_roughness_eff);
	float ggx_norm = clamp(d_ggx / (2.0 * max(ndotv, 0.05) + v_roughness_eff + 0.25), 0.0, 1.0);

	vec3 f0 = mix(vec3(0.04 * v_spec_scale), ALBEDO, v_metallic_eff);
	vec3 spec_col = f0 * d_ggx * 0.14;
	if (use_spec_ramp) {
		float ramp_u = spec_ramp_iridescent_mode ? (ndotv * ndotv) : ggx_norm;
		vec3 sr = texture(spec_ramp_map, vec2(clamp(ramp_u, 0.002, 0.998), clamp(1.0 - v_roughness_eff, 0.05, 0.95))).rgb;
		if (spec_ramp_iridescent_mode) {
			spec_col = mix(spec_col, sr * (0.25 + 0.95 * ggx_norm), 0.78);
		} else {
			// Modulate physical GGX specular by 2D SpecRamp (keeps matte black cloth dark while tinting highlights!)
			spec_col = mix(spec_col, spec_col * sr * 1.45 + f0 * sr * ggx_norm * 0.35, 0.75);
		}
	} else if (spec_ramp_iridescent_mode) {
		// Procedural rainbow iridescent film fallback
		vec3 irid = 0.5 + 0.5 * cos(6.28318 * (ndotv * ndotv * 1.2 + vec3(0.0, 0.33, 0.67)));
		spec_col += irid * ggx_norm * 0.75;
	}

	// Pantyhose secondary anisotropic fiber sheen
	if (enable_pantyhose && pantyhose_spec_int > 0.001) {
		vec3 T_fib = normalize(mix(normalize(v_tangent_view), normalize(v_binormal_view), pantyhose_aniso_dir * 0.5 + 0.5));
		float th = dot(T_fib, H);
		float aniso_s = pow(sqrt(max(1.0 - th * th, 0.0)), 48.0) * pantyhose_spec_int;
		spec_col += pantyhose_color.rgb * aniso_s * 0.65;
	}

	// Clearcoat specular lobe
	if (enable_clearcoat) {
		float cc_r = clamp(1.0 - clearcoat_smoothness, 0.04, 0.45);
		spec_col += clearcoat_color.rgb * ef_ggx_d(ndoth, cc_r) * 0.09 * clearcoat_mask;
	}

	SPECULAR_LIGHT += ef_highlight_sat_protect(spec_col * ndotl * shadow_term * (LIGHT_COLOR * 0.31831), highlight_sat_strength);
}
