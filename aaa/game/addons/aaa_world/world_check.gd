extends SceneTree
## Checks of aaa_world without files, run by aaa/tests/test_world_streaming.py:
##   godot --headless --path game --script res://addons/aaa_world/world_check.gd
## Prints one line: BUILD WORLDCHECK {...}.

const SCRIPTED := "extends Node3D\nvar seen := -1\nfunc _ready() -> void:\n\tseen = get_child_count()\n"


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_script = GDScript.new()
	_script.source_code = SCRIPTED
	_script.reload()
	var report := {
		"teleport": await _teleport(),
		"edge": await _edge(400.0, 0.2, 1.0),
		"edge_no_hysteresis": await _edge(300.0, 0.0, 0.0),
		"tile_parts": await _tile_parts(),
		"pool": await _pool(),
		"failure": await _failure(),
		"precision": [_precision(20000.0), _precision(40000.0)],
		"tile_place_error_mm": await _tile_place(),
		"wander_mm": _wander(),
		"physics": await _physics(),
		"late": await _late(2048.0, false),
		"late_mirror": await _late(2048.0, true),
		"late_short_shift": await _late(300.0, false),
	}
	await process_frame
	report["orphans"] = Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)
	print("BUILD WORLDCHECK %s" % JSON.stringify(report))
	quit(0)


func _streamer(size: float, near: float, far: float, make: Callable) -> AaaWorldStreamer:
	var streamer := AaaWorldStreamer.new()
	streamer.source = AaaWorldSource.new()
	streamer.source.procedural = make
	streamer.cell_size = size
	streamer.load_radius = near
	streamer.unload_radius = far
	streamer.unload_delay = 0.1
	return streamer


func _settle(streamer: AaaWorldStreamer) -> bool:
	for frame in 3000:
		await process_frame
		if streamer.is_settled():
			return true
	return false


static func _plain(_cell: Vector2i) -> Node:
	var node := Node3D.new()
	for index in 5:
		node.add_child(Node3D.new())
	return node


func _cells(streamer: AaaWorldStreamer) -> Array:
	return streamer.loaded_cells().map(func(cell: Vector2i) -> Array: return [cell.x, cell.y])


## The loaded set after jumping, with two foci, and with one of them gone.
func _teleport() -> Dictionary:
	var streamer := _streamer(100.0, 350.0, 450.0, _plain)
	streamer.source.procedural_has = func(cell: Vector2i) -> bool: return (cell.x + cell.y) % 7 != 0
	var first := Node3D.new()
	var second := Node3D.new()
	for node: Node3D in [first, second]:
		root.add_child(node)
		streamer.add_focus(node)
	second.position = Vector3(3000, 0, 40)
	root.add_child(streamer)
	var stages: Array[Dictionary] = []
	for at: Vector3 in [Vector3(12, 0, 34), Vector3(12345.6, 50, -6789.1), Vector3(12400, 0, -6700)]:
		first.position = at
		await process_frame
		var settled := await _settle(streamer)
		stages.append({"settled": settled, "foci": [[at.x, at.z], [3000, 40]], "cells": _cells(streamer)})
	second.free()
	await process_frame
	var alone := await _settle(streamer)
	stages.append({"settled": alone, "foci": [[12400, -6700]], "cells": _cells(streamer)})
	first.free()
	streamer.free()
	return {"cell": 100, "load_radius": 350, "unload_radius": 450, "stages": stages}


## A focus trembling by a metre either side of where a column of tiles comes into the load radius.
func _edge(far: float, delay: float, update: float) -> Dictionary:
	var streamer := _streamer(100.0, 300.0, far, _plain)
	streamer.unload_delay = delay
	streamer.update_distance = update
	var focus := Node3D.new()
	root.add_child(focus)
	streamer.add_focus(focus)
	focus.position = Vector3(100, 0, 50)  # cell (4, 0) is exactly 300 m off
	root.add_child(streamer)
	await _settle(streamer)
	var counts := [0, 0]
	streamer.tile_loaded.connect(func(_cell: Vector2i, _root: Node) -> void: counts[0] += 1)
	streamer.tile_unloaded.connect(func(_cell: Vector2i) -> void: counts[1] += 1)
	for frame in 240:
		focus.position.x = 100.0 + (1.0 if frame % 6 < 3 else -1.0)
		await process_frame
	var kept := streamer.tile_at(Vector2i(4, 0)) != null
	focus.free()
	streamer.free()
	return {"loads": counts[0], "unloads": counts[1], "edge_tile_loaded": kept}


static var _script: GDScript  # compiled once, on the main thread: on several workers at once Godot 4.7.2 can crash


static func _scripted(_cell: Vector2i) -> Node:
	var tile := Node3D.new()
	var folder := Node3D.new()
	folder.name = "Folder"
	tile.add_child(folder)
	folder.owner = tile
	var door := Node3D.new()
	door.name = "Door"
	door.set_script(_script)
	folder.add_child(door)
	door.owner = tile
	for part in ["Handle", "Hinge"]:
		var node := Node3D.new()
		node.name = part
		door.add_child(node)
		node.owner = tile
		node.unique_name_in_owner = true
	for index in 20:
		folder.add_child(MeshInstance3D.new())
	return tile


## What splitting must not break, and what the game may do to a tile.
func _tile_parts() -> Dictionary:
	var streamer := _streamer(100.0, 10.0, 60.0, _scripted)
	var focus := Node3D.new()
	focus.position = Vector3(50, 0, 50)
	root.add_child(focus)
	streamer.add_focus(focus)
	root.add_child(streamer)
	await _settle(streamer)
	var tile := streamer.tile_at(Vector2i.ZERO)
	var door := tile.get_node("Folder/Door")
	var report := {
		"seen_in_ready": door.get("seen"), "children": tile.get_node("Folder").get_child_count(),
		"first_child": String(tile.get_node("Folder").get_child(0).name), "unique": tile.get_node("%Handle") != null,
		"visible": (tile as Node3D).visible, "position": [(tile as Node3D).position.x, (tile as Node3D).position.z],
	}
	tile.get_node("Folder").get_child(3).free()  # destroyed
	door.reparent(root)  # carried off
	focus.position.x = 900
	await _settle(streamer)
	report["unloaded"] = streamer.tile_at(Vector2i.ZERO) == null and not is_instance_valid(tile)
	report["carried_off_survives"] = is_instance_valid(door)
	door.free()
	focus.free()
	streamer.free()
	return report


func _pool() -> Dictionary:
	var streamer := _streamer(100.0, 150.0, 200.0, _scripted)
	streamer.pool_size = 40
	var focus := Node3D.new()
	root.add_child(focus)
	streamer.add_focus(focus)
	root.add_child(streamer)
	await _settle(streamer)
	var before := streamer.tile_at(Vector2i.ZERO).get_instance_id()
	var count := streamer.loaded_cells().size()
	focus.position.x = 5000
	await process_frame
	await _settle(streamer)
	focus.position.x = 0
	await process_frame
	await _settle(streamer)
	var tile := streamer.tile_at(Vector2i.ZERO)
	var report := {
		"tiles": count, "same": tile.get_instance_id() == before, "hits": streamer.stats()["pool_hits"],
		"pooled": streamer.stats()["pooled"], "unique": tile.get_node_or_null("%Handle") != null,
		"children": tile.get_node("Folder").get_child_count(), "loaded": streamer.loaded_cells().size(),
	}
	focus.free()
	streamer.free()
	return report


## A missing file is reported once and the rest still loads.
func _failure() -> Dictionary:
	var streamer := _streamer(100.0, 150.0, 200.0, _plain)
	streamer.source.scenes[Vector2i(0, 0)] = "res://no/such/tile.tscn"
	var focus := Node3D.new()
	root.add_child(focus)
	streamer.add_focus(focus)
	Engine.print_error_messages = false
	root.add_child(streamer)
	var settled := await _settle(streamer)
	Engine.print_error_messages = true
	var report := {
		"settled": settled, "failed": streamer.stats()["failed"], "named": streamer.failures().has(Vector2i.ZERO),
		"loaded": streamer.loaded_cells().size(),
	}
	focus.free()
	streamer.free()
	return report


## 32-bit error at a world distance, with the origin moved there and without: where a box's corner lands in camera space
## (the way a vertex is drawn: model, then view), and how far 10 s of walking at 1.4 m/s, a step a tick, come out wrong.
func _precision(distance: float) -> Dictionary:
	var result := {"distance_m": distance}
	for shifted: bool in [false, true]:
		var world := Node3D.new()
		root.add_child(world)
		var camera := Node3D.new()
		var box := Node3D.new()
		world.add_child(camera)
		world.add_child(box)
		var origin := AaaFloatingOrigin.new()
		origin.set_physics_process(false)
		world.add_child(origin)
		camera.position = Vector3(distance, 0, distance * 0.6)
		if shifted:
			origin.shift_by(camera.position)
		var rng := RandomNumberGenerator.new()
		rng.seed = 6
		var worst := 0.0
		for sample in 2000:
			var eye: Array[float] = []
			var place: Array[float] = []
			for axis in 3:
				var centre: float = [distance, 0.0, distance * 0.6][axis]
				eye.append(centre + rng.randf_range(-100, 100))
				place.append(eye[axis] + rng.randf_range(-20, 20))
			camera.position = origin.to_scene(eye[0], eye[1], eye[2])
			box.position = origin.to_scene(place[0], place[1], place[2])
			camera.rotation = Vector3(rng.randf_range(-0.5, 0.5), rng.randf_range(-PI, PI), 0)
			var corner := Vector3(0.5, 0.5, 0.5)
			var drawn := camera.global_transform.affine_inverse() * (box.global_transform * corner)
			var basis := camera.global_basis
			var error := 0.0
			for axis in 3:
				var true_value := 0.0
				for k in 3:
					true_value += float(basis[axis][k]) * (place[k] + 0.5 - eye[k])
				error += (true_value - drawn[axis]) ** 2
			worst = maxf(worst, sqrt(error))
		camera.position = origin.to_scene(distance, 0.0, distance * 0.6)
		var from := origin.to_world(camera.position)
		for step in 600:
			camera.position += Vector3(1.4 / 60.0, 0, 0)
		var walked := origin.to_world(camera.position)[0] - from[0]
		var name := "shifted" if shifted else "unshifted"
		result[name] = {"vertex_mm": worst * 1000.0, "walk_mm": absf(walked - 14.0) * 1000.0}
		world.free()
	return result


## Tiles 40 km out with a cell size that 32 bits cannot hold: how far they lie from cell * size.
func _tile_place() -> float:
	var world := Node3D.new()
	root.add_child(world)
	var streamer := _streamer(100.1, 250.0, 300.0, _plain)
	var origin := AaaFloatingOrigin.new()
	var focus := Node3D.new()
	for node: Node in [focus, streamer, origin]:
		world.add_child(node)
	origin.focus = focus
	streamer.add_focus(focus)
	focus.position = Vector3(40000, 0, -40000)
	await physics_frame
	await physics_frame
	await _settle(streamer)
	var worst := 0.0 if origin.shift_count == 1 and streamer.loaded_cells().size() > 10 else INF
	for cell in streamer.loaded_cells():
		var at := origin.to_world((streamer.tile_at(cell) as Node3D).global_position)
		worst = maxf(worst, maxf(absf(at[0] - cell.x * 100.1), absf(at[2] - cell.y * 100.1)))
	world.free()
	return worst * 1000.0


## A node that stands still while the origin goes 40 km out and back 20 times.
func _wander() -> float:
	var world := Node3D.new()
	root.add_child(world)
	var origin := AaaFloatingOrigin.new()
	origin.set_physics_process(false)
	world.add_child(origin)
	var post := Node3D.new()
	world.add_child(post)
	post.position = Vector3(12.345678, 1.2345678, -7.6543217)
	var was := post.position
	for trip in 20:
		for hop in 40:
			origin.shift_by(Vector3(1000 if trip % 2 == 0 else -1000, 0, 7))
	origin.shift_by(-origin.to_scene(0, 0, 0) * -1.0)
	var error := (post.position - was).length() * 1000.0
	world.free()
	return error


## Bodies across a 1.5 km shift: one flying, a stack at rest, a box on a moving platform, a character touching a box, and a ray at the floor.
func _physics() -> Dictionary:
	var world := Node3D.new()
	root.add_child(world)
	var floor_body := StaticBody3D.new()
	world.add_child(floor_body)
	_shape(floor_body, Vector3(400, 1, 400))
	floor_body.position = Vector3(1500, -0.5, 0)
	var flying := _box(world, Vector3(1500, 20, 0))
	flying.gravity_scale = 0.0
	flying.linear_damp_mode = RigidBody3D.DAMP_MODE_REPLACE
	flying.linear_velocity = Vector3(3, 0, 0)
	var stack: Array[RigidBody3D] = []
	for level in 3:
		stack.append(_box(world, Vector3(1510, 0.5 + level, 0)))
	var pushed := _box(world, Vector3(1520, 0.5, 0))
	var character := CharacterBody3D.new()
	world.add_child(character)
	_shape(character, Vector3.ONE)
	character.position = Vector3(1518.99, 0.51, 0)  # against the box
	var platform := AnimatableBody3D.new()
	world.add_child(platform)
	_shape(platform, Vector3(4, 1, 4))
	platform.position = Vector3(1530, 5, 0)
	var carried := _box(world, Vector3(1530, 6, 0))
	var lift := Node3D.new()  # a platform that is moved by its parent, as in a tile
	world.add_child(lift)
	lift.position = Vector3(1540, 5, 0)
	var inner := AnimatableBody3D.new()
	lift.add_child(inner)
	_shape(inner, Vector3(4, 1, 4))
	var lifted := _box(world, Vector3(1540, 6, 0))
	var origin := AaaFloatingOrigin.new()
	origin.enabled = false
	origin.focus = character
	origin.threshold = 1000
	world.add_child(origin)
	for tick in 90:
		await physics_frame
	var before := origin.to_world(flying.position)[0]
	var stood: Array[PackedFloat64Array] = []
	var resting: Array[RigidBody3D] = [stack[0], stack[1], stack[2], pushed, carried, lifted]
	for body in resting:
		stood.append(origin.to_world(body.position))
		body.sleeping = false
	origin.enabled = true
	var moved := 0.0
	var fastest := 0.0
	for tick in 30:
		await physics_frame
		for index in resting.size():
			var now := origin.to_world(resting[index].position)
			moved = maxf(moved, Vector3(
				now[0] - stood[index][0], now[1] - stood[index][1], now[2] - stood[index][2]).length())
			fastest = maxf(fastest, resting[index].linear_velocity.length())
	var query := PhysicsRayQueryParameters3D.create(
		character.position + Vector3(5, 5, 5), character.position + Vector3(5, -5, 5))
	var hit := world.get_world_3d().direct_space_state.intersect_ray(query)
	var report := {
		"shifts": origin.shift_count, "scene_x": character.position.x,
		"flight_error_mm": absf(origin.to_world(flying.position)[0] - before - 3.0 * 30.0 / 60.0) * 1000.0,
		"flight_speed": flying.linear_velocity.x, "at_rest_moved_mm": moved * 1000.0,
		"at_rest_speed": fastest,
		"floor_hit": not hit.is_empty() and hit["collider"] == floor_body,
	}
	world.free()
	return report


static func _solid(cell: Vector2i) -> Node:
	var tile := Node3D.new()
	tile.name = "%d_%d" % [cell.x, cell.y]
	var ground := StaticBody3D.new()
	tile.add_child(ground)
	_shape(ground, Vector3(128, 1, 128))
	ground.position = Vector3(64, -0.5, 64)
	var box := RigidBody3D.new()
	box.name = "Box"
	tile.add_child(box)
	_shape(box, Vector3.ONE)
	box.position = Vector3(64, 0.5, 64)
	return tile


## Origin shifts with tiles left for later: whether any tile that is out of place, there or where it belongs, could be
## seen when it is drawn, or is near the camera, while that turns 25 degrees a frame. Looked for with points all over the tiles, not
## with the streamer's own planes. Then the same for a turn after `_process`, before and after the check at drawing.
func _late(shift: float, mirror: bool) -> Dictionary:
	root.size = Vector2i(1280, 720)
	var world := Node3D.new()
	root.add_child(world)
	var streamer := _streamer(128.0, 640.0, 768.0, _solid)
	var origin := AaaFloatingOrigin.new()
	origin.enabled = false
	var cameras: Array[Camera3D] = [Camera3D.new()]
	var focus := cameras[0]
	world.add_child(focus)
	if mirror:  # another viewport that shows the same world, from the same place, backwards
		var viewport := SubViewport.new()
		viewport.size = Vector2i(256, 256)
		world.add_child(viewport)
		cameras.append(Camera3D.new())
		viewport.add_child(cameras[1])
	for camera in cameras:
		camera.far = 512.0
		camera.position = Vector3(1000, 30, 20)
		camera.make_current()
	streamer.add_focus(focus)
	world.add_child(streamer)
	world.add_child(origin)
	await _settle(streamer)
	for tick in 60:
		await physics_frame
	var boxes := {}
	for cell in streamer.loaded_cells():
		boxes[cell] = origin.to_world(streamer.tile_at(cell).get_node("Box").global_position)
	var report := {
		"tiles": boxes.size(), "most_late": 0, "wrong": 0, "wrong_before_drawing": 0, "wrong_at_drawing": 0,
		"frames": 0, "moved_at_once": 0,
	}
	for trial in 12:
		await physics_frame
		if mirror:
			cameras[1].global_transform = focus.global_transform.rotated_local(Vector3.UP, PI)
		origin.shift_by(Vector3(shift, 0, 0).rotated(Vector3.UP, trial * 0.5) * (1.0 if trial % 2 == 0 else -1.0))
		report["moved_at_once"] = maxi(report["moved_at_once"], streamer.stats()["moved_at_once"])
		report["most_late"] = maxi(report["most_late"], streamer.stats()["late"])
		report["wrong"] += _out_of_place(streamer, cameras)
		if trial % 3 == 2:
			focus.rotate_y(PI)
			report["wrong_before_drawing"] += _out_of_place(streamer, cameras)
			RenderingServer.frame_pre_draw.emit()
			report["wrong_at_drawing"] += _out_of_place(streamer, cameras)
		var frames := 0
		while streamer.stats()["late"] > 0:
			await process_frame
			RenderingServer.frame_pre_draw.emit()  # as before every drawn frame; headless there are none
			report["wrong"] += _out_of_place(streamer, cameras)
			for camera in cameras:
				camera.rotate_y(deg_to_rad(25))
			frames += 1
		report["frames"] = maxi(report["frames"], frames)
		await _settle(streamer)
	for tick in 30:
		await physics_frame
	var moved := 0.0
	var error := 0.0
	for cell: Vector2i in boxes:
		var tile := streamer.tile_at(cell) as Node3D
		error = maxf(error, (tile.position - streamer.cell_position(cell)).length())
		var now := origin.to_world(tile.get_node("Box").global_position)
		var was: PackedFloat64Array = boxes[cell]
		moved = maxf(moved, Vector3(now[0] - was[0], now[1] - was[1], now[2] - was[2]).length())
	report["place_error_mm"] = error * 1000.0
	report["boxes_moved_mm"] = moved * 1000.0
	world.free()
	return report


## Tiles out of place that a camera could see, where they are or where they belong, or that lie within 192 m of it.
func _out_of_place(streamer: AaaWorldStreamer, cameras: Array[Camera3D]) -> int:
	var wrong := 0
	for tile: Node3D in streamer.get_children():
		var part := tile.name.split("_")
		var belongs := streamer.cell_position(Vector2i(part[0].to_int(), part[1].to_int()))
		if (tile.position - belongs).length() < 0.01:
			continue
		var seen := false
		for x in 9:
			for z in 9:
				for y: float in [0.0, 15.0, 30.0, 80.0]:
					var point := Vector3(x * 16.0, y, z * 16.0)
					for camera in cameras:
						seen = seen or camera.is_position_in_frustum(tile.position + point)
						seen = seen or camera.is_position_in_frustum(belongs + point)
						seen = seen or (belongs + point - camera.global_position).length() < 192.0
		wrong += int(seen)
	return wrong


func _box(world: Node3D, at: Vector3) -> RigidBody3D:
	var body := RigidBody3D.new()
	world.add_child(body)
	_shape(body, Vector3.ONE)
	body.position = at
	return body


static func _shape(body: Node3D, size: Vector3) -> void:
	var shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = size
	shape.shape = box
	body.add_child(shape)
