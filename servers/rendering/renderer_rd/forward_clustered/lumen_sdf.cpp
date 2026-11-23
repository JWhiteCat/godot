/**************************************************************************/
/*  lumen_sdf.cpp                                                         */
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

#include "lumen_sdf.h"

#include "render_forward_clustered.h"

#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/mesh_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"

using namespace RendererSceneRenderImplementation;

namespace {

struct MeshSDFPushConstant {
	float aabb_min[3];
	uint32_t vertex_count;
	float aabb_size[3];
	uint32_t index_count;
	float sdf_min[3];
	uint32_t flags;
	float sdf_size[3];
	uint32_t brick_index;
};
static_assert(sizeof(MeshSDFPushConstant) == 64);

struct GlobalSDFPushConstant {
	float cascade0_origin_extent[4];
	float cascade1_origin_extent[4];
	uint32_t instance_count;
	uint32_t pad0;
	uint32_t pad1;
	uint32_t pad2;
};
static_assert(sizeof(GlobalSDFPushConstant) == 48);

struct HeightfieldPushConstant {
	float xform_0[4];
	float xform_1[4];
	float xform_2[4];
	float aabb_min[3];
	uint32_t vertex_count;
	float aabb_size[3];
	uint32_t index_count;
	float hf_origin_size[4];
	uint32_t flags[4];
};
static_assert(sizeof(HeightfieldPushConstant) == 112);

struct HairVoxelPushConstant {
	float xform_0[4];
	float xform_1[4];
	float xform_2[4];
	float aabb_min[3];
	uint32_t vertex_count;
	float aabb_size[3];
	uint32_t index_count;
	float grid_min_radius[4];
	float grid_size[3];
	uint32_t flags;
};
static_assert(sizeof(HairVoxelPushConstant) == 112);

} // namespace

LumenSDF::LumenSDF() {
	RD *rd = RD::get_singleton();

	Vector<String> modes;
	modes.push_back("");
	mesh_sdf_shader.initialize(modes);
	mesh_sdf_version = mesh_sdf_shader.version_create();
	mesh_sdf_pipeline = rd->compute_pipeline_create(mesh_sdf_shader.version_get_shader(mesh_sdf_version, 0));

	global_sdf_shader.initialize(modes);
	global_sdf_version = global_sdf_shader.version_create();
	global_sdf_pipeline = rd->compute_pipeline_create(global_sdf_shader.version_get_shader(global_sdf_version, 0));

	heightfield_shader.initialize(modes);
	heightfield_version = heightfield_shader.version_create();
	heightfield_pipeline = rd->compute_pipeline_create(heightfield_shader.version_get_shader(heightfield_version, 0));

	hair_voxel_shader.initialize(modes);
	hair_voxel_version = hair_voxel_shader.version_create();
	hair_voxel_pipeline = rd->compute_pipeline_create(hair_voxel_shader.version_get_shader(hair_voxel_version, 0));

	sdf_vis_shader.initialize(modes);
	sdf_vis_version = sdf_vis_shader.version_create();
	sdf_vis_pipeline = rd->compute_pipeline_create(sdf_vis_shader.version_get_shader(sdf_vis_version, 0));

	{
		RD::TextureFormat tf;
		tf.texture_type = RD::TEXTURE_TYPE_3D;
		tf.format = RD::DATA_FORMAT_R16_SFLOAT;
		tf.width = 128;
		tf.height = 128;
		tf.depth = 64;
		tf.mipmaps = 1;
		tf.array_layers = 1;
		tf.samples = RD::TEXTURE_SAMPLES_1;
		tf.usage_bits = RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT;
		mesh_sdf_atlas = rd->texture_create(tf, RD::TextureView());
	}
	{
		RD::TextureFormat tf;
		tf.texture_type = RD::TEXTURE_TYPE_3D;
		tf.format = RD::DATA_FORMAT_R16_SFLOAT;
		tf.width = 64;
		tf.height = 64;
		tf.depth = 128;
		tf.mipmaps = 1;
		tf.array_layers = 1;
		tf.samples = RD::TEXTURE_SAMPLES_1;
		tf.usage_bits = RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT;
		global_sdf = rd->texture_create(tf, RD::TextureView());
	}
	{
		RD::TextureFormat tf;
		tf.texture_type = RD::TEXTURE_TYPE_2D;
		tf.format = RD::DATA_FORMAT_R32_SFLOAT;
		tf.width = 128;
		tf.height = 128;
		tf.depth = 1;
		tf.mipmaps = 1;
		tf.array_layers = 1;
		tf.samples = RD::TEXTURE_SAMPLES_1;
		tf.usage_bits = RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT | RD::TEXTURE_USAGE_CAN_COPY_TO_BIT;
		heightfield_tex = rd->texture_create(tf, RD::TextureView());
		rd->texture_clear(heightfield_tex, Color(-1e6f, 0, 0, 0), 0, 1, 0, 1);
	}
	{
		RD::TextureFormat tf;
		tf.texture_type = RD::TEXTURE_TYPE_3D;
		tf.format = RD::DATA_FORMAT_R16_SFLOAT;
		tf.width = 64;
		tf.height = 64;
		tf.depth = 64;
		tf.mipmaps = 1;
		tf.array_layers = 1;
		tf.samples = RD::TEXTURE_SAMPLES_1;
		tf.usage_bits = RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT | RD::TEXTURE_USAGE_CAN_COPY_TO_BIT;
		hair_voxel_tex = rd->texture_create(tf, RD::TextureView());
		rd->texture_clear(hair_voxel_tex, Color(0, 0, 0, 0), 0, 1, 0, 1);
	}

	instance_buffer_capacity = 64;
	instance_buffer = rd->storage_buffer_create(instance_buffer_capacity * sizeof(LumenSDFInstanceGPU));
	sdf_ubo = rd->uniform_buffer_create(sizeof(LumenSDFUBOData));
	dummy_storage_buffer = rd->storage_buffer_create(16);
	bricks.resize(MAX_BRICKS);
}

LumenSDF::~LumenSDF() {
	RD *rd = RD::get_singleton();
	if (mesh_sdf_atlas.is_valid()) {
		rd->free_rid(mesh_sdf_atlas);
	}
	if (global_sdf.is_valid()) {
		rd->free_rid(global_sdf);
	}
	if (heightfield_tex.is_valid()) {
		rd->free_rid(heightfield_tex);
	}
	if (hair_voxel_tex.is_valid()) {
		rd->free_rid(hair_voxel_tex);
	}
	if (instance_buffer.is_valid()) {
		rd->free_rid(instance_buffer);
	}
	if (sdf_ubo.is_valid()) {
		rd->free_rid(sdf_ubo);
	}
	if (dummy_storage_buffer.is_valid()) {
		rd->free_rid(dummy_storage_buffer);
	}
	mesh_sdf_shader.version_free(mesh_sdf_version);
	global_sdf_shader.version_free(global_sdf_version);
	heightfield_shader.version_free(heightfield_version);
	hair_voxel_shader.version_free(hair_voxel_version);
	sdf_vis_shader.version_free(sdf_vis_version);
}

int32_t LumenSDF::_acquire_and_build_brick(RID p_mesh, RID p_mesh_instance, const AABB &p_dynamic_local_aabb, uint64_t p_frame, uint32_t &r_builds_left, Vector3 &r_sdf_min, Vector3 &r_sdf_size) {
	RendererRD::MeshStorage *mesh_storage = RendererRD::MeshStorage::get_singleton();
	if (p_mesh_instance.is_valid()) {
		mesh_storage->mesh_instance_check_for_update(p_mesh_instance);
		mesh_storage->update_mesh_instances();
	}

	LocalVector<RendererRD::MeshStorage::MeshRTSurfaceInfo> surfaces;
	uint64_t version = 0;
	if (!mesh_storage->mesh_get_rt_surfaces(p_mesh, p_mesh_instance, surfaces, version) || surfaces.is_empty()) {
		return -1;
	}

	const RendererRD::MeshStorage::MeshRTSurfaceInfo &s = surfaces[0];
	const RID key = p_mesh_instance.is_valid() ? p_mesh_instance : p_mesh;
	const uint64_t change = p_mesh_instance.is_valid() ? s.last_change : 0;

	uint32_t *existing_idx = key_to_brick.getptr(key);
	if (existing_idx) {
		BrickSlot &slot = bricks[*existing_idx];
		slot.last_used_frame = p_frame;
		const bool up_to_date = slot.valid && slot.version == version && (!slot.is_dynamic || slot.last_change == change);
		if (up_to_date) {
			r_sdf_min = slot.sdf_min;
			r_sdf_size = slot.sdf_size;
			return int32_t(*existing_idx);
		}
		if (r_builds_left == 0) {
			if (slot.valid) {
				r_sdf_min = slot.sdf_min;
				r_sdf_size = slot.sdf_size;
				return int32_t(*existing_idx);
			}
			return -1;
		}
	} else {
		if (r_builds_left == 0) {
			return -1;
		}
		// Find free or LRU brick slot.
		uint32_t chosen = 0;
		uint64_t oldest_frame = UINT64_MAX;
		for (uint32_t i = 0; i < MAX_BRICKS; i++) {
			if (!bricks[i].valid) {
				chosen = i;
				break;
			}
			if (bricks[i].last_used_frame < oldest_frame) {
				oldest_frame = bricks[i].last_used_frame;
				chosen = i;
			}
		}
		if (bricks[chosen].valid && bricks[chosen].key.is_valid()) {
			key_to_brick.erase(bricks[chosen].key);
		}
		key_to_brick.insert(key, chosen);
		existing_idx = key_to_brick.getptr(key);
	}

	const uint32_t brick_idx = *existing_idx;
	BrickSlot &slot = bricks[brick_idx];

	// Compute padded local SDF domain (1-voxel margin on each side so thin walls & edges sample cleanly).
	AABB local_aabb = s.aabb;
	if (p_mesh_instance.is_valid() && p_dynamic_local_aabb.has_surface() && p_dynamic_local_aabb.is_finite()) {
		local_aabb = p_dynamic_local_aabb;
	} else if (!local_aabb.has_surface() || !local_aabb.is_finite()) {
		local_aabb = mesh_storage->mesh_get_aabb(p_mesh);
	}
	Vector3 ext = local_aabb.size;
	Vector3 pad(MAX(ext.x * 0.12f, 0.04f), MAX(ext.y * 0.12f, 0.04f), MAX(ext.z * 0.12f, 0.04f));
	Vector3 sdf_min = local_aabb.position - pad;
	Vector3 sdf_size = ext + pad * 2.0f;

	RD *rd = RD::get_singleton();
	LocalVector<RD::Uniform> uniforms;
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, s.vertex_buffer));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, s.index_buffer.is_valid() ? s.index_buffer : dummy_storage_buffer));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 2, mesh_sdf_atlas));
	RID set = UniformSetCacheRD::get_singleton()->get_cache_vec(mesh_sdf_shader.version_get_shader(mesh_sdf_version, 0), 0, uniforms);
	if (set.is_null()) {
		return -1;
	}

	MeshSDFPushConstant pc = {};
	pc.aabb_min[0] = local_aabb.position.x;
	pc.aabb_min[1] = local_aabb.position.y;
	pc.aabb_min[2] = local_aabb.position.z;
	pc.vertex_count = s.vertex_count;
	pc.aabb_size[0] = local_aabb.size.x;
	pc.aabb_size[1] = local_aabb.size.y;
	pc.aabb_size[2] = local_aabb.size.z;
	pc.index_count = s.index_count;
	pc.sdf_min[0] = sdf_min.x;
	pc.sdf_min[1] = sdf_min.y;
	pc.sdf_min[2] = sdf_min.z;
	pc.flags = (s.compressed ? 1u : 0u) | (s.is_index_16 ? 2u : 0u) | (s.index_buffer.is_valid() && s.index_count > 0 ? 4u : 0u);
	pc.sdf_size[0] = sdf_size.x;
	pc.sdf_size[1] = sdf_size.y;
	pc.sdf_size[2] = sdf_size.z;
	pc.brick_index = brick_idx;

	RD::ComputeListID list = rd->compute_list_begin();
	rd->compute_list_bind_compute_pipeline(list, mesh_sdf_pipeline);
	rd->compute_list_bind_uniform_set(list, set, 0);
	rd->compute_list_set_push_constant(list, &pc, sizeof(pc));
	rd->compute_list_dispatch(list, 4, 4, 4); // 16 x 16 x 16
	rd->compute_list_end();

	slot.key = key;
	slot.is_dynamic = p_mesh_instance.is_valid();
	slot.version = version;
	slot.last_change = change;
	slot.last_used_frame = p_frame;
	slot.sdf_min = sdf_min;
	slot.sdf_size = sdf_size;
	slot.valid = true;

	r_builds_left--;
	r_sdf_min = sdf_min;
	r_sdf_size = sdf_size;
	return int32_t(brick_idx);
}

void LumenSDF::update(
		const Ref<RenderSceneBuffersRD> &p_buffers,
		const Vector<RendererSceneRender::SurfaceCacheCandidate> &p_instances,
		const Vector3 &p_camera_position,
		uint64_t p_frame,
		bool p_build_sdf,
		bool p_build_heightfield) {
	RD *rd = RD::get_singleton();
	RendererRD::MeshStorage *mesh_storage = RendererRD::MeshStorage::get_singleton();

	// Collect optional Heightfield (layer 18 = bit 17) and Hair/Groom Voxel (layer 19 = bit 18) candidates.
	struct AuxCandidate {
		const RendererSceneRender::SurfaceCacheCandidate *cand;
		const RenderForwardClustered::GeometryInstanceForwardClustered *geom;
		uint32_t rt_idx;
	};
	LocalVector<AuxCandidate> hf_cands;
	LocalVector<AuxCandidate> hair_cands;

	LocalVector<LumenSDFInstanceGPU> gpu_instances;
	if (p_build_sdf) {
		rd->draw_command_begin_label("Lumen Software SDF Update");
		gpu_instances.reserve(p_instances.size());
	}
	uint32_t builds_left = MAX_BUILDS_PER_FRAME;
	uint32_t rt_idx = 0;

	for (const RendererSceneRender::SurfaceCacheCandidate &cand : p_instances) {
		const auto *geom = static_cast<const RenderForwardClustered::GeometryInstanceForwardClustered *>(cand.geometry);
		if (!geom || !geom->transformed_aabb.has_surface() || !geom->transformed_aabb.is_finite()) {
			continue;
		}
		bool has_opaque = false;
		bool has_alpha = false;
		for (auto *surf = geom->surface_caches; surf; surf = surf->next) {
			if (surf->flags & RenderForwardClustered::GeometryInstanceSurfaceDataCache::FLAG_PASS_OPAQUE) {
				has_opaque = true;
			}
			if (surf->shader && (surf->shader->uses_alpha_pass() || geom->force_alpha < 0.99f)) {
				has_alpha = true;
			}
		}
		if (!has_opaque && !has_alpha) {
			continue;
		}
		const uint32_t my_rt_idx = rt_idx++;

		if (p_build_heightfield && has_opaque && cand.base.is_valid() && ((geom->layer_mask & (1u << 17u)) != 0u)) {
			hf_cands.push_back({ &cand, geom, my_rt_idx });
		}
		if (cand.base.is_valid() && ((geom->layer_mask & (1u << 18u)) != 0u)) {
			hair_cands.push_back({ &cand, geom, my_rt_idx });
		}

		if (!p_build_sdf) {
			continue;
		}
		// Exclude heightfield-only terrain from Mesh SDF bricks when heightfield tracing is active, so heightfield A/B is cleanly isolated.
		if (p_build_heightfield && ((geom->layer_mask & (1u << 17u)) != 0u)) {
			continue;
		}

		const Transform3D inv_xform = geom->transform.affine_inverse();
		const Vector3 sx = geom->transform.basis.get_column(0);
		const Vector3 sy = geom->transform.basis.get_column(1);
		const Vector3 sz = geom->transform.basis.get_column(2);
		const float min_scale = MAX(0.001f, MIN(sx.length(), MIN(sy.length(), sz.length())));

		AABB local_aabb = cand.base.is_valid() ? mesh_storage->mesh_get_aabb(cand.base) : AABB(Vector3(-0.5, -0.5, -0.5), Vector3(1, 1, 1));
		AABB dyn_local_aabb = inv_xform.xform(geom->transformed_aabb);
		Vector3 sdf_min = local_aabb.get_center();
		Vector3 sdf_size = local_aabb.size;
		int32_t brick = -1;
		if (has_opaque && cand.base.is_valid()) {
			brick = _acquire_and_build_brick(cand.base, cand.mesh_instance, dyn_local_aabb, p_frame, builds_left, sdf_min, sdf_size);
		}
		Vector3 half_ext = local_aabb.size * 0.5f;

		LumenSDFInstanceGPU inst = {};
		inst.world_to_local_0[0] = inv_xform.basis.rows[0][0];
		inst.world_to_local_0[1] = inv_xform.basis.rows[0][1];
		inst.world_to_local_0[2] = inv_xform.basis.rows[0][2];
		inst.world_to_local_0[3] = inv_xform.origin.x;

		inst.world_to_local_1[0] = inv_xform.basis.rows[1][0];
		inst.world_to_local_1[1] = inv_xform.basis.rows[1][1];
		inst.world_to_local_1[2] = inv_xform.basis.rows[1][2];
		inst.world_to_local_1[3] = inv_xform.origin.y;

		inst.world_to_local_2[0] = inv_xform.basis.rows[2][0];
		inst.world_to_local_2[1] = inv_xform.basis.rows[2][1];
		inst.world_to_local_2[2] = inv_xform.basis.rows[2][2];
		inst.world_to_local_2[3] = inv_xform.origin.z;

		inst.local_sdf_min[0] = sdf_min.x;
		inst.local_sdf_min[1] = sdf_min.y;
		inst.local_sdf_min[2] = sdf_min.z;
		inst.brick_index = brick;

		inst.local_sdf_inv_size[0] = sdf_size.x > 1e-5f ? (1.0f / sdf_size.x) : 1.0f;
		inst.local_sdf_inv_size[1] = sdf_size.y > 1e-5f ? (1.0f / sdf_size.y) : 1.0f;
		inst.local_sdf_inv_size[2] = sdf_size.z > 1e-5f ? (1.0f / sdf_size.z) : 1.0f;
		inst.min_scale = min_scale;

		const Vector3 wmin = geom->transformed_aabb.position - Vector3(0.05f, 0.05f, 0.05f);
		const Vector3 wmax = geom->transformed_aabb.get_end() + Vector3(0.05f, 0.05f, 0.05f);
		inst.world_aabb_min[0] = wmin.x;
		inst.world_aabb_min[1] = wmin.y;
		inst.world_aabb_min[2] = wmin.z;
		inst.rt_instance_index = my_rt_idx;

		inst.world_aabb_max[0] = wmax.x;
		inst.world_aabb_max[1] = wmax.y;
		inst.world_aabb_max[2] = wmax.z;
		inst.flags = (has_opaque ? 1u : 0u) | (has_alpha ? 2u : 0u);

		inst.local_half_extents[0] = MAX(half_ext.x, 0.005f);
		inst.local_half_extents[1] = MAX(half_ext.y, 0.005f);
		inst.local_half_extents[2] = MAX(half_ext.z, 0.005f);
		gpu_instances.push_back(inst);
	}

	if (p_build_sdf) {
		active_instance_count = gpu_instances.size();
		if (instance_buffer_capacity < MAX(1u, active_instance_count)) {
			if (instance_buffer.is_valid()) {
				rd->free_rid(instance_buffer);
			}
			instance_buffer_capacity = Math::next_power_of_2(MAX(1u, active_instance_count));
			instance_buffer = rd->storage_buffer_create(instance_buffer_capacity * sizeof(LumenSDFInstanceGPU));
		}
		if (!gpu_instances.is_empty()) {
			rd->buffer_update(instance_buffer, 0, gpu_instances.size() * sizeof(LumenSDFInstanceGPU), gpu_instances.ptr());
		}

		// Quantize Global SDF cascade centers around camera.
		const float c0_ext = 16.0f;
		const float c1_ext = 64.0f;
		const Vector3 c0_center(Math::floor(p_camera_position.x * 2.0f) * 0.5f, Math::floor(p_camera_position.y * 2.0f) * 0.5f, Math::floor(p_camera_position.z * 2.0f) * 0.5f);
		const Vector3 c1_center(Math::floor(p_camera_position.x * 0.5f) * 2.0f, Math::floor(p_camera_position.y * 0.5f) * 2.0f, Math::floor(p_camera_position.z * 0.5f) * 2.0f);

		LumenSDFUBOData ubo_data = {};
		ubo_data.cascade0_origin_extent[0] = c0_center.x;
		ubo_data.cascade0_origin_extent[1] = c0_center.y;
		ubo_data.cascade0_origin_extent[2] = c0_center.z;
		ubo_data.cascade0_origin_extent[3] = c0_ext;
		ubo_data.cascade1_origin_extent[0] = c1_center.x;
		ubo_data.cascade1_origin_extent[1] = c1_center.y;
		ubo_data.cascade1_origin_extent[2] = c1_center.z;
		ubo_data.cascade1_origin_extent[3] = c1_ext;
		ubo_data.instance_count = active_instance_count;
		ubo_data.flags = (active_instance_count > 0 ? 1u : 0u) | 2u;
		ubo_data.brick_count = key_to_brick.size();
		for (int i = 0; i < 4; i++) {
			last_c0_origin_extent[i] = ubo_data.cascade0_origin_extent[i];
			last_c1_origin_extent[i] = ubo_data.cascade1_origin_extent[i];
		}
		rd->buffer_update(sdf_ubo, 0, sizeof(ubo_data), &ubo_data);

		// Build 2-cascade Global SDF (64 x 64 x 128).
		const RID linear_sampler = RendererRD::MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
		LocalVector<RD::Uniform> uniforms;
		{
			RD::Uniform u;
			u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
			u.binding = 0;
			u.append_id(linear_sampler);
			u.append_id(mesh_sdf_atlas);
			uniforms.push_back(u);
		}
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, instance_buffer));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 2, global_sdf));

		RID set = UniformSetCacheRD::get_singleton()->get_cache_vec(global_sdf_shader.version_get_shader(global_sdf_version, 0), 0, uniforms);
		if (set.is_valid()) {
			GlobalSDFPushConstant pc = {};
			for (int i = 0; i < 4; i++) {
				pc.cascade0_origin_extent[i] = ubo_data.cascade0_origin_extent[i];
				pc.cascade1_origin_extent[i] = ubo_data.cascade1_origin_extent[i];
			}
			pc.instance_count = active_instance_count;

			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, global_sdf_pipeline);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_set_push_constant(list, &pc, sizeof(pc));
			rd->compute_list_dispatch(list, 16, 16, 32); // 64 x 64 x 128
			rd->compute_list_end();
		}
		rd->draw_command_end_label();
	}

	// Build Heightfield (128x128 R32F) when heightfield-tagged terrain instances exist.
	heightfield_active = false;
	hf_y_meta[3] = 0.0f;
	if (!hf_cands.is_empty()) {
		AABB merged = hf_cands[0].geom->transformed_aabb;
		for (uint32_t i = 1; i < hf_cands.size(); i++) {
			merged.merge_with(hf_cands[i].geom->transformed_aabb);
		}
		const Vector2 min_xz(merged.position.x - 0.5f, merged.position.z - 0.5f);
		const Vector2 size_xz(MAX(merged.size.x + 1.0f, 1.0f), MAX(merged.size.z + 1.0f, 1.0f));
		hf_origin_inv_size[0] = min_xz.x;
		hf_origin_inv_size[1] = min_xz.y;
		hf_origin_inv_size[2] = 1.0f / size_xz.x;
		hf_origin_inv_size[3] = 1.0f / size_xz.y;
		hf_y_meta[0] = merged.position.y;
		hf_y_meta[1] = merged.position.y + merged.size.y;
		hf_y_meta[2] = float(hf_cands[0].rt_idx);

		rd->draw_command_begin_label("Lumen Heightfield Build");
		bool first = true;
		for (const AuxCandidate &hc : hf_cands) {
			LocalVector<RendererRD::MeshStorage::MeshRTSurfaceInfo> surfaces;
			uint64_t ver = 0;
			if (!mesh_storage->mesh_get_rt_surfaces(hc.cand->base, hc.cand->mesh_instance, surfaces, ver) || surfaces.is_empty()) {
				continue;
			}
			const auto &s = surfaces[0];
			LocalVector<RD::Uniform> ulist;
			ulist.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, s.vertex_buffer));
			ulist.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, s.index_buffer.is_valid() ? s.index_buffer : dummy_storage_buffer));
			ulist.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 2, heightfield_tex));
			RID hset = UniformSetCacheRD::get_singleton()->get_cache_vec(heightfield_shader.version_get_shader(heightfield_version, 0), 0, ulist);
			if (hset.is_null()) {
				continue;
			}
			const Transform3D &xf = hc.geom->transform;
			HeightfieldPushConstant pc = {};
			for (int r = 0; r < 3; r++) {
				float *dst = (r == 0) ? pc.xform_0 : (r == 1 ? pc.xform_1 : pc.xform_2);
				dst[0] = xf.basis.rows[r][0];
				dst[1] = xf.basis.rows[r][1];
				dst[2] = xf.basis.rows[r][2];
				dst[3] = xf.origin[r];
			}
			AABB la = s.aabb.has_surface() ? s.aabb : mesh_storage->mesh_get_aabb(hc.cand->base);
			pc.aabb_min[0] = la.position.x;
			pc.aabb_min[1] = la.position.y;
			pc.aabb_min[2] = la.position.z;
			pc.vertex_count = s.vertex_count;
			pc.aabb_size[0] = la.size.x;
			pc.aabb_size[1] = la.size.y;
			pc.aabb_size[2] = la.size.z;
			pc.index_count = s.index_count;
			pc.hf_origin_size[0] = min_xz.x;
			pc.hf_origin_size[1] = min_xz.y;
			pc.hf_origin_size[2] = size_xz.x;
			pc.hf_origin_size[3] = size_xz.y;
			pc.flags[0] = (s.compressed ? 1u : 0u) | (s.is_index_16 ? 2u : 0u) | (s.index_buffer.is_valid() && s.index_count > 0 ? 4u : 0u) | (first ? 8u : 0u);
			first = false;

			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, heightfield_pipeline);
			rd->compute_list_bind_uniform_set(list, hset, 0);
			rd->compute_list_set_push_constant(list, &pc, sizeof(pc));
			rd->compute_list_dispatch(list, 16, 16, 1); // 128 x 128
			rd->compute_list_end();
			heightfield_active = true;
			hf_y_meta[3] = 1.0f;
		}
		rd->draw_command_end_label();
	}

	// Build Hair/Groom Strand Voxel Density Grid (64x64x64 R16F) when hair-tagged instances exist.
	hair_voxels_active = false;
	hair_min_en[3] = 0.0f;
	if (!hair_cands.is_empty()) {
		AABB merged = hair_cands[0].geom->transformed_aabb;
		for (uint32_t i = 1; i < hair_cands.size(); i++) {
			merged.merge_with(hair_cands[i].geom->transformed_aabb);
		}
		const Vector3 pad(0.15f, 0.15f, 0.15f);
		const Vector3 g_min = merged.position - pad;
		const Vector3 g_sz(MAX(merged.size.x + 0.3f, 0.5f), MAX(merged.size.y + 0.3f, 0.5f), MAX(merged.size.z + 0.3f, 0.5f));
		hair_min_en[0] = g_min.x;
		hair_min_en[1] = g_min.y;
		hair_min_en[2] = g_min.z;
		hair_inv_sz[0] = 1.0f / g_sz.x;
		hair_inv_sz[1] = 1.0f / g_sz.y;
		hair_inv_sz[2] = 1.0f / g_sz.z;
		hair_inv_sz[3] = 4.5f; // extinction scale

		rd->draw_command_begin_label("Lumen Hair Voxel Build");
		bool first = true;
		for (const AuxCandidate &hc : hair_cands) {
			LocalVector<RendererRD::MeshStorage::MeshRTSurfaceInfo> surfaces;
			uint64_t ver = 0;
			if (!mesh_storage->mesh_get_rt_surfaces(hc.cand->base, hc.cand->mesh_instance, surfaces, ver) || surfaces.is_empty()) {
				continue;
			}
			const auto &s = surfaces[0];
			LocalVector<RD::Uniform> ulist;
			ulist.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, s.vertex_buffer));
			ulist.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, s.index_buffer.is_valid() ? s.index_buffer : dummy_storage_buffer));
			ulist.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 2, hair_voxel_tex));
			RID hset = UniformSetCacheRD::get_singleton()->get_cache_vec(hair_voxel_shader.version_get_shader(hair_voxel_version, 0), 0, ulist);
			if (hset.is_null()) {
				continue;
			}
			const Transform3D &xf = hc.geom->transform;
			HairVoxelPushConstant pc = {};
			for (int r = 0; r < 3; r++) {
				float *dst = (r == 0) ? pc.xform_0 : (r == 1 ? pc.xform_1 : pc.xform_2);
				dst[0] = xf.basis.rows[r][0];
				dst[1] = xf.basis.rows[r][1];
				dst[2] = xf.basis.rows[r][2];
				dst[3] = xf.origin[r];
			}
			AABB la = s.aabb.has_surface() ? s.aabb : mesh_storage->mesh_get_aabb(hc.cand->base);
			pc.aabb_min[0] = la.position.x;
			pc.aabb_min[1] = la.position.y;
			pc.aabb_min[2] = la.position.z;
			pc.vertex_count = s.vertex_count;
			pc.aabb_size[0] = la.size.x;
			pc.aabb_size[1] = la.size.y;
			pc.aabb_size[2] = la.size.z;
			pc.index_count = s.index_count;
			pc.grid_min_radius[0] = g_min.x;
			pc.grid_min_radius[1] = g_min.y;
			pc.grid_min_radius[2] = g_min.z;
			pc.grid_min_radius[3] = 0.06f;
			pc.grid_size[0] = g_sz.x;
			pc.grid_size[1] = g_sz.y;
			pc.grid_size[2] = g_sz.z;
			pc.flags = (s.compressed ? 1u : 0u) | (s.is_index_16 ? 2u : 0u) | (s.index_buffer.is_valid() && s.index_count > 0 ? 4u : 0u) | (first ? 8u : 0u);
			first = false;

			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, hair_voxel_pipeline);
			rd->compute_list_bind_uniform_set(list, hset, 0);
			rd->compute_list_set_push_constant(list, &pc, sizeof(pc));
			rd->compute_list_dispatch(list, 16, 16, 16); // 64 x 64 x 64
			rd->compute_list_end();
			hair_voxels_active = true;
			hair_min_en[3] = 1.0f;
		}
		rd->draw_command_end_label();
	}
}

void LumenSDF::render_debug_vis(
		const Ref<RenderSceneBuffersRD> &p_buffers,
		const Transform3D &p_cam_transform,
		const Projection &p_cam_projection) {
	if (p_buffers.is_null() || global_sdf.is_null()) {
		return;
	}
	RD *rd = RD::get_singleton();
	const Size2i screen_size = p_buffers->get_internal_size();
	const uint32_t usage = RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT;
	const RID vis_tex = p_buffers->create_texture(SNAME("lumen_sdf"), SNAME("global_sdf_vis"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);

	const RID linear_sampler = RendererRD::MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	LocalVector<RD::Uniform> uniforms;
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 0;
		u.append_id(linear_sampler);
		u.append_id(global_sdf);
		uniforms.push_back(u);
	}
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 1, vis_tex));

	RID set = UniformSetCacheRD::get_singleton()->get_cache_vec(sdf_vis_shader.version_get_shader(sdf_vis_version, 0), 0, uniforms);
	if (set.is_null()) {
		return;
	}

	struct SDFVisPC {
		float cam_origin_inv_p00[4];
		float cam_right_inv_p11[4];
		float cam_up[4];
		float cam_fwd[4];
		float c0[4];
		float c1[4];
		uint32_t screen_size[4];
	};
	static_assert(sizeof(SDFVisPC) == 112);

	SDFVisPC pc = {};
	const Vector3 right = p_cam_transform.basis.get_column(0);
	const Vector3 up = p_cam_transform.basis.get_column(1);
	const Vector3 fwd = -p_cam_transform.basis.get_column(2);
	const float inv_p00 = Math::abs(p_cam_projection.columns[0][0]) > 1e-5f ? (1.0f / p_cam_projection.columns[0][0]) : 1.0f;
	const float inv_p11 = Math::abs(p_cam_projection.columns[1][1]) > 1e-5f ? (1.0f / p_cam_projection.columns[1][1]) : 1.0f;
	pc.cam_origin_inv_p00[0] = p_cam_transform.origin.x;
	pc.cam_origin_inv_p00[1] = p_cam_transform.origin.y;
	pc.cam_origin_inv_p00[2] = p_cam_transform.origin.z;
	pc.cam_origin_inv_p00[3] = inv_p00;
	pc.cam_right_inv_p11[0] = right.x;
	pc.cam_right_inv_p11[1] = right.y;
	pc.cam_right_inv_p11[2] = right.z;
	pc.cam_right_inv_p11[3] = inv_p11;
	pc.cam_up[0] = up.x;
	pc.cam_up[1] = up.y;
	pc.cam_up[2] = up.z;
	pc.cam_fwd[0] = fwd.x;
	pc.cam_fwd[1] = fwd.y;
	pc.cam_fwd[2] = fwd.z;
	for (int i = 0; i < 4; i++) {
		pc.c0[i] = last_c0_origin_extent[i];
		pc.c1[i] = last_c1_origin_extent[i];
	}
	pc.screen_size[0] = uint32_t(screen_size.x);
	pc.screen_size[1] = uint32_t(screen_size.y);

	rd->draw_command_begin_label("Lumen Global SDF Debug Visualization");
	RD::ComputeListID list = rd->compute_list_begin();
	rd->compute_list_bind_compute_pipeline(list, sdf_vis_pipeline);
	rd->compute_list_bind_uniform_set(list, set, 0);
	rd->compute_list_set_push_constant(list, &pc, sizeof(pc));
	rd->compute_list_dispatch_threads(list, screen_size.x, screen_size.y, 1);
	rd->compute_list_end();
	rd->draw_command_end_label();
}
