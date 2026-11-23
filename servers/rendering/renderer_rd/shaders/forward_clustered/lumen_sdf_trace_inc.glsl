// Software Distance Field structures and two-level (Mesh SDF + Global SDF) ray tracing helpers.
// Zero dependency on VK_KHR_ray_query or VK_KHR_acceleration_structure!

// Matches LumenSDFInstanceGPU in lumen_sdf.h (128 bytes = 8 * vec4).
struct LumenSDFInstance {
	vec4 world_to_local_0; // row 0 (xyz) + tx (w)
	vec4 world_to_local_1; // row 1 (xyz) + ty (w)
	vec4 world_to_local_2; // row 2 (xyz) + tz (w)
	vec3 local_sdf_min;
	int brick_index;       // 0..255 in 8x8x4 atlas, or -1 for box fallback
	vec3 local_sdf_inv_size;
	float min_scale;       // conservative distance scale factor local -> world
	vec3 world_aabb_min;
	uint rt_instance_index;
	vec3 world_aabb_max;
	uint flags;            // bit 0: opaque, bit 1: glass/translucent, bit 2: far_field
	vec3 local_half_extents;
	float pad0;
};

vec3 lumen_sdf_xform_point(LumenSDFInstance inst, vec3 world_p) {
	return vec3(
		dot(inst.world_to_local_0.xyz, world_p) + inst.world_to_local_0.w,
		dot(inst.world_to_local_1.xyz, world_p) + inst.world_to_local_1.w,
		dot(inst.world_to_local_2.xyz, world_p) + inst.world_to_local_2.w
	);
}

float lumen_box_sdf(vec3 p, vec3 half_ext) {
	vec3 q = abs(p) - half_ext;
	return length(max(q, vec3(0.0))) + min(max(q.x, max(q.y, q.z)), 0.0);
}

float lumen_sample_mesh_brick(int brick_index, vec3 uvw, sampler3D mesh_sdf_atlas) {
	// Clamp inside voxel centers so trilinear filtering never bleeds into neighbor bricks!
	vec3 safe_uvw = clamp(uvw, vec3(0.5 / 16.0), vec3(15.5 / 16.0));
	uint bi = uint(brick_index);
	vec3 brick_origin = vec3(float(bi & 7u), float((bi >> 3u) & 7u), float((bi >> 6u) & 3u));
	vec3 atlas_uvw = (brick_origin + safe_uvw) / vec3(8.0, 8.0, 4.0);
	return textureLod(mesh_sdf_atlas, atlas_uvw, 0.0).r;
}

float lumen_eval_instance_sdf(LumenSDFInstance inst, vec3 world_p, sampler3D mesh_sdf_atlas) {
	vec3 lp = lumen_sdf_xform_point(inst, world_p);
	if (inst.brick_index < 0) {
		return lumen_box_sdf(lp - inst.local_sdf_min, inst.local_half_extents) * inst.min_scale;
	}
	vec3 uvw = (lp - inst.local_sdf_min) * inst.local_sdf_inv_size;
	if (all(greaterThanEqual(uvw, vec3(0.0))) && all(lessThanEqual(uvw, vec3(1.0)))) {
		return lumen_sample_mesh_brick(inst.brick_index, uvw, mesh_sdf_atlas) * inst.min_scale;
	}
	// Outside brick domain: add exact Euclidean distance to brick box + boundary sample.
	vec3 brick_max = inst.local_sdf_min + 1.0 / max(inst.local_sdf_inv_size, vec3(1e-6));
	vec3 clamped_lp = clamp(lp, inst.local_sdf_min, brick_max);
	float ext_d = length(lp - clamped_lp);
	vec3 clamped_uvw = (clamped_lp - inst.local_sdf_min) * inst.local_sdf_inv_size;
	float b_d = max(lumen_sample_mesh_brick(inst.brick_index, clamped_uvw, mesh_sdf_atlas), 0.0);
	return (ext_d + b_d) * inst.min_scale;
}

bool lumen_ray_aabb_intersect(vec3 orig, vec3 inv_dir, vec3 bmin, vec3 bmax, float t_min, float t_max, out float out_t0, out float out_t1) {
	vec3 t0 = (bmin - orig) * inv_dir;
	vec3 t1 = (bmax - orig) * inv_dir;
	vec3 tmin_v = min(t0, t1);
	vec3 tmax_v = max(t0, t1);
	out_t0 = max(t_min, max(tmin_v.x, max(tmin_v.y, tmin_v.z)));
	out_t1 = min(t_max, min(tmax_v.x, min(tmax_v.y, tmax_v.z)));
	return out_t1 >= out_t0;
}

float lumen_sample_global_sdf(vec3 world_p, vec4 c0_orig_ext, vec4 c1_orig_ext, sampler3D global_sdf) {
	vec3 uvw0 = ((world_p - c0_orig_ext.xyz) / max(c0_orig_ext.w, 0.001)) * 0.5 + 0.5;
	if (all(greaterThan(uvw0, vec3(0.02))) && all(lessThan(uvw0, vec3(0.98)))) {
		return textureLod(global_sdf, vec3(uvw0.x, uvw0.y, uvw0.z * 0.5), 0.0).r;
	}
	vec3 uvw1 = ((world_p - c1_orig_ext.xyz) / max(c1_orig_ext.w, 0.001)) * 0.5 + 0.5;
	if (all(greaterThan(uvw1, vec3(0.02))) && all(lessThan(uvw1, vec3(0.98)))) {
		return textureLod(global_sdf, vec3(uvw1.x, uvw1.y, 0.5 + uvw1.z * 0.5), 0.0).r;
	}
	return 100.0;
}

#ifdef LUMEN_SOFTWARE_SDF_BINDINGS

layout(set = 0, binding = 24) uniform sampler3D lumen_mesh_sdf_atlas;
layout(set = 0, binding = 25) uniform sampler3D lumen_global_sdf;
layout(set = 0, binding = 26, std430) readonly buffer LumenSDFInstances {
	LumenSDFInstance data[];
} lumen_sdf_instances;
layout(set = 0, binding = 27, std140) uniform LumenSDFUBO {
	vec4 cascade0_origin_extent;
	vec4 cascade1_origin_extent;
	uvec4 meta; // x = instance_count, y = flags, z = brick_count, w = pad
} lumen_sdf_ubo;

vec3 lumen_sdf_estimate_normal(LumenSDFInstance inst, vec3 world_p) {
	const float eps = 0.02;
	float dx = lumen_eval_instance_sdf(inst, world_p + vec3(eps, 0.0, 0.0), lumen_mesh_sdf_atlas) -
			lumen_eval_instance_sdf(inst, world_p - vec3(eps, 0.0, 0.0), lumen_mesh_sdf_atlas);
	float dy = lumen_eval_instance_sdf(inst, world_p + vec3(0.0, eps, 0.0), lumen_mesh_sdf_atlas) -
			lumen_eval_instance_sdf(inst, world_p - vec3(0.0, eps, 0.0), lumen_mesh_sdf_atlas);
	float dz = lumen_eval_instance_sdf(inst, world_p + vec3(0.0, 0.0, eps), lumen_mesh_sdf_atlas) -
			lumen_eval_instance_sdf(inst, world_p - vec3(0.0, 0.0, eps), lumen_mesh_sdf_atlas);
	vec3 g = vec3(dx, dy, dz);
	float len = length(g);
	return len > 1e-5 ? (g / len) : vec3(0.0, 1.0, 0.0);
}

// Two-level Software SDF Ray Trace: Near-field per-instance Mesh SDFs -> Global SDF cascades.
// Zero hardware acceleration structure dependency!
bool lumen_trace_software_ray(
		vec3 origin,
		vec3 dir,
		float t_min,
		float t_max,
		bool detail_mesh_sdf,
		out float out_t,
		out uint out_rt_inst,
		out vec3 out_normal,
		out bool out_used_global) {
	out_t = t_max;
	out_rt_inst = 0u;
	out_normal = -dir;
	out_used_global = false;

	uint count = lumen_sdf_ubo.meta.x;
	if (count == 0u || (lumen_sdf_ubo.meta.y & 1u) == 0u) {
		return false;
	}

	vec3 inv_dir = 1.0 / mix(dir, vec3(1e-6), lessThan(abs(dir), vec3(1e-6)));
	float best_t = t_max;
	int best_idx = -1;

	// Stage 1: Near-field per-instance Mesh SDF detail trace (handles thin walls, overlapping & dynamic instances).
	if (detail_mesh_sdf) {
		float detail_max = min(t_max, 40.0);
		for (uint i = 0u; i < count; i++) {
			LumenSDFInstance inst = lumen_sdf_instances.data[i];
			if ((inst.flags & 1u) == 0u) {
				continue;
			}
			float t0, t1;
			if (!lumen_ray_aabb_intersect(origin, inv_dir, inst.world_aabb_min, inst.world_aabb_max, t_min, min(best_t, detail_max), t0, t1)) {
				continue;
			}
			float t = t0;
			float hit_eps = 0.015;
			for (int step = 0; step < 28 && t <= t1 && t < best_t; step++) {
				vec3 p = origin + dir * t;
				float d = lumen_eval_instance_sdf(inst, p, lumen_mesh_sdf_atlas);
				if (d <= hit_eps) {
					best_t = t;
					best_idx = int(i);
					break;
				}
				t += max(d * 0.85, 0.008);
			}
		}
		if (best_idx >= 0) {
			LumenSDFInstance hit_inst = lumen_sdf_instances.data[best_idx];
			out_t = best_t;
			out_rt_inst = hit_inst.rt_instance_index;
			out_normal = lumen_sdf_estimate_normal(hit_inst, origin + dir * best_t);
			if (dot(out_normal, -dir) < 0.0) {
				out_normal = -out_normal;
			}
			return true;
		}
	}

	// Stage 2: Global SDF cascade sphere trace (far range / fallback).
	float g_t = max(t_min, detail_mesh_sdf ? 0.15 : t_min);
	float g_max = min(t_max, 128.0);
	for (int step = 0; step < 36 && g_t < g_max; step++) {
		vec3 p = origin + dir * g_t;
		float d = lumen_sample_global_sdf(p, lumen_sdf_ubo.cascade0_origin_extent, lumen_sdf_ubo.cascade1_origin_extent, lumen_global_sdf);
		float tol = 0.04 + 0.005 * g_t;
		if (d <= tol) {
			// Match nearest instance for Surface Cache lookup.
			float min_inst_d = 1e20;
			uint closest_rt = 0u;
			int closest_sdf = -1;
			for (uint i = 0u; i < count; i++) {
				LumenSDFInstance inst = lumen_sdf_instances.data[i];
				if ((inst.flags & 1u) == 0u) {
					continue;
				}
				vec3 cl = clamp(p, inst.world_aabb_min, inst.world_aabb_max);
				float bd = length(p - cl);
				if (bd < min_inst_d) {
					min_inst_d = bd;
					closest_rt = inst.rt_instance_index;
					closest_sdf = int(i);
				}
			}
			if (closest_sdf >= 0 && min_inst_d < 2.5) {
				out_t = g_t;
				out_rt_inst = closest_rt;
				out_normal = lumen_sdf_estimate_normal(lumen_sdf_instances.data[closest_sdf], p);
				if (dot(out_normal, -dir) < 0.0) {
					out_normal = -out_normal;
				}
				out_used_global = true;
				return true;
			}
			g_t += 0.25;
			continue;
		}
		g_t += max(d * 0.9, 0.06);
	}
	return false;
}

bool lumen_trace_software_shadow(vec3 origin, vec3 dir, float max_dist) {
	float ht;
	uint inst;
	vec3 n;
	bool used_g;
	return lumen_trace_software_ray(origin, dir, 0.04, max(max_dist - 0.06, 0.04), true, ht, inst, n, used_g);
}

#endif // LUMEN_SOFTWARE_SDF_BINDINGS
