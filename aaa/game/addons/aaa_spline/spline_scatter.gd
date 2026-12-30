@tool
class_name AaaSplineScatter
extends Node3D
## Scatters repeated meshes (posts, lamps, bollards) along a `Curve3D` in chunked `MultiMeshInstance3D` spans (G26, G6).
##
## Uses the same stable 100 m span partitioning and Rotation Minimizing Frames as `AaaSplineMesh`, producing at
## most one `MultiMeshInstance3D` draw call per mesh and 100 m span. Editing one control point rebuilds only the
## affected span(s). Deterministic SplitMix64 hashing guarantees identical placement for the same seed and curve.
## Placement computation runs off the main thread on `WorkerThreadPool`; when idle, `_process` is disabled.

signal scatter_rebuilt(rebuilt_spans: PackedInt32Array)

const SplineMesh := preload("res://addons/aaa_spline/spline_mesh.gd")
const GOLDEN := 0x517cc1b727220a95
const FNV_PRIME := 0x100000001b3
const INV_2_53 := 1.0 / 9007199254740992.0

## Curve to follow. Falls back to parent `Path3D.curve` when null.
@export var curve: Curve3D:
	set(value):
		if curve == value:
			return
		_disconnect_curve()
		curve = value
		_connect_curve()
		_schedule_auto_rebuild()

## Meshes to scatter (one `MultiMeshInstance3D` per mesh and span).
@export var meshes: Array[Mesh] = []:
	set(value):
		meshes = value
		_schedule_auto_rebuild()

## Optional per-mesh selection weights (equal weights when empty).
@export var weights := PackedFloat32Array():
	set(value):
		weights = value
		_schedule_auto_rebuild()

## Nominal distance between scattered instances along the curve, in metres.
@export_range(0.1, 500.0, 0.1) var spacing := 4.0:
	set(value):
		var v := clampf(value, 0.1, 500.0) if is_finite(value) else 4.0
		if is_equal_approx(spacing, v):
			return
		spacing = v
		_schedule_auto_rebuild()

## Target arc length per MultiMesh chunk, in metres.
@export_range(5.0, 1000.0, 1.0) var span_length := 100.0:
	set(value):
		var v := clampf(value, 5.0, 1000.0) if is_finite(value) else 100.0
		if is_equal_approx(span_length, v):
			return
		span_length = v
		_schedule_auto_rebuild()

## Curve frame sampling interval, in metres.
@export_range(0.05, 10.0, 0.05) var sample_step := 0.5:
	set(value):
		var v := clampf(value, 0.05, 10.0) if is_finite(value) else 0.5
		if is_equal_approx(sample_step, v):
			return
		sample_step = v
		_schedule_auto_rebuild()

## Lateral offset from the curve centreline along frame right (`+X`), in metres.
@export var lateral_offset := 0.0:
	set(value):
		var v := value if is_finite(value) else 0.0
		if is_equal_approx(lateral_offset, v):
			return
		lateral_offset = v
		_schedule_auto_rebuild()

## Vertical offset along frame up (when `align_to_slope`) or world `+Y`, in metres.
@export var vertical_offset := 0.0:
	set(value):
		var v := value if is_finite(value) else 0.0
		if is_equal_approx(vertical_offset, v):
			return
		vertical_offset = v
		_schedule_auto_rebuild()

## Place instances symmetrically at `+lateral_offset` and `-lateral_offset`.
@export var both_sides := false:
	set(value):
		if both_sides == value:
			return
		both_sides = value
		_schedule_auto_rebuild()

## Tilt instances with the curve's RMF up axis; false keeps posts and lamps upright (world `+Y`).
@export var align_to_slope := false:
	set(value):
		if align_to_slope == value:
			return
		align_to_slope = value
		_schedule_auto_rebuild()

## Rotate opposite-side (`-lateral_offset`) instances 180 degrees around local Y so overhangs face the path.
@export var face_inward := false:
	set(value):
		if face_inward == value:
			return
		face_inward = value
		_schedule_auto_rebuild()

## Place an instance at the start and end of open curves (never duplicated at loop closure).
@export var include_endpoints := true:
	set(value):
		if include_endpoints == value:
			return
		include_endpoints = value
		_schedule_auto_rebuild()

## Stretch interval slightly within each span so instances meet cleanly at every span boundary.
@export var fit_to_span := true:
	set(value):
		if fit_to_span == value:
			return
		fit_to_span = value
		_schedule_auto_rebuild()

## Frame transport mode: `0 = RMF`, `1 = WORLD_UP`.
@export var frame_mode: int = SplineMesh.FrameMode.RMF:
	set(value):
		if frame_mode == value:
			return
		frame_mode = value
		_schedule_auto_rebuild()

## Deterministic seed controlling weighted mesh picks, yaw, scale and longitudinal jitter.
@export var scatter_seed := 1:
	set(value):
		if scatter_seed == value:
			return
		scatter_seed = value
		_schedule_auto_rebuild()

## Random yaw jitter in degrees (`+-yaw_jitter_degrees`).
@export_range(0.0, 180.0, 0.5) var yaw_jitter_degrees := 0.0:
	set(value):
		var v := clampf(value, 0.0, 180.0) if is_finite(value) else 0.0
		if is_equal_approx(yaw_jitter_degrees, v):
			return
		yaw_jitter_degrees = v
		_schedule_auto_rebuild()

## Minimum uniform random scale.
@export_range(0.05, 20.0, 0.05) var scale_min := 1.0:
	set(value):
		var v := clampf(value, 0.05, 20.0) if is_finite(value) else 1.0
		if is_equal_approx(scale_min, v):
			return
		scale_min = v
		_schedule_auto_rebuild()

## Maximum uniform random scale.
@export_range(0.05, 20.0, 0.05) var scale_max := 1.0:
	set(value):
		var v := clampf(value, 0.05, 20.0) if is_finite(value) else 1.0
		if is_equal_approx(scale_max, v):
			return
		scale_max = v
		_schedule_auto_rebuild()

## Longitudinal position jitter in metres (clamped internally to 45 % of spacing).
@export_range(0.0, 50.0, 0.05) var offset_jitter := 0.0:
	set(value):
		var v := maxf(value, 0.0) if is_finite(value) else 0.0
		if is_equal_approx(offset_jitter, v):
			return
		offset_jitter = v
		_schedule_auto_rebuild()

## Run scatter computation off the main thread when rebuilt automatically.
@export var use_threads := true
## Rebuild automatically when the curve or exported parameters change.
@export var auto_rebuild := true
## Draw static debug axes at each scattered instance (zero per-frame cost).
@export var debug_view := false:
	set(value):
		if debug_view == value:
			return
		debug_view = value
		_refresh_debug_mesh()


class _SpanScatterResult extends RefCounted:
	var span_index := 0
	var span_hash := 0
	var reused := false
	var seg_start := 0
	var seg_end := 0
	var u_start := 0.0
	var u_end := 1.0
	var buckets: Array[Array] = []  # mesh_slot -> Array of Transform3D
	var instance_count := 0


class _ScatterJob extends RefCounted:
	var generation := 0
	var cancelled := false
	var snap: SplineMesh.CurveSnapshot
	var meshes: Array[Mesh] = []
	var mesh_count := 0
	var cdf := PackedFloat32Array()
	var spacing := 4.0
	var span_length := 100.0
	var sample_step := 0.5
	var lateral_offset := 0.0
	var vertical_offset := 0.0
	var both_sides := false
	var align_to_slope := false
	var face_inward := false
	var include_endpoints := true
	var fit_to_span := true
	var frame_mode := 0
	var scatter_seed := 1
	var yaw_jitter_rad := 0.0
	var scale_min := 1.0
	var scale_max := 1.0
	var offset_jitter := 0.0
	var force_all := false
	var param_hash := 0
	var prev_seg_count := 0
	var prev_hashes := PackedInt64Array()
	var prev_seg_starts := PackedInt32Array()
	var prev_seg_ends := PackedInt32Array()
	var prev_u_starts := PackedFloat32Array()
	var prev_u_ends := PackedFloat32Array()
	var span_results: Array[_SpanScatterResult] = []
	var worker_ms := 0.0
	var worker_thread_id := 0
	var error := ""

	static func execute(job: _ScatterJob) -> void:
		AaaSplineScatter._execute_job(job)


class _ScatterSpanNode extends RefCounted:
	var nodes: Array[MultiMeshInstance3D] = []
	var transforms: Array[Transform3D] = []
	var span_hash := 0
	var seg_start := 0
	var seg_end := 0
	var u_start := 0.0
	var u_end := 1.0
	var instance_count := 0


var _bound_curve: Curve3D
var _last_built_curve: Curve3D
var _spans: Array[_ScatterSpanNode] = []
var _last_span_length := -1.0
var _last_seg_count := -1
var _debug_mesh_inst: MeshInstance3D
var _task_id := -1
var _active_job: _ScatterJob
var _retired_tasks: Array[int] = []
var _generation := 0
var _build_commits := 0
var _auto_queued := false
var _needs_rebuild := false
var _process_calls := 0
var _last_stats := {
	"spans": 0, "rebuilt_spans": PackedInt32Array(), "instances": 0, "draw_calls": 0,
	"worker_ms": 0.0, "commit_ms": 0.0, "worker_thread_id": 0, "main_thread_id": 0, "error": "",
}


func _init() -> void:
	set_process(false)
	set_physics_process(false)


func _ready() -> void:
	set_process(false)
	set_physics_process(false)
	_connect_curve()
	if auto_rebuild and _spans.is_empty() and effective_curve() != null and not meshes.is_empty():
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


func effective_curve() -> Curve3D:
	if curve != null:
		return curve
	var p := get_parent()
	if p != null and is_instance_valid(p) and p is Path3D:
		return (p as Path3D).curve
	return null


## True when this node is currently listening to `c.changed`.
func is_bound_to_curve(c: Curve3D) -> bool:
	return c != null and _bound_curve == c and is_instance_valid(c) and c.changed.is_connected(_on_curve_changed)


## Synchronously builds or updates only changed scatter spans.
func rebuild(force_all: bool = false) -> PackedInt32Array:
	_cancel_and_wait()
	_auto_queued = false
	_needs_rebuild = false
	var job := _prepare_job(force_all)
	if job == null:
		return PackedInt32Array()
	_ScatterJob.execute(job)
	return _commit_job(job)


## Launches scatter placement off the main thread via `WorkerThreadPool` without stalling on superseded tasks.
func rebuild_async(force_all: bool = false) -> bool:
	_retire_active_async()
	_auto_queued = false
	_needs_rebuild = false
	var job := _prepare_job(force_all)
	if job == null:
		return false
	_active_job = job
	_task_id = WorkerThreadPool.add_task(_ScatterJob.execute.bind(job), false, "AaaSplineScatter rebuild")
	set_process(true)
	return true


func is_building() -> bool:
	return _task_id != -1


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


func clear() -> void:
	_cancel_and_wait()
	_auto_queued = false
	_needs_rebuild = false
	_free_all_spans()
	_last_built_curve = null
	_last_span_length = -1.0
	_last_seg_count = -1
	_free_debug_mesh()
	_last_stats = {
		"spans": 0, "rebuilt_spans": PackedInt32Array(), "instances": 0, "draw_calls": 0,
		"worker_ms": 0.0, "commit_ms": 0.0, "worker_thread_id": 0,
		"main_thread_id": OS.get_main_thread_id(), "error": "",
	}


func get_span_count() -> int:
	return _spans.size()


func get_span_multimeshes(span_index: int) -> Array[MultiMeshInstance3D]:
	if span_index < 0 or span_index >= _spans.size():
		return []
	return _spans[span_index].nodes.duplicate()


## Returns the exact `Transform3D` list uploaded for `span_index` (readable even under `--headless` dummy renderer).
func get_span_transforms(span_index: int) -> Array[Transform3D]:
	if span_index < 0 or span_index >= _spans.size():
		return []
	return _spans[span_index].transforms.duplicate()


func get_draw_call_count() -> int:
	var total := 0
	for sp in _spans:
		total += sp.nodes.size()
	return total


func get_instance_count() -> int:
	var total := 0
	for sp in _spans:
		total += sp.instance_count
	return total


func get_instance_transforms() -> Array[Transform3D]:
	var out: Array[Transform3D] = []
	for sp in _spans:
		out.append_array(sp.transforms)
	return out


func get_stats() -> Dictionary:
	return _last_stats.duplicate(true)


func get_process_call_count() -> int:
	return _process_calls


func get_build_commit_count() -> int:
	return _build_commits


func get_retired_task_count() -> int:
	return _retired_tasks.size()


## Deterministic SHA-256 over every scattered instance transform across all spans.
func scatter_sha256() -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	var header := PackedInt32Array([_spans.size(), get_instance_count()])
	ctx.update(header.to_byte_array())
	for sp in _spans:
		var buf := PackedFloat32Array()
		buf.resize(sp.transforms.size() * 12)
		for i in sp.transforms.size():
			var xf := sp.transforms[i]
			var base := i * 12
			buf[base] = xf.basis.x.x
			buf[base + 1] = xf.basis.x.y
			buf[base + 2] = xf.basis.x.z
			buf[base + 3] = xf.basis.y.x
			buf[base + 4] = xf.basis.y.y
			buf[base + 5] = xf.basis.y.z
			buf[base + 6] = xf.basis.z.x
			buf[base + 7] = xf.basis.z.y
			buf[base + 8] = xf.basis.z.z
			buf[base + 9] = xf.origin.x
			buf[base + 10] = xf.origin.y
			buf[base + 11] = xf.origin.z
		if not buf.is_empty():
			ctx.update(buf.to_byte_array())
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


## Pairs non-null meshes with their corresponding weights so `null` slots never misalign downstream weights.
func _extract_paired_meshes_and_cdf() -> Dictionary:
	var valid_m: Array[Mesh] = []
	var valid_w := PackedFloat32Array()
	for i in meshes.size():
		var m := meshes[i]
		if m == null:
			continue
		valid_m.append(m)
		var w := weights[i] if i < weights.size() and is_finite(weights[i]) and weights[i] > 0.0 else 1.0
		valid_w.append(w)
	var cdf := PackedFloat32Array()
	var count := valid_m.size()
	if count > 0:
		cdf.resize(count)
		var total := 0.0
		for w in valid_w:
			total += w
		var run := 0.0
		for i in count:
			run += valid_w[i] / total
			cdf[i] = run
		cdf[count - 1] = 1.0
	return {"meshes": valid_m, "cdf": cdf}


func _prepare_job(force_all: bool) -> _ScatterJob:
	_connect_curve()
	var c := effective_curve()
	var paired := _extract_paired_meshes_and_cdf()
	var valid_m: Array[Mesh] = paired["meshes"]
	var cdf: PackedFloat32Array = paired["cdf"]
	if c == null or valid_m.is_empty():
		clear()
		_last_stats["error"] = "missing_curve_or_meshes"
		scatter_rebuilt.emit(PackedInt32Array())
		return null
	var snap := SplineMesh.snapshot_curve(c)
	if not snap.valid:
		clear()
		_last_stats["error"] = snap.error
		scatter_rebuilt.emit(PackedInt32Array())
		return null
	var job := _ScatterJob.new()
	_generation += 1
	job.generation = _generation
	job.snap = snap
	job.meshes = valid_m
	job.mesh_count = valid_m.size()
	job.cdf = cdf
	job.spacing = spacing
	job.span_length = span_length
	job.sample_step = sample_step
	job.lateral_offset = lateral_offset
	job.vertical_offset = vertical_offset
	job.both_sides = both_sides
	job.align_to_slope = align_to_slope
	job.face_inward = face_inward
	job.include_endpoints = include_endpoints
	job.fit_to_span = fit_to_span
	job.frame_mode = frame_mode
	job.scatter_seed = scatter_seed
	job.yaw_jitter_rad = deg_to_rad(yaw_jitter_degrees)
	job.scale_min = minf(scale_min, scale_max)
	job.scale_max = maxf(scale_min, scale_max)
	job.offset_jitter = minf(offset_jitter, spacing * 0.45)
	job.force_all = force_all
	job.param_hash = _compute_param_hash(valid_m, cdf)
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
			var alive := true
			for n in sp.nodes:
				if n == null or not is_instance_valid(n):
					alive = false
					break
			job.prev_hashes[i] = sp.span_hash if alive else 0
			job.prev_seg_starts[i] = sp.seg_start
			job.prev_seg_ends[i] = sp.seg_end
			job.prev_u_starts[i] = sp.u_start
			job.prev_u_ends[i] = sp.u_end
	return job


func _compute_param_hash(valid_m: Array[Mesh], cdf: PackedFloat32Array) -> int:
	var h := SplineMesh.mix64(scatter_seed ^ (int(frame_mode) * GOLDEN))
	h = SplineMesh.mix64(h ^ (int(round(spacing * 10000.0)) * FNV_PRIME))
	h = SplineMesh.mix64(h ^ (int(round(span_length * 1000.0)) * GOLDEN))
	h = SplineMesh.mix64(h ^ (int(round(sample_step * 10000.0)) * FNV_PRIME))
	h = SplineMesh.mix64(h ^ (int(round(lateral_offset * 10000.0)) * FNV_PRIME))
	h = SplineMesh.mix64(h ^ (int(round(vertical_offset * 10000.0)) * GOLDEN))
	h = SplineMesh.mix64(h ^ (int(round(yaw_jitter_degrees * 1000.0)) * FNV_PRIME))
	h = SplineMesh.mix64(h ^ (int(round(scale_min * 10000.0)) * GOLDEN) ^ (int(round(scale_max * 10000.0)) * FNV_PRIME))
	h = SplineMesh.mix64(h ^ (int(round(offset_jitter * 10000.0)) * GOLDEN))
	var flags := (1 if both_sides else 0) | (2 if align_to_slope else 0) | (4 if face_inward else 0) \
			| (8 if include_endpoints else 0) | (16 if fit_to_span else 0)
	h = SplineMesh.mix64(h ^ (flags * GOLDEN))
	for m in valid_m:
		h = SplineMesh.mix64(h ^ m.get_instance_id())
	for c_val in cdf:
		h = SplineMesh.mix64(h ^ (int(round(c_val * 1000000.0)) * FNV_PRIME))
	return h


func _commit_job(job: _ScatterJob) -> PackedInt32Array:
	var commit_start := Time.get_ticks_usec()
	var valid_m: Array[Mesh] = job.meshes
	if not job.error.is_empty() or job.span_results.is_empty() or valid_m.is_empty():
		_free_all_spans()
		_free_debug_mesh()
		_last_stats = {
			"spans": 0, "rebuilt_spans": PackedInt32Array(), "instances": 0, "draw_calls": 0,
			"worker_ms": job.worker_ms, "commit_ms": (Time.get_ticks_usec() - commit_start) / 1000.0,
			"worker_thread_id": job.worker_thread_id, "main_thread_id": OS.get_main_thread_id(),
			"error": job.error,
		}
		scatter_rebuilt.emit(PackedInt32Array())
		return PackedInt32Array()

	var new_count := job.span_results.size()
	while _spans.size() > new_count:
		var removed: _ScatterSpanNode = _spans.pop_back()
		_free_span_node(removed)
	while _spans.size() < new_count:
		_spans.append(_ScatterSpanNode.new())

	var rebuilt_indices := PackedInt32Array()
	var total_inst := 0
	var total_draws := 0
	for si in new_count:
		var res: _SpanScatterResult = job.span_results[si]
		var sp: _ScatterSpanNode = _spans[si]
		if res.reused:
			total_inst += sp.instance_count
			total_draws += sp.nodes.size()
			continue
		rebuilt_indices.append(si)
		_free_span_node(sp)
		sp.span_hash = res.span_hash
		sp.seg_start = res.seg_start
		sp.seg_end = res.seg_end
		sp.u_start = res.u_start
		sp.u_end = res.u_end
		sp.transforms.clear()
		var built_inst := 0
		for mi in mini(res.buckets.size(), valid_m.size()):
			var xforms: Array = res.buckets[mi]
			if xforms.is_empty():
				continue
			var mm := MultiMesh.new()
			mm.transform_format = MultiMesh.TRANSFORM_3D
			mm.mesh = valid_m[mi]
			mm.instance_count = xforms.size()
			for idx in xforms.size():
				var xf: Transform3D = xforms[idx]
				mm.set_instance_transform(idx, xf)
				sp.transforms.append(xf)
			built_inst += xforms.size()
			var mmi := MultiMeshInstance3D.new()
			mmi.name = "ScatterSpan_%d_%d" % [si, mi]
			mmi.multimesh = mm
			mmi.set_meta(&"aaa_spline_scatter_span", si)
			add_child(mmi, false, Node.INTERNAL_MODE_FRONT)
			sp.nodes.append(mmi)
		sp.instance_count = built_inst
		total_inst += sp.instance_count
		total_draws += sp.nodes.size()

	_last_built_curve = effective_curve()
	_last_span_length = job.span_length
	_last_seg_count = job.snap.seg_count
	_needs_rebuild = false
	_build_commits += 1
	_refresh_debug_mesh()
	var commit_ms := (Time.get_ticks_usec() - commit_start) / 1000.0
	_last_stats = {
		"spans": new_count,
		"rebuilt_spans": rebuilt_indices,
		"instances": total_inst,
		"draw_calls": total_draws,
		"worker_ms": job.worker_ms,
		"commit_ms": commit_ms,
		"worker_thread_id": job.worker_thread_id,
		"main_thread_id": OS.get_main_thread_id(),
		"error": "",
	}
	scatter_rebuilt.emit(rebuilt_indices)
	return rebuilt_indices


func _free_span_node(sp: _ScatterSpanNode) -> void:
	for n in sp.nodes:
		if n != null and is_instance_valid(n):
			if n.get_parent() == self:
				remove_child(n)
			n.free()
	sp.nodes.clear()
	sp.transforms.clear()
	sp.instance_count = 0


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


func _refresh_debug_mesh() -> void:
	if not debug_view or get_instance_count() == 0:
		_free_debug_mesh()
		return
	var verts := PackedVector3Array()
	var colors := PackedColorArray()
	var tick := 0.5
	for sp in _spans:
		for xf in sp.transforms:
			var p := xf.origin
			verts.append(p)
			verts.append(p + xf.basis.y.normalized() * tick)
			colors.append(Color.CYAN)
			colors.append(Color.CYAN)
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
		_debug_mesh_inst.name = "ScatterDebugView"
		_debug_mesh_inst.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(_debug_mesh_inst, false, Node.INTERNAL_MODE_FRONT)
	_debug_mesh_inst.mesh = am


static func _draw_u(seed_val: int, key_a: int, key_b: int, channel: int) -> float:
	var h := SplineMesh.mix64(seed_val ^ (SplineMesh.mix64(key_a) * GOLDEN) ^ (key_b * FNV_PRIME) ^ (channel * GOLDEN))
	return float((h >> 11) & 0x1fffffffffffff) * INV_2_53


static func _pick_cdf(cdf: PackedFloat32Array, u: float) -> int:
	var last := cdf.size() - 1
	for i in last:
		if u < cdf[i]:
			return i
	return last


static func _execute_job(job: _ScatterJob) -> void:
	var started := Time.get_ticks_usec()
	job.worker_thread_id = OS.get_thread_caller_id()
	if job.cancelled:
		return
	var frames := SplineMesh.evaluate_curve_rmf(job.snap, job.sample_step, job.frame_mode)
	if frames.total_length <= 1e-6:
		job.error = "zero_length_curve"
		job.worker_ms = (Time.get_ticks_usec() - started) / 1000.0
		return
	var ranges := SplineMesh.partition_spans(frames, job.span_length, job.prev_seg_count,
			job.prev_seg_starts, job.prev_seg_ends, job.prev_u_starts, job.prev_u_ends)
	var span_count := ranges.size()
	job.span_results.resize(span_count)
	var can_reuse := not job.force_all and job.prev_hashes.size() == span_count

	for si in span_count:
		if job.cancelled:
			return
		var sr := ranges[si]
		var span_flags := (1 if si == span_count - 1 else 0) | (2 if frames.is_loop else 0)
		var sh := SplineMesh.hash_span_frames(frames, sr, SplineMesh.mix64(job.param_hash ^ (span_flags * GOLDEN)))
		var res := _SpanScatterResult.new()
		res.span_index = si
		res.span_hash = sh
		res.seg_start = sr.seg_start
		res.seg_end = sr.seg_end
		res.u_start = sr.u_start
		res.u_end = sr.u_end
		if can_reuse and job.prev_hashes[si] == sh:
			res.reused = true
			job.span_results[si] = res
			continue

		for _m in job.mesh_count:
			res.buckets.append([])
		var span_len := sr.s_end - sr.s_start
		var stations := PackedFloat32Array()
		if job.fit_to_span:
			var slots := maxi(1, roundi(span_len / job.spacing))
			var step := span_len / float(slots)
			if job.include_endpoints:
				for k in slots:
					stations.append(sr.s_start + float(k) * step)
				if si == span_count - 1 and not frames.is_loop:
					stations.append(sr.s_end)
			else:
				for k in slots:
					stations.append(sr.s_start + (float(k) + 0.5) * step)
		else:
			var step := job.spacing
			if job.include_endpoints:
				var k := 0
				while float(k) * step < span_len - 1e-4:
					stations.append(sr.s_start + float(k) * step)
					k += 1
				if stations.is_empty():
					stations.append(sr.s_start)
				if si == span_count - 1 and not frames.is_loop:
					stations.append(sr.s_end)
			else:
				if span_len < step:
					stations.append(sr.s_start + span_len * 0.5)
				else:
					var k := 0
					while (float(k) + 0.5) * step < span_len - 1e-4:
						stations.append(sr.s_start + (float(k) + 0.5) * step)
						k += 1

		var side_count := 2 if job.both_sides else 1
		var hint := frames.seg_sample_start[sr.seg_start]
		var span_key_base := SplineMesh.mix64((sr.seg_start * 100003) ^ (int(round(sr.u_start * 100000.0)) * 7919))
		for k in stations.size():
			if job.cancelled:
				return
			var base_s := stations[k]
			for side_idx in side_count:
				var key_a := span_key_base ^ k
				var off_s := 0.0
				if job.offset_jitter > 1e-5:
					off_s = (_draw_u(job.scatter_seed, key_a, side_idx, 1) * 2.0 - 1.0) * job.offset_jitter
				var s_eval := clampf(base_s + off_s, sr.s_start, sr.s_end)
				var sample := SplineMesh._sample_frame_at_s(frames, s_eval, hint)
				hint = int(sample[0])
				var cp: Vector3 = sample[1]
				var cr: Vector3 = sample[2]
				var cu: Vector3 = sample[3]
				var cf: Vector3 = sample[4]
				var lat := job.lateral_offset if side_idx == 0 else -job.lateral_offset
				var pos := cp + cr * lat + (cu if job.align_to_slope else Vector3.UP) * job.vertical_offset
				var b: Basis
				if job.align_to_slope:
					b = Basis(cr, cu, -cf)
				else:
					var hf := Vector3(cf.x, 0.0, cf.z)
					hf = hf.normalized() if hf.length_squared() > 1e-8 else Vector3.FORWARD
					var hr := hf.cross(Vector3.UP).normalized()
					b = Basis(hr, Vector3.UP, -hf)
				if job.face_inward and side_idx == 1:
					b = b.rotated(b.y, PI)
				if job.yaw_jitter_rad > 1e-6:
					var yaw := (_draw_u(job.scatter_seed, key_a, side_idx, 2) * 2.0 - 1.0) * job.yaw_jitter_rad
					b = b.rotated(b.y, yaw)
				if job.scale_max > job.scale_min + 1e-5:
					var sc := lerpf(job.scale_min, job.scale_max, _draw_u(job.scatter_seed, key_a, side_idx, 3))
					b = b.scaled(Vector3.ONE * sc)
				elif absf(job.scale_min - 1.0) > 1e-5:
					b = b.scaled(Vector3.ONE * job.scale_min)
				var slot := _pick_cdf(job.cdf, _draw_u(job.scatter_seed, key_a, side_idx, 0)) if job.mesh_count > 1 else 0
				res.buckets[slot].append(Transform3D(b, pos))
				res.instance_count += 1
		job.span_results[si] = res
	job.worker_ms = (Time.get_ticks_usec() - started) / 1000.0
