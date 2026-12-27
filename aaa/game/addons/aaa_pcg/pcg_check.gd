extends SceneTree
## Headless verification for `addons/aaa_pcg`: exercises every node type, ground implementation, validation error,
## cell-border invariance (origin and far negative/positive coordinates across 5 seeds), cross-cell manual moves,
## inexact self-pruning reporting, >2M canonical_order boundary, cross-process determinism, weighted choice, scene
## spawning, and a 1 km^2 street-like district graph of 100,000+ points run three times. Prints one `BUILD PCG {json}` line:
##
##     godot --headless --path game --script res://addons/aaa_pcg/pcg_check.gd
##     godot --headless --path game --script res://addons/aaa_pcg/pcg_check.gd -- hash_only seed=42

const PcgGround := preload("res://addons/aaa_pcg/pcg_ground.gd")
const PcgPoints := preload("res://addons/aaa_pcg/pcg_points.gd")
const PcgEdits := preload("res://addons/aaa_pcg/pcg_edits.gd")
const PcgGraph := preload("res://addons/aaa_pcg/pcg_graph.gd")
const GridSource := preload("res://addons/aaa_pcg/nodes/grid_source.gd")
const PoissonSource := preload("res://addons/aaa_pcg/nodes/poisson_source.gd")
const CurveSource := preload("res://addons/aaa_pcg/nodes/curve_source.gd")
const FootprintSource := preload("res://addons/aaa_pcg/nodes/footprint_source.gd")
const SlopeFilter := preload("res://addons/aaa_pcg/nodes/slope_filter.gd")
const HeightFilter := preload("res://addons/aaa_pcg/nodes/height_filter.gd")
const NoiseFilter := preload("res://addons/aaa_pcg/nodes/noise_filter.gd")
const PolygonFilter := preload("res://addons/aaa_pcg/nodes/polygon_filter.gd")
const DistanceFilter := preload("res://addons/aaa_pcg/nodes/distance_filter.gd")
const DensityFilter := preload("res://addons/aaa_pcg/nodes/density_filter.gd")
const TransformNode := preload("res://addons/aaa_pcg/nodes/transform_node.gd")
const SelfPrune := preload("res://addons/aaa_pcg/nodes/self_prune.gd")
const MergeNode := preload("res://addons/aaa_pcg/nodes/merge.gd")
const MultiMeshOutput := preload("res://addons/aaa_pcg/nodes/multimesh_output.gd")
const SceneOutput := preload("res://addons/aaa_pcg/nodes/scene_output.gd")


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var hash_only := false
	var run_seed := 42
	for arg in OS.get_cmdline_user_args():
		if arg == "hash_only":
			hash_only = true
		elif arg.begins_with("seed="):
			run_seed = int(arg.substr(5))
	var seed_res := _rich_graph(run_seed, Vector2.ZERO).evaluate(Rect2(0.0, 0.0, 40.0, 40.0), _hill_ground())
	if hash_only:
		print("BUILD PCG " + JSON.stringify({"seed": run_seed, "seed_hash": seed_res.sha256(),
			"points": seed_res.point_count(), "inexact": seed_res.inexact}))
		quit(0)
		return
	var report := {
		"seed": run_seed,
		"seed_hash": seed_res.sha256(),
		"seed_points": seed_res.point_count(),
		"seed_inexact": seed_res.inexact,
		"errors": _check_errors(),
		"ground": await _check_ground(),
		"poisson": _check_poisson(),
		"filters": _check_filters(),
		"curve_transform": _check_curve_and_transform(),
		"footprints": _check_footprints(),
		"prune_merge": _check_prune_and_merge(),
		"inexact_chain": _check_inexact_chain(),
		"canonical_limit": _check_canonical_limit(),
		"cells": _check_cells(),
		"far_cells": _check_far_cells(),
		"unrelated": _check_unrelated_node(),
		"edits": _check_edits(),
		"moved_cells": _check_moved_across_cells(),
		"weights_spawn": _check_weights_and_spawn(),
		"district": _check_district_1km2(),
	}
	print("BUILD PCG " + JSON.stringify(report))
	quit(0)


static func _node(script: GDScript, label: StringName, props: Dictionary = {}) -> Resource:
	var n: Resource = script.new()
	n.set(&"node_name", label)
	for k in props:
		n.set(k, props[k])
	return n


static func _graph(seed_val: int, items: Array) -> PcgGraph:
	var g := PcgGraph.new()
	g.graph_seed = seed_val
	for item in items:
		g.nodes.append(item)
	return g


static func _hill_ground() -> PcgGround:
	return PcgGround.from_callable(
		func(x: float, z: float) -> float: return 3.0 * sin(x * 0.15) * cos(z * 0.12),
		func(x: float, z: float) -> Vector3:
			return Vector3(-0.45 * cos(x * 0.15) * cos(z * 0.12), 1.0, 0.36 * sin(x * 0.15) * sin(z * 0.12)).normalized(),
	)


static func _rich_graph(seed_val: int, origin: Vector2) -> PcgGraph:
	var ox := origin.x
	var oz := origin.y
	return _graph(seed_val, [
		_node(PoissonSource, &"pois", {"min_distance": 2.5, "priority": 5.0, "radius": 1.0}),
		_node(GridSource, &"grid", {"spacing": 3.5, "jitter": 0.8, "priority": 1.0, "radius": 0.9}),
		_node(CurveSource, &"road", {"polyline": PackedVector3Array([Vector3(ox, 0, oz + 20.0), Vector3(ox + 40.0, 0, oz + 20.0)]),
			"spacing": 4.0, "offset": 1.5, "side": CurveSource.Side.BOTH, "priority": 10.0, "radius": 1.1}),
		_node(DistanceFilter, &"clear_road", {"input": &"grid", "other": &"road", "min_distance": 3.0}),
		_node(TransformNode, &"shift", {"input": &"clear_road", "align_to_normal": true,
			"yaw_range": Vector2(0, 360), "scale_range": Vector2(0.8, 1.3), "offset": Vector3(0.6, 0.0, -0.4)}),
		_node(MergeNode, &"merge", {"inputs": [&"road", &"pois", &"shift"] as Array[StringName]}),
		_node(SelfPrune, &"prune", {"input": &"merge", "radius": 1.0, "use_point_radius": true}),
		_node(MultiMeshOutput, &"main_out", {"input": &"prune",
			"meshes": [BoxMesh.new(), BoxMesh.new()] as Array[Resource], "weights": PackedFloat32Array([1.0, 2.0])}),
	])


func _check_errors() -> Dictionary:
	var r_cyc := _graph(1, [
		_node(SlopeFilter, &"cycle_a", {"input": &"cycle_b"}),
		_node(HeightFilter, &"cycle_b", {"input": &"cycle_a"}),
	]).evaluate(Rect2(0, 0, 10, 10))
	var r_miss := _graph(1, [_node(SlopeFilter, &"slope_bad", {"input": &"ghost_src"})]).evaluate(Rect2(0, 0, 10, 10))
	var r_port := _graph(1, [
		_node(GridSource, &"src"),
		_node(MultiMeshOutput, &"mesh_sink", {"input": &"src", "meshes": [BoxMesh.new()] as Array[Resource]}),
		_node(DensityFilter, &"after_sink", {"input": &"mesh_sink"}),
	]).evaluate(Rect2(0, 0, 10, 10))
	var bad := BoxMesh.new()
	bad.resource_name = "bad_box"
	var r_res := _graph(1, [bad]).evaluate(Rect2(0, 0, 10, 10))
	return {
		"cycle": {"ok": r_cyc.ok, "error": r_cyc.error},
		"missing": {"ok": r_miss.ok, "error": r_miss.error},
		"wrong_port": {"ok": r_port.ok, "error": r_port.error},
		"wrong_node": {"ok": r_res.ok, "error": r_res.error},
	}


func _check_ground() -> Dictionary:
	var flat_s := PcgGround.flat(2.5).sample(3.0, -4.0)
	var fd_s := PcgGround.from_callable(func(x: float, z: float) -> float: return 3.0 * sin(x * 0.15) * cos(z * 0.12)).sample(4.0, 6.0)
	var body := StaticBody3D.new()
	var shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(20.0, 0.2, 20.0)
	shape.shape = box
	body.add_child(shape)
	body.transform = Transform3D(Basis(Vector3.RIGHT, deg_to_rad(20.0)), Vector3(0.0, 5.0, 0.0))
	root.add_child(body)
	await physics_frame
	await physics_frame
	var phys := PcgGround.from_physics(root.get_world_3d().direct_space_state)
	var hit_a := phys.sample(0.0, 0.0)
	var hit_b := phys.sample(0.0, 3.0)
	var miss := phys.sample(50.0, 50.0)
	body.free()
	return {
		"flat": [flat_s["height"], _v3(flat_s["normal"])],
		"callable_fd": [fd_s["height"], _v3(fd_s["normal"])],
		"physics_a": [hit_a["height"], _v3(hit_a["normal"])] if not hit_a.is_empty() else [],
		"physics_b": [hit_b["height"], _v3(hit_b["normal"])] if not hit_b.is_empty() else [],
		"physics_miss": miss.is_empty(),
	}


func _check_poisson() -> Dictionary:
	var g := _graph(7, [_node(PoissonSource, &"p", {"min_distance": 2.5})])
	var pts: PcgPoints = g.evaluate_node(&"p", Rect2(0, 0, 40, 40))["points"]
	var coords := []
	for pos in pts.positions:
		coords.append([pos.x, pos.z])
	return {"min_distance": 2.5, "points": coords}


func _check_filters() -> Dictionary:
	var poly := PackedVector2Array([Vector2(5, 5), Vector2(25, 5), Vector2(25, 15), Vector2(15, 15), Vector2(15, 30), Vector2(5, 30)])
	var g := _graph(11, [
		_node(GridSource, &"src", {"spacing": 2.0, "jitter": 0.5}),
		_node(SlopeFilter, &"slope", {"input": &"src", "min_degrees": 8.0, "max_degrees": 20.0}),
		_node(HeightFilter, &"height", {"input": &"src", "min_height": -1.0, "max_height": 1.5}),
		_node(PolygonFilter, &"poly_in", {"input": &"src", "polygons": [poly] as Array[PackedVector2Array], "keep_inside": true}),
		_node(PolygonFilter, &"poly_out", {"input": &"src", "polygons": [poly] as Array[PackedVector2Array], "keep_inside": false}),
		_node(DistanceFilter, &"path", {"input": &"src", "min_distance": 3.0, "max_distance": 10.0,
			"polyline": PackedVector3Array([Vector3(2, 0, 20), Vector3(20, 0, 20), Vector3(20, 0, 38)])}),
		_node(GridSource, &"anchors", {"spacing": 12.0, "jitter": 0.4}),
		_node(DistanceFilter, &"away", {"input": &"src", "other": &"anchors", "min_distance": 4.0}),
		_node(NoiseFilter, &"noise", {"input": &"src", "threshold": 0.0}),
		_node(DensityFilter, &"dens", {"input": &"src", "density": 0.5}),
	])
	var region := Rect2(0, 0, 40, 40)
	var ground := _hill_ground()
	var all_pts: PcgPoints = g.evaluate_node(&"src", region, ground)["points"]
	var anchor_pts: PcgPoints = g.evaluate_node(&"anchors", region.grow(4.0), ground)["points"]
	var all_arr := []
	for i in all_pts.size():
		var p := all_pts.positions[i]
		all_arr.append([str(all_pts.ids[i]), p.x, p.y, p.z])
	var anc_arr := []
	for p in anchor_pts.positions:
		anc_arr.append([p.x, p.z])
	return {
		"all": all_arr, "anchors": anc_arr,
		"slope": _id_strings(g.evaluate_node(&"slope", region, ground)["points"]),
		"height": _id_strings(g.evaluate_node(&"height", region, ground)["points"]),
		"poly_in": _id_strings(g.evaluate_node(&"poly_in", region, ground)["points"]),
		"poly_out": _id_strings(g.evaluate_node(&"poly_out", region, ground)["points"]),
		"path": _id_strings(g.evaluate_node(&"path", region, ground)["points"]),
		"away": _id_strings(g.evaluate_node(&"away", region, ground)["points"]),
		"noise_count": (g.evaluate_node(&"noise", region, ground)["points"] as PcgPoints).size(),
		"density_count": (g.evaluate_node(&"dens", region, ground)["points"] as PcgPoints).size(),
	}


func _check_curve_and_transform() -> Dictionary:
	var c := Curve3D.new()
	c.add_point(Vector3.ZERO)
	c.add_point(Vector3(0, 0, -20))
	var g := _graph(1, [
		_node(CurveSource, &"cs", {"curve": c, "spacing": 5.0, "offset": 2.0, "side": CurveSource.Side.BOTH}),
		_node(TransformNode, &"tr", {"input": &"cs", "align_to_normal": true,
			"yaw_range": Vector2(90, 90), "scale_range": Vector2(2, 2), "offset": Vector3(0, 1.5, 0)}),
	])
	var tilt_n := Vector3(0.0, cos(deg_to_rad(25.0)), sin(deg_to_rad(25.0))).normalized()
	var pts: PcgPoints = g.evaluate_node(&"tr", Rect2(-10, -25, 20, 30), PcgGround.flat(1.0, tilt_n))["points"]
	var xf := pts.transform_of(0)
	var coords := []
	for p in pts.positions:
		coords.append(_v3(p))
	return {
		"count": pts.size(), "coords": coords, "origin": _v3(xf.origin), "scale": _v3(xf.basis.get_scale()),
		"basis_x": _v3(xf.basis.x.normalized()), "basis_y": _v3(xf.basis.y.normalized()), "basis_z": _v3(xf.basis.z.normalized()),
	}


## An L with an entrance, a house that touches its east wall, the L's mirror image drawn the other way round, and a spike.
func _check_footprints() -> Dictionary:
	var l := PackedVector2Array([Vector2(0, 0), Vector2(20, 0), Vector2(20, 10), Vector2(8, 10), Vector2(8, 24), Vector2(0, 24)])
	var mirrored := PackedVector2Array()
	for vertex in l:
		mirrored.append(Vector2(-10.0 - vertex.x, vertex.y))
	var footprints: Array[PackedVector2Array] = [
		l, PackedVector2Array([Vector2(20, -2), Vector2(30, -2), Vector2(30, 12), Vector2(20, 12)]), mirrored,
		PackedVector2Array([Vector2(40, 0), Vector2(60, 0), Vector2(60, 2)]),
	]
	var items := []
	for part: String in FootprintSource.Part:
		items.append(_node(FootprintSource, StringName(part), {"part": FootprintSource.Part[part], "footprints": footprints,
			"entrances": PackedVector3Array([Vector3(0, 0, 10.0), Vector3(2, 0, 10.0)]), "offset": 0.4, "spacing": 2.0}))
	var g := _graph(1, items)
	var region := Rect2(-40.0, -10.0, 110.0, 40.0)
	var report := {"outlines": footprints.map(func(o: PackedVector2Array) -> Array: return Array(o).map(
		func(v: Vector2) -> Array: return [v.x, v.y]))}
	var cells := PcgGraph.tile_region(region, PackedFloat32Array([13.7, 40.4, 59.6]), PackedFloat32Array([9.6, 10.4, 20.0]))
	for part: String in FootprintSource.Part:
		var whole: PcgPoints = g.evaluate_node(StringName(part), region, _hill_ground())["points"]
		var tiled := []
		for cell in cells:
			tiled.append_array(_id_strings(g.evaluate_node(StringName(part), cell, _hill_ground())["points"]))
		var rows := []
		for i in whole.size():
			var ahead := -Basis(Vector3.UP, whole.yaws[i]).z
			rows.append([whole.positions[i].x, whole.positions[i].y, whole.positions[i].z, ahead.x, ahead.z])
		tiled.sort()
		var ids := _id_strings(whole)
		ids.sort()
		report[part] = {"points": rows, "tiled_same": tiled == ids, "unique": _unique(ids)}
	report["cases"] = _footprint_cases()
	var errors := []
	for wrong: Dictionary in [{"entrances": PackedVector3Array([Vector3(0, 0, 21.0)])}, {"entrances": PackedVector3Array([Vector3(9, 0, 1)])},
			{"entrances": PackedVector3Array([Vector3(0, 0, NAN)])},
			{"footprints": [PackedVector2Array([Vector2.ZERO, Vector2.ONE, Vector2(2, 0), Vector2.ZERO])] as Array[PackedVector2Array]},
			{"offset": 0.0}]:
		var props := {"footprints": footprints}
		props.merge(wrong, true)
		errors.append(_graph(1, [_node(FootprintSource, &"bad", props)]).evaluate_node(&"bad", region)["error"])
	report["errors"] = errors
	return report


static func _unique(ids: Array) -> bool:
	var seen := {}
	for id: String in ids:
		seen[id] = true
	return seen.size() == ids.size()


## Shapes that go wrong easily, each as the [x, z] of its points, whole and cut into 3 m cells.
func _footprint_cases() -> Dictionary:
	var box := func(x: float, z: float, w: float, d: float) -> PackedVector2Array:
		return PackedVector2Array([Vector2(x, z), Vector2(x + w, z), Vector2(x + w, z + d), Vector2(x, z + d)])
	var tower := func(sides: int) -> PackedVector2Array:
		var ring := PackedVector2Array()
		for i in sides:
			ring.append(Vector2.from_angle(TAU * i / sides) * 4.0)
		return ring
	var far := Vector2(100000.0, -70000.0)
	var moved := PackedVector2Array()
	for vertex: Vector2 in box.call(0.0, 0.0, 21.0, 11.0):
		moved.append(vertex + far)
	var cut := PackedVector2Array([Vector2(0, 0), Vector2(10, 0), Vector2(20, 0), Vector2(20, 10), Vector2(0, 10)])
	var part := FootprintSource.Part
	var cases := {
		"door_by_corner": {"part": part.ENTRANCES, "footprints": [box.call(0.0, 0.0, 20.0, 10.0)],
			"entrances": PackedVector3Array([Vector3(0, 0, 1.0)]), "entrance_clear": 6.0},
		"two_doors": {"part": part.ENTRANCES, "footprints": [box.call(0.0, 0.0, 20.0, 10.0)],
			"entrances": PackedVector3Array([Vector3(0, 0, 5.0), Vector3(0, 0, 6.5)])},
		"narrow_gap": {"part": part.WALLS, "footprints": [box.call(0.0, 0.0, 10.0, 10.0), box.call(10.6, 0.0, 10.0, 10.0)]},
		"terrace": {"part": part.OUTER_CORNERS, "footprints": [box.call(0.0, 0.0, 10.0, 8.0), box.call(10.0, 0.0, 10.0, 8.0)]},
		"door_at_vertex": {"part": part.WALLS, "footprints": [cut], "spacing": 2.0, "corner_clear": 0.0,
			"entrances": PackedVector3Array([Vector3(0, 0, 10.0)]), "entrance_clear": 2.5},
		"tower_36": {"part": part.WALLS, "footprints": [tower.call(36)], "spacing": 2.0},
		"tower_24": {"part": part.OUTER_CORNERS, "footprints": [tower.call(24)]},
		"far": {"part": part.WALLS, "footprints": [moved], "spacing": 2.0},
	}
	var report := {}
	for label: String in cases:
		var props: Dictionary = cases[label]
		var outlines: Array[PackedVector2Array] = []
		outlines.assign(props["footprints"])
		props["footprints"] = outlines
		var origin := far if label == "far" else Vector2.ZERO
		var g := _graph(1, [_node(FootprintSource, &"case", props)])
		var region := Rect2(origin - Vector2(12, 12), Vector2(48, 48))
		var steps := PackedFloat32Array(range(3, 48, 3))
		var whole: PcgPoints = g.evaluate_node(&"case", region)["points"]
		var tiled := []
		for cell in PcgGraph.tile_region(region, steps, steps):
			tiled.append_array(_id_strings(g.evaluate_node(&"case", cell)["points"]))
		var ids := _id_strings(whole)
		tiled.sort()
		ids.sort()
		report[label] = {"tiled_same": tiled == ids and _unique(ids),
			"points": Array(whole.positions).map(func(p: Vector3) -> Array: return [p.x - origin.x, p.z - origin.y])}
	return report


func _check_prune_and_merge() -> Dictionary:
	var g := _graph(9, [
		_node(GridSource, &"hi", {"spacing": 6.0, "jitter": 0.4, "priority": 10.0, "radius": 1.8}),
		_node(GridSource, &"lo", {"spacing": 2.0, "jitter": 0.6, "priority": 1.0, "radius": 1.0}),
		_node(MergeNode, &"mg", {"inputs": [&"hi", &"lo"] as Array[StringName]}),
		_node(SelfPrune, &"pr", {"input": &"mg", "use_point_radius": true}),
	])
	var region := Rect2(0, 0, 30, 30)
	var hi_pts: PcgPoints = g.evaluate_node(&"hi", region)["points"]
	var res := g.evaluate_node(&"pr", region)
	var kept: PcgPoints = res["points"]
	var kept_arr := []
	for i in kept.size():
		kept_arr.append([kept.positions[i].x, kept.positions[i].z, kept.radii[i], kept.priorities[i]])
	return {"hi_count": hi_pts.size(), "kept": kept_arr, "inexact": res["inexact"]}


## 16-point strictly decreasing priority chain (spacing 1.0 m, radius 0.6 m -> overlap 1.2 m): takes 8 MIS rounds
## (> ROUND_BUDGETS max of 7), forcing `_finish_greedy`, setting `result.inexact = true` and naming `chain_prune`.
func _check_inexact_chain() -> Dictionary:
	var items := []
	var names: Array[StringName] = []
	for k in 16:
		var lbl := StringName("c_%d" % k)
		names.append(lbl)
		var x := 0.5 + float(k)
		items.append(_node(CurveSource, lbl, {
			"polyline": PackedVector3Array([Vector3(x, 0, 0), Vector3(x + 0.1, 0, 0)]),
			"spacing": 1.0, "priority": float(20 - k), "radius": 0.6,
		}))
	items.append(_node(MergeNode, &"chain_merge", {"inputs": names}))
	items.append(_node(SelfPrune, &"chain_prune", {"input": &"chain_merge", "radius": 0.6, "use_point_radius": true}))
	items.append(_node(MultiMeshOutput, &"chain_out", {"input": &"chain_prune", "meshes": [BoxMesh.new()] as Array[Resource]}))
	var res := _graph(1, items).evaluate(Rect2(0, -2, 20, 4))
	var batch: Dictionary = res.outputs[&"chain_out"]
	var xforms: PackedFloat32Array = batch["transforms"]
	var xs := []
	for i in (batch["ids"] as PackedInt64Array).size():
		xs.append(xforms[i * 12 + 3])
	var inexact_names := []
	for n in res.inexact_nodes:
		inexact_names.append(String(n))
	return {"ok": res.ok, "inexact": res.inexact, "inexact_nodes": inexact_names, "xs": xs}


## Exercises `canonical_order` past the 21-bit packed index boundary (2,097,153 plain ids) plus multi-chunk ties.
func _check_canonical_limit() -> Dictionary:
	var n := PcgPoints.PACKED_INDEX_LIMIT + 1  # 2,097,153: index 2,097,152 overflows 21 bits
	var ids := PackedInt64Array()
	ids.resize(n)
	for i in n:
		ids[i] = (n - i) << 22
	var ord := PcgPoints.canonical_order(ids)
	var mono := ord.size() == n
	var seen_sum := 0
	for k in ord.size():
		seen_sum += ord[k]
		if k > 0 and ids[ord[k - 1]] > ids[ord[k]]:
			mono = false
			break
	# Multi-chunk tie-breaking test (chunk_limit = 7 across 60 entries with duplicate primary keys).
	var p := PackedInt64Array()
	var s := PackedInt64Array()
	p.resize(60)
	s.resize(60)
	for i in 60:
		p[i] = ((i * 17) % 9) << 25
		s[i] = (60 - i) * 13
	var t_ord := PcgPoints.canonical_order(p, s, 7)
	var ties_ok := t_ord.size() == 60
	for k in range(1, t_ord.size()):
		var a := t_ord[k - 1]
		var b := t_ord[k]
		if p[a] > p[b] or (p[a] == p[b] and s[a] > s[b]):
			ties_ok = false
			break
	return {
		"n": n, "first": ord[0], "second": ord[1], "last": ord[n - 1],
		"monotonic": mono, "sum_ok": seen_sum == n * ((n - 1) >> 1), "ties_ok": ties_ok,
	}


func _check_cells() -> Dictionary:
	var g := _rich_graph(42, Vector2.ZERO)
	var ground := _hill_ground()
	var region := Rect2(0, 0, 40, 40)
	var whole := g.evaluate(region, ground)
	var grid2 := PcgGraph.tile_region(region, PackedFloat32Array([20.0]), PackedFloat32Array([20.0]))
	var grid3 := PcgGraph.tile_region(region, PackedFloat32Array([13.0, 27.0]), PackedFloat32Array([11.0, 26.0]))
	var r2 := g.evaluate_cells(grid2, ground)
	var r3 := g.evaluate_cells(grid3, ground)
	return {
		"whole_hash": whole.sha256(), "whole_count": whole.point_count(), "whole_inexact": whole.inexact,
		"grid2_hash": r2.sha256(), "grid2_count": r2.point_count(), "grid2_inexact": r2.inexact,
		"grid3_hash": r3.sha256(), "grid3_count": r3.point_count(), "grid3_inexact": r3.inexact,
	}


## Far negative and positive coordinates across 5 seeds with uneven cells + a point placed right on a cell border.
func _check_far_cells() -> Dictionary:
	var origins: Array[Vector2] = [Vector2(-13312.5, 7104.25), Vector2(24576.75, -18432.25)]
	var seeds: Array[int] = [1, 7, 42, 101, 999]
	var ground := _hill_ground()
	var cases := []
	for origin in origins:
		var region := Rect2(origin.x, origin.y, 40.0, 40.0)
		var cells := PcgGraph.tile_region(region, PackedFloat32Array([11.3, 27.2]), PackedFloat32Array([9.7, 27.1]))
		var seam_x := cells[0].end.x
		var seam_z := cells[0].end.y
		for s in seeds:
			var g := _rich_graph(s, origin)
			# Add a curve point landing squarely on the interior float32 border (seam_x, seam_z).
			var seam_src := _node(CurveSource, &"seam_pt", {
				"polyline": PackedVector3Array([Vector3(seam_x, 0, seam_z), Vector3(seam_x + 0.1, 0, seam_z)]),
				"spacing": 1.0, "priority": 20.0, "radius": 0.4,
			})
			var seam_out := _node(MultiMeshOutput, &"seam_out", {"input": &"seam_pt", "meshes": [BoxMesh.new()] as Array[Resource]})
			g.nodes.append(seam_src)
			g.nodes.append(seam_out)
			var whole := g.evaluate(region, ground)
			var tiled := g.evaluate_cells(cells, ground)
			var seam_hits := 0
			for cell in cells:
				seam_hits += g.evaluate(cell, ground).point_count([&"seam_out"])
			cases.append({
				"origin": [origin.x, origin.y], "seed": s,
				"whole_count": whole.point_count(), "tiled_count": tiled.point_count(),
				"hash_match": whole.sha256() == tiled.sha256(),
				"inexact": whole.inexact or tiled.inexact,
				"seam_hits": seam_hits,
			})
	return {"cases": cases}


func _check_unrelated_node() -> Dictionary:
	var g := _rich_graph(42, Vector2.ZERO)
	var ground := _hill_ground()
	var region := Rect2(0, 0, 40, 40)
	var before := g.evaluate(region, ground)
	g.nodes.insert(0, _node(PoissonSource, &"extra_src", {"min_distance": 3.0}))
	g.nodes.append(_node(MultiMeshOutput, &"extra_out", {"input": &"extra_src", "meshes": [BoxMesh.new()] as Array[Resource]}))
	var after := g.evaluate(region, ground)
	return {
		"before_hash": before.sha256([&"main_out"]), "after_hash": after.sha256([&"main_out"]),
		"before_count": before.point_count([&"main_out"]), "after_count": after.point_count([&"main_out"]),
		"extra_count": after.point_count([&"extra_out"]), "inexact": before.inexact or after.inexact,
	}


func _check_edits() -> Dictionary:
	var src := _node(GridSource, &"g", {"spacing": 4.0, "jitter": 0.3})
	var tr := _node(TransformNode, &"t", {"input": &"g", "yaw_range": Vector2(0, 90), "scale_range": Vector2(0.8, 1.2)})
	var g := _graph(5, [src, tr, _node(MultiMeshOutput, &"out", {"input": &"t", "meshes": [BoxMesh.new()] as Array[Resource]})])
	var region := Rect2(0, 0, 20, 20)
	var b_ids: PackedInt64Array = g.evaluate(region).outputs[&"out"]["ids"]
	var del_id := b_ids[0]
	var mov_id := b_ids[1]
	var keep_id := b_ids[2]
	var add_id := 777001
	var mov_xf := Transform3D(Basis(Vector3.UP, 1.23), Vector3(12.5, 3.0, 7.5))
	var add_xf := Transform3D(Basis.IDENTITY.scaled(Vector3(2, 2, 2)), Vector3(1.25, 0.5, 1.75))
	var edits := PcgEdits.new()
	edits.remove_point(del_id)
	edits.move_point(mov_id, mov_xf)
	edits.add_point(add_id, add_xf, &"out")
	var r1 := g.evaluate(region, null, edits)
	src.set(&"jitter", 0.9)
	tr.set(&"yaw_range", Vector2(120, 240))
	tr.set(&"scale_range", Vector2(1.5, 2.0))
	tr.set(&"offset", Vector3(0, 0.7, 0))
	var r2 := g.evaluate(region, null, edits)
	var b1: Dictionary = r1.outputs[&"out"]
	var b2: Dictionary = r2.outputs[&"out"]
	return {
		"del_in_r1": (b1["ids"] as PackedInt64Array).has(del_id), "del_in_r2": (b2["ids"] as PackedInt64Array).has(del_id),
		"mov_r1": _find_xform(b1, mov_id), "mov_r2": _find_xform(b2, mov_id), "mov_expected": _xf_arr(mov_xf),
		"add_r1": _find_xform(b1, add_id), "add_r2": _find_xform(b2, add_id), "add_expected": _xf_arr(add_xf),
		"keep_r1": _find_xform(b1, keep_id), "keep_r2": _find_xform(b2, keep_id),
		"inexact": r1.inexact or r2.inexact,
	}


## Moves a point across cell borders (and one outside the region) and checks single-cell and union evaluation.
func _check_moved_across_cells() -> Dictionary:
	var g := _graph(13, [
		_node(GridSource, &"g", {"spacing": 5.0, "jitter": 0.3}),
		_node(MultiMeshOutput, &"out", {"input": &"g", "meshes": [BoxMesh.new(), BoxMesh.new()] as Array[Resource]}),
	])
	var region := Rect2(0, 0, 40, 40)
	var cells := PcgGraph.tile_region(region, PackedFloat32Array([20.0]), PackedFloat32Array([20.0]))
	var cell_old := cells[0]  # [0, 20) x [0, 20)
	var cell_new := cells[3]  # [20, 40) x [20, 40)
	var old_ids: PackedInt64Array = g.evaluate(cell_old).outputs[&"out"]["ids"]
	var cross_id := old_ids[0]
	var away_id := old_ids[1]
	var dst_xf := Transform3D(Basis(Vector3.UP, 0.85), Vector3(31.25, 1.5, 28.75))
	var edits := PcgEdits.new()
	edits.move_point(cross_id, dst_xf)
	edits.move_point(away_id, Transform3D(Basis.IDENTITY, Vector3(60.0, 0.0, 60.0)))
	var r_old := g.evaluate(cell_old, null, edits)
	var r_new := g.evaluate(cell_new, null, edits)
	var r_whole := g.evaluate(region, null, edits)
	var r_union := g.evaluate_cells(cells, null, edits)
	var new_ids: PackedInt64Array = r_new.outputs[&"out"]["ids"]
	var new_occurrences := 0
	for id in new_ids:
		if id == cross_id:
			new_occurrences += 1
	# Multi-output graph with explicit target scoping: moved point only appears in `out_a`, not `out_b`.
	var g2 := _graph(13, [
		_node(GridSource, &"ga", {"spacing": 8.0, "jitter": 0.2}),
		_node(GridSource, &"gb", {"spacing": 9.0, "jitter": 0.2}),
		_node(MultiMeshOutput, &"out_a", {"input": &"ga", "meshes": [BoxMesh.new()] as Array[Resource]}),
		_node(MultiMeshOutput, &"out_b", {"input": &"gb", "meshes": [BoxMesh.new()] as Array[Resource]}),
	])
	var m_id: int = (g2.evaluate(cell_old).outputs[&"out_a"]["ids"] as PackedInt64Array)[0]
	var m_edits := PcgEdits.new()
	m_edits.move_point(m_id, dst_xf, &"out_a")
	var m_new := g2.evaluate(cell_new, null, m_edits)
	var m_whole := g2.evaluate(region, null, m_edits)
	var m_union := g2.evaluate_cells(cells, null, m_edits)
	return {
		"in_old": (r_old.outputs[&"out"]["ids"] as PackedInt64Array).has(cross_id),
		"away_in_whole": (r_whole.outputs[&"out"]["ids"] as PackedInt64Array).has(away_id),
		"new_occurrences": new_occurrences,
		"new_xform": _find_xform(r_new.outputs[&"out"], cross_id),
		"expected_xform": _xf_arr(dst_xf),
		"whole_count": r_whole.point_count(), "union_count": r_union.point_count(),
		"hash_match": r_whole.sha256() == r_union.sha256(),
		"multi_in_a": (m_new.outputs[&"out_a"]["ids"] as PackedInt64Array).has(m_id),
		"multi_in_b": (m_new.outputs[&"out_b"]["ids"] as PackedInt64Array).has(m_id),
		"multi_hash_match": m_whole.sha256() == m_union.sha256(),
		"inexact": r_whole.inexact or r_union.inexact or m_whole.inexact or m_union.inexact,
	}


func _check_weights_and_spawn() -> Dictionary:
	var g := _graph(19, [
		_node(GridSource, &"wsrc", {"spacing": 2.0, "jitter": 0.5}),
		_node(MultiMeshOutput, &"wout", {"input": &"wsrc",
			"meshes": [BoxMesh.new(), BoxMesh.new(), BoxMesh.new()] as Array[Resource],
			"weights": PackedFloat32Array([1.0, 3.0, 6.0])}),
	])
	var res := g.evaluate(Rect2(0, 0, 100, 100))
	var choices: PackedInt32Array = res.outputs[&"wout"]["choices"]
	var counts := [0, 0, 0]
	for c in choices:
		counts[c] += 1
	var holder := Node3D.new()
	var mm_nodes := res.spawn(holder)
	var mm_insts := 0
	for n in mm_nodes:
		mm_insts += (n as MultiMeshInstance3D).multimesh.instance_count
	holder.free()
	var prop := Node3D.new()
	var packed := PackedScene.new()
	packed.pack(prop)
	prop.free()
	var sres := _graph(1, [
		_node(GridSource, &"ssrc", {"spacing": 10.0, "jitter": 0.0}),
		_node(SceneOutput, &"sout", {"input": &"ssrc", "scenes": [packed] as Array[Resource]}),
	]).evaluate(Rect2(0, 0, 20, 20))
	var sholder := Node3D.new()
	var scene_origins := []
	for n in sres.spawn(sholder):
		scene_origins.append(_v3((n as Node3D).transform.origin))
	sholder.free()
	return {"total": choices.size(), "counts": counts, "mm_nodes": mm_nodes.size(),
		"mm_instances": mm_insts, "scene_origins": scene_origins, "inexact": res.inexact or sres.inexact}


func _check_district_1km2() -> Dictionary:
	var streets: Array[PackedVector3Array] = []
	for i in 10:
		var c := 50.0 + i * 100.0
		streets.append(PackedVector3Array([Vector3(c, 0, 0), Vector3(c, 0, 1000)]))
		streets.append(PackedVector3Array([Vector3(0, 0, c), Vector3(1000, 0, c)]))
	var g := _graph(101, [
		_node(CurveSource, &"lamps", {"polylines": streets, "spacing": 10.0, "offset": 5.0,
			"side": CurveSource.Side.BOTH, "priority": 10.0, "radius": 1.0}),
		_node(PoissonSource, &"trees_raw", {"min_distance": 6.0, "attempts": 6, "priority": 5.0, "radius": 2.0}),
		_node(DistanceFilter, &"trees_near", {"input": &"trees_raw", "polylines": streets, "min_distance": 6.0, "max_distance": 22.0}),
		_node(MergeNode, &"street_merge", {"inputs": [&"lamps", &"trees_near"] as Array[StringName]}),
		_node(SelfPrune, &"street_prune", {"input": &"street_merge", "use_point_radius": true}),
		_node(MultiMeshOutput, &"street_out", {"input": &"street_prune",
			"meshes": [BoxMesh.new(), BoxMesh.new()] as Array[Resource], "weights": PackedFloat32Array([1.0, 3.0])}),
		_node(GridSource, &"clutter_raw", {"spacing": 2.4, "jitter": 0.85}),
		_node(DistanceFilter, &"off_road", {"input": &"clutter_raw", "polylines": streets, "min_distance": 4.5}),
		_node(NoiseFilter, &"patch", {"input": &"off_road", "frequency": 0.015, "threshold": -0.25}),
		_node(TransformNode, &"c_tr", {"input": &"patch", "align_to_normal": true,
			"yaw_range": Vector2(0, 360), "scale_range": Vector2(0.7, 1.4)}),
		_node(MultiMeshOutput, &"clutter_out", {"input": &"c_tr",
			"meshes": [BoxMesh.new(), BoxMesh.new(), BoxMesh.new()] as Array[Resource],
			"weights": PackedFloat32Array([2.0, 3.0, 5.0])}),
	])
	var region := Rect2(0, 0, 1000, 1000)
	var ground := PcgGround.flat(0.0)
	var hashes := []
	var counts := []
	var seconds := []
	var any_inexact := false
	for _run in 3:
		var t0 := Time.get_ticks_usec()
		var res := g.evaluate(region, ground)
		var h := res.sha256()
		hashes.append(h)
		counts.append(res.point_count())
		seconds.append(snappedf((Time.get_ticks_usec() - t0) / 1e6, 0.001))
		any_inexact = any_inexact or res.inexact
	return {"hashes": hashes, "counts": counts, "seconds": seconds, "inexact": any_inexact}


static func _v3(v: Vector3) -> Array:
	return [v.x, v.y, v.z]


static func _id_strings(pts: PcgPoints) -> Array:
	var out := []
	for id in pts.ids:
		out.append(str(id))
	return out


static func _xf_arr(t: Transform3D) -> Array:
	return [
		t.basis.x.x, t.basis.y.x, t.basis.z.x, t.origin.x,
		t.basis.x.y, t.basis.y.y, t.basis.z.y, t.origin.y,
		t.basis.x.z, t.basis.y.z, t.basis.z.z, t.origin.z,
	]


static func _find_xform(batch: Dictionary, target_id: int) -> Array:
	var ids: PackedInt64Array = batch["ids"]
	var xforms: PackedFloat32Array = batch["transforms"]
	for i in ids.size():
		if ids[i] == target_id:
			var out := []
			for m in 12:
				out.append(xforms[i * 12 + m])
			return out
	return []
