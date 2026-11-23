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

// Mesh SDF atlas: 128 x 128 x 64 R16F = 8 x 8 x 4 = 256 bricks of 16x16x16!
layout(set = 0, binding = 2, r16f) uniform writeonly image3D mesh_sdf_atlas;

layout(push_constant, std430) uniform Params {
	vec3 aabb_min;
	uint vertex_count;
	vec3 aabb_size;
	uint index_count;
	vec3 sdf_min;
	uint flags; // bit 0: compressed_verts, bit 1: is_index_16, bit 2: has_indices
	vec3 sdf_size;
	uint brick_index;
} params;

vec3 load_vertex(uint idx) {
	if ((params.flags & 1u) != 0u) {
		uint u0 = src_vertices.data[idx * 2u + 0u];
		uint u1 = src_vertices.data[idx * 2u + 1u];
		vec3 unorm = vec3(
			float(u0 & 0xFFFFu),
			float((u0 >> 16u) & 0xFFFFu),
			float(u1 & 0xFFFFu)
		) / 65535.0;
		return unorm * params.aabb_size + params.aabb_min;
	}
	uint base = idx * 3u;
	return vec3(
		uintBitsToFloat(src_vertices.data[base + 0u]),
		uintBitsToFloat(src_vertices.data[base + 1u]),
		uintBitsToFloat(src_vertices.data[base + 2u])
	);
}

uint load_index(uint i) {
	if ((params.flags & 4u) == 0u) {
		return i;
	}
	if ((params.flags & 2u) != 0u) {
		uint word = src_indices.data[i >> 1u];
		return (i & 1u) != 0u ? (word >> 16u) : (word & 0xFFFFu);
	}
	return src_indices.data[i];
}

// Exact point-to-triangle closest point & squared distance.
float point_triangle_dist2(vec3 p, vec3 a, vec3 b, vec3 c, out vec3 out_closest) {
	vec3 ab = b - a;
	vec3 ac = c - a;
	vec3 ap = p - a;
	float d1 = dot(ab, ap);
	float d2 = dot(ac, ap);
	if (d1 <= 0.0 && d2 <= 0.0) {
		out_closest = a;
		return dot(ap, ap);
	}
	vec3 bp = p - b;
	float d3 = dot(ab, bp);
	float d4 = dot(ac, bp);
	if (d3 >= 0.0 && d4 <= d3) {
		out_closest = b;
		return dot(bp, bp);
	}
	float vc = d1 * d4 - d3 * d2;
	if (vc <= 0.0 && d1 >= 0.0 && d3 <= 0.0) {
		float v = d1 / max(d1 - d3, 1e-8);
		out_closest = a + v * ab;
		vec3 diff = p - out_closest;
		return dot(diff, diff);
	}
	vec3 cp = p - c;
	float d5 = dot(ab, cp);
	float d6 = dot(ac, cp);
	if (d6 >= 0.0 && d5 <= d6) {
		out_closest = c;
		return dot(cp, cp);
	}
	float vb = d5 * d2 - d1 * d6;
	if (vb <= 0.0 && d2 >= 0.0 && d6 <= 0.0) {
		float w = d2 / max(d2 - d6, 1e-8);
		out_closest = a + w * ac;
		vec3 diff = p - out_closest;
		return dot(diff, diff);
	}
	float va = d3 * d6 - d5 * d4;
	if (va <= 0.0 && (d4 - d3) >= 0.0 && (d5 - d6) >= 0.0) {
		float w = (d4 - d3) / max((d4 - d3) + (d5 - d6), 1e-8);
		out_closest = b + w * (c - b);
		vec3 diff = p - out_closest;
		return dot(diff, diff);
	}
	float denom = 1.0 / max(va + vb + vc, 1e-8);
	float v = vb * denom;
	float w = vc * denom;
	out_closest = a + ab * v + ac * w;
	vec3 diff = p - out_closest;
	return dot(diff, diff);
}

void main() {
	ivec3 vox = ivec3(gl_GlobalInvocationID.xyz);
	if (any(greaterThanEqual(vox, ivec3(16)))) {
		return;
	}

	vec3 uvw = (vec3(vox) + 0.5) / 16.0;
	vec3 p = params.sdf_min + uvw * params.sdf_size;

	uint total_tris = ((params.flags & 4u) != 0u ? params.index_count : params.vertex_count) / 3u;
	uint step_tris = max(1u, (total_tris + 1023u) / 1024u);

	float min_d2 = 1e20;
	int hit_sign = 1;
	uint crossings = 0u;

	for (uint t = 0u; t < total_tris; t += step_tris) {
		uint i0 = load_index(t * 3u + 0u);
		uint i1 = load_index(t * 3u + 1u);
		uint i2 = load_index(t * 3u + 2u);
		if (i0 >= params.vertex_count || i1 >= params.vertex_count || i2 >= params.vertex_count) {
			continue;
		}
		vec3 a = load_vertex(i0);
		vec3 b = load_vertex(i1);
		vec3 c = load_vertex(i2);
		vec3 tri_n = cross(b - a, c - a);
		if (dot(tri_n, tri_n) < 1e-12) {
			continue;
		}
		vec3 closest;
		float d2 = point_triangle_dist2(p, a, b, c, closest);
		if (d2 < min_d2) {
			min_d2 = d2;
			// Godot uses CW front-facing or CCW depending on winding; check closest face normal AND parity.
			hit_sign = dot(p - closest, tri_n) >= 0.0 ? 1 : -1;
		}

		// Ray-triangle parity along +X (slightly perturbed to avoid edge hits) for watertight inside/outside sign.
		vec3 d_ray = vec3(1.0, 0.000137, 0.000271);
		vec3 e1 = b - a;
		vec3 e2 = c - a;
		vec3 h = cross(d_ray, e2);
		float det = dot(e1, h);
		if (abs(det) > 1e-8) {
			float inv_det = 1.0 / det;
			vec3 s = p - a;
			float u = inv_det * dot(s, h);
			if (u >= 0.0 && u <= 1.0) {
				vec3 q = cross(s, e1);
				float v = inv_det * dot(d_ray, q);
				if (v >= 0.0 && u + v <= 1.0) {
					float t_hit = inv_det * dot(e2, q);
					if (t_hit > 0.0) {
						crossings++;
					}
				}
			}
		}
	}

	float dist = sqrt(min_d2);
	// Inside if odd number of ray crossings (for closed meshes when step_tris == 1).
	float signed_dist = (step_tris == 1u) ? (((crossings & 1u) != 0u) ? -dist : dist) : (float(hit_sign) * dist);

	// Pack brick into 8 x 8 x 4 grid of 16^3 bricks -> 128 x 128 x 64 3D image.
	uint bx = params.brick_index & 7u;
	uint by = (params.brick_index >> 3u) & 7u;
	uint bz = (params.brick_index >> 6u) & 3u;
	ivec3 atlas_coord = ivec3(int(bx) * 16, int(by) * 16, int(bz) * 16) + vox;
	imageStore(mesh_sdf_atlas, atlas_coord, vec4(signed_dist, 0.0, 0.0, 0.0));
}
