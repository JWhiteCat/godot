/**************************************************************************/
/*  lumen_reflections.cpp                                                 */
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

#include "lumen_reflections.h"

#include "lumen_surface_cache.h"

#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/texture_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"

using namespace RendererSceneRenderImplementation;

namespace {

struct LumenReflUBOData {
	float inv_projection[16];
	float projection[16];
	float cam_transform[16];
	float inv_cam_transform[16];
	float prev_view_proj[16];
	float cascade0_origin_cell[4];
	float cascade1_origin_cell[4];
	float sky_color_energy[4];
	float sky_params[4];
	uint32_t screen_params[4];
	uint32_t trace_params[4];
	uint32_t flags[4];
};
static_assert(sizeof(LumenReflUBOData) == 432);

static void _store_mat4(const Projection &p_mtx, float *r_out) {
	for (int c = 0; c < 4; c++) {
		for (int r = 0; r < 4; r++) {
			r_out[c * 4 + r] = p_mtx.columns[c][r];
		}
	}
}

static void _store_xform(const Transform3D &p_xf, float *r_out) {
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

static RD::Uniform _make_sampler_tex(uint32_t p_binding, RID p_sampler, RID p_tex) {
	RD::Uniform u;
	u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
	u.binding = p_binding;
	u.append_id(p_sampler);
	u.append_id(p_tex);
	return u;
}

} // namespace

LumenReflections::LumenReflections() {
	RD *rd = RD::get_singleton();
	hw_supported = rd && rd->has_feature(RD::SUPPORTS_RAY_QUERY) && rd->has_feature(RD::SUPPORTS_BUFFER_DEVICE_ADDRESS);

	Vector<String> modes;
	modes.push_back("\n#define MODE_REFLECTION_TRACE\n#define LUMEN_TRACE_HARDWARE\n");
	modes.push_back("\n#define MODE_REFLECTION_TRACE\n#define LUMEN_TRACE_SOFTWARE\n");
	modes.push_back("\n#define MODE_REFLECTION_RESOLVE\n");
	shader.initialize(modes);
	version = shader.version_create();

	if (hw_supported) {
		pipelines[MODE_TRACE_HW] = rd->compute_pipeline_create(shader.version_get_shader(version, MODE_TRACE_HW));
	}
	pipelines[MODE_TRACE_SW] = rd->compute_pipeline_create(shader.version_get_shader(version, MODE_TRACE_SW));
	pipelines[MODE_RESOLVE] = rd->compute_pipeline_create(shader.version_get_shader(version, MODE_RESOLVE));

	ubo = rd->uniform_buffer_create(sizeof(LumenReflUBOData));
}

LumenReflections::~LumenReflections() {
	RD *rd = RD::get_singleton();
	if (ubo.is_valid()) {
		rd->free_rid(ubo);
	}
	shader.version_free(version);
}

void LumenReflections::render(
		const Ref<RenderSceneBuffersRD> &p_buffers,
		LumenReflectionState &r_state,
		const LumenGIState &p_gi_state,
		const LumenSceneRT &p_scene_rt,
		const LumenSDF *p_sdf,
		const LumenReflectionParams &p_params) {
	if (p_buffers.is_null()) {
		return;
	}
	const StringName sc_scope = SNAME("lumen_surface_cache");
	const StringName def_scope = SNAME("lumen_deferred");
	const StringName gi_scope = SNAME("lumen_gi");
	const StringName refl_scope = SNAME("lumen_reflections");

	if (!p_buffers->has_texture(def_scope, SNAME("depth")) || !p_buffers->has_texture(sc_scope, SNAME("radiance"))) {
		return;
	}

	RD *rd = RD::get_singleton();
	RendererRD::MaterialStorage *mat_storage = RendererRD::MaterialStorage::get_singleton();
	RendererRD::TextureStorage *tex_storage = RendererRD::TextureStorage::get_singleton();
	UniformSetCacheRD *us_cache = UniformSetCacheRD::get_singleton();

	const RID nearest_sampler = mat_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RID linear_sampler = mat_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RID black_2d = tex_storage->texture_rd_get_default(RendererRD::TextureStorage::DEFAULT_RD_TEXTURE_BLACK);
	RID sky_tex = tex_storage->texture_rd_get_default(RendererRD::TextureStorage::DEFAULT_RD_TEXTURE_2D_ARRAY_BLACK);
	bool use_sky_octmap = false;
	if (p_params.use_sky_octmap && p_params.sky_octmap.is_valid()) {
		if (rd->texture_get_format(p_params.sky_octmap).texture_type == RD::TEXTURE_TYPE_2D_ARRAY) {
			sky_tex = p_params.sky_octmap;
			use_sky_octmap = true;
		}
	}

	const bool use_hw = p_params.hardware_tracing && hw_supported && p_scene_rt.has_valid_tlas();
	if (!use_hw && !p_sdf) {
		return;
	}
	const int trace_mode = use_hw ? MODE_TRACE_HW : MODE_TRACE_SW;
	const Size2i screen_size = p_buffers->get_internal_size();

	if (r_state.last_size != screen_size) {
		p_buffers->clear_context(refl_scope);
		r_state.history_valid = false;
	}

	bool reset_history = !r_state.history_valid;
	if (!reset_history) {
		const float cam_move = r_state.prev_cam_transform.origin.distance_to(p_params.cam_transform.origin);
		const float fwd_dot = (-r_state.prev_cam_transform.basis.get_column(2)).dot(-p_params.cam_transform.basis.get_column(2));
		if (cam_move > 8.0f || fwd_dot < 0.5f) {
			reset_history = true;
		}
	}

	const uint32_t tex_usage = RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT | RD::TEXTURE_USAGE_CAN_COPY_TO_BIT;
	const RID raw_specular = p_buffers->create_texture(refl_scope, SNAME("raw_specular"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID shading_mode = p_buffers->create_texture(refl_scope, SNAME("shading_mode"), RD::DATA_FORMAT_R8G8B8A8_UNORM, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID specular_indirect = p_buffers->create_texture(refl_scope, SNAME("specular_indirect"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID prev_specular = p_buffers->create_texture(refl_scope, SNAME("prev_specular"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID prev_specular_read = p_buffers->create_texture(refl_scope, SNAME("prev_specular_read"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID normal_depth = p_buffers->create_texture(refl_scope, SNAME("normal_depth"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID prev_normal_depth = p_buffers->create_texture(refl_scope, SNAME("prev_normal_depth"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID prev_scene_color = p_buffers->create_texture(refl_scope, SNAME("prev_scene_color"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID far_hit_evidence = p_buffers->create_texture(refl_scope, SNAME("far_hit_evidence"), RD::DATA_FORMAT_R32G32B32A32_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);

	if (reset_history) {
		rd->texture_clear(prev_specular_read, Color(0, 0, 0, 0), 0, 1, 0, 1);
		rd->texture_clear(prev_normal_depth, Color(0, 0, 0, 0), 0, 1, 0, 1);
		rd->texture_clear(prev_scene_color, Color(0, 0, 0, 0), 0, 1, 0, 1);
	}

	const bool has_gi_tex = p_params.gi_enabled && p_buffers->has_texture(gi_scope, SNAME("diffuse_indirect"));
	const bool has_rc_tex = p_params.gi_enabled && p_params.radiance_cache_enabled && p_buffers->has_texture(gi_scope, SNAME("radiance_cache"));
	const RID gi_tex = has_gi_tex ? p_buffers->get_texture(gi_scope, SNAME("diffuse_indirect")) : black_2d;
	const RID rc_tex = has_rc_tex ? p_buffers->get_texture(gi_scope, SNAME("radiance_cache")) : black_2d;

	uint32_t feature_flags = 0;
	if (use_hw) {
		feature_flags |= 1u << 0u;
	}
	if (p_params.sky_light_enabled && p_params.sky_energy > 0.0f) {
		feature_flags |= 1u << 1u;
	}
	if (use_sky_octmap) {
		feature_flags |= 1u << 2u;
	}
	if (p_params.screen_traces_enabled) {
		feature_flags |= 1u << 3u;
	}
	if (has_rc_tex) {
		feature_flags |= 1u << 4u;
	}
	if (has_gi_tex) {
		feature_flags |= 1u << 5u;
	}
	if (reset_history) {
		feature_flags |= 1u << 6u;
	}
	if (p_params.far_field_enabled) {
		feature_flags |= 1u << 7u;
	}

	const Transform3D inv_cam = p_params.cam_transform.affine_inverse();
	const Projection inv_proj = p_params.cam_projection.inverse();
	const Projection cur_view_proj = p_params.cam_projection * Projection(inv_cam);

	LumenReflUBOData ubo_data = {};
	_store_mat4(inv_proj, ubo_data.inv_projection);
	_store_mat4(p_params.cam_projection, ubo_data.projection);
	_store_xform(p_params.cam_transform, ubo_data.cam_transform);
	_store_xform(inv_cam, ubo_data.inv_cam_transform);
	_store_mat4(r_state.history_valid ? r_state.prev_view_proj : cur_view_proj, ubo_data.prev_view_proj);
	ubo_data.cascade0_origin_cell[0] = p_gi_state.prev_cascade0_origin.x;
	ubo_data.cascade0_origin_cell[1] = p_gi_state.prev_cascade0_origin.y;
	ubo_data.cascade0_origin_cell[2] = p_gi_state.prev_cascade0_origin.z;
	ubo_data.cascade0_origin_cell[3] = has_rc_tex ? 1.5f : 0.0f;
	ubo_data.cascade1_origin_cell[0] = p_gi_state.prev_cascade1_origin.x;
	ubo_data.cascade1_origin_cell[1] = p_gi_state.prev_cascade1_origin.y;
	ubo_data.cascade1_origin_cell[2] = p_gi_state.prev_cascade1_origin.z;
	ubo_data.cascade1_origin_cell[3] = has_rc_tex ? 6.0f : 0.0f;
	ubo_data.sky_color_energy[0] = p_params.sky_color.r;
	ubo_data.sky_color_energy[1] = p_params.sky_color.g;
	ubo_data.sky_color_energy[2] = p_params.sky_color.b;
	ubo_data.sky_color_energy[3] = p_params.sky_energy;
	ubo_data.sky_params[0] = p_params.radiance_border_size;
	ubo_data.sky_params[1] = p_params.ibl_exposure;
	ubo_data.sky_params[2] = p_params.z_near;
	ubo_data.screen_params[0] = uint32_t(screen_size.x);
	ubo_data.screen_params[1] = uint32_t(screen_size.y);
	ubo_data.screen_params[2] = LumenSurfaceCache::PAGE_SIZE;
	ubo_data.screen_params[3] = LumenSurfaceCache::COLUMNS;
	ubo_data.trace_params[0] = r_state.frame_index;
	ubo_data.trace_params[1] = p_scene_rt.get_light_count();
	ubo_data.trace_params[2] = uint32_t(CLAMP(p_params.max_bounces, 1, 8));
	ubo_data.trace_params[3] = uint32_t(CLAMP(p_params.refraction_max_bounces, 0, 8));
	ubo_data.flags[0] = feature_flags;
	ubo_data.flags[1] = uint32_t(p_params.lighting_mode);
	ubo_data.flags[2] = uint32_t(p_params.quality);
	rd->buffer_update(ubo, 0, sizeof(ubo_data), &ubo_data);

	const RID def_albedo = p_buffers->get_texture(def_scope, SNAME("albedo_metallic"));
	const RID def_normal = p_buffers->get_texture(def_scope, SNAME("normal_roughness"));
	const RID def_emission = p_buffers->get_texture(def_scope, SNAME("emission_specular"));
	const RID def_material = p_buffers->get_texture(def_scope, SNAME("material"));
	const RID def_depth = p_buffers->get_texture(def_scope, SNAME("depth"));
	const RID def_instance = p_buffers->get_texture(def_scope, SNAME("instance"));
	const RID def_velocity = p_buffers->get_texture(def_scope, SNAME("velocity"));
	const RID def_props = p_buffers->get_texture(def_scope, SNAME("instance_properties"));

	// PASS 1: Specular reflection ray tracing.
	{
		rd->draw_command_begin_label("Lumen Reflections Trace");
		RID shader_rid = shader.version_get_shader(version, trace_mode);
		LocalVector<RD::Uniform> uniforms;
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
		uniforms.push_back(_make_sampler_tex(2, nearest_sampler, def_normal));
		uniforms.push_back(_make_sampler_tex(3, nearest_sampler, def_depth));
		uniforms.push_back(_make_sampler_tex(4, nearest_sampler, def_instance));
		uniforms.push_back(_make_sampler_tex(5, linear_sampler, prev_scene_color));
		uniforms.push_back(_make_sampler_tex(6, nearest_sampler, gi_tex));
		uniforms.push_back(_make_sampler_tex(7, nearest_sampler, rc_tex));
		uniforms.push_back(_make_sampler_tex(8, linear_sampler, sky_tex));
		uniforms.push_back(_make_sampler_tex(9, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("radiance"))));
		uniforms.push_back(_make_sampler_tex(10, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("radiosity"))));
		uniforms.push_back(_make_sampler_tex(11, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("albedo"))));
		uniforms.push_back(_make_sampler_tex(12, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("normal"))));
		uniforms.push_back(_make_sampler_tex(13, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("orm"))));
		uniforms.push_back(_make_sampler_tex(14, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("emission"))));
		uniforms.push_back(_make_sampler_tex(15, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("depth"))));
		uniforms.push_back(_make_sampler_tex(16, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("owners"))));
		uniforms.push_back(_make_sampler_tex(17, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("bounds"))));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 18, p_scene_rt.get_instance_buffer()));
		if (use_hw) {
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 19, p_scene_rt.get_light_buffer()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_ACCELERATION_STRUCTURE, 20, p_scene_rt.get_tlas()));
		} else {
			uniforms.push_back(_make_sampler_tex(24, linear_sampler, p_sdf->get_mesh_sdf_atlas()));
			uniforms.push_back(_make_sampler_tex(25, linear_sampler, p_sdf->get_global_sdf()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 26, p_sdf->get_instance_buffer()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 27, p_sdf->get_sdf_ubo()));
		}
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 21, raw_specular));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 22, shading_mode));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 23, far_hit_evidence));
		uniforms.push_back(_make_sampler_tex(28, nearest_sampler, def_props));
		uniforms.push_back(_make_sampler_tex(29, nearest_sampler, def_material));

		RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
		if (set.is_valid()) {
			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, pipelines[trace_mode]);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_dispatch_threads(list, screen_size.x, screen_size.y, 1);
			rd->compute_list_end();
		}
		rd->draw_command_end_label();
	}

	// PASS 2: Roughness-adaptive spatiotemporal resolve & composite into scene color.
	{
		rd->draw_command_begin_label("Lumen Reflections Resolve + Composite");
		RID shader_rid = shader.version_get_shader(version, MODE_RESOLVE);
		const RID scene_color = p_buffers->get_internal_texture(0);
		LocalVector<RD::Uniform> uniforms;
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
		uniforms.push_back(_make_sampler_tex(1, nearest_sampler, def_albedo));
		uniforms.push_back(_make_sampler_tex(2, nearest_sampler, def_normal));
		uniforms.push_back(_make_sampler_tex(3, nearest_sampler, def_emission));
		uniforms.push_back(_make_sampler_tex(4, nearest_sampler, def_material));
		uniforms.push_back(_make_sampler_tex(5, nearest_sampler, def_depth));
		uniforms.push_back(_make_sampler_tex(6, nearest_sampler, def_instance));
		uniforms.push_back(_make_sampler_tex(7, nearest_sampler, def_velocity));
		uniforms.push_back(_make_sampler_tex(8, nearest_sampler, raw_specular));
		uniforms.push_back(_make_sampler_tex(9, linear_sampler, prev_specular_read));
		uniforms.push_back(_make_sampler_tex(10, linear_sampler, prev_normal_depth));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 11, specular_indirect));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 12, prev_specular));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 13, normal_depth));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 14, scene_color));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 15, prev_scene_color));

		RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
		if (set.is_valid()) {
			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, pipelines[MODE_RESOLVE]);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_dispatch_threads(list, screen_size.x, screen_size.y, 1);
			rd->compute_list_end();

			rd->texture_copy(prev_specular, prev_specular_read, Vector3(), Vector3(), Vector3(screen_size.x, screen_size.y, 1), 0, 0, 0, 0);
			rd->texture_copy(normal_depth, prev_normal_depth, Vector3(), Vector3(), Vector3(screen_size.x, screen_size.y, 1), 0, 0, 0, 0);
		}
		rd->draw_command_end_label();
	}

	r_state.prev_view_proj = cur_view_proj;
	r_state.prev_cam_transform = p_params.cam_transform;
	r_state.last_size = screen_size;
	r_state.history_valid = true;
	r_state.frame_index++;
}

void LumenReflections::render_front_layer(
		const Ref<RenderSceneBuffersRD> &p_buffers,
		const LumenGIState &p_gi_state,
		const LumenSceneRT &p_scene_rt,
		const LumenSDF *p_sdf,
		const LumenReflectionParams &p_params) {
	if (p_buffers.is_null()) {
		return;
	}
	const StringName sc_scope = SNAME("lumen_surface_cache");
	const StringName fl_scope = SNAME("lumen_front_layer");
	const StringName gi_scope = SNAME("lumen_gi");
	const StringName refl_scope = SNAME("lumen_reflections");

	if (!p_buffers->has_texture(fl_scope, SNAME("depth")) || !p_buffers->has_texture(sc_scope, SNAME("radiance"))) {
		return;
	}

	RD *rd = RD::get_singleton();
	RendererRD::MaterialStorage *mat_storage = RendererRD::MaterialStorage::get_singleton();
	RendererRD::TextureStorage *tex_storage = RendererRD::TextureStorage::get_singleton();
	UniformSetCacheRD *us_cache = UniformSetCacheRD::get_singleton();

	const RID nearest_sampler = mat_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RID linear_sampler = mat_storage->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_LINEAR, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const RID black_2d = tex_storage->texture_rd_get_default(RendererRD::TextureStorage::DEFAULT_RD_TEXTURE_BLACK);
	RID sky_tex = tex_storage->texture_rd_get_default(RendererRD::TextureStorage::DEFAULT_RD_TEXTURE_2D_ARRAY_BLACK);
	bool use_sky_octmap = false;
	if (p_params.use_sky_octmap && p_params.sky_octmap.is_valid()) {
		if (rd->texture_get_format(p_params.sky_octmap).texture_type == RD::TEXTURE_TYPE_2D_ARRAY) {
			sky_tex = p_params.sky_octmap;
			use_sky_octmap = true;
		}
	}

	const bool use_hw = p_params.hardware_tracing && hw_supported && p_scene_rt.has_valid_tlas();
	if (!use_hw && !p_sdf) {
		return;
	}
	const int trace_mode = use_hw ? MODE_TRACE_HW : MODE_TRACE_SW;
	const Size2i screen_size = p_buffers->get_internal_size();
	const uint32_t tex_usage = RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT | RD::TEXTURE_USAGE_CAN_COPY_TO_BIT;

	const RID fl_raw = p_buffers->create_texture(refl_scope, SNAME("front_layer_raw"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID fl_out = p_buffers->create_texture(refl_scope, SNAME("front_layer"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID fl_mode = p_buffers->create_texture(refl_scope, SNAME("front_layer_mode"), RD::DATA_FORMAT_R8G8B8A8_UNORM, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID fl_far = p_buffers->create_texture(refl_scope, SNAME("front_layer_far"), RD::DATA_FORMAT_R32G32B32A32_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);
	const RID fl_scratch_prev = p_buffers->create_texture(refl_scope, SNAME("front_layer_scratch"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, tex_usage, RD::TEXTURE_SAMPLES_1, screen_size, 1);

	const bool has_gi_tex = p_params.gi_enabled && p_buffers->has_texture(gi_scope, SNAME("diffuse_indirect"));
	const bool has_rc_tex = p_params.gi_enabled && p_params.radiance_cache_enabled && p_buffers->has_texture(gi_scope, SNAME("radiance_cache"));
	const RID gi_tex = has_gi_tex ? p_buffers->get_texture(gi_scope, SNAME("diffuse_indirect")) : black_2d;
	const RID rc_tex = has_rc_tex ? p_buffers->get_texture(gi_scope, SNAME("radiance_cache")) : black_2d;
	const RID prev_scene_color = p_buffers->has_texture(refl_scope, SNAME("prev_scene_color")) ? p_buffers->get_texture(refl_scope, SNAME("prev_scene_color")) : black_2d;

	uint32_t feature_flags = (1u << 6u) | (1u << 8u); // reset_history | IS_FRONT_LAYER
	if (use_hw) {
		feature_flags |= 1u << 0u;
	}
	if (p_params.sky_light_enabled && p_params.sky_energy > 0.0f) {
		feature_flags |= 1u << 1u;
	}
	if (use_sky_octmap) {
		feature_flags |= 1u << 2u;
	}
	if (has_rc_tex) {
		feature_flags |= 1u << 4u;
	}
	if (p_params.far_field_enabled) {
		feature_flags |= 1u << 7u;
	}

	const Transform3D inv_cam = p_params.cam_transform.affine_inverse();
	const Projection inv_proj = p_params.cam_projection.inverse();
	const Projection cur_view_proj = p_params.cam_projection * Projection(inv_cam);

	LumenReflUBOData ubo_data = {};
	_store_mat4(inv_proj, ubo_data.inv_projection);
	_store_mat4(p_params.cam_projection, ubo_data.projection);
	_store_xform(p_params.cam_transform, ubo_data.cam_transform);
	_store_xform(inv_cam, ubo_data.inv_cam_transform);
	_store_mat4(cur_view_proj, ubo_data.prev_view_proj);
	ubo_data.cascade0_origin_cell[0] = p_gi_state.prev_cascade0_origin.x;
	ubo_data.cascade0_origin_cell[1] = p_gi_state.prev_cascade0_origin.y;
	ubo_data.cascade0_origin_cell[2] = p_gi_state.prev_cascade0_origin.z;
	ubo_data.cascade0_origin_cell[3] = has_rc_tex ? 1.5f : 0.0f;
	ubo_data.cascade1_origin_cell[0] = p_gi_state.prev_cascade1_origin.x;
	ubo_data.cascade1_origin_cell[1] = p_gi_state.prev_cascade1_origin.y;
	ubo_data.cascade1_origin_cell[2] = p_gi_state.prev_cascade1_origin.z;
	ubo_data.cascade1_origin_cell[3] = has_rc_tex ? 6.0f : 0.0f;
	ubo_data.sky_color_energy[0] = p_params.sky_color.r;
	ubo_data.sky_color_energy[1] = p_params.sky_color.g;
	ubo_data.sky_color_energy[2] = p_params.sky_color.b;
	ubo_data.sky_color_energy[3] = p_params.sky_energy;
	ubo_data.sky_params[0] = p_params.radiance_border_size;
	ubo_data.sky_params[1] = p_params.ibl_exposure;
	ubo_data.sky_params[2] = p_params.z_near;
	ubo_data.screen_params[0] = uint32_t(screen_size.x);
	ubo_data.screen_params[1] = uint32_t(screen_size.y);
	ubo_data.screen_params[2] = LumenSurfaceCache::PAGE_SIZE;
	ubo_data.screen_params[3] = LumenSurfaceCache::COLUMNS;
	ubo_data.trace_params[0] = p_gi_state.frame_index;
	ubo_data.trace_params[1] = p_scene_rt.get_light_count();
	ubo_data.trace_params[2] = 1u;
	ubo_data.trace_params[3] = 0u;
	ubo_data.flags[0] = feature_flags;
	ubo_data.flags[1] = uint32_t(p_params.lighting_mode);
	ubo_data.flags[2] = uint32_t(p_params.quality);
	rd->buffer_update(ubo, 0, sizeof(ubo_data), &ubo_data);

	const RID fl_albedo = p_buffers->get_texture(fl_scope, SNAME("albedo_metallic"));
	const RID fl_normal = p_buffers->get_texture(fl_scope, SNAME("normal_roughness"));
	const RID fl_emission = p_buffers->get_texture(fl_scope, SNAME("emission_specular"));
	const RID fl_material = p_buffers->get_texture(fl_scope, SNAME("material"));
	const RID fl_depth = p_buffers->get_texture(fl_scope, SNAME("depth"));
	const RID fl_instance = p_buffers->get_texture(fl_scope, SNAME("instance"));
	const RID fl_velocity = p_buffers->get_texture(fl_scope, SNAME("velocity"));
	const RID fl_props = p_buffers->get_texture(fl_scope, SNAME("instance_properties"));

	{
		rd->draw_command_begin_label("Lumen Front Layer Translucency & Water Reflections Trace");
		RID shader_rid = shader.version_get_shader(version, trace_mode);
		LocalVector<RD::Uniform> uniforms;
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
		uniforms.push_back(_make_sampler_tex(2, nearest_sampler, fl_normal));
		uniforms.push_back(_make_sampler_tex(3, nearest_sampler, fl_depth));
		uniforms.push_back(_make_sampler_tex(4, nearest_sampler, fl_instance));
		uniforms.push_back(_make_sampler_tex(5, linear_sampler, prev_scene_color));
		uniforms.push_back(_make_sampler_tex(6, nearest_sampler, gi_tex));
		uniforms.push_back(_make_sampler_tex(7, nearest_sampler, rc_tex));
		uniforms.push_back(_make_sampler_tex(8, linear_sampler, sky_tex));
		uniforms.push_back(_make_sampler_tex(9, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("radiance"))));
		uniforms.push_back(_make_sampler_tex(10, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("radiosity"))));
		uniforms.push_back(_make_sampler_tex(11, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("albedo"))));
		uniforms.push_back(_make_sampler_tex(12, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("normal"))));
		uniforms.push_back(_make_sampler_tex(13, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("orm"))));
		uniforms.push_back(_make_sampler_tex(14, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("emission"))));
		uniforms.push_back(_make_sampler_tex(15, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("depth"))));
		uniforms.push_back(_make_sampler_tex(16, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("owners"))));
		uniforms.push_back(_make_sampler_tex(17, nearest_sampler, p_buffers->get_texture(sc_scope, SNAME("bounds"))));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 18, p_scene_rt.get_instance_buffer()));
		if (use_hw) {
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 19, p_scene_rt.get_light_buffer()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_ACCELERATION_STRUCTURE, 20, p_scene_rt.get_tlas()));
		} else {
			uniforms.push_back(_make_sampler_tex(24, linear_sampler, p_sdf->get_mesh_sdf_atlas()));
			uniforms.push_back(_make_sampler_tex(25, linear_sampler, p_sdf->get_global_sdf()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 26, p_sdf->get_instance_buffer()));
			uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 27, p_sdf->get_sdf_ubo()));
		}
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 21, fl_raw));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 22, fl_mode));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 23, fl_far));
		uniforms.push_back(_make_sampler_tex(28, nearest_sampler, fl_props));
		uniforms.push_back(_make_sampler_tex(29, nearest_sampler, fl_material));

		RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
		if (set.is_valid()) {
			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, pipelines[trace_mode]);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_dispatch_threads(list, screen_size.x, screen_size.y, 1);
			rd->compute_list_end();
		}
		rd->draw_command_end_label();
	}

	{
		rd->draw_command_begin_label("Lumen Front Layer Reflections Composite");
		RID shader_rid = shader.version_get_shader(version, MODE_RESOLVE);
		const RID scene_color = p_buffers->get_internal_texture(0);
		LocalVector<RD::Uniform> uniforms;
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 0, ubo));
		uniforms.push_back(_make_sampler_tex(1, nearest_sampler, fl_albedo));
		uniforms.push_back(_make_sampler_tex(2, nearest_sampler, fl_normal));
		uniforms.push_back(_make_sampler_tex(3, nearest_sampler, fl_emission));
		uniforms.push_back(_make_sampler_tex(4, nearest_sampler, fl_material));
		uniforms.push_back(_make_sampler_tex(5, nearest_sampler, fl_depth));
		uniforms.push_back(_make_sampler_tex(6, nearest_sampler, fl_instance));
		uniforms.push_back(_make_sampler_tex(7, nearest_sampler, fl_velocity));
		uniforms.push_back(_make_sampler_tex(8, nearest_sampler, fl_raw));
		uniforms.push_back(_make_sampler_tex(9, linear_sampler, fl_scratch_prev));
		uniforms.push_back(_make_sampler_tex(10, linear_sampler, fl_scratch_prev));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 11, fl_out));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 12, fl_scratch_prev));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 13, fl_scratch_prev));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 14, scene_color));
		uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 15, fl_scratch_prev));

		RID set = us_cache->get_cache_vec(shader_rid, 0, uniforms);
		if (set.is_valid()) {
			RD::ComputeListID list = rd->compute_list_begin();
			rd->compute_list_bind_compute_pipeline(list, pipelines[MODE_RESOLVE]);
			rd->compute_list_bind_uniform_set(list, set, 0);
			rd->compute_list_dispatch_threads(list, screen_size.x, screen_size.y, 1);
			rd->compute_list_end();
		}
		rd->draw_command_end_label();
	}
}
