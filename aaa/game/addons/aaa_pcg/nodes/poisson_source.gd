class_name AaaPcgPoissonSource
extends "res://addons/aaa_pcg/pcg_node.gd"
## Exact cell-boundary-invariant Poisson disk sampling in XZ with minimum pair distance `min_distance` metres.
## Uses a world-anchored grid of side `h = min_distance / sqrt(2)` partitioned into 3x3 = 9 conflict-free phases
## (two cells of the same phase are at least `2h = sqrt(2) * min_distance > min_distance` apart). Phase `s` only
## reads phases `< s` within +/-2 cells, so evaluating phase `s` on a `2 * (8 - s)` cell halo guarantees that
## every cell inside `region` gets its exact infinite-plane point regardless of how the world is tiled.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")
const PcgGround := preload("res://addons/aaa_pcg/pcg_ground.gd")
const PHASES: Array[int] = [0, 4, 8, 2, 6, 1, 5, 3, 7]

## Least XZ distance between any two emitted points, metres (must be > 0).
@export var min_distance := 2.0
## Candidate darts tried per grid cell before giving up on that cell.
@export_range(1, 32) var attempts := 8
## Priority passed downstream to self-pruning (higher wins).
@export var priority := 0.0
## Optional initial footprint radius in metres.
@export var radius := 0.0


func validate_params() -> Array[String]:
	if min_distance <= 0.0:
		return ["Node '%s': min_distance must be > 0 m (got %s)." % [node_name, min_distance]]
	return []


func max_point_radius(_upstream_max: float) -> float:
	return maxf(radius, 0.0)


func evaluate(region: Rect2, ctx: Dictionary, _eval_input: Callable) -> PcgPoints:
	var out := PcgPoints.new()
	if region.size.x <= 0.0 or region.size.y <= 0.0:
		return out
	var ground: PcgGround = ctx["ground"]
	var node_hash := PcgHash.hash_name(node_name)
	var seed_node := PcgHash.node_seed(int(ctx["seed"]), node_name)
	var h := min_distance / sqrt(2.0)
	var r2 := min_distance * min_distance
	var tx0 := floori(region.position.x / h) - 1
	var tx1 := ceili(region.end.x / h)
	var tz0 := floori(region.position.y / h) - 1
	var tz1 := ceili(region.end.y / h)
	var ox := tx0 - 16
	var oz := tz0 - 16
	var gw := (tx1 + 16) - ox + 1
	var gh := (tz1 + 16) - oz + 1
	var occ := PackedByteArray()
	occ.resize(gw * gh)
	var px := PackedFloat32Array()
	px.resize(gw * gh)
	var pz := PackedFloat32Array()
	pz.resize(gw * gh)
	var nb_x := PackedFloat32Array()
	nb_x.resize(25)
	var nb_z := PackedFloat32Array()
	nb_z.resize(25)
	for step in 9:
		var phase := PHASES[step]
		var px_mod := phase % 3
		@warning_ignore("integer_division")
		var pz_mod := phase / 3
		var margin := 2 * (8 - step)
		var x0 := tx0 - margin
		var x1 := tx1 + margin
		var z0 := tz0 - margin
		var z1 := tz1 + margin
		x0 += posmod(px_mod - posmod(x0, 3), 3)
		z0 += posmod(pz_mod - posmod(z0, 3), 3)
		for gz in range(z0, z1 + 1, 3):
			var row := (gz - oz) * gw
			for gx in range(x0, x1 + 1, 3):
				var nb_count := 0
				if step > 0:
					for dz in range(-2, 3):
						var nrow := (gz + dz - oz) * gw
						for dx in range(-2, 3):
							var nidx := nrow + (gx + dx - ox)
							if occ[nidx] != 0:
								nb_x[nb_count] = px[nidx]
								nb_z[nb_count] = pz[nidx]
								nb_count += 1
				var id := PcgHash.point_id(node_hash, gx, gz, 0)
				for a in attempts:
					var cand := Vector2(
						(float(gx) + PcgHash.draw(seed_node, id, a * 2)) * h,
						(float(gz) + PcgHash.draw(seed_node, id, a * 2 + 1)) * h,
					)
					var ok := true
					for k in nb_count:
						var ddx := cand.x - nb_x[k]
						var ddz := cand.y - nb_z[k]
						if ddx * ddx + ddz * ddz < r2:
							ok = false
							break
					if ok:
						var idx := row + (gx - ox)
						occ[idx] = 1
						px[idx] = cand.x
						pz[idx] = cand.y
						break
	for gz in range(tz0, tz1 + 1):
		var row := (gz - oz) * gw
		for gx in range(tx0, tx1 + 1):
			var idx := row + (gx - ox)
			if occ[idx] == 0:
				continue
			var p2 := Vector2(px[idx], pz[idx])
			if not region.has_point(p2):
				continue
			var g := ground.sample_vec4(p2.x, p2.y)
			if is_nan(g.w):
				continue
			var id := PcgHash.point_id(node_hash, gx, gz, 0)
			out.append_point(id, Vector3(p2.x, g.w, p2.y), Vector3(g.x, g.y, g.z), 0.0, 0.0, Vector3.ONE, priority, radius)
	return out
