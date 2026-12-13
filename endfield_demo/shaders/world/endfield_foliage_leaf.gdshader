shader_type spatial;
// Arknights: Endfield HGRP_Foliage_Leaf
// Implements _ClusteredNormal (spherized stylized canopy normal), backface scattering &
// transmission (_SubsurfaceIntensity / _Transmission), wind flutter, and rain gloss.
render_mode cull_disabled, depth_draw_opaque, diffuse_burley, specular_schlick_ggx;

uniform vec4 base_color : source_color = vec4(0.28, 0.34, 0.20, 1.0);
uniform vec4 shadow_tint : source_color = vec4(0.11, 0.14, 0.11, 1.0);
uniform float clustered_normal_strength : hint_range(0.0, 1.0) = 0.7;
uniform float subsurface_intensity : hint_range(0.0, 2.0) = 0.75;
uniform float wind_flutter : hint_range(0.0, 0.3) = 0.06;

varying float v_canopy_up;

void vertex() {
	vec3 wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	float flutter = sin(TIME * 2.8 + wp.x * 2.1 + wp.y * 1.7 + wp.z * 2.3) * wind_flutter;
	VERTEX += NORMAL * flutter;

	// _ClusteredNormal: blend local leaf normal with radial sphere normal from canopy center
	vec3 radial = normalize(VERTEX + vec3(0.0, 0.25, 0.0));
	NORMAL = normalize(mix(NORMAL, radial, clustered_normal_strength));
	v_canopy_up = clamp(radial.y * 0.5 + 0.5, 0.0, 1.0);
}

void fragment() {
	float rain = ENDFIELD_RAIN_INTENSITY;
	vec3 col = mix(shadow_tint.rgb, base_color.rgb, 0.35 + 0.65 * v_canopy_up);
	col *= mix(1.0, 0.74, rain);
	ALBEDO = col;
	ROUGHNESS = mix(0.62, 0.24, rain);
	METALLIC = 0.0;
	BACKLIGHT = base_color.rgb * subsurface_intensity * (0.5 + 0.5 * v_canopy_up);
}
