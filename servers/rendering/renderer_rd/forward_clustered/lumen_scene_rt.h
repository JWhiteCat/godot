/**************************************************************************/
/*  lumen_scene_rt.h                                                      */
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
#include "servers/rendering/renderer_rd/forward_clustered/lumen_surface_cache.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_vertex_unpack.glsl.gen.h"
#include "servers/rendering/renderer_scene_render.h"

namespace RendererSceneRenderImplementation {

// Matches LumenRTInstance std430 layout in lumen_common_inc.glsl (96 bytes).
struct LumenRTInstanceGPU {
	float bounds_center[3];
	int32_t card_slot;
	float bounds_extent[3];
	uint32_t layers;
	float albedo[3];
	float metallic;
	float emission[3];
	float roughness;
	float local_thin_axis[3];
	float ior;
	uint32_t material_flags;
	uint32_t instance_id_lo;
	uint32_t instance_id_hi;
	uint32_t padding;
};
static_assert(sizeof(LumenRTInstanceGPU) == 96);

// Matches LumenCardLight std430 layout in lumen_common_inc.glsl (96 bytes).
struct LumenLightGPU {
	float position[3];
	uint32_t type;
	float direction[3];
	float range;
	float color[3];
	float attenuation;
	float cosine;
	float inverse_spot_attenuation;
	uint32_t layers;
	float padding;
	float area_x[4];
	float area_y[4];
};
static_assert(sizeof(LumenLightGPU) == 96);

class LumenSceneRT {
	struct StaticBLAS {
		RID blas;
		uint64_t geometry_version = 0;
		uint64_t last_used_frame = 0;
		LocalVector<RID> unpacked_vertex_buffers;
	};

	struct DynamicBLAS {
		RID blas[2];
		LocalVector<RID> bound_buffers[2];
		uint64_t mesh_version = 0;
		uint64_t last_built_change[2] = { 0, 0 };
		uint64_t last_used_frame = 0;
	};

	LumenVertexUnpackShaderRD unpack_shader;
	RID unpack_version;
	RID unpack_pipeline;

	HashMap<RID, StaticBLAS> static_blases;
	HashMap<RID, DynamicBLAS> dynamic_blases;

	RID tlas;
	uint32_t tlas_capacity = 0;
	bool tlas_built = false;

	RID dummy_vertex_buffer;
	RID dummy_blas;

	RID instance_buffer;
	uint32_t instance_buffer_capacity = 0;
	uint32_t active_instance_count = 0;

	RID light_buffer;
	uint32_t light_buffer_capacity = 0;
	uint32_t active_light_count = 0;

	uint32_t dynamic_updates_this_frame = 0;
	uint64_t tlas_build_count = 0;
	bool supported = false;

	void _ensure_dummy_blas();
	void _free_static_blas(StaticBLAS &r_entry);
	void _free_dynamic_blas(DynamicBLAS &r_entry);
	RID _get_or_build_static_blas(RID p_mesh, uint64_t p_frame);
	RID _get_or_build_dynamic_blas(RID p_mesh, RID p_mesh_instance, uint64_t p_frame);
	void _gc_stale_blases(uint64_t p_frame);

public:
	LumenSceneRT();
	~LumenSceneRT();

	bool is_supported() const { return supported; }
	bool has_valid_tlas() const { return supported && tlas_built && tlas.is_valid() && active_instance_count > 0; }
	RID get_tlas() const { return tlas; }
	RID get_instance_buffer() const { return instance_buffer; }
	RID get_light_buffer() const { return light_buffer; }
	uint32_t get_instance_count() const { return active_instance_count; }
	uint32_t get_light_count() const { return active_light_count; }
	uint32_t get_dynamic_updates_this_frame() const { return dynamic_updates_this_frame; }
	uint32_t get_static_blas_count() const { return static_blases.size(); }
	uint32_t get_dynamic_blas_count() const { return dynamic_blases.size(); }
	uint64_t get_tlas_build_count() const { return tlas_build_count; }

	void update(
			const Vector<RendererSceneRender::SurfaceCacheCandidate> &p_instances,
			const LumenSurfaceCache &p_surface_cache,
			const Vector3 &p_camera_position,
			const Vector<RID> &p_lights,
			bool p_physical_units,
			float p_exposure_normalization,
			uint64_t p_frame,
			bool p_build_hw_as);
};

} // namespace RendererSceneRenderImplementation
