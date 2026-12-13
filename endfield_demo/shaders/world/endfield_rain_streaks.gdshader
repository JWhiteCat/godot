shader_type spatial;
// Arknights: Endfield HGRP_Rain_SceneEffectRain (World-Space Rain Streaks)
render_mode blend_add, cull_disabled, depth_draw_never, unshaded;

uniform vec4 rain_color : source_color = vec4(0.72, 0.80, 0.92, 0.28);
uniform float fall_speed = 11.0;
uniform float density : hint_range(0.0, 1.0) = 0.0;

float hash21(vec2 p) {
	p = fract(p * vec2(127.1, 311.7));
	p += dot(p, p + 34.5);
	return fract(p.x * p.y);
}

void fragment() {
	float rain = max(ENDFIELD_RAIN_INTENSITY, density);
	if (rain <= 0.01) {
		discard;
	}
	vec2 uv = UV * vec2(140.0, 9.0);
	uv.x += uv.y * 0.18;
	uv.y -= TIME * fall_speed;
	vec2 id = floor(uv);
	vec2 gv = fract(uv);
	float h = hash21(id);
	float streak = smoothstep(0.045, 0.0, abs(gv.x - (0.2 + 0.6 * h))) *
			smoothstep(0.0, 0.25, gv.y) * smoothstep(1.0, 0.55, gv.y);
	float alpha = streak * rain * rain_color.a * step(0.55, h);
	ALBEDO = rain_color.rgb;
	ALPHA = alpha;
}
