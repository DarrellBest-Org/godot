extends SceneTree
## Bakes a ground cover on a small room headless and prints where things landed as one JSON line, for tests:
##
##     godot --headless --path game --script res://addons/aaa_foliage/ground_cover_check.gd
##
## The room: a 4 x 4 m floor, a wall along -Z, a roof over its -X half, a glass pane over the +X half's -Z quarter,
## the sun from +X. One 0.8 m box of the floor is excluded.

const EXCLUDED := AABB(Vector3(0.6, -1.0, 0.6), Vector3(0.8, 2.0, 0.8))
const PLANT := "user://check_plant.tscn"


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var room := _room()
	root.add_child(room)
	var probe := AaaSurfaceProbe.from_scene(room)
	var stats := {
		"triangles": probe.triangle_count,
		"sun_open": probe.sun(Vector3(1.0, 0.0, 1.0), Vector3(0.8, 0.6, 0.0)),
		"sun_roofed": probe.sun(Vector3(-1.9, 0.0, 0.0), Vector3(0.0, 1.0, 0.0)),
		"rain_open": probe.rain(Vector3(1.0, 0.0, 1.0)),
		"rain_glass": probe.rain(Vector3(1.0, 0.0, -1.5)),
		"rain_roofed": probe.rain(Vector3(-1.0, 0.0, 0.0)),
		"wall_near": probe.wall(Vector3(0.0, 0.0, -1.8), 0.5)["distance"],
		"wall_far": probe.wall(Vector3(0.0, 0.0, 1.0), 0.5)["distance"] == INF,
	}
	_save_plant()
	for name: String in ["a", "b", "other", "wet"]:
		var cover := AaaGroundCover.new()
		cover.position = Vector3(0.0, 0.5, 0.0)
		cover.region = Vector3(3.9, 1.2, 3.9)
		cover.cover_seed = 4 if name == "other" else 3
		cover.to_sun = Vector3(0.8, 0.6, 0.0)
		cover.exclude = [EXCLUDED]
		cover.leaves = 400
		cover.weed_clumps = 24
		cover.weed_sets = [AaaGroundCover.weed_set(PLANT, "*", Vector2i(3, 6), 0.1, Vector2.ONE, "", "", "")]
		cover.sprig_set = AaaGroundCover.weed_set(PLANT, "*", Vector2i.ONE, 0.0, Vector2.ONE, "", "", "")
		cover.moss = 1.4
		cover.sprigs = 200
		cover.joint_spacing = 0.2
		if name == "wet":
			cover.wet_points = [Vector4(-1.2, 0.0, -1.6, 0.8)]
		room.add_child(cover)
		cover.bake(room, probe)
		stats[name] = _measure(cover)
	print("BUILD COVER " + JSON.stringify(stats))
	quit(0)


func _room() -> Node3D:
	var room := Node3D.new()
	var glass := StandardMaterial3D.new()
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	for part: Array in [
		[Vector3(4.0, 0.2, 4.0), Vector3(0.0, -0.1, 0.0), null], [Vector3(4.0, 2.0, 0.2), Vector3(0.0, 1.0, -2.1), null],
		[Vector3(2.0, 0.1, 4.0), Vector3(-1.0, 2.0, 0.0), null], [Vector3(2.0, 0.02, 1.0), Vector3(1.0, 2.0, -1.5), glass],
	]:
		var node := MeshInstance3D.new()
		var box := BoxMesh.new()
		box.size = part[0]
		node.mesh = box
		node.position = part[1]
		node.material_override = part[2]
		room.add_child(node)
	return room


func _save_plant() -> void:
	var plant := Node3D.new()
	var blade := MeshInstance3D.new()
	blade.name = "blade"
	blade.mesh = QuadMesh.new()
	plant.add_child(blade)
	blade.owner = plant
	var packed := PackedScene.new()
	packed.pack(plant)
	ResourceSaver.save(packed, PLANT)
	plant.free()


func _measure(cover: AaaGroundCover) -> Dictionary:
	var out: Dictionary = cover.counts()
	var digest := HashingContext.new()
	digest.start(HashingContext.HASH_MD5)
	var at_wall := 0
	var excluded := 0
	var lowest := INF
	var highest := -INF
	var weeds_lit := 0
	for i in cover.cover.keys.size():
		var buffer := cover.cover.buffers[i]
		digest.update(buffer.to_byte_array())
		for k in range(0, buffer.size(), AaaGroundCover.STRIDE):
			var at := cover.position + Vector3(buffer[k + 3], buffer[k + 7], buffer[k + 11])
			excluded += int(AABB(EXCLUDED.position + cover.position, EXCLUDED.size).grow(-0.02).has_point(at))
			if cover.cover.keys[i].begins_with("leaf"):
				at_wall += int(at.z < -1.8)
				lowest = minf(lowest, at.y)
				highest = maxf(highest, at.y)
			elif cover.cover.keys[i].begins_with("weed"):
				weeds_lit += int(at.x > -1.0)
	out.merge({"digest": digest.finish().hex_encode(), "leaves_at_wall": at_wall, "in_excluded": excluded,
			"lowest_leaf": lowest, "highest_leaf": highest, "weeds_lit": weeds_lit, "nodes": cover.get_child_count(true),
			"chunks": cover.cover.film.size()})
	return out
