/**************************************************************************/
/*  lumen_sdf.h                                                           */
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

#pragma once

#include "core/templates/hash_map.h"
#include "core/templates/local_vector.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_global_sdf_build.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_hair_voxel_build.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_heightfield_build.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_mesh_sdf_gen.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_sdf_vis.glsl.gen.h"
#include "servers/rendering/renderer_rd/storage_rd/render_scene_buffers_rd.h"
#include "servers/rendering/renderer_scene_render.h"

namespace RendererSceneRenderImplementation {

// Matches LumenSDFInstance in lumen_sdf_trace_inc.glsl (128 bytes).
struct LumenSDFInstanceGPU {
	float world_to_local_0[4];
	float world_to_local_1[4];
	float world_to_local_2[4];
	float local_sdf_min[3];
	int32_t brick_index;
	float local_sdf_inv_size[3];
	float min_scale;
	float world_aabb_min[3];
	uint32_t rt_instance_index;
	float world_aabb_max[3];
	uint32_t flags;
	float local_half_extents[3];
	float pad0;
};
static_assert(sizeof(LumenSDFInstanceGPU) == 128);

// Matches LumenSDFUBO in software trace shaders (48 bytes).
struct LumenSDFUBOData {
	float cascade0_origin_extent[4];
	float cascade1_origin_extent[4];
	uint32_t instance_count;
	uint32_t flags; // bit 0: has_sdf, bit 1: detail_mesh_sdf_enabled, bit 2: heightfield_enabled
	uint32_t brick_count;
	uint32_t pad0;
};
static_assert(sizeof(LumenSDFUBOData) == 48);

class LumenSDF {
	static constexpr uint32_t MAX_BRICKS = 256; // 8 x 8 x 4 bricks of 16^3 -> 128x128x64
	static constexpr uint32_t MAX_BUILDS_PER_FRAME = 8;

	struct BrickSlot {
		RID key; // Mesh RID (static) or MeshInstance RID (dynamic)
		bool is_dynamic = false;
		uint64_t version = 0;
		uint64_t last_change = 0;
		uint64_t last_used_frame = 0;
		Vector3 sdf_min;
		Vector3 sdf_size;
		bool valid = false;
	};

	LumenMeshSdfGenShaderRD mesh_sdf_shader;
	RID mesh_sdf_version;
	RID mesh_sdf_pipeline;

	LumenGlobalSdfBuildShaderRD global_sdf_shader;
	RID global_sdf_version;
	RID global_sdf_pipeline;

	LumenHeightfieldBuildShaderRD heightfield_shader;
	RID heightfield_version;
	RID heightfield_pipeline;

	LumenHairVoxelBuildShaderRD hair_voxel_shader;
	RID hair_voxel_version;
	RID hair_voxel_pipeline;

	LumenSdfVisShaderRD sdf_vis_shader;
	RID sdf_vis_version;
	RID sdf_vis_pipeline;

	RID mesh_sdf_atlas;
	RID global_sdf;
	RID heightfield_tex;
	RID hair_voxel_tex;
	RID instance_buffer;
	uint32_t instance_buffer_capacity = 0;
	uint32_t active_instance_count = 0;
	RID sdf_ubo;
	RID dummy_storage_buffer;

	float last_c0_origin_extent[4] = {};
	float last_c1_origin_extent[4] = {};
	float hf_origin_inv_size[4] = {};
	float hf_y_meta[4] = {};
	float hair_min_en[4] = {};
	float hair_inv_sz[4] = {};
	bool heightfield_active = false;
	bool hair_voxels_active = false;

	LocalVector<BrickSlot> bricks;
	HashMap<RID, uint32_t> key_to_brick;

	int32_t _acquire_and_build_brick(RID p_mesh, RID p_mesh_instance, const AABB &p_dynamic_local_aabb, uint64_t p_frame, uint32_t &r_builds_left, Vector3 &r_sdf_min, Vector3 &r_sdf_size);

public:
	LumenSDF();
	~LumenSDF();

	RID get_mesh_sdf_atlas() const { return mesh_sdf_atlas; }
	RID get_global_sdf() const { return global_sdf; }
	RID get_heightfield_tex() const { return heightfield_tex; }
	RID get_hair_voxel_tex() const { return hair_voxel_tex; }
	RID get_instance_buffer() const { return instance_buffer; }
	RID get_sdf_ubo() const { return sdf_ubo; }
	uint32_t get_instance_count() const { return active_instance_count; }
	uint32_t get_resident_brick_count() const { return key_to_brick.size(); }
	bool has_heightfield() const { return heightfield_active; }
	bool has_hair_voxels() const { return hair_voxels_active; }
	const float *get_hf_origin_inv_size() const { return hf_origin_inv_size; }
	const float *get_hf_y_meta() const { return hf_y_meta; }
	const float *get_hair_min_en() const { return hair_min_en; }
	const float *get_hair_inv_sz() const { return hair_inv_sz; }

	void update(
			const Ref<RenderSceneBuffersRD> &p_buffers,
			const Vector<RendererSceneRender::SurfaceCacheCandidate> &p_instances,
			const Vector3 &p_camera_position,
			uint64_t p_frame,
			bool p_build_sdf = true,
			bool p_build_heightfield = true);

	void render_debug_vis(
			const Ref<RenderSceneBuffersRD> &p_buffers,
			const Transform3D &p_cam_transform,
			const Projection &p_cam_projection);
};

} // namespace RendererSceneRenderImplementation
