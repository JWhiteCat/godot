shader_type spatial;
// Arknights: Endfield Translucent Skirt Overlay (EID 1391 cloth_05_trans from frame2697.rdc)
// Uses alpha blending + double-sided culling + EndField 64-tap self-shadow so the outer black
// skirt shadows the inner pleated translucent chiffon cleanly without glowing neon pink.
render_mode blend_mix, cull_disabled, depth_draw_never, diffuse_lambert, specular_schlick_ggx, ambient_light_disabled;

#include "endfield_character_common.gdshaderinc"

uniform sampler2D base_map : source_color, filter_linear_mipmap, repeat_enable;
uniform sampler2D bump_map : hint_normal, filter_linear_mipmap, repeat_enable;
uniform bool use_bump_map = false;
uniform vec4 tint_color : source_color = vec4(0.45, 0.36, 0.44, 0.56);
uniform float gi_intensity : hint_range(0.0, 2.0) = 0.55;

void fragment() {
	vec4 tex = texture(base_map, UV);
	vec3 col = tex.rgb * tint_color.rgb;
	if (use_bump_map) {
		NORMAL_MAP = texture(bump_map, UV).rgb;
		NORMAL_MAP_DEPTH = 0.8;
	}
	float sh = mix(0.18, 1.0, ENDFIELD_SS_SHADOW.g);
	ALBEDO = col;
	ROUGHNESS = 0.58;
	METALLIC = 0.02;
	SPECULAR = 0.35;
	ALPHA = clamp(tex.a * tint_color.a, 0.0, 1.0);
	EMISSION = col * ENDFIELD_CHAR_GI * gi_intensity * 0.12 * sh;
}

void light() {
	vec3 N = normalize(NORMAL);
	vec3 L = normalize(LIGHT);
	float ndotl = LIGHT_IS_DIRECTIONAL ? (dot(N, L) * 0.5 + 0.5) : max(dot(N, L), 0.0);
	float sh = LIGHT_IS_DIRECTIONAL ? min(ATTENUATION, min(ENDFIELD_SS_SHADOW.r, ENDFIELD_SS_SHADOW.g)) : ATTENUATION;
	DIFFUSE_LIGHT += ALBEDO * ndotl * mix(0.14, 1.0, sh) * (LIGHT_COLOR * 0.31831) * (LIGHT_IS_DIRECTIONAL ? 0.42 : 0.25);
}
