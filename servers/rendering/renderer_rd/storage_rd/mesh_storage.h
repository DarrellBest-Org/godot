/**************************************************************************/
/*  mesh_storage.h                                                        */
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

#include "core/os/prefetch.h"
#include "core/templates/local_vector.h"
#include "core/templates/rid_owner.h"
#include "core/templates/self_list.h"
#include "servers/rendering/renderer_compositor.h"
#include "servers/rendering/renderer_rd/effects/multimesh_culler.h"
#include "servers/rendering/renderer_rd/shaders/skeleton.glsl.gen.h"
#include "servers/rendering/renderer_rd/storage_rd/blend_shape_packer.h"
#include "servers/rendering/rendering_server_globals.h"
#include "servers/rendering/storage/mesh_storage.h"
#include "servers/rendering/storage/utilities.h"

namespace RendererRD {

class MeshStorage : public RendererMeshStorage {
public:
	// The vertices are edited at runtime, so how large a unit of UV is isn't known.
	static constexpr float UV_SIZE_DYNAMIC = -1.0f;

	enum DefaultRDBuffer {
		DEFAULT_RD_BUFFER_VERTEX,
		DEFAULT_RD_BUFFER_NORMAL,
		DEFAULT_RD_BUFFER_TANGENT,
		DEFAULT_RD_BUFFER_COLOR,
		DEFAULT_RD_BUFFER_TEX_UV,
		DEFAULT_RD_BUFFER_TEX_UV2,
		DEFAULT_RD_BUFFER_CUSTOM0,
		DEFAULT_RD_BUFFER_CUSTOM1,
		DEFAULT_RD_BUFFER_CUSTOM2,
		DEFAULT_RD_BUFFER_CUSTOM3,
		DEFAULT_RD_BUFFER_BONES,
		DEFAULT_RD_BUFFER_WEIGHTS,
		DEFAULT_RD_BUFFER_MAX,
	};

	enum IndirectMultiMesh : uint32_t {
		INDIRECT_MULTIMESH_COMMAND_STRIDE = 5
	};

	// Gets the CPU data of each triangle surface as it is added, so ray tracing can keep its own copy of the
	// geometry (the draw buffers are not built for acceleration structures and the CPU data is gone afterwards).
	class RayTracingGeometryListener {
	public:
		static constexpr uint32_t INVALID_GEOMETRY = UINT32_MAX;
		// Called from whichever thread creates the mesh; the others come from the render thread.
		virtual uint32_t ray_tracing_geometry_add(const RenderingServerTypes::SurfaceData &p_surface) = 0;
		virtual void ray_tracing_geometry_free(uint32_t p_geometry) = 0;
		// Part of the surface's position array (tightly packed float3) changed; p_offset is in bytes.
		virtual void ray_tracing_geometry_update_positions(uint32_t p_geometry, uint32_t p_offset, Span<uint8_t> p_data) = 0;
		virtual ~RayTracingGeometryListener() {}
	};

private:
	static MeshStorage *singleton;

	RayTracingGeometryListener *ray_tracing_listener = nullptr;

public:
	// Finds, once the depth prepass is drawn, what was culled from the camera's
	// draw commands although it can be seen (see multimesh_set_indirect_view).
	class IndirectViewCuller {
	public:
		virtual bool has_late_view(RID p_render_target) const = 0;
		// Fills the late commands. p_projection is the one the depth was drawn with.
		virtual void cull_late(RID p_render_target, RID p_depth, RD::TextureSamples p_samples, const Size2i &p_size, const Projection &p_projection, const Transform3D &p_camera) = 0;
		virtual ~IndirectViewCuller() {}
	};

	// What a pass draws of an indirect multimesh that is culled for one view.
	enum IndirectPass {
		INDIRECT_PASS_VISIBLE, // Everything the view sees: early and late commands.
		INDIRECT_PASS_EARLY,
		INDIRECT_PASS_LATE, // Only what cull_late() found; other geometry is skipped.
	};

	// The view being drawn. By default none, which draws every command set in full
	// (shadows, reflection probes, other cameras).
	struct IndirectView {
		RID render_target;
		IndirectPass pass = INDIRECT_PASS_VISIBLE;
		bool late_done = false; // cull_late() has run for this view in this frame.
		uint64_t instance_culling = 0; // The number given to multimesh_cull_instances() for this view, or 0.
	};

private:
	IndirectViewCuller *indirect_view_culler = nullptr;
	MultiMeshCuller *multimesh_culler = nullptr; // Created when a multimesh first needs it.
	uint32_t gpu_culled_multimeshes = 0;

	RID default_rd_storage_buffer;

	/* Mesh */

	RID mesh_default_rd_buffers[DEFAULT_RD_BUFFER_MAX];

	struct MeshInstance;

	struct Mesh {
		struct Surface {
			RSE::PrimitiveType primitive = RSE::PRIMITIVE_POINTS;
			uint64_t format = 0;

			uint32_t vertex_count = 0;
			RID vertex_buffer;
			uint32_t vertex_buffer_size = 0;

			RID attribute_buffer;
			uint32_t attribute_buffer_size = 0;

			RID skin_buffer;
			uint32_t skin_buffer_size = 0;

			// A different pipeline needs to be allocated
			// depending on the inputs available in the
			// material.
			// There are never that many geometry/material
			// combinations, so a simple array is the most
			// cache-efficient structure.

			struct Version {
				uint64_t input_mask = 0;
				uint32_t current_buffer = 0;
				uint32_t previous_buffer = 0;
				bool input_motion_vectors = false;
				bool point_size_emulated = false;
				RD::VertexFormatID vertex_format = 0; // The one to ask pipelines for.
				RID vertex_array;
			};

			SpinLock version_lock; //needed to access versions
			Version *versions = nullptr; //allocated on demand
			uint32_t version_count = 0;

			RID index_buffer;
			uint32_t index_buffer_size = 0;
			RID index_array;
			uint32_t index_count = 0;
			uint32_t index_draw_count = 0; // 0 = index_count; set by mesh_surface_set_index_draw_count.
			bool index_buffer_writable = false; // Recreated as a storage buffer for compute writes.

			// Handle of this surface's geometry in the ray tracing scene (INVALID_GEOMETRY when not traced).
			uint32_t ray_tracing_geometry = RayTracingGeometryListener::INVALID_GEOMETRY;

			struct LOD {
				float edge_length = 0.0;
				uint32_t index_count = 0;
				RID index_buffer;
				uint32_t index_buffer_size = 0;
				RID index_array;
			};

			LOD *lods = nullptr;
			uint32_t lod_count = 0;

			AABB aabb;

			Vector<AABB> bone_aabbs;

			// Transform used in runtime bone AABBs compute.
			// As bone AABBs are saved in Mesh space, but bones animation is in Skeleton space.
			Transform3D mesh_to_skeleton_xform;

			Vector4 uv_scale;

			// Length in meters of one unit of UV and UV2, 0 if unknown. Only computed when textures are streamed.
			float uv_size = 0.0;
			float uv2_size = 0.0;

			RID blend_shape_buffer;
			uint32_t blend_shape_buffer_size = 0;
			BlendShapePacker::Storage blend_shape_storage = BlendShapePacker::STORAGE_FULL;

			RID material;

			uint32_t render_index = 0;
			uint64_t render_pass = 0;

			uint32_t multimesh_render_index = 0;
			uint64_t multimesh_render_pass = 0;

			uint32_t particles_render_index = 0;
			uint64_t particles_render_pass = 0;

			RID uniform_set;

			// All surfaces that use the same buffers for everything but indices, this one included. Null if it is the only one.
			// Those with the same index_buffer share their indices too, levels of detail included.
			LocalVector<Surface *> *sharers = nullptr;
		};

		uint32_t blend_shape_count = 0;
		RSE::BlendShapeMode blend_shape_mode = RSE::BLEND_SHAPE_MODE_NORMALIZED;

		Surface **surfaces = nullptr;
		uint32_t surface_count = 0;

		bool has_bone_weights = false;

		AABB aabb;
		AABB custom_aabb;
		uint64_t skeleton_aabb_version = 0;
		RID skeleton_aabb_rid;

		Vector<RID> material_cache;

		List<MeshInstance *> instances;

		RID shadow_mesh;
		HashSet<Mesh *> shadow_owners;

		String path;

		Dependency dependency;
	};

	mutable RID_Owner<Mesh, true> mesh_owner;

	/* Mesh Instance API */

	struct MeshInstance {
		Mesh *mesh = nullptr;
		RID skeleton;
		struct Surface {
			RID vertex_buffer[2];
			RID uniform_set[2];
			uint32_t current_buffer = 0;
			uint32_t previous_buffer = 0;
			uint64_t last_change = 0;

			Mesh::Surface::Version *versions = nullptr; //allocated on demand
			uint32_t version_count = 0;

			// Handle of the deformed copy of this surface in the ray tracing scene, which sets it.
			uint32_t ray_tracing_geometry = RayTracingGeometryListener::INVALID_GEOMETRY;
		};
		LocalVector<Surface> surfaces;
		LocalVector<float> blend_weights;

		RID blend_weights_buffer;
		List<MeshInstance *>::Element *I = nullptr; //used to erase itself
		uint64_t skeleton_version = 0;
		uint64_t deform_version = 0; // Bumped every time the vertex buffers are written.
		bool dirty = false;
		bool weights_dirty = false;
		SelfList<MeshInstance> weight_update_list;
		SelfList<MeshInstance> array_update_list;
		Transform2D canvas_item_transform_2d;
		MeshInstance() :
				weight_update_list(this), array_update_list(this) {}
	};

	RD::VertexFormatID _mesh_surface_generate_vertex_format(uint64_t p_surface_format, uint64_t p_input_mask, bool p_instanced_surface, bool p_input_motion_vectors, bool p_point_size_emulated, uint32_t &r_position_stride);
	void _mesh_surface_generate_version_for_input_mask(Mesh::Surface::Version &v, Mesh::Surface *s, uint64_t p_input_mask, bool p_input_motion_vectors, bool p_point_size_emulated, MeshInstance::Surface *mis = nullptr, uint32_t p_current_buffer = 0, uint32_t p_previous_buffer = 0);
	void _mesh_attach_surface(Mesh *p_mesh, Mesh::Surface *p_surface);
	void _mesh_surface_clear(Mesh *p_mesh, int p_surface);
	Vector<uint8_t> _mesh_surface_get_vertices(const Mesh::Surface *p_surface) const;
	Vector<uint8_t> _mesh_surface_get_indices(const Mesh::Surface *p_surface) const;
	static Span<Mesh::Surface *> _mesh_surface_get_sharers(Mesh::Surface *const &p_surface);
	static bool _mesh_surface_shares_indices(const Mesh::Surface *p_surface);
	static void _mesh_surface_free_index_buffer(Mesh::Surface *p_surface);
	void _mesh_surface_make_indices_writable(Mesh::Surface *p_surface);
	void _mesh_surface_create_uniform_set(Mesh::Surface *p_surface);
	static BlendShapePacker::Layout _mesh_surface_get_blend_shape_layout(uint64_t p_format, uint32_t p_vertex_count, uint32_t p_shape_count);
	Vector<uint8_t> _mesh_surface_get_blend_shapes(const Mesh *p_mesh, const Mesh::Surface *p_surface) const;
	void _mesh_surface_unpack_blend_shapes(const Mesh *p_mesh, Mesh::Surface *p_surface);

	void _mesh_instance_clear(MeshInstance *mi);
	void _mesh_instance_add_surface(MeshInstance *mi, Mesh *mesh, uint32_t p_surface);
	void _mesh_instance_add_surface_buffer(MeshInstance *mi, Mesh *mesh, MeshInstance::Surface *s, uint32_t p_surface, uint32_t p_buffer_index);
	void _mesh_instance_remove_surface(MeshInstance *mi, int p_surface);
	bool _mesh_instance_needs_update(const MeshInstance *mi) const;

	mutable RID_Owner<MeshInstance> mesh_instance_owner;

	SelfList<MeshInstance>::List dirty_mesh_instance_weights;
	SelfList<MeshInstance>::List dirty_mesh_instance_arrays;

	/* MultiMesh */

	struct MultiMesh {
		RID mesh;
		int instances = 0;
		RSE::MultimeshTransformFormat xform_format = RSE::MULTIMESH_TRANSFORM_3D;
		bool uses_colors = false;
		bool uses_custom_data = false;
		int visible_instances = -1;
		AABB aabb;
		AABB custom_aabb;
		bool aabb_dirty = false;
		bool aabb_skipped = false; // Not kept up to date, because custom_aabb was in use.
		bool buffer_set = false;
		bool indirect = false;
		uint32_t indirect_draw_count = 1; // Indirect commands per surface (multi-draw).
		bool indirect_view_sets = false; // Three command sets per surface: everything, early, late.
		RID indirect_view_target; // Render target the early and late sets are for.
		bool indirect_view_late = false; // The early set is incomplete without the late one.
		bool motion_vectors_enabled = false;
		uint32_t motion_vectors_current_offset = 0;
		uint32_t motion_vectors_previous_offset = 0;
		uint64_t motion_vectors_last_change = -1;
		bool motion_vectors_moved = false; // Changed after it was filled.
		uint32_t stride_cache = 0;
		uint32_t color_offset_cache = 0;
		uint32_t custom_data_offset_cache = 0;

		Vector<float> data_cache; //used if individual setting is used
		// The last buffer set as a whole, while there is no data_cache: ray tracing reads the item transforms on the
		// CPU, and this reference saves it a GPU readback. Only kept when ray tracing is on.
		Vector<float> ray_tracing_buffer;
		bool *data_cache_dirty_regions = nullptr;
		uint32_t data_cache_dirty_region_count = 0;
		bool *previous_data_cache_dirty_regions = nullptr;
		uint32_t previous_data_cache_dirty_region_count = 0;

		RID buffer; //storage buffer
		RID skin_buffer; // Not owned. See multimesh_set_skin_buffer().
		RID uniform_set_3d;
		RID uniform_set_2d;
		RID command_buffer; //used if indirect setting is used

		// See multimesh_cull_instances().
		bool gpu_culling = false;
		struct {
			MultiMeshCuller::Buffers buffers;
			uint64_t view = 0; // What the buffers were last filled for:
			const void *owner = nullptr; // the view, and the thing with this multimesh.
			uint32_t previous_offset = 0; // Of the previous transforms among those that stay, in instances.
			LocalVector<uint32_t> first_commands; // Of each surface, which has one for each level of detail.
			LocalVector<uint32_t> commands;
		} culling;

		bool dirty = false;
		MultiMesh *dirty_list = nullptr;

		RendererMeshStorage::MultiMeshInterpolator interpolator;

		Dependency dependency;
	};

	mutable RID_Owner<MultiMesh, true> multimesh_owner;

	MultiMesh *multimesh_dirty_list = nullptr;

	_FORCE_INLINE_ void _multimesh_make_local(MultiMesh *multimesh) const;
	_FORCE_INLINE_ void _multimesh_enable_motion_vectors(MultiMesh *multimesh);
	_FORCE_INLINE_ void _multimesh_update_motion_vectors_data_cache(MultiMesh *multimesh);
	_FORCE_INLINE_ bool _multimesh_uses_motion_vectors(MultiMesh *multimesh);
	_FORCE_INLINE_ void _multimesh_mark_dirty(MultiMesh *multimesh, int p_index, bool p_aabb);
	_FORCE_INLINE_ void _multimesh_mark_all_dirty(MultiMesh *multimesh, bool p_data, bool p_aabb);
	void _multimesh_read_back_aabb(MultiMesh *multimesh);
	_FORCE_INLINE_ void _multimesh_re_create_aabb(MultiMesh *multimesh, const float *p_data, int p_instances);

	/* Skeleton */

	struct SkeletonShader {
		struct PushConstant {
			uint32_t has_normal;
			uint32_t has_tangent;
			uint32_t has_skeleton;
			uint32_t has_blend_shape;

			uint32_t vertex_count;
			uint32_t vertex_stride;
			uint32_t skin_stride;
			uint32_t skin_weight_offset;

			uint32_t blend_shape_count;
			uint32_t normalized_blend_shapes;
			uint32_t normal_tangent_stride;
			uint32_t blend_shape_storage;
			float skeleton_transform_x[2];
			float skeleton_transform_y[2];

			float skeleton_transform_offset[2];
			float inverse_transform_x[2];

			float inverse_transform_y[2];
			float inverse_transform_offset[2];

			float blend_total;
			uint32_t pad[3];
		};

		enum {
			UNIFORM_SET_INSTANCE = 0,
			UNIFORM_SET_SURFACE = 1,
			UNIFORM_SET_SKELETON = 2,
		};
		enum {
			SHADER_MODE_2D,
			SHADER_MODE_3D,
			SHADER_MODE_MAX
		};

		SkeletonShaderRD shader;
		RID version;
		RID version_shader[SHADER_MODE_MAX];
		RID pipeline[SHADER_MODE_MAX];

		RID default_skeleton_uniform_set;
	} skeleton_shader;

	struct Skeleton {
		bool use_2d = false;
		int size = 0;
		LocalVector<float> data;
		RID buffer;

		bool dirty = false;
		Skeleton *dirty_list = nullptr;
		Transform2D base_transform_2d;

		RID uniform_set_3d;
		RID uniform_set_mi;

		uint64_t version = 1;

		Dependency dependency;
	};

	mutable RID_Owner<Skeleton, true> skeleton_owner;

	_FORCE_INLINE_ void _skeleton_make_dirty(Skeleton *skeleton);

	Skeleton *skeleton_dirty_list = nullptr;

	enum AttributeLocation {
		ATTRIBUTE_LOCATION_PREV_VERTEX = 12,
		ATTRIBUTE_LOCATION_PREV_NORMAL = 13,
		ATTRIBUTE_LOCATION_PREV_TANGENT = 14
	};

public:
	static MeshStorage *get_singleton();

	MeshStorage();
	virtual ~MeshStorage();

	bool free(RID p_rid);

	RID get_default_rd_storage_buffer() const { return default_rd_storage_buffer; }

	/* MESH API */

	bool owns_mesh(RID p_rid) { return mesh_owner.owns(p_rid); }

	virtual RID mesh_allocate() override;
	virtual void mesh_initialize(RID p_mesh) override;
	virtual void mesh_free(RID p_rid) override;

	virtual void mesh_set_blend_shape_count(RID p_mesh, int p_blend_shape_count) override;

	/// Return stride
	virtual void mesh_add_surface(RID p_mesh, const RenderingServerTypes::SurfaceData &p_surface) override;
	virtual void mesh_add_trimmed_surface(RID p_mesh, RID p_source, int p_surface, const Vector<uint8_t> &p_hidden_vertices) override;

	virtual int mesh_get_blend_shape_count(RID p_mesh) const override;

	virtual void mesh_set_blend_shape_mode(RID p_mesh, RSE::BlendShapeMode p_mode) override;
	virtual RSE::BlendShapeMode mesh_get_blend_shape_mode(RID p_mesh) const override;

	virtual void mesh_surface_update_vertex_region(RID p_mesh, int p_surface, int p_offset, const Vector<uint8_t> &p_data) override;
	virtual void mesh_surface_set_index_draw_count(RID p_mesh, int p_surface, int p_count) override;
	virtual RID mesh_surface_get_writable_index_buffer_rd_rid(RID p_mesh, int p_surface) override;
	// Replaces the index buffer by a writable one with that many indices, all 0. They
	// are 32-bit ones however few vertices there are, so more vertices can be added later.
	// Changes nothing and returns false if there is no memory for it.
	bool mesh_surface_replace_index_buffer(RID p_mesh, int p_surface, uint32_t p_index_count);
	// For data the surface was made to be refilled with. Unlike the update_region
	// functions, writing to these keeps the measured UV size and the ray tracing
	// geometry, so the triangles those came from have to stay as they are.
	RID mesh_surface_get_vertex_buffer_rd_rid(RID p_mesh, int p_surface) const;
	RID mesh_surface_get_attribute_buffer_rd_rid(RID p_mesh, int p_surface) const;
	// Makes room for more or fewer vertices, which replaces both buffers. Keeps the
	// vertices there were; new ones are undefined. Not for deforming surfaces.
	bool mesh_surface_resize_vertices(RID p_mesh, int p_surface, uint32_t p_vertex_count);
	virtual void mesh_surface_update_attribute_region(RID p_mesh, int p_surface, int p_offset, const Vector<uint8_t> &p_data) override;
	virtual void mesh_surface_update_skin_region(RID p_mesh, int p_surface, int p_offset, const Vector<uint8_t> &p_data) override;
	virtual void mesh_surface_update_index_region(RID p_mesh, int p_surface, int p_offset, const Vector<uint8_t> &p_data) override;

	virtual void mesh_surface_set_material(RID p_mesh, int p_surface, RID p_material) override;
	virtual RID mesh_surface_get_material(RID p_mesh, int p_surface) const override;

	virtual RenderingServerTypes::SurfaceData mesh_get_surface(RID p_mesh, int p_surface) const override;

	virtual int mesh_get_surface_count(RID p_mesh) const override;

	virtual void mesh_set_custom_aabb(RID p_mesh, const AABB &p_aabb) override;
	virtual AABB mesh_get_custom_aabb(RID p_mesh) const override;

	virtual AABB mesh_get_aabb(RID p_mesh, RID p_skeleton = RID()) override;
	virtual void mesh_set_shadow_mesh(RID p_mesh, RID p_shadow_mesh) override;

	virtual void mesh_set_path(RID p_mesh, const String &p_path) override;
	virtual String mesh_get_path(RID p_mesh) const override;

	virtual void mesh_clear(RID p_mesh) override;
	virtual void mesh_surface_remove(RID p_mesh, int p_surface) override;

	virtual void mesh_debug_usage(List<RenderingServerTypes::MeshInfo> *r_info) override;

	virtual bool mesh_needs_instance(RID p_mesh, bool p_has_skeleton) override;

	_FORCE_INLINE_ const RID *mesh_get_surface_count_and_materials(RID p_mesh, uint32_t &r_surface_count) {
		Mesh *mesh = mesh_owner.get_or_null(p_mesh);
		ERR_FAIL_NULL_V(mesh, nullptr);
		r_surface_count = mesh->surface_count;
		if (r_surface_count == 0) {
			return nullptr;
		}
		if (mesh->material_cache.is_empty()) {
			mesh->material_cache.resize(mesh->surface_count);
			for (uint32_t i = 0; i < r_surface_count; i++) {
				mesh->material_cache.write[i] = mesh->surfaces[i]->material;
			}
		}

		return mesh->material_cache.ptr();
	}

	_FORCE_INLINE_ void *mesh_get_surface(RID p_mesh, uint32_t p_surface_index) {
		Mesh *mesh = mesh_owner.get_or_null(p_mesh);
		ERR_FAIL_NULL_V(mesh, nullptr);
		ERR_FAIL_UNSIGNED_INDEX_V(p_surface_index, mesh->surface_count, nullptr);

		return mesh->surfaces[p_surface_index];
	}

	_FORCE_INLINE_ RID mesh_get_shadow_mesh(RID p_mesh) {
		Mesh *mesh = mesh_owner.get_or_null(p_mesh);
		ERR_FAIL_NULL_V(mesh, RID());

		return mesh->shadow_mesh;
	}

	_FORCE_INLINE_ RSE::PrimitiveType mesh_surface_get_primitive(void *p_surface) {
		Mesh::Surface *surface = reinterpret_cast<Mesh::Surface *>(p_surface);
		return surface->primitive;
	}

	_FORCE_INLINE_ uint32_t mesh_surface_get_ray_tracing_geometry(void *p_surface) const {
		const Mesh::Surface *surface = reinterpret_cast<const Mesh::Surface *>(p_surface);
		return surface->ray_tracing_geometry;
	}

	// Set once at startup, before any mesh exists, when ray tracing is enabled and supported.
	void set_ray_tracing_geometry_listener(RayTracingGeometryListener *p_listener) { ray_tracing_listener = p_listener; }

	_FORCE_INLINE_ uint32_t mesh_surface_get_vertex_count(void *p_surface) {
		Mesh::Surface *surface = reinterpret_cast<Mesh::Surface *>(p_surface);
		return surface->vertex_count;
	}

	_FORCE_INLINE_ bool mesh_surface_has_lod(void *p_surface) const {
		Mesh::Surface *s = reinterpret_cast<Mesh::Surface *>(p_surface);
		return s->lod_count > 0;
	}

	_FORCE_INLINE_ uint32_t mesh_surface_get_vertices_drawn_count(void *p_surface) const {
		Mesh::Surface *s = reinterpret_cast<Mesh::Surface *>(p_surface);
		return s->index_count ? (s->index_draw_count ? s->index_draw_count : s->index_count) : s->vertex_count;
	}

	_FORCE_INLINE_ AABB mesh_surface_get_aabb(void *p_surface) {
		Mesh::Surface *s = reinterpret_cast<Mesh::Surface *>(p_surface);
		return s->aabb;
	}

	_FORCE_INLINE_ uint64_t mesh_surface_get_format(void *p_surface) {
		Mesh::Surface *s = reinterpret_cast<Mesh::Surface *>(p_surface);
		return s->format;
	}

	_FORCE_INLINE_ Vector4 mesh_surface_get_uv_scale(void *p_surface) {
		Mesh::Surface *s = reinterpret_cast<Mesh::Surface *>(p_surface);
		return s->uv_scale;
	}

	_FORCE_INLINE_ float mesh_surface_get_uv_size(void *p_surface) const {
		return reinterpret_cast<Mesh::Surface *>(p_surface)->uv_size;
	}

	_FORCE_INLINE_ float mesh_surface_get_uv2_size(void *p_surface) const {
		return reinterpret_cast<Mesh::Surface *>(p_surface)->uv2_size;
	}

	_FORCE_INLINE_ uint32_t mesh_surface_get_lod(void *p_surface, float p_model_scale, float p_distance_threshold, float p_mesh_lod_threshold, uint32_t &r_index_count) const {
		Mesh::Surface *s = reinterpret_cast<Mesh::Surface *>(p_surface);

		int32_t current_lod = -1;
		r_index_count = s->index_draw_count ? s->index_draw_count : s->index_count;
		for (uint32_t i = 0; i < s->lod_count; i++) {
			float screen_size = s->lods[i].edge_length * p_model_scale / p_distance_threshold;
			if (screen_size > p_mesh_lod_threshold) {
				break;
			}
			current_lod = i;
		}
		if (current_lod == -1) {
			return 0;
		} else {
			r_index_count = s->lods[current_lod].index_count;
			return current_lod + 1;
		}
	}

	// For a loop over many surfaces: a surface has to be in the cache before its versions can be asked for.
	_FORCE_INLINE_ static void mesh_surface_prefetch(const void *p_surface) {
		const uint8_t *surface = reinterpret_cast<const uint8_t *>(p_surface);
		prefetch_memory(surface);
		prefetch_memory(surface + 64);
		prefetch_memory(surface + 128);
	}

	_FORCE_INLINE_ static void mesh_surface_prefetch_versions(const void *p_surface) {
		const Mesh::Surface::Version *versions = reinterpret_cast<const Mesh::Surface *>(p_surface)->versions;
		prefetch_memory(versions);
		prefetch_memory(versions + 1);
	}

	_FORCE_INLINE_ RID mesh_surface_get_index_array(void *p_surface, uint32_t p_lod) const {
		Mesh::Surface *s = reinterpret_cast<Mesh::Surface *>(p_surface);

		if (p_lod == 0) {
			return s->index_array;
		} else {
			return s->lods[p_lod - 1].index_array;
		}
	}

	_FORCE_INLINE_ void mesh_surface_get_vertex_arrays_and_format(void *p_surface, uint64_t p_input_mask, bool p_input_motion_vectors, bool p_point_size_emulated, RID &r_vertex_array_rd, RD::VertexFormatID &r_vertex_format) {
		Mesh::Surface *s = reinterpret_cast<Mesh::Surface *>(p_surface);

		s->version_lock.lock();

		//there will never be more than, at much, 3 or 4 versions, so iterating is the fastest way

		for (uint32_t i = 0; i < s->version_count; i++) {
			if (s->versions[i].input_mask != p_input_mask || s->versions[i].input_motion_vectors != p_input_motion_vectors || s->versions[i].point_size_emulated != p_point_size_emulated) {
				// Find the version that matches the inputs required.
				continue;
			}

			//we have this version, hooray
			r_vertex_format = s->versions[i].vertex_format;
			r_vertex_array_rd = s->versions[i].vertex_array;
			s->version_lock.unlock();
			return;
		}

		uint32_t version = s->version_count;
		s->version_count++;
		s->versions = (Mesh::Surface::Version *)memrealloc(s->versions, sizeof(Mesh::Surface::Version) * s->version_count);

		_mesh_surface_generate_version_for_input_mask(s->versions[version], s, p_input_mask, p_input_motion_vectors, p_point_size_emulated);

		r_vertex_format = s->versions[version].vertex_format;
		r_vertex_array_rd = s->versions[version].vertex_array;

		s->version_lock.unlock();
	}

	_FORCE_INLINE_ void mesh_instance_surface_get_vertex_arrays_and_format(RID p_mesh_instance, uint64_t p_surface_index, uint64_t p_input_mask, bool p_input_motion_vectors, bool p_point_size_emulated, RID &r_vertex_array_rd, RD::VertexFormatID &r_vertex_format) {
		MeshInstance *mi = mesh_instance_owner.get_or_null(p_mesh_instance);
		ERR_FAIL_NULL(mi);
		Mesh *mesh = mi->mesh;
		ERR_FAIL_UNSIGNED_INDEX(p_surface_index, mesh->surface_count);

		MeshInstance::Surface *mis = &mi->surfaces[p_surface_index];
		Mesh::Surface *s = mesh->surfaces[p_surface_index];
		uint32_t current_buffer = mis->current_buffer;

		// Using the previous buffer is only allowed if the surface was updated this frame and motion vectors are required.
		uint32_t previous_buffer = p_input_motion_vectors && (RSG::rasterizer->get_frame_number() == mis->last_change) ? mis->previous_buffer : current_buffer;

		s->version_lock.lock();

		//there will never be more than, at much, 3 or 4 versions, so iterating is the fastest way

		for (uint32_t i = 0; i < mis->version_count; i++) {
			if (mis->versions[i].input_mask != p_input_mask || mis->versions[i].input_motion_vectors != p_input_motion_vectors) {
				// Find the version that matches the inputs required.
				continue;
			}

			if (mis->versions[i].current_buffer != current_buffer || mis->versions[i].previous_buffer != previous_buffer) {
				// Find the version that corresponds to the correct buffers that should be used.
				continue;
			}

			//we have this version, hooray
			r_vertex_format = mis->versions[i].vertex_format;
			r_vertex_array_rd = mis->versions[i].vertex_array;
			s->version_lock.unlock();
			return;
		}

		uint32_t version = mis->version_count;
		mis->version_count++;
		mis->versions = (Mesh::Surface::Version *)memrealloc(mis->versions, sizeof(Mesh::Surface::Version) * mis->version_count);

		_mesh_surface_generate_version_for_input_mask(mis->versions[version], s, p_input_mask, p_input_motion_vectors, p_point_size_emulated, mis, current_buffer, previous_buffer);

		r_vertex_format = mis->versions[version].vertex_format;
		r_vertex_array_rd = mis->versions[version].vertex_array;

		s->version_lock.unlock();
	}

	_FORCE_INLINE_ RID mesh_get_default_rd_buffer(DefaultRDBuffer p_buffer) {
		ERR_FAIL_INDEX_V(p_buffer, DEFAULT_RD_BUFFER_MAX, RID());
		return mesh_default_rd_buffers[p_buffer];
	}

	_FORCE_INLINE_ uint32_t mesh_surface_get_render_pass_index(RID p_mesh, uint32_t p_surface_index, uint64_t p_render_pass, uint32_t *r_index) {
		Mesh *mesh = mesh_owner.get_or_null(p_mesh);
		Mesh::Surface *s = mesh->surfaces[p_surface_index];

		if (s->render_pass != p_render_pass) {
			(*r_index)++;
			s->render_pass = p_render_pass;
			s->render_index = *r_index;
		}

		return s->render_index;
	}

	_FORCE_INLINE_ uint32_t mesh_surface_get_multimesh_render_pass_index(RID p_mesh, uint32_t p_surface_index, uint64_t p_render_pass, uint32_t *r_index) {
		Mesh *mesh = mesh_owner.get_or_null(p_mesh);
		Mesh::Surface *s = mesh->surfaces[p_surface_index];

		if (s->multimesh_render_pass != p_render_pass) {
			(*r_index)++;
			s->multimesh_render_pass = p_render_pass;
			s->multimesh_render_index = *r_index;
		}

		return s->multimesh_render_index;
	}

	_FORCE_INLINE_ uint32_t mesh_surface_get_particles_render_pass_index(RID p_mesh, uint32_t p_surface_index, uint64_t p_render_pass, uint32_t *r_index) {
		Mesh *mesh = mesh_owner.get_or_null(p_mesh);
		Mesh::Surface *s = mesh->surfaces[p_surface_index];

		if (s->particles_render_pass != p_render_pass) {
			(*r_index)++;
			s->particles_render_pass = p_render_pass;
			s->particles_render_index = *r_index;
		}

		return s->particles_render_index;
	}

	_FORCE_INLINE_ RD::VertexFormatID mesh_surface_get_vertex_format(void *p_surface, uint64_t p_input_mask, bool p_instanced_surface, bool p_input_motion_vectors, bool p_point_size_emulated) {
		Mesh::Surface *s = reinterpret_cast<Mesh::Surface *>(p_surface);
		uint32_t position_stride = 0;
		return RD::get_singleton()->vertex_format_get_pipeline_format(_mesh_surface_generate_vertex_format(s->format, p_input_mask, p_instanced_surface, p_input_motion_vectors, p_point_size_emulated, position_stride));
	}

	Dependency *mesh_get_dependency(RID p_mesh) const;

	/* MESH INSTANCE API */

	bool owns_mesh_instance(RID p_rid) const { return mesh_instance_owner.owns(p_rid); }

	virtual RID mesh_instance_create(RID p_base) override;
	virtual void mesh_instance_free(RID p_rid) override;
	virtual void mesh_instance_set_skeleton(RID p_mesh_instance, RID p_skeleton) override;
	virtual void mesh_instance_set_blend_shape_weight(RID p_mesh_instance, int p_shape, float p_weight) override;
	virtual void mesh_instance_check_for_update(RID p_mesh_instance) override;
	virtual void mesh_instance_set_canvas_item_transform(RID p_mesh_instance, const Transform2D &p_transform) override;
	virtual void update_mesh_instances() override;

	// For ray tracing, which keeps its own copy of the deformed vertices and compares deform versions to know when that is
	// outdated.

	// Whether the vertices no longer follow the skeleton and blend weights, because nothing drew the instance since.
	bool mesh_instance_needs_update(RID p_mesh_instance) const;
	uint64_t mesh_instance_get_deform_version(RID p_mesh_instance) const;
	// The deformed vertices, laid out like the mesh's own uncompressed vertex buffer. Null if the surface does not deform.
	RID mesh_instance_surface_get_deformed_buffer(RID p_mesh_instance, uint32_t p_surface) const;
	uint32_t mesh_instance_surface_get_ray_tracing_geometry(RID p_mesh_instance, uint32_t p_surface) const;
	void mesh_instance_surface_set_ray_tracing_geometry(RID p_mesh_instance, uint32_t p_surface, uint32_t p_geometry);

	/* MULTIMESH API */

	bool owns_multimesh(RID p_rid) { return multimesh_owner.owns(p_rid); }

	virtual RID _multimesh_allocate() override;
	virtual void _multimesh_initialize(RID p_multimesh) override;
	virtual void _multimesh_free(RID p_rid) override;

	virtual void _multimesh_allocate_data(RID p_multimesh, int p_instances, RSE::MultimeshTransformFormat p_transform_format, bool p_use_colors = false, bool p_use_custom_data = false, bool p_use_indirect = false) override;
	virtual int _multimesh_get_instance_count(RID p_multimesh) const override;

	virtual void _multimesh_set_mesh(RID p_multimesh, RID p_mesh) override;
	virtual void _multimesh_instance_set_transform(RID p_multimesh, int p_index, const Transform3D &p_transform) override;
	virtual void _multimesh_instance_set_transform_2d(RID p_multimesh, int p_index, const Transform2D &p_transform) override;
	virtual void _multimesh_instance_set_color(RID p_multimesh, int p_index, const Color &p_color) override;
	virtual void _multimesh_instance_set_custom_data(RID p_multimesh, int p_index, const Color &p_color) override;

	virtual RID _multimesh_get_mesh(RID p_multimesh) const override;

	virtual Transform3D _multimesh_instance_get_transform(RID p_multimesh, int p_index) const override;
	virtual Transform2D _multimesh_instance_get_transform_2d(RID p_multimesh, int p_index) const override;
	virtual Color _multimesh_instance_get_color(RID p_multimesh, int p_index) const override;
	virtual Color _multimesh_instance_get_custom_data(RID p_multimesh, int p_index) const override;

	virtual void _multimesh_set_buffer(RID p_multimesh, const Vector<float> &p_buffer) override;
	_FORCE_INLINE_ uint32_t multimesh_get_indirect_draw_count(RID p_multimesh) const {
		MultiMesh *multimesh = multimesh_owner.get_or_null(p_multimesh);
		return multimesh ? multimesh->indirect_draw_count : 1;
	}
	virtual RID _multimesh_get_command_buffer_rd_rid(RID p_multimesh) const override;
	virtual void _multimesh_set_indirect_draw_count(RID p_multimesh, int p_count) override;

	// Gives the multimesh three sets of indirect_draw_count commands per surface,
	// filled by the caller: everything, and what p_render_target's camera sees in
	// the depth prepass (early) and after it (late). Every other view and the
	// shadows keep drawing everything. With p_late, the early set may leave out
	// visible geometry that cull_late() then adds. Render thread only.
	void multimesh_set_indirect_view(RID p_multimesh, RID p_render_target, bool p_late);
	// Each item gets a pose of its own: p_buffer holds bones, and the bones and weights of the vertices.
	// The custom data of an item says where its bones start, in vec4, how many vec4 each vertex has, and where those start.
	// Only the Forward+ vertex shader does this. The owner keeps the buffer as long as the multimesh.
	void multimesh_set_skin_buffer(RID p_multimesh, RID p_buffer);
	void set_indirect_view_culler(IndirectViewCuller *p_culler) { indirect_view_culler = p_culler; }
	IndirectViewCuller *get_indirect_view_culler() const { return indirect_view_culler; }

	struct IndirectRange {
		uint32_t first = 0;
		uint32_t count = 0;
	};
	_FORCE_INLINE_ bool multimesh_has_indirect_views(RID p_multimesh) const {
		const MultiMesh *multimesh = multimesh_owner.get_or_null(p_multimesh);
		return multimesh != nullptr && multimesh->indirect_view_sets;
	}

	// Commands of p_surface to draw for p_view; no commands means skip it. Without
	// p_can_cull, the culling is ignored and all of it is drawn (once).
	_FORCE_INLINE_ IndirectRange multimesh_get_indirect_range(RID p_multimesh, uint32_t p_surface, const IndirectView &p_view, bool p_can_cull) const {
		const MultiMesh *multimesh = multimesh_owner.get_or_null(p_multimesh);
		IndirectRange range;
		if (multimesh == nullptr) {
			return range;
		}
		const uint32_t count = multimesh->indirect_draw_count;
		const uint32_t base = p_surface * count * (multimesh->indirect_view_sets ? 3 : 1);
		if (!p_can_cull || !multimesh->indirect_view_sets || p_view.render_target.is_null() || multimesh->indirect_view_target != p_view.render_target) {
			return p_view.pass == INDIRECT_PASS_LATE ? range : IndirectRange{ base, count };
		}
		switch (p_view.pass) {
			case INDIRECT_PASS_EARLY:
				return IndirectRange{ base + count, count };
			case INDIRECT_PASS_LATE:
				return IndirectRange{ base + count * 2, count };
			case INDIRECT_PASS_VISIBLE:
				break;
		}
		if (multimesh->indirect_view_late && !p_view.late_done) {
			return IndirectRange{ base, count };
		}
		return IndirectRange{ base + count, count * 2 };
	}
	void _multimesh_create_command_buffer(MultiMesh *multimesh);

	virtual void _multimesh_set_gpu_culling(RID p_multimesh, bool p_enable) override;
	virtual RID _multimesh_get_culled_buffer_rd_rid(RID p_multimesh) const override;
	virtual RID _multimesh_get_culled_command_buffer_rd_rid(RID p_multimesh) const override;

	_FORCE_INLINE_ bool has_gpu_culled_multimeshes() const { return gpu_culled_multimeshes > 0; }

	// For a multimesh with multimesh_set_gpu_culling(): finds the instances that reach into the frustum, which draws of
	// the same view can then ask for with multimesh_get_culled_draw(). p_view is a new number for each view drawn, and
	// p_owner the thing that has the multimesh. A multimesh that more than one thing has is culled for the first of them.
	// Render thread only, outside of any draw or compute list.
	void multimesh_cull_instances(RID p_multimesh, uint64_t p_view, const void *p_owner, const Transform3D &p_transform, const Plane *p_planes);

	struct CulledDraw {
		RID uniform_set;
		RID command_buffer;
		uint32_t command_offset = 0; // In bytes.
		uint32_t previous_offset = 0; // Of the previous transforms, in instances. The current ones start at 0.
	};
	// False if everything has to be drawn. p_surface is what will be drawn, which can be the surface of the shadow mesh.
	static uint32_t _mesh_surface_get_lod_draw_count(const Mesh::Surface *p_surface, uint32_t p_lod);
	bool multimesh_get_culled_draw(RID p_multimesh, uint64_t p_view, const void *p_owner, uint32_t p_surface_index, const void *p_surface, uint32_t p_lod, RID p_shader, uint32_t p_set, CulledDraw &r_draw) const;

	virtual RID _multimesh_get_buffer_rd_rid(RID p_multimesh) const override;
	virtual Vector<float> _multimesh_get_buffer(RID p_multimesh) const override;

	virtual void _multimesh_set_visible_instances(RID p_multimesh, int p_visible) override;
	virtual int _multimesh_get_visible_instances(RID p_multimesh) const override;

	virtual void _multimesh_set_custom_aabb(RID p_multimesh, const AABB &p_aabb) override;
	virtual AABB _multimesh_get_custom_aabb(RID p_multimesh) const override;

	virtual AABB _multimesh_get_aabb(RID p_multimesh) override;

	virtual MultiMeshInterpolator *_multimesh_get_interpolator(RID p_multimesh) const override;

	void _update_dirty_multimeshes();
	void _multimesh_get_motion_vectors_offsets(RID p_multimesh, uint32_t &r_current_offset, uint32_t &r_prev_offset);
	bool _multimesh_uses_motion_vectors_offsets(RID p_multimesh);
	bool _multimesh_has_moved(RID p_multimesh) const;
	bool _multimesh_uses_motion_vectors(RID p_multimesh);

	_FORCE_INLINE_ bool multimesh_uses_indirect(RID p_multimesh) const {
		MultiMesh *multimesh = multimesh_owner.get_or_null(p_multimesh);
		ERR_FAIL_NULL_V(multimesh, false);
		return multimesh->indirect;
	}

	_FORCE_INLINE_ RSE::MultimeshTransformFormat multimesh_get_transform_format(RID p_multimesh) const {
		MultiMesh *multimesh = multimesh_owner.get_or_null(p_multimesh);
		ERR_FAIL_NULL_V(multimesh, RSE::MULTIMESH_TRANSFORM_3D);
		return multimesh->xform_format;
	}

	_FORCE_INLINE_ bool multimesh_uses_colors(RID p_multimesh) const {
		MultiMesh *multimesh = multimesh_owner.get_or_null(p_multimesh);
		ERR_FAIL_NULL_V(multimesh, false);
		return multimesh->uses_colors;
	}

	_FORCE_INLINE_ bool multimesh_uses_custom_data(RID p_multimesh) const {
		MultiMesh *multimesh = multimesh_owner.get_or_null(p_multimesh);
		ERR_FAIL_NULL_V(multimesh, false);
		return multimesh->uses_custom_data;
	}

	_FORCE_INLINE_ uint32_t multimesh_get_instances_to_draw(RID p_multimesh) const {
		MultiMesh *multimesh = multimesh_owner.get_or_null(p_multimesh);
		ERR_FAIL_NULL_V(multimesh, 0);
		if (multimesh->visible_instances >= 0) {
			return multimesh->visible_instances;
		}
		return multimesh->instances;
	}

	_FORCE_INLINE_ bool multimesh_is_skinned(RID p_multimesh) const {
		MultiMesh *multimesh = multimesh_owner.get_or_null(p_multimesh);
		ERR_FAIL_NULL_V(multimesh, false);
		return multimesh->skin_buffer.is_valid();
	}

	// The scene shader has it next to every buffer of transforms.
	_FORCE_INLINE_ RD::Uniform get_multimesh_skin_uniform(RID p_buffer = RID()) const {
		return RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, p_buffer.is_valid() ? p_buffer : default_rd_storage_buffer);
	}

	_FORCE_INLINE_ RID multimesh_get_3d_uniform_set(RID p_multimesh, RID p_shader, uint32_t p_set) const {
		MultiMesh *multimesh = multimesh_owner.get_or_null(p_multimesh);
		if (multimesh == nullptr) {
			return RID();
		}
		if (!multimesh->uniform_set_3d.is_valid()) {
			if (!multimesh->buffer.is_valid()) {
				return RID();
			}
			Vector<RD::Uniform> uniforms;
			RD::Uniform u;
			u.uniform_type = RD::UNIFORM_TYPE_STORAGE_BUFFER;
			u.binding = 0;
			u.append_id(multimesh->buffer);
			uniforms.push_back(u);
			uniforms.push_back(get_multimesh_skin_uniform(multimesh->skin_buffer));
			multimesh->uniform_set_3d = RD::get_singleton()->uniform_set_create(uniforms, p_shader, p_set);
		}

		return multimesh->uniform_set_3d;
	}

	_FORCE_INLINE_ RID multimesh_get_2d_uniform_set(RID p_multimesh, RID p_shader, uint32_t p_set) const {
		MultiMesh *multimesh = multimesh_owner.get_or_null(p_multimesh);
		if (multimesh == nullptr) {
			return RID();
		}
		if (!multimesh->uniform_set_2d.is_valid()) {
			if (!multimesh->buffer.is_valid()) {
				return RID();
			}
			Vector<RD::Uniform> uniforms;
			RD::Uniform u;
			u.uniform_type = RD::UNIFORM_TYPE_STORAGE_BUFFER;
			u.binding = 0;
			u.append_id(multimesh->buffer);
			uniforms.push_back(u);
			multimesh->uniform_set_2d = RD::get_singleton()->uniform_set_create(uniforms, p_shader, p_set);
		}

		return multimesh->uniform_set_2d;
	}

	// Items as last set from the CPU (12 floats of transform first, r_stride floats apart), for ray tracing.
	// nullptr if they only exist on the GPU, are 2D, or are counted by the GPU (indirect).
	const float *multimesh_get_ray_tracing_items(RID p_multimesh, uint32_t &r_stride) const;

	Dependency *multimesh_get_dependency(RID p_multimesh) const;

	/* SKELETON API */

	bool owns_skeleton(RID p_rid) const { return skeleton_owner.owns(p_rid); }

	virtual RID skeleton_allocate() override;
	virtual void skeleton_initialize(RID p_skeleton) override;
	virtual void skeleton_free(RID p_rid) override;

	virtual void skeleton_allocate_data(RID p_skeleton, int p_bones, bool p_2d_skeleton = false) override;
	virtual void skeleton_set_base_transform_2d(RID p_skeleton, const Transform2D &p_base_transform) override;
	virtual int skeleton_get_bone_count(RID p_skeleton) const override;
	virtual void skeleton_bone_set_transform(RID p_skeleton, int p_bone, const Transform3D &p_transform) override;
	virtual Transform3D skeleton_bone_get_transform(RID p_skeleton, int p_bone) const override;
	virtual void skeleton_bone_set_transform_2d(RID p_skeleton, int p_bone, const Transform2D &p_transform) override;
	virtual Transform2D skeleton_bone_get_transform_2d(RID p_skeleton, int p_bone) const override;

	virtual void skeleton_update_dependency(RID p_skeleton, DependencyTracker *p_instance) override;

	void _update_dirty_skeletons();

	_FORCE_INLINE_ bool skeleton_is_valid(RID p_skeleton) {
		return skeleton_owner.get_or_null(p_skeleton) != nullptr;
	}

	_FORCE_INLINE_ RID skeleton_get_3d_uniform_set(RID p_skeleton, RID p_shader, uint32_t p_set) const {
		Skeleton *skeleton = skeleton_owner.get_or_null(p_skeleton);
		ERR_FAIL_NULL_V(skeleton, RID());
		if (skeleton->size == 0) {
			return RID();
		}
		if (skeleton->use_2d) {
			return RID();
		}
		if (!skeleton->uniform_set_3d.is_valid()) {
			Vector<RD::Uniform> uniforms;
			RD::Uniform u;
			u.uniform_type = RD::UNIFORM_TYPE_STORAGE_BUFFER;
			u.binding = 0;
			u.append_id(skeleton->buffer);
			uniforms.push_back(u);
			uniforms.push_back(get_multimesh_skin_uniform());
			skeleton->uniform_set_3d = RD::get_singleton()->uniform_set_create(uniforms, p_shader, p_set);
		}

		return skeleton->uniform_set_3d;
	}
};

} // namespace RendererRD
