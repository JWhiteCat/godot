shader_type spatial;
// Arknights: Endfield Weapon Magma Flame VFX Overlay (EID 1426 & EID 1435 from frame2697.rdc)
render_mode blend_add, cull_disabled, depth_draw_never, unshaded;

uniform sampler2D fire_tex : source_color, filter_linear_mipmap, repeat_enable;
uniform sampler2D mask_tex : filter_linear_mipmap, repeat_disable;
uniform sampler2D noise_tex : source_color, filter_linear_mipmap, repeat_enable;
uniform vec4 core_color : source_color = vec4(1.0, 0.24, 0.02, 1.0);
uniform vec4 outer_color : source_color = vec4(1.0, 0.06, 0.01, 1.0);
uniform float intensity : hint_range(0.0, 8.0) = 3.2;
uniform float scroll_speed : hint_range(0.0, 2.0) = 0.20;

void fragment() {
	float m = texture(mask_tex, UV).r;
	if (m < 0.015) {
		discard;
	}
	vec2 fuv = UV * vec2(1.4, 1.0) + vec2(-TIME * scroll_speed, 0.0);
	vec3 fire = texture(fire_tex, fuv).rgb;
	vec3 noise = texture(noise_tex, UV * 1.8 + vec2(-TIME * scroll_speed * 0.6, 0.15)).rgb;
	float m_wide = pow(m, 0.68);
	float heat = clamp(m_wide * (0.65 + 0.75 * max(fire.r, noise.r)), 0.0, 1.0);
	vec3 col = mix(outer_color.rgb, core_color.rgb, smoothstep(0.38, 0.92, heat)) * heat * intensity;
	// Hot orange-gold core only at very peak center
	col += vec3(1.0, 0.48, 0.12) * smoothstep(0.84, 1.0, heat) * 0.65;
	ALBEDO = col;
	ALPHA = clamp(m_wide * 1.15, 0.0, 1.0);
}
