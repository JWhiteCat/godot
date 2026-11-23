#[compute]

#version 450

#VERSION_DEFINES

layout(local_size_x = 4, local_size_y = 4, local_size_z = 4) in;

layout(set = 0, binding = 0, std430) readonly buffer SrcVertices {
	uint data[];
} src_vertices;

layout(set = 0, binding = 1, std430) readonly buffer SrcIndices {
	uint data[];
} src_indices;

// 64 x 64 x 64 R16F world-space hair/groom voxel extinction density grid.
layout(set = 0, binding = 2, r16f) uniform image3D hair_voxels;

layout(push_constant, std430) uniform Params {
	vec4 xform_0;
	vec4 xform_1;
	vec4 xform_2;
	vec4 aabb_min_vcount;
	vec4 aabb_size_icount;
	vec4 grid_min_radius; // xyz = world_min, w = strand voxel radius
	vec4 grid_size_flags; // xyz = world_size, w = uintBitsToFloat(flags)
} params;

vec3 load_world_vertex(uint idx, uint flags) {
	vec3 lp;
	if ((flags & 1u) != 0u) {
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

uint load_index(uint i, uint flags) {
	if ((flags & 4u) == 0u) {
		return i;
	}
	if ((flags & 2u) != 0u) {
		uint word = src_indices.data[i >> 1u];
		return (i & 1u) != 0u ? (word >> 16u) : (word & 0xFFFFu);
	}
	return src_indices.data[i];
}

float point_seg_dist2(vec3 p, vec3 a, vec3 b) {
	vec3 ab = b - a;
	float t = clamp(dot(p - a, ab) / max(dot(ab, ab), 1e-8), 0.0, 1.0);
	vec3 d = p - (a + ab * t);
	return dot(d, d);
}

void main() {
	ivec3 vox = ivec3(gl_GlobalInvocationID.xyz);
	if (any(greaterThanEqual(vox, ivec3(64)))) {
		return;
	}
	uint flags = floatBitsToUint(params.grid_size_flags.w);
	float density = (flags & 8u) != 0u ? 0.0 : imageLoad(hair_voxels, vox).r;

	vec3 uvw = (vec3(vox) + 0.5) / 64.0;
	vec3 wp = params.grid_min_radius.xyz + uvw * params.grid_size_flags.xyz;
	float rad = max(params.grid_min_radius.w, length(params.grid_size_flags.xyz / 64.0) * 1.15);
	float rad2 = rad * rad;

	uint vcount = floatBitsToUint(params.aabb_min_vcount.w);
	uint icount = floatBitsToUint(params.aabb_size_icount.w);
	uint total_tris = ((flags & 4u) != 0u ? icount : vcount) / 3u;
	uint step_tris = max(1u, (total_tris + 1023u) / 1024u);

	for (uint t = 0u; t < total_tris; t += step_tris) {
		uint i0 = load_index(t * 3u + 0u, flags);
		uint i1 = load_index(t * 3u + 1u, flags);
		uint i2 = load_index(t * 3u + 2u, flags);
		if (i0 >= vcount || i1 >= vcount || i2 >= vcount) {
			continue;
		}
		vec3 a = load_world_vertex(i0, flags);
		vec3 b = load_world_vertex(i1, flags);
		vec3 c = load_world_vertex(i2, flags);
		vec3 mn = min(a, min(b, c)) - vec3(rad);
		vec3 mx = max(a, max(b, c)) + vec3(rad);
		if (any(lessThan(wp, mn)) || any(greaterThan(wp, mx))) {
			continue;
		}
		float d2 = min(point_seg_dist2(wp, a, b), min(point_seg_dist2(wp, b, c), point_seg_dist2(wp, c, a)));
		vec3 ctr = (a + b + c) * 0.3333333;
		d2 = min(d2, dot(wp - ctr, wp - ctr));
		if (d2 < rad2) {
			float w = 1.0 - sqrt(d2) / rad;
			density = min(density + w * 2.5, 8.0);
		}
	}

	imageStore(hair_voxels, vox, vec4(density, 0.0, 0.0, 0.0));
}
