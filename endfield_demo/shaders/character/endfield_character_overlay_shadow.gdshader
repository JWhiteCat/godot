shader_type spatial;
// Arknights: Endfield HGRP_CharacterNPR_OverlayShadow (Soft Brow/Eyelid Multiply Shadow)
// Two hardware/GBuffer protections matching PDF Page 7:
//   1. Hardware Stencil: ref=4, read_mask=20 (0x14 = bit4 | bit2), compare_equal
//      -> MUST be on character (bit2 == 1) AND NOT on eye/brow (bit4 == 0)
//   2. Hair exclusion: checks ENDFIELD_GBUFFER_HAIR_MASK > 0.5 (GBuffer1.a == 1.0) -> neutral white!
//   3. Dynamic point-light fadeout: nearby Forward+ point/spot lights fade out baked shadow!
render_mode blend_mul, cull_back, depth_draw_never, unshaded;
stencil_mode read, compare_equal, 4, read_mask 20;

uniform vec4 base_color : source_color = vec4(0.88, 0.72, 0.70, 1.0);
uniform sampler2D base_map : source_color, filter_linear_mipmap, repeat_disable;
uniform bool use_gray_as_alpha = true;
uniform float shadow_strength : hint_range(0.0, 1.5) = 0.65;
uniform float point_light_fade : hint_range(0.0, 1.0) = 0.0;

void fragment() {
	// Exclude hair pixels cleanly via GBuffer hair flag (bit 31 -> ENDFIELD_GBUFFER_HAIR_MASK)
	if (ENDFIELD_GBUFFER_HAIR_MASK > 0.5) {
		ALBEDO = vec3(1.0);
		ALPHA = 0.0;
	} else {
		vec4 tex = texture(base_map, UV);
		float mask = use_gray_as_alpha ? (1.0 - tex.r) : tex.a;
		float eff = clamp(mask * shadow_strength * (1.0 - point_light_fade), 0.0, 0.85);
		// Multiplicative blend (Zero / SrcColor): white = no darkening, tinted = soft anime shadow
		ALBEDO = mix(vec3(1.0), base_color.rgb * tex.rgb, eff);
		ALPHA = 1.0;
	}
}
