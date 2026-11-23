/**************************************************************************/
/*  lumen_surface_cache.h                                                 */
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

#pragma once

#include "core/math/aabb.h"
#include "core/math/transform_3d.h"
#include "core/templates/local_vector.h"
#include "core/templates/rid.h"

namespace RendererSceneRenderImplementation {

// Per view. GPU images belong to the matching RenderSceneBuffersRD context.
struct LumenSurfaceCache {
	static constexpr uint32_t SLOT_COUNT = 64;
	static constexpr uint32_t FACES = 6;
	static constexpr uint32_t PAGE_SIZE = 32;
	static constexpr uint32_t COLUMNS = 24;
	static constexpr uint32_t ROWS = SLOT_COUNT * FACES / COLUMNS;
	static constexpr uint32_t UPDATES_PER_FRAME = 2;
	static constexpr uint32_t TEXTURE_REFRESH_FRAMES = 120;

	struct Slot {
		RID instance;
		AABB bounds;
		Transform3D transform;
		uint64_t signature = 0;
		uint64_t last_capture_frame = 0;
		uint32_t layers = 0;
		uint32_t revision = 0;
	};
	LocalVector<Slot> slots;
	uint32_t next_slot = 0;
	uint32_t next_revision = 1;
	uint64_t last_frame = UINT64_MAX;
	uint32_t lighting_hash = 0;
	float last_exposure_normalization = 1.0f;
};

} // namespace RendererSceneRenderImplementation
