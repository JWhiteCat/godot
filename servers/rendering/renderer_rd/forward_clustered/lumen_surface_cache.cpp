/**************************************************************************/
/*  lumen_surface_cache.cpp                                               */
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
/* the following conditions:                                               */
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

#include "lumen_card_lighting.h"
#include "lumen_scene_rt.h"
#include "lumen_sdf.h"
#include "render_forward_clustered.h"

#include "core/config/project_settings.h"
#include "core/os/os.h"
#include "core/templates/hashfuncs.h"
#include "servers/rendering/renderer_compositor.h"
#include "servers/rendering/renderer_rd/framebuffer_cache_rd.h"
#include "servers/rendering/renderer_rd/storage_rd/mesh_storage.h"
#include "servers/rendering/rendering_server_globals.h"

using namespace RendererSceneRenderImplementation;

bool RenderForwardClustered::surface_cache_enabled() const {
#ifdef WINDOWS_ENABLED
	static const bool enabled = bool(GLOBAL_GET("rendering/renderer/lumen/deferred_enabled")) && OS::get_singleton()->get_current_rendering_driver_name() == "vulkan";
	return enabled;
#else
	return false;
#endif
}

bool RenderForwardClustered::environment_uses_lumen(RID p_env) const {
#ifdef WINDOWS_ENABLED
	if (p_env.is_null() || OS::get_singleton()->get_current_rendering_driver_name() != "vulkan") {
		return false;
	}
	return is_environment(p_env) && (environment_get_lumen_gi_enabled(p_env) || environment_get_lumen_reflection_enabled(p_env));
#else
	return false;
#endif
}

void RenderForwardClustered::update_surface_cache(const Ref<RenderSceneBuffers> &p_buffers, const Vector<SurfaceCacheCandidate> &p_instances, const Vector3 &p_camera_position, const Vector<RID> &p_lights, RID p_environment, RID p_camera_attributes) {
	Ref<RenderSceneBuffersRD> rb = p_buffers;
	if (rb.is_null() || !rb->has_custom_data(RB_SCOPE_FORWARD_CLUSTERED)) {
		return;
	}
	Ref<RenderBufferDataForwardClustered> data = rb->get_custom_data(RB_SCOPE_FORWARD_CLUSTERED);
	LumenSurfaceCache &cache = data->surface_cache;
	using Cache = LumenSurfaceCache;
	const uint64_t frame = RSG::rasterizer->get_frame_number();
	if (cache.last_frame == frame) {
		return;
	}
	cache.last_frame = frame;

	float exposure_normalization = 1.0f;
	if (p_camera_attributes.is_valid()) {
		exposure_normalization = RSG::camera_attributes->camera_attributes_get_exposure_normalization_factor(p_camera_attributes);
	}
	if (Math::abs(exposure_normalization - cache.last_exposure_normalization) > 1e-6f) {
		for (Cache::Slot &slot : cache.slots) {
			if (slot.instance.is_valid()) {
				slot.revision = 0;
			}
		}
		cache.last_exposure_normalization = exposure_normalization;
	}

	bool metadata_dirty = cache.slots.is_empty();
	if (cache.slots.is_empty()) {
		if (p_instances.is_empty()) {
			return;
		}
		cache.slots.resize(Cache::SLOT_COUNT);
	}
	_update_dirty_geometry_instances();
	struct Candidate {
		const SurfaceCacheCandidate *source = nullptr;
		real_t distance = 0;
		uint64_t signature = 0;
		bool animated = false;
		bool textured = false;

		bool operator<(const Candidate &p_other) const {
			return distance == p_other.distance ? source->instance.get_id() < p_other.source->instance.get_id() : distance < p_other.distance;
		}
	};
	LocalVector<Candidate> candidates;
	for (const SurfaceCacheCandidate &source : p_instances) {
		GeometryInstanceForwardClustered *geometry = static_cast<GeometryInstanceForwardClustered *>(source.geometry);
		if (!geometry->transformed_aabb.has_surface() || !geometry->transformed_aabb.is_finite() || geometry->force_alpha < 0.99f) {
			continue;
		}
		uint64_t signature = hash_murmur3_one_64(geometry->surface_cache_revision, source.material_revision);
		bool animated = source.mesh_instance.is_valid();
		bool textured = false;
		bool opaque = false;
		for (GeometryInstanceSurfaceDataCache *surface = geometry->surface_caches; surface; surface = surface->next) {
			if (surface->flags & GeometryInstanceSurfaceDataCache::FLAG_PASS_OPAQUE) {
				opaque = true;
				signature = hash_murmur3_one_64(surface->material->surface_cache_revision, uint32_t(signature));
				animated |= surface->shader->uses_time || surface->material->uses_global_shader_uniforms() || !surface->material->render_target_cache.is_empty();
				textured |= !surface->shader->texture_uniforms.is_empty();
			}
		}
		if (opaque) {
			const Vector3 nearest = p_camera_position.clamp(geometry->transformed_aabb.position, geometry->transformed_aabb.get_end());
			candidates.push_back({ &source, nearest.distance_squared_to(p_camera_position), signature, animated, textured });
		}
	}
	candidates.sort();
	if (candidates.size() > Cache::SLOT_COUNT) {
		candidates.resize(Cache::SLOT_COUNT);
	}

	// Keep resident pages stable when camera ordering changes. Only evict instances
	// missing from this view's scene/layer membership or its bounded working set.
	const Candidate *residents[Cache::SLOT_COUNT] = {};
	HashMap<RID, uint32_t> selected;
	for (uint32_t i = 0; i < candidates.size(); i++) {
		selected.insert(candidates[i].source->instance, i);
	}
	for (uint32_t i = 0; i < Cache::SLOT_COUNT; i++) {
		Cache::Slot &slot = cache.slots[i];
		if (slot.instance.is_null()) {
			continue;
		}
		const uint32_t *candidate = selected.getptr(slot.instance);
		if (candidate) {
			residents[i] = &candidates[*candidate];
			selected.erase(slot.instance);
		} else {
			slot = Cache::Slot();
			metadata_dirty = true;
		}
	}
	uint32_t free_slot = 0;
	for (const Candidate &candidate : candidates) {
		if (!selected.has(candidate.source->instance)) {
			continue;
		}
		while (residents[free_slot]) {
			free_slot++;
		}
		residents[free_slot] = &candidate;
		cache.slots[free_slot].instance = candidate.source->instance;
	}
	for (uint32_t i = 0; i < Cache::SLOT_COUNT; i++) {
		if (!residents[i]) {
			continue;
		}
		const Candidate &candidate = *residents[i];
		const auto *geometry = static_cast<const GeometryInstanceForwardClustered *>(candidate.source->geometry);
		Cache::Slot &slot = cache.slots[i];
		if (slot.signature != candidate.signature || slot.transform != geometry->transform || slot.bounds != geometry->transformed_aabb || slot.layers != geometry->layer_mask) {
			slot.bounds = geometry->transformed_aabb;
			slot.transform = geometry->transform;
			slot.signature = candidate.signature;
			slot.layers = geometry->layer_mask;
			slot.revision = 0;
			metadata_dirty = true;
		}
	}

	const StringName atlas_scope = SNAME("lumen_surface_cache");
	const StringName scratch_scope = SNAME("lumen_card_scratch");
	const StringName names[] = { SNAME("albedo"), SNAME("normal"), SNAME("orm"), SNAME("emission"), SNAME("depth") };
	const RD::DataFormat formats[] = { RD::DATA_FORMAT_R8G8B8A8_UNORM, RD::DATA_FORMAT_R8G8B8A8_UNORM, RD::DATA_FORMAT_R8G8B8A8_UNORM, RD::DATA_FORMAT_R16G16B16A16_SFLOAT, RD::DATA_FORMAT_R32_SFLOAT };
	const Size2i tile(Cache::PAGE_SIZE, Cache::PAGE_SIZE);
	const Size2i atlas_size(Cache::COLUMNS * Cache::PAGE_SIZE, Cache::ROWS * Cache::PAGE_SIZE);
	RD *rd = RD::get_singleton();
	RID atlas[5], scratch[5];
	for (int layer = 0; layer < 5; layer++) {
		atlas[layer] = rb->create_texture(atlas_scope, names[layer], formats[layer], RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT | RD::TEXTURE_USAGE_CAN_COPY_TO_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT, RD::TEXTURE_SAMPLES_1, atlas_size, 1);
		scratch[layer] = rb->create_texture(scratch_scope, names[layer], formats[layer], RD::TEXTURE_USAGE_COLOR_ATTACHMENT_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT, RD::TEXTURE_SAMPLES_1, tile, 1);
	}
	const RD::DataFormat z_format = rd->texture_is_format_supported_for_usage(RD::DATA_FORMAT_D32_SFLOAT, RD::TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT) ? RD::DATA_FORMAT_D32_SFLOAT : RD::DATA_FORMAT_X8_D24_UNORM_PACK32;
	const RID depth = rb->create_texture(scratch_scope, SNAME("z"), z_format, RD::TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT, RD::TEXTURE_SAMPLES_1, tile, 1);
	const RID fb = FramebufferCacheRD::get_singleton()->get_cache(scratch[0], scratch[1], scratch[2], scratch[3], scratch[4], depth);
	ERR_FAIL_COND(fb.is_null());

	uint32_t refreshed = 0;
	// First prioritize invalidated/new slots (revision == 0) so moved/added offscreen objects update immediately.
	for (uint32_t pass = 0; pass < 2 && refreshed < Cache::UPDATES_PER_FRAME; pass++) {
		for (uint32_t scanned = 0; scanned < Cache::SLOT_COUNT && refreshed < Cache::UPDATES_PER_FRAME; scanned++) {
			uint32_t index = (pass == 0) ? scanned : cache.next_slot;
			if (pass == 1) {
				cache.next_slot = (cache.next_slot + 1) % Cache::SLOT_COUNT;
			}
			const Candidate *candidate = residents[index];
			Cache::Slot &slot = cache.slots[index];
			if (!candidate) {
				continue;
			}
			// ImageTexture data can change in place without a material RID/parameter update.
			const bool refresh_texture = candidate->textured && frame - slot.last_capture_frame >= Cache::TEXTURE_REFRESH_FRAMES;
			if (pass == 0) {
				if (slot.revision != 0) {
					continue;
				}
			} else {
				if (slot.revision != 0 && !candidate->animated && !refresh_texture) {
					continue;
				}
				if (slot.last_capture_frame == frame) {
					continue;
				}
			}
			if (candidate->source->mesh_instance.is_valid()) {
				RSG::mesh_storage->mesh_instance_check_for_update(candidate->source->mesh_instance);
				RSG::mesh_storage->update_mesh_instances();
			}
			cull_argument.clear();
			cull_argument.push_back(candidate->source->geometry);
			const Vector3 half = slot.bounds.size * 0.5;
			for (uint32_t face = 0; face < Cache::FACES; face++) {
				Vector3 outward;
				outward[face / 2] = (face % 2 == 0) ? 1.0 : -1.0;
				const Basis basis = Basis::looking_at(-outward, face / 2 == 1 ? Vector3(0, 0, 1) : Vector3(0, 1, 0));
				const real_t width = MAX(real_t(0.001), half.dot(basis.get_column(0).abs()));
				const real_t height = MAX(real_t(0.001), half.dot(basis.get_column(1).abs()));
				const real_t thickness = half[face / 2];
				const real_t margin = MAX(real_t(0.01), thickness * 0.01);
				const Transform3D camera(basis, slot.bounds.get_center() + outward * (thickness + margin));
				Projection projection;
				projection.set_orthogonal(-width, width, -height, height, margin * 0.5, 2.0 * (thickness + margin));
				_render_material_pass(camera, projection, true, cull_argument, fb, Rect2i(Point2i(), tile), exposure_normalization, true);
				const uint32_t page = index * Cache::FACES + face;
				const Vector3 dst((page % Cache::COLUMNS) * Cache::PAGE_SIZE, (page / Cache::COLUMNS) * Cache::PAGE_SIZE, 0);
				for (int layer = 0; layer < 5; layer++) {
					rd->texture_copy(scratch[layer], atlas[layer], Vector3(), dst, Vector3(tile.x, tile.y, 1), 0, 0, 0, 0);
				}
			}
			cull_argument.clear();
			slot.last_capture_frame = frame;
			slot.revision = cache.next_revision++;
			if (cache.next_revision == 0) {
				cache.next_revision = 1;
			}
			metadata_dirty = true;
			refreshed++;
		}
	}

	if (metadata_dirty) {
		const uint32_t pages = Cache::FACES * Cache::SLOT_COUNT;
		const uint32_t usage = RD::TEXTURE_USAGE_CAN_UPDATE_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT;
		RID owners = rb->create_texture(atlas_scope, SNAME("owners"), RD::DATA_FORMAT_R32G32B32A32_UINT, usage, RD::TEXTURE_SAMPLES_1, Size2i(1, pages), 1);
		RID bounds = rb->create_texture(atlas_scope, SNAME("bounds"), RD::DATA_FORMAT_R32G32B32A32_SFLOAT, usage, RD::TEXTURE_SAMPLES_1, Size2i(2, pages), 1);
		Vector<uint8_t> owner_data, bounds_data;
		owner_data.resize_initialized(pages * 4 * sizeof(uint32_t));
		bounds_data.resize_initialized(pages * 8 * sizeof(float));
		uint32_t *owner_ptr = reinterpret_cast<uint32_t *>(owner_data.ptrw());
		float *bounds_ptr = reinterpret_cast<float *>(bounds_data.ptrw());
		for (uint32_t page = 0; page < pages; page++) {
			const Cache::Slot &slot = cache.slots[page / Cache::FACES];
			if (slot.instance.is_null()) {
				continue;
			}
			const uint64_t id = slot.instance.get_id();
			owner_ptr[page * 4] = uint32_t(id);
			owner_ptr[page * 4 + 1] = uint32_t(id >> 32);
			owner_ptr[page * 4 + 2] = page % Cache::FACES;
			owner_ptr[page * 4 + 3] = slot.revision;
			for (int axis = 0; axis < 3; axis++) {
				bounds_ptr[page * 8 + axis] = slot.bounds.get_center()[axis];
				bounds_ptr[page * 8 + 4 + axis] = slot.bounds.size[axis] * 0.5;
			}
			bounds_ptr[page * 8 + 3] = float(slot.layers & 0xffff);
			bounds_ptr[page * 8 + 7] = float(slot.layers >> 16);
		}
		rd->texture_update(owners, 0, owner_data);
		rd->texture_update(bounds, 0, bounds_data);
	}
	if (!lumen_card_lighting) {
		lumen_card_lighting = memnew(LumenCardLighting);
	}
	lumen_card_lighting->update(rb, p_lights, is_using_physical_light_units(), exposure_normalization, metadata_dirty, cache.lighting_hash);

	if (environment_uses_lumen(p_environment)) {
		if (!lumen_scene_rt) {
			lumen_scene_rt = memnew(LumenSceneRT);
		}
		const RSE::EnvironmentLumenTracingMode tracing_mode = environment_get_lumen_tracing_mode(p_environment);
		const bool want_hw = (tracing_mode != RSE::ENV_LUMEN_TRACING_SOFTWARE) && lumen_scene_rt->is_supported();
		lumen_scene_rt->update(p_instances, cache, p_camera_position, p_lights, is_using_physical_light_units(), exposure_normalization, frame, want_hw);
		if (!lumen_sdf) {
			lumen_sdf = memnew(LumenSDF);
		}
		const bool need_sdf = !want_hw || !lumen_scene_rt->has_valid_tlas() || get_debug_draw_mode() == RSE::VIEWPORT_DEBUG_DRAW_LUMEN_DISTANCE_FIELD;
		const bool build_hf = environment_get_lumen_heightfield_enabled(p_environment);
		lumen_sdf->update(rb, p_instances, p_camera_position, frame, need_sdf, build_hf);
	}
}
