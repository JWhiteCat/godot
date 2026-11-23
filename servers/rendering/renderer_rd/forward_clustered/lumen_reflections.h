/**************************************************************************/
/*  lumen_reflections.h                                                   */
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

#include "core/math/projection.h"
#include "core/math/transform_3d.h"
#include "servers/rendering/renderer_rd/forward_clustered/lumen_gi.h"
#include "servers/rendering/renderer_rd/forward_clustered/lumen_scene_rt.h"
#include "servers/rendering/renderer_rd/forward_clustered/lumen_sdf.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_reflections.glsl.gen.h"
#include "servers/rendering/renderer_rd/storage_rd/render_scene_buffers_rd.h"

namespace RendererSceneRenderImplementation {

struct LumenReflectionState {
	uint32_t frame_index = 0;
	Projection prev_view_proj;
	Transform3D prev_cam_transform;
	Size2i last_size;
	bool history_valid = false;
};

struct LumenReflectionParams {
	bool hardware_tracing = false;
	bool gi_enabled = false;
	bool sky_light_enabled = true;
	bool use_sky_octmap = false;
	bool screen_traces_enabled = true;
	bool radiance_cache_enabled = true;
	bool far_field_enabled = true;
	RSE::EnvironmentLumenReflectionLightingMode lighting_mode = RSE::ENV_LUMEN_LIGHTING_SURFACE_CACHE;
	RSE::EnvironmentLumenQuality quality = RSE::ENV_LUMEN_QUALITY_HIGH;
	int max_bounces = 1;
	int refraction_max_bounces = 1;
	Color sky_color = Color(0, 0, 0);
	float sky_energy = 0.0f;
	float radiance_border_size = 0.0f;
	float ibl_exposure = 1.0f;
	float z_near = 0.05f;
	RID sky_octmap;
	Transform3D cam_transform;
	Projection cam_projection;
};

class LumenReflections {
	enum {
		MODE_TRACE_HW = 0,
		MODE_TRACE_SW = 1,
		MODE_RESOLVE = 2,
	};

	LumenReflectionsShaderRD shader;
	RID version;
	RID pipelines[3];
	RID ubo;
	bool hw_supported = false;

public:
	LumenReflections();
	~LumenReflections();

	void render(
			const Ref<RenderSceneBuffersRD> &p_buffers,
			LumenReflectionState &r_state,
			const LumenGIState &p_gi_state,
			const LumenSceneRT &p_scene_rt,
			const LumenSDF *p_sdf,
			const LumenReflectionParams &p_params);

	void render_front_layer(
			const Ref<RenderSceneBuffersRD> &p_buffers,
			const LumenGIState &p_gi_state,
			const LumenSceneRT &p_scene_rt,
			const LumenSDF *p_sdf,
			const LumenReflectionParams &p_params);
};

} // namespace RendererSceneRenderImplementation
