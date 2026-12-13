#[compute]

#version 460

#VERSION_DEFINES

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(push_constant, std430) uniform PushConstants {
	ivec2 screen_size;
	uint debug_mode; // 0=GBufferNormal, 1=SSShadow, 2=CapsuleAO, 3=StencilBitfield, 4=CharShadowArray, 5=CharGI
	uint pad;
} pc;

layout(set = 0, binding = 0) uniform sampler2D deferred_normal_tex;
layout(set = 0, binding = 1) uniform usampler2D deferred_props_tex;
layout(set = 0, binding = 2) uniform sampler2D ss_shadow_tex;
layout(set = 0, binding = 3) uniform sampler2D capsule_ao_tex;
layout(set = 0, binding = 4) uniform sampler2DArray char_shadow_array;
layout(set = 0, binding = 5) uniform sampler2D char_gi_tex;
layout(set = 0, binding = 6, rgba16f) uniform writeonly image2D debug_out;

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(px, pc.screen_size))) {
		return;
	}
	vec2 uv = (vec2(px) + 0.5) / vec2(pc.screen_size);
	vec3 out_col = vec3(0.0);

	if (pc.debug_mode == 0u) {
		// GBuffer Normal + Hair/Skin Flag (matching PDF Page 3 GBuffer1 OctNormal).
		vec4 nr = texelFetch(deferred_normal_tex, px, 0);
		uvec2 props = texelFetch(deferred_props_tex, px, 0).rg;
		vec3 n_vis = nr.xyz * 0.5 + 0.5;
		bool is_hair = (props.y & (1u << 31u)) != 0u;
		out_col = is_hair ? mix(n_vis, vec3(1.0, 0.25, 0.85), 0.25) : n_vis;
	} else if (pc.debug_mode == 1u) {
		// SSShadow: R = Scene CSM, G = 64-tap Character PCSS (yellow = both lit, red = char self-shadow, green = scene shadow).
		vec2 sh = texelFetch(ss_shadow_tex, px, 0).rg;
		out_col = vec3(sh.r, sh.g, 0.0);
	} else if (pc.debug_mode == 2u) {
		// Analytic Capsule Shadow Contact AO.
		float ao = texelFetch(capsule_ao_tex, px, 0).r;
		out_col = vec3(ao);
	} else if (pc.debug_mode == 3u) {
		// Stencil & Character Bitfield visualization.
		uvec2 props = texelFetch(deferred_props_tex, px, 0).rg;
		bool is_char = (props.y & (1u << 30u)) != 0u;
		bool is_hair = (props.y & (1u << 31u)) != 0u;
		uint slot_mask = (props.y >> 12u) & 0xFu;
		if (is_hair) {
			out_col = vec3(0.95, 0.22, 0.55); // Hair bit
		} else if (is_char) {
			int slot = (slot_mask != 0u) ? findLSB(slot_mask) : 0;
			vec3 slot_colors[4] = vec3[4](
				vec3(0.15, 0.85, 0.95),
				vec3(0.25, 0.95, 0.45),
				vec3(0.95, 0.82, 0.20),
				vec3(0.95, 0.45, 0.18)
			);
			out_col = slot_colors[slot & 3];
		} else {
			out_col = vec3(0.12, 0.14, 0.18);
		}
	} else if (pc.debug_mode == 4u) {
		// 2x2 Tiled 4-Slice 1024x1024 Per-Character Shadow Array Preview.
		vec2 grid = uv * 2.0;
		int col = int(grid.x >= 1.0);
		int row = int(grid.y >= 1.0);
		int slice_idx = row * 2 + col;
		vec2 sub_uv = fract(grid);
		float d = textureLod(char_shadow_array, vec3(sub_uv, float(slice_idx)), 0.0).r;
		// Contrast-boost reversed-Z depth so silhouettes pop clearly.
		float vis = (d > 1e-5) ? (0.15 + 0.85 * pow(clamp(d, 0.0, 1.0), 0.6)) : 0.02;
		out_col = vec3(vis);
		// Thin divider border between the 4 slices.
		if (any(lessThan(sub_uv, vec2(0.004))) || any(greaterThan(sub_uv, vec2(0.996)))) {
			out_col = vec3(1.0, 0.85, 0.1);
		}
	} else {
		// Character GI / Studio Matcap buffer.
		out_col = texelFetch(char_gi_tex, px, 0).rgb;
	}

	imageStore(debug_out, px, vec4(out_col, 1.0));
}
