#[compute]

#version 450

#VERSION_DEFINES

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

layout(set = 0, binding = 0, std430) readonly buffer SrcVertices {
	uint data[];
} src_vertices;

layout(set = 0, binding = 1, std430) writeonly buffer DstVertices {
	float data[];
} dst_vertices;

layout(push_constant, std430) uniform Params {
	vec3 aabb_pos;
	uint vertex_count;
	vec3 aabb_size;
	uint padding;
} params;

void main() {
	uint idx = gl_GlobalInvocationID.x;
	if (idx >= params.vertex_count) {
		return;
	}
	uint u0 = src_vertices.data[idx * 2u + 0u];
	uint u1 = src_vertices.data[idx * 2u + 1u];
	vec3 unorm = vec3(
		float(u0 & 0xFFFFu),
		float((u0 >> 16u) & 0xFFFFu),
		float(u1 & 0xFFFFu)
	) / 65535.0;
	vec3 pos = unorm * params.aabb_size + params.aabb_pos;
	dst_vertices.data[idx * 3u + 0u] = pos.x;
	dst_vertices.data[idx * 3u + 1u] = pos.y;
	dst_vertices.data[idx * 3u + 2u] = pos.z;
}
