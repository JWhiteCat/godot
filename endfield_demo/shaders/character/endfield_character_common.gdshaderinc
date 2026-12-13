// Arknights: Endfield HGRP Character Common Shading Library (.gdshaderinc)
// Shared across Skin/Face, Hair, Eye, Cloth PBR-NPR, and Lit Constant-Width Outline.

vec3 ef_linear_to_srgb(vec3 c) {
	return pow(max(c, vec3(0.0)), vec3(1.0 / 2.2));
}

vec3 ef_srgb_to_linear(vec3 c) {
	return pow(max(c, vec3(0.0)), vec3(2.2));
}

float ef_luma(vec3 c) {
	return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

vec3 ef_rgb_to_hsv(vec3 c) {
	vec4 K = vec4(0.0, -1.0 / 3.0, 2.0 / 3.0, -1.0);
	vec4 p = mix(vec4(c.bg, K.wz), vec4(c.gb, K.xy), step(c.b, c.g));
	vec4 q = mix(vec4(p.xyw, c.r), vec4(c.r, p.yzx), step(p.x, c.r));
	float d = q.x - min(q.w, q.y);
	float e = 1e-6;
	return vec3(abs(q.z + (q.w - q.y) / (6.0 * d + e)), d / (q.x + e), q.x);
}

vec3 ef_hsv_to_rgb(vec3 c) {
	vec4 K = vec4(1.0, 2.0 / 3.0, 1.0 / 3.0, 3.0);
	vec3 p = abs(fract(c.xxx + K.xyz) * 6.0 - K.www);
	return c.z * mix(K.xxx, clamp(p - K.xxx, 0.0, 1.0), c.y);
}

// 1. 32x32x32 3D Shadow Color LUT (1024x32 2D unfolded strip, _ShadowLutTex)
// With fallback to _ShadowColorBrightness / _ShadowColorSaturation HSV shift.
vec3 ef_eval_shadow_color(vec3 albedo_linear, bool use_lut, sampler2D shadow_lut, float brightness, float saturation) {
	if (use_lut) {
		vec3 srgb = clamp(ef_linear_to_srgb(albedo_linear), vec3(0.0), vec3(1.0));
		float slice = srgb.b * 31.0;
		float s0 = floor(slice);
		float s1 = min(s0 + 1.0, 31.0);
		float frac = slice - s0;

		float u0 = (s0 * 32.0 + srgb.r * 31.0 + 0.5) / 1024.0;
		float u1 = (s1 * 32.0 + srgb.r * 31.0 + 0.5) / 1024.0;
		float v = (srgb.g * 31.0 + 0.5) / 32.0;

		vec3 c0 = texture(shadow_lut, vec2(u0, v)).rgb;
		vec3 c1 = texture(shadow_lut, vec2(u1, v)).rgb;
		// Godot source_color textures are already decoded to linear on sample.
		return mix(c0, c1, frac);
	}
	vec3 hsv = ef_rgb_to_hsv(max(albedo_linear, vec3(1e-4)));
	hsv.y = clamp(hsv.y * saturation, 0.0, 1.0);
	hsv.z *= brightness;
	return ef_hsv_to_rgb(hsv);
}

// 2. EndField Diffuse Ramp (256x1 _DiffRampMap, linear UNORM):
//    - Skin/Hair/Eye ramps start at RGB=(0,0,0) in shadow, transition R>G>B at terminator (warm SSS scatter),
//      and reach (1,1,1) in full light -> mix(shadow_albedo, lit_albedo, ramp.rgb) preserves luminous 3D-LUT shadows!
//    - Cloth ramps carry a subtle cool shadow tint at x=0 and transition via ramp.a.
vec3 ef_eval_diffuse_ramp(vec3 lit_albedo, vec3 shadow_albedo, float ndotl_shadowed, bool use_ramp, sampler2D diff_ramp) {
	float t = clamp(ndotl_shadowed, 0.0, 1.0);
	if (!use_ramp) {
		float band = smoothstep(0.42, 0.58, t);
		return mix(shadow_albedo, lit_albedo, band);
	}
	vec4 ramp = texture(diff_ramp, vec2(clamp(t, 0.002, 0.998), 0.5));
	float shadow_edge = texture(diff_ramp, vec2(0.01, 0.5)).r;
	// Zero-based SSS ramp (Skin/Hair/Eye): per-channel RGB interpolation produces warm peach/crimson SSS terminator!
	vec3 sss_mix = mix(shadow_albedo, lit_albedo, clamp(ramp.rgb, vec3(0.0), vec3(1.0)));
	// Tinted ramp (Cloth): blend cool shadow tint softly with shadow_albedo -> lit_albedo via ramp.a
	vec3 cloth_shadow = shadow_albedo * mix(vec3(0.85), clamp(ramp.rgb * 1.8, vec3(0.45), vec3(1.25)), 0.45);
	vec3 cloth_mix = mix(cloth_shadow, lit_albedo, clamp(ramp.a, 0.0, 1.0));
	return mix(sss_mix, cloth_mix, smoothstep(0.05, 0.25, shadow_edge));
}

// 3. Energy-Conserving Multi-Scatter Split-Sum IBL (Lazarov/Hill DFG + Fdez-Aguera)
vec2 ef_dfg_approx(float roughness, float ndotv) {
	vec4 r = roughness * vec4(-1.0, -0.0275, -0.572, 0.022) + vec4(1.0, 0.0425, 1.04, -0.04);
	float a004 = min(r.x * r.x, exp2(-9.28 * ndotv)) * r.x + r.y;
	return vec2(-1.04, 1.04) * a004 + r.zw;
}

vec3 ef_multiscatter_ibl(vec3 f0, float roughness, float ndotv, vec3 env_spec_col) {
	vec2 dfg = ef_dfg_approx(roughness, ndotv);
	float ess = clamp(dfg.x + dfg.y, 1e-4, 1.0);
	vec3 fms = f0 * ((1.0 - ess) / ess);
	vec3 single = f0 * dfg.x + vec3(dfg.y);
	return env_spec_col * single * (1.0 + fms);
}

// 4. GGX Distribution & Visibility for PBR-NPR Specular
float ef_ggx_d(float ndoth, float roughness) {
	float a = max(roughness * roughness, 0.002);
	float a2 = a * a;
	float d = (ndoth * ndoth) * (a2 - 1.0) + 1.0;
	return a2 / max(3.14159265 * d * d, 1e-5);
}

// 5. Highlight Oversaturation Protection (Y > 0.5)
vec3 ef_highlight_sat_protect(vec3 col, float strength) {
	if (strength <= 1e-4) {
		return col;
	}
	float Y = ef_luma(col);
	if (Y > 0.5) {
		float d = clamp(Y - 0.5, 0.0, 0.5);
		float boost = 1.0 + (d * d + d) * strength;
		return max(mix(vec3(Y), col, boost), vec3(0.0));
	}
	return col;
}

// 6. Dynamic Rain & World-Space Wetness Coupling
float ef_compute_wetness(vec3 world_pos, float mat_rain, float mat_wet_height, float mat_wet_intensity, float global_rain, float global_wet_height) {
	float rain = max(mat_rain, global_rain);
	float h_lim = max(mat_wet_height, global_wet_height);
	float height_wet = smoothstep(h_lim + 0.35, h_lim - 0.05, world_pos.y);
	return clamp(max(max(rain, mat_wet_intensity), height_wet), 0.0, 1.0);
}
