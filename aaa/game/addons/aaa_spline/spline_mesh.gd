@tool
class_name AaaSplineMesh
extends Node3D
## Bends a source `Mesh` along a `Curve3D` with caps, joins, collision and 100 m span chunking (G26, G6).
##
## Geometry is partitioned into independent spans (default 100 m) with one `MeshInstance3D` per span and one
## `ArrayMesh` surface per unique material (one draw call per material and 100 m span). Frames are transported
## with the double-reflection Rotation Minimizing Frame method (Wang et al., 2008) plus closed-loop twist
## distribution so loops — including vertical loops passing straight through `(0, 1, 0)` — never flip and
## close seamlessly with < 1 mm gap at every join and span boundary.
##
## Heavy mesh deformation and collision triangle extraction run off the main thread via `WorkerThreadPool`
## inside a self-contained job holding no back-reference to the node. When idle, `_process` is disabled and
## no per-frame work or allocation occurs.

signal rebuilt(rebuilt_spans: PackedInt32Array)

enum ForwardAxis { NEG_Z, POS_Z, POS_X }
enum FrameMode { RMF, WORLD_UP }

const MIX_A := -4658895280553007687
const MIX_B := -7723592293110705685
const GOLDEN := 0x517cc1b727220a95
const FNV_PRIME := 0x100000001b3

## Curve to follow. When null and the parent is a `Path3D`, that parent's `curve` is used automatically.
@export var curve: Curve3D:
	set(value):
		if curve == value:
			return
		_disconnect_curve()
		curve = value
		_connect_curve()
		_schedule_auto_rebuild()

## Primary piece mesh repeated and bent along the curve.
@export var source_mesh: Mesh:
	set(value):
		if source_mesh == value:
			return
		source_mesh = value
		_template_dirty = true
		_schedule_auto_rebuild()

## Optional start cap placed rigidly in the frame at `s = 0` on open curves.
@export var start_cap_mesh: Mesh:
	set(value):
		if start_cap_mesh == value:
			return
		start_cap_mesh = value
		_template_dirty = true
		_schedule_auto_rebuild()

## Optional end cap placed rigidly in the frame at `s = L` on open curves.
@export var end_cap_mesh: Mesh:
	set(value):
		if end_cap_mesh == value:
			return
		end_cap_mesh = value
		_template_dirty = true
		_schedule_auto_rebuild()

## Optional connector mesh placed rigidly at every piece join (merged by material, zero extra draw calls).
@export var join_mesh: Mesh:
	set(value):
		if join_mesh == value:
			return
		join_mesh = value
		_template_dirty = true
		_schedule_auto_rebuild()

## Optional proxy piece mesh for collision; when null, deformed visual triangles are used directly.
@export var collision_mesh: Mesh:
	set(value):
		if collision_mesh == value:
			return
		collision_mesh = value
		_template_dirty = true
		_schedule_auto_rebuild()

## Local axis of `source_mesh` that runs forward along the curve.
@export var forward_axis: ForwardAxis = ForwardAxis.NEG_Z:
	set(value):
		if forward_axis == value:
			return
		forward_axis = value
		_template_dirty = true
		_schedule_auto_rebuild()

## Frame transport rule: `RMF` (rotation-minimizing, never flips on vertical loops) or `WORLD_UP` (level roads).
@export var frame_mode: FrameMode = FrameMode.RMF:
	set(value):
		if frame_mode == value:
			return
		frame_mode = value
		_schedule_auto_rebuild()

## Target arc length per mesh chunk in metres (one `MeshInstance3D` per span).
@export_range(5.0, 1000.0, 1.0) var span_length := 100.0:
	set(value):
		var v := clampf(value, 5.0, 1000.0) if is_finite(value) else 100.0
		if is_equal_approx(span_length, v):
			return
		span_length = v
		_schedule_auto_rebuild()

## Curve frame sampling interval in metres (smaller = smoother tight bends).
@export_range(0.05, 10.0, 0.05) var sample_step := 0.5:
	set(value):
		var v := clampf(value, 0.05, 10.0) if is_finite(value) else 0.5
		if is_equal_approx(sample_step, v):
			return
		sample_step = v
		_schedule_auto_rebuild()

## Explicit piece length in metres; `0.0` derives length from `source_mesh`'s bounding box along `forward_axis`.
@export_range(0.0, 500.0, 0.05) var piece_length_override := 0.0:
	set(value):
		var v := maxf(value, 0.0) if is_finite(value) else 0.0
		if is_equal_approx(piece_length_override, v):
			return
		piece_length_override = v
		_template_dirty = true
		_schedule_auto_rebuild()

## Stretch pieces cleanly to fill each span with zero remainder or join gap.
@export var stretch_to_fit := true:
	set(value):
		if stretch_to_fit == value:
			return
		stretch_to_fit = value
		_schedule_auto_rebuild()

## Lateral offset along curve frame right (`+X`), in metres.
@export var lateral_offset := 0.0:
	set(value):
		var v := value if is_finite(value) else 0.0
		if is_equal_approx(lateral_offset, v):
			return
		lateral_offset = v
		_template_dirty = true
		_schedule_auto_rebuild()

## Vertical offset along curve frame up (`+Y`), in metres.
@export var vertical_offset := 0.0:
	set(value):
		var v := value if is_finite(value) else 0.0
		if is_equal_approx(vertical_offset, v):
			return
		vertical_offset = v
		_template_dirty = true
		_schedule_auto_rebuild()

## Parabolic downward sag in metres for hanging cables/wires (`0.0` disables sag).
@export var sag_height := 0.0:
	set(value):
		var v := value if is_finite(value) else 0.0
		if is_equal_approx(sag_height, v):
			return
		sag_height = v
		_schedule_auto_rebuild()

## Distance between cable sag supports in metres (`0.0` sags between curve control points).
@export_range(0.0, 500.0, 0.5) var sag_span_length := 0.0:
	set(value):
		var v := maxf(value, 0.0) if is_finite(value) else 0.0
		if is_equal_approx(sag_span_length, v):
			return
		sag_span_length = v
		_schedule_auto_rebuild()

## Scale longitudinal UVs by continuous distance within each span.
@export var tile_uv_along_length := false:
	set(value):
		if tile_uv_along_length == value:
			return
		tile_uv_along_length = value
		_schedule_auto_rebuild()

## Place start/end caps even when the curve forms a closed loop.
@export var caps_on_closed_loop := false:
	set(value):
		if caps_on_closed_loop == value:
			return
		caps_on_closed_loop = value
		_schedule_auto_rebuild()

## Generate a per-span `StaticBody3D` with `ConcavePolygonShape3D` matching the mesh within 1 cm.
@export var generate_collision := false:
	set(value):
		if generate_collision == value:
			return
		generate_collision = value
		_schedule_auto_rebuild()

@export_flags_3d_physics var collision_layer := 1:
	set(value):
		if collision_layer == value:
			return
		collision_layer = value
		_apply_collision_masks()

@export_flags_3d_physics var collision_mask := 1:
	set(value):
		if collision_mask == value:
			return
		collision_mask = value
		_apply_collision_masks()

## Run geometry construction off the main thread on `WorkerThreadPool` when triggered automatically.
@export var use_threads := true
## Rebuild automatically when the bound `Curve3D` emits `changed` or an exported parameter changes.
@export var auto_rebuild := true
## Draw static curve centerline, RMF frame ticks and span boundaries (zero per-frame cost when off or on).
@export var debug_view := false:
	set(value):
		if debug_view == value:
			return
		debug_view = value
		_refresh_debug_mesh()


## Immutable snapshot of a `Curve3D` safe to read from `WorkerThreadPool`.
class CurveSnapshot extends RefCounted:
	var valid := false
	var error := ""
	var points := PackedVector3Array()
	var ins := PackedVector3Array()
	var outs := PackedVector3Array()
	var tilts := PackedFloat32Array()
	var seg_count := 0
	var closed_prop := false
	var is_loop := false


## Sampled curve polyline with Rotation Minimizing Frames (RMF) and per-segment ranges.
class CurveFrames extends RefCounted:
	var total_length := 0.0
	var is_loop := false
	var seg_count := 0
	var raw_closure_twist_rad := 0.0
	var s := PackedFloat32Array()
	var pos := PackedVector3Array()
	var fwd := PackedVector3Array()
	var right := PackedVector3Array()
	var up := PackedVector3Array()
	var seg_sample_start := PackedInt32Array()
	var seg_sample_end := PackedInt32Array()
	var seg_s_start := PackedFloat32Array()
	var seg_s_end := PackedFloat32Array()


## Arc-length and control-segment range belonging to one span chunk.
class SpanRange extends RefCounted:
	var seg_start := 0
	var seg_end := 0
	var u_start := 0.0
	var u_end := 1.0
	var s_start := 0.0
	var s_end := 0.0


class _SurfaceTemplate extends RefCounted:
	var mat_slot := 0
	var station_u := PackedFloat32Array()
	var vert_station := PackedInt32Array()
	var lx := PackedFloat32Array()
	var ly := PackedFloat32Array()
	var lf := PackedFloat32Array()
	var normals := PackedVector3Array()
	var uvs := PackedVector2Array()
	var indices := PackedInt32Array()
	var has_uv := false


class _MeshTemplate extends RefCounted:
	var valid := false
	var piece_length := 0.0
	var materials: Array[Material] = []
	var body_surfaces: Array[_SurfaceTemplate] = []
	var start_cap_surfaces: Array[_SurfaceTemplate] = []
	var end_cap_surfaces: Array[_SurfaceTemplate] = []
	var join_surfaces: Array[_SurfaceTemplate] = []
	var col_surfaces: Array[_SurfaceTemplate] = []
	var template_hash := 0


class _SpanResult extends RefCounted:
	var span_index := 0
	var span_hash := 0
	var reused := false
	var s_start := 0.0
	var s_end := 0.0
	var seg_start := 0
	var seg_end := 0
	var u_start := 0.0
	var u_end := 1.0
	var surface_slots := PackedInt32Array()
	var surface_pos: Array[PackedVector3Array] = []
	var surface_nrm: Array[PackedVector3Array] = []
	var surface_uv: Array[PackedVector2Array] = []
	var surface_idx: Array[PackedInt32Array] = []
	var surface_has_uv: Array[bool] = []
	var col_faces := PackedVector3Array()
	var vertex_count := 0
	var triangle_count := 0


## Self-contained worker payload; holds no node references so freeing the node never races with a worker.
class _SplineJob extends RefCounted:
	var generation := 0
	var cancelled := false
	var snap: CurveSnapshot
	var tmpl: _MeshTemplate
	var frame_mode := 0
	var span_length := 100.0
	var sample_step := 0.5
	var stretch_to_fit := true
	var sag_height := 0.0
	var sag_span_length := 0.0
	var tile_uv := false
	var caps_on_loop := false
	var generate_collision := false
	var force_all := false
	var param_hash := 0
	var prev_hashes := PackedInt64Array()
	var prev_seg_count := 0
	var prev_seg_starts := PackedInt32Array()
	var prev_seg_ends := PackedInt32Array()
	var prev_u_starts := PackedFloat32Array()
	var prev_u_ends := PackedFloat32Array()
	var frames: CurveFrames
	var span_results: Array[_SpanResult] = []
	var worker_ms := 0.0
	var worker_thread_id := 0
	var error := ""

	static func execute(job: _SplineJob) -> void:
		AaaSplineMesh._execute_job(job)


class _SpanNode extends RefCounted:
	var mesh_inst: MeshInstance3D
	var array_mesh: ArrayMesh
	var col_body: StaticBody3D
	var col_shape: CollisionShape3D
	var span_hash := 0
	var seg_start := 0
	var seg_end := 0
	var u_start := 0.0
	var u_end := 1.0
	var vertex_count := 0
	var triangle_count := 0
	var surface_count := 0
	var col_faces := PackedVector3Array()


var _bound_curve: Curve3D
var _last_built_curve: Curve3D
var _template: _MeshTemplate
var _template_dirty := true
var _spans: Array[_SpanNode] = []
var _last_frames: CurveFrames
var _last_span_length := -1.0
var _last_seg_count := -1
var _debug_mesh_inst: MeshInstance3D
var _task_id := -1
var _active_job: _SplineJob
var _retired_tasks: Array[int] = []
var _generation := 0
var _build_commits := 0
var _auto_queued := false
var _needs_rebuild := false
var _process_calls := 0
var _last_stats := {
	"spans": 0, "rebuilt_spans": PackedInt32Array(), "draw_calls": 0, "vertices": 0, "triangles": 0,
	"worker_ms": 0.0, "commit_ms": 0.0, "total_length": 0.0, "closed": false,
	"worker_thread_id": 0, "main_thread_id": 0, "error": "",
}


func _init() -> void:
	set_process(false)
	set_physics_process(false)


func _ready() -> void:
	set_process(false)
	set_physics_process(false)
	_connect_curve()
	if auto_rebuild and _spans.is_empty() and effective_curve() != null and source_mesh != null:
		rebuild(false)


func _enter_tree() -> void:
	_connect_curve()
	if not _spans.is_empty() and effective_curve() != _last_built_curve:
		_needs_rebuild = true
	if _needs_rebuild and auto_rebuild:
		_needs_rebuild = false
		_schedule_auto_rebuild()


func _exit_tree() -> void:
	var had_pending := _task_id != -1 or _auto_queued
	_cancel_and_wait()
	_disconnect_curve()
	_auto_queued = false
	if had_pending:
		_needs_rebuild = true
	set_process(false)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE:
		_cancel_and_wait()
		_disconnect_curve()


func _process(_delta: float) -> void:
	_process_calls += 1
	_reap_retired_tasks(false)
	if _task_id != -1:
		poll_async()
	elif _retired_tasks.is_empty():
		set_process(false)


## Returns `curve` when set, else the parent `Path3D.curve` when parented under a `Path3D`.
func effective_curve() -> Curve3D:
	if curve != null:
		return curve
	var p := get_parent()
	if p != null and is_instance_valid(p) and p is Path3D:
		return (p as Path3D).curve
	return null


## True when this node is currently listening to `c.changed` (used by the editor plugin to avoid duplicate builds).
func is_bound_to_curve(c: Curve3D) -> bool:
	return c != null and _bound_curve == c and is_instance_valid(c) and c.changed.is_connected(_on_curve_changed)


## Synchronously builds or incrementally updates changed spans. Returns indices of rebuilt spans.
func rebuild(force_all: bool = false) -> PackedInt32Array:
	_cancel_and_wait()
	_auto_queued = false
	_needs_rebuild = false
	var job := _prepare_job(force_all)
	if job == null:
		return PackedInt32Array()
	_SplineJob.execute(job)
	return _commit_job(job)


## Launches span construction off the main thread on `WorkerThreadPool` without blocking the main thread
## if a previous worker job is still finishing. Returns true when dispatched.
func rebuild_async(force_all: bool = false) -> bool:
	_retire_active_async()
	_auto_queued = false
	_needs_rebuild = false
	var job := _prepare_job(force_all)
	if job == null:
		return false
	_active_job = job
	_task_id = WorkerThreadPool.add_task(_SplineJob.execute.bind(job), false, "AaaSplineMesh rebuild")
	set_process(true)
	return true


## True while a background `WorkerThreadPool` rebuild is running.
func is_building() -> bool:
	return _task_id != -1


## Polls a running async build and commits it on the main thread once complete. Returns true if committed.
func poll_async() -> bool:
	_reap_retired_tasks(false)
	if _task_id == -1:
		if _retired_tasks.is_empty():
			set_process(false)
		return false
	if not WorkerThreadPool.is_task_completed(_task_id):
		return false
	WorkerThreadPool.wait_for_task_completion(_task_id)
	_task_id = -1
	if _retired_tasks.is_empty():
		set_process(false)
	var job := _active_job
	_active_job = null
	if job == null or job.cancelled or job.generation != _generation:
		return false
	_commit_job(job)
	return true


## Blocks until any in-flight worker build (and retired superseded tasks) finishes and commits on the main thread.
func wait_for_build() -> PackedInt32Array:
	_reap_retired_tasks(true)
	if _task_id == -1:
		set_process(false)
		return _last_stats["rebuilt_spans"] as PackedInt32Array
	WorkerThreadPool.wait_for_task_completion(_task_id)
	_task_id = -1
	set_process(false)
	var job := _active_job
	_active_job = null
	if job == null or job.cancelled or job.generation != _generation:
		return PackedInt32Array()
	return _commit_job(job)


## Removes all generated span meshes, collision bodies and debug visuals.
func clear() -> void:
	_cancel_and_wait()
	_auto_queued = false
	_needs_rebuild = false
	_free_all_spans()
	_last_frames = null
	_last_built_curve = null
	_last_span_length = -1.0
	_last_seg_count = -1
	_free_debug_mesh()
	_last_stats = {
		"spans": 0, "rebuilt_spans": PackedInt32Array(), "draw_calls": 0, "vertices": 0, "triangles": 0,
		"worker_ms": 0.0, "commit_ms": 0.0, "total_length": 0.0, "closed": false,
		"worker_thread_id": 0, "main_thread_id": OS.get_main_thread_id(), "error": "",
	}


func get_span_count() -> int:
	return _spans.size()


func get_span_mesh_instance(span_index: int) -> MeshInstance3D:
	if span_index < 0 or span_index >= _spans.size():
		return null
	return _spans[span_index].mesh_inst


func get_span_collision_body(span_index: int) -> StaticBody3D:
	if span_index < 0 or span_index >= _spans.size():
		return null
	return _spans[span_index].col_body


## Returns RIDs of all generated span `StaticBody3D` nodes (useful as `exclude_rids` in `AaaGroundFollow`).
func get_collision_rids() -> Array[RID]:
	var out: Array[RID] = []
	for sp in _spans:
		if sp.col_body != null and is_instance_valid(sp.col_body):
			out.append(sp.col_body.get_rid())
	return out


## Total draw calls across all spans (one surface per material per span).
func get_draw_call_count() -> int:
	var total := 0
	for sp in _spans:
		total += sp.surface_count
	return total


func get_stats() -> Dictionary:
	return _last_stats.duplicate(true)


## Returns the most recent sampled curve frames (read-only) for inspection and tests.
func get_last_frames() -> CurveFrames:
	return _last_frames


## Returns count of `_process` invocations (stays 0 while idle).
func get_process_call_count() -> int:
	return _process_calls


## Returns total completed build commits (useful for detecting duplicate rebuilds).
func get_build_commit_count() -> int:
	return _build_commits


## Returns count of superseded worker tasks still waiting to be reaped (0 when idle).
func get_retired_task_count() -> int:
	return _retired_tasks.size()


## Deterministic SHA-256 over every span's vertices, normals, UVs, indices and collision faces.
func geometry_sha256() -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	var header := PackedInt32Array([_spans.size()])
	ctx.update(header.to_byte_array())
	for sp in _spans:
		if sp.array_mesh == null:
			continue
		var sc := sp.array_mesh.get_surface_count()
		ctx.update(PackedInt32Array([sc]).to_byte_array())
		for si in sc:
			var arr := sp.array_mesh.surface_get_arrays(si)
			var pos: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
			if not pos.is_empty():
				ctx.update(pos.to_byte_array())
			if arr[Mesh.ARRAY_NORMAL] != null:
				var nrm: PackedVector3Array = arr[Mesh.ARRAY_NORMAL]
				if not nrm.is_empty():
					ctx.update(nrm.to_byte_array())
			if arr[Mesh.ARRAY_TEX_UV] != null:
				var uv: PackedVector2Array = arr[Mesh.ARRAY_TEX_UV]
				if not uv.is_empty():
					ctx.update(uv.to_byte_array())
			if arr[Mesh.ARRAY_INDEX] != null:
				var idx: PackedInt32Array = arr[Mesh.ARRAY_INDEX]
				if not idx.is_empty():
					ctx.update(idx.to_byte_array())
		if not sp.col_faces.is_empty():
			ctx.update(sp.col_faces.to_byte_array())
	return ctx.finish().hex_encode()


func _connect_curve() -> void:
	var c := effective_curve()
	if _bound_curve == c:
		return
	_disconnect_curve()
	_bound_curve = c
	if _bound_curve != null and not _bound_curve.changed.is_connected(_on_curve_changed):
		_bound_curve.changed.connect(_on_curve_changed)


func _disconnect_curve() -> void:
	if _bound_curve != null and is_instance_valid(_bound_curve):
		if _bound_curve.changed.is_connected(_on_curve_changed):
			_bound_curve.changed.disconnect(_on_curve_changed)
	_bound_curve = null


func _on_curve_changed() -> void:
	_schedule_auto_rebuild()


func _schedule_auto_rebuild() -> void:
	if not auto_rebuild:
		return
	if not is_inside_tree():
		_needs_rebuild = true
		return
	if _auto_queued:
		return
	_auto_queued = true
	_run_auto_rebuild.call_deferred()


func _run_auto_rebuild() -> void:
	if not _auto_queued:
		return
	_auto_queued = false
	if not is_inside_tree():
		_needs_rebuild = true
		return
	if use_threads:
		rebuild_async(false)
	else:
		rebuild(false)


func _retire_active_async() -> void:
	_generation += 1
	if _active_job != null:
		_active_job.cancelled = true
	if _task_id != -1:
		if WorkerThreadPool.is_task_completed(_task_id):
			WorkerThreadPool.wait_for_task_completion(_task_id)
		else:
			_retired_tasks.append(_task_id)
		_task_id = -1
	_active_job = null
	_reap_retired_tasks(false)


func _reap_retired_tasks(blocking: bool) -> void:
	var i := _retired_tasks.size() - 1
	while i >= 0:
		var tid := _retired_tasks[i]
		if blocking or WorkerThreadPool.is_task_completed(tid):
			WorkerThreadPool.wait_for_task_completion(tid)
			_retired_tasks.remove_at(i)
		i -= 1


func _cancel_and_wait() -> void:
	_generation += 1
	if _active_job != null:
		_active_job.cancelled = true
	if _task_id != -1:
		WorkerThreadPool.wait_for_task_completion(_task_id)
		_task_id = -1
	_active_job = null
	_reap_retired_tasks(true)
	set_process(false)


func _apply_collision_masks() -> void:
	for sp in _spans:
		if sp.col_body != null and is_instance_valid(sp.col_body):
			sp.col_body.collision_layer = collision_layer
			sp.col_body.collision_mask = collision_mask


func _prepare_job(force_all: bool) -> _SplineJob:
	_connect_curve()
	var c := effective_curve()
	if c == null or source_mesh == null:
		clear()
		_last_stats["error"] = "missing_curve_or_mesh"
		rebuilt.emit(PackedInt32Array())
		return null
	var snap := snapshot_curve(c)
	if not snap.valid:
		clear()
		_last_stats["error"] = snap.error
		rebuilt.emit(PackedInt32Array())
		return null
	if force_all or _template_dirty or _template == null:
		_template = _build_template()
		_template_dirty = false
	if not _template.valid:
		clear()
		_last_stats["error"] = "degenerate_source_mesh"
		rebuilt.emit(PackedInt32Array())
		return null
	var job := _SplineJob.new()
	_generation += 1
	job.generation = _generation
	job.snap = snap
	job.tmpl = _template
	job.frame_mode = int(frame_mode)
	job.span_length = span_length
	job.sample_step = sample_step
	job.stretch_to_fit = stretch_to_fit
	job.sag_height = sag_height
	job.sag_span_length = sag_span_length
	job.tile_uv = tile_uv_along_length
	job.caps_on_loop = caps_on_closed_loop
	job.generate_collision = generate_collision
	job.force_all = force_all
	job.param_hash = _compute_param_hash(_template.template_hash)
	if not force_all and not _spans.is_empty() and is_equal_approx(span_length, _last_span_length):
		var sc := _spans.size()
		job.prev_seg_count = _last_seg_count
		job.prev_hashes.resize(sc)
		job.prev_seg_starts.resize(sc)
		job.prev_seg_ends.resize(sc)
		job.prev_u_starts.resize(sc)
		job.prev_u_ends.resize(sc)
		for i in sc:
			var sp := _spans[i]
			var alive := sp.mesh_inst != null and is_instance_valid(sp.mesh_inst)
			job.prev_hashes[i] = sp.span_hash if alive else 0
			job.prev_seg_starts[i] = sp.seg_start
			job.prev_seg_ends[i] = sp.seg_end
			job.prev_u_starts[i] = sp.u_start
			job.prev_u_ends[i] = sp.u_end
	return job


func _compute_param_hash(tmpl_hash: int) -> int:
	var h := mix64(tmpl_hash ^ int(frame_mode) * GOLDEN)
	h = mix64(h ^ int(round(span_length * 1000.0)) * FNV_PRIME)
	h = mix64(h ^ int(round(sample_step * 10000.0)) * GOLDEN)
	h = mix64(h ^ int(round(sag_height * 10000.0)) * FNV_PRIME)
	h = mix64(h ^ int(round(sag_span_length * 1000.0)) * GOLDEN)
	var flags := (1 if stretch_to_fit else 0) | (2 if tile_uv_along_length else 0) \
			| (4 if caps_on_closed_loop else 0) | (8 if generate_collision else 0)
	return mix64(h ^ flags * GOLDEN)


func _commit_job(job: _SplineJob) -> PackedInt32Array:
	var commit_start := Time.get_ticks_usec()
	if not job.error.is_empty() or job.span_results.is_empty():
		_free_all_spans()
		_last_frames = null
		_free_debug_mesh()
		_last_stats = {
			"spans": 0, "rebuilt_spans": PackedInt32Array(), "draw_calls": 0, "vertices": 0, "triangles": 0,
			"worker_ms": job.worker_ms, "commit_ms": (Time.get_ticks_usec() - commit_start) / 1000.0,
			"total_length": 0.0, "closed": false, "error": job.error,
		}
		rebuilt.emit(PackedInt32Array())
		return PackedInt32Array()

	var new_count := job.span_results.size()
	while _spans.size() > new_count:
		var removed: _SpanNode = _spans.pop_back()
		_free_span_node(removed)
	while _spans.size() < new_count:
		_spans.append(_SpanNode.new())

	var rebuilt_indices := PackedInt32Array()
	var total_verts := 0
	var total_tris := 0
	var total_draws := 0
	var mats: Array[Material] = job.tmpl.materials

	for si in new_count:
		var res: _SpanResult = job.span_results[si]
		var sp: _SpanNode = _spans[si]
		if res.reused and sp.mesh_inst != null and is_instance_valid(sp.mesh_inst):
			total_verts += sp.vertex_count
			total_tris += sp.triangle_count
			total_draws += sp.surface_count
			continue

		rebuilt_indices.append(si)
		var am := ArrayMesh.new()
		var surf_count := res.surface_slots.size()
		for k in surf_count:
			var arr := []
			arr.resize(Mesh.ARRAY_MAX)
			arr[Mesh.ARRAY_VERTEX] = res.surface_pos[k]
			arr[Mesh.ARRAY_NORMAL] = res.surface_nrm[k]
			if res.surface_has_uv[k]:
				arr[Mesh.ARRAY_TEX_UV] = res.surface_uv[k]
			arr[Mesh.ARRAY_INDEX] = res.surface_idx[k]
			am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
			var mat_slot := res.surface_slots[k]
			if mat_slot >= 0 and mat_slot < mats.size() and mats[mat_slot] != null:
				am.surface_set_material(k, mats[mat_slot])

		if sp.mesh_inst == null or not is_instance_valid(sp.mesh_inst):
			var mi := MeshInstance3D.new()
			mi.name = "SplineSpan_%d" % si
			mi.set_meta(&"aaa_spline_span", si)
			add_child(mi, false, Node.INTERNAL_MODE_FRONT)
			sp.mesh_inst = mi
		sp.array_mesh = am
		sp.mesh_inst.mesh = am
		sp.span_hash = res.span_hash
		sp.seg_start = res.seg_start
		sp.seg_end = res.seg_end
		sp.u_start = res.u_start
		sp.u_end = res.u_end
		sp.vertex_count = res.vertex_count
		sp.triangle_count = res.triangle_count
		sp.surface_count = surf_count
		sp.col_faces = res.col_faces

		if job.generate_collision and not res.col_faces.is_empty():
			if sp.col_body == null or not is_instance_valid(sp.col_body):
				var body := StaticBody3D.new()
				body.name = "SplineCollision_%d" % si
				body.collision_layer = collision_layer
				body.collision_mask = collision_mask
				var cshape := CollisionShape3D.new()
				cshape.name = "Shape"
				body.add_child(cshape)
				add_child(body, false, Node.INTERNAL_MODE_FRONT)
				sp.col_body = body
				sp.col_shape = cshape
			var concave := ConcavePolygonShape3D.new()
			concave.set_faces(res.col_faces)
			sp.col_shape.shape = concave
		elif sp.col_body != null and is_instance_valid(sp.col_body):
			if sp.col_body.get_parent() == self:
				remove_child(sp.col_body)
			sp.col_body.free()
			sp.col_body = null
			sp.col_shape = null

		total_verts += sp.vertex_count
		total_tris += sp.triangle_count
		total_draws += sp.surface_count

	_last_frames = job.frames
	_last_built_curve = effective_curve()
	_last_span_length = job.span_length
	_last_seg_count = job.frames.seg_count
	_needs_rebuild = false
	_build_commits += 1
	_refresh_debug_mesh()
	var commit_ms := (Time.get_ticks_usec() - commit_start) / 1000.0
	_last_stats = {
		"spans": new_count,
		"rebuilt_spans": rebuilt_indices,
		"draw_calls": total_draws,
		"vertices": total_verts,
		"triangles": total_tris,
		"worker_ms": job.worker_ms,
		"commit_ms": commit_ms,
		"total_length": job.frames.total_length,
		"closed": job.frames.is_loop,
		"worker_thread_id": job.worker_thread_id,
		"main_thread_id": OS.get_main_thread_id(),
		"error": "",
	}
	# Emit AFTER all internal state is updated so re-entrant listeners always observe consistent state.
	rebuilt.emit(rebuilt_indices)
	return rebuilt_indices


func _free_span_node(sp: _SpanNode) -> void:
	if sp.mesh_inst != null and is_instance_valid(sp.mesh_inst):
		if sp.mesh_inst.get_parent() == self:
			remove_child(sp.mesh_inst)
		sp.mesh_inst.free()
	if sp.col_body != null and is_instance_valid(sp.col_body):
		if sp.col_body.get_parent() == self:
			remove_child(sp.col_body)
		sp.col_body.free()
	sp.mesh_inst = null
	sp.array_mesh = null
	sp.col_body = null
	sp.col_shape = null


func _free_all_spans() -> void:
	for sp in _spans:
		_free_span_node(sp)
	_spans.clear()


func _free_debug_mesh() -> void:
	if _debug_mesh_inst != null and is_instance_valid(_debug_mesh_inst):
		if _debug_mesh_inst.get_parent() == self:
			remove_child(_debug_mesh_inst)
		_debug_mesh_inst.free()
	_debug_mesh_inst = null


## Builds or removes the static line debug overlay (centerline, RMF axes, span dividers). Zero per-frame cost.
func _refresh_debug_mesh() -> void:
	if not debug_view or _last_frames == null or _last_frames.pos.size() < 2:
		_free_debug_mesh()
		return
	var f := _last_frames
	var n := f.pos.size()
	var verts := PackedVector3Array()
	var colors := PackedColorArray()
	var tick_len := 0.6
	for i in n - 1:
		verts.append(f.pos[i])
		verts.append(f.pos[i + 1])
		colors.append(Color.WHITE)
		colors.append(Color.WHITE)
	var stride := maxi(1, n / 48)
	var idx := 0
	while idx < n:
		var p := f.pos[idx]
		verts.append(p)
		verts.append(p + f.right[idx] * tick_len)
		colors.append(Color.RED)
		colors.append(Color.RED)
		verts.append(p)
		verts.append(p + f.up[idx] * tick_len)
		colors.append(Color.GREEN)
		colors.append(Color.GREEN)
		idx += stride
	var am := ArrayMesh.new()
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = verts
	arr[Mesh.ARRAY_COLOR] = colors
	am.add_surface_from_arrays(Mesh.PRIMITIVE_LINES, arr)
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.vertex_color_use_as_albedo = true
	am.surface_set_material(0, mat)
	if _debug_mesh_inst == null or not is_instance_valid(_debug_mesh_inst):
		_debug_mesh_inst = MeshInstance3D.new()
		_debug_mesh_inst.name = "SplineDebugView"
		_debug_mesh_inst.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(_debug_mesh_inst, false, Node.INTERNAL_MODE_FRONT)
	_debug_mesh_inst.mesh = am


func _build_template() -> _MeshTemplate:
	var tmpl := _MeshTemplate.new()
	if source_mesh == null or source_mesh.get_surface_count() <= 0:
		return tmpl
	var aabb := source_mesh.get_aabb()
	var axis_min := 0.0
	var axis_max := 0.0
	match forward_axis:
		ForwardAxis.NEG_Z:
			axis_min = aabb.position.z
			axis_max = aabb.position.z + aabb.size.z
		ForwardAxis.POS_Z:
			axis_min = aabb.position.z
			axis_max = aabb.position.z + aabb.size.z
		ForwardAxis.POS_X:
			axis_min = aabb.position.x
			axis_max = aabb.position.x + aabb.size.x
	var raw_len := axis_max - axis_min
	var piece_len := piece_length_override if piece_length_override > 1e-5 else raw_len
	if not is_finite(piece_len) or piece_len <= 1e-5 or raw_len <= 1e-5:
		return tmpl
	tmpl.piece_length = piece_len
	var mat_map: Dictionary = {}
	tmpl.body_surfaces = _extract_surfaces(source_mesh, true, axis_min, axis_max, mat_map, tmpl.materials)
	if tmpl.body_surfaces.is_empty():
		return tmpl
	if start_cap_mesh != null:
		tmpl.start_cap_surfaces = _extract_surfaces(start_cap_mesh, false, 0.0, 0.0, mat_map, tmpl.materials)
	if end_cap_mesh != null:
		tmpl.end_cap_surfaces = _extract_surfaces(end_cap_mesh, false, 0.0, 0.0, mat_map, tmpl.materials)
	if join_mesh != null:
		tmpl.join_surfaces = _extract_surfaces(join_mesh, false, 0.0, 0.0, mat_map, tmpl.materials)
	if collision_mesh != null:
		var col_mats: Array[Material] = []
		var col_map: Dictionary = {}
		var caabb := collision_mesh.get_aabb()
		var cmin := caabb.position.x if forward_axis == ForwardAxis.POS_X else caabb.position.z
		var cmax := cmin + (caabb.size.x if forward_axis == ForwardAxis.POS_X else caabb.size.z)
		if cmax - cmin > 1e-5:
			tmpl.col_surfaces = _extract_surfaces(collision_mesh, true, cmin, cmax, col_map, col_mats)
	tmpl.valid = true
	var h := mix64(int(forward_axis) * GOLDEN ^ int(round(piece_len * 10000.0)) * FNV_PRIME)
	h = mix64(h ^ int(round(lateral_offset * 10000.0)) * GOLDEN ^ int(round(vertical_offset * 10000.0)) * FNV_PRIME)
	h = mix64(h ^ source_mesh.get_instance_id())
	if start_cap_mesh != null:
		h = mix64(h ^ start_cap_mesh.get_instance_id() * GOLDEN)
	if end_cap_mesh != null:
		h = mix64(h ^ end_cap_mesh.get_instance_id() * FNV_PRIME)
	if join_mesh != null:
		h = mix64(h ^ join_mesh.get_instance_id() * GOLDEN)
	if collision_mesh != null:
		h = mix64(h ^ collision_mesh.get_instance_id() * FNV_PRIME)
	tmpl.template_hash = h
	return tmpl


func _extract_surfaces(mesh: Mesh, is_body: bool, axis_min: float, axis_max: float,
		mat_map: Dictionary, mats: Array[Material]) -> Array[_SurfaceTemplate]:
	var out: Array[_SurfaceTemplate] = []
	if mesh is PointMesh:
		return out
	var inv_len := 1.0 / (axis_max - axis_min) if is_body and (axis_max - axis_min) > 1e-6 else 1.0
	for si in mesh.get_surface_count():
		if mesh is ArrayMesh and (mesh as ArrayMesh).surface_get_primitive_type(si) != Mesh.PRIMITIVE_TRIANGLES:
			continue
		var arrays := mesh.surface_get_arrays(si)
		if arrays.is_empty() or arrays[Mesh.ARRAY_VERTEX] == null:
			continue
		var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var vc := verts.size()
		if vc < 3:
			continue
		var nrms: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL] if arrays[Mesh.ARRAY_NORMAL] != null else PackedVector3Array()
		var uvs: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV] if arrays[Mesh.ARRAY_TEX_UV] != null else PackedVector2Array()
		var idxs: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
		if idxs.is_empty():
			idxs.resize(vc)
			for i in vc:
				idxs[i] = i
		if idxs.size() < 3 or idxs.size() % 3 != 0:
			continue
		var bad_surface := false
		for idx_val in idxs:
			if idx_val < 0 or idx_val >= vc:
				bad_surface = true
				break
		if not bad_surface:
			for v_check in verts:
				if not v_check.is_finite():
					bad_surface = true
					break
		if bad_surface:
			continue
		var mat := mesh.surface_get_material(si)
		var mat_key := mat.get_instance_id() if mat != null else 0
		var slot: int
		if mat_map.has(mat_key):
			slot = int(mat_map[mat_key])
		else:
			slot = mats.size()
			mat_map[mat_key] = slot
			mats.append(mat)
		var st := _SurfaceTemplate.new()
		st.mat_slot = slot
		st.lx.resize(vc)
		st.ly.resize(vc)
		st.lf.resize(vc)
		st.normals.resize(vc)
		st.indices = idxs.duplicate()
		st.has_uv = uvs.size() == vc
		if st.has_uv:
			st.uvs = uvs.duplicate()
		var station_map: Dictionary = {}
		var station_list := PackedFloat32Array()
		if is_body:
			st.vert_station.resize(vc)
		for vi in vc:
			var v := verts[vi]
			var n := nrms[vi].normalized() if vi < nrms.size() and nrms[vi].length_squared() > 1e-12 else Vector3.UP
			var lx := 0.0
			var ly := 0.0
			var lf := 0.0
			var u_val := 0.0
			var nr := Vector3.ZERO
			match forward_axis:
				ForwardAxis.NEG_Z:
					lx = v.x
					ly = v.y
					lf = -v.z
					u_val = (axis_max - v.z) * inv_len
					nr = Vector3(n.x, n.y, -n.z)
				ForwardAxis.POS_Z:
					lx = -v.x
					ly = v.y
					lf = v.z
					u_val = (v.z - axis_min) * inv_len
					nr = Vector3(-n.x, n.y, n.z)
				ForwardAxis.POS_X:
					lx = v.z
					ly = v.y
					lf = v.x
					u_val = (v.x - axis_min) * inv_len
					nr = Vector3(n.z, n.y, n.x)
			st.lx[vi] = lx + lateral_offset
			st.ly[vi] = ly + vertical_offset
			st.lf[vi] = lf
			st.normals[vi] = nr
			if is_body:
				var u_clamped := clampf(u_val, 0.0, 1.0)
				if u_clamped <= 1e-6:
					u_clamped = 0.0
				elif u_clamped >= 1.0 - 1e-6:
					u_clamped = 1.0
				var uk := int(round(u_clamped * 100000.0))
				if station_map.has(uk):
					st.vert_station[vi] = int(station_map[uk])
				else:
					var sid := station_list.size()
					station_map[uk] = sid
					station_list.append(u_clamped)
					st.vert_station[vi] = sid
		if is_body:
			st.station_u = station_list
		out.append(st)
	return out


## SplitMix64 mixer matching `AaaPcgHash.mix64`.
static func mix64(x: int) -> int:
	x = (x ^ ((x >> 30) & 0x3ffffffff)) * MIX_A
	x = (x ^ ((x >> 27) & 0x1fffffffff)) * MIX_B
	return x ^ ((x >> 31) & 0x1ffffffff)


## Copies a `Curve3D` into immutable plain arrays safe to read on `WorkerThreadPool`. Rejects NaN/INF points.
static func snapshot_curve(c: Curve3D) -> CurveSnapshot:
	var snap := CurveSnapshot.new()
	if c == null:
		snap.error = "null_curve"
		return snap
	var n := c.point_count
	if n < 2:
		snap.error = "too_few_points"
		return snap
	snap.points.resize(n)
	snap.ins.resize(n)
	snap.outs.resize(n)
	snap.tilts.resize(n)
	for i in n:
		var p := c.get_point_position(i)
		var pi := c.get_point_in(i)
		var po := c.get_point_out(i)
		var t := c.get_point_tilt(i)
		if not p.is_finite() or not pi.is_finite() or not po.is_finite() or not is_finite(t):
			snap.error = "non_finite_curve_point"
			return snap
		snap.points[i] = p
		snap.ins[i] = pi
		snap.outs[i] = po
		snap.tilts[i] = t
	var closed_prop := bool(c.get("closed"))
	var endpoints_coincident := snap.points[0].distance_to(snap.points[n - 1]) <= 1e-3
	var extra_seg := closed_prop and not endpoints_coincident
	snap.closed_prop = closed_prop
	snap.seg_count = n if extra_seg else n - 1
	snap.is_loop = extra_seg or (n >= 3 and endpoints_coincident)
	snap.valid = snap.seg_count > 0
	return snap


## Evaluates cubic Bézier positions, arc lengths and Rotation Minimizing Frames (Wang et al., 2008).
static func evaluate_curve_rmf(snap: CurveSnapshot, sample_step_m: float, mode: int,
		sag_h: float = 0.0, sag_span: float = 0.0) -> CurveFrames:
	var f := CurveFrames.new()
	f.is_loop = snap.is_loop
	f.seg_count = snap.seg_count
	if not snap.valid:
		return f
	var step := maxf(sample_step_m, 0.05)
	if absf(sag_h) > 1e-6 and sag_span > 1e-4:
		step = minf(step, maxf(sag_span / 8.0, 0.05))
	var n_pts := snap.points.size()
	var seg_subdivs := PackedInt32Array()
	seg_subdivs.resize(snap.seg_count)
	var total_samples := 1
	for seg in snap.seg_count:
		var ia := seg
		var ib := (seg + 1) % n_pts
		var p0 := snap.points[ia]
		var p1 := p0 + snap.outs[ia]
		var p3 := snap.points[ib]
		var p2 := p3 + snap.ins[ib]
		var chord := p0.distance_to(p1) + p1.distance_to(p2) + p2.distance_to(p3)
		var sub := clampi(ceili(chord / step), 4, 2048)
		seg_subdivs[seg] = sub
		total_samples += sub

	var pos := PackedVector3Array()
	var fwd := PackedVector3Array()
	var tilts := PackedFloat32Array()
	var seg_u := PackedFloat32Array()
	pos.resize(total_samples)
	fwd.resize(total_samples)
	tilts.resize(total_samples)
	seg_u.resize(total_samples)
	f.seg_sample_start.resize(snap.seg_count)
	f.seg_sample_end.resize(snap.seg_count)
	f.seg_s_start.resize(snap.seg_count)
	f.seg_s_end.resize(snap.seg_count)

	var cursor := 0
	for seg in snap.seg_count:
		var ia := seg
		var ib := (seg + 1) % n_pts
		var p0 := snap.points[ia]
		var p1 := p0 + snap.outs[ia]
		var p3 := snap.points[ib]
		var p2 := p3 + snap.ins[ib]
		var ta := snap.tilts[ia]
		var tb := snap.tilts[ib]
		var sub := seg_subdivs[seg]
		var inv_sub := 1.0 / float(sub)
		f.seg_sample_start[seg] = 0 if seg == 0 else cursor - 1
		var k_start := 0 if seg == 0 else 1
		for k in range(k_start, sub + 1):
			var u := float(k) * inv_sub
			var om := 1.0 - u
			var om2 := om * om
			var u2 := u * u
			pos[cursor] = p0 * (om2 * om) + p1 * (3.0 * om2 * u) + p2 * (3.0 * om * u2) + p3 * (u2 * u)
			var deriv := (p1 - p0) * (3.0 * om2) + (p2 - p1) * (6.0 * om * u) + (p3 - p2) * (3.0 * u2)
			fwd[cursor] = deriv
			tilts[cursor] = lerpf(ta, tb, u)
			seg_u[cursor] = u
			cursor += 1
		f.seg_sample_end[seg] = cursor - 1

	var s := PackedFloat32Array()
	s.resize(total_samples)
	s[0] = 0.0
	var run := 0.0
	for i in range(1, total_samples):
		run += pos[i].distance_to(pos[i - 1])
		s[i] = run
	if run <= 1e-6:
		return f

	# Optional vertical cable sag applied before frame transport so the mesh tilts smoothly along the sag.
	if absf(sag_h) > 1e-6:
		if sag_span > 1e-4:
			var arches := maxi(1, roundi(run / sag_span))
			var arch_len := run / float(arches)
			for i in total_samples:
				var w := fposmod(s[i], arch_len) / arch_len
				if i == total_samples - 1:
					w = 0.0
				var pt := pos[i]
				pt.y -= 4.0 * sag_h * w * (1.0 - w)
				pos[i] = pt
		else:
			for i in total_samples:
				var w := seg_u[i]
				var pt := pos[i]
				pt.y -= 4.0 * sag_h * w * (1.0 - w)
				pos[i] = pt
		run = 0.0
		s[0] = 0.0
		for i in range(1, total_samples):
			run += pos[i].distance_to(pos[i - 1])
			s[i] = run
		for i in total_samples:
			var a := pos[maxi(0, i - 1)]
			var b := pos[mini(total_samples - 1, i + 1)]
			fwd[i] = b - a

	for seg in snap.seg_count:
		f.seg_s_start[seg] = s[f.seg_sample_start[seg]]
		f.seg_s_end[seg] = s[f.seg_sample_end[seg]]

	# Normalize tangents, repairing both leading and interior zero-derivative cusps cleanly.
	var last_valid_t := Vector3.ZERO
	for i in total_samples:
		var t := fwd[i]
		if t.length_squared() <= 1e-12:
			var prev_i := maxi(0, i - 1)
			var next_i := mini(total_samples - 1, i + 1)
			t = pos[next_i] - pos[prev_i]
		if t.length_squared() > 1e-12:
			last_valid_t = t.normalized()
		fwd[i] = last_valid_t
	for i in range(total_samples - 2, -1, -1):
		if fwd[i].length_squared() <= 1e-12:
			fwd[i] = fwd[i + 1]
	if fwd[0].length_squared() <= 1e-12:
		for i in total_samples:
			fwd[i] = Vector3.FORWARD

	var right := PackedVector3Array()
	var up := PackedVector3Array()
	right.resize(total_samples)
	up.resize(total_samples)

	var t0 := fwd[0]
	var hint := Vector3.UP if absf(t0.dot(Vector3.UP)) < 0.99 else Vector3.RIGHT
	var r0 := t0.cross(hint).normalized()
	right[0] = r0
	up[0] = r0.cross(t0).normalized()

	if mode == FrameMode.WORLD_UP:
		for i in range(1, total_samples):
			var ti := fwd[i]
			var ri := ti.cross(Vector3.UP)
			if ri.length_squared() > 1e-6:
				ri = ri.normalized()
			else:
				ri = _rmf_step(pos[i - 1], fwd[i - 1], right[i - 1], pos[i], ti)
			right[i] = ri
			up[i] = ri.cross(ti).normalized()
	else:
		for i in range(1, total_samples):
			var ri := _rmf_step(pos[i - 1], fwd[i - 1], right[i - 1], pos[i], fwd[i])
			right[i] = ri
			up[i] = ri.cross(fwd[i]).normalized()
		if snap.is_loop and total_samples >= 3:
			var last_i := total_samples - 1
			var r_end := right[last_i]
			if fwd[last_i].dot(t0) < 0.999999:
				r_end = _rmf_step(pos[last_i], fwd[last_i], r_end, pos[0], t0)
			var cos_a := clampf(r_end.dot(r0), -1.0, 1.0)
			var sin_a := r_end.cross(r0).dot(t0)
			var closure_twist := atan2(sin_a, cos_a)
			f.raw_closure_twist_rad = closure_twist
			if absf(closure_twist) > 1e-7:
				var inv_run := 1.0 / run
				for i in total_samples:
					var ang := closure_twist * (s[i] * inv_run)
					var ca := cos(ang)
					var sa := sin(ang)
					var r_cur := right[i]
					var u_cur := up[i]
					right[i] = (r_cur * ca - u_cur * sa).normalized()
					up[i] = (r_cur * sa + u_cur * ca).normalized()

	# Apply authored Curve3D roll tilt around forward tangent.
	for i in total_samples:
		var ang := tilts[i]
		if absf(ang) > 1e-7:
			var ca := cos(ang)
			var sa := sin(ang)
			var r_cur := right[i]
			var u_cur := up[i]
			right[i] = (r_cur * ca - u_cur * sa).normalized()
			up[i] = (r_cur * sa + u_cur * ca).normalized()

	f.total_length = run
	f.s = s
	f.pos = pos
	f.fwd = fwd
	f.right = right
	f.up = up
	return f


## One double-reflection Rotation Minimizing Frame step (Wang et al., 2008).
static func _rmf_step(p_curr: Vector3, t_curr: Vector3, r_curr: Vector3,
		p_next: Vector3, t_next: Vector3) -> Vector3:
	var v1 := p_next - p_curr
	var c1 := v1.dot(v1)
	var r_l := r_curr
	var t_l := t_curr
	if c1 > 1e-12:
		var k1 := 2.0 / c1
		r_l = r_curr - v1 * (k1 * v1.dot(r_curr))
		t_l = t_curr - v1 * (k1 * v1.dot(t_curr))
	var v2 := t_next - t_l
	var c2 := v2.dot(v2)
	var r_next := r_l - v2 * ((2.0 / c2) * v2.dot(r_l)) if c2 > 1e-12 else r_l
	r_next = r_next - t_next * r_next.dot(t_next)
	return r_next.normalized() if r_next.length_squared() > 1e-12 else r_curr


## Partitions a curve into stable ~`target_span_m` spans aligned to Bézier segment boundaries when possible,
## skipping zero-length segments and keeping existing buckets across control-point edits so unaffected spans never rebuild.
static func partition_spans(f: CurveFrames, target_span_m: float, prev_seg_count: int,
		prev_seg_starts: PackedInt32Array, prev_seg_ends: PackedInt32Array,
		prev_u_starts: PackedFloat32Array, prev_u_ends: PackedFloat32Array) -> Array[SpanRange]:
	var out: Array[SpanRange] = []
	if f.total_length <= 1e-6 or f.seg_count <= 0:
		return out
	# Reuse previous segment-to-span buckets when topology matches and no span grew excessively or collapsed.
	var prev_count := prev_seg_starts.size()
	if prev_count > 0 and prev_seg_count == f.seg_count:
		var valid_prev := true
		for i in prev_count:
			var a := prev_seg_starts[i]
			var b := prev_seg_ends[i]
			if a < 0 or b < a or b >= f.seg_count:
				valid_prev = false
				break
			var sr := _make_span_range(f, a, b, prev_u_starts[i], prev_u_ends[i])
			var slen := sr.s_end - sr.s_start
			if slen <= 1e-5 or slen > target_span_m * 1.5:
				valid_prev = false
				break
			out.append(sr)
		if valid_prev:
			return out
		out.clear()

	var seg := 0
	while seg < f.seg_count:
		var seg_len := f.seg_s_end[seg] - f.seg_s_start[seg]
		if seg_len <= 1e-5:
			seg += 1
			continue
		if seg_len > target_span_m * 1.25:
			var sub := maxi(1, roundi(seg_len / target_span_m))
			for k in sub:
				out.append(_make_span_range(f, seg, seg, float(k) / float(sub), float(k + 1) / float(sub)))
			seg += 1
		else:
			var start_seg := seg
			var last_non_empty := seg
			var accum := seg_len
			seg += 1
			while seg < f.seg_count:
				var next_len := f.seg_s_end[seg] - f.seg_s_start[seg]
				if next_len <= 1e-5:
					seg += 1
					continue
				if next_len > target_span_m * 1.25 or accum + next_len > target_span_m * 1.15:
					break
				accum += next_len
				last_non_empty = seg
				seg += 1
			out.append(_make_span_range(f, start_seg, last_non_empty, 0.0, 1.0))
	return out


static func _make_span_range(f: CurveFrames, seg_a: int, seg_b: int, u_a: float, u_b: float) -> SpanRange:
	var sr := SpanRange.new()
	sr.seg_start = seg_a
	sr.seg_end = seg_b
	sr.u_start = u_a
	sr.u_end = u_b
	if seg_a == seg_b and (u_a > 0.0 or u_b < 1.0):
		var a_s := f.seg_s_start[seg_a]
		var b_s := f.seg_s_end[seg_a]
		sr.s_start = lerpf(a_s, b_s, u_a)
		sr.s_end = lerpf(a_s, b_s, u_b)
	else:
		sr.s_start = f.seg_s_start[seg_a]
		sr.s_end = f.seg_s_end[seg_b]
	return sr


## Deterministic 64-bit hash of one span's curve frames (quantized to 1e-5 m) and build parameters.
static func hash_span_frames(f: CurveFrames, sr: SpanRange, param_hash: int) -> int:
	var h := mix64(param_hash ^ sr.seg_start * GOLDEN ^ sr.seg_end * FNV_PRIME)
	h = mix64(h ^ int(round((sr.s_end - sr.s_start) * 100000.0)) * GOLDEN)
	var i0 := f.seg_sample_start[sr.seg_start]
	var i1 := f.seg_sample_end[sr.seg_end]
	for i in range(i0, i1 + 1):
		if f.s[i] + 1e-5 < sr.s_start or f.s[i] - 1e-5 > sr.s_end:
			continue
		var p := f.pos[i]
		var r := f.right[i]
		var u := f.up[i]
		h = mix64(h ^ int(round(p.x * 100000.0)) ^ (int(round(p.y * 100000.0)) * GOLDEN) ^ (int(round(p.z * 100000.0)) * FNV_PRIME))
		h = mix64(h ^ int(round(r.x * 10000.0)) ^ (int(round(r.y * 10000.0)) * GOLDEN) ^ (int(round(r.z * 10000.0)) * FNV_PRIME))
		h = mix64(h ^ int(round(u.x * 10000.0)) ^ (int(round(u.y * 10000.0)) * GOLDEN) ^ (int(round(u.z * 10000.0)) * FNV_PRIME))
	return h


static func _sample_frame_at_s(f: CurveFrames, target_s: float, hint_idx: int) -> Array:
	var last := f.s.size() - 1
	if target_s <= f.s[0]:
		return [0, f.pos[0], f.right[0], f.up[0], f.fwd[0]]
	if target_s >= f.s[last]:
		return [last, f.pos[last], f.right[last], f.up[last], f.fwd[last]]
	var idx := clampi(hint_idx, 0, last - 1)
	while idx < last - 1 and f.s[idx + 1] < target_s:
		idx += 1
	while idx > 0 and f.s[idx] > target_s:
		idx -= 1
	var ds := f.s[idx + 1] - f.s[idx]
	var t := clampf((target_s - f.s[idx]) / ds, 0.0, 1.0) if ds > 1e-9 else 0.0
	var p := f.pos[idx].lerp(f.pos[idx + 1], t)
	var r := f.right[idx].lerp(f.right[idx + 1], t).normalized()
	var fv := f.fwd[idx].lerp(f.fwd[idx + 1], t).normalized()
	var u := r.cross(fv).normalized()
	r = fv.cross(u).normalized()
	return [idx, p, r, u, fv]


static func _execute_job(job: _SplineJob) -> void:
	var started := Time.get_ticks_usec()
	job.worker_thread_id = OS.get_thread_caller_id()
	if job.cancelled:
		return
	var frames := evaluate_curve_rmf(job.snap, job.sample_step, job.frame_mode, job.sag_height, job.sag_span_length)
	job.frames = frames
	if frames.total_length <= 1e-6:
		job.error = "zero_length_curve"
		job.worker_ms = (Time.get_ticks_usec() - started) / 1000.0
		return
	var ranges := partition_spans(frames, job.span_length, job.prev_seg_count,
			job.prev_seg_starts, job.prev_seg_ends, job.prev_u_starts, job.prev_u_ends)
	var span_count := ranges.size()
	job.span_results.resize(span_count)
	var can_reuse := not job.force_all and job.prev_hashes.size() == span_count
	for si in span_count:
		if job.cancelled:
			return
		var sr := ranges[si]
		var span_flags := (1 if si == 0 else 0) | (2 if si == span_count - 1 else 0) | (4 if frames.is_loop else 0)
		var sh := hash_span_frames(frames, sr, mix64(job.param_hash ^ span_flags * GOLDEN))
		var res := _SpanResult.new()
		res.span_index = si
		res.span_hash = sh
		res.s_start = sr.s_start
		res.s_end = sr.s_end
		res.seg_start = sr.seg_start
		res.seg_end = sr.seg_end
		res.u_start = sr.u_start
		res.u_end = sr.u_end
		if can_reuse and job.prev_hashes[si] == sh:
			res.reused = true
			job.span_results[si] = res
			continue
		_build_span_geometry(job, frames, sr, si, span_count, res)
		job.span_results[si] = res
	job.worker_ms = (Time.get_ticks_usec() - started) / 1000.0


static func _build_span_geometry(job: _SplineJob, f: CurveFrames, sr: SpanRange,
		span_idx: int, span_count: int, res: _SpanResult) -> void:
	var span_len := sr.s_end - sr.s_start
	if span_len <= 1e-6:
		return
	var tmpl := job.tmpl
	var piece_count: int
	var piece_len: float
	var tail_len := 0.0
	if job.stretch_to_fit:
		piece_count = maxi(1, roundi(span_len / tmpl.piece_length))
		piece_len = span_len / float(piece_count)
	else:
		piece_len = tmpl.piece_length
		piece_count = maxi(1, floori(span_len / piece_len))
		tail_len = span_len - float(piece_count) * piece_len
		if tail_len > 1e-4:
			piece_count += 1
		else:
			tail_len = 0.0

	# Build O(1) uniform arc-length grid for this span so vertex bending requires no binary search.
	var eff_step := maxf(job.sample_step, 0.05)
	if absf(job.sag_height) > 1e-6 and job.sag_span_length > 1e-4:
		eff_step = minf(eff_step, maxf(job.sag_span_length / 8.0, 0.05))
	var grid_steps := clampi(ceili(span_len / eff_step), 2, 2048)
	var grid_n := grid_steps + 1
	var gp := PackedVector3Array()
	var gr := PackedVector3Array()
	var gu := PackedVector3Array()
	var gfwd := PackedVector3Array()
	gp.resize(grid_n)
	gr.resize(grid_n)
	gu.resize(grid_n)
	gfwd.resize(grid_n)
	var hint := f.seg_sample_start[sr.seg_start]
	for g in grid_n:
		var ts := sr.s_start + span_len * (float(g) / float(grid_steps))
		if g == 0:
			ts = sr.s_start
		elif g == grid_steps:
			ts = sr.s_end
		var sample := _sample_frame_at_s(f, ts, hint)
		hint = int(sample[0])
		gp[g] = sample[1] as Vector3
		gr[g] = sample[2] as Vector3
		gu[g] = sample[3] as Vector3
		gfwd[g] = sample[4] as Vector3
	var inv_grid_step := float(grid_steps) / span_len

	# Determine caps and joins belonging to this span.
	var add_start_cap := (span_idx == 0) and (not f.is_loop or job.caps_on_loop) and not tmpl.start_cap_surfaces.is_empty()
	var add_end_cap := (span_idx == span_count - 1) and (not f.is_loop or job.caps_on_loop) and not tmpl.end_cap_surfaces.is_empty()
	var join_ds := PackedFloat32Array()
	if not tmpl.join_surfaces.is_empty():
		if span_idx > 0 or f.is_loop:
			join_ds.append(0.0)
		for p in range(1, piece_count):
			join_ds.append(minf(float(p) * piece_len, span_len))

	# Count output vertices & indices per material slot so every buffer is allocated exactly once.
	var mat_count := tmpl.materials.size()
	var slot_vcount := PackedInt32Array()
	var slot_icount := PackedInt32Array()
	var slot_has_uv: Array[bool] = []
	slot_vcount.resize(mat_count)
	slot_icount.resize(mat_count)
	slot_has_uv.resize(mat_count)
	for m in mat_count:
		slot_vcount[m] = 0
		slot_icount[m] = 0
		slot_has_uv[m] = false

	for st in tmpl.body_surfaces:
		slot_vcount[st.mat_slot] += st.lx.size() * piece_count
		slot_icount[st.mat_slot] += st.indices.size() * piece_count
		if st.has_uv:
			slot_has_uv[st.mat_slot] = true
	if add_start_cap:
		for st in tmpl.start_cap_surfaces:
			slot_vcount[st.mat_slot] += st.lx.size()
			slot_icount[st.mat_slot] += st.indices.size()
			if st.has_uv:
				slot_has_uv[st.mat_slot] = true
	if add_end_cap:
		for st in tmpl.end_cap_surfaces:
			slot_vcount[st.mat_slot] += st.lx.size()
			slot_icount[st.mat_slot] += st.indices.size()
			if st.has_uv:
				slot_has_uv[st.mat_slot] = true
	if not join_ds.is_empty():
		var jc := join_ds.size()
		for st in tmpl.join_surfaces:
			slot_vcount[st.mat_slot] += st.lx.size() * jc
			slot_icount[st.mat_slot] += st.indices.size() * jc
			if st.has_uv:
				slot_has_uv[st.mat_slot] = true

	var slot_to_out := PackedInt32Array()
	slot_to_out.resize(mat_count)
	var out_v_cur: Array[int] = []
	var out_i_cur: Array[int] = []
	for m in mat_count:
		if slot_vcount[m] <= 0 or slot_icount[m] <= 0:
			slot_to_out[m] = -1
			continue
		var oi := res.surface_slots.size()
		slot_to_out[m] = oi
		res.surface_slots.append(m)
		var vp := PackedVector3Array()
		var vn := PackedVector3Array()
		var vu := PackedVector2Array()
		var vi := PackedInt32Array()
		vp.resize(slot_vcount[m])
		vn.resize(slot_vcount[m])
		if slot_has_uv[m]:
			vu.resize(slot_vcount[m])
		vi.resize(slot_icount[m])
		res.surface_pos.append(vp)
		res.surface_nrm.append(vn)
		res.surface_uv.append(vu)
		res.surface_idx.append(vi)
		res.surface_has_uv.append(slot_has_uv[m])
		out_v_cur.append(0)
		out_i_cur.append(0)

	# Bend body pieces using per-station frame interpolation (O(1) grid lookup, zero inner-loop calls).
	var st_p := PackedVector3Array()
	var st_r := PackedVector3Array()
	var st_u := PackedVector3Array()
	var st_f := PackedVector3Array()
	var inv_src_len := 1.0 / tmpl.piece_length
	for st in tmpl.body_surfaces:
		var oi := slot_to_out[st.mat_slot]
		if oi < 0:
			continue
		var out_pos: PackedVector3Array = res.surface_pos[oi]
		var out_nrm: PackedVector3Array = res.surface_nrm[oi]
		var out_uv: PackedVector2Array = res.surface_uv[oi]
		var out_idx: PackedInt32Array = res.surface_idx[oi]
		var write_uv := res.surface_has_uv[oi]
		var vc := st.lx.size()
		var ic := st.indices.size()
		var sc := st.station_u.size()
		st_p.resize(sc)
		st_r.resize(sc)
		st_u.resize(sc)
		st_f.resize(sc)
		var v_cur := out_v_cur[oi]
		var i_cur := out_i_cur[oi]
		var src_lx := st.lx
		var src_ly := st.ly
		var src_n := st.normals
		var src_uv := st.uvs
		var src_idx := st.indices
		var v_st := st.vert_station
		var su_arr := st.station_u
		var tile_uv := job.tile_uv

		for p in piece_count:
			if job.cancelled:
				return
			var d0 := float(p) * piece_len
			var cur_len := tail_len if (tail_len > 0.0 and p == piece_count - 1) else piece_len
			var d1 := span_len if (p == piece_count - 1) else d0 + cur_len
			var actual_len := d1 - d0
			for s_idx in sc:
				var u_frac := su_arr[s_idx]
				var d := d0 if u_frac <= 0.0 else (d1 if u_frac >= 1.0 else d0 + u_frac * actual_len)
				var gf := d * inv_grid_step
				var gi := int(gf)
				if gi >= grid_steps:
					gi = grid_steps - 1
					gf = 1.0
				else:
					gf -= float(gi)
				st_p[s_idx] = gp[gi].lerp(gp[gi + 1], gf)
				var rx := gr[gi].lerp(gr[gi + 1], gf).normalized()
				var fz := gfwd[gi].lerp(gfwd[gi + 1], gf).normalized()
				var uy := rx.cross(fz).normalized()
				rx = fz.cross(uy).normalized()
				st_r[s_idx] = rx
				st_u[s_idx] = uy
				st_f[s_idx] = fz

			var v_base := v_cur
			for k in vc:
				var sid := v_st[k]
				var rx := st_r[sid]
				var uy := st_u[sid]
				var fz := st_f[sid]
				out_pos[v_cur] = st_p[sid] + rx * src_lx[k] + uy * src_ly[k]
				var sn := src_n[k]
				out_nrm[v_cur] = rx * sn.x + uy * sn.y + fz * sn.z
				if write_uv:
					if st.has_uv:
						var uv := src_uv[k]
						if tile_uv:
							uv.y = (d0 + su_arr[sid] * actual_len) * inv_src_len
						out_uv[v_cur] = uv
					else:
						out_uv[v_cur] = Vector2.ZERO
				v_cur += 1
			for k in ic:
				out_idx[i_cur] = v_base + src_idx[k]
				i_cur += 1

		res.surface_pos[oi] = out_pos
		res.surface_nrm[oi] = out_nrm
		if write_uv:
			res.surface_uv[oi] = out_uv
		res.surface_idx[oi] = out_idx
		out_v_cur[oi] = v_cur
		out_i_cur[oi] = i_cur

	if add_start_cap:
		_append_rigid_mesh(tmpl.start_cap_surfaces, gp[0], gr[0], gu[0], gfwd[0],
				slot_to_out, res, out_v_cur, out_i_cur)
	if add_end_cap:
		_append_rigid_mesh(tmpl.end_cap_surfaces, gp[grid_steps], gr[grid_steps], gu[grid_steps], gfwd[grid_steps],
				slot_to_out, res, out_v_cur, out_i_cur)
	for jd in join_ds:
		var gf := jd * inv_grid_step
		var gi := int(gf)
		if gi >= grid_steps:
			gi = grid_steps - 1
			gf = 1.0
		else:
			gf -= float(gi)
		var jp := gp[gi].lerp(gp[gi + 1], gf)
		var jr := gr[gi].lerp(gr[gi + 1], gf).normalized()
		var jf := gfwd[gi].lerp(gfwd[gi + 1], gf).normalized()
		var ju := jr.cross(jf).normalized()
		jr = jf.cross(ju).normalized()
		_append_rigid_mesh(tmpl.join_surfaces, jp, jr, ju, jf, slot_to_out, res, out_v_cur, out_i_cur)

	var v_tot := 0
	var i_tot := 0
	for oi in res.surface_slots.size():
		v_tot += res.surface_pos[oi].size()
		i_tot += res.surface_idx[oi].size()
	res.vertex_count = v_tot
	res.triangle_count = i_tot / 3

	if job.generate_collision:
		if not tmpl.col_surfaces.is_empty():
			res.col_faces = _build_proxy_collision(tmpl.col_surfaces, gp, gr, gfwd, grid_steps,
					inv_grid_step, piece_count, piece_len, tail_len, span_len)
		else:
			var faces := PackedVector3Array()
			faces.resize(i_tot)
			var f_cur := 0
			for oi in res.surface_slots.size():
				var vp: PackedVector3Array = res.surface_pos[oi]
				var vi: PackedInt32Array = res.surface_idx[oi]
				for k in vi.size():
					faces[f_cur] = vp[vi[k]]
					f_cur += 1
			res.col_faces = faces


static func _append_rigid_mesh(surfaces: Array[_SurfaceTemplate], fp: Vector3, fr: Vector3,
		fu: Vector3, ff: Vector3, slot_to_out: PackedInt32Array, res: _SpanResult,
		out_v_cur: Array[int], out_i_cur: Array[int]) -> void:
	for st in surfaces:
		var oi := slot_to_out[st.mat_slot]
		if oi < 0:
			continue
		var out_pos: PackedVector3Array = res.surface_pos[oi]
		var out_nrm: PackedVector3Array = res.surface_nrm[oi]
		var out_uv: PackedVector2Array = res.surface_uv[oi]
		var out_idx: PackedInt32Array = res.surface_idx[oi]
		var write_uv := res.surface_has_uv[oi]
		var v_base := out_v_cur[oi]
		var v_cur := v_base
		var i_cur := out_i_cur[oi]
		for k in st.lx.size():
			out_pos[v_cur] = fp + fr * st.lx[k] + fu * st.ly[k] + ff * st.lf[k]
			var sn := st.normals[k]
			out_nrm[v_cur] = fr * sn.x + fu * sn.y + ff * sn.z
			if write_uv:
				out_uv[v_cur] = st.uvs[k] if st.has_uv else Vector2.ZERO
			v_cur += 1
		for k in st.indices.size():
			out_idx[i_cur] = v_base + st.indices[k]
			i_cur += 1
		res.surface_pos[oi] = out_pos
		res.surface_nrm[oi] = out_nrm
		if write_uv:
			res.surface_uv[oi] = out_uv
		res.surface_idx[oi] = out_idx
		out_v_cur[oi] = v_cur
		out_i_cur[oi] = i_cur


static func _build_proxy_collision(col_surfaces: Array[_SurfaceTemplate], gp: PackedVector3Array,
		gr: PackedVector3Array, gfwd: PackedVector3Array, grid_steps: int, inv_grid_step: float,
		piece_count: int, piece_len: float, tail_len: float, span_len: float) -> PackedVector3Array:
	var total_idx := 0
	for st in col_surfaces:
		total_idx += st.indices.size() * piece_count
	var faces := PackedVector3Array()
	faces.resize(total_idx)
	var f_cur := 0
	var tmp_v := PackedVector3Array()
	for st in col_surfaces:
		var vc := st.lx.size()
		tmp_v.resize(vc)
		for p in piece_count:
			var d0 := float(p) * piece_len
			var cur_len := tail_len if (tail_len > 0.0 and p == piece_count - 1) else piece_len
			var d1 := span_len if (p == piece_count - 1) else d0 + cur_len
			var actual_len := d1 - d0
			for k in vc:
				var u_frac := st.station_u[st.vert_station[k]]
				var d := d0 if u_frac <= 0.0 else (d1 if u_frac >= 1.0 else d0 + u_frac * actual_len)
				var gf := d * inv_grid_step
				var gi := int(gf)
				if gi >= grid_steps:
					gi = grid_steps - 1
					gf = 1.0
				else:
					gf -= float(gi)
				var cp := gp[gi].lerp(gp[gi + 1], gf)
				var rx := gr[gi].lerp(gr[gi + 1], gf).normalized()
				var fz := gfwd[gi].lerp(gfwd[gi + 1], gf).normalized()
				var uy := rx.cross(fz).normalized()
				rx = fz.cross(uy).normalized()
				tmp_v[k] = cp + rx * st.lx[k] + uy * st.ly[k]
			for k in st.indices.size():
				faces[f_cur] = tmp_v[st.indices[k]]
				f_cur += 1
	return faces
