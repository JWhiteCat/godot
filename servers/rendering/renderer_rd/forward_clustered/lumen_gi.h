/**************************************************************************/
/*  lumen_gi.h                                                            */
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
#include "servers/rendering/renderer_rd/forward_clustered/lumen_scene_rt.h"
#include "servers/rendering/renderer_rd/forward_clustered/lumen_sdf.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_card_radiosity.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_gi_integrate.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_radiance_cache.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_restir_gather.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_screen_probe_filter.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_screen_probe_trace.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_short_range_ao.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/lumen_translucency_volume.glsl.gen.h"
#include "servers/rendering/renderer_rd/storage_rd/render_scene_buffers_rd.h"

namespace RendererSceneRenderImplementation {

struct LumenGIState {
	uint32_t frame_index = 0;
	Vector3 prev_cascade0_origin;
	Vector3 prev_cascade1_origin;
	Projection prev_view_proj;
	Transform3D prev_cam_transform;
	Size2i last_size;
	uint32_t last_probe_spacing = 0;
	bool history_valid = false;
	bool card_history_valid = false;
	bool rc_history_valid = false;
	bool tv_history_valid = false;
};

struct LumenGIParams {
	bool gi_enabled = false;
	bool reflection_enabled = false;
	bool hardware_tracing = false;
	RSE::EnvironmentLumenQuality quality = RSE::ENV_LUMEN_QUALITY_HIGH;
	RSE::EnvironmentLumenFinalGatherMethod gather_method = RSE::ENV_LUMEN_GATHER_SCREEN_PROBE;
	float gi_energy = 1.0f;
	bool sky_light_enabled = true;
	bool use_sky_octmap = false;
	bool short_range_ao_enabled = true;
	bool screen_traces_enabled = true;
	bool radiosity_enabled = true;
	bool radiance_cache_enabled = true;
	bool far_field_enabled = true;
	bool heightfield_enabled = true;
	Color sky_color = Color(0, 0, 0);
	float sky_energy = 0.0f;
	float radiance_border_size = 0.0f;
	float ibl_exposure = 1.0f;
	float z_near = 0.05f;
	RID sky_octmap;
	Transform3D cam_transform;
	Projection cam_projection;
};

class LumenGI {
	enum {
		CARD_MODE_HW = 0,
		CARD_MODE_SW = 1,
	};

	enum {
		CARD_RAD_PROBE_TRACE_HW = 0,
		CARD_RAD_PROBE_TRACE_SW = 1,
		CARD_RAD_PROBE_FILTER = 2,
		CARD_RAD_COMBINE_HW = 3,
		CARD_RAD_COMBINE_SW = 4,
		CARD_RAD_MAX = 5,
	};

	enum {
		INTEGRATE_MODE_TEMPORAL = 0,
		INTEGRATE_MODE_SPATIAL_COMPOSITE = 1,
		INTEGRATE_MODE_IRRADIANCE_FIELD = 2,
	};

	enum {
		RESTIR_MODE_TEMPORAL = 0,
		RESTIR_MODE_SPATIAL = 1,
	};

	LumenCardRadiosityShaderRD card_radiosity_shader;
	RID card_radiosity_version;
	RID card_radiosity_pipeline[CARD_RAD_MAX];

	LumenRadianceCacheShaderRD radiance_cache_shader;
	RID radiance_cache_version;
	RID radiance_cache_pipeline[2];

	LumenTranslucencyVolumeShaderRD translucency_volume_shader;
	RID translucency_volume_version;
	RID translucency_volume_pipeline[2];

	LumenScreenProbeTraceShaderRD probe_trace_shader;
	RID probe_trace_version;
	RID probe_trace_pipeline[2];

	LumenScreenProbeFilterShaderRD probe_filter_shader;
	RID probe_filter_version;
	RID probe_filter_pipeline;

	LumenShortRangeAoShaderRD short_range_ao_shader;
	RID short_range_ao_version;
	RID short_range_ao_pipeline[2];

	LumenRestirGatherShaderRD restir_gather_shader;
	RID restir_gather_version;
	RID restir_gather_pipeline[2];

	LumenGiIntegrateShaderRD gi_integrate_shader;
	RID gi_integrate_version;
	RID gi_integrate_pipeline[3];

	RID ubo;
	bool hw_supported = false;

	static void _store_mat4(const Projection &p_mtx, float *r_out);
	static void _store_xform(const Transform3D &p_xf, float *r_out);

public:
	LumenGI();
	~LumenGI();

	void render(
			const Ref<RenderSceneBuffersRD> &p_buffers,
			LumenGIState &r_state,
			const LumenSceneRT &p_scene_rt,
			const LumenSDF *p_sdf,
			const LumenGIParams &p_params);
};

} // namespace RendererSceneRenderImplementation
