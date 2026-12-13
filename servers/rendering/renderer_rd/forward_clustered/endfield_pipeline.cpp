/**************************************************************************/
/*  endfield_pipeline.cpp                                                 */
/**************************************************************************/
/*  Arknights: Endfield HGRP Hybrid Deferred + Forward+ Pipeline          */
/*  for Godot 4.7 Forward Clustered Vulkan/RD Renderer                    */
/**************************************************************************/

#include "endfield_pipeline.h"

#include "servers/rendering/renderer_rd/framebuffer_cache_rd.h"
#include "servers/rendering/renderer_rd/storage_rd/texture_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"

using namespace RendererSceneRenderImplementation;

void EndFieldPipeline::_store_matrix(const Projection &p_mtx, float *r_out) {
	for (int i = 0; i < 4; i++) {
		for (int j = 0; j < 4; j++) {
			r_out[i * 4 + j] = p_mtx.columns[i][j];
		}
	}
}

void EndFieldPipeline::_store_transform(const Transform3D &p_xform, float *r_out) {
	Projection p(p_xform);
	_store_matrix(p, r_out);
}

EndFieldPipeline::EndFieldPipeline() {
	RD *rd = RD::get_singleton();

	Vector<String> modes;
	modes.push_back("");

	capsule_shader.initialize(modes);
	capsule_shader_version = capsule_shader.version_create();
	capsule_pipeline = rd->compute_pipeline_create(capsule_shader.version_get_shader(capsule_shader_version, 0));

	shadow_resolve_shader.initialize(modes);
	shadow_resolve_shader_version = shadow_resolve_shader.version_create();
	shadow_resolve_pipeline = rd->compute_pipeline_create(shadow_resolve_shader.version_get_shader(shadow_resolve_shader_version, 0));

	debug_vis_shader.initialize(modes);
	debug_vis_shader_version = debug_vis_shader.version_create();
	debug_vis_pipeline = rd->compute_pipeline_create(debug_vis_shader.version_get_shader(debug_vis_shader_version, 0));

	screen_rain_shader.initialize(modes);
	screen_rain_shader_version = screen_rain_shader.version_create();
	screen_rain_pipeline = rd->compute_pipeline_create(screen_rain_shader.version_get_shader(screen_rain_shader_version, 0));

	capsule_ubo = rd->uniform_buffer_create(sizeof(CapsuleUBOData));
	shadow_ubo = rd->uniform_buffer_create(sizeof(ShadowResolveUBOData));

	GlobalUniformData init_global = {};
	init_global.rain_wet_params[1] = -1000.0f;
	init_global.rain_wet_params[2] = 1.0f;
	init_global.gi_params[1] = 0.45f;
	init_global.gi_params[2] = 0.85f;
	global_ubo = rd->uniform_buffer_create(sizeof(GlobalUniformData), Span<uint8_t>(reinterpret_cast<uint8_t *>(&init_global), sizeof(init_global)));

	{
		RD::TextureFormat tf;
		tf.format = RD::DATA_FORMAT_R32G32_UINT;
		tf.width = 1;
		tf.height = 1;
		tf.usage_bits = RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_UPDATE_BIT;
		Vector<uint8_t> zeros;
		zeros.resize(8);
		zeros.fill(0);
		Vector<Vector<uint8_t>> data;
		data.push_back(zeros);
		default_uint2_tex = rd->texture_create(tf, RD::TextureView(), data);
	}
	{
		RD::TextureFormat tf;
		tf.format = RD::DATA_FORMAT_R16G16B16A16_SFLOAT;
		tf.width = 1;
		tf.height = 1;
		tf.usage_bits = RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_UPDATE_BIT;
		Vector<uint8_t> ones;
		ones.resize(8);
		// Half-float 1.0 = 0x3C00
		const uint16_t h1 = 0x3C00;
		for (int i = 0; i < 4; i++) {
			ones.write[i * 2 + 0] = uint8_t(h1 & 0xFF);
			ones.write[i * 2 + 1] = uint8_t(h1 >> 8);
		}
		Vector<Vector<uint8_t>> data;
		data.push_back(ones);
		default_white_tex = rd->texture_create(tf, RD::TextureView(), data);
	}

	{
		RD::SamplerState s;
		s.mag_filter = RD::SAMPLER_FILTER_LINEAR;
		s.min_filter = RD::SAMPLER_FILTER_LINEAR;
		s.mip_filter = RD::SAMPLER_FILTER_LINEAR;
		s.repeat_u = RD::SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE;
		s.repeat_v = RD::SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE;
		s.repeat_w = RD::SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE;
		linear_clamp_sampler = rd->sampler_create(s);
	}
	{
		RD::SamplerState s;
		s.mag_filter = RD::SAMPLER_FILTER_NEAREST;
		s.min_filter = RD::SAMPLER_FILTER_NEAREST;
		s.mip_filter = RD::SAMPLER_FILTER_NEAREST;
		s.repeat_u = RD::SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE;
		s.repeat_v = RD::SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE;
		s.repeat_w = RD::SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE;
		nearest_clamp_sampler = rd->sampler_create(s);
	}
}

EndFieldPipeline::~EndFieldPipeline() {
	RD *rd = RD::get_singleton();
	if (capsule_shader_version.is_valid()) {
		capsule_shader.version_free(capsule_shader_version);
	}
	if (shadow_resolve_shader_version.is_valid()) {
		shadow_resolve_shader.version_free(shadow_resolve_shader_version);
	}
	if (debug_vis_shader_version.is_valid()) {
		debug_vis_shader.version_free(debug_vis_shader_version);
	}
	if (screen_rain_shader_version.is_valid()) {
		screen_rain_shader.version_free(screen_rain_shader_version);
	}
	if (capsule_ubo.is_valid()) {
		rd->free_rid(capsule_ubo);
	}
	if (shadow_ubo.is_valid()) {
		rd->free_rid(shadow_ubo);
	}
	if (global_ubo.is_valid()) {
		rd->free_rid(global_ubo);
	}
	if (default_uint2_tex.is_valid()) {
		rd->free_rid(default_uint2_tex);
	}
	if (default_white_tex.is_valid()) {
		rd->free_rid(default_white_tex);
	}
	if (linear_clamp_sampler.is_valid()) {
		rd->free_rid(linear_clamp_sampler);
	}
	if (nearest_clamp_sampler.is_valid()) {
		rd->free_rid(nearest_clamp_sampler);
	}
}

void EndFieldPipeline::update_global_ubo(bool p_enabled, const EndFieldPassParams &p_params, const RendererSceneRender::EndFieldRuntimeState &p_state) {
	GlobalUniformData gd = {};
	gd.rain_wet_params[0] = p_enabled ? p_params.rain_intensity : 0.0f;
	gd.rain_wet_params[1] = p_enabled ? p_params.wet_height : -1000.0f;
	gd.rain_wet_params[2] = p_enabled ? p_params.highlight_sat_protect : 0.0f;
	gd.rain_wet_params[3] = p_enabled ? p_params.sharpen_strength : 0.0f;
	gd.gi_params[0] = float(p_params.gi_mode);
	gd.gi_params[1] = p_params.gi_sat_clamp;
	gd.gi_params[2] = p_params.capsule_intensity;
	gd.gi_params[3] = p_enabled ? 1.0f : 0.0f;
	const int npos = MIN(int(p_state.character_positions.size()), int(MAX_CHAR_SLOTS));
	for (int i = 0; i < npos; i++) {
		const Vector3 &p = p_state.character_positions[i];
		gd.char_positions[i][0] = p.x;
		gd.char_positions[i][1] = p.y;
		gd.char_positions[i][2] = p.z;
		gd.char_positions[i][3] = 1.0f;
	}
	RD::get_singleton()->buffer_update(global_ubo, 0, sizeof(gd), &gd);
}

void EndFieldPipeline::compute_char_shadow_xform(const AABB &p_bounds, const Vector3 &p_light_dir, Transform3D &r_cam_xform, Projection &r_proj) {
	Vector3 dir = p_light_dir.length_squared() > 1e-6f ? p_light_dir.normalized() : Vector3(0.4f, -0.6f, 0.7f).normalized();
	Vector3 center = p_bounds.get_center();
	float radius = MAX(p_bounds.size.length() * 0.52f, 0.45f);

	Vector3 up = (Math::abs(dir.y) > 0.96f) ? Vector3(0.0f, 0.0f, 1.0f) : Vector3(0.0f, 1.0f, 0.0f);
	// Light camera looks along `dir` (so camera -Z = dir, camera origin = center - dir * dist).
	const float dist = radius * 2.5f;
	r_cam_xform.origin = center - dir * dist;
	r_cam_xform.basis = Basis::looking_at(dir, up);

	// Tight orthogonal frustum covering the character bounding sphere (standard Godot projection;
	// RenderSceneDataRD applies Vulkan flip_y + depth correction automatically when rendering).
	r_proj.set_orthogonal(-radius, radius, -radius, radius, 0.05f, dist * 2.0f + radius);
}

RID EndFieldPipeline::ensure_char_shadow_slice_fb(Ref<RenderSceneBuffersRD> p_rb, uint32_t p_slot) {
	ERR_FAIL_COND_V(p_rb.is_null() || p_slot >= MAX_CHAR_SLOTS, RID());
	RD *rd = RD::get_singleton();

	if (!p_rb->has_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CHAR_SHADOW_ARRAY)) {
		RD::TextureFormat tf;
		tf.texture_type = RD::TEXTURE_TYPE_2D_ARRAY;
		tf.format = rd->texture_is_format_supported_for_usage(RD::DATA_FORMAT_D32_SFLOAT, RD::TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT) ? RD::DATA_FORMAT_D32_SFLOAT : RD::DATA_FORMAT_D24_UNORM_S8_UINT;
		tf.width = CHAR_SHADOW_RES;
		tf.height = CHAR_SHADOW_RES;
		tf.depth = 1;
		tf.array_layers = MAX_CHAR_SLOTS;
		tf.mipmaps = 1;
		tf.samples = RD::TEXTURE_SAMPLES_1;
		tf.usage_bits = RD::TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT;
		p_rb->create_texture_from_format(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CHAR_SHADOW_ARRAY, tf);
	}

	RID slice = p_rb->get_texture_slice(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CHAR_SHADOW_ARRAY, p_slot, 0);
	ERR_FAIL_COND_V(slice.is_null(), RID());
	return FramebufferCacheRD::get_singleton()->get_cache(slice);
}

void EndFieldPipeline::ensure_screen_buffers(Ref<RenderSceneBuffersRD> p_rb) {
	if (p_rb.is_null()) {
		return;
	}
	p_rb->create_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CAPSULE_AO, RD::DATA_FORMAT_R16_SFLOAT, RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT);
	p_rb->create_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_SS_SHADOW, RD::DATA_FORMAT_R16G16_SFLOAT, RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT);
	p_rb->create_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CHAR_GI, RD::DATA_FORMAT_R16G16B16A16_SFLOAT, RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT);
}

void EndFieldPipeline::render_capsule_shadows(Ref<RenderSceneBuffersRD> p_rb, const EndFieldPassParams &p_params, const RendererSceneRender::EndFieldRuntimeState &p_state) {
	ERR_FAIL_COND(p_rb.is_null());
	if (!p_rb->has_texture(SNAME("lumen_deferred"), SNAME("depth")) ||
			!p_rb->has_texture(SNAME("lumen_deferred"), SNAME("normal_roughness")) ||
			!p_rb->has_texture(SNAME("lumen_deferred"), SNAME("instance_properties"))) {
		return;
	}

	RD *rd = RD::get_singleton();
	const Size2i sz = p_rb->get_internal_size();
	RID capsule_ao = p_rb->create_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CAPSULE_AO, RD::DATA_FORMAT_R16_SFLOAT, RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT);
	ERR_FAIL_COND(capsule_ao.is_null());

	CapsuleUBOData ubo = {};
	// cam_projection from RenderSceneDataRD::get_cam_projection() already includes Vulkan flip_y + reversed-Z depth correction.
	_store_matrix(p_params.cam_projection.inverse(), ubo.inv_projection);
	_store_transform(p_params.cam_transform, ubo.cam_transform);

	const uint32_t pair_count = MIN(uint32_t(p_state.capsules.size() / 2), MAX_CAPSULES);
	ubo.screen_size_count[0] = uint32_t(sz.x);
	ubo.screen_size_count[1] = uint32_t(sz.y);
	ubo.screen_size_count[2] = pair_count;
	ubo.screen_size_count[3] = 0u;
	ubo.params[0] = p_params.capsule_intensity;
	ubo.params[1] = 12.0f;
	ubo.params[2] = 1.0f;
	ubo.params[3] = 0.0f;

	for (uint32_t i = 0; i < pair_count; i++) {
		const Vector4 &a = p_state.capsules[i * 2];
		const Vector4 &b = p_state.capsules[i * 2 + 1];
		ubo.capsules[i * 2][0] = a.x;
		ubo.capsules[i * 2][1] = a.y;
		ubo.capsules[i * 2][2] = a.z;
		ubo.capsules[i * 2][3] = a.w;
		ubo.capsules[i * 2 + 1][0] = b.x;
		ubo.capsules[i * 2 + 1][1] = b.y;
		ubo.capsules[i * 2 + 1][2] = b.z;
		ubo.capsules[i * 2 + 1][3] = b.w;
	}
	rd->buffer_update(capsule_ubo, 0, sizeof(ubo), &ubo);

	RID shader_rid = capsule_shader.version_get_shader(capsule_shader_version, 0);
	LocalVector<RD::Uniform> uniforms;
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_UNIFORM_BUFFER;
		u.binding = 0;
		u.append_id(capsule_ubo);
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 1;
		u.append_id(nearest_clamp_sampler);
		u.append_id(p_rb->get_texture(SNAME("lumen_deferred"), SNAME("depth")));
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 2;
		u.append_id(nearest_clamp_sampler);
		u.append_id(p_rb->get_texture(SNAME("lumen_deferred"), SNAME("normal_roughness")));
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 3;
		u.append_id(nearest_clamp_sampler);
		u.append_id(p_rb->get_texture(SNAME("lumen_deferred"), SNAME("instance_properties")));
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_IMAGE;
		u.binding = 4;
		u.append_id(capsule_ao);
		uniforms.push_back(u);
	}

	RID uset = UniformSetCacheRD::get_singleton()->get_cache_vec(shader_rid, 0, uniforms);
	ERR_FAIL_COND(uset.is_null());

	rd->draw_command_begin_label("EndField Capsule Shadows");
	RD::ComputeListID cl = rd->compute_list_begin();
	rd->compute_list_bind_compute_pipeline(cl, capsule_pipeline);
	rd->compute_list_bind_uniform_set(cl, uset, 0);
	rd->compute_list_dispatch(cl, (sz.x + 7) / 8, (sz.y + 7) / 8, 1);
	rd->compute_list_end();
	rd->draw_command_end_label();
}

void EndFieldPipeline::render_ss_shadow_and_gi(Ref<RenderSceneBuffersRD> p_rb, const EndFieldPassParams &p_params) {
	ERR_FAIL_COND(p_rb.is_null());
	if (!p_rb->has_texture(SNAME("lumen_deferred"), SNAME("depth")) ||
			!p_rb->has_texture(SNAME("lumen_deferred"), SNAME("normal_roughness")) ||
			!p_rb->has_texture(SNAME("lumen_deferred"), SNAME("instance_properties"))) {
		return;
	}

	RD *rd = RD::get_singleton();
	RendererRD::TextureStorage *tex_storage = RendererRD::TextureStorage::get_singleton();
	const Size2i sz = p_rb->get_internal_size();

	RID ss_shadow = p_rb->create_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_SS_SHADOW, RD::DATA_FORMAT_R16G16_SFLOAT, RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT);
	RID char_gi = p_rb->create_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CHAR_GI, RD::DATA_FORMAT_R16G16B16A16_SFLOAT, RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT);
	ERR_FAIL_COND(ss_shadow.is_null() || char_gi.is_null());

	// Ensure shadow array exists even if no character slots were active this frame.
	if (!p_rb->has_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CHAR_SHADOW_ARRAY)) {
		ensure_char_shadow_slice_fb(p_rb, 0);
	}
	RID char_shadow_arr = p_rb->get_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CHAR_SHADOW_ARRAY);

	RID lumen_gi_tex = p_rb->has_texture(SNAME("lumen_gi"), SNAME("diffuse_indirect")) ? p_rb->get_texture(SNAME("lumen_gi"), SNAME("diffuse_indirect")) : RID();
	const bool has_lumen_gi = lumen_gi_tex.is_valid();
	const bool has_studio_matcap = p_params.studio_matcap_tex.is_valid();
	const bool has_sky_octmap = p_params.use_sky_octmap && p_params.sky_octmap.is_valid();
	const bool has_scene_dir = p_params.has_scene_dir_shadow && p_params.scene_dir_shadow_atlas.is_valid();

	ShadowResolveUBOData ubo = {};
	// cam_projection from RenderSceneDataRD::get_cam_projection() already includes Vulkan flip_y + reversed-Z depth correction.
	_store_matrix(p_params.cam_projection.inverse(), ubo.inv_projection);
	_store_transform(p_params.cam_transform, ubo.cam_transform);
	for (uint32_t i = 0; i < MAX_CHAR_SLOTS; i++) {
		_store_matrix(p_params.char_shadow_vp[i], ubo.char_shadow_vp[i]);
		ubo.char_light_dir_bias[i][0] = p_params.char_light_dir[i].x;
		ubo.char_light_dir_bias[i][1] = p_params.char_light_dir[i].y;
		ubo.char_light_dir_bias[i][2] = p_params.char_light_dir[i].z;
		ubo.char_light_dir_bias[i][3] = p_params.char_bias[i];
	}
	_store_matrix(p_params.scene_dir_shadow_vp, ubo.scene_dir_shadow_vp);
	ubo.scene_dir_shadow_rect[0] = p_params.scene_dir_shadow_rect.position.x;
	ubo.scene_dir_shadow_rect[1] = p_params.scene_dir_shadow_rect.position.y;
	ubo.scene_dir_shadow_rect[2] = p_params.scene_dir_shadow_rect.size.x;
	ubo.scene_dir_shadow_rect[3] = p_params.scene_dir_shadow_rect.size.y;

	ubo.screen_size_flags[0] = uint32_t(sz.x);
	ubo.screen_size_flags[1] = uint32_t(sz.y);
	ubo.screen_size_flags[2] = p_params.active_char_mask;
	ubo.screen_size_flags[3] = (has_scene_dir ? 1u : 0u) | (has_lumen_gi ? 2u : 0u) | (has_studio_matcap ? 4u : 0u) | (has_sky_octmap ? 8u : 0u);

	ubo.pcss_gi_params[0] = p_params.pcss_radius;
	ubo.pcss_gi_params[1] = float(p_params.gi_mode);
	ubo.pcss_gi_params[2] = p_params.gi_sat_clamp;
	ubo.pcss_gi_params[3] = p_params.sky_energy;

	ubo.sky_color_border[0] = p_params.sky_color.r;
	ubo.sky_color_border[1] = p_params.sky_color.g;
	ubo.sky_color_border[2] = p_params.sky_color.b;
	ubo.sky_color_border[3] = p_params.radiance_border_size;

	rd->buffer_update(shadow_ubo, 0, sizeof(ubo), &ubo);

	RID default_black = tex_storage->texture_rd_get_default(RendererRD::TextureStorage::DEFAULT_RD_TEXTURE_BLACK);
	RID shader_rid = shadow_resolve_shader.version_get_shader(shadow_resolve_shader_version, 0);
	LocalVector<RD::Uniform> uniforms;
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_UNIFORM_BUFFER;
		u.binding = 0;
		u.append_id(shadow_ubo);
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 1;
		u.append_id(nearest_clamp_sampler);
		u.append_id(p_rb->get_texture(SNAME("lumen_deferred"), SNAME("depth")));
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 2;
		u.append_id(nearest_clamp_sampler);
		u.append_id(p_rb->get_texture(SNAME("lumen_deferred"), SNAME("normal_roughness")));
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 3;
		u.append_id(nearest_clamp_sampler);
		u.append_id(p_rb->get_texture(SNAME("lumen_deferred"), SNAME("instance_properties")));
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 4;
		u.append_id(nearest_clamp_sampler);
		u.append_id(char_shadow_arr);
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 5;
		u.append_id(nearest_clamp_sampler);
		u.append_id(has_scene_dir ? p_params.scene_dir_shadow_atlas : default_white_tex);
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 6;
		u.append_id(linear_clamp_sampler);
		u.append_id(has_lumen_gi ? lumen_gi_tex : default_black);
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 7;
		u.append_id(linear_clamp_sampler);
		u.append_id(has_sky_octmap ? p_params.sky_octmap : default_black);
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 8;
		u.append_id(linear_clamp_sampler);
		u.append_id(has_studio_matcap ? p_params.studio_matcap_tex : default_white_tex);
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_IMAGE;
		u.binding = 9;
		u.append_id(ss_shadow);
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_IMAGE;
		u.binding = 10;
		u.append_id(char_gi);
		uniforms.push_back(u);
	}

	RID uset = UniformSetCacheRD::get_singleton()->get_cache_vec(shader_rid, 0, uniforms);
	ERR_FAIL_COND(uset.is_null());

	rd->draw_command_begin_label("EndField 64-Tap PCSS Shadow & GI Resolve");
	RD::ComputeListID cl = rd->compute_list_begin();
	rd->compute_list_bind_compute_pipeline(cl, shadow_resolve_pipeline);
	rd->compute_list_bind_uniform_set(cl, uset, 0);
	rd->compute_list_dispatch(cl, (sz.x + 7) / 8, (sz.y + 7) / 8, 1);
	rd->compute_list_end();
	rd->draw_command_end_label();
}

void EndFieldPipeline::render_debug_vis(Ref<RenderSceneBuffersRD> p_rb, uint32_t p_debug_mode) {
	ERR_FAIL_COND(p_rb.is_null());
	RD *rd = RD::get_singleton();
	const Size2i sz = p_rb->get_internal_size();
	RID debug_out = p_rb->create_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_DEBUG_VIS, RD::DATA_FORMAT_R16G16B16A16_SFLOAT, RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT);
	ERR_FAIL_COND(debug_out.is_null());

	if (!p_rb->has_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CHAR_SHADOW_ARRAY)) {
		ensure_char_shadow_slice_fb(p_rb, 0);
	}

	RID nrm = p_rb->has_texture(SNAME("lumen_deferred"), SNAME("normal_roughness")) ? p_rb->get_texture(SNAME("lumen_deferred"), SNAME("normal_roughness")) : default_white_tex;
	RID props = p_rb->has_texture(SNAME("lumen_deferred"), SNAME("instance_properties")) ? p_rb->get_texture(SNAME("lumen_deferred"), SNAME("instance_properties")) : default_uint2_tex;
	RID sssh = p_rb->has_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_SS_SHADOW) ? p_rb->get_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_SS_SHADOW) : default_white_tex;
	RID cao = p_rb->has_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CAPSULE_AO) ? p_rb->get_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CAPSULE_AO) : default_white_tex;
	RID csha = p_rb->get_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CHAR_SHADOW_ARRAY);
	RID cgi = p_rb->has_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CHAR_GI) ? p_rb->get_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_CHAR_GI) : default_white_tex;

	RID shader_rid = debug_vis_shader.version_get_shader(debug_vis_shader_version, 0);
	LocalVector<RD::Uniform> uniforms;
	RID texs[6] = { nrm, props, sssh, cao, csha, cgi };
	for (uint32_t i = 0; i < 6; i++) {
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = i;
		u.append_id(i == 4 ? linear_clamp_sampler : nearest_clamp_sampler);
		u.append_id(texs[i]);
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_IMAGE;
		u.binding = 6;
		u.append_id(debug_out);
		uniforms.push_back(u);
	}

	RID uset = UniformSetCacheRD::get_singleton()->get_cache_vec(shader_rid, 0, uniforms);
	ERR_FAIL_COND(uset.is_null());

	DebugPushConstant pc = {};
	pc.screen_size[0] = sz.x;
	pc.screen_size[1] = sz.y;
	pc.debug_mode = p_debug_mode;

	rd->draw_command_begin_label("EndField Debug Vis");
	RD::ComputeListID cl = rd->compute_list_begin();
	rd->compute_list_bind_compute_pipeline(cl, debug_vis_pipeline);
	rd->compute_list_bind_uniform_set(cl, uset, 0);
	rd->compute_list_set_push_constant(cl, &pc, sizeof(pc));
	rd->compute_list_dispatch(cl, (sz.x + 7) / 8, (sz.y + 7) / 8, 1);
	rd->compute_list_end();
	rd->draw_command_end_label();
}

RID EndFieldPipeline::render_screen_rain(Ref<RenderSceneBuffersRD> p_rb, float p_intensity, float p_time) {
	if (p_rb.is_null() || p_intensity <= 1e-4f || p_rb->get_view_count() > 1) {
		return RID();
	}
	RD *rd = RD::get_singleton();
	const Size2i sz = p_rb->get_internal_size();
	RID src_color = p_rb->get_internal_texture(0);
	if (src_color.is_null()) {
		return RID();
	}

	RID tmp = p_rb->create_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_SCREEN_RAIN_TMP, RD::DATA_FORMAT_R16G16B16A16_SFLOAT, RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT);
	ERR_FAIL_COND_V(tmp.is_null(), RID());

	RID shader_rid = screen_rain_shader.version_get_shader(screen_rain_shader_version, 0);
	LocalVector<RD::Uniform> uniforms;
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		u.binding = 0;
		u.append_id(linear_clamp_sampler);
		u.append_id(src_color);
		uniforms.push_back(u);
	}
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_IMAGE;
		u.binding = 1;
		u.append_id(tmp);
		uniforms.push_back(u);
	}
	RID uset = UniformSetCacheRD::get_singleton()->get_cache_vec(shader_rid, 0, uniforms);
	ERR_FAIL_COND_V(uset.is_null(), RID());

	ScreenRainPushConstant pc = {};
	pc.screen_size[0] = sz.x;
	pc.screen_size[1] = sz.y;
	pc.intensity = p_intensity;
	pc.time = p_time;

	rd->draw_command_begin_label("EndField Screen Rain Drop FX");
	RD::ComputeListID cl = rd->compute_list_begin();
	rd->compute_list_bind_compute_pipeline(cl, screen_rain_pipeline);
	rd->compute_list_bind_uniform_set(cl, uset, 0);
	rd->compute_list_set_push_constant(cl, &pc, sizeof(pc));
	rd->compute_list_dispatch(cl, (sz.x + 7) / 8, (sz.y + 7) / 8, 1);
	rd->compute_list_end();
	rd->draw_command_end_label();
	return tmp;
}

void EndFieldPipeline::reclaim_buffers(Ref<RenderSceneBuffersRD> p_rb) {
	if (p_rb.is_valid() && p_rb->has_texture(RB_SCOPE_ENDFIELD, RB_TEX_ENDFIELD_SS_SHADOW)) {
		p_rb->clear_context(RB_SCOPE_ENDFIELD);
	}
}
