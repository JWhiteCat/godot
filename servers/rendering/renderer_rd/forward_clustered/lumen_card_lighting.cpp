/**************************************************************************/
/*  lumen_card_lighting.cpp                                               */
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

#include "lumen_card_lighting.h"

#include "lumen_surface_cache.h"

#include "core/templates/hashfuncs.h"
#include "servers/rendering/renderer_rd/storage_rd/light_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"

using namespace RendererSceneRenderImplementation;

namespace {
// Matches CardLight's std430 layout in lumen_card_lighting.glsl.
struct CardLight {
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
static_assert(sizeof(CardLight) == 96);
} // namespace

LumenCardLighting::LumenCardLighting() {
	Vector<String> modes;
	modes.push_back("");
	shader.initialize(modes);
	version = shader.version_create();
	pipeline = RD::get_singleton()->compute_pipeline_create(shader.version_get_shader(version, 0));
}

LumenCardLighting::~LumenCardLighting() {
	if (light_buffer.is_valid()) {
		RD::get_singleton()->free_rid(light_buffer);
	}
	shader.version_free(version);
}

void LumenCardLighting::update(const Ref<RenderSceneBuffersRD> &p_buffers, const Vector<RID> &p_lights, bool p_physical_units, float p_exposure_normalization, bool p_cards_changed, uint32_t &r_previous_hash) {
	RendererRD::LightStorage *storage = RendererRD::LightStorage::get_singleton();
	Vector<RID> ordered_lights = p_lights;
	ordered_lights.sort();
	LocalVector<CardLight> lights;
	RID previous_instance;
	for (RID instance : ordered_lights) {
		if (instance == previous_instance) {
			continue;
		}
		previous_instance = instance;
		const RID light = storage->light_instance_get_base_light(instance);
		const RSE::LightType type = storage->light_get_type(light);
		if (type == RSE::LIGHT_DIRECTIONAL && storage->light_directional_get_sky_mode(light) == RSE::LIGHT_DIRECTIONAL_SKY_MODE_SKY_ONLY) {
			continue;
		}
		const Transform3D transform = storage->light_instance_get_base_transform(instance);
		const Basis axes = transform.basis.orthonormalized();
		float energy = storage->light_get_param(light, RSE::LIGHT_PARAM_ENERGY);
		if (p_physical_units) {
			energy *= storage->light_get_param(light, RSE::LIGHT_PARAM_INTENSITY);
			if (type == RSE::LIGHT_OMNI) {
				energy /= 4.0f * Math::PI;
			} else if (type == RSE::LIGHT_SPOT) {
				energy /= Math::PI;
			} else if (type == RSE::LIGHT_AREA) {
				energy /= 2.0f * Math::PI;
			}
			energy *= p_exposure_normalization;
		} else {
			energy *= Math::PI;
		}
		if (storage->light_is_negative(light)) {
			energy = -energy;
		}
		const Color color = storage->light_get_color(light).srgb_to_linear() * energy;
		CardLight entry = {};
		entry.type = type;
		entry.layers = storage->light_get_cull_mask(light);
		entry.range = storage->light_get_param(light, RSE::LIGHT_PARAM_RANGE);
		entry.attenuation = storage->light_get_param(light, RSE::LIGHT_PARAM_ATTENUATION);
		entry.cosine = Math::cos(Math::deg_to_rad(storage->light_get_param(light, RSE::LIGHT_PARAM_SPOT_ANGLE)));
		entry.inverse_spot_attenuation = 1.0f / MAX(0.0001f, storage->light_get_param(light, RSE::LIGHT_PARAM_SPOT_ATTENUATION));
		for (int axis = 0; axis < 3; axis++) {
			entry.position[axis] = transform.origin[axis];
			entry.direction[axis] = -axes.get_column(2)[axis];
			entry.color[axis] = color[axis];
		}
		if (type == RSE::LIGHT_AREA) {
			const Vector2 size = storage->light_area_get_size(light);
			for (int axis = 0; axis < 3; axis++) {
				entry.area_x[axis] = axes.get_column(0)[axis] * size.x;
				entry.area_y[axis] = axes.get_column(1)[axis] * size.y;
			}
			entry.area_x[3] = storage->light_area_get_normalize_energy(light) ? 1.0f : size.x * size.y;
		}
		lights.push_back(entry);
	}
	const uint32_t bytes = lights.size() * sizeof(CardLight);
	const uint32_t hash = lights.is_empty() ? 0 : hash_murmur3_buffer(lights.ptr(), bytes);
	const StringName scope = SNAME("lumen_surface_cache");
	if (!p_cards_changed && hash == r_previous_hash && p_buffers->has_texture(scope, SNAME("direct_diffuse"))) {
		return;
	}
	ERR_FAIL_COND(pipeline.is_null());
	RD *rd = RD::get_singleton();
	if (buffer_capacity < MAX(1u, lights.size())) {
		if (light_buffer.is_valid()) {
			rd->free_rid(light_buffer);
		}
		buffer_capacity = Math::next_power_of_2(MAX(1u, lights.size()));
		light_buffer = rd->storage_buffer_create(buffer_capacity * sizeof(CardLight));
	}
	if (bytes) {
		rd->buffer_update(light_buffer, 0, bytes, lights.ptr());
	}
	const RID sampler = RendererRD::MaterialStorage::get_singleton()->sampler_rd_get_default(RSE::CANVAS_ITEM_TEXTURE_FILTER_NEAREST, RSE::CANVAS_ITEM_TEXTURE_REPEAT_DISABLED);
	const StringName names[] = { SNAME("albedo"), SNAME("normal"), SNAME("orm"), SNAME("depth"), SNAME("owners"), SNAME("bounds") };
	LocalVector<RD::Uniform> uniforms;
	for (uint32_t i = 0; i < 6; i++) {
		RD::Uniform uniform;
		uniform.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
		uniform.binding = i;
		uniform.append_id(sampler);
		uniform.append_id(p_buffers->get_texture(scope, names[i]));
		uniforms.push_back(uniform);
	}
	const Size2i size(LumenSurfaceCache::COLUMNS * LumenSurfaceCache::PAGE_SIZE, LumenSurfaceCache::ROWS * LumenSurfaceCache::PAGE_SIZE);
	const uint32_t usage = RD::TEXTURE_USAGE_STORAGE_BIT | RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_CAN_COPY_FROM_BIT;
	const RID direct = p_buffers->create_texture(scope, SNAME("direct_diffuse"), RD::DATA_FORMAT_R16G16B16A16_SFLOAT, usage, RD::TEXTURE_SAMPLES_1, size, 1);
	const RID coverage = p_buffers->create_texture(scope, SNAME("albedo_valid"), RD::DATA_FORMAT_R8G8B8A8_UNORM, usage, RD::TEXTURE_SAMPLES_1, size, 1);
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 6, direct));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 7, coverage));
	uniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 8, light_buffer));
	const RID set = UniformSetCacheRD::get_singleton()->get_cache_vec(shader.version_get_shader(version, 0), 0, uniforms);
	ERR_FAIL_COND(set.is_null());
	const uint32_t push[] = { lights.size(), LumenSurfaceCache::PAGE_SIZE, LumenSurfaceCache::COLUMNS, 0 };
	const RD::ComputeListID list = rd->compute_list_begin();
	rd->compute_list_bind_compute_pipeline(list, pipeline);
	rd->compute_list_bind_uniform_set(list, set, 0);
	rd->compute_list_set_push_constant(list, push, sizeof(push));
	rd->compute_list_dispatch_threads(list, size.x, size.y, 1);
	rd->compute_list_end();
	r_previous_hash = hash;
}
