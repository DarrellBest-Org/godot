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

#include "core/config/engine.h"
#include "core/object/callable_mp.h"
#include "core/object/class_db.h"
#include "scene/3d/camera_3d.h"
#include "scene/main/viewport.h"
#include "scene/resources/material.h"
#include "scene/resources/mesh.h"
#include "servers/rendering/rendering_server.h"

#ifdef TOOLS_ENABLED
#include "editor/editor_interface.h"
#endif

#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
#include "virtual_geometry_cull.glsl.gen.h"

#include "servers/rendering/rendering_device.h"
#include "servers/rendering/rendering_device_binds.h"
#endif

// Layout of the per-frame data sent to the render thread.
struct VGPushConstant {
	uint32_t instance_count;
	uint32_t cluster_count;
	uint32_t max_visible;
	uint32_t pool_capacity;
	float pixels_per_unit;
	uint32_t orthogonal;
	uint32_t frustum_cull;
	uint32_t pad;
};
static_assert(sizeof(VGPushConstant) == 32);

// Error ladder the GPU picks from to fit the budget: half-octave steps from
// lod_error_pixels, then one that always gives the root cut.
static constexpr uint32_t VG_THRESHOLDS = 32;
static constexpr uint32_t VG_VIEW_SIZE = (6 * 4 + VG_THRESHOLDS) * sizeof(float);
static constexpr uint32_t VG_BUDGET_SIZE = 16 + 2 * (VG_THRESHOLDS + 1) * sizeof(int32_t);
static constexpr uint32_t VG_INSTANCE_SIZE = 16 * sizeof(float);
static constexpr uint32_t VG_HEADER_SIZE = sizeof(VGPushConstant) + VG_VIEW_SIZE;
static constexpr uint32_t VG_SELECT_GROUP = 64;
// Smallest pool in vertices that still forces 32-bit indices (the compute pass writes uint32).
static constexpr int VG_MIN_VERTICES_32 = (1 << 16) + 1;
// The index pool stays under 128 MiB, the storage buffer range every Vulkan device has.
static constexpr int VG_MAX_BUDGET = 11000000;
// One workgroup row per instance; 65,535 is the count every device has.
static constexpr int VG_MAX_INSTANCES = 65535;

struct VirtualMultiMeshInstance3D::GPUState {
	RID mesh;
	RID multimesh;
	uint32_t cluster_count = 0;
	uint32_t instance_count = 0;
	uint32_t pool_capacity = 0;
	uint32_t max_visible = 0;
	bool ready = false;
	bool read_stats = false;
	Stats stats;

#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	RID lod;
	RID range;
	RID cull;
	RID indices;
	RID instances;
	RID counts;
	RID visible;
	RID dispatch_args;
	RID bases;
	RID view;
	RID budget;
	RID pool; // Owned by the mesh.
	RID commands; // Owned by the multimesh.
	RID sets[5];
#endif
};

#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED

namespace {

enum CullPass {
	PASS_MEASURE,
	PASS_BUDGET,
	PASS_SELECT,
	PASS_PREFIX,
	PASS_COPY,
	PASS_MAX,
};

// Shared by every instance; created and freed on the render thread.
struct CullShader {
	RID shader[PASS_MAX];
	RID pipeline[PASS_MAX];
	int users = 0;
};

CullShader cull_shader;

bool cull_shader_acquire() {
	if (cull_shader.users > 0) {
		cull_shader.users++;
		return true;
	}
	RenderingDevice *rd = RenderingDevice::get_singleton();
	Ref<RDShaderFile> file;
	file.instantiate();
	const Error err = file->parse_versions_from_text(virtual_geometry_cull_shader_glsl);
	if (err != OK) {
		file->print_errors("virtual_geometry_cull");
		return false;
	}
	static const char *names[PASS_MAX] = { "measure", "budget", "select", "prefix", "copy" };
	for (int i = 0; i < PASS_MAX; i++) {
		cull_shader.shader[i] = rd->shader_create_from_spirv(file->get_spirv_stages(names[i]), String("VirtualGeometryCull:") + names[i]);
		ERR_FAIL_COND_V(cull_shader.shader[i].is_null(), false);
		cull_shader.pipeline[i] = rd->compute_pipeline_create(cull_shader.shader[i]);
	}
	cull_shader.users = 1;
	return true;
}

void cull_shader_release() {
	if (cull_shader.users == 0 || --cull_shader.users > 0) {
		return;
	}
	RenderingDevice *rd = RenderingDevice::get_singleton();
	for (int i = 0; i < PASS_MAX; i++) {
		if (cull_shader.shader[i].is_valid()) {
			rd->free_rid(cull_shader.shader[i]); // Frees the pipeline too.
		}
		cull_shader.shader[i] = RID();
		cull_shader.pipeline[i] = RID();
	}
}

RID storage_from(const uint8_t *p_data, uint32_t p_size) {
	return RenderingDevice::get_singleton()->storage_buffer_create(p_size, Span<uint8_t>(p_data, p_size));
}

RD::Uniform storage_uniform(int p_binding, RID p_buffer) {
	RD::Uniform u;
	u.uniform_type = RD::UNIFORM_TYPE_STORAGE_BUFFER;
	u.binding = p_binding;
	u.append_id(p_buffer);
	return u;
}

void free_if_valid(RID &r_rid) {
	if (r_rid.is_valid()) {
		RenderingDevice::get_singleton()->free_rid(r_rid);
		r_rid = RID();
	}
}

} // namespace

#endif

static void vg_gpu_init(uint64_t p_state, const PackedFloat32Array &p_lod, const PackedInt32Array &p_range, const PackedFloat32Array &p_cull, const PackedInt32Array &p_indices) {
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	VirtualMultiMeshInstance3D::GPUState *state = reinterpret_cast<VirtualMultiMeshInstance3D::GPUState *>(p_state);
	RenderingDevice *rd = RenderingDevice::get_singleton();
	if (rd == nullptr || !cull_shader_acquire()) {
		return;
	}
	state->lod = storage_from((const uint8_t *)p_lod.ptr(), p_lod.size() * sizeof(float));
	state->range = storage_from((const uint8_t *)p_range.ptr(), p_range.size() * sizeof(int32_t));
	state->cull = storage_from((const uint8_t *)p_cull.ptr(), p_cull.size() * sizeof(float));
	state->indices = storage_from((const uint8_t *)p_indices.ptr(), p_indices.size() * sizeof(int32_t));
	state->instances = rd->storage_buffer_create(state->instance_count * VG_INSTANCE_SIZE);
	state->counts = rd->storage_buffer_create(state->instance_count * sizeof(uint32_t));
	state->bases = rd->storage_buffer_create(state->instance_count * sizeof(uint32_t));
	state->visible = rd->storage_buffer_create(16 + state->max_visible * 16);
	state->dispatch_args = rd->storage_buffer_create(3 * sizeof(uint32_t), Span<uint8_t>(), RD::STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT);
	state->view = rd->uniform_buffer_create(VG_VIEW_SIZE);
	state->budget = rd->storage_buffer_create(VG_BUDGET_SIZE);
	state->ready = true;
#endif
}

static void vg_gpu_free(uint64_t p_state) {
	VirtualMultiMeshInstance3D::GPUState *state = reinterpret_cast<VirtualMultiMeshInstance3D::GPUState *>(p_state);
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	if (state->ready) {
		for (RID &set : state->sets) {
			if (set.is_valid() && RD::get_singleton()->uniform_set_is_valid(set)) {
				RD::get_singleton()->free_rid(set);
			}
			set = RID();
		}
		free_if_valid(state->lod);
		free_if_valid(state->range);
		free_if_valid(state->cull);
		free_if_valid(state->indices);
		free_if_valid(state->instances);
		free_if_valid(state->counts);
		free_if_valid(state->visible);
		free_if_valid(state->dispatch_args);
		free_if_valid(state->bases);
		free_if_valid(state->view);
		free_if_valid(state->budget);
		cull_shader_release();
	}
#endif
	memdelete(state);
}

#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
static bool vg_gpu_bind(VirtualMultiMeshInstance3D::GPUState *p_state) {
	RenderingDevice *rd = RenderingDevice::get_singleton();
	const RID pool = RS::get_singleton()->mesh_surface_get_writable_index_buffer_rd_rid(p_state->mesh, 0);
	const RID commands = RS::get_singleton()->multimesh_get_command_buffer_rd_rid(p_state->multimesh);
	ERR_FAIL_COND_V(pool.is_null() || commands.is_null(), false);

	bool valid = pool == p_state->pool && commands == p_state->commands;
	for (const RID &set : p_state->sets) {
		valid = valid && set.is_valid() && rd->uniform_set_is_valid(set);
	}
	if (valid) {
		return true;
	}
	for (RID &set : p_state->sets) {
		if (set.is_valid() && rd->uniform_set_is_valid(set)) {
			rd->free_rid(set);
		}
		set = RID();
	}
	p_state->pool = pool;
	p_state->commands = commands;

	Vector<RD::Uniform> uniforms;
	uniforms.push_back(storage_uniform(0, p_state->lod));
	uniforms.push_back(storage_uniform(1, p_state->range));
	uniforms.push_back(storage_uniform(2, p_state->cull));
	uniforms.push_back(storage_uniform(3, p_state->indices));
	uniforms.push_back(storage_uniform(4, p_state->instances));
	uniforms.push_back(storage_uniform(5, p_state->counts));
	uniforms.push_back(storage_uniform(6, p_state->visible));
	uniforms.push_back(storage_uniform(7, p_state->bases));
	uniforms.push_back(storage_uniform(8, commands));
	uniforms.push_back(storage_uniform(9, pool));
	{
		RD::Uniform u;
		u.uniform_type = RD::UNIFORM_TYPE_UNIFORM_BUFFER;
		u.binding = 10;
		u.append_id(p_state->view);
		uniforms.push_back(u);
	}
	uniforms.push_back(storage_uniform(11, p_state->dispatch_args));
	uniforms.push_back(storage_uniform(12, p_state->budget));

	// Each pass declares only what it reads, so the extra uniforms are ignored.
	for (int i = 0; i < PASS_MAX; i++) {
		p_state->sets[i] = rd->uniform_set_create(uniforms, cull_shader.shader[i], 0);
		ERR_FAIL_COND_V(p_state->sets[i].is_null(), false);
	}
	return true;
}
#endif

static void vg_gpu_frame(uint64_t p_state, const PackedByteArray &p_data) {
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	VirtualMultiMeshInstance3D::GPUState *state = reinterpret_cast<VirtualMultiMeshInstance3D::GPUState *>(p_state);
	if (!state->ready || !vg_gpu_bind(state)) {
		return;
	}
	RenderingDevice *rd = RenderingDevice::get_singleton();
	const uint8_t *data = p_data.ptr();
	ERR_FAIL_COND(uint32_t(p_data.size()) != VG_HEADER_SIZE + state->instance_count * VG_INSTANCE_SIZE);
	const VGPushConstant *push = reinterpret_cast<const VGPushConstant *>(data);

	rd->buffer_update(state->view, 0, VG_VIEW_SIZE, data + sizeof(VGPushConstant));
	rd->buffer_update(state->instances, 0, state->instance_count * VG_INSTANCE_SIZE, data + VG_HEADER_SIZE);
	rd->buffer_clear(state->counts, 0, state->instance_count * sizeof(uint32_t));
	rd->buffer_clear(state->visible, 0, 16);
	rd->buffer_clear(state->budget, 0, VG_BUDGET_SIZE);

	RD::ComputeListID list = rd->compute_list_begin();
	const uint32_t cluster_groups = Math::division_round_up(state->cluster_count, VG_SELECT_GROUP);
	rd->compute_list_bind_compute_pipeline(list, cull_shader.pipeline[PASS_MEASURE]);
	rd->compute_list_bind_uniform_set(list, state->sets[PASS_MEASURE], 0);
	rd->compute_list_set_push_constant(list, push, sizeof(VGPushConstant));
	rd->compute_list_dispatch(list, cluster_groups, state->instance_count, 1);
	rd->compute_list_add_barrier(list);

	rd->compute_list_bind_compute_pipeline(list, cull_shader.pipeline[PASS_BUDGET]);
	rd->compute_list_bind_uniform_set(list, state->sets[PASS_BUDGET], 0);
	rd->compute_list_set_push_constant(list, push, sizeof(VGPushConstant));
	rd->compute_list_dispatch(list, 1, 1, 1);
	rd->compute_list_add_barrier(list);

	rd->compute_list_bind_compute_pipeline(list, cull_shader.pipeline[PASS_SELECT]);
	rd->compute_list_bind_uniform_set(list, state->sets[PASS_SELECT], 0);
	rd->compute_list_set_push_constant(list, push, sizeof(VGPushConstant));
	rd->compute_list_dispatch(list, cluster_groups, state->instance_count, 1);
	rd->compute_list_add_barrier(list);

	rd->compute_list_bind_compute_pipeline(list, cull_shader.pipeline[PASS_PREFIX]);
	rd->compute_list_bind_uniform_set(list, state->sets[PASS_PREFIX], 0);
	rd->compute_list_set_push_constant(list, push, sizeof(VGPushConstant));
	rd->compute_list_dispatch(list, 1, 1, 1);
	rd->compute_list_add_barrier(list);

	rd->compute_list_bind_compute_pipeline(list, cull_shader.pipeline[PASS_COPY]);
	rd->compute_list_bind_uniform_set(list, state->sets[PASS_COPY], 0);
	rd->compute_list_set_push_constant(list, push, sizeof(VGPushConstant));
	rd->compute_list_dispatch_indirect(list, state->dispatch_args, 0);
	rd->compute_list_end();

	if (state->read_stats) {
		// Debug only: waits for the GPU.
		const Vector<uint8_t> budget = rd->buffer_get_data(state->budget, 0, 4);
		const Vector<uint8_t> visible = rd->buffer_get_data(state->visible, 0, 4);
		const Vector<uint8_t> commands = rd->buffer_get_data(state->commands, 0, state->instance_count * 5 * sizeof(uint32_t));
		const uint32_t *cmd = reinterpret_cast<const uint32_t *>(commands.ptr());
		uint64_t granted = 0;
		for (uint32_t i = 0; i < state->instance_count; i++) {
			granted += cmd[i * 5] / 3;
		}
		state->stats.triangles.set(uint32_t(granted));
		state->stats.clusters.set(MIN(*reinterpret_cast<const uint32_t *>(visible.ptr()), state->max_visible));
		state->stats.error_bits.set(*reinterpret_cast<const uint32_t *>(budget.ptr()));
	}
#endif
}

// Repeats the last vertex until the surface has p_count vertices.
static void pad_vertices(Array &r_arrays, int p_from, int p_count) {
	for (int a = 0; a < Mesh::ARRAY_MAX; a++) {
		Variant &v = r_arrays[a];
		switch (v.get_type()) {
#define VG_PAD(m_enum, m_type) \
	case Variant::m_enum: { \
		m_type arr = v; \
		const int per = arr.size() / p_from; \
		const int old_size = arr.size(); \
		arr.resize(per * p_count); \
		for (int i = old_size; i < arr.size(); i++) { \
			arr.set(i, arr[old_size - per + (i - old_size) % per]); \
		} \
		v = arr; \
	} break;
			VG_PAD(PACKED_VECTOR3_ARRAY, PackedVector3Array)
			VG_PAD(PACKED_VECTOR2_ARRAY, PackedVector2Array)
			VG_PAD(PACKED_FLOAT32_ARRAY, PackedFloat32Array)
			VG_PAD(PACKED_FLOAT64_ARRAY, PackedFloat64Array)
			VG_PAD(PACKED_COLOR_ARRAY, PackedColorArray)
			VG_PAD(PACKED_INT32_ARRAY, PackedInt32Array)
			VG_PAD(PACKED_BYTE_ARRAY, PackedByteArray)
#undef VG_PAD
			default:
				break;
		}
	}
}

void VirtualMultiMeshInstance3D::_free() {
	RS *rs = RS::get_singleton();
	if (gpu_state != nullptr) {
		rs->call_on_render_thread(callable_mp_static(&vg_gpu_free).bind(uint64_t(gpu_state)));
		gpu_state = nullptr;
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
}

void VirtualMultiMeshInstance3D::_rebuild() {
	_free();
	if (virtual_mesh.is_null() || virtual_mesh->is_empty() || instance_transforms.is_empty()) {
		update_gizmos();
		return;
	}
	RS *rs = RS::get_singleton();
	const int instance_count = instance_transforms.size();
	gpu = false;
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	const RenderingDevice *rd = rs->get_rendering_device();
	if (rd != nullptr) {
		if (!rd->has_feature(RD::SUPPORTS_MULTI_DRAW_INDIRECT_FIRST_INSTANCE)) {
			WARN_PRINT_ONCE("This GPU or driver can't draw instances from indirect commands: VirtualMultiMeshInstance3D draws its coarsest cut.");
		} else if (instance_count > VG_MAX_INSTANCES || int64_t(virtual_mesh->get_root_triangle_count()) * instance_count > VG_MAX_BUDGET) {
			WARN_PRINT(vformat("%d instances are too many for one VirtualMultiMeshInstance3D: they are drawn at the coarsest cut. Split them over several nodes.", instance_count));
		} else {
			gpu = true;
		}
	}
#endif

	Array arrays = virtual_mesh->get_arrays().duplicate();
	const int vertex_count = virtual_mesh->get_vertex_count();
	const PackedInt32Array root = virtual_mesh->get_cut_indices(Vector3(), 0.0f, 1.0f);
	PackedInt32Array indices;
	if (gpu) {
		// The index pool: every instance's cut, written by the compute pass as uint32.
		if (vertex_count < VG_MIN_VERTICES_32) {
			pad_vertices(arrays, vertex_count, VG_MIN_VERTICES_32);
		}
		// It always has room for the root cut of every instance, the coarsest one there is.
		indices.resize(MAX(triangle_budget, virtual_mesh->get_root_triangle_count() * instance_count) * 3);
		memset(indices.ptrw(), 0, sizeof(int32_t) * indices.size());
		// Ray tracing keeps the triangles a surface is created with: give it the root cut.
		memcpy(indices.ptrw(), root.ptr(), sizeof(int32_t) * root.size());
	} else {
		indices = root;
	}
	arrays[Mesh::ARRAY_INDEX] = indices;

	mesh = rs->mesh_create();
	rs->mesh_add_surface_from_arrays(mesh, RSE::PRIMITIVE_TRIANGLES, arrays);
	const Ref<Material> material = virtual_mesh->get_material();
	if (material.is_valid()) {
		rs->mesh_surface_set_material(mesh, 0, material->get_rid());
	}

	multimesh = rs->multimesh_create();
	rs->multimesh_allocate_data(multimesh, instance_count, RSE::MULTIMESH_TRANSFORM_3D, false, false, gpu);
	rs->multimesh_set_mesh(multimesh, mesh);
	if (gpu) {
		rs->multimesh_set_indirect_draw_count(multimesh, instance_count);
	}
	_upload_transforms();
	set_base(multimesh);

	if (gpu) {
		gpu_state = memnew(GPUState);
		gpu_state->mesh = mesh;
		gpu_state->multimesh = multimesh;
		gpu_state->cluster_count = virtual_mesh->get_cluster_count();
		gpu_state->instance_count = instance_count;
		gpu_state->pool_capacity = indices.size();
		// Clusters hold up to 128 triangles and nearly always over 16, so the pool fills first.
		LocalVector<uint32_t> root_clusters;
		VirtualMesh::CameraState far;
		far.pixels_per_unit = 0.0f; // Every finite error is acceptable: the root cut.
		virtual_mesh->select_clusters(far, root_clusters);
		const int64_t wanted = MAX(int64_t(indices.size() / 3 / 16), int64_t(root_clusters.size()) * instance_count);
		gpu_state->max_visible = uint32_t(MIN(int64_t(gpu_state->cluster_count) * instance_count, wanted));
		gpu_state->read_stats = stats_enabled;
		rs->call_on_render_thread(callable_mp_static(&vg_gpu_init).bind(uint64_t(gpu_state), virtual_mesh->get_cluster_lod(), virtual_mesh->get_cluster_ranges(), virtual_mesh->get_cluster_cull(), virtual_mesh->get_cluster_indices()));
	}
	update_gizmos();
}

void VirtualMultiMeshInstance3D::_upload_transforms() {
	if (multimesh.is_null()) {
		return;
	}
	Vector<float> buffer;
	buffer.resize(instance_transforms.size() * 12);
	float *w = buffer.ptrw();
	for (int i = 0; i < instance_transforms.size(); i++) {
		const Transform3D &t = instance_transforms[i];
		float *o = w + i * 12;
		for (int r = 0; r < 3; r++) {
			o[r * 4 + 0] = t.basis.rows[r].x;
			o[r * 4 + 1] = t.basis.rows[r].y;
			o[r * 4 + 2] = t.basis.rows[r].z;
			o[r * 4 + 3] = t.origin[r];
		}
	}
	RS::get_singleton()->multimesh_set_buffer(multimesh, buffer);
}

void VirtualMultiMeshInstance3D::_virtual_mesh_changed() {
	_rebuild();
}

// Runs right before every rendered frame, after all scripts have moved the
// camera and the instances, so the cut is never a frame behind the picture.
void VirtualMultiMeshInstance3D::_frame_pre_draw() {
	if (gpu_state == nullptr || !is_visible_in_tree()) {
		return;
	}
	const Camera3D *camera = get_viewport()->get_camera_3d();
	bool single_view = true;
#ifdef TOOLS_ENABLED
	if (Engine::get_singleton()->is_editor_hint() && is_part_of_edited_scene()) {
		// The editor can show several views of the scene; detail follows the first.
		camera = EditorInterface::get_singleton()->get_editor_viewport_3d(0)->get_camera_3d();
		single_view = false;
	}
#endif
	_queue_cut(camera, single_view);
}

void VirtualMultiMeshInstance3D::_queue_cut(const Camera3D *p_camera, bool p_single_view) {
	const uint32_t instance_count = instance_transforms.size();

	frame_data.resize(VG_HEADER_SIZE + instance_count * VG_INSTANCE_SIZE);
	uint8_t *data = frame_data.ptrw();

	VGPushConstant push;
	push.instance_count = instance_count;
	push.cluster_count = gpu_state->cluster_count;
	push.max_visible = gpu_state->max_visible;
	push.pool_capacity = gpu_state->pool_capacity;
	push.pixels_per_unit = 0.0f; // Without a camera, the root cut.
	push.orthogonal = 0;
	push.pad = 0;
	Vector3 eye;
	Vector<Plane> frustum;
	if (p_camera != nullptr) {
		const Viewport *viewport = p_camera->get_viewport();
		const Projection projection = p_camera->get_camera_projection();
		push.pixels_per_unit = 0.5f * viewport->get_visible_rect().size.y * viewport->get_stretch_transform().get_scale().y * projection.columns[1][1];
		push.orthogonal = projection.is_orthogonal() ? 1 : 0;
		eye = p_camera->get_camera_transform().origin;
		frustum = p_camera->get_frustum();
	}
	// The cut is shared by every pass, shadows included: only cull to the
	// camera when the instances cast no shadows.
	push.frustum_cull = p_single_view && frustum.size() == 6 && frustum_culling && get_cast_shadows_setting() == SHADOW_CASTING_SETTING_OFF ? 1 : 0;
	memcpy(data, &push, sizeof(push));

	float *planes = reinterpret_cast<float *>(data + sizeof(VGPushConstant));
	for (int i = 0; i < 6; i++) {
		const Plane p = i < frustum.size() ? frustum[i] : Plane();
		planes[i * 4 + 0] = p.normal.x;
		planes[i * 4 + 1] = p.normal.y;
		planes[i * 4 + 2] = p.normal.z;
		planes[i * 4 + 3] = p.d - p.normal.dot(eye);
	}
	float *thresholds = planes + 6 * 4;
	for (uint32_t i = 0; i < VG_THRESHOLDS - 1; i++) {
		thresholds[i] = lod_error_pixels * Math::pow(2.0f, 0.5f * i);
	}
	thresholds[VG_THRESHOLDS - 1] = 1e30f;

	// Relative to the camera while still in real_t, to stay exact in large worlds.
	Transform3D global = is_physics_interpolated_and_enabled() ? get_global_transform_interpolated() : get_global_transform();
	global.origin -= eye;
	float *inst = reinterpret_cast<float *>(data + VG_HEADER_SIZE);
	for (uint32_t i = 0; i < instance_count; i++) {
		const Transform3D world = global * instance_transforms[i];
		float *o = inst + i * 16;
		for (int r = 0; r < 3; r++) {
			o[r * 4 + 0] = world.basis.rows[r].x;
			o[r * 4 + 1] = world.basis.rows[r].y;
			o[r * 4 + 2] = world.basis.rows[r].z;
			o[r * 4 + 3] = world.origin[r];
		}
		const Vector3 scale = world.basis.get_scale_abs();
		o[12] = MAX(scale.x, MAX(scale.y, scale.z));
		o[13] = 0.0f;
		o[14] = 0.0f;
		o[15] = 0.0f;
	}
	RS::get_singleton()->call_on_render_thread(callable_mp_static(&vg_gpu_frame).bind(uint64_t(gpu_state), frame_data));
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
	_rebuild();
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
	if (old_count == instance_transforms.size() && multimesh.is_valid()) {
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

bool VirtualMultiMeshInstance3D::is_gpu_driven() const {
	return gpu;
}

int VirtualMultiMeshInstance3D::get_drawn_triangle_count() const {
	if (gpu_state == nullptr) {
		return gpu || virtual_mesh.is_null() ? 0 : virtual_mesh->get_root_triangle_count() * instance_transforms.size();
	}
	return gpu_state->stats.triangles.get();
}

int VirtualMultiMeshInstance3D::get_drawn_cluster_count() const {
	return gpu_state == nullptr ? 0 : int(gpu_state->stats.clusters.get());
}

float VirtualMultiMeshInstance3D::get_drawn_error_pixels() const {
	if (gpu_state == nullptr) {
		return 0.0f;
	}
	const uint32_t bits = gpu_state->stats.error_bits.get();
	float error;
	memcpy(&error, &bits, sizeof(error));
	return error;
}

AABB VirtualMultiMeshInstance3D::get_aabb() const {
	if (virtual_mesh.is_null() || instance_transforms.is_empty()) {
		return AABB();
	}
	const AABB local = virtual_mesh->get_aabb();
	AABB out = instance_transforms[0].xform(local);
	for (int i = 1; i < instance_transforms.size(); i++) {
		out.merge_with(instance_transforms[i].xform(local));
	}
	return out;
}

void VirtualMultiMeshInstance3D::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_virtual_mesh", "mesh"), &VirtualMultiMeshInstance3D::set_virtual_mesh);
	ClassDB::bind_method(D_METHOD("get_virtual_mesh"), &VirtualMultiMeshInstance3D::get_virtual_mesh);
	ClassDB::bind_method(D_METHOD("set_instance_transforms", "transforms"), &VirtualMultiMeshInstance3D::set_instance_transforms);
	ClassDB::bind_method(D_METHOD("get_instance_transforms"), &VirtualMultiMeshInstance3D::get_instance_transforms);
	ClassDB::bind_method(D_METHOD("set_lod_error_pixels", "pixels"), &VirtualMultiMeshInstance3D::set_lod_error_pixels);
	ClassDB::bind_method(D_METHOD("get_lod_error_pixels"), &VirtualMultiMeshInstance3D::get_lod_error_pixels);
	ClassDB::bind_method(D_METHOD("set_frustum_culling", "enabled"), &VirtualMultiMeshInstance3D::set_frustum_culling);
	ClassDB::bind_method(D_METHOD("is_frustum_culling_enabled"), &VirtualMultiMeshInstance3D::is_frustum_culling_enabled);
	ClassDB::bind_method(D_METHOD("set_triangle_budget", "triangles"), &VirtualMultiMeshInstance3D::set_triangle_budget);
	ClassDB::bind_method(D_METHOD("get_triangle_budget"), &VirtualMultiMeshInstance3D::get_triangle_budget);
	ClassDB::bind_method(D_METHOD("set_stats_enabled", "enabled"), &VirtualMultiMeshInstance3D::set_stats_enabled);
	ClassDB::bind_method(D_METHOD("is_stats_enabled"), &VirtualMultiMeshInstance3D::is_stats_enabled);
	ClassDB::bind_method(D_METHOD("is_gpu_driven"), &VirtualMultiMeshInstance3D::is_gpu_driven);
	ClassDB::bind_method(D_METHOD("get_drawn_triangle_count"), &VirtualMultiMeshInstance3D::get_drawn_triangle_count);
	ClassDB::bind_method(D_METHOD("get_drawn_cluster_count"), &VirtualMultiMeshInstance3D::get_drawn_cluster_count);
	ClassDB::bind_method(D_METHOD("get_drawn_error_pixels"), &VirtualMultiMeshInstance3D::get_drawn_error_pixels);

	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "virtual_mesh", PROPERTY_HINT_RESOURCE_TYPE, "VirtualMesh"), "set_virtual_mesh", "get_virtual_mesh");
	ADD_PROPERTY(PropertyInfo(Variant::ARRAY, "instance_transforms", PROPERTY_HINT_ARRAY_TYPE, "Transform3D"), "set_instance_transforms", "get_instance_transforms");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "lod_error_pixels", PROPERTY_HINT_RANGE, "0.01,32,0.01,or_greater,suffix:px"), "set_lod_error_pixels", "get_lod_error_pixels");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "frustum_culling"), "set_frustum_culling", "is_frustum_culling_enabled");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "triangle_budget", PROPERTY_HINT_RANGE, "1024,11000000,1"), "set_triangle_budget", "get_triangle_budget");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "stats_enabled"), "set_stats_enabled", "is_stats_enabled");
}

VirtualMultiMeshInstance3D::VirtualMultiMeshInstance3D() {
}

VirtualMultiMeshInstance3D::~VirtualMultiMeshInstance3D() {
	if (virtual_mesh.is_valid()) {
		virtual_mesh->disconnect_changed(callable_mp(this, &VirtualMultiMeshInstance3D::_virtual_mesh_changed));
	}
	_free();
}
