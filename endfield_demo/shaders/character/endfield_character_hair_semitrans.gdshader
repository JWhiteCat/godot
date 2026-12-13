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
	float mask_w = use_hair_brow_mask ? texture(hair_brow_mask, UV).r : 1.0;
	if (use_hair_brow_mask && mask_w < 0.05) {
		discard;
	}
	ALBEDO = tex.rgb;
	ALPHA = clamp(bang_alpha * mask_w, 0.0, 0.85);
	ROUGHNESS = 0.45;
	METALLIC = 0.0;
	v_shadow_albedo = ef_eval_shadow_color(tex.rgb, false, base_map, shadow_color_brightness, shadow_color_saturation);
	EMISSION = tex.rgb * ENDFIELD_CHAR_GI * gi_intensity * 0.45;
}

void light() {
	vec3 N = normalize(NORMAL);
	vec3 L = normalize(LIGHT);
	float ndotl = dot(N, L) * 0.5 + 0.5;
	float sh = LIGHT_IS_DIRECTIONAL ? min(ATTENUATION, min(ENDFIELD_SS_SHADOW.r, ENDFIELD_SS_SHADOW.g)) : ATTENUATION;
	vec3 diff_col = ef_eval_diffuse_ramp(ALBEDO, v_shadow_albedo, ndotl * mix(0.35, 1.0, sh), use_diff_ramp, diff_ramp_map);
	DIFFUSE_LIGHT += diff_col * (LIGHT_COLOR * 0.31831) * 1.05;
}
