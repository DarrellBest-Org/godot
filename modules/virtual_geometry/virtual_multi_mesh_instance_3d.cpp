/**************************************************************************/
/*  virtual_multi_mesh_instance_3d.cpp                                    */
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

#include "virtual_multi_mesh_instance_3d.h"

#include "virtual_geometry_culler.h"

#include "core/config/engine.h"
#include "core/object/callable_mp.h"
#include "core/object/class_db.h"
#include "core/os/os.h"
#include "scene/3d/camera_3d.h"
#include "scene/3d/skeleton_3d.h"
#include "scene/main/viewport.h"
#include "scene/resources/3d/skin.h"
#include "scene/resources/material.h"
#include "scene/resources/mesh.h"
#include "servers/rendering/rendering_server.h"

#ifdef TOOLS_ENABLED
#include "editor/editor_interface.h"
#endif

#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
#include "servers/rendering/rendering_device.h"
#endif

// The storage buffer range every Vulkan device has. The index pool stays under it.
static constexpr uint64_t VG_MAX_STORAGE = 1 << 27;
static constexpr int VG_MAX_BUDGET = 11000000;
// Tests of 64 clusters each that one node may need, if nothing can be skipped.
static constexpr int64_t VG_MAX_CHUNKS = 1 << 21;

void VirtualMultiMeshInstance3D::_free() {
	RS *rs = RS::get_singleton();
	if (gpu_cut != nullptr) {
		rs->call_on_render_thread(callable_mp_static(&VirtualGeometryCuller::cut_free).bind(uint64_t(gpu_cut)));
		gpu_cut = nullptr;
	}
	if (multimesh.is_valid()) {
		set_base(RID());
		rs->free_rid(multimesh);
		multimesh = RID();
	}
	if (mesh.is_valid()) {
		rs->free_rid(mesh);
		mesh = RID();
	}
	gpu = false;
	posed = false;
	geometry_memory = 0;
	page_count = 0;
	page_size = 0;
}

// How many pages there may be room for at most; 0 to load the whole mesh instead.
uint32_t VirtualMultiMeshInstance3D::_pick_max_slot_count(const Ref<VirtualGeometryPages> &p_pages) const {
	if (p_pages.is_null()) {
		return 0;
	}
	if (!gpu) {
		return p_pages->root_page_count;
	}
	uint64_t slots = p_pages->page_count;
	if (streaming_memory_mb > 0) {
		slots = MIN(slots, uint64_t(streaming_memory_mb) * 1024 * 1024 / p_pages->get_page_size());
	}
	slots = MIN(slots, VG_MAX_STORAGE / (p_pages->page_indices * sizeof(uint16_t)));
	slots = MIN(slots, uint64_t(INT32_MAX) / (uint64_t(p_pages->page_vertices) * p_pages->get_vertex_size()));
	if (posed) {
		slots = MIN(slots, (VG_MAX_STORAGE / (4 * sizeof(float)) - poses_size) / (p_pages->page_vertices * vertex_skin_stride));
	}
	// The pages of the root cut have to fit, and a few more to be of any use.
	return MAX(slots, uint64_t(MIN(p_pages->root_page_count + 4, p_pages->page_count)));
}

// A surface with room for p_slot_count pages, the first ones filled with the roots.
void VirtualMultiMeshInstance3D::_create_paged_surface(const VirtualGeometryPages &p_pages, uint32_t p_slot_count, const PackedInt32Array &p_indices) {
	RenderingServerTypes::SurfaceData surface;
	surface.primitive = RSE::PRIMITIVE_TRIANGLES;
	surface.format = p_pages.format | RSE::ARRAY_FORMAT_INDEX;
	surface.vertex_count = p_slot_count * p_pages.page_vertices;
	surface.aabb = virtual_mesh->get_aabb();
	surface.vertex_data.resize_initialized(uint64_t(surface.vertex_count) * (p_pages.position_stride + p_pages.normal_stride));
	surface.attribute_data.resize_initialized(uint64_t(surface.vertex_count) * p_pages.attribute_stride);
	uint8_t *vertices = surface.vertex_data.ptrw();
	uint8_t *normals = vertices + uint64_t(surface.vertex_count) * p_pages.position_stride;
	uint8_t *attributes = surface.attribute_data.ptrw();
	const uint32_t position_size = p_pages.page_vertices * p_pages.position_stride;
	const uint32_t normal_size = p_pages.page_vertices * p_pages.normal_stride;
	const uint32_t attribute_size = p_pages.page_vertices * p_pages.attribute_stride;
	for (uint32_t i = 0; i < p_pages.root_page_count; i++) {
		const uint8_t *page = p_pages.get_page(i);
		memcpy(vertices + i * position_size, page, position_size);
		if (normal_size > 0) {
			memcpy(normals + i * normal_size, page + position_size, normal_size);
		}
		if (attribute_size > 0) {
			memcpy(attributes + i * attribute_size, page + position_size + normal_size, attribute_size);
		}
	}
	surface.index_count = p_indices.size();
	if (surface.vertex_count > (1 << 16)) {
		surface.index_data = p_indices.to_byte_array();
	} else {
		surface.index_data.resize(p_indices.size() * sizeof(uint16_t));
		uint16_t *w = reinterpret_cast<uint16_t *>(surface.index_data.ptrw());
		for (int i = 0; i < p_indices.size(); i++) {
			w[i] = uint16_t(p_indices[i]);
		}
	}
	RS::get_singleton()->mesh_add_surface(mesh, surface);
	geometry_memory = gpu ? 0 : surface.vertex_data.size() + surface.attribute_data.size(); // With slots it follows from them.
	page_size = p_pages.get_page_size();
}

void VirtualMultiMeshInstance3D::_rebuild() {
	// Freed after its pages were passed on.
	VirtualGeometryCuller::Cut *previous = gpu_cut;
	const RID previous_mesh = mesh;
	gpu_cut = nullptr;
	mesh = RID();
	_free();
	_build(previous);
	RS *rs = RS::get_singleton();
	if (previous != nullptr) {
		rs->call_on_render_thread(callable_mp_static(&VirtualGeometryCuller::cut_free).bind(uint64_t(previous)));
	}
	if (previous_mesh.is_valid()) {
		rs->free_rid(previous_mesh);
	}
}

void VirtualMultiMeshInstance3D::_build(const VirtualGeometryCuller::Cut *p_previous) {
	if (virtual_mesh.is_null() || virtual_mesh->is_empty() || instance_transforms.is_empty()) {
		update_gizmos();
		return;
	}
	RS *rs = RS::get_singleton();
	const int instance_count = instance_transforms.size();
	const int64_t chunk_count = Math::division_round_up(uint32_t(virtual_mesh->get_cluster_count()), VirtualGeometryCuller::CHUNK_SIZE);
	VirtualMesh::CameraState far_camera;
	far_camera.pixels_per_unit = 0.0f; // Every finite error is acceptable: the root cut.
	LocalVector<uint32_t> root_clusters;
	virtual_mesh->select_clusters(far_camera, root_clusters);
	gpu = false;
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	const RenderingDevice *rd = rs->get_rendering_device();
	if (rd != nullptr) {
		if (!rd->has_feature(RD::SUPPORTS_MULTI_DRAW_INDIRECT_FIRST_INSTANCE)) {
			WARN_PRINT_ONCE("This GPU or driver can't draw instances from indirect commands: VirtualMultiMeshInstance3D draws its coarsest cut.");
		} else if (instance_count > int(VirtualGeometryCuller::MAX_INSTANCES) || chunk_count * instance_count > VG_MAX_CHUNKS || int64_t(virtual_mesh->get_root_triangle_count()) * instance_count > VG_MAX_BUDGET || int64_t(root_clusters.size()) * instance_count > int64_t(VirtualGeometryCuller::DISPATCH_LIMIT) * 64) {
			WARN_PRINT(vformat("%d instances of a mesh with %d clusters are too many for one VirtualMultiMeshInstance3D: they are drawn at the coarsest cut. Split them over several nodes.", instance_count, virtual_mesh->get_cluster_count()));
		} else {
			gpu = true;
		}
	}
#endif

	const int vertex_count = virtual_mesh->get_vertex_count();
	Ref<VirtualGeometryPages> pages;
	if (!virtual_mesh->is_in_memory()) {
		pages = virtual_mesh->get_pages(); // Only what is needed gets read.
	} else if (gpu && streaming_memory_mb > 0) {
		// Pages repeat vertices, so a mesh that fits is better off without them.
		const uint64_t whole = uint64_t(vertex_count) * VirtualGeometryPages::measure_vertex_size(virtual_mesh->get_arrays(), vertex_count) + uint64_t(virtual_mesh->get_cluster_indices().size()) * sizeof(int32_t);
		if (whole > uint64_t(streaming_memory_mb) * 1024 * 1024) {
			pages = virtual_mesh->get_pages();
			if (pages.is_null()) {
				WARN_PRINT("The clusters of this VirtualMesh can't be streamed: all of it is loaded.");
			}
		}
	}
	// Starts out with the pages that always stay, and grows.
	const uint32_t slot_count = pages.is_valid() ? pages->root_page_count : 0;
	PackedInt32Array root;
	if (pages.is_valid()) {
		const VirtualGeometryPages &p = *pages.ptr();
		page_count = p.page_count;
		for (uint32_t c : root_clusters) {
			const uint32_t page = p.cluster_pages[c].page; // Also its slot.
			const int32_t *range = p.cluster_ranges.ptr() + c * VirtualMesh::RANGE_STRIDE;
			for (int32_t i = 0; i < range[1]; i++) {
				root.push_back(page * p.page_vertices + p.get_root_indices(page)[range[0] + i]);
			}
		}
	} else {
		root = virtual_mesh->get_cut_indices(Vector3(), 0.0f, 1.0f);
	}
	Array arrays;
	PackedInt32Array bones;
	PackedFloat32Array weights;
	if (pages.is_null()) {
		arrays = virtual_mesh->get_arrays().duplicate();
		if (arrays.size() == Mesh::ARRAY_MAX && arrays[Mesh::ARRAY_BONES].get_type() != Variant::NIL) {
			bones = arrays[Mesh::ARRAY_BONES];
			weights = arrays[Mesh::ARRAY_WEIGHTS];
			arrays[Mesh::ARRAY_BONES] = Variant();
			arrays[Mesh::ARRAY_WEIGHTS] = Variant();
		}
	}
	PackedByteArray vertex_skin;
	vertex_skin_stride = pages.is_valid() ? pages->skin_stride / (4 * sizeof(float)) : bones.size() / vertex_count / 4;
	if (vertex_skin_stride > 0) {
		const uint32_t bone_count = virtual_mesh->get_bone_count();
		const uint32_t pair_count = virtual_mesh->get_bone_pairs().size() / VirtualMesh::PAIR_STRIDE;
		pose_stride = bone_count * 3 + Math::division_round_up(bone_count, 4u) + Math::division_round_up(pair_count, 2u);
		// With pages, only the fewest that _pick_max_slot_count() allows have to fit.
		const uint64_t least_vertices = pages.is_valid() ? uint64_t(MIN(pages->root_page_count + 4, pages->page_count)) * pages->page_vertices : vertex_count;
		const uint64_t all_poses_size = uint64_t(pose_stride) * instance_count * 2;
		posed = gpu && virtual_mesh->is_skinned() && OS::get_singleton()->get_current_rendering_method() == "forward_plus" && (all_poses_size + least_vertices * vertex_skin_stride) * 4 * sizeof(float) <= VG_MAX_STORAGE;
		if (!posed) {
			WARN_PRINT("VirtualMultiMeshInstance3D draws this skinned mesh in its bind pose: poses need the Forward+ renderer, clusters with bones, and at most 128 MiB for them and the weights.");
		} else {
			poses_size = all_poses_size;
			if (pages.is_null()) {
				vertex_skin = VirtualGeometryCuller::build_vertex_skin(bones, weights);
			}
			for (uint32_t i = 0; i < slot_count; i++) {
				const uint32_t size = pages->page_vertices * pages->skin_stride;
				vertex_skin.resize((i + 1) * size);
				memcpy(vertex_skin.ptrw() + i * size, pages->get_root_skin(i), size);
			}
		}
	}
	const uint32_t max_slot_count = _pick_max_slot_count(pages);
	int64_t max_triangles = 0;
	const int64_t root_triangles = int64_t(virtual_mesh->get_root_triangle_count()) * instance_count;
	if (gpu) {
		// The index pool holds every instance's cut, written by the compute pass as uint32.
		// It always has room for the root cut of every instance, the coarsest one there
		// is, and never for more than their source triangles, the finest. The surface
		// gets that room on the GPU; ray tracing keeps the root cut it is created with.
		const int64_t finest = MAX(int64_t(virtual_mesh->get_source_triangle_count()) * instance_count, 1024);
		max_triangles = MAX(MIN(int64_t(triangle_budget), finest), root_triangles);
	}

	mesh = rs->mesh_create();
	if (pages.is_valid()) {
		_create_paged_surface(*pages.ptr(), slot_count, root);
	} else {
		arrays[Mesh::ARRAY_INDEX] = root;
		RenderingServerTypes::SurfaceData surface;
		if (rs->mesh_create_surface_data_from_arrays(&surface, RSE::PRIMITIVE_TRIANGLES, arrays) == OK) {
			rs->mesh_add_surface(mesh, surface);
		}
		geometry_memory = surface.vertex_data.size() + surface.attribute_data.size() + (gpu ? virtual_mesh->get_cluster_indices().size() * sizeof(int32_t) : 0);
	}
	const Ref<Material> material = virtual_mesh->get_material();
	if (material.is_valid()) {
		rs->mesh_surface_set_material(mesh, 0, material->get_rid());
	}

	multimesh = rs->multimesh_create();
	rs->multimesh_allocate_data(multimesh, instance_count, RSE::MULTIMESH_TRANSFORM_3D, false, posed, gpu);
	rs->multimesh_set_mesh(multimesh, mesh);
	if (gpu) {
		rs->multimesh_set_indirect_draw_count(multimesh, instance_count);
	}
	_reset_poses();
	poses_changed = posed;
	transforms_changed = posed;
	pose_set = 0;
	pose_sets_empty = true;
	_upload_transforms();
	set_base(multimesh);

	if (gpu) {
		VirtualGeometryCuller::CutSettings settings;
		settings.mesh = mesh;
		settings.multimesh = multimesh;
		settings.cluster_count = virtual_mesh->get_cluster_count();
		settings.instance_count = instance_count;
		settings.min_triangles = root_triangles;
		settings.max_triangles = max_triangles;
		settings.min_visible = root_clusters.size() * instance_count;
		settings.max_visible = uint32_t(MIN(int64_t(settings.cluster_count) * instance_count, int64_t(UINT32_MAX)));
		settings.read_stats = stats_enabled;
		settings.pages = pages;
		settings.slot_count = slot_count;
		settings.min_slot_count = slot_count;
		settings.max_slot_count = max_slot_count;
		settings.mesh_size = geometry_memory; // The tables are added to it below.
		if (posed) {
			settings.bone_count = virtual_mesh->get_bone_count();
			settings.pose_stride = pose_stride;
		}
		gpu_cut = VirtualGeometryCuller::cut_create(settings);

		push = VirtualGeometryCuller::PushConstant();
		push.instance_count = instance_count;
		push.cluster_count = settings.cluster_count;
		push.chunk_count = chunk_count;
		push.max_chunks = chunk_count * instance_count;
		push.page_vertices = pages.is_valid() ? pages->page_vertices : 0;
		push.page_indices = pages.is_valid() ? pages->page_indices : 0;

		const VirtualGeometryCuller::Tables tables = VirtualGeometryCuller::build_tables(virtual_mesh->get_cluster_lod(), pages.is_valid() ? pages->cluster_ranges : virtual_mesh->get_cluster_ranges(), virtual_mesh->get_cluster_cull(), pages.ptr(), posed);
		geometry_memory += tables.get_size();
		rs->call_on_render_thread(callable_mp_static(&VirtualGeometryCuller::cut_init).bind(uint64_t(gpu_cut), uint64_t(p_previous), tables.groups, tables.clusters, tables.spheres, tables.chunks, pages.is_valid() ? PackedInt32Array() : virtual_mesh->get_cluster_indices()));
		if (posed) {
			const VirtualGeometryCuller::SkinTables skin = VirtualGeometryCuller::build_skin_tables(virtual_mesh->get_cluster_skin(), settings.cluster_count);
			geometry_memory += (pages.is_valid() ? 0 : vertex_skin.size()) + uint64_t(poses_size) * 4 * sizeof(float) + skin.clusters.size() * sizeof(int32_t);
			rs->call_on_render_thread(callable_mp_static(&VirtualGeometryCuller::cut_init_skin).bind(uint64_t(gpu_cut), vertex_skin, skin.clusters, skin.first_chunk));
		}
		if (pages.is_valid() && p_previous != nullptr) {
			rs->call_on_render_thread(callable_mp_static(&VirtualGeometryCuller::cut_take_over_pages).bind(uint64_t(gpu_cut), uint64_t(p_previous)));
		}
	}
	update_gizmos();
}

void VirtualMultiMeshInstance3D::_upload_transforms() {
	if (multimesh.is_null()) {
		return;
	}
	const int stride = posed ? 16 : 12;
	Vector<float> buffer;
	buffer.resize_initialized(instance_transforms.size() * stride);
	float *w = buffer.ptrw();
	for (int i = 0; i < instance_transforms.size(); i++) {
		const Transform3D &t = instance_transforms[i];
		float *o = w + i * stride;
		for (int r = 0; r < 3; r++) {
			o[r * 4 + 0] = t.basis.rows[r].x;
			o[r * 4 + 1] = t.basis.rows[r].y;
			o[r * 4 + 2] = t.basis.rows[r].z;
			o[r * 4 + 3] = t.origin[r];
		}
		if (posed) { // For the vertex shader.
			o[12] = (pose_set * instance_transforms.size() + i) * pose_stride;
			o[13] = vertex_skin_stride;
			o[14] = poses_size;
		}
	}
	if (posed) {
		RS::get_singleton()->multimesh_set_custom_aabb(multimesh, get_aabb());
	}
	RS::get_singleton()->multimesh_set_buffer(multimesh, buffer);
}

// Gives instances without a pose the bind pose.
void VirtualMultiMeshInstance3D::_reset_poses() {
	if (!virtual_mesh->is_skinned()) {
		poses.clear();
		pose_bounds.clear();
		bone_bounds.clear();
		return;
	}
	const uint32_t bone_count = virtual_mesh->get_bone_count();
	if (bone_bounds.is_empty()) { // Else the mesh is the same as before.
		const PackedFloat32Array bounds = virtual_mesh->is_in_memory() ? VirtualGeometryPages::measure_bone_bounds(virtual_mesh->get_arrays(), bone_count) : virtual_mesh->get_pages()->bone_bounds;
		const float *r = bounds.ptr();
		for (uint32_t i = 0; i < bone_count; i++, r += 6) {
			bone_bounds.push_back(AABB(Vector3(r[0], r[1], r[2]), Vector3(r[3], r[4], r[5])));
		}
		poses.clear();
		pose_bounds.clear();
	}
	const uint32_t before = poses.size();
	poses.resize(instance_transforms.size());
	pose_bounds.resize(instance_transforms.size());
	for (uint32_t i = before; i < poses.size(); i++) {
		VirtualMesh::Pose bind;
		bind.bones.resize(bone_count);
		for (Transform3D &bone : bind.bones) {
			bone = Transform3D();
		}
		_set_pose(i, bind);
	}
}

bool VirtualMultiMeshInstance3D::_set_pose(int p_instance, VirtualMesh::Pose &p_pose) {
	if (!virtual_mesh->measure_pose(p_pose)) {
		return false;
	}
	// The vertices are in between the places their bones move them to.
	AABB bounds;
	bool any = false;
	for (uint32_t i = 0; i < bone_bounds.size(); i++) {
		if (bone_bounds[i].size.x >= 0) {
			const AABB moved = p_pose.bones[i].xform(bone_bounds[i]);
			bounds = any ? bounds.merge(moved) : moved;
			any = true;
		}
	}
	// The weights are rounded to 16 bits, so they don't quite add up to one.
	pose_bounds[p_instance] = bounds.grow((bounds.get_center().length() + bounds.size.length()) * 2e-4);
	poses[p_instance] = p_pose;
	poses_changed = posed;
	return true;
}

void VirtualMultiMeshInstance3D::set_instance_pose(int p_instance, const PackedFloat32Array &p_bones) {
	ERR_FAIL_COND_MSG(poses.is_empty(), "Only instances of a VirtualMesh with bones can have a pose.");
	ERR_FAIL_INDEX(p_instance, int(poses.size()));
	ERR_FAIL_COND(p_bones.size() % 12 != 0);
	VirtualMesh::Pose pose;
	pose.bones.resize(p_bones.size() / 12);
	const float *r = p_bones.ptr();
	for (Transform3D &bone : pose.bones) {
		for (int row = 0; row < 3; row++, r += 4) {
			bone.basis.rows[row] = Vector3(r[0], r[1], r[2]);
			bone.origin[row] = r[3];
		}
	}
	ERR_FAIL_COND_MSG(!_set_pose(p_instance, pose), vformat("A pose needs finite transforms for %d bones.", virtual_mesh->get_bone_count()));
}

void VirtualMultiMeshInstance3D::set_instance_pose_from_skeleton(int p_instance, const Skeleton3D *p_skeleton, const Ref<Skin> &p_skin) {
	ERR_FAIL_NULL(p_skeleton);
	ERR_FAIL_COND_MSG(poses.is_empty(), "Only instances of a VirtualMesh with bones can have a pose.");
	ERR_FAIL_INDEX(p_instance, int(poses.size()));
	const int bone_count = p_skeleton->get_bone_count();
	ERR_FAIL_COND(bone_count == 0);
	const Ref<Skin> skin = p_skin.is_valid() ? p_skin : const_cast<Skeleton3D *>(p_skeleton)->create_skin_from_rest_transforms();
	// The same transforms that a MeshInstance3D gets.
	VirtualMesh::Pose pose;
	pose.bones.resize(skin->get_bind_count());
	for (uint32_t i = 0; i < pose.bones.size(); i++) {
		const StringName name = skin->get_bind_name(i);
		const int bone = name != StringName() ? p_skeleton->find_bone(name) : skin->get_bind_bone(i);
		pose.bones[i] = p_skeleton->get_bone_global_pose(bone >= 0 && bone < bone_count ? bone : 0) * skin->get_bind_pose(i);
	}
	ERR_FAIL_COND_MSG(!_set_pose(p_instance, pose), vformat("The skin needs %d bones with finite transforms.", virtual_mesh->get_bone_count()));
}

// Once per frame at most, so the renderer still has the frame before for motion vectors.
void VirtualMultiMeshInstance3D::_upload_poses() {
	if (poses_changed) {
		pose_set = 1 - pose_set;
		const uint32_t bone_count = virtual_mesh->get_bone_count();
		PackedFloat32Array data;
		data.resize_initialized(poses.size() * pose_stride * 4);
		float *w = data.ptrw();
		for (uint32_t i = 0; i < poses.size(); i++) {
			const VirtualMesh::Pose &pose = poses[i];
			float *o = w + i * pose_stride * 4;
			for (uint32_t b = 0; b < bone_count; b++) {
				for (int r = 0; r < 3; r++) {
					*o++ = pose.bones[b].basis.rows[r].x;
					*o++ = pose.bones[b].basis.rows[r].y;
					*o++ = pose.bones[b].basis.rows[r].z;
					*o++ = pose.bones[b].origin[r];
				}
			}
			memcpy(o, pose.stretch.ptr(), bone_count * sizeof(float));
			o += Math::division_round_up(bone_count, 4u) * 4;
			for (uint32_t p = 0; p < pose.spread.size(); p++) {
				*o++ = pose.spread[p];
				*o++ = pose.turn[p];
			}
		}
		if (pose_sets_empty) { // Motion vectors read the other one too.
			RS::get_singleton()->call_on_render_thread(callable_mp_static(&VirtualGeometryCuller::cut_set_poses).bind(uint64_t(gpu_cut), data, 1 - pose_set));
			pose_sets_empty = false;
		}
		RS::get_singleton()->call_on_render_thread(callable_mp_static(&VirtualGeometryCuller::cut_set_poses).bind(uint64_t(gpu_cut), data, pose_set));
	}
	if (poses_changed || transforms_changed) {
		_upload_transforms(); // Also says where the poses are.
	}
	poses_changed = false;
	transforms_changed = false;
}

void VirtualMultiMeshInstance3D::_virtual_mesh_changed() {
	bone_bounds.clear();
	poses.clear();
	pose_bounds.clear();
	_rebuild();
}

// Runs right before every rendered frame, after all scripts have moved the
// camera and the instances, so the cut is never a frame behind the picture.
void VirtualMultiMeshInstance3D::_frame_pre_draw() {
	if (gpu_cut == nullptr || !is_visible_in_tree()) {
		return;
	}
	const Viewport *viewport = get_viewport();
#ifdef TOOLS_ENABLED
	if (Engine::get_singleton()->is_editor_hint() && is_part_of_edited_scene()) {
		// The editor can show several views of the scene; detail follows the first.
		viewport = EditorInterface::get_singleton()->get_editor_viewport_3d(0);
	}
#endif
	if (posed) {
		_upload_poses();
	}
	_queue_cut(viewport);
}

void VirtualMultiMeshInstance3D::_queue_cut(const Viewport *p_viewport) {
	const uint32_t instance_count = instance_transforms.size();
	const Camera3D *camera = p_viewport->get_camera_3d();

	frame_data.resize(VirtualGeometryCuller::HEADER_SIZE + instance_count * (VirtualGeometryCuller::INSTANCE_STRIDE + (posed ? 4 : 0)) * sizeof(float));
	uint8_t *data = frame_data.ptrw();

	push.pixels_per_unit = 0.0f; // Without a camera, the root cut.
	push.orthogonal = 0;
	push.flags = 0;
	Vector3 eye;
	Vector<Plane> frustum;
	if (camera != nullptr) {
		Projection projection = camera->get_camera_projection();
		// The camera uses the aspect of the 2D size, the renderer that of the pixels.
		const Size2 pixels = p_viewport->get_render_size();
		const float stretch = p_viewport->get_visible_rect().size.aspect() / pixels.aspect();
		const int row = camera->get_keep_aspect_mode() == Camera3D::KEEP_WIDTH ? 1 : 0;
		for (int c = 0; c < 4; c++) {
			projection.columns[c][row] *= row == 0 ? stretch : 1.0f / stretch;
		}
		push.pixels_per_unit = 0.5f * pixels.y * projection.columns[1][1];
		push.orthogonal = projection.is_orthogonal() ? 1 : 0;
		eye = camera->get_camera_transform().origin;
		frustum = projection.get_projection_planes(camera->get_camera_transform());
		if (frustum_culling && frustum.size() == 6) {
			push.flags |= VirtualGeometryCuller::FLAG_FRUSTUM;
		}
		if (occlusion_culling) {
			push.flags |= VirtualGeometryCuller::FLAG_OCCLUSION;
		}
		if (push.flags != 0 && Engine::get_singleton()->is_editor_hint()) {
			push.flags |= VirtualGeometryCuller::FLAG_CAMERA_GUESSED; // Camera previews.
		}
	}
	memcpy(data, &push, sizeof(push));

	float *planes = reinterpret_cast<float *>(data + sizeof(push));
	for (int i = 0; i < 6; i++) {
		const Plane p = i < frustum.size() ? frustum[i] : Plane();
		planes[i * 4 + 0] = p.normal.x;
		planes[i * 4 + 1] = p.normal.y;
		planes[i * 4 + 2] = p.normal.z;
		planes[i * 4 + 3] = p.d - p.normal.dot(eye);
	}
	float *thresholds = planes + 6 * 4;
	for (uint32_t i = 0; i < VirtualGeometryCuller::THRESHOLDS - 1; i++) {
		thresholds[i] = lod_error_pixels * Math::pow(2.0f, i / VirtualGeometryCuller::THRESHOLDS_PER_OCTAVE);
	}
	thresholds[VirtualGeometryCuller::THRESHOLDS - 1] = 1e30f; // Always the root cut.

	// Relative to the camera while still in real_t, to stay exact in large worlds.
	Transform3D global = is_physics_interpolated_and_enabled() ? get_global_transform_interpolated() : get_global_transform();
	global.origin -= eye;
	float *inst = reinterpret_cast<float *>(data + VirtualGeometryCuller::HEADER_SIZE);
	for (uint32_t i = 0; i < instance_count; i++) {
		const Transform3D world = global * instance_transforms[i];
		float *o = inst + i * VirtualGeometryCuller::INSTANCE_STRIDE;
		for (int r = 0; r < 3; r++) {
			o[r * 4 + 0] = world.basis.rows[r].x;
			o[r * 4 + 1] = world.basis.rows[r].y;
			o[r * 4 + 2] = world.basis.rows[r].z;
			o[r * 4 + 3] = world.origin[r];
		}
		o[12] = VirtualGeometryCuller::get_largest_stretch(world.basis);
		o[13] = 0.0f;
		o[14] = 0.0f;
		o[15] = 0.0f;
		if (posed) {
			// The errors are measured in mesh space, where the poses are.
			float *seen_from = inst + instance_count * VirtualGeometryCuller::INSTANCE_STRIDE + i * 4;
			const real_t determinant = world.basis.determinant();
			const Transform3D to_mesh = determinant != 0 && Math::is_finite(determinant) ? world.affine_inverse() : Transform3D();
			if (determinant == 0 || !to_mesh.is_finite() || !Math::is_finite(determinant)) {
				memset(seen_from, 0, 4 * sizeof(float)); // Flat or a point: no error shows, so the root cut.
				continue;
			}
			seen_from[0] = to_mesh.origin.x;
			seen_from[1] = to_mesh.origin.y;
			seen_from[2] = to_mesh.origin.z;
			seen_from[3] = MAX(1.0f, o[12] * VirtualGeometryCuller::get_largest_stretch(to_mesh.basis));
		}
	}
	// Culled for this viewport only; the others and the shadows draw the whole cut.
	const RID culled_viewport = push.flags != 0 ? p_viewport->get_viewport_rid() : RID();
	RS::get_singleton()->call_on_render_thread(callable_mp_static(&VirtualGeometryCuller::cut_update).bind(uint64_t(gpu_cut), frame_data, eye, culled_viewport));
}

void VirtualMultiMeshInstance3D::_notification(int p_what) {
	switch (p_what) {
		case NOTIFICATION_ENTER_TREE: {
			RS::get_singleton()->connect(SNAME("frame_pre_draw"), callable_mp(this, &VirtualMultiMeshInstance3D::_frame_pre_draw));
		} break;
		case NOTIFICATION_EXIT_TREE: {
			RS::get_singleton()->disconnect(SNAME("frame_pre_draw"), callable_mp(this, &VirtualMultiMeshInstance3D::_frame_pre_draw));
		} break;
	}
}

void VirtualMultiMeshInstance3D::set_virtual_mesh(const Ref<VirtualMesh> &p_mesh) {
	if (virtual_mesh == p_mesh) {
		return;
	}
	if (virtual_mesh.is_valid()) {
		virtual_mesh->disconnect_changed(callable_mp(this, &VirtualMultiMeshInstance3D::_virtual_mesh_changed));
	}
	virtual_mesh = p_mesh;
	if (virtual_mesh.is_valid()) {
		virtual_mesh->connect_changed(callable_mp(this, &VirtualMultiMeshInstance3D::_virtual_mesh_changed));
	}
	_virtual_mesh_changed();
}

Ref<VirtualMesh> VirtualMultiMeshInstance3D::get_virtual_mesh() const {
	return virtual_mesh;
}

void VirtualMultiMeshInstance3D::set_instance_transforms(const TypedArray<Transform3D> &p_transforms) {
	const int old_count = instance_transforms.size();
	instance_transforms.resize(p_transforms.size());
	for (int i = 0; i < p_transforms.size(); i++) {
		instance_transforms.write[i] = p_transforms[i];
	}
	if (posed && old_count == instance_transforms.size()) {
		transforms_changed = true; // Together with the poses.
	} else if (old_count == instance_transforms.size() && multimesh.is_valid()) {
		_upload_transforms();
	} else {
		_rebuild();
	}
}

TypedArray<Transform3D> VirtualMultiMeshInstance3D::get_instance_transforms() const {
	TypedArray<Transform3D> out;
	out.resize(instance_transforms.size());
	for (int i = 0; i < instance_transforms.size(); i++) {
		out[i] = instance_transforms[i];
	}
	return out;
}

void VirtualMultiMeshInstance3D::set_lod_error_pixels(float p_pixels) {
	lod_error_pixels = MAX(p_pixels, 0.01f);
}

float VirtualMultiMeshInstance3D::get_lod_error_pixels() const {
	return lod_error_pixels;
}

void VirtualMultiMeshInstance3D::set_frustum_culling(bool p_enabled) {
	frustum_culling = p_enabled;
}

bool VirtualMultiMeshInstance3D::is_frustum_culling_enabled() const {
	return frustum_culling;
}

void VirtualMultiMeshInstance3D::set_occlusion_culling(bool p_enabled) {
	occlusion_culling = p_enabled;
}

bool VirtualMultiMeshInstance3D::is_occlusion_culling_enabled() const {
	return occlusion_culling;
}

void VirtualMultiMeshInstance3D::set_triangle_budget(int p_triangles) {
	p_triangles = CLAMP(p_triangles, 1024, VG_MAX_BUDGET);
	if (triangle_budget == p_triangles) {
		return;
	}
	triangle_budget = p_triangles;
	_rebuild();
}

int VirtualMultiMeshInstance3D::get_triangle_budget() const {
	return triangle_budget;
}

void VirtualMultiMeshInstance3D::set_stats_enabled(bool p_enabled) {
	if (stats_enabled == p_enabled) {
		return;
	}
	stats_enabled = p_enabled;
	_rebuild();
}

bool VirtualMultiMeshInstance3D::is_stats_enabled() const {
	return stats_enabled;
}

void VirtualMultiMeshInstance3D::set_streaming_memory_mb(int p_megabytes) {
	p_megabytes = MAX(p_megabytes, 0);
	if (streaming_memory_mb == p_megabytes) {
		return;
	}
	streaming_memory_mb = p_megabytes;
	_rebuild();
}

int VirtualMultiMeshInstance3D::get_streaming_memory_mb() const {
	return streaming_memory_mb;
}

int64_t VirtualMultiMeshInstance3D::get_geometry_memory() const {
	if (gpu_cut == nullptr) {
		return geometry_memory;
	}
	return geometry_memory + uint64_t(VirtualGeometryCuller::cut_get_stats(gpu_cut).slots.get()) * page_size;
}

Dictionary VirtualMultiMeshInstance3D::get_memory_usage() {
	const VirtualGeometryCuller::MemoryUsage &usage = VirtualGeometryCuller::get_memory_usage();
	Dictionary out;
	out["pages"] = usage.pages.get();
	out["cluster_tables"] = usage.tables.get();
	out["index_buffers"] = usage.pools.get();
	out["other"] = usage.other.get();
	return out;
}

int VirtualMultiMeshInstance3D::get_page_count() const {
	return page_count;
}

int VirtualMultiMeshInstance3D::get_loaded_page_count() const {
	return gpu_cut == nullptr ? 0 : int(VirtualGeometryCuller::cut_get_stats(gpu_cut).loaded_pages.get());
}

bool VirtualMultiMeshInstance3D::is_detail_loaded() const {
	return gpu_cut == nullptr || VirtualGeometryCuller::cut_get_stats(gpu_cut).settled.is_set();
}

bool VirtualMultiMeshInstance3D::is_gpu_driven() const {
	return gpu;
}

int VirtualMultiMeshInstance3D::get_drawn_triangle_count() const {
	if (gpu_cut == nullptr) {
		return gpu || virtual_mesh.is_null() ? 0 : virtual_mesh->get_root_triangle_count() * instance_transforms.size();
	}
	return VirtualGeometryCuller::cut_get_stats(gpu_cut).triangles.get();
}

int VirtualMultiMeshInstance3D::get_cut_triangle_count() const {
	return gpu_cut == nullptr ? get_drawn_triangle_count() : int(VirtualGeometryCuller::cut_get_stats(gpu_cut).cut_triangles.get());
}

int VirtualMultiMeshInstance3D::get_cut_cluster_count() const {
	return gpu_cut == nullptr ? 0 : int(VirtualGeometryCuller::cut_get_stats(gpu_cut).clusters.get());
}

float VirtualMultiMeshInstance3D::get_drawn_error_pixels() const {
	if (gpu_cut == nullptr) {
		return 0.0f;
	}
	const uint32_t bits = VirtualGeometryCuller::cut_get_stats(gpu_cut).error_bits.get();
	float error;
	memcpy(&error, &bits, sizeof(error));
	return error;
}

AABB VirtualMultiMeshInstance3D::get_aabb() const {
	if (virtual_mesh.is_null() || instance_transforms.is_empty()) {
		return AABB();
	}
	const AABB local = virtual_mesh->get_aabb();
	AABB out;
	for (int i = 0; i < instance_transforms.size(); i++) {
		const AABB bounds = instance_transforms[i].xform(posed ? pose_bounds[i] : local);
		out = i == 0 ? bounds : out.merge(bounds);
	}
	return out;
}

void VirtualMultiMeshInstance3D::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_virtual_mesh", "mesh"), &VirtualMultiMeshInstance3D::set_virtual_mesh);
	ClassDB::bind_method(D_METHOD("get_virtual_mesh"), &VirtualMultiMeshInstance3D::get_virtual_mesh);
	ClassDB::bind_method(D_METHOD("set_instance_transforms", "transforms"), &VirtualMultiMeshInstance3D::set_instance_transforms);
	ClassDB::bind_method(D_METHOD("get_instance_transforms"), &VirtualMultiMeshInstance3D::get_instance_transforms);
	ClassDB::bind_method(D_METHOD("set_instance_pose", "instance", "bones"), &VirtualMultiMeshInstance3D::set_instance_pose);
	ClassDB::bind_method(D_METHOD("set_instance_pose_from_skeleton", "instance", "skeleton", "skin"), &VirtualMultiMeshInstance3D::set_instance_pose_from_skeleton, DEFVAL(Ref<Skin>()));
	ClassDB::bind_method(D_METHOD("set_lod_error_pixels", "pixels"), &VirtualMultiMeshInstance3D::set_lod_error_pixels);
	ClassDB::bind_method(D_METHOD("get_lod_error_pixels"), &VirtualMultiMeshInstance3D::get_lod_error_pixels);
	ClassDB::bind_method(D_METHOD("set_frustum_culling", "enabled"), &VirtualMultiMeshInstance3D::set_frustum_culling);
	ClassDB::bind_method(D_METHOD("is_frustum_culling_enabled"), &VirtualMultiMeshInstance3D::is_frustum_culling_enabled);
	ClassDB::bind_method(D_METHOD("set_occlusion_culling", "enabled"), &VirtualMultiMeshInstance3D::set_occlusion_culling);
	ClassDB::bind_method(D_METHOD("is_occlusion_culling_enabled"), &VirtualMultiMeshInstance3D::is_occlusion_culling_enabled);
	ClassDB::bind_method(D_METHOD("set_triangle_budget", "triangles"), &VirtualMultiMeshInstance3D::set_triangle_budget);
	ClassDB::bind_method(D_METHOD("get_triangle_budget"), &VirtualMultiMeshInstance3D::get_triangle_budget);
	ClassDB::bind_method(D_METHOD("set_stats_enabled", "enabled"), &VirtualMultiMeshInstance3D::set_stats_enabled);
	ClassDB::bind_method(D_METHOD("is_stats_enabled"), &VirtualMultiMeshInstance3D::is_stats_enabled);
	ClassDB::bind_method(D_METHOD("set_streaming_memory_mb", "megabytes"), &VirtualMultiMeshInstance3D::set_streaming_memory_mb);
	ClassDB::bind_method(D_METHOD("get_streaming_memory_mb"), &VirtualMultiMeshInstance3D::get_streaming_memory_mb);
	ClassDB::bind_method(D_METHOD("get_geometry_memory"), &VirtualMultiMeshInstance3D::get_geometry_memory);
	ClassDB::bind_static_method("VirtualMultiMeshInstance3D", D_METHOD("get_memory_usage"), &VirtualMultiMeshInstance3D::get_memory_usage);
	ClassDB::bind_method(D_METHOD("get_page_count"), &VirtualMultiMeshInstance3D::get_page_count);
	ClassDB::bind_method(D_METHOD("get_loaded_page_count"), &VirtualMultiMeshInstance3D::get_loaded_page_count);
	ClassDB::bind_method(D_METHOD("is_detail_loaded"), &VirtualMultiMeshInstance3D::is_detail_loaded);
	ClassDB::bind_method(D_METHOD("is_gpu_driven"), &VirtualMultiMeshInstance3D::is_gpu_driven);
	ClassDB::bind_method(D_METHOD("get_drawn_triangle_count"), &VirtualMultiMeshInstance3D::get_drawn_triangle_count);
	ClassDB::bind_method(D_METHOD("get_cut_triangle_count"), &VirtualMultiMeshInstance3D::get_cut_triangle_count);
	ClassDB::bind_method(D_METHOD("get_cut_cluster_count"), &VirtualMultiMeshInstance3D::get_cut_cluster_count);
	ClassDB::bind_method(D_METHOD("get_drawn_error_pixels"), &VirtualMultiMeshInstance3D::get_drawn_error_pixels);

	// Scenes set properties in this order, so what sizes the buffers comes before what fills them.
	ADD_PROPERTY(PropertyInfo(Variant::INT, "triangle_budget", PROPERTY_HINT_RANGE, "1024,11000000,1"), "set_triangle_budget", "get_triangle_budget");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "streaming_memory_mb", PROPERTY_HINT_RANGE, "0,1024,1,or_greater,suffix:MB"), "set_streaming_memory_mb", "get_streaming_memory_mb");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "stats_enabled"), "set_stats_enabled", "is_stats_enabled");
	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "virtual_mesh", PROPERTY_HINT_RESOURCE_TYPE, "VirtualMesh"), "set_virtual_mesh", "get_virtual_mesh");
	ADD_PROPERTY(PropertyInfo(Variant::ARRAY, "instance_transforms", PROPERTY_HINT_ARRAY_TYPE, "Transform3D"), "set_instance_transforms", "get_instance_transforms");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "lod_error_pixels", PROPERTY_HINT_RANGE, "0.01,32,0.01,or_greater,suffix:px"), "set_lod_error_pixels", "get_lod_error_pixels");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "frustum_culling"), "set_frustum_culling", "is_frustum_culling_enabled");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "occlusion_culling"), "set_occlusion_culling", "is_occlusion_culling_enabled");
}

VirtualMultiMeshInstance3D::VirtualMultiMeshInstance3D() {
}

VirtualMultiMeshInstance3D::~VirtualMultiMeshInstance3D() {
	if (virtual_mesh.is_valid()) {
		virtual_mesh->disconnect_changed(callable_mp(this, &VirtualMultiMeshInstance3D::_virtual_mesh_changed));
	}
	_free();
}
