extends SceneTree
## Checks what still stands after a break: `AaaSupportGraph` alone (answers and cost), then walls and an `AaaStructure`
## in physics. Runs headless and prints one JSON line:
##
##     godot --headless --path game --script res://addons/aaa_destruction/support_check.gd

const VoronoiFracture := preload("res://addons/aaa_destruction/voronoi_fracture.gd")
const FractureBody := preload("res://addons/aaa_destruction/fracture_body.gd")
const SupportGraph := preload("res://addons/aaa_destruction/support_graph.gd")
const Structure := preload("res://addons/aaa_destruction/structure.gd")

const WALL := Vector3(4.0, 3.0, 0.3)
const DENSITY := 2400.0
const STRENGTH := 80000.0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var report := {}
	_check_graph(report)
	_check_beams(report)
	_check_incremental(report)
	_check_cost(report)
	await _check_untouched(report)
	await _check_base_shot_out(report)
	await _check_hole(report)
	await _check_body_beam(report)
	await _check_stacked(report)
	await _check_slab(report)
	await _check_freed(report)
	await _check_reparent(report)
	await _check_left_alone(report)
	await _check_second_hit(report)
	await _check_frame_cost(report)
	await _check_large(report)
	await _check_while_adding(report)
	FractureBody.clear_live_bodies()
	FractureBody.clear_settled_bodies()
	await process_frame
	print("BUILD SUPPORT " + JSON.stringify(report))
	quit(0)


# --- the graph alone ------------------------------------------------------------------------------------------------


func _parts(box: Vector3, count: int, rng_seed: int) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for chunk in VoronoiFracture.fracture(box, count, rng_seed):
		var part: Dictionary = chunk["support"]
		part["com"] = chunk["center_of_mass"]
		out.append(part)
	return out


## A solved graph of one box whose pieces on `side` are supports.
func _graph(parts: Array[Dictionary], side: int) -> AaaSupportGraph:
	var graph := SupportGraph.new()
	graph.add_block(SupportGraph.block_from_chunks(parts, DENSITY, STRENGTH, Vector3.UP))
	for i in parts.size():
		for skin: Array in parts[i]["skins"]:
			if int(skin[0]) == side:
				graph.set_ground(i)
	return graph


## Solves until nothing more comes down.
func _settle(graph: AaaSupportGraph) -> Dictionary:
	var fallen := PackedInt32Array()
	var cracked := PackedInt32Array()
	var rounds := 0
	while graph.is_dirty():
		var step := graph.solve()
		fallen.append_array(step["fallen"])
		cracked.append_array(step["cracked"])
		rounds += 1
	return {"fallen": fallen, "cracked": cracked, "rounds": rounds}


func _worst_load(graph: AaaSupportGraph) -> float:
	var worst := 0.0
	for v in graph.size():
		if graph.level[v] > 0:
			worst = maxf(worst, graph.burden[v] / graph.grip[v])
	return worst


func _check_graph(report: Dictionary) -> void:
	var rows := []
	for rng_seed in [7, 8, 9]:
		var parts := _parts(WALL, 200, rng_seed)
		var graph := _graph(parts, 5)
		var whole := _settle(graph)
		var row := {
			"pieces": graph.size(), "links": graph.link_count(), "worst_load": _worst_load(graph),
			"whole_down": whole["fallen"].size() + whole["cracked"].size(),
		}
		# A round hole of 0.6 m radius in the middle.
		var hit := 0
		for i in parts.size():
			if (parts[i]["com"] as Vector3).length() < 0.6:
				graph.kill(i)
				hit += 1
		var hole := _settle(graph)
		row["hole_hit"] = hit
		row["hole_down"] = hole["fallen"].size() + hole["cracked"].size()
		# Then everything that stood on the ground.
		for v in graph.size():
			if graph.ground[v]:
				graph.kill(v)
		var before := graph.alive_count()
		var base := _settle(graph)
		row["base_before"] = before
		row["base_fallen"] = base["fallen"].size()
		row["base_left"] = graph.alive_count()
		rows.append(row)
	report["graph"] = rows
	# No wall may come down by itself, whatever its cut.
	var weak := 0
	var walls := 0
	for rng_seed in 60:
		for shape: Array in [[WALL, 40], [WALL, 120], [Vector3(2.0, 12.0, 0.3), 120], [Vector3(6.0, 2.5, 0.15), 60]]:
			var graph := _graph(_parts(shape[0], shape[1], rng_seed), 5)
			var end := _settle(graph)
			walls += 1
			weak += int(end["fallen"].size() + end["cracked"].size() > 0)
	for rng_seed in 3:
		walls += 1
		var end := _settle(_tower(2, 5, 60, rng_seed))
		weak += int(end["fallen"].size() + end["cracked"].size() > 0)
	report["own_weight"] = {"walls": walls, "came_down": weak}


## Beams fixed at one end: each metre adds load at the root until it cracks there.
func _check_beams(report: Dictionary) -> void:
	var rows := []
	for length: float in [1.0, 2.0, 3.0, 4.0, 5.0, 6.0]:
		var down := []
		for rng_seed in [1, 2, 3]:
			var parts := _parts(Vector3(length, 1.0, 0.3), roundi(length * 20.0), rng_seed)
			var graph := _graph(parts, 3)
			var end := _settle(graph)
			down.append(float(end["fallen"].size() + end["cracked"].size()) / graph.size())
		rows.append({"length_m": length, "down_share": down})
	report["beams"] = rows


## Random hits: solving what changed must give the same pieces, levels and loads as solving it all.
func _check_incremental(report: Dictionary) -> void:
	var rng := RandomNumberGenerator.new()
	var rounds := 0
	var different := 0
	var came_down := 0
	for rng_seed in 6:
		rng.seed = rng_seed
		var a := _tower(3, 2, 60, rng_seed)
		var b := _tower(3, 2, 60, rng_seed)
		_settle(a)
		_settle(b)
		for hit in 40:
			for k in rng.randi_range(1, 6):
				var v := rng.randi_range(0, a.size() - 1)
				a.kill(v)
				b.kill(v)
			while a.is_dirty():
				var one := a.solve()
				var two := b.solve_all()
				rounds += 1
				came_down += one["fallen"].size() + one["cracked"].size()
				var same: bool = one["fallen"] == two["fallen"] and one["cracked"] == two["cracked"] \
						and a.level == b.level and a.alive == b.alive
				for v in a.size():
					if a.level[v] > 0 and (a.burden[v] != b.burden[v] or a.grip[v] != b.grip[v]):
						same = false
				different += int(not same)
	report["incremental"] = {"rounds": rounds, "different": different, "came_down": came_down}


## `wide` x `high` walls joined side to side and on top of each other in one graph, the lowest on the ground.
func _tower(wide: int, high: int, count: int, rng_seed: int) -> AaaSupportGraph:
	var graph := SupportGraph.new()
	var walls := []
	for y in high:
		for x in wide:
			var parts := _parts(WALL, count, rng_seed * 100 + y * wide + x)
			var block := SupportGraph.block_from_chunks(parts, DENSITY, STRENGTH, Vector3.UP)
			var base := graph.add_block(block)
			if y == 0:
				for i in parts.size():
					for skin: Array in parts[i]["skins"]:
						if int(skin[0]) == 5:
							graph.set_ground(base + i)
			walls.append([base, block["skins"], Transform3D(Basis.IDENTITY, Vector3(x * WALL.x, y * WALL.y, 0.0))])
	for i in walls.size():
		var pairs := []
		if i % wide > 0:
			pairs.append(i - 1)
		if i >= wide:
			pairs.append(i - wide)
		for j: int in pairs:
			var joints := []
			for side: Array in SupportGraph.touching_sides(WALL, walls[i][2], WALL, walls[j][2], 0.05):
				for shared: Array in SupportGraph.shared_areas(walls[i][1], walls[i][2], side[0], walls[j][1],
						walls[j][2], side[1], side[2]):
					joints.append([walls[i][0] + shared[0], walls[j][0] + shared[1], shared[2] * STRENGTH * 0.5,
							shared[2] * STRENGTH * SupportGraph.BEARING, (side[2] as Vector3).y])
			graph.add_joints(joints)
	return graph


func _check_cost(report: Dictionary) -> void:
	var cost := {}
	var parts := _parts(WALL, 200, 7)
	var builds: Array[float] = []
	var on_main := [0]
	for i in 40:
		var id := WorkerThreadPool.add_task(func() -> void:
			var t0 := Time.get_ticks_usec()
			SupportGraph.block_from_chunks(parts, DENSITY, STRENGTH, Vector3.UP)
			builds.append((Time.get_ticks_usec() - t0) / 1000.0)
			on_main[0] += int(OS.get_thread_caller_id() == OS.get_main_thread_id()))
		WorkerThreadPool.wait_for_task_completion(id)
	cost["build_200_ms"] = _spread(builds)
	cost["build_on_main"] = on_main[0]

	var small := _tower(1, 1, 200, 7)
	cost["first_solve_200_ms"] = _first_solve(small)
	cost["hit_200_ms"] = _hits(func() -> AaaSupportGraph: return _tower(1, 1, 200, 7), 6, 12)
	var before := OS.get_static_memory_usage()
	var big := _tower(5, 5, 200, 3)
	var measured := OS.get_static_memory_usage() - before
	cost["big_pieces"] = big.size()
	cost["big_links"] = big.link_count()
	cost["first_solve_5000_ms"] = _first_solve(big)
	cost["memory_bytes_per_piece"] = float(big.memory_bytes()) / big.size()
	cost["memory_measured_bytes_per_piece"] = float(measured) / big.size()
	var held_before := OS.get_static_memory_usage()
	var kept := SupportGraph.block_from_chunks(_parts(WALL, 200, 11), DENSITY, STRENGTH, Vector3.UP)
	cost["wall_block_bytes_per_piece"] = float(OS.get_static_memory_usage() - held_before) / int(kept["count"])
	cost["hit_5000_ms"] = _hits(func() -> AaaSupportGraph: return big, 1, 60)
	report["cost"] = cost


func _first_solve(graph: AaaSupportGraph) -> Dictionary:
	var times: Array[float] = []
	for i in 10:
		var t0 := Time.get_ticks_usec()
		graph.solve_all()
		times.append((Time.get_ticks_usec() - t0) / 1000.0)
	return _spread(times)


## Hits of about 0.35 m radius at random places. Every solve counts, also those of the cracking that follows.
func _hits(make: Callable, graphs: int, hits: int) -> Dictionary:
	var rng := RandomNumberGenerator.new()
	rng.seed = 5
	var times: Array[float] = []
	var came_down := 0
	for g in graphs:
		var graph: AaaSupportGraph = make.call()
		_settle(graph)
		for hit in hits:
			var v := rng.randi_range(0, graph.size() - 1)
			if not graph.alive[v]:
				continue
			for u in graph.neighbours(v):
				graph.kill(u)
			graph.kill(v)
			while graph.is_dirty():
				var t0 := Time.get_ticks_usec()
				var step := graph.solve()
				times.append((Time.get_ticks_usec() - t0) / 1000.0)
				came_down += step["fallen"].size() + step["cracked"].size()
	var out := _spread(times)
	out["came_down"] = came_down
	return out


func _spread(times: Array[float]) -> Dictionary:
	var sorted := times.duplicate()
	sorted.sort()
	return {"best": sorted[0], "median": sorted[sorted.size() >> 1], "p90": sorted[int(sorted.size() * 0.9)],
			"worst": sorted[-1], "runs": sorted.size()}


# --- walls in physics -----------------------------------------------------------------------------------------------


func _arena() -> Node3D:
	var arena := Node3D.new()
	var ground := StaticBody3D.new()
	ground.position.y = -0.5
	var col := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(80.0, 1.0, 80.0)
	col.shape = box
	ground.add_child(col)
	arena.add_child(ground)
	root.add_child(arena)
	return arena


func _wall(parent: Node3D, box: Vector3, count: int, rng_seed: int, at: Vector3) -> AaaFractureBody:
	var wall := FractureBody.new()
	wall.size = box
	wall.chunk_count = count
	wall.rng_seed = rng_seed
	wall.density = DENSITY
	wall.hold_radius = 0.45
	wall.spawn_foot_rubble = false
	wall.small_piece_size = 0.0
	wall.position = at
	parent.add_child(wall)
	return wall


func _steps(count: int) -> void:
	for i in count:
		await physics_frame


## Hits a wall and waits until its pieces are in.
func _hit(wall: AaaFractureBody, at: Vector3, impulse := 60.0) -> void:
	wall.break_at(at, impulse)
	while not wall.is_broken:
		await process_frame


## Shoots out a wall's lowest row from one end to the other.
func _shoot_base(wall: AaaFractureBody) -> void:
	wall.hold_radius = 0.85
	var foot := wall.global_position.y - wall.size.y * 0.5 + 0.12
	var x := -wall.size.x * 0.5
	while x <= wall.size.x * 0.5 + 0.01:
		await _hit(wall, Vector3(wall.global_position.x + x, foot, wall.global_position.z + 0.55), 900.0)
		x += 0.4


## Held pieces above what is left of a wall's lowest row.
func _hanging(wall: AaaFractureBody) -> int:
	var n := 0
	for body in wall.live_chunks():
		n += int(body.get_meta(&"aaa_held", false) and body.position.y > 0.7 - wall.size.y * 0.5)
	return n


func _held_names(wall: AaaFractureBody) -> String:
	var held := PackedStringArray()
	for body in wall.live_chunks():
		if body.get_meta(&"aaa_held", false):
			held.append(String(body.name))
	return ",".join(held).sha256_text()


func _highest(wall: AaaFractureBody) -> float:
	var top := -INF
	for body in wall.live_chunks():
		top = maxf(top, body.global_position.y)
	return top


func _count_collapses(source: Object) -> Dictionary:
	var seen := {"signals": 0, "pieces": 0, "finite": true}
	source.connect(&"collapsed", func(point: Vector3, count: int) -> void:
		seen["signals"] += 1
		seen["pieces"] += count
		seen["finite"] = seen["finite"] and point.is_finite())
	return seen


func _check_untouched(report: Dictionary) -> void:
	var arena := _arena()
	var building := Structure.new()
	arena.add_child(building)
	var walls: Array[AaaFractureBody] = []
	for y in 3:
		walls.append(_wall(building, WALL, 40, y + 1, Vector3(0.0, 1.5 + 3.0 * y, 0.0)))
	var lone := _wall(arena, WALL, 40, 9, Vector3(8.0, 1.5, 0.0))
	walls.append(lone)
	await _steps(5)
	var running := int(building.is_physics_processing())
	var pieces := 0
	for wall in walls:
		running += int(wall.is_processing()) + int(wall.is_physics_processing())
		pieces += wall.prepared_chunk_count()
	var graph_made := building.graph() != null or lone.get_child_count(true) != 1
	# Hit the lone wall high up: the building must still have no graph, and the wall must go quiet again.
	await _hit(lone, Vector3(8.0, 2.8, 0.3))
	for i in 900:
		await physics_frame
		if not lone.is_processing() and not lone.is_physics_processing():
			break
	report["untouched"] = {
		"running": running, "pieces": pieces, "graph": graph_made,
		"building_graph_after_other_hit": building.graph() != null,
		"quiet_again": not lone.is_processing() and not lone.is_physics_processing(),
		"held": lone.held_count(),
	}
	arena.queue_free()
	await process_frame


func _check_base_shot_out(report: Dictionary) -> void:
	var rows := []
	for rng_seed in [7, 8]:
		FractureBody.clear_live_bodies()
		FractureBody.clear_settled_bodies()
		var arena := _arena()
		var wall := _wall(arena, WALL, 120, rng_seed, Vector3(0.0, 1.5, 0.0))
		var seen := _count_collapses(wall)
		await _shoot_base(wall)
		await _steps(420)
		rows.append({
			"pieces": wall.live_chunks().size(), "held_left": wall.held_count(), "highest_m": _highest(wall),
			"settled": wall.settled_count(), "collapsed": seen,
			"hanging": _hanging(wall),
		})
		arena.queue_free()
		await process_frame
	report["base_shot_out"] = rows


func _check_hole(report: Dictionary) -> void:
	var arena := _arena()
	var wall := _wall(arena, WALL, 120, 7, Vector3(0.0, 1.5, 0.0))
	var seen := _count_collapses(wall)
	await _hit(wall, Vector3(0.0, 1.5, 0.2))
	var held := wall.held_count()
	await _steps(180)
	report["hole"] = {"pieces": wall.chunk_count, "held": held, "held_after": wall.held_count(), "collapsed": seen}
	arena.queue_free()
	await process_frame


## A beam fixed to nothing but its anchored left side, 1.5 m and 6 m long.
func _check_body_beam(report: Dictionary) -> void:
	var rows := {}
	for run in [["short", 1.5], ["long", 6.0], ["long_again", 6.0]]:
		var length: float = run[1]
		var arena := _arena()
		var beam := _wall(arena, Vector3(length, 1.0, 0.3), roundi(length * 20.0), 4, Vector3(0.0, 3.0, 0.0))
		beam.anchor_sides = 8
		beam.hold_radius = 0.1
		await _hit(beam, Vector3(0.0, 3.55, 0.0), 1.0)
		var held := beam.held_count()
		await _steps(180)
		rows[run[0]] = {"held": held, "held_after": beam.held_count(), "left": _held_names(beam)}
		arena.queue_free()
		await process_frame
	report["body_beam"] = rows


func _check_stacked(report: Dictionary) -> void:
	FractureBody.clear_live_bodies()
	FractureBody.clear_settled_bodies()
	var arena := _arena()
	var building := Structure.new()
	arena.add_child(building)
	var low := _wall(building, WALL, 60, 7, Vector3(0.0, 1.5, 0.0))
	var high := _wall(building, WALL, 60, 8, Vector3(0.0, 4.5, 0.0))
	var aside := _wall(building, WALL, 60, 9, Vector3(12.0, 1.5, 0.0))
	var seen := _count_collapses(building)
	# A small hole changes nothing for the wall above.
	await _hit(low, Vector3(0.0, 1.5, 0.2))
	await _steps(60)
	var high_whole_after_hole := not high.is_broken
	await _shoot_base(low)
	await _steps(480)
	report["stacked"] = {
		"high_whole_after_hole": high_whole_after_hole, "low_hanging": _hanging(low),
		"high_broken": high.is_broken, "high_held": high.held_count(), "high_highest_m": _highest(high),
		"aside_whole": not aside.is_broken and aside.prepared_chunk_count() == 0, "collapsed": seen,
		"attach_ms": building.attach_ms, "solve_ms": building.solve_ms, "quiet_again": not building.is_physics_processing(),
	}
	arena.queue_free()
	await process_frame


## A slab on two walls loses one. The part past the other wall sticks out: 2 m holds, 5 m is too much.
func _check_slab(report: Dictionary) -> void:
	var rows := {}
	for span: float in [2.0, 5.0]:
		FractureBody.clear_live_bodies()
		FractureBody.clear_settled_bodies()
		var arena := _arena()
		var building := Structure.new()
		arena.add_child(building)
		var left := _wall(building, Vector3(0.3, 2.5, 2.0), 30, 1, Vector3(-span * 0.5, 1.25, 0.0))
		var right := _wall(building, Vector3(0.3, 2.5, 2.0), 30, 2, Vector3(span * 0.5, 1.25, 0.0))
		var slab := _wall(building, Vector3(span + 0.3, 0.2, 2.0), roundi(span * 16.0), 3, Vector3(0.0, 2.6, 0.0))
		right.hold_radius = 0.0
		await _hit(right, right.global_position + Vector3(0.3, 0.0, 0.0), 100.0)
		await _steps(240)
		rows["%.0f" % span] = {
			"left_whole": not left.is_broken, "slab_cut": slab.is_broken, "slab_pieces": slab.chunk_count,
			"slab_held": slab.held_count(),
		}
		arena.queue_free()
		await process_frame
	report["slab"] = rows


## Walls, and the whole structure, freed while they come down.
func _check_freed(report: Dictionary) -> void:
	var orphans := Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)
	var freed := 0
	for mode in ["wall_above", "in_signal", "structure", "held_piece"]:
		var arena := _arena()
		var building := Structure.new()
		arena.add_child(building)
		var low := _wall(building, WALL, 40, 7, Vector3(0.0, 1.5, 0.0))
		var high := _wall(building, WALL, 40, 8, Vector3(0.0, 4.5, 0.0))
		if mode == "in_signal":
			var victim := weakref(high)
			building.collapsed.connect(func(_point: Vector3, _count: int) -> void:
				if victim.get_ref() != null:
					(victim.get_ref() as Node).queue_free())
		await _shoot_base(low)
		match mode:
			"wall_above":
				high.free()
			"structure":
				building.free()
			"held_piece":
				for body in low.live_chunks().duplicate():
					if body.get_meta(&"aaa_held", false):
						body.free()
						break
		await _steps(120)
		if is_instance_valid(building):
			freed += int(_hanging(low) == 0)
		else:
			freed += 1
		arena.queue_free()
		await process_frame
		await process_frame
	report["freed"] = {
		"passed": freed, "orphans": int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT) - orphans),
	}


## A broken wall moved to another parent keeps standing; moved off the ground, it comes down.
func _check_reparent(report: Dictionary) -> void:
	var arena := _arena()
	var building := Structure.new()
	arena.add_child(building)
	var wall := _wall(arena, WALL, 40, 7, Vector3(0.0, 1.5, 0.0))
	await _hit(wall, Vector3(0.0, 2.8, 0.2))
	await _steps(30)
	var held := wall.held_count()
	wall.reparent(building)
	await _steps(30)
	var held_in_building := wall.held_count()
	wall.reparent(arena)
	await _steps(30)
	var held_back := wall.held_count()
	arena.remove_child(wall)
	wall.position.y += 2.0
	arena.add_child(wall)
	await _steps(30)
	report["reparent"] = {"held": held, "in_building": held_in_building, "back": held_back, "in_air": wall.held_count()}
	arena.queue_free()
	await process_frame


## Walls that must not fall: one that needs no support, and one that hung in the air before the first hit.
func _check_left_alone(report: Dictionary) -> void:
	var arena := _arena()
	var fixed := _wall(arena, WALL, 40, 7, Vector3(0.0, 1.5, 0.0))
	fixed.needs_support = false
	await _shoot_base(fixed)
	var building := Structure.new()
	arena.add_child(building)
	var low := _wall(building, WALL, 40, 7, Vector3(8.0, 1.5, 0.0))
	var sign_board := _wall(building, Vector3(2.0, 0.5, 0.1), 10, 8, Vector3(8.0, 6.0, 0.0))
	await _shoot_base(low)
	await _steps(60)
	report["left_alone"] = {
		"no_support_hanging": _hanging(fixed), "low_hanging": _hanging(low), "sign_whole": not sign_board.is_broken,
	}
	arena.queue_free()
	await process_frame


## A second hit in the frame between the pieces being ready and going in counts as well.
func _check_second_hit(report: Dictionary) -> void:
	var arena := _arena()
	var wall := _wall(arena, WALL, 40, 7, Vector3(0.0, 1.5, 0.0))
	var seen := {"broken": 0}
	wall.broken.connect(func(_point: Vector3, _count: int) -> void: seen["broken"] += 1)
	wall.break_at(Vector3(-1.5, 2.5, 0.2), 60.0)
	while not wall.is_prepared():
		await process_frame
	var in_time := not wall.is_broken
	wall.break_at(Vector3(1.5, 2.5, 0.2), 60.0)
	await _steps(10)
	report["second_hit"] = {"in_time": in_time, "broken": seen["broken"]}
	arena.queue_free()
	await process_frame


## Main-thread cost of the parts of a real collapse of 200 pieces, five times.
func _check_frame_cost(report: Dictionary) -> void:
	var attach: Array[float] = []
	var drop: Array[float] = []
	for i in 5:
		FractureBody.clear_live_bodies()
		FractureBody.clear_settled_bodies()
		var arena := _arena()
		var building := Structure.new()
		arena.add_child(building)
		var wall := _wall(building, WALL, 200, 20 + i, Vector3(0.0, 1.5, 0.0))
		await _hit(wall, Vector3(0.0, 1.5, 0.2))
		await _steps(3)
		attach.append(building.attach_ms)
		await _shoot_base(wall)
		await _steps(30)
		drop.append(building.drop_ms)
		arena.queue_free()
		await process_frame
	report["cost"]["attach_200_ms"] = _spread(attach)
	report["cost"]["drop_200_ms"] = _spread(drop)


## The first hit on a large building: the most expensive physics tick, and the same joints as from comparing every wall
## with every other.
func _check_large(report: Dictionary) -> void:
	const WIDE := Vector3(3.7, 3.0, 0.3)
	var rows := {}
	for along: int in [8, 14]:
		var ticks: Array[float] = []
		var different := 0
		var joints := 0
		var waited := 0
		for run in 3:
			var arena := _arena()
			var building := Structure.new()
			arena.add_child(building)
			var walls: Array[AaaFractureBody] = []
			for y in 3:
				for x in along:
					@warning_ignore("integer_division")
					for z in along / 2:
						walls.append(_wall(building, WIDE, 40, x + z * 20, Vector3(x * 3.7, 1.5 + y * 3.0, z * 4.0)))
			await _steps(5)
			await _hit(walls[0], walls[0].global_position + Vector3(0.0, 0.0, 0.2))
			waited = 0
			while building.graph() == null or not building._adding.is_empty():
				await physics_frame
				waited += 1
			await _steps(20)
			ticks.append(building.tick_ms)
			var brute := _join_all(building, walls)
			for v in walls.size():
				joints += _links(brute, v, walls.size()).size()
				different += int(_links(building.graph(), v, walls.size()) != _links(brute, v, walls.size())
						or building.graph().ground[v] != int(walls[v].position.y < 2.0))
			arena.queue_free()
			await process_frame
		@warning_ignore("integer_division")
		rows[str(along * (along / 2) * 3)] = {
			"tick_ms": _spread(ticks), "ticks": waited, "joints": joints / 6, "different": different,
		}
	report["large"] = rows
	# Storeys turned and shifted against each other, on and under slabs too wide for the grid.
	var arena := _arena()
	var building := Structure.new()
	arena.add_child(building)
	building.rotation.y = 0.4
	var walls: Array[AaaFractureBody] = []
	var rng := RandomNumberGenerator.new()
	rng.seed = 3
	for y in 3:
		for i in 25:
			@warning_ignore("integer_division")
			var at := Vector3((i % 5) * 4.3 + rng.randf(), 1.5 + y * 3.2, (i / 5) * 4.3 + rng.randf())
			walls.append(_wall(building, WALL, 12, i, at))
			walls[-1].rotation.y = [0.0, PI * 0.5, rng.randf() * PI][i % 3]
		var slab := Vector3(60.0 if y == 1 else 22.0, 0.2, 40.0)
		walls.append(_wall(building, slab, 12, y, Vector3(9.0, 3.1 + y * 3.2, 9.0)))
	await _steps(2)
	walls[7].hold_radius = 1.0
	await _hit(walls[7], walls[7].global_position)
	while building.graph() == null or not building._adding.is_empty():
		await physics_frame
	var brute := _join_all(building, walls)
	var mixed := {"joints": 0, "different": 0, "wide": building._wide.size()}
	for v in walls.size():
		mixed["joints"] += _links(brute, v, walls.size()).size()
		mixed["different"] += int(_links(building.graph(), v, walls.size()) != _links(brute, v, walls.size()))
	@warning_ignore("integer_division")
	mixed["joints"] /= 2
	report["mixed"] = mixed
	arena.queue_free()
	await process_frame


## Whole walls as single pieces, each compared with all before it.
func _join_all(building: AaaStructure, walls: Array[AaaFractureBody]) -> AaaSupportGraph:
	var graph := SupportGraph.new()
	var xforms: Array[Transform3D] = []
	for wall in walls:
		xforms.append(building.global_transform.affine_inverse() * wall.global_transform)
	for i in walls.size():
		var a := walls[i]
		graph.add_piece(1.0)
		var joints := []
		for j in i:
			var b := walls[j]
			for side: Array in SupportGraph.touching_sides(a.size, xforms[i], b.size, xforms[j], building.joint_gap):
				for shared: Array in SupportGraph.shared_areas([SupportGraph.box_skins(a.size)], xforms[i], side[0],
						[SupportGraph.box_skins(b.size)], xforms[j], side[1], side[2]):
					var newtons := float(shared[2]) * a.link_strength
					joints.append([i, j, newtons * building.joint_strength, newtons * SupportGraph.BEARING,
							(side[2] as Vector3).y])
		graph.add_joints(joints)
	return graph


## A piece's links to the first `count` pieces, with what they hold.
func _links(graph: AaaSupportGraph, v: int, count: int) -> Array:
	var out := []
	for j in range(graph._first[v], graph._last[v]):
		if graph._nb[j] < count:
			out.append([graph._nb[j], graph._hold[j], graph._lean[j]])
	return out


## While a building is still being added to the graph, a ground wall is shot away, two are freed (one that is in already
## and one that is not), and in the end a second building is freed. What stood on those walls comes down, the rest stays.
func _check_while_adding(report: Dictionary) -> void:
	FractureBody.clear_live_bodies()
	FractureBody.clear_settled_bodies()
	var arena := _arena()
	var building := Structure.new()
	arena.add_child(building)
	var low: Array[AaaFractureBody] = []
	var high: Array[AaaFractureBody] = []
	for i in 40:
		var at := Vector3((i % 8) * 6.0 - 21.0, 1.5, floorf(i / 8.0) * 6.0 - 12.0)
		low.append(_wall(building, WALL, 12, i, at))
		high.append(_wall(building, WALL, 12, i + 40, at + Vector3(0.0, 3.0, 0.0)))
	var other := Structure.new()
	other.position.x = 100.0
	arena.add_child(other)
	var elsewhere: Array[AaaFractureBody] = []
	for i in 40:
		elsewhere.append(_wall(other, WALL, 12, i, Vector3(0.0, 1.5, i * 2.0)))
	low[20].hold_radius = 0.0
	low[20].prepare()
	while not low[20].is_prepared():
		await process_frame
	await _hit(low[10], low[10].global_position + Vector3(0.0, 1.0, 0.2))
	while building.graph() == null:
		await physics_frame
	await physics_frame
	low[20].break_at(low[20].global_position, 60.0)
	var early := low[0]
	var late := low[39]
	var in_time := building._added > 0 and building._added < 78 and low[20].is_broken
	early.free()
	late.free()
	await _steps(120)
	var down := []
	var touched := []
	for i in 40:
		if high[i].is_broken:
			down.append(i)
		if i not in [0, 39] and low[i].is_broken:
			touched.append(i)
	var held := 0
	for i: int in down:
		held += high[i].held_count()
	await _hit(elsewhere[0], elsewhere[0].global_position + Vector3(0.0, 1.0, 0.2))
	while other.graph() == null:
		await physics_frame
	in_time = in_time and not other._adding.is_empty()
	other.free()
	await _steps(5)
	report["while_adding"] = {
		"in_time": in_time, "high_down": down, "high_held": held, "low_broken": touched,
		"quiet_again": not building.is_physics_processing(),
	}
	arena.queue_free()
	await process_frame
