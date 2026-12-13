shader_type spatial;
// Arknights: Endfield HGRP_Foliage_Grass
// Implements _BendNormalUpward, stylized wind sway, interactive character trampling bend,
// subsurface translucency (_SubsurfaceIntensity), and rain wetness darkening.
render_mode cull_disabled, depth_draw_opaque, diffuse_burley, specular_schlick_ggx;

uniform vec4 root_color : source_color = vec4(0.14, 0.16, 0.09, 1.0);
uniform vec4 tip_color : source_color = vec4(0.42, 0.44, 0.22, 1.0);
uniform float bend_normal_upward : hint_range(0.0, 1.0) = 0.75;
uniform float subsurface_intensity : hint_range(0.0, 2.0) = 0.65;
uniform float wind_strength : hint_range(0.0, 1.0) = 0.22;
uniform float wind_speed = 2.2;
uniform vec3 player_world_pos = vec3(0.0, -100.0, 0.0);
uniform float interact_radius = 1.1;

varying float v_height_t;

void vertex() {
	v_height_t = clamp(1.0 - UV.y, 0.0, 1.0);
	vec3 wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;

	// Stylized traveling wind wave
	float wind = sin(TIME * wind_speed + wp.x * 0.75 + wp.z * 0.55) * 0.6 +
			cos(TIME * wind_speed * 1.7 + wp.z * 1.2) * 0.4;
	float sway = v_height_t * v_height_t * wind_strength;
	VERTEX.x += wind * sway;
	VERTEX.z += wind * 0.6 * sway;

	// Interactive character bend away from squad member feet
	vec2 to_grass = wp.xz - player_world_pos.xz;
	float dist = length(to_grass);
	if (dist < interact_radius && abs(wp.y - player_world_pos.y) < 1.5) {
		float push = (1.0 - dist / interact_radius) * v_height_t * 0.45;
		vec2 dir = to_grass / max(dist, 0.001);
		VERTEX.x += dir.x * push;
		VERTEX.z += dir.y * push;
		VERTEX.y -= push * 0.45;
	}

	// _BendNormalUpward: align grass normals toward terrain up for clean seamless anime lighting
	NORMAL = normalize(mix(NORMAL, vec3(0.0, 1.0, 0.0), bend_normal_upward));
}

void fragment() {
	float rain = ENDFIELD_RAIN_INTENSITY;
	vec3 col = mix(root_color.rgb, tip_color.rgb, pow(v_height_t, 0.85));
	col *= mix(1.0, 0.72, rain);
	ALBEDO = col;
	ROUGHNESS = mix(0.68, 0.28, rain);
	METALLIC = 0.0;
	AO = mix(0.45, 1.0, v_height_t);
	BACKLIGHT = tip_color.rgb * subsurface_intensity * v_height_t;
}
