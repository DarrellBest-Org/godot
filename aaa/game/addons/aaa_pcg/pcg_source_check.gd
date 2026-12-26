extends SceneTree
## Headless check of AaaPcgSource under an AaaWorldStreamer: walks a focus 300 m, then compares what is loaded with the
## graph evaluated in one go. Prints one `BUILD PCG_SOURCE {json}` line.

const Check := preload("res://addons/aaa_pcg/pcg_check.gd")
const PcgGraph := preload("res://addons/aaa_pcg/pcg_graph.gd")
const PcgGround := preload("res://addons/aaa_pcg/pcg_ground.gd")
const PcgEdits := preload("res://addons/aaa_pcg/pcg_edits.gd")
const CurveSource := preload("res://addons/aaa_pcg/nodes/curve_source.gd")
const CELL := 33.3

var _threads := {}
var _lock := Mutex.new()


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var walked := await _walk()
	var report := {"walk": walked, "edits": await _edits(), "errors": _errors()}
	print("BUILD PCG_SOURCE " + JSON.stringify(report))
	quit(0)


func _hill(x: float, z: float) -> float:
	_lock.lock()
	_threads[OS.get_thread_caller_id()] = true
	_lock.unlock()
	return 3.0 * sin(x * 0.15) * cos(z * 0.12)


## The rich graph of pcg_check.gd, its road now a Curve3D along the walk, not baked yet.
func _dressing() -> PcgGraph:
	var graph: PcgGraph = Check._rich_graph(7, Vector2.ZERO)
	var curve := Curve3D.new()
	for k in 9:
		curve.add_point(Vector3(40.0 * k - 20.0, 0.0, 6.0 * sin(k)), Vector3(-12, 0, 0), Vector3(12, 0, 0))
	for node in graph.nodes:
		if node is CurveSource:
			node.set(&"curve", curve)
	return graph


func _streamer(source: AaaWorldSource, focus: Node3D) -> AaaWorldStreamer:
	var streamer := AaaWorldStreamer.new()
	streamer.cell_size = CELL
	streamer.load_radius = 60.0
	streamer.unload_radius = 75.0
	streamer.unload_delay = 0.0
	streamer.source = source
	root.add_child(focus)
	streamer.add_focus(focus)
	root.add_child(streamer)
	return streamer


func _settle(streamer: AaaWorldStreamer) -> bool:
	var until := Time.get_ticks_msec() + 60000
	while not streamer.is_settled() and Time.get_ticks_msec() < until:
		await process_frame
	return streamer.is_settled()


static func _cell_rect(cell: Vector2i) -> Rect2:
	return Rect2(Vector2(cell) * CELL, Vector2(CELL, CELL))


## Of the loaded tiles: their combined hash, and that of the graph evaluated once over all of them on the main thread.
func _compare(streamer: AaaWorldStreamer, graph: PcgGraph, ground: PcgGround, edits: PcgEdits = null) -> Dictionary:
	var rects: Array[Rect2] = []
	var all := PcgGraph.Result.new()
	var worst_offset := 0.0
	var drawn := 0
	for cell in streamer.loaded_cells():
		rects.append(_cell_rect(cell))
		var tile := streamer.tile_at(cell) as Node3D
		if tile == null:
			continue
		var batch: Dictionary = (tile.get_meta(&"pcg_result") as PcgGraph.Result).outputs[&"main_out"]
		if all.outputs.is_empty():
			all.outputs[&"main_out"] = {
				"ids": PackedInt64Array(), "choices": PackedInt32Array(), "transforms": PackedFloat32Array(),
			}
		for key: String in ["ids", "choices", "transforms"]:
			all.outputs[&"main_out"][key].append_array(batch[key])
		# Where the instances really are, against the result's world transforms, mesh by mesh.
		var places: Array[PackedVector3Array] = [PackedVector3Array(), PackedVector3Array()]
		for i in (batch["ids"] as PackedInt64Array).size():
			places[batch["choices"][i]].append(PcgEdits.read_xform(batch["transforms"], i * 12).origin)
		for child: MultiMeshInstance3D in tile.get_children():
			var expected := places[int(str(child.name).get_slice("_", 2))]
			drawn += child.multimesh.instance_count
			for i in child.multimesh.instance_count:
				var at := child.global_transform * PcgEdits.read_xform(child.multimesh.buffer, i * 12).origin
				worst_offset = maxf(worst_offset, at.distance_to(expected[i]))
	var began := Time.get_ticks_usec()
	graph.evaluate_cells(rects, ground, edits)
	var here_ms := (Time.get_ticks_usec() - began) / 1000.0
	var around := rects[0]
	for rect in rects:
		around = around.merge(rect)
	var once: Dictionary = graph.evaluate(around, ground, edits).outputs[&"main_out"]
	var whole := PcgGraph.Result.new()
	var kept := {"ids": PackedInt64Array(), "choices": PackedInt32Array(), "transforms": PackedFloat32Array()}
	for i in (once["ids"] as PackedInt64Array).size():
		var at := PcgEdits.read_xform(once["transforms"], i * 12).origin
		if rects.any(func(rect: Rect2) -> bool: return rect.has_point(Vector2(at.x, at.z))):
			kept["ids"].append(once["ids"][i])
			kept["choices"].append(once["choices"][i])
			kept["transforms"].append_array((once["transforms"] as PackedFloat32Array).slice(i * 12, i * 12 + 12))
	whole.outputs[&"main_out"] = kept
	return {"cells": rects.size(), "count": all.point_count(), "drawn": drawn, "worst_offset": worst_offset,
		"same": all.sha256() == whole.sha256(), "whole_count": whole.point_count(),
		"main_thread_ms_a_cell": here_ms / maxi(rects.size(), 1)}


func _walk() -> Dictionary:
	var graph := _dressing()
	var source := AaaPcgSource.create(graph, CELL, PcgGround.from_callable(_hill))
	var focus := Node3D.new()
	var streamer := _streamer(source, focus)
	for step in 300:
		focus.position = Vector3(step, 0.0, 0.0)
		await process_frame
	var settled := await _settle(streamer)
	var on_main := _threads.has(OS.get_main_thread_id())
	var threads := _threads.size()
	var report := _compare(streamer, graph, PcgGround.from_callable(_hill))
	report.merge({
		"settled": settled, "on_main": on_main, "threads": threads, "focus": [focus.position.x, focus.position.z],
		"cell": CELL,
		"loaded": streamer.loaded_cells().map(func(c: Vector2i) -> Array: return [c.x, c.y]),
		"stats": streamer.stats(), "error": source.error,
	})
	# Leaving in the middle of a jump: jobs are still running.
	focus.position = Vector3(5000.0, 0.0, 0.0)
	await process_frame
	await process_frame
	report["jobs_when_freed"] = streamer.stats()["loading"]
	streamer.free()
	focus.free()
	return report


## An edit handed over with set_edits holds for tiles made later, and changing the original afterwards does nothing.
func _edits() -> Dictionary:
	var graph := _dressing()
	var ground := PcgGround.from_callable(_hill)
	var ids: PackedInt64Array = graph.evaluate(_cell_rect(Vector2i.ZERO), ground).outputs[&"main_out"]["ids"]
	var edits := PcgEdits.new()
	var source := AaaPcgSource.create(graph, CELL, ground)
	edits.remove_point(ids[0])
	source.set_edits(edits)
	var handed: PcgEdits = edits.duplicate(true)
	edits.remove_point(ids[1])
	var focus := Node3D.new()
	var streamer := _streamer(source, focus)
	var report := {"settled": await _settle(streamer)}
	report.merge(_compare(streamer, graph, ground, handed))
	var made := streamer.tile_at(Vector2i.ZERO).get_meta(&"pcg_result") as PcgGraph.Result
	var tile: PackedInt64Array = made.outputs[&"main_out"]["ids"]
	report.merge({"first_gone": not tile.has(ids[0]), "second_there": tile.has(ids[1])})

	# A point moved to the next cell, and all remade: once, in its new place, though the pool holds the old tiles.
	streamer.pool_size = 200
	focus.position.x = 400.0
	await process_frame
	await _settle(streamer)
	focus.position.x = 0.0
	await process_frame
	await _settle(streamer)
	edits.move_point(ids[2], Transform3D(Basis.IDENTITY, Vector3(CELL + 5.0, 0.0, 5.0)))
	source.set_edits(edits)
	streamer.remake([Vector2i(0, 0), Vector2i(1, 0)] as Array[Vector2i])
	report["moved_settled"] = await _settle(streamer)
	report["moved_same"] = _compare(streamer, graph, ground, edits)["same"]
	report["pooled"] = streamer.stats()["pooled"]
	# Another source: nothing of the first is left, in the tree or in the pool.
	var other := _dressing()
	other.graph_seed += 1
	streamer.source = AaaPcgSource.create(other, CELL, ground)
	report["swapped_settled"] = await _settle(streamer)
	report["swapped_same"] = _compare(streamer, other, ground)["same"]
	report["pooled_after"] = streamer.stats()["pooled"]
	streamer.free()
	focus.free()
	return report


func _errors() -> Dictionary:
	var broken: PcgGraph = Check._rich_graph(1, Vector2.ZERO)
	broken.nodes.remove_at(0)
	var source := AaaPcgSource.create(broken, CELL)
	var no_size := AaaPcgSource.create(_dressing(), 0.0)
	var physics := AaaPcgSource.create(_dressing(), CELL, PcgGround.from_physics(root.get_world_3d().direct_space_state))
	return {"physics": physics.error, "graph": source.error, "graph_has": source.has(Vector2i.ZERO), "size": no_size.error}
