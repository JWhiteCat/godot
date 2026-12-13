/**************************************************************************/
/*  endfield_pipeline.h                                                   */
/**************************************************************************/
/*  Arknights: Endfield HGRP Hybrid Deferred + Forward+ Pipeline          */
/*  for Godot 4.7 Forward Clustered Vulkan/RD Renderer                    */
/**************************************************************************/

#pragma once

#include "servers/rendering/renderer_rd/shaders/effects/endfield_screen_rain.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/endfield_capsule_shadow.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/endfield_debug_vis.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/endfield_ss_shadow_resolve.glsl.gen.h"
#include "servers/rendering/renderer_rd/storage_rd/render_scene_buffers_rd.h"
#include "servers/rendering/renderer_scene_render.h"

namespace RendererSceneRenderImplementation {

#define RB_SCOPE_ENDFIELD SNAME("endfield")
#define RB_TEX_ENDFIELD_CHAR_SHADOW_ARRAY SNAME("char_shadow_array")
#define RB_TEX_ENDFIELD_CAPSULE_AO SNAME("capsule_ao")
#define RB_TEX_ENDFIELD_SS_SHADOW SNAME("ss_shadow")
#define RB_TEX_ENDFIELD_CHAR_GI SNAME("char_gi")
#define RB_TEX_ENDFIELD_DEBUG_VIS SNAME("debug_vis")
#define RB_TEX_ENDFIELD_SCREEN_RAIN_TMP SNAME("screen_rain_tmp")

struct EndFieldPassParams {
	Transform3D cam_transform;
	Projection cam_projection;
	float pcss_radius = 0.004f;
	int gi_mode = 0;
	float gi_sat_clamp = 0.45f;
	float capsule_intensity = 0.85f;
	float rain_intensity = 0.0f;
	float wet_height = -1000.0f;
	float screen_rain_drops = 0.0f;
	float highlight_sat_protect = 1.0f;
	float sharpen_strength = 0.15f;
	float sky_energy = 1.0f;
	float radiance_border_size = 0.0f;
	float time = 0.0f;
	Color sky_color = Color(0.5f, 0.55f, 0.65f, 1.0f);
	bool use_sky_octmap = false;
	RID sky_octmap;
	RID studio_matcap_tex;
	RID scene_dir_shadow_atlas;
	bool has_scene_dir_shadow = false;
	Projection scene_dir_shadow_vp;
	Rect2 scene_dir_shadow_rect;
	uint32_t active_char_mask = 0;
	Projection char_shadow_vp[RendererSceneRender::EndFieldRuntimeState::MAX_CHARACTER_SLOTS];
	Vector3 char_light_dir[RendererSceneRender::EndFieldRuntimeState::MAX_CHARACTER_SLOTS];
	float char_bias[RendererSceneRender::EndFieldRuntimeState::MAX_CHARACTER_SLOTS] = {};
};

class EndFieldPipeline {
public:
	static constexpr uint32_t CHAR_SHADOW_RES = 1024;
	static constexpr uint32_t MAX_CHAR_SLOTS = RendererSceneRender::EndFieldRuntimeState::MAX_CHARACTER_SLOTS;
	static constexpr uint32_t MAX_CAPSULES = RendererSceneRender::EndFieldRuntimeState::MAX_CAPSULES;

	struct GlobalUniformData {
		float rain_wet_params[4]; // x=rain_intensity, y=wet_height, z=highlight_sat_protect, w=sharpen_strength
		float gi_params[4]; // x=gi_mode, y=gi_sat_clamp, z=capsule_intensity, w=endfield_enabled
		float char_positions[MAX_CHAR_SLOTS][4]; // xyz = world pos, w = active (1 or 0)
	};

private:
	struct CapsuleUBOData {
		float inv_projection[16];
		float cam_transform[16];
		uint32_t screen_size_count[4];
		float params[4];
		float capsules[MAX_CAPSULES * 2][4];
	};

	struct ShadowResolveUBOData {
		float inv_projection[16];
		float cam_transform[16];
		float char_shadow_vp[MAX_CHAR_SLOTS][16];
		float char_light_dir_bias[MAX_CHAR_SLOTS][4];
		float scene_dir_shadow_vp[16];
		float scene_dir_shadow_rect[4];
		uint32_t screen_size_flags[4];
		float pcss_gi_params[4];
		float sky_color_border[4];
	};

	struct DebugPushConstant {
		int32_t screen_size[2];
		uint32_t debug_mode;
		uint32_t pad;
	};

	struct ScreenRainPushConstant {
		int32_t screen_size[2];
		float intensity;
		float time;
	};

	EndfieldCapsuleShadowShaderRD capsule_shader;
	RID capsule_shader_version;
	RID capsule_pipeline;

	EndfieldSsShadowResolveShaderRD shadow_resolve_shader;
	RID shadow_resolve_shader_version;
	RID shadow_resolve_pipeline;

	EndfieldDebugVisShaderRD debug_vis_shader;
	RID debug_vis_shader_version;
	RID debug_vis_pipeline;

	EndfieldScreenRainShaderRD screen_rain_shader;
	RID screen_rain_shader_version;
	RID screen_rain_pipeline;

	RID capsule_ubo;
	RID shadow_ubo;
	RID global_ubo;
	RID default_uint2_tex;
	RID default_white_tex;
	RID linear_clamp_sampler;
	RID nearest_clamp_sampler;

	static void _store_matrix(const Projection &p_mtx, float *r_out);
	static void _store_transform(const Transform3D &p_xform, float *r_out);

public:
	EndFieldPipeline();
	~EndFieldPipeline();

	RID get_global_ubo() const { return global_ubo; }
	RID get_default_uint2_texture() const { return default_uint2_tex; }
	RID get_default_white_texture() const { return default_white_tex; }

	void update_global_ubo(bool p_enabled, const EndFieldPassParams &p_params, const RendererSceneRender::EndFieldRuntimeState &p_state);

	static void compute_char_shadow_xform(const AABB &p_bounds, const Vector3 &p_light_dir, Transform3D &r_cam_xform, Projection &r_proj);

	// Ensures 1024x1024x4 D32_SFLOAT texture array exists and returns slice framebuffer for slot [0..3].
	RID ensure_char_shadow_slice_fb(Ref<RenderSceneBuffersRD> p_rb, uint32_t p_slot);
	void ensure_screen_buffers(Ref<RenderSceneBuffersRD> p_rb);

	void render_capsule_shadows(Ref<RenderSceneBuffersRD> p_rb, const EndFieldPassParams &p_params, const RendererSceneRender::EndFieldRuntimeState &p_state);
	void render_ss_shadow_and_gi(Ref<RenderSceneBuffersRD> p_rb, const EndFieldPassParams &p_params);
	void render_debug_vis(Ref<RenderSceneBuffersRD> p_rb, uint32_t p_debug_mode);
	RID render_screen_rain(Ref<RenderSceneBuffersRD> p_rb, float p_intensity, float p_time);

	void reclaim_buffers(Ref<RenderSceneBuffersRD> p_rb);
};

} // namespace RendererSceneRenderImplementation
