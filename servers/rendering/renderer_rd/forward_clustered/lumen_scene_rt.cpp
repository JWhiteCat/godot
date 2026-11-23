/**************************************************************************/
/*  lumen_scene_rt.cpp                                                    */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#include "lumen_scene_rt.h"

#include "render_forward_clustered.h"

#include "servers/rendering/renderer_rd/storage_rd/light_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/mesh_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"
#include "servers/rendering/rendering_server_globals.h"

using namespace RendererSceneRenderImplementation;

namespace {
struct UnpackPushConstant {
	float aabb_pos[3];
	uint32_t vertex_count;
	float aabb_size[3];
	uint32_t padding;
};
} // namespace

LumenSceneRT::LumenSceneRT() {
	RD *rd = RD::get_singleton();
	supported = rd && rd->has_feature(RD::SUPPORTS_RAY_QUERY) && rd->has_feature(RD::SUPPORTS_BUFFER_DEVICE_ADDRESS);

	if (supported) {
		Vector<String> modes;
		modes.push_back("");
		unpack_shader.initialize(modes);
		unpack_version = unpack_shader.version_create();
		unpack_pipeline = rd->compute_pipeline_create(unpack_shader.version_get_shader(unpack_version, 0));
	}

	instance_buffer_capacity = 64;
	instance_buffer = rd->storage_buffer_create(instance_buffer_capacity * sizeof(LumenRTInstanceGPU));

	light_buffer_capacity = 16;
	light_buffer = rd->storage_buffer_create(light_buffer_capacity * sizeof(LumenLightGPU));
}

LumenSceneRT::~LumenSceneRT() {
	RD *rd = RD::get_singleton();
	for (KeyValue<RID, StaticBLAS> &kv : static_blases) {
		_free_static_blas(kv.value);
	}
	static_blases.clear();
	for (KeyValue<RID, DynamicBLAS> &kv : dynamic_blases) {
		_free_dynamic_blas(kv.value);
	}
	dynamic_blases.clear();

	if (tlas.is_valid() && rd->acceleration_structure_is_valid(tlas)) {
		rd->free_rid(tlas);
	}
	if (dummy_blas.is_valid() && rd->acceleration_structure_is_valid(dummy_blas)) {
		rd->free_rid(dummy_blas);
	}
	if (dummy_vertex_buffer.is_valid()) {
		rd->free_rid(dummy_vertex_buffer);
	}
	if (instance_buffer.is_valid()) {
		rd->free_rid(instance_buffer);
	}
	if (light_buffer.is_valid()) {
		rd->free_rid(light_buffer);
	}
	if (unpack_version.is_valid()) {
		unpack_shader.version_free(unpack_version);
	}
}

void LumenSceneRT::_ensure_dummy_blas() {
	if (dummy_blas.is_valid() || !supported) {
		return;
	}
	RD *rd = RD::get_singleton();
	const float tri[9] = { 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f };
	BitField<RD::BufferCreationBits> flags = RD::BUFFER_CREATION_DEVICE_ADDRESS_BIT | RD::BUFFER_CREATION_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT;
	dummy_vertex_buffer = rd->vertex_buffer_create(sizeof(tri), Span<uint8_t>(reinterpret_cast<const uint8_t *>(tri), sizeof(tri)), flags);

	RD::AccelerationStructureGeometry geom;
	geom.flags = RD::ACCELERATION_STRUCTURE_GEOMETRY_OPAQUE_BIT;
	geom.vertex_buffer = dummy_vertex_buffer;
	geom.vertex_offset = 0;
	geom.vertex_stride = sizeof(float) * 3;
	geom.vertex_count = 3;
	geom.vertex_format = RD::DATA_FORMAT_R32G32B32_SFLOAT;
	dummy_blas = rd->blas_create(Span<RD::AccelerationStructureGeometry>(&geom, 1), RD::ACCELERATION_STRUCTURE_PREFER_FAST_BUILD_BIT);
	if (dummy_blas.is_valid()) {
		rd->blas_build(dummy_blas);
	}
}

void LumenSceneRT::_free_static_blas(StaticBLAS &r_entry) {
	RD *rd = RD::get_singleton();
	if (r_entry.blas.is_valid() && rd->acceleration_structure_is_valid(r_entry.blas)) {
		rd->free_rid(r_entry.blas);
	}
	r_entry.blas = RID();
	for (RID buf : r_entry.unpacked_vertex_buffers) {
		if (buf.is_valid()) {
			rd->free_rid(buf);
		}
	}
	r_entry.unpacked_vertex_buffers.clear();
}

void LumenSceneRT::_free_dynamic_blas(DynamicBLAS &r_entry) {
	RD *rd = RD::get_singleton();
	for (int i = 0; i < 2; i++) {
		if (r_entry.blas[i].is_valid() && rd->acceleration_structure_is_valid(r_entry.blas[i])) {
			rd->free_rid(r_entry.blas[i]);
		}
		r_entry.blas[i] = RID();
		r_entry.bound_buffers[i].clear();
		r_entry.last_built_change[i] = 0;
	}
}

RID LumenSceneRT::_get_or_build_static_blas(RID p_mesh, uint64_t p_frame) {
	RendererRD::MeshStorage *mesh_storage = RendererRD::MeshStorage::get_singleton();
	LocalVector<RendererRD::MeshStorage::MeshRTSurfaceInfo> surfaces;
	uint64_t version = 0;
	if (!mesh_storage->mesh_get_rt_surfaces(p_mesh, RID(), surfaces, version)) {
		return RID();
	}

	RD *rd = RD::get_singleton();
	StaticBLAS *existing = static_blases.getptr(p_mesh);
	if (existing && existing->geometry_version == version && existing->blas.is_valid() && rd->acceleration_structure_is_valid(existing->blas)) {
		existing->last_used_frame = p_frame;
		return existing->blas;
	}

	if (existing) {
		_free_static_blas(*existing);
	} else {
		static_blases.insert(p_mesh, StaticBLAS());
		existing = static_blases.getptr(p_mesh);
	}

	LocalVector<RD::AccelerationStructureGeometry> geoms;
	geoms.reserve(surfaces.size());

	BitField<RD::BufferCreationBits> unpacked_flags = RD::BUFFER_CREATION_AS_STORAGE_BIT | RD::BUFFER_CREATION_DEVICE_ADDRESS_BIT | RD::BUFFER_CREATION_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT;

	for (const RendererRD::MeshStorage::MeshRTSurfaceInfo &s : surfaces) {
		RID vb = s.vertex_buffer;
		if (s.compressed) {
			uint32_t out_bytes = s.vertex_count * sizeof(float) * 3;
			RID unpacked = rd->vertex_buffer_create(out_bytes, Vector<uint8_t>(), unpacked_flags);
			if (unpacked.is_null()) {
				continue;
			}
			existing->unpacked_vertex_buffers.push_back(unpacked);

			LocalVector<RD::Uniform> uniforms;
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, s.vertex_buffer));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, unpacked));
			RID set = UniformSetCacheRD::get_singleton()->get_cache_vec(unpack_shader.version_get_shader(unpack_version, 0), 0, uniforms);
			if (set.is_null()) {
				continue;
			}
			UnpackPushConstant pc = {};
			pc.aabb_pos[0] = s.aabb.position.x;
			pc.aabb_pos[1] = s.aabb.position.y;
			pc.aabb_pos[2] = s.aabb.position.z;
			pc.vertex_count = s.vertex_count;
			pc.aabb_size[0] = s.aabb.size.x;
			pc.aabb_size[1] = s.aabb.size.y;
			pc.aabb_size[2] = s.aabb.size.z;
			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, unpack_pipeline);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_set_push_constant(list, &pc, sizeof(pc));
			rd->compute_list_dispatch_threads(list, s.vertex_count, 1, 1);
			rd->compute_list_end();
			vb = unpacked;
		}

		RD::AccelerationStructureGeometry g;
		g.flags = RD::ACCELERATION_STRUCTURE_GEOMETRY_OPAQUE_BIT;
		g.vertex_buffer = vb;
		g.vertex_offset = 0;
		g.vertex_stride = sizeof(float) * 3;
		g.vertex_count = s.vertex_count;
		g.vertex_format = RD::DATA_FORMAT_R32G32B32_SFLOAT;
		g.index_buffer = s.index_buffer;
		g.index_offset = 0;
		g.index_count = s.index_count;
		geoms.push_back(g);
	}

	if (geoms.is_empty()) {
		return RID();
	}

	existing->blas = rd->blas_create(geoms, RD::ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT);
	existing->geometry_version = version;
	existing->last_used_frame = p_frame;
	if (existing->blas.is_valid()) {
		rd->blas_build(existing->blas);
	}
	return existing->blas;
}

RID LumenSceneRT::_get_or_build_dynamic_blas(RID p_mesh, RID p_mesh_instance, uint64_t p_frame) {
	RendererRD::MeshStorage *mesh_storage = RendererRD::MeshStorage::get_singleton();
	// Ensure skeleton / blend shape compute shader has run for this frame before building BLAS.
	mesh_storage->mesh_instance_check_for_update(p_mesh_instance);
	mesh_storage->update_mesh_instances();

	LocalVector<RendererRD::MeshStorage::MeshRTSurfaceInfo> surfaces;
	uint64_t version = 0;
	if (!mesh_storage->mesh_get_rt_surfaces(p_mesh, p_mesh_instance, surfaces, version)) {
		return RID();
	}

	DynamicBLAS *entry = dynamic_blases.getptr(p_mesh_instance);
	if (!entry) {
		dynamic_blases.insert(p_mesh_instance, DynamicBLAS());
		entry = dynamic_blases.getptr(p_mesh_instance);
	}
	if (entry->mesh_version != version) {
		_free_dynamic_blas(*entry);
		entry->mesh_version = version;
	}
	entry->last_used_frame = p_frame;

	// Find which slot (0 or 1) matches the current vertex buffers (handles motion vector double buffering).
	uint64_t max_change = 0;
	for (const RendererRD::MeshStorage::MeshRTSurfaceInfo &s : surfaces) {
		max_change = MAX(max_change, s.last_change);
	}

	RD *rd = RD::get_singleton();
	int slot = -1;
	for (int i = 0; i < 2; i++) {
		if (entry->blas[i].is_valid() && rd->acceleration_structure_is_valid(entry->blas[i]) && entry->bound_buffers[i].size() == surfaces.size()) {
			bool match = true;
			for (uint32_t s = 0; s < surfaces.size(); s++) {
				if (entry->bound_buffers[i][s] != surfaces[s].vertex_buffer) {
					match = false;
					break;
				}
			}
			if (match) {
				slot = i;
				break;
			}
		}
	}

	if (slot < 0) {
		slot = (entry->blas[0].is_null() || !rd->acceleration_structure_is_valid(entry->blas[0])) ? 0 : ((entry->blas[1].is_null() || !rd->acceleration_structure_is_valid(entry->blas[1])) ? 1 : 0);
		if (entry->blas[slot].is_valid() && rd->acceleration_structure_is_valid(entry->blas[slot])) {
			rd->free_rid(entry->blas[slot]);
		}
		entry->blas[slot] = RID();
		entry->bound_buffers[slot].clear();

		LocalVector<RD::AccelerationStructureGeometry> geoms;
		geoms.reserve(surfaces.size());
		for (const RendererRD::MeshStorage::MeshRTSurfaceInfo &s : surfaces) {
			if (s.compressed) {
				continue;
			}
			RD::AccelerationStructureGeometry g;
			g.flags = RD::ACCELERATION_STRUCTURE_GEOMETRY_OPAQUE_BIT;
			g.vertex_buffer = s.vertex_buffer;
			g.vertex_offset = 0;
			g.vertex_stride = s.vertex_stride;
			g.vertex_count = s.vertex_count;
			g.vertex_format = RD::DATA_FORMAT_R32G32B32_SFLOAT;
			g.index_buffer = s.index_buffer;
			g.index_offset = 0;
			g.index_count = s.index_count;
			geoms.push_back(g);
			entry->bound_buffers[slot].push_back(s.vertex_buffer);
		}
		if (geoms.is_empty()) {
			return RID();
		}
		entry->blas[slot] = rd->blas_create(geoms, RD::ACCELERATION_STRUCTURE_PREFER_FAST_BUILD_BIT | RD::ACCELERATION_STRUCTURE_ALLOW_UPDATE_BIT);
		entry->last_built_change[slot] = UINT64_MAX;
	}

	if (entry->blas[slot].is_valid() && entry->last_built_change[slot] != max_change) {
		rd->blas_build(entry->blas[slot]);
		entry->last_built_change[slot] = max_change;
		dynamic_updates_this_frame++;
	}

	return entry->blas[slot];
}

void LumenSceneRT::_gc_stale_blases(uint64_t p_frame) {
	constexpr uint64_t STALE_FRAMES = 120;
	LocalVector<RID> dead_static;
	for (const KeyValue<RID, StaticBLAS> &kv : static_blases) {
		if (p_frame > kv.value.last_used_frame + STALE_FRAMES) {
			dead_static.push_back(kv.key);
		}
	}
	for (RID r : dead_static) {
		StaticBLAS *e = static_blases.getptr(r);
		if (e) {
			_free_static_blas(*e);
			static_blases.erase(r);
		}
	}
	LocalVector<RID> dead_dyn;
	for (const KeyValue<RID, DynamicBLAS> &kv : dynamic_blases) {
		if (p_frame > kv.value.last_used_frame + STALE_FRAMES) {
			dead_dyn.push_back(kv.key);
		}
	}
	for (RID r : dead_dyn) {
		DynamicBLAS *e = dynamic_blases.getptr(r);
		if (e) {
			_free_dynamic_blas(*e);
			dynamic_blases.erase(r);
		}
	}
}

void LumenSceneRT::update(
		const Vector<RendererSceneRender::SurfaceCacheCandidate> &p_instances,
		const LumenSurfaceCache &p_surface_cache,
		const Vector3 &p_camera_position,
		const Vector<RID> &p_lights,
		bool p_physical_units,
		float p_exposure_normalization,
		uint64_t p_frame,
		bool p_build_hw_as) {
	RD *rd = RD::get_singleton();
	dynamic_updates_this_frame = 0;

	// 1. Update shared Lumen light SSBO.
	RendererRD::LightStorage *light_storage = RendererRD::LightStorage::get_singleton();
	Vector<RID> ordered_lights = p_lights;
	ordered_lights.sort();
	LocalVector<LumenLightGPU> lights;
	RID previous_light;
	for (RID instance : ordered_lights) {
		if (instance == previous_light) {
			continue;
		}
		previous_light = instance;
		const RID light = light_storage->light_instance_get_base_light(instance);
		const RSE::LightType type = light_storage->light_get_type(light);
		if (type == RSE::LIGHT_DIRECTIONAL && light_storage->light_directional_get_sky_mode(light) == RSE::LIGHT_DIRECTIONAL_SKY_MODE_SKY_ONLY) {
			continue;
		}
		const Transform3D transform = light_storage->light_instance_get_base_transform(instance);
		const Basis axes = transform.basis.orthonormalized();
		float energy = light_storage->light_get_param(light, RSE::LIGHT_PARAM_ENERGY);
		if (p_physical_units) {
			energy *= light_storage->light_get_param(light, RSE::LIGHT_PARAM_INTENSITY);
			if (type == RSE::LIGHT_OMNI) {
				energy /= 4.0f * Math::PI;
			} else if (type == RSE::LIGHT_SPOT) {
				energy /= Math::PI;
			} else if (type == RSE::LIGHT_AREA) {
				energy /= 2.0f * Math::PI;
			}
			energy *= p_exposure_normalization;
		} else {
			energy *= Math::PI;
		}
		if (light_storage->light_is_negative(light)) {
			energy = -energy;
		}
		const Color color = light_storage->light_get_color(light).srgb_to_linear() * energy;
		LumenLightGPU entry = {};
		entry.type = type;
		entry.layers = light_storage->light_get_cull_mask(light);
		entry.range = light_storage->light_get_param(light, RSE::LIGHT_PARAM_RANGE);
		entry.attenuation = light_storage->light_get_param(light, RSE::LIGHT_PARAM_ATTENUATION);
		entry.cosine = Math::cos(Math::deg_to_rad(light_storage->light_get_param(light, RSE::LIGHT_PARAM_SPOT_ANGLE)));
		entry.inverse_spot_attenuation = 1.0f / MAX(0.0001f, light_storage->light_get_param(light, RSE::LIGHT_PARAM_SPOT_ATTENUATION));
		for (int axis = 0; axis < 3; axis++) {
			entry.position[axis] = transform.origin[axis];
			entry.direction[axis] = -axes.get_column(2)[axis];
			entry.color[axis] = color[axis];
		}
		if (type == RSE::LIGHT_AREA) {
			const Vector2 size = light_storage->light_area_get_size(light);
			for (int axis = 0; axis < 3; axis++) {
				entry.area_x[axis] = axes.get_column(0)[axis] * size.x;
				entry.area_y[axis] = axes.get_column(1)[axis] * size.y;
			}
			entry.area_x[3] = light_storage->light_area_get_normalize_energy(light) ? 1.0f : size.x * size.y;
		}
		lights.push_back(entry);
	}
	active_light_count = lights.size();
	if (light_buffer_capacity < MAX(1u, active_light_count)) {
		if (light_buffer.is_valid()) {
			rd->free_rid(light_buffer);
		}
		light_buffer_capacity = Math::next_power_of_2(MAX(1u, active_light_count));
		light_buffer = rd->storage_buffer_create(light_buffer_capacity * sizeof(LumenLightGPU));
	}
	if (!lights.is_empty()) {
		rd->buffer_update(light_buffer, 0, lights.size() * sizeof(LumenLightGPU), lights.ptr());
	}

	// Map resident Surface Cache slots by instance RID.
	HashMap<RID, int32_t> slot_map;
	for (uint32_t i = 0; i < p_surface_cache.slots.size(); i++) {
		if (p_surface_cache.slots[i].instance.is_valid()) {
			slot_map.insert(p_surface_cache.slots[i].instance, int32_t(i));
		}
	}

	LocalVector<LumenRTInstanceGPU> gpu_instances;
	LocalVector<RD::AccelerationStructureInstance> tlas_instances;
	gpu_instances.reserve(p_instances.size());
	tlas_instances.reserve(p_instances.size());

	RendererRD::MeshStorage *mesh_storage = RendererRD::MeshStorage::get_singleton();
	for (const RendererSceneRender::SurfaceCacheCandidate &cand : p_instances) {
		const auto *geom = static_cast<const RenderForwardClustered::GeometryInstanceForwardClustered *>(cand.geometry);
		if (!geom || !geom->transformed_aabb.has_surface() || !geom->transformed_aabb.is_finite()) {
			continue;
		}
		bool has_opaque = false;
		bool has_alpha = false;
		uint32_t mat_flags = 0;
		for (auto *surf = geom->surface_caches; surf; surf = surf->next) {
			if (surf->flags & RenderForwardClustered::GeometryInstanceSurfaceDataCache::FLAG_PASS_OPAQUE) {
				has_opaque = true;
				mat_flags |= (1u << 0u);
			}
			if (surf->shader) {
				if (surf->shader->uses_alpha_pass() || geom->force_alpha < 0.99f) {
					has_alpha = true;
					mat_flags |= (1u << 5u); // GLASS / TRANSLUCENT
				}
				if (surf->shader->uses_transmittance) {
					mat_flags |= (1u << 1u); // TWO_SIDED_FOLIAGE
				}
				if (surf->shader->uses_sss) {
					mat_flags |= (1u << 4u); // SSS
				}
			}
		}
		if (!has_opaque && !has_alpha) {
			continue;
		}

		RID blas;
		if (p_build_hw_as && supported && cand.base.is_valid()) {
			if (cand.mesh_instance.is_valid()) {
				blas = _get_or_build_dynamic_blas(cand.base, cand.mesh_instance, p_frame);
			} else {
				blas = _get_or_build_static_blas(cand.base, p_frame);
			}
			if (blas.is_null()) {
				continue;
			}
		}

		const uint32_t idx = gpu_instances.size();
		const int32_t *slot_ptr = slot_map.getptr(cand.instance);
		LumenRTInstanceGPU meta = {};
		const Vector3 center = geom->transformed_aabb.get_center();
		const Vector3 extent = geom->transformed_aabb.size * 0.5f;
		meta.bounds_center[0] = center.x;
		meta.bounds_center[1] = center.y;
		meta.bounds_center[2] = center.z;
		meta.card_slot = (has_opaque && slot_ptr) ? *slot_ptr : -1;
		meta.bounds_extent[0] = extent.x;
		meta.bounds_extent[1] = extent.y;
		meta.bounds_extent[2] = extent.z;
		meta.layers = geom->layer_mask;
		meta.albedo[0] = has_alpha ? 0.92f : 0.5f;
		meta.albedo[1] = has_alpha ? 0.96f : 0.5f;
		meta.albedo[2] = has_alpha ? 0.98f : 0.5f;
		meta.metallic = 0.0f;
		meta.roughness = has_alpha ? 0.04f : 0.5f;

		// Compute local thinnest axis for exact tilted pane refraction normal.
		Vector3 thin_axis(0.0f, 0.0f, 1.0f);
		if (cand.base.is_valid()) {
			const AABB local_aabb = mesh_storage->mesh_get_aabb(cand.base);
			if (local_aabb.size.x <= local_aabb.size.y && local_aabb.size.x <= local_aabb.size.z) {
				thin_axis = Vector3(1.0f, 0.0f, 0.0f);
			} else if (local_aabb.size.y <= local_aabb.size.x && local_aabb.size.y <= local_aabb.size.z) {
				thin_axis = Vector3(0.0f, 1.0f, 0.0f);
			} else {
				thin_axis = Vector3(0.0f, 0.0f, 1.0f);
			}
		}
		meta.local_thin_axis[0] = thin_axis.x;
		meta.local_thin_axis[1] = thin_axis.y;
		meta.local_thin_axis[2] = thin_axis.z;
		meta.ior = 1.5f;

		const bool is_far_proxy = (geom->layer_mask & (1u << 19u)) != 0u;
		const float dist_to_cam = center.distance_to(p_camera_position);
		const bool is_far_eligible = is_far_proxy || dist_to_cam > 70.0f || geom->transformed_aabb.get_longest_axis_size() > 50.0f;
		if (is_far_eligible) {
			mat_flags |= (1u << 6u); // LUMEN_MAT_FLAG_FAR_FIELD
		}
		meta.material_flags = mat_flags;
		const uint64_t id = cand.instance.get_id();
		meta.instance_id_lo = uint32_t(id);
		meta.instance_id_hi = uint32_t(id >> 32);
		gpu_instances.push_back(meta);

		if (p_build_hw_as && supported) {
			RD::AccelerationStructureInstance inst;
			inst.transform = geom->transform;
			inst.id = idx;
			if (is_far_proxy) {
				// Dedicated Far-Field proxy: ONLY hit by Far-Field rays (mask 0x04), never near-field (0x01)!
				inst.mask = 0x04;
			} else if (has_opaque) {
				inst.mask = is_far_eligible ? (0x01 | 0x04) : 0x01;
			} else {
				inst.mask = 0x02;
			}
			inst.hit_sbt_range = int64_t(1) << 32;
			inst.flags = RD::ACCELERATION_STRUCTURE_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT;
			inst.blas = blas;
			tlas_instances.push_back(inst);
		}
	}

	active_instance_count = gpu_instances.size();
	if (instance_buffer_capacity < MAX(1u, active_instance_count)) {
		if (instance_buffer.is_valid()) {
			rd->free_rid(instance_buffer);
		}
		instance_buffer_capacity = Math::next_power_of_2(MAX(1u, active_instance_count));
		instance_buffer = rd->storage_buffer_create(instance_buffer_capacity * sizeof(LumenRTInstanceGPU));
	}
	if (!gpu_instances.is_empty()) {
		rd->buffer_update(instance_buffer, 0, gpu_instances.size() * sizeof(LumenRTInstanceGPU), gpu_instances.ptr());
	}

	if (p_build_hw_as && supported) {
		if (tlas_instances.is_empty()) {
			_ensure_dummy_blas();
			if (dummy_blas.is_valid()) {
				RD::AccelerationStructureInstance dummy_inst;
				dummy_inst.transform = Transform3D();
				dummy_inst.id = 0;
				dummy_inst.mask = 0x00;
				dummy_inst.hit_sbt_range = int64_t(1) << 32;
				dummy_inst.blas = dummy_blas;
				tlas_instances.push_back(dummy_inst);
			}
		}
		const uint32_t needed = MAX(64u, tlas_instances.size());
		if (tlas.is_valid() && !rd->acceleration_structure_is_valid(tlas)) {
			tlas = RID();
			tlas_capacity = 0;
		}
		if (tlas.is_null() || tlas_capacity < needed) {
			if (tlas.is_valid() && rd->acceleration_structure_is_valid(tlas)) {
				rd->free_rid(tlas);
			}
			tlas_capacity = Math::next_power_of_2(needed);
			tlas = rd->tlas_create(tlas_capacity, RD::ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT);
		}
		if (tlas.is_valid() && !tlas_instances.is_empty()) {
			rd->tlas_build(tlas, tlas_instances);
			tlas_built = true;
			tlas_build_count++;
		}
		_gc_stale_blases(p_frame);
	}
}
