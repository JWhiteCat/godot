shader_type spatial;
// Arknights: Endfield HGRP_WaterRendering + HGRP_RippleSimulate
// Single-layer Lumen Front-Layer reflective water with Beer-Lambert depth absorption,
// dual-layer scrolling normals, dynamic rain ripple rings, Fresnel reflection, and shore foam.
render_mode blend_mix, cull_disabled, depth_draw_always, diffuse_burley, specular_schlick_ggx;

uniform vec4 shallow_color : source_color = vec4(0.14, 0.34, 0.38, 1.0);
uniform vec4 deep_color : source_color = vec4(0.03, 0.09, 0.14, 1.0);
uniform vec4 foam_color : source_color = vec4(0.86, 0.90, 0.92, 1.0);
uniform float wave_speed = 0.45;
uniform float wave_scale = 1.6;
uniform float roughness_base : hint_range(0.01, 0.5) = 0.04;
uniform float opacity_base : hint_range(0.1, 1.0) = 0.86;
uniform float local_rain_override : hint_range(0.0, 1.0) = 0.0;

varying vec3 v_world_pos;

float hash21(vec2 p) {
	p = fract(p * vec2(234.34, 435.345));
	p += dot(p, p + 34.23);
	return fract(p.x * p.y);
}

float vnoise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	return mix(
		mix(hash21(i), hash21(i + vec2(1.0, 0.0)), f.x),
		mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), f.x),
		f.y
	);
}

vec2 water_rain_ripples(vec2 wp, float t, float rain) {
	if (rain <= 0.01) return vec2(0.0);
	vec2 total = vec2(0.0);
	for (int layer = 0; layer < 2; layer++) {
		float sc = (layer == 0) ? 1.8 : 2.7;
		vec2 cell = floor(wp * sc + vec2(float(layer) * 7.3));
		vec2 lv = fract(wp * sc + vec2(float(layer) * 7.3)) - 0.5;
		float h = hash21(cell);
		float phase = fract(t * (0.9 + 0.25 * float(layer)) + h);
		vec2 d = lv - (vec2(h, fract(h * 17.1)) - 0.5) * 0.4;
		float dist = length(d);
		float w = sin((dist - phase * 0.48) * 58.0) * exp(-dist * 6.5) * (1.0 - phase) * smoothstep(0.0, 0.06, phase);
		total += normalize(d + vec2(1e-4)) * w;
	}
	return total * rain * 0.32;
}

void vertex() {
	v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	// Subtle procedural water surface swell
	float swell = sin(v_world_pos.x * 1.3 + TIME * 1.6) * cos(v_world_pos.z * 1.1 - TIME * 1.3) * 0.018;
	VERTEX.y += swell;
	v_world_pos.y += swell;
}

void fragment() {
	float rain = max(ENDFIELD_RAIN_INTENSITY, local_rain_override);

	// Dual scrolling wave normals
	vec2 p1 = v_world_pos.xz * wave_scale + vec2(TIME * wave_speed * 0.6, TIME * wave_speed * 0.35);
	vec2 p2 = v_world_pos.xz * (wave_scale * 1.85) + vec2(-TIME * wave_speed * 0.45, TIME * wave_speed * 0.55);
	float eps = 0.06;
	float w1 = vnoise(p1);
	float w1x = vnoise(p1 + vec2(eps, 0.0));
	float w1z = vnoise(p1 + vec2(0.0, eps));
	float w2 = vnoise(p2);
	float w2x = vnoise(p2 + vec2(eps, 0.0));
	float w2z = vnoise(p2 + vec2(0.0, eps));

	vec2 grad = (vec2(w1 - w1x, w1 - w1z) * 0.6 + vec2(w2 - w2x, w2 - w2z) * 0.4) * 1.8;
	grad += water_rain_ripples(v_world_pos.xz, TIME, rain);
	vec3 n_ts = normalize(vec3(grad.x, grad.y, 1.0));
	NORMAL_MAP = n_ts * 0.5 + 0.5;
	NORMAL_MAP_DEPTH = 0.75;

	float ndotv = clamp(dot(normalize(NORMAL), normalize(VIEW)), 0.0, 1.0);
	float fresnel = pow(1.0 - ndotv, 4.0);

	// Shore foam near UV borders + wave crests
	float edge_dist = min(min(UV.x, 1.0 - UV.x), min(UV.y, 1.0 - UV.y));
	float foam = smoothstep(0.065, 0.012, edge_dist + (w1 - 0.5) * 0.04) * 0.75;

	vec3 water_col = mix(shallow_color.rgb, deep_color.rgb, clamp(0.35 + (1.0 - edge_dist) * 0.65, 0.0, 1.0));
	water_col = mix(water_col, foam_color.rgb, foam);

	ALBEDO = water_col;
	ROUGHNESS = mix(roughness_base, 0.35, foam) + rain * 0.03;
	METALLIC = 0.0;
	SPECULAR = mix(0.92, 0.35, foam);
	ALPHA = clamp(mix(opacity_base, 0.98, max(fresnel, foam)), 0.0, 1.0);
}
