/**************************************************************************/
/*  virtual_geometry_culler.cpp                                           */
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

#include "virtual_geometry_culler.h"

#include "virtual_geometry_budget.h"
#include "virtual_geometry_builder.h"
#include "virtual_geometry_residency.h"
#include "virtual_mesh.h"

#include "core/math/projection.h"
#include "core/object/callable_mp.h"
#include "core/templates/hash_map.h"
#include "core/templates/hash_set.h"
#include "core/templates/local_vector.h"

#include <cfloat>

#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
#include "virtual_geometry_cull.glsl.gen.h"
#include "virtual_geometry_hiz.glsl.gen.h"

#include "core/config/project_settings.h"
#include "core/object/worker_thread_pool.h"
#include "core/os/os.h"
#include "servers/rendering/renderer_rd/pipeline_deferred_rd.h"
#include "servers/rendering/renderer_rd/storage_rd/mesh_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/texture_storage.h"
#include "servers/rendering/renderer_rd/uniform_set_cache_rd.h"
#include "servers/rendering/rendering_device.h"
#include "servers/rendering/rendering_server.h"
#include "servers/rendering/rendering_server_globals.h"
#endif

namespace VirtualGeometryCuller {

static constexpr uint32_t BUDGET_HEADER_SIZE = 16; // Kept from frame to frame.
static constexpr uint32_t BUDGET_SIZE = BUDGET_HEADER_SIZE + 2 * (THRESHOLDS + 1) * sizeof(int32_t);
static constexpr uint32_t COUNT_STRIDE = 4 * sizeof(uint32_t); // Early, rejected, late, hidden triangles.
static constexpr uint32_t VISIBLE_HEADER_SIZE = 16;
static constexpr uint32_t VISIBLE_STRIDE = 4 * sizeof(uint32_t);
static constexpr uint32_t COMMAND_STRIDE = 5 * sizeof(uint32_t);
static constexpr uint32_t REQUESTS_HEADER = 4; // Integers before the pages: triangles wanted, padding.
static constexpr uint32_t WORK_HEADER_SIZE = 8;
static constexpr uint32_t LATE_ARGS_OFFSET = 3 * sizeof(uint32_t);

static MemoryUsage memory_usage;

enum HiZPass {
	HIZ_FIRST,
	HIZ_FIRST_MSAA,
	HIZ_REDUCE,
	HIZ_MAX,
};

enum CullPass {
	PASS_CHUNKS,
	PASS_CHUNK_ARGS,
	PASS_MEASURE,
	PASS_BUDGET,
	PASS_SELECT,
	PASS_COMMANDS,
	PASS_COPY,
	PASS_LATE,
	PASS_LATE_COMMANDS,
	PASS_MAX,
	// The same for instances with poses.
	PASS_SKINNED_CHUNKS = PASS_MAX,
	PASS_SKINNED_MEASURE,
	PASS_SKINNED_SELECT,
	PASS_SKINNED_LATE,
	PASS_SHADER_MAX,
};

#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
// Pages on their way from a file. They count as loaded in the residency already,
// and the dropped ones as gone, but the GPU is told of both when all have arrived.
struct PageRead {
	Ref<VirtualGeometryPages> pages;
	LocalVector<uint32_t> dropped;
	LocalVector<VirtualGeometryResidency::Load> loaded;
	LocalVector<uint8_t> bytes;
	Error error = OK;
	uint32_t size = 0; // Of all the pages, in bytes.
	WorkerThreadPool::TaskID task = WorkerThreadPool::INVALID_TASK_ID;
};
#endif

struct Cut {
	CutSettings settings;
	Stats stats;

#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	PushConstant push; // Of the last update.
	bool ready = false;
	bool updated = false; // The buffers hold a frame.
	RID render_target; // Culled for this one; null if for none.
	bool late = false; // Waits for the late pass to complete the early draws.
	bool late_done = false;
	Vector3 eye;

	RID groups;
	RID clusters;
	RID spheres;
	RID chunks;
	RID indices;
	RID instances;
	RID counts;
	RID visible;
	RID visible_args;
	RID work;
	RID work_args;
	RID view;
	RID occlusion;
	RID budget;
	RID page_slots;
	RID page_requests;
	RID skin; // Two sets of poses, then bones and weights of the vertices. The multimesh uses it too.
	RID poses;
	RID cluster_skin;
	RID pool; // Owned by the mesh.
	RID commands; // Owned by the multimesh.
	RID pyramid; // Owned by the culler.
	RID sets[PASS_MAX];

	uint32_t poses_size = 0; // Bytes before the vertices in skin.
	uint32_t pose_header[4] = {}; // Of the poses buffer, see the shader.

	uint32_t pool_triangles = 0; // Room for the cut.
	uint32_t next_pool_triangles = 0; // Room it should get now.
	uint32_t wanted_triangles = 0; // Room it needed when it was last heard of.
	uint32_t most_triangles = 0; // Room it needed at most, since most_since.
	uint64_t most_since = 0; // A share_count.
	bool pool_grew = false; // Since the last requests, or it has to wait for memory.
	uint64_t table_size = 0; // Bytes that never change: of the tables of the clusters,
	uint64_t other_size = 0; // and of the rest.
	bool pages_changed = false; // Since requests were last asked for,
	bool requests_outdated = false; // or since those that arrived were.

	uint64_t id = 0; // Tells cuts apart after one was freed.
	VirtualGeometryResidency residency;
	bool requests_pending = false; // On their way from the GPU.
	Vector<uint8_t> arrived; // Until the memory is shared the next time.
	Vector<uint8_t> requests; // For the next pages to load.
	LocalVector<uint32_t> wanted; // Pages in each level of VirtualGeometryBudget, in the last requests.
	uint32_t wanted_count = 0; // Of all levels.
	uint64_t last_share = 0; // The share_count it was last updated at.
	bool waiting = false; // Gets more slots once another cut has given up some.
	bool failed = false; // Its file can't be read any more.
	PageRead *read = nullptr; // One at a time.
#endif
};

#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED

namespace {

struct HiZPushConstant {
	int32_t source_size[2];
	int32_t dest_size[2];
	int32_t sample_count;
	int32_t pad[3];
};

struct OcclusionData {
	float projection[16];
	float view_rows[3][4];
	float screen_size[2];
	float pyramid_size[2];
	float mip_count;
	float complete;
	float pad[2];
};
static_assert(sizeof(OcclusionData) == 144);

void free_if_valid(RID &r_rid) {
	if (r_rid.is_valid()) {
		RD::get_singleton()->free_rid(r_rid);
		r_rid = RID();
	}
}

template <typename T>
RID storage_from(const Vector<T> &p_data) {
	const uint32_t size = p_data.size() * sizeof(T);
	return RD::get_singleton()->storage_buffer_create(size, Span<uint8_t>(reinterpret_cast<const uint8_t *>(p_data.ptr()), size));
}

RD::Uniform make_uniform(RD::UniformType p_type, int p_binding, RID p_id) {
	RD::Uniform u;
	u.uniform_type = p_type;
	u.binding = p_binding;
	u.append_id(p_id);
	return u;
}

RD::Uniform make_sampled(int p_binding, RID p_sampler, RID p_texture) {
	RD::Uniform u;
	u.uniform_type = RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE;
	u.binding = p_binding;
	u.append_id(p_sampler);
	u.append_id(p_texture);
	return u;
}

// Where the parts of a page go, in the order they have in the page.
struct PageBuffers {
	static constexpr uint32_t PART_MAX = 5;
	struct Part {
		RID buffer;
		uint32_t offset = 0; // Of the first slot.
		uint32_t size = 0; // Per slot.
	};
	Part parts[PART_MAX];

	explicit PageBuffers(const Cut *p_cut) {
		const RendererRD::MeshStorage *mesh_storage = RendererRD::MeshStorage::get_singleton();
		const CutSettings &settings = p_cut->settings;
		const VirtualGeometryPages &pages = *settings.pages.ptr();
		const RID vertices = mesh_storage->mesh_surface_get_vertex_buffer_rd_rid(settings.mesh, 0);
		parts[0] = { vertices, 0, pages.page_vertices * pages.position_stride };
		parts[1] = { vertices, settings.slot_count * pages.page_vertices * pages.position_stride, pages.page_vertices * pages.normal_stride };
		parts[2] = { mesh_storage->mesh_surface_get_attribute_buffer_rd_rid(settings.mesh, 0), 0, pages.page_vertices * pages.attribute_stride };
		parts[3] = { p_cut->indices, 0, pages.page_indices * uint32_t(sizeof(uint16_t)) };
		// Left out if the mesh is drawn in its bind pose.
		parts[4] = { p_cut->skin, p_cut->poses_size, p_cut->skin.is_valid() ? pages.page_vertices * pages.skin_stride : 0 };
	}
};

uint32_t get_skin_size(const Cut *p_cut, uint32_t p_slot_count) {
	const VirtualGeometryPages &pages = *p_cut->settings.pages.ptr();
	return p_cut->poses_size + p_slot_count * pages.page_vertices * pages.skin_stride;
}

// Puts p_skin, with room for the slots there are from now on, in the place of the one before.
void replace_skin(Cut *p_cut, RID p_skin, uint32_t p_kept_slots) {
	RenderingDevice *rd = RD::get_singleton();
	rd->buffer_copy(p_cut->skin, p_skin, 0, 0, get_skin_size(p_cut, p_kept_slots));
	rd->free_rid(p_cut->skin);
	p_cut->skin = p_skin;
	RendererRD::MeshStorage::get_singleton()->multimesh_set_skin_buffer(p_cut->settings.multimesh, p_skin);
}

// Both shader files. Making this is cheap: a version is compiled, or loaded from
// the shader cache, when the first of its shaders is asked for.
struct Shaders {
	VirtualGeometryCullShaderRD cull;
	VirtualGeometryHizShaderRD hiz;
	RID cull_version;
	RID hiz_version;

	Shaders() {
		cull.initialize(Vector<String>({
				"\n#define MODE_CHUNKS\n",
				"\n#define MODE_CHUNK_ARGS\n",
				"\n#define MODE_MEASURE\n",
				"\n#define MODE_BUDGET\n",
				"\n#define MODE_SELECT\n",
				"\n#define MODE_COMMANDS\n",
				"\n#define MODE_COPY\n",
				"\n#define MODE_LATE\n",
				"\n#define MODE_LATE_COMMANDS\n",
				"\n#define MODE_CHUNKS\n#define SKINNED\n",
				"\n#define MODE_MEASURE\n#define SKINNED\n",
				"\n#define MODE_SELECT\n#define SKINNED\n",
				"\n#define MODE_LATE\n#define SKINNED\n",
		})); // In the order of CullPass.
		hiz.initialize(Vector<String>({
				"\n#define MODE_FIRST\n",
				"\n#define MODE_FIRST\n#define MSAA\n",
				"\n",
		})); // In the order of HiZPass.
		cull_version = cull.version_create();
		hiz_version = hiz.version_create();
	}

	~Shaders() {
		cull.version_free(cull_version);
		hiz.version_free(hiz_version);
	}
};

#ifdef TOOLS_ENABLED
Shaders *export_shaders = nullptr;
#endif

// A cut that was not updated while others were, this many times, is hidden and wants no pages.
constexpr uint64_t IDLE_SHARES = 60;

// The pool gives up room that was not needed for this many times.
constexpr uint64_t POOL_IDLE_SHARES = 600;
constexpr uint32_t POOL_MIN_TRIANGLES = 4096; // 48 KiB.
// Clusters hold up to 128 triangles and nearly always over 16, so the pool fills
// before the list of visible clusters.
constexpr uint32_t TRIANGLES_PER_CLUSTER = 16;

// Entries in the list of visible clusters, for a pool with room for that many triangles.
uint32_t get_visible_room(const CutSettings &p_settings, uint32_t p_triangles) {
	return MIN(p_settings.max_visible, MAX(p_triangles / TRIANGLES_PER_CLUSTER, p_settings.min_visible));
}

// Bytes of a pool with room for that many triangles, and of the list that goes with it.
uint64_t get_pool_size(const CutSettings &p_settings, uint32_t p_triangles) {
	return uint64_t(p_triangles) * 3 * sizeof(uint32_t) + VISIBLE_HEADER_SIZE + uint64_t(get_visible_room(p_settings, p_triangles)) * VISIBLE_STRIDE;
}

CullPass get_shader_pass(const Cut *p_cut, CullPass p_pass) {
	if (p_cut->settings.bone_count == 0) {
		return p_pass;
	}
	switch (p_pass) {
		case PASS_CHUNKS:
			return PASS_SKINNED_CHUNKS;
		case PASS_MEASURE:
			return PASS_SKINNED_MEASURE;
		case PASS_SELECT:
			return PASS_SKINNED_SELECT;
		case PASS_LATE:
			return PASS_SKINNED_LATE;
		default:
			return p_pass;
	}
}

// Room for a cut of that many triangles, with some to spare for the next ones.
uint32_t get_pool_room(const CutSettings &p_settings, uint32_t p_triangles) {
	const uint32_t least = MAX(p_settings.min_triangles, POOL_MIN_TRIANGLES);
	return MIN(p_settings.max_triangles, MAX(p_triangles + p_triangles / 2, least));
}

// The least room for it that doesn't have to grow, see Culler::_pick_pool().
uint32_t get_enough_pool_room(const CutSettings &p_settings, uint32_t p_triangles) {
	return MIN(get_pool_room(p_settings, p_triangles), MAX(p_triangles + p_triangles / 7 + 8, get_pool_room(p_settings, 0)));
}

// Shaders and depth pyramids, shared by every cut. Exists while there are cuts.
class Culler : public RendererRD::MeshStorage::IndirectViewCuller {
	// Depth of the last frame drawn to a render target, and its camera.
	struct View {
		int users = 0;
		bool valid = false; // The pyramid holds a frame.
		Size2i pyramid_size;
		Size2i screen_size;
		LocalVector<RID> mips;
		RID pyramid;
		Projection projection;
		Transform3D camera;
	};

	Shaders shaders;
	RID shader[PASS_SHADER_MAX]; // These belong to the shaders above.
	RID hiz_shader[HIZ_MAX];
	PipelineDeferredRD pipeline[PASS_SHADER_MAX]; // Made on worker threads; the first use waits.
	PipelineDeferredRD hiz_pipeline[HIZ_MAX];
	RID sampler;
	bool late_supported = false;
	HashMap<RID, View> views;
	LocalVector<Cut *> cuts;
	static uint64_t next_id; // Never starts over: a request can outlive the culler.
	uint64_t share_count = 0;
	uint64_t upload_frame = 0;
	uint32_t uploaded = 0; // Bytes of pages, in upload_frame.
	// Not of the culler: a read goes on when the last cut is freed.
	static SafeNumeric<uint32_t> reading; // Bytes of pages, on their way from files.
	static LocalVector<PageRead *> abandoned; // Their cuts are gone.

	bool _create();
	bool _bind(Cut *p_cut, RID p_pyramid);
	void _dispatch(RD::ComputeListID p_list, const Cut *p_cut, CullPass p_pass, uint32_t p_x, uint32_t p_y);
	void _dispatch_indirect(RD::ComputeListID p_list, const Cut *p_cut, CullPass p_pass, RID p_args, uint32_t p_offset);
	void _set_target(Cut *p_cut, RID p_render_target);
	void _resize_pyramid(View &r_view, const Size2i &p_size);
	void _build_pyramid(View &r_view, RID p_depth, RD::TextureSamples p_samples);
	void _update_occlusion(const Cut *p_cut, const View &p_view, bool p_complete) const;
	void _read_stats(Cut *p_cut) const;
	void _share_memory();
	uint32_t _pick_pool(Cut *p_cut) const;
	uint64_t _limit_pools(uint64_t p_limit, uint64_t p_page_bytes);
	bool _remove_slots(Cut *p_cut, uint32_t p_slot_count);
	bool _finish_read(Cut *p_cut);
	void _load_pages(Cut *p_cut);
	static void _upload_pages(Cut *p_cut, const LocalVector<uint32_t> &p_dropped, const LocalVector<VirtualGeometryResidency::Load> &p_loaded, const uint8_t *p_bytes);
	static void _read_pages(void *p_read);
	static void _requests_arrived(const Vector<uint8_t> &p_requests, uint64_t p_id);

public:
	static Culler *singleton;

	static Culler *acquire(Cut *p_cut);
	void release(Cut *p_cut);
	void update(Cut *p_cut, const uint8_t *p_data, RID p_render_target);
	static void abandon_read(PageRead *p_read);
	static void free_abandoned_reads(bool p_wait);
	static bool resize_pool(Cut *p_cut, uint32_t p_triangles);
	static bool add_slots(Cut *p_cut, uint32_t p_slot_count);
	static void take_over_pages(Cut *p_cut, const Cut *p_previous);

	virtual bool has_late_view(RID p_render_target) const override;
	virtual void cull_late(RID p_render_target, RID p_depth, RD::TextureSamples p_samples, const Size2i &p_size, const Projection &p_projection, const Transform3D &p_camera) override;

	virtual ~Culler() override;
};

Culler *Culler::singleton = nullptr;
uint64_t Culler::next_id = 1;
SafeNumeric<uint32_t> Culler::reading;
LocalVector<PageRead *> Culler::abandoned;

bool Culler::_create() {
	RenderingDevice *rd = RD::get_singleton();
	for (int i = 0; i < PASS_SHADER_MAX; i++) {
		shader[i] = shaders.cull.version_get_shader(shaders.cull_version, i);
		ERR_FAIL_COND_V(shader[i].is_null(), false);
		pipeline[i].create_compute_pipeline(shader[i]);
	}
	for (int i = 0; i < HIZ_MAX; i++) {
		hiz_shader[i] = shaders.hiz.version_get_shader(shaders.hiz_version, i);
		ERR_FAIL_COND_V(hiz_shader[i].is_null(), false);
		hiz_pipeline[i].create_compute_pipeline(hiz_shader[i]);
	}

	sampler = rd->sampler_create(RD::SamplerState());
	// Only Forward+ calls cull_late(), and only after a depth prepass.
	late_supported = OS::get_singleton()->get_current_rendering_method() == "forward_plus" && bool(GLOBAL_GET("rendering/driver/depth_prepass/enable"));
	return true;
}

Culler *Culler::acquire(Cut *p_cut) {
	if (singleton == nullptr) {
		RendererRD::MeshStorage *mesh_storage = RendererRD::MeshStorage::get_singleton();
		ERR_FAIL_NULL_V(mesh_storage, nullptr);
		Culler *culler = memnew(Culler);
		if (!culler->_create()) {
			memdelete(culler);
			return nullptr;
		}
		singleton = culler;
		mesh_storage->set_indirect_view_culler(singleton);
	}
	p_cut->id = next_id++;
	p_cut->last_share = singleton->share_count;
	p_cut->most_since = singleton->share_count;
	singleton->cuts.push_back(p_cut);
	return singleton;
}

void Culler::release(Cut *p_cut) {
	_set_target(p_cut, RID());
	cuts.erase(p_cut);
	if (cuts.is_empty()) {
		RendererRD::MeshStorage *mesh_storage = RendererRD::MeshStorage::get_singleton();
		if (mesh_storage != nullptr) {
			mesh_storage->set_indirect_view_culler(nullptr);
		}
		singleton = nullptr;
		for (SafeNumeric<uint64_t> *part : { &memory_usage.pages, &memory_usage.tables, &memory_usage.pools, &memory_usage.other }) {
			part->set(0);
		}
		memdelete(this);
	}
}

Culler::~Culler() {
	for (KeyValue<RID, View> &E : views) {
		free_if_valid(E.value.pyramid);
	}
	// Before their shaders.
	for (PipelineDeferredRD &deferred : pipeline) {
		deferred.free();
	}
	for (PipelineDeferredRD &deferred : hiz_pipeline) {
		deferred.free();
	}
	free_if_valid(sampler);
}

void Culler::_set_target(Cut *p_cut, RID p_render_target) {
	if (p_cut->render_target == p_render_target) {
		return;
	}
	if (p_cut->render_target.is_valid()) {
		View *old = views.getptr(p_cut->render_target);
		if (old != nullptr && --old->users == 0) {
			free_if_valid(old->pyramid);
			views.erase(p_cut->render_target);
		}
	}
	p_cut->render_target = p_render_target;
	if (p_render_target.is_valid()) {
		View &view = views[p_render_target];
		view.users++;
		if (view.pyramid.is_null()) {
			_resize_pyramid(view, Size2i(1, 1)); // Something to bind until a frame is drawn.
		}
	}
}

void Culler::_resize_pyramid(View &r_view, const Size2i &p_size) {
	const Size2i size(Math::previous_power_of_2(uint32_t(p_size.x)), Math::previous_power_of_2(uint32_t(p_size.y)));
	r_view.screen_size = p_size;
	if (size == r_view.pyramid_size) {
		return;
	}
	RenderingDevice *rd = RD::get_singleton();
	free_if_valid(r_view.pyramid); // Frees the slices and the uniform sets that use it too.
	r_view.mips.clear();
	r_view.valid = false;
	r_view.pyramid_size = size;

	RD::TextureFormat format;
	format.format = RD::DATA_FORMAT_R32_SFLOAT;
	format.width = size.x;
	format.height = size.y;
	format.mipmaps = Math::get_shift_from_power_of_2(uint32_t(MAX(size.x, size.y))) + 1;
	format.usage_bits = RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_STORAGE_BIT;
	r_view.pyramid = rd->texture_create(format, RD::TextureView());
	rd->set_resource_name(r_view.pyramid, "VirtualGeometry depth pyramid");
	for (uint32_t i = 0; i < format.mipmaps; i++) {
		r_view.mips.push_back(rd->texture_create_shared_from_slice(RD::TextureView(), r_view.pyramid, 0, i));
	}
}

void Culler::_build_pyramid(View &r_view, RID p_depth, RD::TextureSamples p_samples) {
	RenderingDevice *rd = RD::get_singleton();
	RD::ComputeListID list = rd->compute_list_begin();
	Size2i source_size = r_view.screen_size;
	Size2i dest_size = r_view.pyramid_size;
	RID source = p_depth;
	for (uint32_t i = 0; i < r_view.mips.size(); i++) {
		const HiZPass version = i > 0 ? HIZ_REDUCE : (p_samples == RD::TEXTURE_SAMPLES_1 ? HIZ_FIRST : HIZ_FIRST_MSAA);
		if (i > 0) {
			rd->compute_list_add_barrier(list);
		}
		const HiZPushConstant push = { { source_size.x, source_size.y }, { dest_size.x, dest_size.y }, 1 << int(p_samples), {} };
		rd->compute_list_bind_compute_pipeline(list, hiz_pipeline[version].get_rid());
		rd->compute_list_bind_uniform_set(list, UniformSetCacheRD::get_singleton()->get_cache(hiz_shader[version], 0, make_sampled(0, sampler, source), make_uniform(RD::UNIFORM_TYPE_IMAGE, 1, r_view.mips[i])), 0);
		rd->compute_list_set_push_constant(list, &push, sizeof(push));
		rd->compute_list_dispatch_threads(list, dest_size.x, dest_size.y, 1);
		source = r_view.mips[i];
		source_size = dest_size;
		dest_size = Size2i(MAX(dest_size.x / 2, 1), MAX(dest_size.y / 2, 1));
	}
	rd->compute_list_end();
}

void Culler::_update_occlusion(const Cut *p_cut, const View &p_view, bool p_complete) const {
	OcclusionData data = {};
	for (int c = 0; c < 4; c++) {
		for (int r = 0; r < 4; r++) {
			data.projection[c * 4 + r] = p_view.projection.columns[c][r];
		}
	}
	// The instances are relative to the eye they were uploaded with.
	const Transform3D to_view = p_view.camera.affine_inverse();
	const Vector3 origin = to_view.xform(p_cut->eye);
	for (int r = 0; r < 3; r++) {
		for (int c = 0; c < 3; c++) {
			data.view_rows[r][c] = to_view.basis.rows[r][c];
		}
		data.view_rows[r][3] = origin[r];
	}
	data.screen_size[0] = p_view.screen_size.x;
	data.screen_size[1] = p_view.screen_size.y;
	data.pyramid_size[0] = p_view.pyramid_size.x;
	data.pyramid_size[1] = p_view.pyramid_size.y;
	data.mip_count = p_view.mips.size();
	data.complete = p_complete ? 1.0f : 0.0f;
	RD::get_singleton()->buffer_update(p_cut->occlusion, 0, sizeof(data), &data);
}

bool Culler::_bind(Cut *p_cut, RID p_pyramid) {
	RenderingDevice *rd = RD::get_singleton();
	const RID pool = RS::get_singleton()->mesh_surface_get_writable_index_buffer_rd_rid(p_cut->settings.mesh, 0);
	const RID commands = RS::get_singleton()->multimesh_get_command_buffer_rd_rid(p_cut->settings.multimesh);
	ERR_FAIL_COND_V(pool.is_null() || commands.is_null(), false);

	bool valid = pool == p_cut->pool && commands == p_cut->commands && p_pyramid == p_cut->pyramid;
	for (const RID &set : p_cut->sets) {
		valid = valid && set.is_valid() && rd->uniform_set_is_valid(set);
	}
	if (valid) {
		return true;
	}
	for (RID &set : p_cut->sets) {
		if (set.is_valid() && rd->uniform_set_is_valid(set)) {
			rd->free_rid(set);
		}
		set = RID();
	}
	p_cut->pool = pool;
	p_cut->commands = commands;
	p_cut->pyramid = p_pyramid;

	Vector<RD::Uniform> uniforms = {
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, p_cut->groups),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, p_cut->clusters),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 2, p_cut->spheres),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 3, p_cut->indices),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 4, p_cut->instances),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 5, p_cut->counts),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 6, p_cut->visible),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 7, p_cut->budget),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 8, commands),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 9, pool),
		make_uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 10, p_cut->view),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 11, p_cut->visible_args),
		make_sampled(12, sampler, p_pyramid),
		make_uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 13, p_cut->occlusion),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 14, p_cut->chunks),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 15, p_cut->work),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 16, p_cut->work_args),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 18, p_cut->page_slots),
		make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 19, p_cut->page_requests),
	};
	if (p_cut->settings.bone_count > 0) {
		uniforms.push_back(make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 20, p_cut->poses));
		uniforms.push_back(make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 21, p_cut->skin));
		uniforms.push_back(make_uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 22, p_cut->cluster_skin));
	}
	// Each pass declares only what it uses, so the extra uniforms are ignored.
	for (int i = 0; i < PASS_MAX; i++) {
		p_cut->sets[i] = rd->uniform_set_create(uniforms, shader[get_shader_pass(p_cut, CullPass(i))], 0);
		ERR_FAIL_COND_V(p_cut->sets[i].is_null(), false);
	}
	return true;
}

void Culler::_dispatch(RD::ComputeListID p_list, const Cut *p_cut, CullPass p_pass, uint32_t p_x, uint32_t p_y) {
	RenderingDevice *rd = RD::get_singleton();
	rd->compute_list_bind_compute_pipeline(p_list, pipeline[get_shader_pass(p_cut, p_pass)].get_rid());
	rd->compute_list_bind_uniform_set(p_list, p_cut->sets[p_pass], 0);
	rd->compute_list_set_push_constant(p_list, &p_cut->push, sizeof(PushConstant));
	rd->compute_list_dispatch(p_list, p_x, p_y, 1);
	rd->compute_list_add_barrier(p_list);
}

void Culler::_dispatch_indirect(RD::ComputeListID p_list, const Cut *p_cut, CullPass p_pass, RID p_args, uint32_t p_offset) {
	RenderingDevice *rd = RD::get_singleton();
	rd->compute_list_bind_compute_pipeline(p_list, pipeline[get_shader_pass(p_cut, p_pass)].get_rid());
	rd->compute_list_bind_uniform_set(p_list, p_cut->sets[p_pass], 0);
	rd->compute_list_set_push_constant(p_list, &p_cut->push, sizeof(PushConstant));
	rd->compute_list_dispatch_indirect(p_list, p_args, p_offset);
	rd->compute_list_add_barrier(p_list);
}

void Culler::update(Cut *p_cut, const uint8_t *p_data, RID p_render_target) {
	RenderingDevice *rd = RD::get_singleton();
	RendererRD::MeshStorage *mesh_storage = RendererRD::MeshStorage::get_singleton();
	const CutSettings &settings = p_cut->settings;

	if (settings.read_stats && p_cut->updated) {
		_read_stats(p_cut); // Of the frame before, whose late pass has run by now.
	}

	const uint64_t frame = RSG::rasterizer->get_frame_number();
	if (frame != upload_frame) {
		upload_frame = frame;
		uploaded = 0;
		free_abandoned_reads(false);
		_share_memory(); // Can replace buffers.
	}
	p_cut->last_share = share_count;

	memcpy(&p_cut->push, p_data, sizeof(PushConstant));
	p_cut->push.pool_capacity = p_cut->pool_triangles;
	p_cut->push.max_visible = get_visible_room(settings, p_cut->pool_triangles);
	p_cut->push.max_pool_capacity = settings.max_triangles;
	p_cut->push.max_max_visible = get_visible_room(settings, settings.max_triangles);
	p_cut->push.triangles_per_cluster = TRIANGLES_PER_CLUSTER;
	const bool occlusion = late_supported && p_render_target.is_valid() && (p_cut->push.flags & FLAG_OCCLUSION);
	if (!occlusion && (p_cut->push.flags & FLAG_CAMERA_GUESSED)) {
		p_render_target = RID(); // Only the late pass knows the camera that really draws.
		p_cut->push.flags = 0;
	}
	_set_target(p_cut, p_render_target);
	mesh_storage->multimesh_set_indirect_view(settings.multimesh, p_render_target, occlusion);
	p_cut->late = occlusion;
	p_cut->late_done = false;

	const bool ask = !p_cut->requests_pending;
	if (settings.pages.is_valid()) {
		_load_pages(p_cut);
	}
	const View *view = views.getptr(p_render_target);
	if (!_bind(p_cut, view != nullptr ? view->pyramid : RendererRD::TextureStorage::get_singleton()->texture_rd_get_default(RendererRD::TextureStorage::DEFAULT_RD_TEXTURE_BLACK))) {
		return;
	}
	if (occlusion && view->valid) {
		_update_occlusion(p_cut, *view, false);
	} else {
		p_cut->push.flags &= ~FLAG_OCCLUSION; // Nothing to test against yet.
	}

	rd->buffer_clear(p_cut->page_requests, 0, (REQUESTS_HEADER + (settings.pages.is_valid() ? settings.pages->page_count : 1)) * sizeof(uint32_t));
	rd->buffer_update(p_cut->view, 0, VIEW_SIZE, p_data + sizeof(PushConstant));
	rd->buffer_update(p_cut->instances, 0, settings.instance_count * INSTANCE_STRIDE * sizeof(float), p_data + HEADER_SIZE);
	if (settings.bone_count > 0) {
		rd->buffer_update(p_cut->poses, 0, sizeof(p_cut->pose_header), p_cut->pose_header);
		rd->buffer_update(p_cut->poses, sizeof(p_cut->pose_header), settings.instance_count * 4 * sizeof(float), p_data + HEADER_SIZE + settings.instance_count * INSTANCE_STRIDE * sizeof(float));
	}
	rd->buffer_clear(p_cut->counts, 0, settings.instance_count * COUNT_STRIDE);
	rd->buffer_clear(p_cut->visible, 0, VISIBLE_HEADER_SIZE);
	rd->buffer_clear(p_cut->work, 0, WORK_HEADER_SIZE);
	rd->buffer_clear(p_cut->budget, BUDGET_HEADER_SIZE, BUDGET_SIZE - BUDGET_HEADER_SIZE);

	RD::ComputeListID list = rd->compute_list_begin();
	_dispatch(list, p_cut, PASS_CHUNKS, Math::division_round_up(p_cut->push.chunk_count, 64u), settings.instance_count);
	_dispatch(list, p_cut, PASS_CHUNK_ARGS, 1, 1);
	_dispatch_indirect(list, p_cut, PASS_MEASURE, p_cut->work_args, 0);
	_dispatch(list, p_cut, PASS_BUDGET, 1, 1);
	_dispatch_indirect(list, p_cut, PASS_SELECT, p_cut->work_args, 0);
	_dispatch(list, p_cut, PASS_COMMANDS, Math::division_round_up(settings.instance_count, 64u), 1);
	_dispatch_indirect(list, p_cut, PASS_COPY, p_cut->visible_args, 0);
	rd->compute_list_end();
	p_cut->updated = true;

	if (ask) {
		// Arrives a few frames later, without waiting for the GPU.
		p_cut->requests_pending = rd->buffer_get_data_async(p_cut->page_requests, callable_mp_static(&Culler::_requests_arrived).bind(p_cut->id)) == OK;
		p_cut->pages_changed = false;
	}
}

void Culler::_requests_arrived(const Vector<uint8_t> &p_requests, uint64_t p_id) {
	if (singleton == nullptr) {
		return;
	}
	for (Cut *cut : singleton->cuts) {
		if (cut->id == p_id) {
			cut->arrived = p_requests;
			cut->requests_pending = false;
			return;
		}
	}
}

void Culler::_read_pages(void *p_read) {
	PageRead *read = reinterpret_cast<PageRead *>(p_read);
	LocalVector<uint32_t> numbers;
	for (const VirtualGeometryResidency::Load &load : read->loaded) {
		numbers.push_back(load.page);
	}
	read->bytes.resize(read->size);
	read->error = read->pages->read_pages(numbers, read->bytes.ptr());
	reading.sub(read->size); // Here, as a cut that is hidden doesn't look at it.
}

// Doesn't wait for it: other low priority tasks can be in front of it, and one of
// them may need the thread this is called from.
void Culler::abandon_read(PageRead *p_read) {
	if (p_read->task == WorkerThreadPool::INVALID_TASK_ID) {
		memdelete(p_read);
	} else {
		abandoned.push_back(p_read);
	}
}

void Culler::free_abandoned_reads(bool p_wait) {
	WorkerThreadPool *pool = WorkerThreadPool::get_singleton();
	for (uint32_t i = 0; i < abandoned.size();) {
		PageRead *read = abandoned[i];
		if (p_wait || pool->is_task_completed(read->task)) {
			pool->wait_for_task_completion(read->task);
			memdelete(read);
			abandoned.remove_at_unordered(i);
		} else {
			i++;
		}
	}
}

// Sends the pages that were read to the GPU. False if they aren't there yet.
bool Culler::_finish_read(Cut *p_cut) {
	PageRead *read = p_cut->read;
	if (read == nullptr) {
		return true;
	}
	if (!WorkerThreadPool::get_singleton()->is_task_completed(read->task) || (uploaded > 0 && uploaded + read->size > UPLOAD_LIMIT)) {
		return false;
	}
	WorkerThreadPool::get_singleton()->wait_for_task_completion(read->task);
	read->task = WorkerThreadPool::INVALID_TASK_ID;
	if (read->error != OK) {
		// Stay with the pages there are. Those that were to be dropped have lost their slots.
		p_cut->residency.cancel(read->loaded);
		_upload_pages(p_cut, read->dropped, LocalVector<VirtualGeometryResidency::Load>(), nullptr);
		p_cut->failed = true;
		p_cut->stats.settled.set();
		WARN_PRINT(vformat("Can't read more virtual geometry from \"%s\": what is drawn from it stays as detailed as it is.", read->pages->get_file_path()));
		memdelete(read);
		p_cut->read = nullptr;
		return true;
	}
	_upload_pages(p_cut, read->dropped, read->loaded, read->bytes.ptr());
	uploaded += read->size;
	memdelete(read);
	p_cut->read = nullptr;
	return true;
}

// False if there is no memory for it.
bool Culler::resize_pool(Cut *p_cut, uint32_t p_triangles) {
	RenderingDevice *rd = RD::get_singleton();
	const CutSettings &settings = p_cut->settings;
	const RID visible = rd->storage_buffer_create(VISIBLE_HEADER_SIZE + get_visible_room(settings, p_triangles) * VISIBLE_STRIDE);
	if (visible.is_null()) {
		return false;
	}
	if (!RendererRD::MeshStorage::get_singleton()->mesh_surface_replace_index_buffer(settings.mesh, 0, p_triangles * 3)) {
		rd->free_rid(visible);
		return false;
	}
	free_if_valid(p_cut->visible); // Frees the uniform sets too.
	p_cut->visible = visible;
	p_cut->pool_triangles = p_triangles;
	rd->buffer_clear(visible, 0, VISIBLE_HEADER_SIZE);
	p_cut->late = false; // A late pass that never ran would read the new list with the old limits.
	if (p_cut->updated) {
		// They are for the old pool, and a hidden cut doesn't get new ones.
		rd->buffer_clear(RS::get_singleton()->multimesh_get_command_buffer_rd_rid(settings.multimesh), 0, 3 * settings.instance_count * COMMAND_STRIDE);
		p_cut->updated = false;
	}
	return true;
}

// Room for triangles that follows the size of the cut, if there is memory for it.
uint32_t Culler::_pick_pool(Cut *p_cut) const {
	const CutSettings &settings = p_cut->settings;
	const uint32_t room = p_cut->pool_triangles;
	const uint64_t idle = share_count - p_cut->last_share;
	if (idle > 1) {
		return idle > POOL_IDLE_SHARES ? MIN(room, get_pool_room(settings, 0)) : room;
	}
	const uint32_t wanted = p_cut->wanted_triangles;
	if (room < settings.max_triangles && wanted > room - room / 8) {
		return get_pool_room(settings, wanted);
	}
	if (share_count - p_cut->most_since > POOL_IDLE_SHARES) {
		const uint32_t enough = get_pool_room(settings, p_cut->most_triangles);
		p_cut->most_triangles = wanted;
		p_cut->most_since = share_count;
		return enough < room / 2 ? enough : room;
	}
	return room;
}

// Makes the pools smaller if they and the pages that are wanted don't fit together.
// Returns the bytes the pools should have.
uint64_t Culler::_limit_pools(uint64_t p_limit, uint64_t p_page_bytes) {
	uint64_t all = 0;
	for (const Cut *cut : cuts) {
		all += cut->ready ? get_pool_size(cut->settings, cut->next_pool_triangles) : 0;
	}
	if (p_page_bytes <= p_limit && all <= p_limit - p_page_bytes) {
		return all;
	}
	// Then the sizes follow only from what is wanted, not from those of before, or cuts
	// would take room from each other in turns.
	uint64_t least = 0;
	uint64_t enough = 0;
	all = 0;
	for (Cut *cut : cuts) {
		if (!cut->ready) {
			continue;
		}
		const CutSettings &settings = cut->settings;
		const uint32_t wanted = share_count - cut->last_share > IDLE_SHARES ? 0 : cut->wanted_triangles;
		cut->next_pool_triangles = get_pool_room(settings, wanted);
		least += get_pool_size(settings, get_pool_room(settings, 0));
		enough += get_pool_size(settings, get_enough_pool_room(settings, wanted));
		all += get_pool_size(settings, cut->next_pool_triangles);
	}
	// The pages leave the pools half of the memory. If that isn't enough, the room to
	// spare goes first. Then all cuts lose the same part of their triangles, which makes
	// them coarser by about the same.
	const uint64_t limit = MAX(p_limit / 2, p_limit - MIN(p_page_bytes, p_limit));
	const bool fits = all <= limit;
	const bool enough_fits = enough <= limit;
	double part = 1.0;
	if (!fits) {
		const uint64_t from = enough_fits ? enough : least;
		const uint64_t to = enough_fits ? all : enough;
		part = to > from ? double(limit - MIN(from, limit)) / double(to - from) : 0.0;
	}
	all = 0;
	LocalVector<Pair<Cut *, uint32_t>> kept; // With more room than they should have.
	for (Cut *cut : cuts) {
		if (!cut->ready) {
			continue;
		}
		const CutSettings &settings = cut->settings;
		const uint32_t wanted = share_count - cut->last_share > IDLE_SHARES ? 0 : cut->wanted_triangles;
		const uint32_t room = cut->pool_triangles;
		uint32_t next = cut->next_pool_triangles;
		// Pools that nearly have the right size stay, as making new ones each frame isn't free.
		uint32_t smallest = get_enough_pool_room(settings, wanted);
		uint32_t largest = next + next / 3;
		if (!fits) {
			const uint32_t from = enough_fits ? smallest : get_pool_room(settings, 0);
			const uint32_t to = enough_fits ? next : smallest;
			next = from + uint32_t(double(to - MIN(from, to)) * part);
			smallest = next - next / 8;
			largest = next;
		}
		cut->next_pool_triangles = room >= smallest && room <= largest ? room : next;
		if (cut->next_pool_triangles > next) {
			kept.push_back({ cut, next });
		}
		all += get_pool_size(settings, cut->next_pool_triangles);
	}
	// Unless that takes room from the pages.
	for (uint32_t i = 0; i < kept.size() && all > limit; i++) {
		Cut *cut = kept[i].first;
		all -= get_pool_size(cut->settings, cut->next_pool_triangles);
		cut->next_pool_triangles = kept[i].second;
		all += get_pool_size(cut->settings, cut->next_pool_triangles);
	}
	return all;
}

// Divides the memory between all cuts: first what can't get smaller, then the pools,
// then the pages. Only between frames: a cut that was updated already has indices
// into the slots of before.
void Culler::_share_memory() {
	const uint64_t limit_mb = MAX(0, int(GLOBAL_GET_CACHED(int, "rendering/virtual_geometry/streaming/budget_mb")));
	uint64_t limit = limit_mb > 0 ? limit_mb * 1024 * 1024 : UINT64_MAX;
	share_count++;
	LocalVector<Cut *> sharing;
	LocalVector<VirtualGeometryBudget::Consumer> consumers;
	uint64_t used = 0;
	uint64_t table_bytes = 0;
	uint64_t other_bytes = 0;
	uint64_t least_bytes = 0; // Of pools and pages.
	uint64_t wanted_bytes = 0; // Of pages.
	for (const KeyValue<RID, View> &E : views) {
		other_bytes += uint64_t(E.value.pyramid_size.x) * E.value.pyramid_size.y * sizeof(float) * 4 / 3;
	}
	for (Cut *cut : cuts) {
		const CutSettings &settings = cut->settings;
		if (!cut->ready) {
			continue;
		}
		const bool arrived = !cut->arrived.is_empty();
		if (arrived) {
			cut->requests = cut->arrived;
			cut->arrived.clear();
			cut->requests_outdated = cut->pages_changed;
			cut->wanted_triangles = MIN(reinterpret_cast<const uint32_t *>(cut->requests.ptr())[0], settings.max_triangles);
			cut->most_triangles = MAX(cut->most_triangles, cut->wanted_triangles);
			cut->pool_grew = false;
		}
		table_bytes += cut->table_size;
		other_bytes += cut->other_size;
		least_bytes += get_pool_size(settings, get_pool_room(settings, 0));
		cut->next_pool_triangles = _pick_pool(cut);
		if (arrived && (settings.pages.is_null() || cut->failed)) {
			cut->stats.settled.set(); // No pages are on their way. The pool can still clear it.
		}
		if (settings.pages.is_null()) {
			continue;
		}
		if (arrived) {
			cut->wanted_count = cut->residency.count_wanted(reinterpret_cast<const uint32_t *>(cut->requests.ptr()) + REQUESTS_HEADER, cut->wanted);
		}
		VirtualGeometryBudget::Consumer consumer;
		consumer.page_size = settings.pages->get_page_size();
		consumer.min_slots = settings.min_slot_count;
		// Without its file, a cut has no use for more than it has.
		consumer.max_slots = cut->failed ? MAX(settings.min_slot_count, cut->residency.get_loaded_count()) : settings.max_slot_count;
		consumer.always_loaded = settings.pages->root_page_count;
		if (share_count - cut->last_share <= IDLE_SHARES && !cut->wanted.is_empty()) {
			consumer.wanted = &cut->wanted;
			consumer.wanted_count = cut->wanted_count;
		}
		used += uint64_t(settings.slot_count) * consumer.page_size;
		least_bytes += uint64_t(consumer.min_slots) * consumer.page_size;
		wanted_bytes += uint64_t(CLAMP(consumer.always_loaded + consumer.wanted_count, consumer.min_slots, consumer.max_slots)) * consumer.page_size;
		sharing.push_back(cut);
		consumers.push_back(consumer);
	}
	if (limit_mb > 0) {
		const uint64_t fixed = table_bytes + other_bytes;
		if (fixed + least_bytes > limit / 2) {
			WARN_PRINT_ONCE(vformat("All VirtualMultiMeshInstance3D nodes together always need %d MiB: %d for cluster tables, %d for meshes that are not streamed and buffers, and %d for the coarsest detail. That leaves little of the %d MiB in \"rendering/virtual_geometry/streaming/budget_mb\" for more detail. Raise it, stream the meshes from files, or draw copies of a mesh with one node.", (fixed + least_bytes) / (1024 * 1024), table_bytes / (1024 * 1024), other_bytes / (1024 * 1024), least_bytes / (1024 * 1024), limit_mb));
		}
		// Better a little over the limit than to draw everything at its coarsest.
		limit = MAX(limit - MIN(fixed, limit), limit / 8);
	}

	uint64_t pool_bytes = 0; // As they are now.
	const uint64_t next_pool_bytes = _limit_pools(limit, wanted_bytes);
	for (Cut *cut : cuts) {
		if (!cut->ready) {
			continue;
		}
		if (cut->next_pool_triangles < cut->pool_triangles) {
			resize_pool(cut, cut->next_pool_triangles);
			if (share_count - cut->last_share > 1) {
				cut->stats.settled.clear(); // When it is seen again, it knows what it wanted.
			}
		}
		pool_bytes += get_pool_size(cut->settings, cut->pool_triangles);
	}

	const uint64_t page_limit = limit - MIN(MAX(next_pool_bytes, pool_bytes), limit);
	VirtualGeometryBudget::share(consumers, page_limit);

	// Memory nobody else needs stays where it is, as a view often comes back.
	uint64_t missing = 0;
	for (uint32_t i = 0; i < sharing.size(); i++) {
		missing += uint64_t(consumers[i].slots - MIN(consumers[i].slots, sharing[i]->settings.slot_count)) * consumers[i].page_size;
	}
	bool waiting = false; // For a cut that can't give up its memory yet.
	for (const bool exact : { false, true }) {
		if (exact && used <= page_limit && missing - MIN(missing, page_limit - used) <= page_limit / 32) {
			break; // A few pages too many here and there are not worth the copies.
		}
		for (uint32_t i = 0; i < sharing.size() && used > page_limit - MIN(missing, page_limit); i++) {
			const uint32_t slots = consumers[i].slots;
			const uint32_t before = sharing[i]->settings.slot_count;
			if (before <= slots + (exact ? 0 : MAX(slots / 16, 2u))) {
				continue;
			}
			if (_remove_slots(sharing[i], slots)) {
				used -= uint64_t(before - slots) * consumers[i].page_size;
			} else if (sharing[i]->read != nullptr) {
				waiting = true;
			}
		}
	}

	for (Cut *cut : cuts) {
		if (!cut->ready || cut->next_pool_triangles <= cut->pool_triangles) {
			continue;
		}
		CutSettings &settings = cut->settings;
		const uint64_t before = get_pool_size(settings, cut->pool_triangles);
		const uint64_t added = get_pool_size(settings, cut->next_pool_triangles) - before;
		if (added > limit - MIN(used + pool_bytes, limit)) {
			if (waiting) {
				cut->pool_grew = true;
				cut->stats.settled.clear();
			}
			continue;
		}
		if (resize_pool(cut, cut->next_pool_triangles)) {
			pool_bytes += added;
			cut->pool_grew = true;
			cut->stats.settled.clear();
		} else {
			settings.max_visible = get_visible_room(settings, cut->pool_triangles); // Make do with this.
			settings.max_triangles = cut->pool_triangles;
		}
	}

	for (uint32_t i = 0; i < sharing.size(); i++) {
		Cut *cut = sharing[i];
		CutSettings &settings = cut->settings;
		const uint32_t page_size = consumers[i].page_size;
		cut->waiting = false;
		if (consumers[i].slots <= settings.slot_count) {
			continue;
		}
		const uint64_t room = (page_limit - MIN(used, page_limit)) / page_size;
		const uint32_t needed = consumers[i].slots - settings.slot_count;
		missing -= uint64_t(needed) * page_size;
		if (needed > room) {
			cut->waiting = waiting;
		}
		if (room == 0) {
			continue;
		}
		// In large steps if there is room, as the pages there are have to be copied each time.
		const uint64_t spare = (page_limit - MIN(used + missing, page_limit)) / page_size;
		const uint32_t step = MIN(uint64_t(settings.slot_count / 2), spare);
		const uint32_t added = MIN(uint64_t(MIN(MAX(needed, step), consumers[i].max_slots - settings.slot_count)), room);
		if (add_slots(cut, settings.slot_count + added)) {
			used += uint64_t(added) * page_size;
		} else {
			settings.max_slot_count = settings.slot_count; // Make do with these.
		}
	}
	memory_usage.pages.set(used);
	memory_usage.tables.set(table_bytes);
	memory_usage.pools.set(pool_bytes);
	memory_usage.other.set(other_bytes);
}

void Culler::_load_pages(Cut *p_cut) {
	const uint32_t page_size = p_cut->settings.pages->get_page_size();
	if (!_finish_read(p_cut)) {
		return;
	}
	if (p_cut->requests.is_empty() || p_cut->failed) {
		return; // Nothing new.
	}
	const uint32_t *priorities = reinterpret_cast<const uint32_t *>(p_cut->requests.ptr()) + REQUESTS_HEADER;
	// A cut that comes too late keeps its requests.
	const bool in_file = p_cut->settings.pages->is_in_file();
	const uint32_t limit = in_file ? READ_LIMIT : UPLOAD_LIMIT;
	const uint32_t used = in_file ? reading.get() : uploaded;
	uint32_t max_loads = MIN(limit - MIN(used, limit), UPLOAD_LIMIT) / page_size;
	if (used == 0) {
		max_loads = MAX(max_loads, 1u);
	}
	if (max_loads == 0) {
		return;
	}
	LocalVector<uint32_t> dropped;
	LocalVector<VirtualGeometryResidency::Load> loaded;
	p_cut->residency.update(priorities, max_loads, dropped, loaded);
	p_cut->requests.clear();
	// The cut gets larger with every page, so the pool fits only if it did with all of them.
	p_cut->stats.settled.set_to(loaded.is_empty() && !p_cut->waiting && !p_cut->pool_grew && !p_cut->requests_outdated);
	if (loaded.is_empty()) {
		return; // Then none are dropped either.
	}
	if (!in_file) {
		_upload_pages(p_cut, dropped, loaded, nullptr);
		uploaded += loaded.size() * page_size;
		return;
	}
	PageRead *read = memnew(PageRead);
	read->pages = p_cut->settings.pages;
	read->dropped = dropped;
	read->loaded = loaded;
	read->size = loaded.size() * page_size;
	reading.add(read->size);
	read->task = WorkerThreadPool::get_singleton()->add_native_task(&Culler::_read_pages, read, false, "Read virtual geometry pages");
	p_cut->read = read;
}

// p_bytes holds the pages in the order of p_loaded; null if they are in memory.
void Culler::_upload_pages(Cut *p_cut, const LocalVector<uint32_t> &p_dropped, const LocalVector<VirtualGeometryResidency::Load> &p_loaded, const uint8_t *p_bytes) {
	RenderingDevice *rd = RD::get_singleton();
	const VirtualGeometryPages &pages = *p_cut->settings.pages.ptr();
	const PageBuffers to(p_cut);
	p_cut->pages_changed = true;
	p_cut->requests_outdated = true;
	const uint32_t none = 0;
	for (uint32_t page : p_dropped) {
		rd->buffer_update(p_cut->page_slots, page * sizeof(uint32_t), sizeof(none), &none);
	}
	for (uint32_t i = 0; i < p_loaded.size(); i++) {
		const VirtualGeometryResidency::Load &load = p_loaded[i];
		const uint8_t *from = p_bytes != nullptr ? p_bytes + uint64_t(i) * pages.get_page_size() : pages.get_page(load.page);
		for (const PageBuffers::Part &part : to.parts) {
			if (part.size > 0) {
				rd->buffer_update(part.buffer, part.offset + load.slot * part.size, part.size, from);
				from += part.size;
			}
		}
		const uint32_t slot = load.slot + 1;
		rd->buffer_update(p_cut->page_slots, load.page * sizeof(uint32_t), sizeof(slot), &slot);
	}
	p_cut->stats.loaded_pages.set(p_cut->residency.get_loaded_count());
}

// False if there is no memory for them.
bool Culler::add_slots(Cut *p_cut, uint32_t p_slot_count) {
	RenderingDevice *rd = RD::get_singleton();
	CutSettings &settings = p_cut->settings;
	const VirtualGeometryPages &pages = *settings.pages.ptr();
	const uint32_t index_size = pages.page_indices * sizeof(uint16_t);
	RID indices = rd->storage_buffer_create(p_slot_count * index_size);
	RID skin = p_cut->skin.is_valid() ? rd->storage_buffer_create(get_skin_size(p_cut, p_slot_count)) : RID();
	if (indices.is_null() || (p_cut->skin.is_valid() && skin.is_null()) || !RendererRD::MeshStorage::get_singleton()->mesh_surface_resize_vertices(settings.mesh, 0, p_slot_count * pages.page_vertices)) {
		free_if_valid(indices);
		free_if_valid(skin);
		return false;
	}
	if (skin.is_valid()) {
		replace_skin(p_cut, skin, settings.slot_count);
	}
	rd->buffer_copy(p_cut->indices, indices, 0, 0, settings.slot_count * index_size);
	rd->free_rid(p_cut->indices); // Frees the uniform sets too.
	p_cut->indices = indices;
	p_cut->residency.add_slots(p_slot_count - settings.slot_count);
	settings.slot_count = p_slot_count;
	p_cut->stats.slots.set(p_slot_count);
	return true;
}

// Down to p_slot_count, which keeps the most wanted pages. False if it can't be done now.
bool Culler::_remove_slots(Cut *p_cut, uint32_t p_slot_count) {
	if (!_finish_read(p_cut)) {
		return false; // The pages on their way have slots already.
	}
	RenderingDevice *rd = RD::get_singleton();
	CutSettings &settings = p_cut->settings;
	const VirtualGeometryPages &pages = *settings.pages.ptr();
	const uint32_t index_size = pages.page_indices * sizeof(uint16_t);
	const uint32_t page_size = pages.get_page_size();
	RID indices = rd->storage_buffer_create(p_slot_count * index_size);
	// Pages that move go through another buffer, as one can't be copied to itself.
	RID between = rd->storage_buffer_create((settings.slot_count - p_slot_count) * page_size);
	RID skin = p_cut->skin.is_valid() ? rd->storage_buffer_create(get_skin_size(p_cut, p_slot_count)) : RID();
	if (indices.is_null() || between.is_null() || (p_cut->skin.is_valid() && skin.is_null())) {
		free_if_valid(indices);
		free_if_valid(skin);
		free_if_valid(between);
		return false;
	}
	LocalVector<uint32_t> dropped;
	LocalVector<VirtualGeometryResidency::Move> moved;
	p_cut->residency.remove_slots(settings.slot_count - p_slot_count, dropped, moved);
	const uint32_t none = 0;
	for (uint32_t page : dropped) {
		rd->buffer_update(p_cut->page_slots, page * sizeof(uint32_t), sizeof(none), &none);
	}
	if (!moved.is_empty()) {
		const PageBuffers in(p_cut);
		for (const bool there : { true, false }) {
			uint32_t at = 0;
			for (const VirtualGeometryResidency::Move &move : moved) {
				for (const PageBuffers::Part &part : in.parts) {
					if (part.size > 0) {
						if (there) {
							rd->buffer_copy(part.buffer, between, part.offset + move.from * part.size, at, part.size);
						} else {
							rd->buffer_copy(between, part.buffer, at, part.offset + move.to * part.size, part.size);
						}
						at += part.size;
					}
				}
			}
		}
		for (const VirtualGeometryResidency::Move &move : moved) {
			const uint32_t slot = move.to + 1;
			rd->buffer_update(p_cut->page_slots, move.page * sizeof(uint32_t), sizeof(slot), &slot);
		}
	}
	rd->free_rid(between);
	p_cut->stats.loaded_pages.set(p_cut->residency.get_loaded_count());
	if (!RendererRD::MeshStorage::get_singleton()->mesh_surface_resize_vertices(settings.mesh, 0, p_slot_count * pages.page_vertices)) {
		rd->free_rid(indices);
		free_if_valid(skin);
		p_cut->residency.add_slots(settings.slot_count - p_slot_count); // They are still there.
		return false;
	}
	if (skin.is_valid()) {
		replace_skin(p_cut, skin, p_slot_count);
	}
	rd->buffer_copy(p_cut->indices, indices, 0, 0, p_slot_count * index_size);
	rd->free_rid(p_cut->indices); // Frees the uniform sets too.
	p_cut->indices = indices;
	settings.slot_count = p_slot_count;
	p_cut->stats.slots.set(p_slot_count);
	return true;
}

// Goes on with the pages another cut of the same mesh has loaded, or a change to
// the node would show for a while.
void Culler::take_over_pages(Cut *p_cut, const Cut *p_previous) {
	RenderingDevice *rd = RD::get_singleton();
	const uint32_t slot_count = MIN(p_previous->settings.slot_count, p_cut->settings.max_slot_count);
	if (slot_count > p_cut->settings.slot_count) {
		add_slots(p_cut, slot_count);
	}
	LocalVector<uint32_t> priorities;
	p_cut->wanted = p_previous->wanted; // Or they would be given up before the first requests arrive.
	p_cut->wanted_count = p_previous->wanted_count;
	p_cut->last_share = p_previous->last_share;
	for (uint32_t i = 0; i < p_cut->settings.pages->page_count; i++) {
		priorities.push_back(p_previous->residency.is_loaded(i) ? 1 : 0);
	}
	if (p_previous->read != nullptr) {
		for (const VirtualGeometryResidency::Load &load : p_previous->read->loaded) {
			priorities[load.page] = 0; // Not there yet.
		}
	}
	LocalVector<uint32_t> dropped;
	LocalVector<VirtualGeometryResidency::Load> loaded;
	p_cut->residency.update(priorities.ptr(), priorities.size(), dropped, loaded);
	const PageBuffers from(p_previous);
	const PageBuffers to(p_cut);
	for (const VirtualGeometryResidency::Load &load : loaded) {
		const uint32_t from_slot = p_previous->residency.get_slot(load.page);
		for (uint32_t i = 0; i < PageBuffers::PART_MAX; i++) {
			const uint32_t size = to.parts[i].size;
			if (size > 0) {
				rd->buffer_copy(from.parts[i].buffer, to.parts[i].buffer, from.parts[i].offset + from_slot * size, to.parts[i].offset + load.slot * size, size);
			}
		}
		const uint32_t slot = load.slot + 1;
		rd->buffer_update(p_cut->page_slots, load.page * sizeof(uint32_t), sizeof(slot), &slot);
	}
	p_cut->stats.loaded_pages.set(p_cut->residency.get_loaded_count());
}

bool Culler::has_late_view(RID p_render_target) const {
	for (const Cut *cut : cuts) {
		if (cut->late && !cut->late_done && cut->render_target == p_render_target) {
			return true;
		}
	}
	return false;
}

void Culler::cull_late(RID p_render_target, RID p_depth, RD::TextureSamples p_samples, const Size2i &p_size, const Projection &p_projection, const Transform3D &p_camera) {
	View *view = views.getptr(p_render_target);
	ERR_FAIL_NULL(view);
	_resize_pyramid(*view, p_size);
	_build_pyramid(*view, p_depth, p_samples);
	view->valid = true;
	view->projection = p_projection;
	view->camera = p_camera;

	RenderingDevice *rd = RD::get_singleton();
	for (Cut *cut : cuts) {
		if (!cut->late || cut->late_done || cut->render_target != p_render_target || !_bind(cut, view->pyramid)) {
			continue;
		}
		_update_occlusion(cut, *view, true);
		cut->push.late = 1;
		RD::ComputeListID list = rd->compute_list_begin();
		_dispatch_indirect(list, cut, PASS_LATE, cut->visible_args, LATE_ARGS_OFFSET);
		_dispatch(list, cut, PASS_LATE_COMMANDS, Math::division_round_up(cut->settings.instance_count, 64u), 1);
		_dispatch_indirect(list, cut, PASS_COPY, cut->visible_args, 0);
		rd->compute_list_end();
		cut->late_done = true;
	}
}

void Culler::_read_stats(Cut *p_cut) const {
	RenderingDevice *rd = RD::get_singleton();
	const Vector<uint8_t> budget = rd->buffer_get_data(p_cut->budget, 0, sizeof(float));
	const Vector<uint8_t> visible = rd->buffer_get_data(p_cut->visible, 0, sizeof(uint32_t));
	const Vector<uint8_t> counts = rd->buffer_get_data(p_cut->counts, 0, p_cut->settings.instance_count * COUNT_STRIDE);
	const uint32_t *count = reinterpret_cast<const uint32_t *>(counts.ptr());
	uint64_t cut_triangles = 0;
	uint64_t drawn = 0;
	for (uint32_t i = 0; i < p_cut->settings.instance_count; i++, count += 4) {
		const uint32_t early = count[0];
		const uint32_t rejected = count[1];
		cut_triangles += early + rejected;
		if (p_cut->late) {
			drawn += early + (p_cut->late_done ? count[2] : rejected);
		} else {
			drawn += p_cut->render_target.is_valid() ? early : early + rejected;
		}
	}
	p_cut->stats.triangles.set(uint32_t(drawn));
	p_cut->stats.cut_triangles.set(uint32_t(cut_triangles));
	p_cut->stats.clusters.set(MIN(*reinterpret_cast<const uint32_t *>(visible.ptr()), p_cut->push.max_visible));
	p_cut->stats.error_bits.set(*reinterpret_cast<const uint32_t *>(budget.ptr()));
}

} // namespace

#endif // VIRTUAL_GEOMETRY_GPU_ENABLED

Cut *cut_create(const CutSettings &p_settings) {
	Cut *cut = memnew(Cut);
	cut->settings = p_settings;
	return cut;
}

const MemoryUsage &get_memory_usage() {
	return memory_usage;
}

const Stats &cut_get_stats(const Cut *p_cut) {
	return p_cut->stats;
}

void cut_init(uint64_t p_cut, uint64_t p_previous, const PackedByteArray &p_groups, const PackedInt32Array &p_clusters, const PackedFloat32Array &p_spheres, const PackedFloat32Array &p_chunks, const PackedInt32Array &p_indices) {
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	Cut *cut = reinterpret_cast<Cut *>(p_cut);
	RenderingDevice *rd = RD::get_singleton();
	if (rd == nullptr || Culler::acquire(cut) == nullptr) {
		cut->stats.settled.set(); // There won't be more.
		return;
	}
	const CutSettings &settings = cut->settings;
	const Cut *previous = reinterpret_cast<const Cut *>(p_previous);
	if (previous != nullptr && !previous->ready) {
		previous = nullptr;
	}
	if (previous != nullptr) {
		cut->wanted_triangles = previous->wanted_triangles; // Or a change to the node would show for a while.
		cut->most_triangles = previous->wanted_triangles;
	}
	if (!Culler::resize_pool(cut, get_pool_room(settings, cut->wanted_triangles)) && !Culler::resize_pool(cut, get_pool_room(settings, 0))) {
		Culler::singleton->release(cut);
		cut->stats.settled.set();
		ERR_FAIL_MSG("Not enough video memory for the triangles of a VirtualMultiMeshInstance3D: it is not drawn.");
	}
	const uint32_t max_chunks = p_chunks.size() / CHUNK_STRIDE * settings.instance_count;
	cut->groups = storage_from(p_groups);
	cut->clusters = storage_from(p_clusters);
	cut->spheres = storage_from(p_spheres);
	cut->chunks = storage_from(p_chunks);
	const VirtualGeometryPages *pages = settings.pages.ptr();
	const uint32_t page_count = pages != nullptr ? pages->page_count : 1;
	cut->page_slots = rd->storage_buffer_create(page_count * sizeof(uint32_t));
	cut->page_requests = rd->storage_buffer_create((REQUESTS_HEADER + page_count) * sizeof(uint32_t));
	rd->buffer_clear(cut->page_slots, 0, page_count * sizeof(uint32_t));
	if (pages != nullptr) {
		const uint32_t index_size = pages->page_indices * sizeof(uint16_t);
		cut->indices = rd->storage_buffer_create(settings.slot_count * index_size);
		LocalVector<uint32_t> slots; // The roots are in the mesh from the start.
		for (uint32_t i = 0; i < pages->root_page_count; i++) {
			rd->buffer_update(cut->indices, i * index_size, index_size, pages->get_root_indices(i));
			slots.push_back(i + 1);
		}
		rd->buffer_update(cut->page_slots, 0, slots.size() * sizeof(uint32_t), slots.ptr());
		cut->residency.setup(page_count, pages->root_page_count, settings.slot_count, pages->needs, pages->needs_offset);
		cut->stats.loaded_pages.set(pages->root_page_count);
		cut->stats.slots.set(settings.slot_count);
	} else {
		cut->indices = storage_from(p_indices);
	}
	cut->instances = rd->storage_buffer_create(settings.instance_count * INSTANCE_STRIDE * sizeof(float));
	cut->counts = rd->storage_buffer_create(settings.instance_count * COUNT_STRIDE);
	cut->visible_args = rd->storage_buffer_create(6 * sizeof(uint32_t), Span<uint8_t>(), RD::STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT);
	cut->work = rd->storage_buffer_create(WORK_HEADER_SIZE + max_chunks * 2 * sizeof(uint32_t));
	cut->work_args = rd->storage_buffer_create(3 * sizeof(uint32_t), Span<uint8_t>(), RD::STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT);
	cut->view = rd->uniform_buffer_create(VIEW_SIZE);
	cut->occlusion = rd->uniform_buffer_create(sizeof(OcclusionData));
	cut->budget = rd->storage_buffer_create(BUDGET_SIZE);
	rd->buffer_clear(cut->budget, 0, BUDGET_SIZE);

	cut->table_size = uint64_t(p_groups.size()) + uint64_t(p_clusters.size() + p_spheres.size() + p_chunks.size()) * sizeof(uint32_t);
	// The multimesh has a transform and three draws for each instance.
	const uint64_t instance_size = (INSTANCE_STRIDE + 12) * sizeof(float) + COUNT_STRIDE + 3 * COMMAND_STRIDE;
	cut->other_size = settings.mesh_size + settings.instance_count * instance_size + uint64_t(page_count) * 2 * sizeof(uint32_t) + uint64_t(max_chunks) * 2 * sizeof(uint32_t) + VIEW_SIZE + sizeof(OcclusionData) + BUDGET_SIZE;
	cut->ready = true;
#endif
}

void cut_init_skin(uint64_t p_cut, const PackedByteArray &p_vertex_skin, const PackedInt32Array &p_cluster_skin, uint32_t p_first_chunk) {
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	Cut *cut = reinterpret_cast<Cut *>(p_cut);
	if (!cut->ready) {
		return;
	}
	RenderingDevice *rd = RD::get_singleton();
	const CutSettings &settings = cut->settings;
	cut->cluster_skin = storage_from(p_cluster_skin);
	cut->poses = rd->storage_buffer_create(sizeof(cut->pose_header) + settings.instance_count * 4 * sizeof(float));
	cut->poses_size = 2 * settings.instance_count * settings.pose_stride * 4 * sizeof(float);
	cut->skin = rd->storage_buffer_create(cut->poses_size + p_vertex_skin.size());
	if (cut->skin.is_null() || cut->poses.is_null() || cut->cluster_skin.is_null()) {
		free_if_valid(cut->skin);
		cut->skin = RID();
		cut->stats.settled.set(); // Nothing more to wait for.
		ERR_FAIL_MSG("Not enough video memory for the poses of a VirtualMultiMeshInstance3D: it is not drawn.");
	}
	cut->table_size += uint64_t(p_cluster_skin.size()) * sizeof(uint32_t);
	// With streaming, the vertices count as part of the pages.
	cut->other_size += (settings.pages.is_valid() ? 0 : p_vertex_skin.size()) + cut->poses_size + uint64_t(settings.instance_count) * 4 * sizeof(float);
	rd->buffer_update(cut->skin, cut->poses_size, p_vertex_skin.size(), p_vertex_skin.ptr());
	cut->pose_header[1] = settings.pose_stride;
	cut->pose_header[2] = settings.bone_count;
	cut->pose_header[3] = p_first_chunk;
	RendererRD::MeshStorage::get_singleton()->multimesh_set_skin_buffer(settings.multimesh, cut->skin);
#endif
}

void cut_take_over_pages(uint64_t p_cut, uint64_t p_previous) {
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	Cut *cut = reinterpret_cast<Cut *>(p_cut);
	const Cut *previous = reinterpret_cast<const Cut *>(p_previous);
	// The bones and weights are only there if the poses were drawn before too.
	if (cut->ready && previous->ready && previous->settings.pages == cut->settings.pages && previous->skin.is_valid() == cut->skin.is_valid()) {
		Culler::take_over_pages(cut, previous);
	}
#endif
}

void cut_set_poses(uint64_t p_cut, const PackedFloat32Array &p_poses, uint32_t p_set) {
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	Cut *cut = reinterpret_cast<Cut *>(p_cut);
	if (!cut->ready || cut->skin.is_null()) {
		return;
	}
	const uint32_t size = p_poses.size() * sizeof(float);
	const uint32_t offset = p_set * size;
	RD::get_singleton()->buffer_update(cut->skin, offset, size, p_poses.ptr());
	cut->pose_header[0] = offset / (4 * sizeof(float));
#endif
}

void cut_update(uint64_t p_cut, const PackedByteArray &p_frame_data, const Vector3 &p_eye, RID p_viewport) {
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	Cut *cut = reinterpret_cast<Cut *>(p_cut);
	if (!cut->ready) {
		return;
	}
	if (cut->settings.bone_count > 0 && cut->skin.is_null()) {
		return; // There was no memory for it.
	}
	ERR_FAIL_COND(uint32_t(p_frame_data.size()) != HEADER_SIZE + cut->settings.instance_count * (INSTANCE_STRIDE + (cut->settings.bone_count > 0 ? 4 : 0)) * sizeof(float));
	cut->eye = p_eye;
	const RID render_target = p_viewport.is_valid() ? RS::get_singleton()->viewport_get_render_target(p_viewport) : RID();
	Culler::singleton->update(cut, p_frame_data.ptr(), render_target);
#endif
}

void cut_free(uint64_t p_cut) {
	Cut *cut = reinterpret_cast<Cut *>(p_cut);
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	if (cut->ready) {
		for (RID &set : cut->sets) {
			if (set.is_valid() && RD::get_singleton()->uniform_set_is_valid(set)) {
				RD::get_singleton()->free_rid(set);
			}
		}
		for (RID *buffer : { &cut->groups, &cut->clusters, &cut->spheres, &cut->chunks, &cut->indices, &cut->instances, &cut->counts, &cut->visible, &cut->visible_args, &cut->work, &cut->work_args, &cut->view, &cut->occlusion, &cut->budget, &cut->page_slots, &cut->page_requests, &cut->skin, &cut->poses, &cut->cluster_skin }) {
			free_if_valid(*buffer);
		}
		if (cut->read != nullptr) {
			Culler::abandon_read(cut->read);
		}
		Culler::singleton->release(cut);
	}
#endif
	memdelete(cut);
}

void finish_reads() {
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	Culler::free_abandoned_reads(true);
#endif
}

Tables build_tables(const PackedFloat32Array &p_lod, const PackedInt32Array &p_ranges, const PackedFloat32Array &p_cull, const VirtualGeometryPages *p_pages, bool p_skinned) {
	const uint32_t cluster_count = p_lod.size() / VirtualMesh::LOD_STRIDE;
	Tables tables;
	tables.clusters.resize(cluster_count * CLUSTER_STRIDE);
	tables.spheres.resize(cluster_count * 4);
	int32_t *w = tables.clusters.ptrw();
	float *spheres = tables.spheres.ptrw();
	const float *lod = p_lod.ptr();
	const int32_t *ranges = p_ranges.ptr();
	const float *cull = p_cull.ptr();
	LocalVector<Group> groups;
	HashMap<Group, uint32_t> numbers;
	for (uint32_t c = 0; c < cluster_count; c++) {
		for (uint32_t i = 0; i < 2; i++) { // The group it replaces, then its own.
			const float *from = lod + c * VirtualMesh::LOD_STRIDE + i * 5;
			Group group;
			group.error = from[4];
			if ((group.error > 0.0f || p_skinned) && group.error < FLT_MAX) { // Else it is the same from anywhere.
				memcpy(group.sphere, from, sizeof(group.sphere));
			}
			if (p_pages != nullptr) {
				group.page = i == 0 ? p_pages->cluster_pages[c].child_page : p_pages->cluster_pages[c].page;
			}
			// Mostly the same as for the cluster before.
			if (c > 0 && groups[w[(c - 1) * CLUSTER_STRIDE + i]] == group) {
				w[c * CLUSTER_STRIDE + i] = w[(c - 1) * CLUSTER_STRIDE + i];
				continue;
			}
			HashMap<Group, uint32_t>::Iterator known = numbers.find(group);
			if (!known) {
				known = numbers.insert(group, groups.size());
				groups.push_back(group);
			}
			w[c * CLUSTER_STRIDE + i] = known->value;
		}
		w[c * CLUSTER_STRIDE + 2] = ranges[c * VirtualMesh::RANGE_STRIDE];
		w[c * CLUSTER_STRIDE + 3] = ranges[c * VirtualMesh::RANGE_STRIDE + 1];
		memcpy(spheres + c * 4, cull + c * VirtualMesh::CULL_STRIDE, 4 * sizeof(float));
	}
	tables.groups.resize(groups.size() * sizeof(Group));
	memcpy(tables.groups.ptrw(), groups.ptr(), tables.groups.size());
	tables.chunks = build_chunks(p_lod);
	return tables;
}

#ifdef TOOLS_ENABLED
void begin_export() {
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	if (RD::get_singleton() != nullptr && export_shaders == nullptr) {
		export_shaders = memnew(Shaders);
	}
#endif
}

void end_export() {
#ifdef VIRTUAL_GEOMETRY_GPU_ENABLED
	if (export_shaders != nullptr) {
		memdelete(export_shaders);
		export_shaders = nullptr;
	}
#endif
}
#endif // TOOLS_ENABLED

PackedFloat32Array build_chunks(const PackedFloat32Array &p_lod) {
	const uint32_t cluster_count = p_lod.size() / VirtualMesh::LOD_STRIDE;
	const uint32_t chunk_count = Math::division_round_up(cluster_count, CHUNK_SIZE);
	PackedFloat32Array chunks;
	chunks.resize_initialized(chunk_count * CHUNK_STRIDE);
	float *w = chunks.ptrw();
	const float *lod = p_lod.ptr();
	for (uint32_t i = 0; i < chunk_count; i++) {
		const uint32_t from = i * CHUNK_SIZE;
		const uint32_t to = MIN(from + CHUNK_SIZE, cluster_count);
		AABB box;
		float error = 0.0f;
		bool any = false;
		for (uint32_t c = from; c < to; c++) {
			const float *parent = lod + c * VirtualMesh::LOD_STRIDE + 5;
			error = MAX(error, parent[4]);
			if (parent[4] >= FLT_MAX) {
				continue; // No parent: the chunk is never skipped.
			}
			const Vector3 center(parent[0], parent[1], parent[2]);
			const Vector3 extent = Vector3(1, 1, 1) * parent[3];
			const AABB sphere(center - extent, extent * 2.0f);
			box = any ? box.merge(sphere) : sphere;
			any = true;
		}
		const Vector3 center = box.get_center();
		float radius = 0.0f;
		for (uint32_t c = from; c < to; c++) {
			const float *parent = lod + c * VirtualMesh::LOD_STRIDE + 5;
			if (parent[4] < FLT_MAX) {
				radius = MAX(radius, float(center.distance_to(Vector3(parent[0], parent[1], parent[2]))) + parent[3]);
			}
		}
		// A little more than exact, so rounding on the GPU can't skip a needed cluster.
		float *o = w + i * CHUNK_STRIDE;
		o[0] = center.x;
		o[1] = center.y;
		o[2] = center.z;
		o[3] = radius * 1.0001f;
		o[4] = error >= FLT_MAX ? FLT_MAX : error * 1.0001f;
	}
	return chunks;
}

SkinTables build_skin_tables(const PackedInt32Array &p_skin, uint32_t p_cluster_count) {
	const uint32_t chunk_count = Math::division_round_up(p_cluster_count, CHUNK_SIZE);
	SkinTables tables;
	tables.first_chunk = p_skin.size();
	tables.clusters = p_skin;
	tables.clusters.resize_initialized(p_skin.size() + chunk_count * 3);
	const int32_t *skin = p_skin.ptr();
	for (uint32_t i = 0; i < chunk_count; i++) {
		HashSet<int32_t> bones;
		HashMap<int32_t, float> pairs; // The largest bend of each.
		for (uint32_t c = i * CHUNK_SIZE; c < MIN((i + 1) * CHUNK_SIZE, p_cluster_count); c++) {
			const int32_t *parent = skin + c * VirtualMesh::SKIN_STRIDE + 3;
			const int32_t *list = skin + parent[0];
			for (int32_t k = 0; k < parent[1]; k++) {
				bones.insert(list[k]);
			}
			list += parent[1];
			for (int32_t k = 0; k < parent[2]; k++) {
				float &largest = pairs[list[k]];
				largest = MAX(largest, VirtualGeometryBuilder::bits_to_float(list[parent[2] + k]));
			}
		}
		const uint32_t at = tables.first_chunk + i * 3;
		tables.clusters.set(at, tables.clusters.size());
		tables.clusters.set(at + 1, bones.size());
		tables.clusters.set(at + 2, pairs.size());
		for (int32_t bone : bones) {
			tables.clusters.push_back(bone);
		}
		for (const KeyValue<int32_t, float> &E : pairs) {
			tables.clusters.push_back(E.key);
		}
		for (const KeyValue<int32_t, float> &E : pairs) {
			tables.clusters.push_back(VirtualGeometryBuilder::float_to_bits(E.value * 1.0001f)); // As in build_chunks().
		}
	}
	return tables;
}

PackedByteArray build_vertex_skin(const PackedInt32Array &p_bones, const PackedFloat32Array &p_weights) {
	PackedByteArray skin;
	skin.resize(p_bones.size() * 2 * sizeof(uint16_t));
	uint16_t *w = reinterpret_cast<uint16_t *>(skin.ptrw());
	for (int i = 0; i < p_bones.size(); i += 4, w += 8) {
		for (int k = 0; k < 4; k++) {
			// Rounded as in the surface of a skinned mesh, so both look the same.
			w[k] = uint16_t(p_bones[i + k]);
			w[4 + k] = uint16_t(CLAMP(p_weights[i + k] * 65535, 0, 65535));
		}
	}
	return skin;
}

float get_largest_stretch(const Basis &p_basis) {
	// The square is the largest eigenvalue of the transposed basis times itself,
	// which is at most its largest absolute row sum.
	const Vector3 x = p_basis.get_column(0);
	const Vector3 y = p_basis.get_column(1);
	const Vector3 z = p_basis.get_column(2);
	const real_t xy = Math::abs(x.dot(y));
	const real_t xz = Math::abs(x.dot(z));
	const real_t yz = Math::abs(y.dot(z));
	return Math::sqrt(MAX(x.dot(x) + xy + xz, MAX(y.dot(y) + xy + yz, z.dot(z) + xz + yz)));
}

} // namespace VirtualGeometryCuller
