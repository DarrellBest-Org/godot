class_name AaaPcgDistanceFilter
extends "res://addons/aaa_pcg/pcg_node.gd"
## Keeps points whose nearest XZ distance to a path (`curve`, `polyline`, `polylines`) or to another node's points
## (`other`) lies in `[min_distance, max_distance]` metres. When querying `other`, requests `other` over
## `region.grow(search_radius)` so cross-border distances are exact under world-cell evaluation.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")

@export var input: StringName = &""
## Optional name of another point-producing node to measure XZ distance against.
@export var other: StringName = &""
## Optional Curve3D path to measure XZ distance against.
@export var curve: Curve3D
## Optional single polyline path to measure XZ distance against.
@export var polyline := PackedVector3Array()
## Optional list of polylines (e.g. streets) to measure XZ distance against.
@export var polylines: Array[PackedVector3Array] = []
## Least accepted XZ distance, metres.
@export var min_distance := 0.0
## Greatest accepted XZ distance, metres (`INF` = no upper limit).
@export var max_distance := INF


func input_specs() -> Dictionary:
	var specs := {"input": [input, &"points"]}
	if other != &"":
		specs["other"] = [other, &"points"]
	return specs


func validate_params() -> Array[String]:
	var errs: Array[String] = []
	if min_distance < 0.0 or max_distance < min_distance:
		errs.append("Node '%s': invalid distance range [%s, %s] m." % [node_name, min_distance, max_distance])
	var has_path := (curve != null and curve.point_count >= 2) or polyline.size() >= 2 or not polylines.is_empty()
	if other == &"" and not has_path:
		errs.append("Node '%s': distance filter needs `other`, `curve`, `polyline` or `polylines`." % node_name)
	return errs


func evaluate(region: Rect2, _ctx: Dictionary, eval_input: Callable) -> PcgPoints:
	var pts: PcgPoints = eval_input.call(input, region)
	if pts.is_empty() or (min_distance <= 0.0 and not is_finite(max_distance)):
		return pts
	if other != &"":
		return _filter_points(pts, region, eval_input)
	return _filter_paths(pts)


func _filter_points(pts: PcgPoints, region: Rect2, eval_input: Callable) -> PcgPoints:
	var search_r := max_distance if is_finite(max_distance) else min_distance
	var ref: PcgPoints = eval_input.call(other, region.grow(search_r + PcgPoints.coord_eps(region)))
	var grid := ref.spatial_hash(maxf(search_r, 0.001))
	var heads: Dictionary = grid["heads"]
	var next: PackedInt32Array = grid["next"]
	var inv: float = grid["inv"]
	var rpos := ref.positions
	var min_d2 := min_distance * min_distance
	var max_d2 := max_distance * max_distance if is_finite(max_distance) else INF
	var keep := PackedInt32Array()
	for i in pts.size():
		var p := pts.positions[i]
		var cx := floori(p.x * inv)
		var cz := floori(p.z * inv)
		var best := INF
		for dz in range(-1, 2):
			for dx in range(-1, 2):
				var j: int = heads.get(PcgHash.spatial_key(cx + dx, cz + dz), -1)
				while j >= 0:
					var ddx := p.x - rpos[j].x
					var ddz := p.z - rpos[j].z
					var d2 := ddx * ddx + ddz * ddz
					if d2 < best:
						best = d2
					j = next[j]
		if best >= min_d2 and best <= max_d2:
			keep.append(i)
	return pts.subset(keep)


func _filter_paths(pts: PcgPoints) -> PcgPoints:
	var lines := PcgPoints.extract_polylines(curve, polyline, polylines)
	var ax := PackedFloat32Array()
	var az := PackedFloat32Array()
	var abx := PackedFloat32Array()
	var abz := PackedFloat32Array()
	var inv_l2 := PackedFloat32Array()
	var sx0 := PackedFloat32Array()
	var sx1 := PackedFloat32Array()
	var sz0 := PackedFloat32Array()
	var sz1 := PackedFloat32Array()
	for line in lines:
		for k in line.size() - 1:
			var a := line[k]
			var b := line[k + 1]
			var dx := b.x - a.x
			var dz := b.z - a.z
			var l2 := dx * dx + dz * dz
			ax.append(a.x)
			az.append(a.z)
			abx.append(dx)
			abz.append(dz)
			inv_l2.append(1.0 / l2 if l2 > 1e-12 else 0.0)
			sx0.append(minf(a.x, b.x))
			sx1.append(maxf(a.x, b.x))
			sz0.append(minf(a.z, b.z))
			sz1.append(maxf(a.z, b.z))
	var segs := ax.size()
	var min_d2 := min_distance * min_distance
	var has_max := is_finite(max_distance)
	var max_d2 := max_distance * max_distance if has_max else INF
	var pad := (max_distance if has_max else min_distance) + 1e-3
	var keep := PackedInt32Array()
	for i in pts.size():
		var px := pts.positions[i].x
		var pz := pts.positions[i].z
		var best := INF
		for s in segs:
			if px < sx0[s] - pad or px > sx1[s] + pad or pz < sz0[s] - pad or pz > sz1[s] + pad:
				continue
			var t := clampf(((px - ax[s]) * abx[s] + (pz - az[s]) * abz[s]) * inv_l2[s], 0.0, 1.0)
			var ddx := px - (ax[s] + abx[s] * t)
			var ddz := pz - (az[s] + abz[s] * t)
			var d2 := ddx * ddx + ddz * ddz
			if d2 < best:
				best = d2
				if best < min_d2:
					break
		if best >= min_d2 and best <= max_d2:
			keep.append(i)
	return pts.subset(keep)
