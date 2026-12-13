shader_type spatial;
// Arknights: Endfield Step 4: Semi-Transparent Bangs Over Brows/Eyes
// Uses Reversed-Z depth_test_greater (strictly closer than stored brow/eye depth) + AlphaBlend!
// Guarantees semi-transparent bangs ONLY render where hair is physically in front of eyes/brows,
// never bleeding through from the back of the head!
render_mode blend_mix, cull_back, depth_draw_never, depth_test_greater, diffuse_lambert, specular_schlick_ggx, ambient_light_disabled;

#include "endfield_character_common.gdshaderinc"

uniform vec4 base_color : source_color = vec4(1.0);
uniform sampler2D base_map : source_color, filter_linear_mipmap, repeat_enable;
uniform bool use_hair_brow_mask = false;
uniform sampler2D hair_brow_mask : filter_linear_mipmap, repeat_disable;
uniform float bang_alpha : hint_range(0.0, 1.0) = 0.42;
uniform bool use_diff_ramp = false;
uniform sampler2D diff_ramp_map : filter_linear, repeat_disable;
uniform float shadow_color_brightness : hint_range(0.0, 1.5) = 0.52;
uniform float shadow_color_saturation : hint_range(0.0, 2.5) = 1.25;
uniform float gi_intensity : hint_range(0.0, 2.0) = 0.65;

varying vec3 v_shadow_albedo;

void fragment() {
	vec4 tex = texture(base_map, UV) * base_color;
	// With solid opaque hair writing depth everywhere except directly over brows/eyes (stencil bit4),
	// reversed-Z depth_test_greater naturally restricts this pass ONLY to bangs physically in front of brows/eyes!
	float raw_luma = ef_luma(tex.rgb);
	vec3 lit_col = max(mix(vec3(raw_luma), tex.rgb, 0.88) + vec3(0.0, 0.012, 0.014), vec3(0.0));
	ALBEDO = lit_col;
	ALPHA = clamp(bang_alpha, 0.0, 0.85);
	ROUGHNESS = 1.0;
	METALLIC = 0.0;
	SPECULAR = 0.0;
	vec3 sh_base = lit_col * 0.44;
	v_shadow_albedo = max(mix(vec3(ef_luma(sh_base)), sh_base, 1.05), vec3(0.0));
	EMISSION = lit_col * ENDFIELD_CHAR_GI * gi_intensity * 0.32;
}

void light() {
	vec3 N = normalize(NORMAL);
	vec3 L = normalize(LIGHT);
	float ndotl = dot(N, L) * 0.5 + 0.5;
	float sh = LIGHT_IS_DIRECTIONAL ? min(ATTENUATION, min(ENDFIELD_SS_SHADOW.r, ENDFIELD_SS_SHADOW.g)) : ATTENUATION;
	vec3 diff_col = ef_eval_diffuse_ramp(ALBEDO, v_shadow_albedo, ndotl * mix(0.25, 1.0, sh), use_diff_ramp, diff_ramp_map);
	DIFFUSE_LIGHT += diff_col * (LIGHT_COLOR * 0.31831) * 0.72;
}
