class_name AaaPcgCurveSource
extends "res://addons/aaa_pcg/pcg_node.gd"
## Places points along a `Curve3D`, a `polyline`, or multiple `polylines` at regular arc-length `spacing` metres,
## shifted laterally by `offset` metres to the chosen `side`. Point yaw aligns with the path's forward tangent
## (local -Z along the path). Sample indices are anchored to the start of each path, so cell splitting is exact.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")
const PcgGround := preload("res://addons/aaa_pcg/pcg_ground.gd")

enum Side { CENTER, LEFT, RIGHT, BOTH }

## Optional Curve3D sampled by baked arc length (takes precedence over `polyline` when set).
@export var curve: Curve3D
## Optional single polyline of world vertices (metres).
@export var polyline := PackedVector3Array()
## Optional list of polylines (e.g. a street network) sampled with the same spacing, offset and side.
@export var polylines: Array[PackedVector3Array] = []
## Arc-length step between samples along the path, metres (must be > 0).
@export var spacing := 4.0
## Lateral distance from the path centreline, metres.
@export var offset := 0.0
## Which side(s) of the path to place points on (RIGHT = forward x UP, LEFT = -RIGHT).
@export var side := Side.CENTER
## Priority passed downstream to self-pruning (higher wins).
@export var priority := 0.0
## Optional initial footprint radius in metres.
@export var radius := 0.0


func validate_params() -> Array[String]:
	if spacing <= 0.0:
		return ["Node '%s': spacing must be > 0 m (got %s)." % [node_name, spacing]]
	return []


func max_point_radius(_upstream_max: float) -> float:
	return maxf(radius, 0.0)


func evaluate(region: Rect2, ctx: Dictionary, _eval_input: Callable) -> PcgPoints:
	var out := PcgPoints.new()
	if region.size.x <= 0.0 or region.size.y <= 0.0:
		return out
	var ground: PcgGround = ctx["ground"]
	var node_hash := PcgHash.hash_name(node_name)
	var sides := _side_entries()
	if curve != null and curve.get_baked_length() > 0.0:
		_sample_curve(curve, 0, sides, region, ground, node_hash, out)
	var start_idx := 1 if (curve != null and curve.get_baked_length() > 0.0) else 0
	if polyline.size() >= 2 and start_idx == 0:
		_sample_polyline(polyline, 0, sides, region, ground, node_hash, out)
		start_idx = 1
	for pi in polylines.size():
		if polylines[pi].size() >= 2:
			_sample_polyline(polylines[pi], start_idx + pi, sides, region, ground, node_hash, out)
	return out


func _side_entries() -> Array[Array]:
	match side:
		Side.RIGHT:
			return [[offset, 1]]
		Side.LEFT:
			return [[-offset, 2]]
		Side.BOTH:
			return [[offset, 1], [-offset, 2]]
		_:
			return [[0.0, 0]]


func _sample_curve(c: Curve3D, path_idx: int, sides: Array[Array], region: Rect2,
		ground: PcgGround, node_hash: int, out: PcgPoints) -> void:
	var total := c.get_baked_length()
	var eps := minf(0.05, total * 0.1)
	var count := floori((total + 1e-6) / spacing) + 1
	for k in count:
		var s := minf(float(k) * spacing, total)
		var p := c.sample_baked(s)
		var fwd := c.sample_baked(minf(s + eps, total)) - c.sample_baked(maxf(s - eps, 0.0))
		_emit(p, Vector3(fwd.x, 0.0, fwd.z), k, path_idx, sides, region, ground, node_hash, out)


func _sample_polyline(pts: PackedVector3Array, path_idx: int, sides: Array[Array], region: Rect2,
		ground: PcgGround, node_hash: int, out: PcgPoints) -> void:
	var seg_start := 0.0
	var next_k := 0
	for i in pts.size() - 1:
		var a := pts[i]
		var b := pts[i + 1]
		var delta := b - a
		var seg_len := Vector2(delta.x, delta.z).length()
		if seg_len < 1e-6:
			continue
		var fwd := Vector3(delta.x, 0.0, delta.z) / seg_len
		var seg_end := seg_start + seg_len
		while float(next_k) * spacing <= seg_end + 1e-6:
			var t := clampf((float(next_k) * spacing - seg_start) / seg_len, 0.0, 1.0)
			_emit(a.lerp(b, t), fwd, next_k, path_idx, sides, region, ground, node_hash, out)
			next_k += 1
		seg_start = seg_end


func _emit(base: Vector3, fwd_xz: Vector3, k: int, path_idx: int, sides: Array[Array],
		region: Rect2, ground: PcgGround, node_hash: int, out: PcgPoints) -> void:
	var fwd := fwd_xz.normalized() if fwd_xz.length_squared() > 1e-12 else Vector3.FORWARD
	var right := fwd.cross(Vector3.UP).normalized()
	var yaw := atan2(-fwd.x, -fwd.z)
	for entry in sides:
		var lat: float = entry[0]
		var side_id: int = entry[1]
		var p2 := Vector2(base.x + right.x * lat, base.z + right.z * lat)
		if not region.has_point(p2):
			continue
		var g := ground.sample_vec4(p2.x, p2.y)
		if is_nan(g.w):
			continue
		var id := PcgHash.point_id(node_hash, k, side_id, path_idx)
		out.append_point(id, Vector3(p2.x, g.w, p2.y), Vector3(g.x, g.y, g.z), yaw, 0.0, Vector3.ONE, priority, radius)
