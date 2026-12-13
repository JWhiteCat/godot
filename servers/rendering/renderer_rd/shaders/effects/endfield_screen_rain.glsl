#[compute]

#version 460

#VERSION_DEFINES

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(push_constant, std430) uniform PushConstants {
	ivec2 screen_size;
	float intensity;
	float time;
} pc;

layout(set = 0, binding = 0) uniform sampler2D src_color;
layout(set = 0, binding = 1, rgba16f) uniform writeonly image2D dst_color;

float hash21(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

// EndField HGRP_Rain_ScreenRainDropFX:
// Dual-layer procedural lens water droplets (sliding gravity drops + wet trails + static micro beads)
// refracting linear HDR color before Tonemapping.
vec3 rain_drop_layer(vec2 uv, float t, float scale) {
	vec2 aspect = vec2(2.0, 1.0);
	vec2 st = uv * scale * aspect;
	st.y += t * 0.22;
	vec2 id = floor(st);
	vec2 gv = fract(st) - 0.5;

	float n = hash21(id);
	t += n * 6.28318;
	float w = uv.y * 10.0;
	float x = (n - 0.5) * 0.8;
	x += (0.4 - abs(x)) * sin(3.0 * w) * pow(sin(w), 6.0) * 0.45;
	float y = -sin(t + sin(t + sin(t) * 0.5)) * 0.42;
	y -= (gv.x - x) * (gv.x - x);

	vec2 drop_pos = (gv - vec2(x, y)) / aspect;
	float drop = smoothstep(0.055, 0.025, length(drop_pos));

	vec2 trail_pos = (gv - vec2(x, t * 0.22)) / aspect;
	trail_pos.y = (fract(trail_pos.y * 8.0) - 0.5) / 8.0;
	float trail = smoothstep(0.028, 0.01, length(trail_pos));
	float fog_trail = smoothstep(-0.05, 0.05, drop_pos.y);
	fog_trail *= smoothstep(0.5, y, gv.y);
	trail *= fog_trail;
	fog_trail *= smoothstep(0.05, 0.035, abs(drop_pos.x));

	vec2 offs = drop * drop_pos + trail * trail_pos;
	return vec3(offs, max(drop, fog_trail * 0.5));
}

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(px, pc.screen_size))) {
		return;
	}

	vec2 uv = (vec2(px) + 0.5) / vec2(pc.screen_size);
	float rain = clamp(pc.intensity, 0.0, 1.0);
	if (rain <= 1e-4) {
		imageStore(dst_color, px, texelFetch(src_color, px, 0));
		return;
	}

	vec2 aspect_uv = vec2((uv.x - 0.5) * (float(pc.screen_size.x) / max(float(pc.screen_size.y), 1.0)), uv.y - 0.5);
	vec3 l1 = rain_drop_layer(aspect_uv, pc.time * 0.9, 6.0);
	vec3 l2 = rain_drop_layer(aspect_uv * 1.37 + vec2(3.1, 1.7), pc.time * 0.65, 9.0);

	// Static micro-beads on glass lens.
	vec2 b_uv = aspect_uv * 24.0;
	vec2 b_id = floor(b_uv);
	vec2 b_gv = fract(b_uv) - 0.5;
	float bn = hash21(b_id);
	vec2 b_off = b_gv - (vec2(bn, fract(bn * 34.0)) - 0.5) * 0.65;
	float static_drop = smoothstep(0.22, 0.06, length(b_off)) * smoothstep(0.35, 0.95, sin(pc.time * 0.35 + bn * 6.28) * 0.5 + 0.5) * 0.55;

	vec2 refract_uv = clamp(uv - (l1.xy * 1.6 + l2.xy * 1.1 + b_off * static_drop * 0.12) * rain, vec2(0.001), vec2(0.999));
	float wet_mask = clamp(max(max(l1.z, l2.z * 0.8), static_drop) * rain, 0.0, 1.0);

	vec4 sharp = textureLod(src_color, refract_uv, 0.0);
	// Subtle mist blur outside trails when heavy rain hits lens.
	vec2 px_sz = 1.0 / vec2(pc.screen_size);
	vec4 blur = (
		textureLod(src_color, clamp(uv + vec2( 2.0,  2.0) * px_sz, 0.0, 1.0), 0.0) +
		textureLod(src_color, clamp(uv + vec2(-2.0,  2.0) * px_sz, 0.0, 1.0), 0.0) +
		textureLod(src_color, clamp(uv + vec2( 2.0, -2.0) * px_sz, 0.0, 1.0), 0.0) +
		textureLod(src_color, clamp(uv + vec2(-2.0, -2.0) * px_sz, 0.0, 1.0), 0.0)
	) * 0.25;

	// Clear refractive droplets cut cleanly through the subtle rain mist + subtle rim highlight.
	vec3 col = mix(mix(sharp.rgb, blur.rgb, 0.22 * rain), sharp.rgb, wet_mask);
	float spec_hint = clamp(length(l1.xy + l2.xy) * 9.0, 0.0, 1.0) * rain * 0.15;
	col += vec3(spec_hint);

	imageStore(dst_color, px, vec4(col, sharp.a));
}
