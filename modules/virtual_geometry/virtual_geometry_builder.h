/**************************************************************************/
/*  virtual_geometry_builder.h                                            */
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

#include "core/math/vector3.h"
#include "core/templates/local_vector.h"

#include <cstring>

// Builds a Nanite-style cluster hierarchy from an indexed triangle mesh.
//
// The mesh is split into clusters of up to 128 triangles. Clusters are then
// grouped (about 8 per group, preferring clusters that share edges), each group
// is simplified to half its triangles with the group's outer border locked, and
// the result is split into new clusters. Repeating this builds a DAG whose
// roots are a handful of coarse clusters.
//
// Every cluster carries two LOD spheres with an error in mesh units:
// - self: the error made to produce this cluster (0 for source clusters),
// - parent: the error of the group that replaces it (FLT_MAX for roots).
// Errors and spheres grow monotonically from children to parents, so a cut
// that draws every cluster whose self error projects below a pixel threshold
// and whose parent error projects above it is crack-free: neighbouring
// clusters always agree on the shared, locked border.
//
// Simplification never moves vertices, so every level indexes into the
// source vertex buffer and attributes stay exact. Only Settings::preserve_area
// adds vertices: copies of source vertices at other places. It moves parts that
// lie inside one group as a whole, so the borders of groups stay the same.
//
// Skinned meshes are clustered in their bind pose. The bone weights count in the
// simplifier's error as the distance they can move the surface: the weight times
// the reach of the bone, which is the size of the area it shares with another one.
// Even with exact weights, a large triangle stays flat where small ones follow the
// bend of a joint: that part of the error is kept apart, as it depends on the pose.
// Each LOD sphere lists the bones and the pairs of bones that move what is in it,
// so its place and error can be bounded in any pose.
class VirtualGeometryBuilder {
public:
	struct Sphere {
		Vector3 center;
		float radius = 0.0f;
		float error = 0.0f;
		// Into Result::skin_lists: first the bones, then the bone pairs, then for each pair,
		// as the bits of a float, how far triangles cut corners where the pair bends the
		// mesh, per unit that the transforms of its bones differ.
		uint32_t skin_offset = 0;
		uint32_t bone_count = 0;
		uint32_t pair_count = 0;
	};

	// Bones that meet in at least one triangle, and a sphere around those of the source.
	struct BonePair {
		int32_t bones[2] = {};
		Vector3 center;
		float radius = 0.0f;
		float reach = 0.0f; // What the error of these bones' weights was measured with; 0 without a source triangle.
	};

	static uint32_t float_to_bits(float p_value) {
		uint32_t bits;
		memcpy(&bits, &p_value, sizeof(bits));
		return bits;
	}
	static float bits_to_float(uint32_t p_bits) {
		float value;
		memcpy(&value, &p_bits, sizeof(value));
		return value;
	}

	struct Skinning {
		const int32_t *bones = nullptr; // influences per vertex, like the weights.
		const float *weights = nullptr;
		uint32_t influences = 4;
	};

	struct Cluster {
		uint32_t index_offset = 0; // Into Result::indices.
		uint32_t index_count = 0;
		uint32_t level = 0; // 0 = source triangles.
		Sphere self; // LOD sphere and error of this cluster.
		Sphere parent; // LOD sphere and error of the group that replaces it.
		Vector3 cull_center; // Tight bounds of this cluster's own triangles.
		float cull_radius = 0.0f;
		Vector3 cone_axis; // Normal cone for backface culling.
		float cone_cutoff = 1.0f; // cos(half angle); 1 = no cone.
	};

	struct Settings {
		uint32_t max_triangles = 128;
		uint32_t min_triangles = 64;
		uint32_t max_vertices = 192;
		uint32_t group_size = 8;
		// A group that cannot lose at least this share of its triangles stops
		// simplifying; its clusters become roots.
		float min_reduction = 0.15f;
		// Weights of the normal and UV attributes in the simplifier's error.
		float normal_weight = 0.5f;
		float uv_weight = 1.0f;
		// Grows small, loose, open parts, like leaves, to make up for those that
		// simplification takes away. Not for skinned meshes.
		bool preserve_area = false;
	};

	// A copy of a source vertex at another place.
	struct MovedVertex {
		uint32_t source = 0;
		Vector3 position;
	};

	struct Result {
		LocalVector<uint32_t> indices;
		LocalVector<Cluster> clusters;
		LocalVector<uint32_t> skin_lists;
		LocalVector<BonePair> bone_pairs;
		LocalVector<MovedVertex> moved_vertices; // Indices from the source's vertex count on.
		uint32_t level_count = 0;
		uint32_t source_triangles = 0;
		uint32_t root_triangles = 0; // Triangles in the coarsest possible cut.
	};

	// p_normals, p_uvs, p_locked and p_skinning may be null. Vertices with p_locked set stay
	// in place at every level. Returns false on invalid input.
	static bool build(const Vector3 *p_positions, uint32_t p_vertex_count, const Vector3 *p_normals, const Vector2 *p_uvs, const uint32_t *p_indices, uint32_t p_index_count, const Settings &p_settings, Result &r_result, const uint8_t *p_locked = nullptr, const Skinning *p_skinning = nullptr);
};
