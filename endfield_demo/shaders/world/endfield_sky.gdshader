shader_type sky;
// Arknights: Endfield HGRP_ProceduralSky (Talos-II Industrial Atmosphere + Cloud Band)
// Feeds Godot Sky Radiance & Lumen Sky Light directly!
uniform vec3 zenith_color : source_color = vec3(0.16, 0.24, 0.36);
uniform vec3 horizon_color : source_color = vec3(0.68, 0.46, 0.34);
uniform vec3 ground_color : source_color = vec3(0.14, 0.11, 0.10);
uniform vec3 sun_tint : source_color = vec3(1.0, 0.88, 0.72);
uniform float cloud_coverage : hint_range(0.0, 1.0) = 0.48;
uniform float storm_darken : hint_range(0.0, 1.0) = 0.0;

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
		p = p * 2.05 + vec2(9.2, 4.1);
		a *= 0.5;
	}
	return v;
}

void sky() {
	vec3 dir = normalize(EYEDIR);
	float y = dir.y;

	vec3 z_col = mix(zenith_color, vec3(0.09, 0.11, 0.14), storm_darken);
	vec3 h_col = mix(horizon_color, vec3(0.24, 0.26, 0.30), storm_darken);

	float up_t = pow(clamp(y, 0.0, 1.0), 0.55);
	vec3 sky_col = mix(h_col, z_col, up_t);
	if (y < 0.0) {
		sky_col = mix(h_col, ground_color, clamp(-y * 4.5, 0.0, 1.0));
	}

	// Mie sun scattering & crisp solar disc
	vec3 sun_dir = normalize(LIGHT0_DIRECTION);
	float sdot = max(dot(dir, sun_dir), 0.0);
	float mie = pow(sdot, 12.0) * 0.45 + pow(sdot, 256.0) * 2.2;
	sky_col += sun_tint * mie * (1.0 - storm_darken * 0.8);

	// Procedural Talos-II atmospheric cloud cards
	if (y > 0.02) {
		vec2 cuv = dir.xz / (y + 0.16) * 0.65 + vec2(TIME * 0.008, TIME * 0.004);
		float cn = fbm(cuv);
		float cmask = smoothstep(1.0 - cloud_coverage, 1.0 - cloud_coverage + 0.35, cn) * smoothstep(0.02, 0.18, y);
		vec3 cloud_lit = mix(vec3(0.32, 0.31, 0.34), mix(vec3(0.95, 0.85, 0.78), vec3(0.45, 0.48, 0.52), storm_darken), 0.4 + 0.6 * pow(sdot, 3.0));
		sky_col = mix(sky_col, cloud_lit, cmask * 0.78);
	}

	COLOR = sky_col;
}
