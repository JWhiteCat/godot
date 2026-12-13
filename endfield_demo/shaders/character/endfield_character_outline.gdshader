shader_type spatial;
// Arknights: Endfield Lit Screen-Space Constant-Width CharacterOutline (PDF Section 5)
// - Extrudes along tangent-space baked smooth normal (packed in COLOR.xy -> z = sqrt(1 - saturate(x^2 + y^2)))
// - Real-time vertical FOV compensation from PROJECTION_MATRIX[1][1] scaled by 45 / FOV
// - Distance adaptation: saturate(FOV * clip.w * 0.04) + min 1-pixel screen clamp 1 / min(ScreenW, ScreenH)
// - Perspective-accurate _OutlineOffsetZ pushback preventing nose/lip self-intersection
// - Full Lit Shading: derives tint from albedo (_OutlineColorBrightness/_Saturation), samples
//   ENDFIELD_GBUFFER_NORMAL + ENDFIELD_CHAR_GI + ENDFIELD_SS_SHADOW + Diffuse Ramp + Point Lights!
render_mode cull_front, depth_draw_opaque, diffuse_lambert, specular_disabled, ambient_light_disabled;

#include "endfield_character_common.gdshaderinc"

uniform vec4 base_color : source_color = vec4(1.0);
uniform sampler2D base_map : source_color, filter_linear_mipmap, repeat_enable;
uniform bool use_diff_ramp = false;
uniform sampler2D diff_ramp_map : filter_linear, repeat_disable;
uniform float outline_width : hint_range(0.0, 4.0) = 0.60;
uniform float outline_offset_z : hint_range(0.0, 2.0) = 0.0;
uniform float outline_color_brightness : hint_range(0.0, 1.5) = 0.50;
uniform float outline_color_saturation : hint_range(0.0, 2.5) = 1.50;
uniform bool use_smooth_normal_color = true;
uniform float gi_intensity : hint_range(0.0, 2.0) = 0.65;

varying vec3 v_outline_tint;

void vertex() {
	// Exact EndField vs_outline_1149.txt lines 204-219:
	// Reconstruct artist-baked tangent-space smooth normal from COLOR.xy (packed TEXCOORD2 SNORM in [0..1] -> [-1..1])
	vec3 ext_normal = NORMAL;
	if (use_smooth_normal_color) {
		vec2 sxy = COLOR.xy * 2.0 - 1.0;
		float len2 = dot(sxy, sxy);
		if (len2 <= 1.05) {
			float sz = sqrt(max(1.0 - min(len2, 1.0), 0.0));
			vec3 T = normalize(TANGENT);
			vec3 N = normalize(NORMAL);
			vec3 B = normalize(BINORMAL);
			ext_normal = normalize(T * sxy.x + B * sxy.y + N * sz);
		}
	}

	// Transform vertex & smooth normal to clip space
	vec4 view_pos = MODELVIEW_MATRIX * vec4(VERTEX, 1.0);
	vec3 view_nrm = normalize((MODELVIEW_MATRIX * vec4(ext_normal, 0.0)).xyz);

	// Exact perspective Z pushback (cb2[8].y * 0.10 along view ray)
	if (outline_offset_z > 0.0001) {
		view_pos.xyz += normalize(view_pos.xyz) * (outline_offset_z * 0.06);
	}

	vec4 clip_pos = PROJECTION_MATRIX * view_pos;
	vec2 clip_nrm = (PROJECTION_MATRIX * vec4(view_nrm, 0.0)).xy;
	float nlen = length(clip_nrm);
	vec2 dir_ndc = (nlen > 1e-5) ? (clip_nrm / nlen) : vec2(0.0);

	// Exact vs_outline_1149.txt lines 235-263:
	//   r3.z = (45.0 / fov_deg) * outline_width
	//   r0.x = clamp(fov_deg * clip_pos.w * 0.04, 0.0, 1.0)
	//   offset = dir_ndc * vec2(H/W, 1.0) * r3.z * r0.x * 0.005  (DIRECT clip-space offset, NOT * clip_pos.w!)
	//   min_off = (1.0 / min(W, H)) * min(180.0 / fov_deg, max(clip_pos.w, 0.0))
	float fov_rad = 2.0 * atan(1.0 / max(abs(PROJECTION_MATRIX[1][1]), 1e-4));
	float fov_deg = degrees(fov_rad);
	float fov_scale = (45.0 / max(fov_deg, 10.0)) * outline_width;
	float dist_adapt = clamp(fov_deg * abs(clip_pos.w) * 0.04, 0.0, 1.0);

	vec2 aspect_fix = vec2(VIEWPORT_SIZE.y / max(VIEWPORT_SIZE.x, 1.0), 1.0);
	vec2 raw_off = dir_ndc * aspect_fix * fov_scale * dist_adapt * 0.005;

	float min_dim = max(min(VIEWPORT_SIZE.x, VIEWPORT_SIZE.y), 1.0);
	float min_off = (1.0 / min_dim) * min(180.0 / max(fov_deg, 10.0), max(clip_pos.w, 0.0));
	vec2 clamped_off = vec2(
		abs(raw_off.x) < min_off ? (raw_off.x >= 0.0 ? min_off : -min_off) : raw_off.x,
		abs(raw_off.y) < min_off ? (raw_off.y >= 0.0 ? min_off : -min_off) : raw_off.y
	);
	clip_pos.xy += clamped_off;

	POSITION = clip_pos;
}

void fragment() {
	vec3 col = (texture(base_map, UV) * base_color).rgb;
	// Exact ps_outline_1149.txt lines 40-43: linear luminance-preserving outline tint (cb5[8].z=0.5, .w=1.5/1.2)
	vec3 scaled = col * outline_color_brightness;
	float luma = dot(scaled, vec3(0.212673, 0.715152, 0.072175));
	v_outline_tint = max(mix(vec3(luma), scaled, outline_color_saturation), vec3(0.0));

	// Fetch scene GBuffer normal so outline lighting matches the character surface seamlessly
	NORMAL = normalize(ENDFIELD_GBUFFER_NORMAL);
	ALBEDO = v_outline_tint;
	ROUGHNESS = 0.85;
	METALLIC = 0.0;
	EMISSION = v_outline_tint * ENDFIELD_CHAR_GI * gi_intensity * 0.42;
}

void light() {
	vec3 N = normalize(ENDFIELD_GBUFFER_NORMAL);
	vec3 L = normalize(LIGHT);
	float sh = LIGHT_IS_DIRECTIONAL ? min(ATTENUATION, min(ENDFIELD_SS_SHADOW.r, ENDFIELD_SS_SHADOW.g)) : ATTENUATION;
	float ndotl = dot(N, L) * 0.5 + 0.5;
	vec3 lit = ef_eval_diffuse_ramp(v_outline_tint, v_outline_tint * 0.55, ndotl * mix(0.35, 1.0, sh), use_diff_ramp, diff_ramp_map);
	DIFFUSE_LIGHT += lit * (LIGHT_COLOR * 0.31831) * (LIGHT_IS_DIRECTIONAL ? 0.88 : ATTENUATION);
}
