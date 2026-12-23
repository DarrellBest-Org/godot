@tool
class_name AaaGroundFollow
extends Node3D
## Projects a `Curve3D` (and optionally its Bézier handles) onto ground geometry via physics rays or a height
## `Callable` (G26, G6).
##
## Zero per-frame cost: `_process` and `_physics_process` are always disabled. Projection runs only when asked
## (`snap_target`, `snap_to_physics`, `snap_to_callable`, or `conform_to_*`). Automatically excludes collision
## bodies owned by sibling/child `AaaSplineMesh` nodes when snapping a target `Path3D`.

signal ground_followed(snapped_count: int)

const SplineMesh := preload("res://addons/aaa_spline/spline_mesh.gd")

## Optional target `Path3D` whose `curve` is projected when calling `snap_target()`.
@export var target_path: NodePath
## Vertical ray start height above each curve point, in metres.
@export_range(0.1, 2000.0, 1.0) var ray_height := 100.0:
	set(value):
		ray_height = clampf(value, 0.1, 2000.0) if is_finite(value) else 100.0
## Vertical ray cast depth below each curve point, in metres.
@export_range(0.1, 4000.0, 1.0) var ray_depth := 200.0:
	set(value):
		ray_depth = clampf(value, 0.1, 4000.0) if is_finite(value) else 200.0
## Height offset applied above the sampled ground hit, in metres.
@export var surface_offset := 0.0:
	set(value):
		surface_offset = value if is_finite(value) else 0.0
## Apply `surface_offset` along the hit surface normal instead of world `+Y`.
@export var offset_along_normal := false
## Project Bézier `in` / `out` handles onto each hit point's tangent plane so the curve hugs hills smoothly.
@export var align_handles_to_slope := true
## Optional subdivision spacing in metres for `conform_*` (`0.0` keeps existing control points only).
@export_range(0.0, 200.0, 0.5) var conform_subdivision := 0.0:
	set(value):
		conform_subdivision = maxf(value, 0.0) if is_finite(value) else 0.0
## Physics collision mask used by `snap_to_physics` and `snap_target`.
@export_flags_3d_physics var collision_mask := 1
## Extra physics RIDs excluded from ground raycasts.
@export var exclude_rids: Array[RID] = []
## Draw static debug lines for the most recent ground ray hits and normals (zero per-frame cost).
@export var debug_view := false:
	set(value):
		if debug_view == value:
			return
		debug_view = value
		_refresh_debug_mesh()

var _last_hits := PackedVector3Array()
var _last_normals := PackedVector3Array()
var _debug_mesh_inst: MeshInstance3D


func _init() -> void:
	set_process(false)
	set_physics_process(false)


func _ready() -> void:
	set_process(false)
	set_physics_process(false)


func _exit_tree() -> void:
	set_process(false)
	set_physics_process(false)


## Projects the target `Path3D`'s curve onto the physics world (or `custom_height_fn` when provided).
func snap_target(custom_height_fn: Callable = Callable(), custom_normal_fn: Callable = Callable()) -> Dictionary:
	var target := _resolve_target_path()
	if target == null or target.curve == null:
		return {"ok": false, "error": "missing_target_path", "total": 0, "snapped": 0, "missed": 0, "max_slope_deg": 0.0}
	var xform := target.global_transform if target.is_inside_tree() else target.transform
	var res: Dictionary
	if custom_height_fn.is_valid():
		res = snap_to_callable(target.curve, custom_height_fn, custom_normal_fn, xform)
	else:
		var world := target.get_world_3d() if target.is_inside_tree() else null
		if world == null or world.direct_space_state == null:
			return {"ok": false, "error": "missing_physics_space", "total": 0, "snapped": 0, "missed": 0, "max_slope_deg": 0.0}
		var excludes := _collect_excludes(target)
		res = snap_to_physics(target.curve, world.direct_space_state, xform, excludes)
	return res


## Projects every control point of `c` vertically onto physics geometry in `space`.
func snap_to_physics(c: Curve3D, space: PhysicsDirectSpaceState3D,
		curve_xform: Transform3D = Transform3D.IDENTITY, extra_excludes: Array[RID] = []) -> Dictionary:
	if c == null or space == null:
		return {"ok": false, "error": "null_input", "total": 0, "snapped": 0, "missed": 0, "max_slope_deg": 0.0}
	var all_excludes: Array[RID] = exclude_rids.duplicate()
	all_excludes.append_array(extra_excludes)
	var query := PhysicsRayQueryParameters3D.create(Vector3.ZERO, Vector3.DOWN, collision_mask, all_excludes)
	return _snap_points(c, curve_xform, space, query, Callable(), Callable(), 0.05)


## Projects every control point of `c` onto a height function `height_fn(x, z)`.
## `height_fn` may return a `float` height in metres (`NAN` for miss) or `{"height": float, "normal": Vector3}`.
func snap_to_callable(c: Curve3D, height_fn: Callable, normal_fn: Callable = Callable(),
		curve_xform: Transform3D = Transform3D.IDENTITY, eps: float = 0.05) -> Dictionary:
	if c == null or not height_fn.is_valid():
		return {"ok": false, "error": "null_input", "total": 0, "snapped": 0, "missed": 0, "max_slope_deg": 0.0}
	return _snap_points(c, curve_xform, null, null, height_fn, normal_fn, maxf(eps, 1e-4))


## Subdivides `c` at `max_step` metres along its current path and snaps all resulting points onto `height_fn`.
func conform_to_callable(c: Curve3D, height_fn: Callable, max_step: float = 0.0,
		normal_fn: Callable = Callable(), curve_xform: Transform3D = Transform3D.IDENTITY) -> Dictionary:
	var spacing := max_step if max_step > 0.0 else conform_subdivision
	if c != null and spacing > 0.0 and c.point_count >= 2:
		_subdivide_curve(c, spacing)
	return snap_to_callable(c, height_fn, normal_fn, curve_xform)


## Subdivides `c` at `max_step` metres and snaps all resulting points onto `space`.
func conform_to_physics(c: Curve3D, space: PhysicsDirectSpaceState3D, max_step: float = 0.0,
		curve_xform: Transform3D = Transform3D.IDENTITY, extra_excludes: Array[RID] = []) -> Dictionary:
	var spacing := max_step if max_step > 0.0 else conform_subdivision
	if c != null and spacing > 0.0 and c.point_count >= 2:
		_subdivide_curve(c, spacing)
	return snap_to_physics(c, space, curve_xform, extra_excludes)


func _sample_physics_point(world_pt: Vector3, space: PhysicsDirectSpaceState3D,
		query: PhysicsRayQueryParameters3D) -> Dictionary:
	query.from = world_pt + Vector3.UP * ray_height
	query.to = world_pt - Vector3.UP * ray_depth
	var hit := space.intersect_ray(query)
	if hit.is_empty():
		return {}
	var hp: Vector3 = hit["position"]
	var hn: Vector3 = (hit["normal"] as Vector3).normalized()
	if not hp.is_finite() or not hn.is_finite() or hn.length_squared() < 1e-8:
		return {}
	return {"position": hp, "normal": hn}


static func _extract_height_value(v: Variant) -> float:
	if v is float or v is int:
		var y := float(v)
		return y if is_finite(y) else NAN
	if v is Dictionary:
		var d: Dictionary = v
		if d.has("height"):
			var raw: Variant = d["height"]
			if raw is float or raw is int:
				var y := float(raw)
				return y if is_finite(y) else NAN
	return NAN


func _sample_callable_point(world_pt: Vector3, height_fn: Callable,
		normal_fn: Callable, step: float) -> Dictionary:
	var v: Variant = height_fn.call(world_pt.x, world_pt.z)
	if v is Dictionary:
		var d: Dictionary = v
		var y := _extract_height_value(d)
		if is_nan(y):
			return {}
		var raw_n: Variant = d.get("normal", Vector3.UP)
		var n := Vector3.UP
		if raw_n is Vector3 and (raw_n as Vector3).is_finite() and (raw_n as Vector3).length_squared() > 1e-8:
			n = (raw_n as Vector3).normalized()
		return {"position": Vector3(world_pt.x, y, world_pt.z), "normal": n}
	var y := _extract_height_value(v)
	if is_nan(y):
		return {}
	var n := Vector3.UP
	if normal_fn.is_valid():
		var nv: Variant = normal_fn.call(world_pt.x, world_pt.z)
		if nv is Vector3 and (nv as Vector3).is_finite() and (nv as Vector3).length_squared() > 1e-8:
			n = (nv as Vector3).normalized()
	else:
		var hxp := _extract_height_value(height_fn.call(world_pt.x + step, world_pt.z))
		var hxm := _extract_height_value(height_fn.call(world_pt.x - step, world_pt.z))
		var hzp := _extract_height_value(height_fn.call(world_pt.x, world_pt.z + step))
		var hzm := _extract_height_value(height_fn.call(world_pt.x, world_pt.z - step))
		if is_finite(hxp) and is_finite(hxm) and is_finite(hzp) and is_finite(hzm):
			n = Vector3(-(hxp - hxm), 2.0 * step, -(hzp - hzm)).normalized()
	return {"position": Vector3(world_pt.x, y, world_pt.z), "normal": n}


func _snap_points(c: Curve3D, curve_xform: Transform3D, space: PhysicsDirectSpaceState3D,
		query: PhysicsRayQueryParameters3D, height_fn: Callable, normal_fn: Callable, step: float) -> Dictionary:
	if not curve_xform.is_finite() or absf(curve_xform.basis.determinant()) <= 1e-12:
		return {"ok": false, "error": "singular_transform", "total": c.point_count, "snapped": 0, "missed": c.point_count, "max_slope_deg": 0.0}
	var n := c.point_count
	if n == 0:
		_last_hits.clear()
		_last_normals.clear()
		_refresh_debug_mesh()
		ground_followed.emit(0)
		return {"ok": true, "total": 0, "snapped": 0, "missed": 0, "max_slope_deg": 0.0}
	var inv_xform := curve_xform.affine_inverse()
	var basis_xform := curve_xform.basis
	var inv_basis := inv_xform.basis
	var hits := PackedVector3Array()
	var norms := PackedVector3Array()
	var snapped := 0
	var missed := 0
	var max_slope_deg := 0.0
	var use_physics := space != null and query != null

	for i in n:
		var local_pt := c.get_point_position(i)
		if not local_pt.is_finite():
			missed += 1
			continue
		var world_pt := curve_xform * local_pt
		var res: Dictionary = _sample_physics_point(world_pt, space, query) if use_physics \
				else _sample_callable_point(world_pt, height_fn, normal_fn, step)
		if res.is_empty():
			missed += 1
			continue
		var hit_pos: Vector3 = res["position"]
		var hit_norm: Vector3 = res["normal"]
		var offset_vec := hit_norm * surface_offset if offset_along_normal else Vector3.UP * surface_offset
		var snapped_local := inv_xform * (hit_pos + offset_vec)
		if not snapped_local.is_finite():
			missed += 1
			continue
		c.set_point_position(i, snapped_local)
		if align_handles_to_slope:
			var h_in := c.get_point_in(i)
			var h_out := c.get_point_out(i)
			if h_in.is_finite() and h_in.length_squared() > 1e-10:
				c.set_point_in(i, inv_basis * _project_handle_to_plane(basis_xform * h_in, hit_norm))
			if h_out.is_finite() and h_out.length_squared() > 1e-10:
				c.set_point_out(i, inv_basis * _project_handle_to_plane(basis_xform * h_out, hit_norm))
		var slope_deg := rad_to_deg(acos(clampf(hit_norm.dot(Vector3.UP), -1.0, 1.0)))
		if slope_deg > max_slope_deg:
			max_slope_deg = slope_deg
		hits.append(snapped_local)
		norms.append((inv_basis * hit_norm).normalized())
		snapped += 1

	_last_hits = hits
	_last_normals = norms
	_refresh_debug_mesh()
	ground_followed.emit(snapped)
	return {"ok": true, "total": n, "snapped": snapped, "missed": missed, "max_slope_deg": max_slope_deg}


## Projects a handle vector onto the tangent plane perpendicular to `normal` while preserving its length.
static func _project_handle_to_plane(handle: Vector3, normal: Vector3) -> Vector3:
	var orig_len := handle.length()
	var proj := handle - normal * handle.dot(normal)
	var plen := proj.length()
	if plen <= 1e-8:
		return handle
	return proj * (orig_len / plen)


static func _subdivide_curve(c: Curve3D, max_step: float) -> void:
	if not is_finite(max_step) or max_step <= 0.0:
		return
	var safe_step := maxf(max_step, 0.05)
	var snap := SplineMesh.snapshot_curve(c)
	if not snap.valid:
		return
	var frames := SplineMesh.evaluate_curve_rmf(snap, minf(safe_step * 0.5, 0.5), SplineMesh.FrameMode.RMF)
	if frames.total_length <= safe_step:
		return
	var count := clampi(ceili(frames.total_length / safe_step), 2, 65536)
	var step := frames.total_length / float(count)
	var new_pts := PackedVector3Array()
	var new_fwd := PackedVector3Array()
	var total_pts := count if frames.is_loop else count + 1
	new_pts.resize(total_pts)
	new_fwd.resize(total_pts)
	var hint := 0
	for k in total_pts:
		var s := minf(float(k) * step, frames.total_length)
		var sample := SplineMesh._sample_frame_at_s(frames, s, hint)
		hint = int(sample[0])
		new_pts[k] = sample[1] as Vector3
		new_fwd[k] = sample[4] as Vector3
	c.clear_points()
	var handle_len := step / 3.0
	for k in total_pts:
		var h := new_fwd[k] * handle_len
		c.add_point(new_pts[k], -h, h)
	if frames.is_loop:
		c.set("closed", true)


func _resolve_target_path() -> Path3D:
	if target_path.is_empty():
		var p := get_parent()
		return p as Path3D if p != null and is_instance_valid(p) and p is Path3D else null
	var node := get_node_or_null(target_path)
	if node == null or not is_instance_valid(node) or not (node is Path3D):
		return null
	return node as Path3D


func _collect_excludes(target: Path3D) -> Array[RID]:
	var out: Array[RID] = []
	for child in target.get_children():
		if is_instance_valid(child) and child is SplineMesh:
			out.append_array((child as SplineMesh).get_collision_rids())
	var parent := target.get_parent()
	if parent != null and is_instance_valid(parent):
		for sib in parent.get_children():
			if is_instance_valid(sib) and sib is SplineMesh and (sib as SplineMesh).effective_curve() == target.curve:
				out.append_array((sib as SplineMesh).get_collision_rids())
	return out


func _free_debug_mesh() -> void:
	if _debug_mesh_inst != null and is_instance_valid(_debug_mesh_inst):
		if _debug_mesh_inst.get_parent() == self:
			remove_child(_debug_mesh_inst)
		_debug_mesh_inst.free()
	_debug_mesh_inst = null


func _refresh_debug_mesh() -> void:
	if not debug_view or _last_hits.is_empty():
		_free_debug_mesh()
		return
	var verts := PackedVector3Array()
	var colors := PackedColorArray()
	for i in _last_hits.size():
		var hp := _last_hits[i]
		var hn := _last_normals[i]
		verts.append(hp)
		verts.append(hp + hn * 0.8)
		colors.append(Color.YELLOW)
		colors.append(Color.YELLOW)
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
		_debug_mesh_inst.name = "GroundFollowDebugView"
		_debug_mesh_inst.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(_debug_mesh_inst, false, Node.INTERNAL_MODE_FRONT)
	_debug_mesh_inst.mesh = am
