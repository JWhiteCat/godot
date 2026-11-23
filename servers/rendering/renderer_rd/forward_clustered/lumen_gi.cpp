/**************************************************************************/
/*  lumen_gi.cpp                                                          */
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

#include "lumen_gi.h"

#include "lumen_surface_cache.h"

#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/texture_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"

using namespace RendererSceneRenderImplementation;

namespace {

struct LumenUBOData {
	float inv_projection[16];
	float projection[16];
	float cam_transform[16];
	float inv_cam_transform[16];
	float prev_view_proj[16];
	float cascade0_origin_cell[4];
	float cascade1_origin_cell[4];
	float sky_color_energy[4];
	float sky_params[4];
	uint32_t screen_probe_size[4];
	uint32_t card_frame_params[4];
	uint32_t flags[4];
	float hair_min_en[4];
	float hair_inv_sz[4];
	float hf_origin_inv_sz[4];
	float hf_y_meta[4];
};
static_assert(sizeof(LumenUBOData) == 496);

struct CardRadiosityPushConstant {
	uint32_t light_count;
	uint32_t tile_size;
	uint32_t columns;
	uint32_t frame_index;
	uint32_t flags;
	float sky_energy;
	float radiance_border_size;
	float ibl_exposure;
	float sky_color[4];
};
static_assert(sizeof(CardRadiosityPushConstant) == 48);

struct RadianceCachePushConstant {
	float cascade0_origin_cell[4];
	float cascade1_origin_cell[4];
	float prev_cascade0_origin[4];
	float prev_cascade1_origin[4];
	float sky_color[4];
	uint32_t tile_size;
	uint32_t columns;
	uint32_t frame_index;
	uint32_t flags;
	float sky_energy;
	float radiance_border_size;
	float ibl_exposure;
	uint32_t update_slice;
};
static_assert(sizeof(RadianceCachePushConstant) == 112);

static RD::Uniform _make_sampler_tex(uint32_t p_binding, RID p_sampler, RID p_tex) {
	RD::Uniform u;
	u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
	u.binding = p_binding;
	u.append_id(p_sampler);
	u.append_id(p_tex);
	return u;
}

static Vector3 _quantize_origin(const Vector3 &p_pos, float p_cell) {
	return Vector3(
			Math::floor(p_pos.x / p_cell) * p_cell,
			Math::floor(p_pos.y / p_cell) * p_cell,
			Math::floor(p_pos.z / p_cell) * p_cell);
}

} // namespace

void LumenGI::_store_mat4(const Projection &p_mtx, float *r_out) {
	for (int c = 0; c < 4; c++) {
		for (int r = 0; r < 4; r++) {
			r_out[c * 4 + r] = p_mtx.columns[c][r];
		}
	}
}

void LumenGI::_store_xform(const Transform3D &p_xf, float *r_out) {
	r_out[0] = p_xf.basis.rows[0][0];
	r_out[1] = p_xf.basis.rows[1][0];
	r_out[2] = p_xf.basis.rows[2][0];
	r_out[3] = 0.0f;

	r_out[4] = p_xf.basis.rows[0][1];
	r_out[5] = p_xf.basis.rows[1][1];
	r_out[6] = p_xf.basis.rows[2][1];
	r_out[7] = 0.0f;

	r_out[8] = p_xf.basis.rows[0][2];
	r_out[9] = p_xf.basis.rows[1][2];
	r_out[10] = p_xf.basis.rows[2][2];
	r_out[11] = 0.0f;

	r_out[12] = p_xf.origin.x;
	r_out[13] = p_xf.origin.y;
	r_out[14] = p_xf.origin.z;
	r_out[15] = 1.0f;
}

LumenGI::LumenGI() {
	RD *rd = RD::get_singleton();
	hw_supported = rd && rd->has_feature(RD::SUPPORTS_RAY_QUERY) && rd->has_feature(RD::SUPPORTS_BUFFER_DEVICE_ADDRESS);

	Vector<String> trace_modes;
	trace_modes.push_back("\n#define LUMEN_TRACE_HARDWARE\n");
	trace_modes.push_back("\n#define LUMEN_TRACE_SOFTWARE\n");

	Vector<String> card_rad_modes;
	card_rad_modes.push_back("\n#define MODE_PROBE_TRACE\n#define LUMEN_TRACE_HARDWARE\n");
	card_rad_modes.push_back("\n#define MODE_PROBE_TRACE\n#define LUMEN_TRACE_SOFTWARE\n");
	card_rad_modes.push_back("\n#define MODE_PROBE_FILTER\n");
	card_rad_modes.push_back("\n#define MODE_CARD_COMBINE\n#define LUMEN_TRACE_HARDWARE\n");
	card_rad_modes.push_back("\n#define MODE_CARD_COMBINE\n#define LUMEN_TRACE_SOFTWARE\n");
	card_radiosity_shader.initialize(card_rad_modes);
	card_radiosity_version = card_radiosity_shader.version_create();

	radiance_cache_shader.initialize(trace_modes);
	radiance_cache_version = radiance_cache_shader.version_create();

	translucency_volume_shader.initialize(trace_modes);
	translucency_volume_version = translucency_volume_shader.version_create();

	probe_trace_shader.initialize(trace_modes);
	probe_trace_version = probe_trace_shader.version_create();

	short_range_ao_shader.initialize(trace_modes);
	short_range_ao_version = short_range_ao_shader.version_create();

	if (hw_supported) {
		card_radiosity_pipeline[CARD_RAD_PROBE_TRACE_HW] = rd->compute_pipeline_create(card_radiosity_shader.version_get_shader(card_radiosity_version, CARD_RAD_PROBE_TRACE_HW));
		card_radiosity_pipeline[CARD_RAD_COMBINE_HW] = rd->compute_pipeline_create(card_radiosity_shader.version_get_shader(card_radiosity_version, CARD_RAD_COMBINE_HW));
		radiance_cache_pipeline[CARD_MODE_HW] = rd->compute_pipeline_create(radiance_cache_shader.version_get_shader(radiance_cache_version, CARD_MODE_HW));
		translucency_volume_pipeline[CARD_MODE_HW] = rd->compute_pipeline_create(translucency_volume_shader.version_get_shader(translucency_volume_version, CARD_MODE_HW));
		probe_trace_pipeline[CARD_MODE_HW] = rd->compute_pipeline_create(probe_trace_shader.version_get_shader(probe_trace_version, CARD_MODE_HW));
		short_range_ao_pipeline[CARD_MODE_HW] = rd->compute_pipeline_create(short_range_ao_shader.version_get_shader(short_range_ao_version, CARD_MODE_HW));

		Vector<String> restir_modes;
		restir_modes.push_back("\n#define MODE_RESTIR_TEMPORAL\n");
		restir_modes.push_back("\n#define MODE_RESTIR_SPATIAL\n");
		restir_gather_shader.initialize(restir_modes);
		restir_gather_version = restir_gather_shader.version_create();
		restir_gather_pipeline[RESTIR_MODE_TEMPORAL] = rd->compute_pipeline_create(restir_gather_shader.version_get_shader(restir_gather_version, RESTIR_MODE_TEMPORAL));
		restir_gather_pipeline[RESTIR_MODE_SPATIAL] = rd->compute_pipeline_create(restir_gather_shader.version_get_shader(restir_gather_version, RESTIR_MODE_SPATIAL));
	}
	card_radiosity_pipeline[CARD_RAD_PROBE_TRACE_SW] = rd->compute_pipeline_create(card_radiosity_shader.version_get_shader(card_radiosity_version, CARD_RAD_PROBE_TRACE_SW));
	card_radiosity_pipeline[CARD_RAD_PROBE_FILTER] = rd->compute_pipeline_create(card_radiosity_shader.version_get_shader(card_radiosity_version, CARD_RAD_PROBE_FILTER));
	card_radiosity_pipeline[CARD_RAD_COMBINE_SW] = rd->compute_pipeline_create(card_radiosity_shader.version_get_shader(card_radiosity_version, CARD_RAD_COMBINE_SW));
	radiance_cache_pipeline[CARD_MODE_SW] = rd->compute_pipeline_create(radiance_cache_shader.version_get_shader(radiance_cache_version, CARD_MODE_SW));
	translucency_volume_pipeline[CARD_MODE_SW] = rd->compute_pipeline_create(translucency_volume_shader.version_get_shader(translucency_volume_version, CARD_MODE_SW));
	probe_trace_pipeline[CARD_MODE_SW] = rd->compute_pipeline_create(probe_trace_shader.version_get_shader(probe_trace_version, CARD_MODE_SW));
	short_range_ao_pipeline[CARD_MODE_SW] = rd->compute_pipeline_create(short_range_ao_shader.version_get_shader(short_range_ao_version, CARD_MODE_SW));

	Vector<String> filter_modes;
	filter_modes.push_back("");
	probe_filter_shader.initialize(filter_modes);
	probe_filter_version = probe_filter_shader.version_create();
	probe_filter_pipeline = rd->compute_pipeline_create(probe_filter_shader.version_get_shader(probe_filter_version, 0));

	Vector<String> integrate_modes;
	integrate_modes.push_back("\n#define MODE_INTEGRATE_TEMPORAL\n");
	integrate_modes.push_back("\n#define MODE_SPATIAL_AND_COMPOSITE\n");
	integrate_modes.push_back("\n#define MODE_INTEGRATE_IRRADIANCE_FIELD\n");
	gi_integrate_shader.initialize(integrate_modes);
	gi_integrate_version = gi_integrate_shader.version_create();
	gi_integrate_pipeline[INTEGRATE_MODE_TEMPORAL] = rd->compute_pipeline_create(gi_integrate_shader.version_get_shader(gi_integrate_version, INTEGRATE_MODE_TEMPORAL));
	gi_integrate_pipeline[INTEGRATE_MODE_SPATIAL_COMPOSITE] = rd->compute_pipeline_create(gi_integrate_shader.version_get_shader(gi_integrate_version, INTEGRATE_MODE_SPATIAL_COMPOSITE));
	gi_integrate_pipeline[INTEGRATE_MODE_IRRADIANCE_FIELD] = rd->compute_pipeline_create(gi_integrate_shader.version_get_shader(gi_integrate_version, INTEGRATE_MODE_IRRADIANCE_FIELD));

	ubo = rd->uniform_buffer_create(sizeof(LumenUBOData));
}

LumenGI::~LumenGI() {
	RD *rd = RD::get_singleton();
	if (ubo.is_valid()) {
		rd->free_rid(ubo);
	}
	card_radiosity_shader.version_free(card_radiosity_version);
	radiance_cache_shader.version_free(radiance_cache_version);
	translucency_volume_shader.version_free(translucency_volume_version);
	probe_trace_shader.version_free(probe_trace_version);
	probe_filter_shader.version_free(probe_filter_version);
	short_range_ao_shader.version_free(short_range_ao_version);
	if (restir_gather_version.is_valid()) {
		restir_gather_shader.version_free(restir_gather_version);
	}
	gi_integrate_shader.version_free(gi_integrate_version);
}

void LumenGI::render(
		const Ref<RenderSceneBuffersRD> &p_buffers,
		LumenGIState &r_state,
		const LumenSceneRT &p_scene_rt,
		const LumenSDF *p_sdf,
		const LumenGIParams &p_params) {
	if (p_buffers.is_null()) {
		return;
	}
	const StringName sc_scope = SNAME("lumen_surface_cache");
	const StringName def_scope = SNAME("lumen_deferred");
	const StringName gi_scope = SNAME("lumen_gi");

	if (!p_buffers->has_texture(sc_scope, SNAME("albedo")) || !p_buffers->has_texture(def_scope, SNAME("depth"))) {
		return;
	}

	RD *rd = RD::get_singleton();
	RendererRD::MaterialStorage *mat_storage = RendererRD::MaterialStorage::get_singleton();
	RendererRD::TextureStorage *tex_storage = RendererRD::TextureStorage::get_singleton();
	UniformSetCacheRD *us_cache = UniformSetCacheRD::get_singleton();

	const RID nearest_sampler = mat_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RID linear_sampler = mat_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);

	const bool use_hw = p_params.hardware_tracing && hw_supported && p_scene_rt.has_valid_tlas();
	if (!use_hw && !p_sdf) {
		return;
	}
	const int trace_mode = use_hw ? CARD_MODE_HW : CARD_MODE_SW;

	RID sky_tex = tex_storage->texture_rd_get_default(RendererRD::TextureStorage::DEFAULT_RD_TEXTURE_2D_ARRAY_BLACK);
	bool use_sky_octmap = false;
	if (p_params.use_sky_octmap && p_params.sky_octmap.is_valid()) {
		if (rd->texture_get_format(p_params.sky_octmap).texture_type == RD::TEXTURE_TYPE_2D_ARRAY) {
			sky_tex = p_params.sky_octmap;
			use_sky_octmap = true;
		}
	}

	const Size2i atlas_size(LumenSurfaceCache::COLUMNS * LumenSurfaceCache::PAGE_SIZE, LumenSurfaceCache::ROWS * LumenSurfaceCache::PAGE_SIZE);
	const Size2i screen_size = p_buffers->get_internal_size();

	uint32_t probe_spacing = 8;
	switch (p_params.quality) {
		case RSE::ENV_LUMEN_QUALITY_LOW:
			probe_spacing = 16;
			break;
		case RSE::ENV_LUMEN_QUALITY_MEDIUM:
		case RSE::ENV_LUMEN_QUALITY_HIGH:
			probe_spacing = 8;
			break;
		case RSE::ENV_LUMEN_QUALITY_EPIC:
			probe_spacing = 4;
			break;
	}
	const Size2i probe_grid((screen_size.x + int(probe_spacing) - 1) / int(probe_spacing), (screen_size.y + int(probe_spacing) - 1) / int(probe_spacing));

	// Detect camera cut or viewport resize for clean temporal reset.
	bool reset_history = !r_state.history_valid || r_state.last_size != screen_size || r_state.last_probe_spacing != probe_spacing;
	if (!reset_history) {
		const float cam_move = r_state.prev_cam_transform.origin.distance_to(p_params.cam_transform.origin);
		const float fwd_dot = (-r_state.prev_cam_transform.basis.get_column(2)).dot(-p_params.cam_transform.basis.get_column(2));
		if (cam_move > 8.0f || fwd_dot < 0.5f) {
			reset_history = true;
		}
	}

	const uint32_t tex_usage = RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT | RD::TEXTURE_USAGE_CAN_COPY_TO_BIT;
	const uint32_t sc_direct_usage = RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT;

	// Surface Cache textures.
	const RID sc_albedo = p_buffers->get_texture(sc_scope, SNAME("albedo"));
	const RID sc_normal = p_buffers->get_texture(sc_scope, SNAME("normal"));
	const RID sc_orm = p_buffers->get_texture(sc_scope, SNAME("orm"));
	const RID sc_emission = p_buffers->get_texture(sc_scope, SNAME("emission"));
	const RID sc_depth = p_buffers->get_texture(sc_scope, SNAME("depth"));
	const RID sc_owners = p_buffers->get_texture(sc_scope, SNAME("owners"));
	const RID sc_bounds = p_buffers->get_texture(sc_scope, SNAME("bounds"));

	const Size2i rad_probe_size(MAX(1, atlas_size.x / 4), MAX(1, atlas_size.y / 4));
	const RID sc_direct = p_buffers->create_texture(sc_scope, SNAME("direct_diffuse"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, sc_direct_usage, RD::TEXTURE_SAMPLES_1, atlas_size, 1);
	const RID sc_radiosity = p_buffers->create_texture(sc_scope, SNAME("radiosity"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, atlas_size, 1);
	const RID sc_radiance = p_buffers->create_texture(sc_scope, SNAME("radiance"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, atlas_size, 1);
	const RID sc_prev_radiance = p_buffers->create_texture(sc_scope, SNAME("prev_radiance"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, atlas_size, 1);
	const RID sc_revisions = p_buffers->create_texture(sc_scope, SNAME("revisions"), RD::DATA_FORMAT_R32_UINT, tex_usage, RD::TEXTURE_SAMPLES_1, atlas_size, 1);

	const RID sc_probe_rad = p_buffers->create_texture(sc_scope, SNAME("rad_probes"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, rad_probe_size, 1);
	const RID sc_probe_rad_prev = p_buffers->create_texture(sc_scope, SNAME("rad_probes_prev"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, rad_probe_size, 1);
	const RID sc_probe_rad_filt = p_buffers->create_texture(sc_scope, SNAME("rad_probes_filtered"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, rad_probe_size, 1);
	const RID sc_probe_nd = p_buffers->create_texture(sc_scope, SNAME("rad_probes_nd"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, rad_probe_size, 1);
	const RID sc_probe_rev = p_buffers->create_texture(sc_scope, SNAME("rad_probes_rev"), RD::DATA_FORMAT_R32_UINT, tex_usage, RD::TEXTURE_SAMPLES_1, rad_probe_size, 1);
	const RID sc_probe_rev_prev = p_buffers->create_texture(sc_scope, SNAME("rad_probes_rev_prev"), RD::DATA_FORMAT_R32_UINT, tex_usage, RD::TEXTURE_SAMPLES_1, rad_probe_size, 1);

	if (!r_state.card_history_valid) {
		rd->texture_clear(sc_prev_radiance, Color(0, 0, 0, 0), 0, 1, 0, 1);
		rd->texture_clear(sc_probe_rad_prev, Color(0, 0, 0, 0), 0, 1, 0, 1);
		rd->texture_clear(sc_probe_rev_prev, Color(0, 0, 0, 0), 0, 1, 0, 1);
		r_state.card_history_valid = true;
	}

	uint32_t feature_flags = 0;
	if (p_params.radiosity_enabled) {
		feature_flags |= 1u << 0u;
	}
	if (p_params.sky_light_enabled && p_params.sky_energy > 0.0f) {
		feature_flags |= 1u << 1u;
	}
	if (use_sky_octmap) {
		feature_flags |= 1u << 2u;
	}
	if (use_hw) {
		feature_flags |= 1u << 3u;
	}
	if (p_params.screen_traces_enabled) {
		feature_flags |= 1u << 4u;
	}
	if (p_params.radiance_cache_enabled) {
		feature_flags |= 1u << 5u;
	}
	if (p_params.short_range_ao_enabled) {
		feature_flags |= 1u << 6u;
	}
	if (reset_history) {
		feature_flags |= 1u << 7u;
	}
	if (p_params.far_field_enabled) {
		feature_flags |= 1u << 8u;
	}
	if (p_params.heightfield_enabled) {
		feature_flags |= 1u << 9u;
	}

	// PASS 1: UE-style Surface Cache Radiosity (4x4 Probe Trace -> Bilateral Spatial Filter -> Per-Texel Direct + Upsample Combine).
	{
		rd->draw_command_begin_label("Lumen Surface Cache Direct + Radiosity");
		CardRadiosityPushConstant pc = {};
		pc.light_count = p_scene_rt.get_light_count();
		pc.tile_size = LumenSurfaceCache::PAGE_SIZE;
		pc.columns = LumenSurfaceCache::COLUMNS;
		pc.frame_index = r_state.frame_index;
		pc.flags = feature_flags & 0xFu;
		pc.sky_energy = p_params.sky_energy;
		pc.radiance_border_size = p_params.radiance_border_size;
		pc.ibl_exposure = p_params.ibl_exposure;
		pc.sky_color[0] = p_params.sky_color.r;
		pc.sky_color[1] = p_params.sky_color.g;
		pc.sky_color[2] = p_params.sky_color.b;
		pc.sky_color[3] = 1.0f;

		// Pass 1A: Trace 8 stratified cosine-weighted hemisphere rays per 4x4 Radiosity Probe.
		{
			const int probe_mode = use_hw ? CARD_RAD_PROBE_TRACE_HW : CARD_RAD_PROBE_TRACE_SW;
			RID shader_rid = card_radiosity_shader.version_get_shader(card_radiosity_version, probe_mode);
			LocalVector<RD::Uniform> uniforms;
			uniforms.push_back(_make_sampler_tex(0, nearest_sampler, sc_albedo));
			uniforms.push_back(_make_sampler_tex(1, nearest_sampler, sc_normal));
			uniforms.push_back(_make_sampler_tex(4, nearest_sampler, sc_depth));
			uniforms.push_back(_make_sampler_tex(5, nearest_sampler, sc_owners));
			uniforms.push_back(_make_sampler_tex(6, nearest_sampler, sc_bounds));
			uniforms.push_back(_make_sampler_tex(7, nearest_sampler, sc_prev_radiance));
			uniforms.push_back(_make_sampler_tex(8, nearest_sampler, sc_probe_rad_prev));
			uniforms.push_back(_make_sampler_tex(9, nearest_sampler, sc_probe_rev_prev));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 10, sc_probe_rad));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 11, sc_probe_nd));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 12, sc_probe_rev));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 15, p_scene_rt.get_instance_buffer()));
			if (use_hw) {
				uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_ACCELERATION_STRUCTURE, 16, p_scene_rt.get_tlas()));
			} else {
				uniforms.push_back(_make_sampler_tex(24, linear_sampler, p_sdf->get_mesh_sdf_atlas()));
				uniforms.push_back(_make_sampler_tex(25, linear_sampler, p_sdf->get_global_sdf()));
				uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 26, p_sdf->get_instance_buffer()));
				uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 27, p_sdf->get_sdf_ubo()));
			}
			uniforms.push_back(_make_sampler_tex(17, linear_sampler, sky_tex));

			RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
			if (set.is_valid()) {
				RD::ComputeListID list = rd->compute_list_begin();
				rd->compute_list_bind_compute_pipeline(list, card_radiosity_pipeline[probe_mode]);
				rd->compute_list_bind_uniform_set(list, set, 0);
				rd->compute_list_set_push_constant(list, &pc, sizeof(pc));
				rd->compute_list_dispatch_threads(list, rad_probe_size.x, rad_probe_size.y, 1);
				rd->compute_list_end();
			}
		}

		// Pass 1B: 5x5 bilateral spatial filter across neighboring 4x4 probes within each card tile.
		{
			RID shader_rid = card_radiosity_shader.version_get_shader(card_radiosity_version, CARD_RAD_PROBE_FILTER);
			LocalVector<RD::Uniform> uniforms;
			uniforms.push_back(_make_sampler_tex(0, nearest_sampler, sc_probe_rad));
			uniforms.push_back(_make_sampler_tex(1, nearest_sampler, sc_probe_nd));
			uniforms.push_back(_make_sampler_tex(2, nearest_sampler, sc_bounds));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 3, sc_probe_rad_filt));

			RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
			if (set.is_valid()) {
				RD::ComputeListID list = rd->compute_list_begin();
				rd->compute_list_bind_compute_pipeline(list, card_radiosity_pipeline[CARD_RAD_PROBE_FILTER]);
				rd->compute_list_bind_uniform_set(list, set, 0);
				rd->compute_list_set_push_constant(list, &pc, sizeof(pc));
				rd->compute_list_dispatch_threads(list, rad_probe_size.x, rad_probe_size.y, 1);
				rd->compute_list_end();
			}
		}

		// Pass 1C: Per-texel shadowed direct lighting + bilinear bilateral radiosity probe upsampling.
		{
			const int combine_mode = use_hw ? CARD_RAD_COMBINE_HW : CARD_RAD_COMBINE_SW;
			RID shader_rid = card_radiosity_shader.version_get_shader(card_radiosity_version, combine_mode);
			LocalVector<RD::Uniform> uniforms;
			uniforms.push_back(_make_sampler_tex(0, nearest_sampler, sc_albedo));
			uniforms.push_back(_make_sampler_tex(1, nearest_sampler, sc_normal));
			uniforms.push_back(_make_sampler_tex(2, nearest_sampler, sc_orm));
			uniforms.push_back(_make_sampler_tex(3, nearest_sampler, sc_emission));
			uniforms.push_back(_make_sampler_tex(4, nearest_sampler, sc_depth));
			uniforms.push_back(_make_sampler_tex(5, nearest_sampler, sc_owners));
			uniforms.push_back(_make_sampler_tex(6, nearest_sampler, sc_bounds));
			uniforms.push_back(_make_sampler_tex(7, nearest_sampler, sc_probe_rad_filt));
			uniforms.push_back(_make_sampler_tex(8, nearest_sampler, sc_probe_nd));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 10, sc_direct));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 11, sc_radiosity));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 12, sc_radiance));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 13, sc_revisions));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 14, p_scene_rt.get_light_buffer()));
			if (use_hw) {
				uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_ACCELERATION_STRUCTURE, 16, p_scene_rt.get_tlas()));
			} else {
				uniforms.push_back(_make_sampler_tex(24, linear_sampler, p_sdf->get_mesh_sdf_atlas()));
				uniforms.push_back(_make_sampler_tex(25, linear_sampler, p_sdf->get_global_sdf()));
				uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 26, p_sdf->get_instance_buffer()));
				uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 27, p_sdf->get_sdf_ubo()));
			}

			RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
			if (set.is_valid()) {
				RD::ComputeListID list = rd->compute_list_begin();
				rd->compute_list_bind_compute_pipeline(list, card_radiosity_pipeline[combine_mode]);
				rd->compute_list_bind_uniform_set(list, set, 0);
				rd->compute_list_set_push_constant(list, &pc, sizeof(pc));
				rd->compute_list_dispatch_threads(list, atlas_size.x, atlas_size.y, 1);
				rd->compute_list_end();

				rd->texture_copy(sc_radiance, sc_prev_radiance, Vector3(), Vector3(), Vector3(atlas_size.x, atlas_size.y, 1), 0, 0, 0, 0);
				rd->texture_copy(sc_probe_rad, sc_probe_rad_prev, Vector3(), Vector3(), Vector3(rad_probe_size.x, rad_probe_size.y, 1), 0, 0, 0, 0);
				rd->texture_copy(sc_probe_rev, sc_probe_rev_prev, Vector3(), Vector3(), Vector3(rad_probe_size.x, rad_probe_size.y, 1), 0, 0, 0, 0);
			}
		}
		rd->draw_command_end_label();
	}

	if (!p_params.gi_enabled) {
		r_state.frame_index++;
		return;
	}

	if (r_state.last_size != screen_size || r_state.last_probe_spacing != probe_spacing) {
		p_buffers->clear_context(gi_scope);
		r_state.rc_history_valid = false;
	}

	// Quantize World Radiance Cache clipmap origins.
	const float c0_cell = 1.5f;
	const float c1_cell = 6.0f;
	const Vector3 c0_orig = _quantize_origin(p_params.cam_transform.origin, c0_cell);
	const Vector3 c1_orig = _quantize_origin(p_params.cam_transform.origin, c1_cell);

	const Size2i rc_size(512, 512);
	const RID rc_tex = p_buffers->create_texture(gi_scope, SNAME("radiance_cache"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, rc_size, 1);
	const RID rc_prev_tex = p_buffers->create_texture(gi_scope, SNAME("prev_radiance_cache"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, rc_size, 1);
	if (!r_state.rc_history_valid) {
		rd->texture_clear(rc_prev_tex, Color(0, 0, 0, 0), 0, 1, 0, 1);
		r_state.prev_cascade0_origin = c0_orig;
		r_state.prev_cascade1_origin = c1_orig;
	}

	// PASS 2: World-Space Radiance Cache.
	if (p_params.radiance_cache_enabled) {
		rd->draw_command_begin_label("Lumen World Radiance Cache");
		RID shader_rid = radiance_cache_shader.version_get_shader(radiance_cache_version, trace_mode);
		LocalVector<RD::Uniform> uniforms;
		uniforms.push_back(_make_sampler_tex(0, nearest_sampler, sc_radiance));
		uniforms.push_back(_make_sampler_tex(1, nearest_sampler, sc_albedo));
		uniforms.push_back(_make_sampler_tex(2, nearest_sampler, sc_normal));
		uniforms.push_back(_make_sampler_tex(3, nearest_sampler, sc_depth));
		uniforms.push_back(_make_sampler_tex(4, nearest_sampler, sc_owners));
		uniforms.push_back(_make_sampler_tex(5, nearest_sampler, sc_bounds));
		uniforms.push_back(_make_sampler_tex(6, nearest_sampler, rc_prev_tex));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 7, rc_tex));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 8, p_scene_rt.get_instance_buffer()));
		if (use_hw) {
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_ACCELERATION_STRUCTURE, 9, p_scene_rt.get_tlas()));
		} else {
			uniforms.push_back(_make_sampler_tex(24, linear_sampler, p_sdf->get_mesh_sdf_atlas()));
			uniforms.push_back(_make_sampler_tex(25, linear_sampler, p_sdf->get_global_sdf()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 26, p_sdf->get_instance_buffer()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 27, p_sdf->get_sdf_ubo()));
		}
		uniforms.push_back(_make_sampler_tex(10, linear_sampler, sky_tex));

		RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
		if (set.is_valid()) {
			RadianceCachePushConstant pc = {};
			pc.cascade0_origin_cell[0] = c0_orig.x;
			pc.cascade0_origin_cell[1] = c0_orig.y;
			pc.cascade0_origin_cell[2] = c0_orig.z;
			pc.cascade0_origin_cell[3] = c0_cell;
			pc.cascade1_origin_cell[0] = c1_orig.x;
			pc.cascade1_origin_cell[1] = c1_orig.y;
			pc.cascade1_origin_cell[2] = c1_orig.z;
			pc.cascade1_origin_cell[3] = c1_cell;
			pc.prev_cascade0_origin[0] = r_state.prev_cascade0_origin.x;
			pc.prev_cascade0_origin[1] = r_state.prev_cascade0_origin.y;
			pc.prev_cascade0_origin[2] = r_state.prev_cascade0_origin.z;
			pc.prev_cascade1_origin[0] = r_state.prev_cascade1_origin.x;
			pc.prev_cascade1_origin[1] = r_state.prev_cascade1_origin.y;
			pc.prev_cascade1_origin[2] = r_state.prev_cascade1_origin.z;
			pc.sky_color[0] = p_params.sky_color.r;
			pc.sky_color[1] = p_params.sky_color.g;
			pc.sky_color[2] = p_params.sky_color.b;
			pc.sky_color[3] = 1.0f;
			pc.tile_size = LumenSurfaceCache::PAGE_SIZE;
			pc.columns = LumenSurfaceCache::COLUMNS;
			pc.frame_index = r_state.frame_index;
			pc.flags = (!r_state.rc_history_valid ? 1u : 0u) | (feature_flags & 0xEu);
			pc.sky_energy = p_params.sky_energy;
			pc.radiance_border_size = p_params.radiance_border_size;
			pc.ibl_exposure = p_params.ibl_exposure;
			pc.update_slice = r_state.frame_index & 3u;

			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, radiance_cache_pipeline[trace_mode]);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_set_push_constant(list, &pc, sizeof(pc));
			rd->compute_list_dispatch_threads(list, rc_size.x, rc_size.y, 1);
			rd->compute_list_end();

			rd->texture_copy(rc_tex, rc_prev_tex, Vector3(), Vector3(), Vector3(rc_size.x, rc_size.y, 1), 0, 0, 0, 0);
			r_state.prev_cascade0_origin = c0_orig;
			r_state.prev_cascade1_origin = c1_orig;
			r_state.rc_history_valid = true;
		}
		rd->draw_command_end_label();
	}

	// Prepare LumenUBO.
	const Transform3D inv_cam = p_params.cam_transform.affine_inverse();
	const Projection inv_proj = p_params.cam_projection.inverse();
	const Projection cur_view_proj = p_params.cam_projection * Projection(inv_cam);
	LumenUBOData ubo_data = {};
	_store_mat4(inv_proj, ubo_data.inv_projection);
	_store_mat4(p_params.cam_projection, ubo_data.projection);
	_store_xform(p_params.cam_transform, ubo_data.cam_transform);
	_store_xform(inv_cam, ubo_data.inv_cam_transform);
	_store_mat4(r_state.history_valid ? r_state.prev_view_proj : cur_view_proj, ubo_data.prev_view_proj);
	ubo_data.cascade0_origin_cell[0] = c0_orig.x;
	ubo_data.cascade0_origin_cell[1] = c0_orig.y;
	ubo_data.cascade0_origin_cell[2] = c0_orig.z;
	ubo_data.cascade0_origin_cell[3] = c0_cell;
	ubo_data.cascade1_origin_cell[0] = c1_orig.x;
	ubo_data.cascade1_origin_cell[1] = c1_orig.y;
	ubo_data.cascade1_origin_cell[2] = c1_orig.z;
	ubo_data.cascade1_origin_cell[3] = c1_cell;
	ubo_data.sky_color_energy[0] = p_params.sky_color.r;
	ubo_data.sky_color_energy[1] = p_params.sky_color.g;
	ubo_data.sky_color_energy[2] = p_params.sky_color.b;
	ubo_data.sky_color_energy[3] = p_params.sky_energy;
	ubo_data.sky_params[0] = p_params.radiance_border_size;
	ubo_data.sky_params[1] = p_params.ibl_exposure;
	ubo_data.sky_params[2] = p_params.gi_energy;
	ubo_data.sky_params[3] = p_params.z_near;
	ubo_data.screen_probe_size[0] = uint32_t(screen_size.x);
	ubo_data.screen_probe_size[1] = uint32_t(screen_size.y);
	ubo_data.screen_probe_size[2] = uint32_t(probe_grid.x);
	ubo_data.screen_probe_size[3] = uint32_t(probe_grid.y);
	ubo_data.card_frame_params[0] = LumenSurfaceCache::PAGE_SIZE;
	ubo_data.card_frame_params[1] = LumenSurfaceCache::COLUMNS;
	ubo_data.card_frame_params[2] = r_state.frame_index;
	ubo_data.card_frame_params[3] = probe_spacing;
	ubo_data.flags[0] = feature_flags;
	ubo_data.flags[1] = p_scene_rt.get_light_count();
	ubo_data.flags[2] = uint32_t(p_params.quality);
	ubo_data.flags[3] = uint32_t(p_params.gather_method);
	if (p_sdf && p_sdf->has_hair_voxels()) {
		memcpy(ubo_data.hair_min_en, p_sdf->get_hair_min_en(), sizeof(float) * 4);
		memcpy(ubo_data.hair_inv_sz, p_sdf->get_hair_inv_sz(), sizeof(float) * 4);
	}
	if (p_sdf && p_sdf->has_heightfield() && p_params.heightfield_enabled) {
		memcpy(ubo_data.hf_origin_inv_sz, p_sdf->get_hf_origin_inv_size(), sizeof(float) * 4);
		memcpy(ubo_data.hf_y_meta, p_sdf->get_hf_y_meta(), sizeof(float) * 4);
	}
	rd->buffer_update(ubo, 0, sizeof(ubo_data), &ubo_data);

	const RID black_2d = tex_storage->texture_rd_get_default(RendererRD::TextureStorage::DEFAULT_RD_TEXTURE_BLACK);
	const RID black_3d = tex_storage->texture_rd_get_default(RendererRD::TextureStorage::DEFAULT_RD_TEXTURE_3D_BLACK);
	const RID hair_tex = (p_sdf && p_sdf->get_hair_voxel_tex().is_valid()) ? p_sdf->get_hair_voxel_tex() : black_3d;
	const RID hf_tex = (p_sdf && p_sdf->get_heightfield_tex().is_valid()) ? p_sdf->get_heightfield_tex() : black_2d;

	// PASS 2B: Translucency Volume GI (32x18x32 RGBA16F frustum irradiance grid for Volumetric Fog & Translucency).
	{
		RD::TextureFormat tv_fmt;
		tv_fmt.texture_type = RD::TEXTURE_TYPE_3D;
		tv_fmt.format = RD::DATA_FORMAT_R16G16B16A16_SFLOAT;
		tv_fmt.width = 32;
		tv_fmt.height = 18;
		tv_fmt.depth = 32;
		tv_fmt.mipmaps = 1;
		tv_fmt.array_layers = 1;
		tv_fmt.samples = RD::TEXTURE_SAMPLES_1;
		tv_fmt.usage_bits = tex_usage;
		const RID tv_tex = p_buffers->create_texture_from_format(gi_scope, SNAME("translucency_volume"), tv_fmt);
		const RID tv_prev = p_buffers->create_texture_from_format(gi_scope, SNAME("prev_translucency_volume"), tv_fmt);
		if (!r_state.tv_history_valid) {
			rd->texture_clear(tv_prev, Color(0, 0, 0, 0), 0, 1, 0, 1);
			r_state.tv_history_valid = true;
		}
		rd->draw_command_begin_label("Lumen Translucency Volume GI");
		RID shader_rid = translucency_volume_shader.version_get_shader(translucency_volume_version, trace_mode);
		LocalVector<RD::Uniform> uniforms;
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
		uniforms.push_back(_make_sampler_tex(1, nearest_sampler, sc_radiance));
		uniforms.push_back(_make_sampler_tex(2, nearest_sampler, sc_albedo));
		uniforms.push_back(_make_sampler_tex(3, nearest_sampler, sc_normal));
		uniforms.push_back(_make_sampler_tex(4, nearest_sampler, sc_depth));
		uniforms.push_back(_make_sampler_tex(5, nearest_sampler, sc_owners));
		uniforms.push_back(_make_sampler_tex(6, nearest_sampler, sc_bounds));
		uniforms.push_back(_make_sampler_tex(7, nearest_sampler, rc_tex));
		uniforms.push_back(_make_sampler_tex(8, linear_sampler, sky_tex));
		uniforms.push_back(_make_sampler_tex(9, linear_sampler, tv_prev));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 10, p_scene_rt.get_instance_buffer()));
		if (use_hw) {
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_ACCELERATION_STRUCTURE, 11, p_scene_rt.get_tlas()));
		} else {
			uniforms.push_back(_make_sampler_tex(24, linear_sampler, p_sdf->get_mesh_sdf_atlas()));
			uniforms.push_back(_make_sampler_tex(25, linear_sampler, p_sdf->get_global_sdf()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 26, p_sdf->get_instance_buffer()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 27, p_sdf->get_sdf_ubo()));
		}
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 12, tv_tex));
		RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
		if (set.is_valid()) {
			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, translucency_volume_pipeline[trace_mode]);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_dispatch_threads(list, 32, 18, 32);
			rd->compute_list_end();
			rd->texture_copy(tv_tex, tv_prev, Vector3(), Vector3(), Vector3(32, 18, 32), 0, 0, 0, 0);
		}
		rd->draw_command_end_label();
	}

	// Allocate screen-probe, ReSTIR & GI textures.
	const Size2i probe_rad_size(probe_grid.x * 8, probe_grid.y * 8);
	const Size2i probe_sh_size(probe_grid.x * 2, probe_grid.y * 2);

	const RID rc_tex_live = rc_tex;
	const RID probe_rad = p_buffers->create_texture(gi_scope, SNAME("probe_radiance"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, probe_rad_size, 1);
	const RID prev_probe_rad = p_buffers->create_texture(gi_scope, SNAME("prev_probe_radiance"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, probe_rad_size, 1);
	const RID probe_pos = p_buffers->create_texture(gi_scope, SNAME("probe_pos"), RD::DATA_FORMAT_R32G32B32A32_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, probe_grid, 1);
	const RID probe_normal = p_buffers->create_texture(gi_scope, SNAME("probe_normal"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, probe_grid, 1);
	const RID probe_hit_source = p_buffers->create_texture(gi_scope, SNAME("hit_source"), RD::DATA_FORMAT_R8G8B8A8_UNORM, tex_usage, RD::TEXTURE_SAMPLES_1, probe_grid, 1);
	const RID probe_sh = p_buffers->create_texture(gi_scope, SNAME("probe_sh"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, probe_sh_size, 1);
	const RID gather_diag = p_buffers->create_texture(gi_scope, SNAME("gather_diag"), RD::DATA_FORMAT_R8G8B8A8_UNORM, tex_usage, RD::TEXTURE_SAMPLES_1, Size2i(16, 16), 1);

	const RID short_range_ao = p_buffers->create_texture(gi_scope, SNAME("short_range_ao"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID prev_ao = p_buffers->create_texture(gi_scope, SNAME("prev_ao"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID raw_gi = p_buffers->create_texture(gi_scope, SNAME("raw_gi"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID prev_gi = p_buffers->create_texture(gi_scope, SNAME("prev_gi"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID diffuse_indirect = p_buffers->create_texture(gi_scope, SNAME("diffuse_indirect"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID foliage_backface = p_buffers->create_texture(gi_scope, SNAME("foliage_backface"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID normal_depth = p_buffers->create_texture(gi_scope, SNAME("normal_depth"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID prev_normal_depth = p_buffers->create_texture(gi_scope, SNAME("prev_normal_depth"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID prev_scene_color = p_buffers->create_texture(gi_scope, SNAME("prev_scene_color"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);

	if (reset_history) {
		rd->texture_clear(prev_probe_rad, Color(0, 0, 0, 0), 0, 1, 0, 1);
		rd->texture_clear(prev_ao, Color(0, 1, 0, 1), 0, 1, 0, 1);
		rd->texture_clear(prev_gi, Color(0, 0, 0, 0), 0, 1, 0, 1);
		rd->texture_clear(prev_normal_depth, Color(0, 0, 0, 0), 0, 1, 0, 1);
		rd->texture_clear(prev_scene_color, Color(0, 0, 0, 0), 0, 1, 0, 1);
	}

	const RID def_albedo = p_buffers->get_texture(def_scope, SNAME("albedo_metallic"));
	const RID def_normal = p_buffers->get_texture(def_scope, SNAME("normal_roughness"));
	const RID def_material = p_buffers->get_texture(def_scope, SNAME("material"));
	const RID def_depth = p_buffers->get_texture(def_scope, SNAME("depth"));
	const RID def_instance = p_buffers->get_texture(def_scope, SNAME("instance"));
	const RID def_velocity = p_buffers->get_texture(def_scope, SNAME("velocity"));
	const RID def_props = p_buffers->get_texture(def_scope, SNAME("instance_properties"));

	// Determine active Final Gather Method with UE-matching Vulkan HW capability gate for ReSTIR.
	const bool use_restir = (p_params.gather_method == RSE::ENV_LUMEN_GATHER_RESTIR) && use_hw && hw_supported && restir_gather_version.is_valid();
	const bool use_irradiance_field = (p_params.gather_method == RSE::ENV_LUMEN_GATHER_IRRADIANCE_FIELD);
	const bool use_screen_probe = !use_restir && !use_irradiance_field;

	// Diagnostic signature: R=ScreenProbe, G=IrradianceField, B=ReSTIR, A=1.0
	rd->texture_clear(gather_diag, Color(use_screen_probe ? 1.0f : 0.0f, use_irradiance_field ? 1.0f : 0.0f, use_restir ? 1.0f : 0.0f, 1.0f), 0, 1, 0, 1);

	if (use_screen_probe) {
		// PASS 3: Screen Probe Placement + Importance Sampling + Hybrid Screen/HW/SW Tracing.
		{
			rd->draw_command_begin_label("Lumen Screen Probe Trace");
			RID shader_rid = probe_trace_shader.version_get_shader(probe_trace_version, trace_mode);
			LocalVector<RD::Uniform> uniforms;
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
			uniforms.push_back(_make_sampler_tex(1, nearest_sampler, def_normal));
			uniforms.push_back(_make_sampler_tex(2, nearest_sampler, def_depth));
			uniforms.push_back(_make_sampler_tex(3, nearest_sampler, def_instance));
			uniforms.push_back(_make_sampler_tex(4, linear_sampler, prev_scene_color));
			uniforms.push_back(_make_sampler_tex(5, nearest_sampler, sc_radiance));
			uniforms.push_back(_make_sampler_tex(6, nearest_sampler, sc_albedo));
			uniforms.push_back(_make_sampler_tex(7, nearest_sampler, sc_normal));
			uniforms.push_back(_make_sampler_tex(8, nearest_sampler, sc_depth));
			uniforms.push_back(_make_sampler_tex(9, nearest_sampler, sc_owners));
			uniforms.push_back(_make_sampler_tex(10, nearest_sampler, sc_bounds));
			uniforms.push_back(_make_sampler_tex(11, nearest_sampler, rc_tex_live));
			uniforms.push_back(_make_sampler_tex(12, linear_sampler, sky_tex));
			uniforms.push_back(_make_sampler_tex(13, nearest_sampler, prev_probe_rad));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 14, p_scene_rt.get_instance_buffer()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 15, p_scene_rt.get_light_buffer()));
			if (use_hw) {
				uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_ACCELERATION_STRUCTURE, 16, p_scene_rt.get_tlas()));
			} else {
				uniforms.push_back(_make_sampler_tex(24, linear_sampler, p_sdf->get_mesh_sdf_atlas()));
				uniforms.push_back(_make_sampler_tex(25, linear_sampler, p_sdf->get_global_sdf()));
				uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 26, p_sdf->get_instance_buffer()));
				uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 27, p_sdf->get_sdf_ubo()));
			}
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 17, probe_rad));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 18, probe_pos));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 19, probe_normal));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 20, probe_hit_source));
			uniforms.push_back(_make_sampler_tex(21, linear_sampler, hair_tex));
			uniforms.push_back(_make_sampler_tex(22, linear_sampler, hf_tex));

			RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
			if (set.is_valid()) {
				RD::ComputeListID list = rd->compute_list_begin();
				rd->compute_list_bind_compute_pipeline(list, probe_trace_pipeline[trace_mode]);
				rd->compute_list_bind_uniform_set(list, set, 0);
				rd->compute_list_dispatch(list, probe_grid.x, probe_grid.y, 1);
				rd->compute_list_end();

				rd->texture_copy(probe_rad, prev_probe_rad, Vector3(), Vector3(), Vector3(probe_rad_size.x, probe_rad_size.y, 1), 0, 0, 0, 0);
			}
			rd->draw_command_end_label();
		}

		// PASS 4: Screen Probe Spatial Filter + SH Projection.
		{
			rd->draw_command_begin_label("Lumen Screen Probe Filter");
			RID shader_rid = probe_filter_shader.version_get_shader(probe_filter_version, 0);
			LocalVector<RD::Uniform> uniforms;
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
			uniforms.push_back(_make_sampler_tex(1, nearest_sampler, probe_rad));
			uniforms.push_back(_make_sampler_tex(2, nearest_sampler, probe_pos));
			uniforms.push_back(_make_sampler_tex(3, nearest_sampler, probe_normal));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 4, probe_sh));

			RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
			if (set.is_valid()) {
				RD::ComputeListID list = rd->compute_list_begin();
				rd->compute_list_bind_compute_pipeline(list, probe_filter_pipeline);
				rd->compute_list_bind_uniform_set(list, set, 0);
				rd->compute_list_dispatch_threads(list, probe_grid.x, probe_grid.y, 1);
				rd->compute_list_end();
			}
			rd->draw_command_end_label();
		}
	}

	// PASS 5: Short-Range Bent Normal & Contact AO.
	{
		rd->draw_command_begin_label("Lumen Short Range AO");
		RID shader_rid = short_range_ao_shader.version_get_shader(short_range_ao_version, trace_mode);
		LocalVector<RD::Uniform> uniforms;
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
		uniforms.push_back(_make_sampler_tex(1, nearest_sampler, def_normal));
		uniforms.push_back(_make_sampler_tex(2, nearest_sampler, def_depth));
		uniforms.push_back(_make_sampler_tex(3, nearest_sampler, def_instance));
		uniforms.push_back(_make_sampler_tex(4, nearest_sampler, def_velocity));
		uniforms.push_back(_make_sampler_tex(5, linear_sampler, prev_ao));
		uniforms.push_back(_make_sampler_tex(6, linear_sampler, prev_normal_depth));
		if (use_hw) {
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_ACCELERATION_STRUCTURE, 7, p_scene_rt.get_tlas()));
		} else {
			uniforms.push_back(_make_sampler_tex(24, linear_sampler, p_sdf->get_mesh_sdf_atlas()));
			uniforms.push_back(_make_sampler_tex(25, linear_sampler, p_sdf->get_global_sdf()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 26, p_sdf->get_instance_buffer()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 27, p_sdf->get_sdf_ubo()));
		}
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 8, short_range_ao));
		uniforms.push_back(_make_sampler_tex(9, linear_sampler, hair_tex));

		RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
		if (set.is_valid()) {
			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, short_range_ao_pipeline[trace_mode]);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_dispatch_threads(list, screen_size.x, screen_size.y, 1);
			rd->compute_list_end();

			rd->texture_copy(short_range_ao, prev_ao, Vector3(), Vector3(), Vector3(screen_size.x, screen_size.y, 1), 0, 0, 0, 0);
		}
		rd->draw_command_end_label();
	}

	// PASS 6A: Final Gather Integration (Screen Probe / Irradiance Field / Experimental ReSTIR).
	if (use_restir) {
		const RID res_pos = p_buffers->create_texture(gi_scope, SNAME("restir_pos_m"), RD::DATA_FORMAT_R32G32B32A32_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
		const RID prev_res_pos = p_buffers->create_texture(gi_scope, SNAME("prev_restir_pos_m"), RD::DATA_FORMAT_R32G32B32A32_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
		const RID res_rad = p_buffers->create_texture(gi_scope, SNAME("restir_rad_w"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
		const RID prev_res_rad = p_buffers->create_texture(gi_scope, SNAME("prev_restir_rad_w"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
		if (reset_history) {
			rd->texture_clear(prev_res_pos, Color(0, 0, 0, 0), 0, 1, 0, 1);
			rd->texture_clear(prev_res_rad, Color(0, 0, 0, 0), 0, 1, 0, 1);
		}
		{
			rd->draw_command_begin_label("Lumen ReSTIR Initial + Temporal Reuse");
			RID shader_rid = restir_gather_shader.version_get_shader(restir_gather_version, RESTIR_MODE_TEMPORAL);
			LocalVector<RD::Uniform> uniforms;
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
			uniforms.push_back(_make_sampler_tex(1, nearest_sampler, def_normal));
			uniforms.push_back(_make_sampler_tex(2, nearest_sampler, def_depth));
			uniforms.push_back(_make_sampler_tex(3, nearest_sampler, def_instance));
			uniforms.push_back(_make_sampler_tex(4, nearest_sampler, def_velocity));
			uniforms.push_back(_make_sampler_tex(5, nearest_sampler, sc_radiance));
			uniforms.push_back(_make_sampler_tex(6, nearest_sampler, sc_albedo));
			uniforms.push_back(_make_sampler_tex(7, nearest_sampler, sc_normal));
			uniforms.push_back(_make_sampler_tex(8, nearest_sampler, sc_depth));
			uniforms.push_back(_make_sampler_tex(9, nearest_sampler, sc_owners));
			uniforms.push_back(_make_sampler_tex(10, nearest_sampler, sc_bounds));
			uniforms.push_back(_make_sampler_tex(11, linear_sampler, sky_tex));
			uniforms.push_back(_make_sampler_tex(12, nearest_sampler, prev_res_pos));
			uniforms.push_back(_make_sampler_tex(13, nearest_sampler, prev_res_rad));
			uniforms.push_back(_make_sampler_tex(14, nearest_sampler, prev_normal_depth));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 15, p_scene_rt.get_instance_buffer()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_ACCELERATION_STRUCTURE, 16, p_scene_rt.get_tlas()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 17, res_pos));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 18, res_rad));
			RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
			if (set.is_valid()) {
				RD::ComputeListID list = rd->compute_list_begin();
				rd->compute_list_bind_compute_pipeline(list, restir_gather_pipeline[RESTIR_MODE_TEMPORAL]);
				rd->compute_list_bind_uniform_set(list, set, 0);
				rd->compute_list_dispatch_threads(list, screen_size.x, screen_size.y, 1);
				rd->compute_list_end();
				rd->texture_copy(res_pos, prev_res_pos, Vector3(), Vector3(), Vector3(screen_size.x, screen_size.y, 1), 0, 0, 0, 0);
				rd->texture_copy(res_rad, prev_res_rad, Vector3(), Vector3(), Vector3(screen_size.x, screen_size.y, 1), 0, 0, 0, 0);
			}
			rd->draw_command_end_label();
		}
		{
			rd->draw_command_begin_label("Lumen ReSTIR Spatial Reuse");
			RID shader_rid = restir_gather_shader.version_get_shader(restir_gather_version, RESTIR_MODE_SPATIAL);
			LocalVector<RD::Uniform> uniforms;
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
			uniforms.push_back(_make_sampler_tex(1, nearest_sampler, def_normal));
			uniforms.push_back(_make_sampler_tex(2, nearest_sampler, def_depth));
			uniforms.push_back(_make_sampler_tex(3, nearest_sampler, def_instance));
			uniforms.push_back(_make_sampler_tex(4, nearest_sampler, def_velocity));
			uniforms.push_back(_make_sampler_tex(5, nearest_sampler, res_pos));
			uniforms.push_back(_make_sampler_tex(6, nearest_sampler, res_rad));
			uniforms.push_back(_make_sampler_tex(7, nearest_sampler, short_range_ao));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 8, raw_gi));
			RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
			if (set.is_valid()) {
				RD::ComputeListID list = rd->compute_list_begin();
				rd->compute_list_bind_compute_pipeline(list, restir_gather_pipeline[RESTIR_MODE_SPATIAL]);
				rd->compute_list_bind_uniform_set(list, set, 0);
				rd->compute_list_dispatch_threads(list, screen_size.x, screen_size.y, 1);
				rd->compute_list_end();
			}
			rd->draw_command_end_label();
		}
	} else if (use_irradiance_field) {
		rd->draw_command_begin_label("Lumen Irradiance Field Gather");
		RID shader_rid = gi_integrate_shader.version_get_shader(gi_integrate_version, INTEGRATE_MODE_IRRADIANCE_FIELD);
		LocalVector<RD::Uniform> uniforms;
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
		uniforms.push_back(_make_sampler_tex(2, nearest_sampler, def_normal));
		uniforms.push_back(_make_sampler_tex(4, nearest_sampler, def_depth));
		uniforms.push_back(_make_sampler_tex(5, nearest_sampler, def_instance));
		uniforms.push_back(_make_sampler_tex(6, nearest_sampler, def_velocity));
		uniforms.push_back(_make_sampler_tex(7, nearest_sampler, rc_tex_live));
		uniforms.push_back(_make_sampler_tex(10, nearest_sampler, short_range_ao));
		uniforms.push_back(_make_sampler_tex(11, linear_sampler, prev_gi));
		uniforms.push_back(_make_sampler_tex(12, linear_sampler, prev_normal_depth));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 14, raw_gi));
		uniforms.push_back(_make_sampler_tex(19, nearest_sampler, def_props));

		RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
		if (set.is_valid()) {
			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, gi_integrate_pipeline[INTEGRATE_MODE_IRRADIANCE_FIELD]);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_dispatch_threads(list, screen_size.x, screen_size.y, 1);
			rd->compute_list_end();
		}
		rd->draw_command_end_label();
	} else {
		rd->draw_command_begin_label("Lumen GI Temporal Integrate");
		RID shader_rid = gi_integrate_shader.version_get_shader(gi_integrate_version, INTEGRATE_MODE_TEMPORAL);
		LocalVector<RD::Uniform> uniforms;
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
		uniforms.push_back(_make_sampler_tex(2, nearest_sampler, def_normal));
		uniforms.push_back(_make_sampler_tex(4, nearest_sampler, def_depth));
		uniforms.push_back(_make_sampler_tex(5, nearest_sampler, def_instance));
		uniforms.push_back(_make_sampler_tex(6, nearest_sampler, def_velocity));
		uniforms.push_back(_make_sampler_tex(7, nearest_sampler, probe_sh));
		uniforms.push_back(_make_sampler_tex(8, nearest_sampler, probe_pos));
		uniforms.push_back(_make_sampler_tex(9, nearest_sampler, probe_normal));
		uniforms.push_back(_make_sampler_tex(10, nearest_sampler, short_range_ao));
		uniforms.push_back(_make_sampler_tex(11, linear_sampler, prev_gi));
		uniforms.push_back(_make_sampler_tex(12, linear_sampler, prev_normal_depth));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 14, raw_gi));

		RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
		if (set.is_valid()) {
			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, gi_integrate_pipeline[INTEGRATE_MODE_TEMPORAL]);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_dispatch_threads(list, screen_size.x, screen_size.y, 1);
			rd->compute_list_end();
		}
		rd->draw_command_end_label();
	}

	// PASS 6B: Edge-Stopping Spatial Denoise + Special Material (Foliage/SSS) + Composite into HDR scene color.
	{
		rd->draw_command_begin_label("Lumen GI Spatial Filter + Composite");
		RID shader_rid = gi_integrate_shader.version_get_shader(gi_integrate_version, INTEGRATE_MODE_SPATIAL_COMPOSITE);
		const RID scene_color = p_buffers->get_internal_texture(0);
		LocalVector<RD::Uniform> uniforms;
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
		uniforms.push_back(_make_sampler_tex(1, nearest_sampler, def_albedo));
		uniforms.push_back(_make_sampler_tex(2, nearest_sampler, def_normal));
		uniforms.push_back(_make_sampler_tex(3, nearest_sampler, def_material));
		uniforms.push_back(_make_sampler_tex(4, nearest_sampler, def_depth));
		uniforms.push_back(_make_sampler_tex(5, nearest_sampler, def_instance));
		uniforms.push_back(_make_sampler_tex(13, nearest_sampler, raw_gi));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 15, diffuse_indirect));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 16, normal_depth));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 17, scene_color));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 18, prev_scene_color));
		uniforms.push_back(_make_sampler_tex(19, nearest_sampler, def_props));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 20, foliage_backface));
		uniforms.push_back(_make_sampler_tex(21, nearest_sampler, rc_tex_live));

		RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
		if (set.is_valid()) {
			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, gi_integrate_pipeline[INTEGRATE_MODE_SPATIAL_COMPOSITE]);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_dispatch_threads(list, screen_size.x, screen_size.y, 1);
			rd->compute_list_end();

			rd->texture_copy(raw_gi, prev_gi, Vector3(), Vector3(), Vector3(screen_size.x, screen_size.y, 1), 0, 0, 0, 0);
			rd->texture_copy(normal_depth, prev_normal_depth, Vector3(), Vector3(), Vector3(screen_size.x, screen_size.y, 1), 0, 0, 0, 0);
		}
		rd->draw_command_end_label();
	}

	r_state.prev_view_proj = cur_view_proj;
	r_state.prev_cam_transform = p_params.cam_transform;
	r_state.last_size = screen_size;
	r_state.last_probe_spacing = probe_spacing;
	r_state.history_valid = true;
	r_state.frame_index++;
}
