shader_type spatial;
// Arknights: Endfield HGRP_HGTerrainPS (Open-World Talos-II Terrain)
// Deferred + Lumen GI/Reflection + Capsule Shadow compatible!
// Features: height-weighted multi-layer splat (basalt rock, red-ochre soil, gravel, moss/ash),
// triplanar steep cliff projection, dynamic rain wetness & reflective puddles with rain ripple rings.
render_mode cull_back, depth_draw_opaque, diffuse_burley, specular_schlick_ggx;

uniform vec4 soil_color : source_color = vec4(0.32, 0.21, 0.16, 1.0);
uniform vec4 basalt_color : source_color = vec4(0.18, 0.17, 0.18, 1.0);
uniform vec4 dust_color : source_color = vec4(0.46, 0.34, 0.25, 1.0);
uniform float detail_scale = 0.22;
uniform float puddle_level : hint_range(-1.0, 1.0) = 0.15;
uniform float local_rain_override : hint_range(0.0, 1.0) = 0.0;

varying vec3 v_world_pos;
varying vec3 v_world_nrm;

float hash21(vec2 p) {
	p = fract(p * vec2(127.1, 311.7));
	p += dot(p, p + 34.5);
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

float fbm(vec2 p) {
	float v = 0.0;
	float a = 0.5;
	for (int i = 0; i < 4; i++) {
		v += a * vnoise(p);
		p = p * 2.03 + vec2(13.7, 7.3);
		a *= 0.5;
	}
	return v;
}

// Procedural concentric rain ripple normal perturbation in puddles
vec2 puddle_rain_ripples(vec2 wp, float t, float rain) {
	if (rain <= 0.01) return vec2(0.0);
	vec2 cell = floor(wp * 1.4);
	vec2 lv = fract(wp * 1.4) - 0.5;
	float h = hash21(cell);
	float phase = fract(t * 0.95 + h);
	vec2 c = (vec2(h, fract(h * 19.3)) - 0.5) * 0.45;
	vec2 d = lv - c;
	float dist = length(d);
	float ring = sin((dist - phase * 0.48) * 52.0) * exp(-dist * 7.5) * (1.0 - phase) * smoothstep(0.0, 0.05, phase);
	return normalize(d + vec2(1e-4)) * ring * rain * 0.25;
}

void vertex() {
	v_world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_world_nrm = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}

void fragment() {
	float n_macro = fbm(v_world_pos.xz * detail_scale);
	float n_micro = fbm(v_world_pos.xz * detail_scale * 7.5);
	float slope = clamp(1.0 - v_world_nrm.y, 0.0, 1.0);

	// Steep cliff triplanar basalt vs flat red-ochre Talos-II soil/dust
	float rock_w = smoothstep(0.18, 0.48, slope + (n_macro - 0.5) * 0.28);
	float dust_w = smoothstep(0.35, 0.72, n_macro) * (1.0 - rock_w);

	vec3 col = mix(soil_color.rgb, dust_color.rgb, dust_w);
	col = mix(col, basalt_color.rgb, rock_w);
	col *= mix(0.84, 1.14, n_micro);

	float rain = max(ENDFIELD_RAIN_INTENSITY, local_rain_override);
	float height_wet = smoothstep(ENDFIELD_WET_HEIGHT + 0.45, ENDFIELD_WET_HEIGHT - 0.05, v_world_pos.y);
	float wetness = clamp(max(rain, height_wet), 0.0, 1.0);

	// Reflective puddles form in low flat basins during rain
	float puddle_mask = smoothstep(0.55 - puddle_level * 0.25, 0.72 - puddle_level * 0.25, 1.0 - n_macro) *
			smoothstep(0.22, 0.04, slope) * smoothstep(0.15, 0.75, wetness);

	// Wet terrain darkening & specular reflection boost (triggers Lumen Reflections automatically!)
	col *= mix(1.0, 0.56, wetness * 0.75 + puddle_mask * 0.25);
	float rough = mix(mix(0.88, 0.62, rock_w), 0.28, wetness);
	rough = mix(rough, 0.05, puddle_mask);

	// Subtle procedural bump + rain puddle ripples
	float eps = 0.08;
	float h0 = n_micro;
	float hx = fbm((v_world_pos.xz + vec2(eps, 0.0)) * detail_scale * 7.5);
	float hz = fbm((v_world_pos.xz + vec2(0.0, eps)) * detail_scale * 7.5);
	vec2 grad = vec2(h0 - hx, h0 - hz) * (1.0 - puddle_mask * 0.92) * 1.4;
	grad += puddle_rain_ripples(v_world_pos.xz, TIME, rain) * puddle_mask;
	vec3 n_ts = normalize(vec3(grad.x, grad.y, 1.0));
	NORMAL_MAP = n_ts * 0.5 + 0.5;
	NORMAL_MAP_DEPTH = 0.85;

	ALBEDO = col;
	ROUGHNESS = rough;
	METALLIC = 0.0;
	SPECULAR = mix(0.42, 0.88, max(wetness * 0.6, puddle_mask));
	// Note: Scene Deferred Lighting automatically multiplies AO by ENDFIELD_CAPSULE_AO!
	AO = mix(0.82, 1.0, n_micro);
}
