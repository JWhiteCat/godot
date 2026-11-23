#[compute]

#version 450

#VERSION_DEFINES

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0, std430) readonly buffer SrcVertices {
	uint data[];
} src_vertices;

layout(set = 0, binding = 1, std430) readonly buffer SrcIndices {
	uint data[];
} src_indices;

// 128 x 128 R32F world-space heightfield storing terrain surface Y (or -1e6 where empty).
layout(set = 0, binding = 2, r32f) uniform image2D heightfield_img;

layout(push_constant, std430) uniform Params {
	vec4 xform_0; // model-to-world row 0
	vec4 xform_1; // model-to-world row 1
	vec4 xform_2; // model-to-world row 2
	vec4 aabb_min_vcount; // xyz = local_aabb_min, w = uintBitsToFloat(vertex_count)
	vec4 aabb_size_icount; // xyz = local_aabb_size, w = uintBitsToFloat(index_count)
	vec4 hf_origin_size; // xy = min_xz, zw = size_xz
	uvec4 flags; // x = vert/idx flags (bit0=comp, bit1=idx16, bit2=has_idx, bit3=clear_first)
} params;

vec3 load_world_vertex(uint idx) {
	vec3 lp;
	if ((params.flags.x & 1u) != 0u) {
		uint u0 = src_vertices.data[idx * 2u + 0u];
		uint u1 = src_vertices.data[idx * 2u + 1u];
		vec3 unorm = vec3(
			float(u0 & 0xFFFFu),
			float((u0 >> 16u) & 0xFFFFu),
			float(u1 & 0xFFFFu)
		) / 65535.0;
		lp = unorm * params.aabb_size_icount.xyz + params.aabb_min_vcount.xyz;
	} else {
		uint base = idx * 3u;
		lp = vec3(
			uintBitsToFloat(src_vertices.data[base + 0u]),
			uintBitsToFloat(src_vertices.data[base + 1u]),
			uintBitsToFloat(src_vertices.data[base + 2u])
		);
	}
	return vec3(
		dot(params.xform_0.xyz, lp) + params.xform_0.w,
		dot(params.xform_1.xyz, lp) + params.xform_1.w,
		dot(params.xform_2.xyz, lp) + params.xform_2.w
	);
}

uint load_index(uint i) {
	if ((params.flags.x & 4u) == 0u) {
		return i;
	}
	if ((params.flags.x & 2u) != 0u) {
		uint word = src_indices.data[i >> 1u];
		return (i & 1u) != 0u ? (word >> 16u) : (word & 0xFFFFu);
	}
	return src_indices.data[i];
}

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (px.x >= 128 || px.y >= 128) {
		return;
	}
	vec2 uv = (vec2(px) + 0.5) / 128.0;
	vec2 xz = params.hf_origin_size.xy + uv * params.hf_origin_size.zw;

	float best_y = (params.flags.x & 8u) != 0u ? -1e6 : imageLoad(heightfield_img, px).r;
	uint vcount = floatBitsToUint(params.aabb_min_vcount.w);
	uint icount = floatBitsToUint(params.aabb_size_icount.w);
	uint total_tris = ((params.flags.x & 4u) != 0u ? icount : vcount) / 3u;
	uint step_tris = max(1u, (total_tris + 2047u) / 2048u);

	for (uint t = 0u; t < total_tris; t += step_tris) {
		uint i0 = load_index(t * 3u + 0u);
		uint i1 = load_index(t * 3u + 1u);
		uint i2 = load_index(t * 3u + 2u);
		if (i0 >= vcount || i1 >= vcount || i2 >= vcount) {
			continue;
		}
		vec3 a = load_world_vertex(i0);
		vec3 b = load_world_vertex(i1);
		vec3 c = load_world_vertex(i2);

		vec2 p0 = a.xz;
		vec2 p1 = b.xz;
		vec2 p2 = c.xz;
		vec2 mn = min(p0, min(p1, p2));
		vec2 mx = max(p0, max(p1, p2));
		if (xz.x < mn.x || xz.x > mx.x || xz.y < mn.y || xz.y > mx.y) {
			continue;
		}
		vec2 v0 = p1 - p0;
		vec2 v1 = p2 - p0;
		vec2 v2 = xz - p0;
		float denom = v0.x * v1.y - v1.x * v0.y;
		if (abs(denom) < 1e-7) {
			continue;
		}
		float inv_d = 1.0 / denom;
		float u = (v2.x * v1.y - v1.x * v2.y) * inv_d;
		float v = (v0.x * v2.y - v2.x * v0.y) * inv_d;
		if (u >= -1e-4 && v >= -1e-4 && (u + v) <= 1.0001) {
			float y = a.y + u * (b.y - a.y) + v * (c.y - a.y);
			best_y = max(best_y, y);
		}
	}

	imageStore(heightfield_img, px, vec4(best_y, 0.0, 0.0, 0.0));
}
