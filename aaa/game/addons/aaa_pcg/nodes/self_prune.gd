class_name AaaPcgSelfPrune
extends "res://addons/aaa_pcg/pcg_node.gd"
## Removes overlapping points by XZ footprint radius (`dist(a, b) < r_a + r_b`), keeping higher-priority points
## first with deterministic 64-bit hash tie-breaking.
##
## Cross-border invariance: runs Parallel Priority MIS (in each round, active points that beat every active
## overlapping neighbour in `(priority, tie_hash, id)` are accepted and eliminate their overlapping neighbours).
## By induction, `R` rounds on `box = region.grow(4 * R * max_r)` are mathematically identical inside `region` to
## infinite-plane greedy priority pruning; once no active points remain inside `region`, the result is exact.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")
const ROUND_BUDGETS: Array[int] = [2, 4, 7]

@export var input: StringName = &""
## Default footprint radius in metres (two points of radius `r` keep at least `2 * r` metres apart).
@export var radius := 1.0
## When true, uses each point's own `radius` (> 0) and falls back to `self.radius`.
@export var use_point_radius := true
## When true, scales each point's footprint radius by `max(scale.x, scale.z)`.
@export var use_scale := false


func input_specs() -> Dictionary:
	return {"input": [input, &"points"]}


func validate_params() -> Array[String]:
	if radius <= 0.0:
		return ["Node '%s': radius must be > 0 m (got %s)." % [node_name, radius]]
	return []


func max_point_radius(upstream_max: float) -> float:
	return maxf(radius, upstream_max)


func evaluate(region: Rect2, ctx: Dictionary, eval_input: Callable) -> PcgPoints:
	if region.size.x <= 0.0 or region.size.y <= 0.0:
		return PcgPoints.new()
	var seed_node := PcgHash.node_seed(int(ctx["seed"]), node_name)
	var max_radii: Dictionary = ctx["max_radii"]
	var bound_r := maxf(radius, float(max_radii.get(node_name, radius)))
	for b_idx in ROUND_BUDGETS.size():
		var rounds := ROUND_BUDGETS[b_idx]
		var halo := 4.0 * float(rounds) * bound_r + PcgPoints.coord_eps(region)
		var box := region.grow(halo)
		var pts: PcgPoints = eval_input.call(input, box)
		if pts.is_empty():
			return pts
		var eff_r := PackedFloat32Array()
		eff_r.resize(pts.size())
		var max_r := bound_r
		for i in pts.size():
			var r := pts.radii[i] if (use_point_radius and pts.radii[i] > 0.0) else radius
			if use_scale:
				r *= maxf(pts.scales[i].x, pts.scales[i].z)
			eff_r[i] = r
			if r > max_r:
				max_r = r
		if max_r > bound_r:
			bound_r = max_r
			if b_idx < ROUND_BUDGETS.size() - 1:
				continue
		var state := _run_mis(pts, eff_r, max_r, seed_node, region, rounds)
		var undecided := false
		var pos := pts.positions
		for i in pts.size():
			if state[i] == 0 and region.has_point(Vector2(pos[i].x, pos[i].z)):
				undecided = true
				break
		if not undecided or b_idx == ROUND_BUDGETS.size() - 1:
			if undecided:
				var inexact_list: Array[StringName] = ctx["inexact_nodes"]
				if not inexact_list.has(node_name):
					inexact_list.append(node_name)
				state = _finish_greedy(pts, eff_r, max_r, seed_node, state)
			var keep := PackedInt32Array()
			for i in pts.size():
				if state[i] == 1 and region.has_point(Vector2(pos[i].x, pos[i].z)):
					keep.append(i)
			return pts.subset(keep)
	return PcgPoints.new()


## Runs up to `rounds` rounds of Parallel Priority MIS. `state`: 0 = active, 1 = accepted, 2 = eliminated.
static func _run_mis(pts: PcgPoints, eff_r: PackedFloat32Array, max_r: float, seed_node: int,
		region: Rect2, rounds: int) -> PackedByteArray:
	var n := pts.size()
	var pos := pts.positions
	var prio := pts.priorities
	var ids := pts.ids
	var ties := PackedInt64Array()
	ties.resize(n)
	for i in n:
		ties[i] = PcgHash.mix64(seed_node ^ PcgHash.mix64(ids[i])) & 0x7fffffffffffffff
	var grid := pts.spatial_hash(maxf(2.0 * max_r, 1e-4))
	var heads: Dictionary = grid["heads"]
	var next: PackedInt32Array = grid["next"]
	var inv: float = grid["inv"]
	var state := PackedByteArray()
	state.resize(n)
	var active := PackedInt32Array()
	active.resize(n)
	for i in n:
		active[i] = i
	for _r in rounds:
		var winners := PackedInt32Array()
		for i in active:
			if state[i] != 0:
				continue
			var p := pos[i]
			var r_i := eff_r[i]
			var pr_i := prio[i]
			var t_i := ties[i]
			var id_i := ids[i]
			var cx := floori(p.x * inv)
			var cz := floori(p.z * inv)
			var highest := true
			for dz in range(-1, 2):
				for dx in range(-1, 2):
					var j: int = heads.get(PcgHash.spatial_key(cx + dx, cz + dz), -1)
					while j >= 0:
						if j != i and state[j] == 0:
							var ddx := p.x - pos[j].x
							var ddz := p.z - pos[j].z
							var lim := r_i + eff_r[j]
							if ddx * ddx + ddz * ddz < lim * lim:
								if prio[j] > pr_i or (prio[j] == pr_i and (ties[j] > t_i or (ties[j] == t_i and ids[j] > id_i))):
									highest = false
									break
						j = next[j]
					if not highest:
						break
				if not highest:
					break
			if highest:
				winners.append(i)
		if winners.is_empty():
			break
		for i in winners:
			state[i] = 1
		for i in winners:
			var p := pos[i]
			var r_i := eff_r[i]
			var cx := floori(p.x * inv)
			var cz := floori(p.z * inv)
			for dz in range(-1, 2):
				for dx in range(-1, 2):
					var j: int = heads.get(PcgHash.spatial_key(cx + dx, cz + dz), -1)
					while j >= 0:
						if state[j] == 0:
							var ddx := p.x - pos[j].x
							var ddz := p.z - pos[j].z
							var lim := r_i + eff_r[j]
							if ddx * ddx + ddz * ddz < lim * lim:
								state[j] = 2
						j = next[j]
		var still := PackedInt32Array()
		var any_in_region := false
		for i in active:
			if state[i] == 0:
				still.append(i)
				if not any_in_region and region.has_point(Vector2(pos[i].x, pos[i].z)):
					any_in_region = true
		active = still
		if not any_in_region:
			break
	return state


## Fallback greedy pass if any artificial monotonic chain stayed active past the maximum round budget.
static func _finish_greedy(pts: PcgPoints, eff_r: PackedFloat32Array, max_r: float, seed_node: int,
		state: PackedByteArray) -> PackedByteArray:
	var rem: Array[int] = []
	for i in pts.size():
		if state[i] == 0:
			rem.append(i)
	var ties := {}
	for i in rem:
		ties[i] = PcgHash.mix64(seed_node ^ PcgHash.mix64(pts.ids[i])) & 0x7fffffffffffffff
	rem.sort_custom(func(a: int, b: int) -> bool:
		if pts.priorities[a] != pts.priorities[b]:
			return pts.priorities[a] > pts.priorities[b]
		if ties[a] != ties[b]:
			return ties[a] > ties[b]
		return pts.ids[a] > pts.ids[b]
	)
	var grid := pts.spatial_hash(maxf(2.0 * max_r, 1e-4))
	var heads: Dictionary = grid["heads"]
	var next: PackedInt32Array = grid["next"]
	var inv: float = grid["inv"]
	var pos := pts.positions
	for i in rem:
		var p := pos[i]
		var r_i := eff_r[i]
		var cx := floori(p.x * inv)
		var cz := floori(p.z * inv)
		var blocked := false
		for dz in range(-1, 2):
			for dx in range(-1, 2):
				var j: int = heads.get(PcgHash.spatial_key(cx + dx, cz + dz), -1)
				while j >= 0:
					if state[j] == 1:
						var ddx := p.x - pos[j].x
						var ddz := p.z - pos[j].z
						var lim := r_i + eff_r[j]
						if ddx * ddx + ddz * ddz < lim * lim:
							blocked = true
							break
					j = next[j]
				if blocked:
					break
			if blocked:
				break
		state[i] = 2 if blocked else 1
	return state
