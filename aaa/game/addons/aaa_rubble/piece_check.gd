extends SceneTree
## Checks heaps made of the scanned pieces headless and prints the result as one line, for the tests:
##
##     godot --headless --path game --script res://addons/aaa_rubble/piece_check.gd

const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")
const SETS: Array[String] = ["brick", "stucco"]


func _initialize() -> void:
	var sets: Array[Resource] = []
	for label in SETS:
		sets.append(load("res://addons/aaa_rubble/pieces/%s.tres" % label))
	var report := {}
	_check_shapes(report, sets)
	_check_heap(report, sets)
	_check_bank(report, sets)
	print("BUILD PIECES %s" % JSON.stringify(report))
	quit(0)


## Every piece: how many levels of detail its mesh has, how far the middle of its box is from the origin,
## and its length.
func _check_shapes(report: Dictionary, sets: Array[Resource]) -> void:
	var levels := {}
	var off_middle := 0.0
	var sizes := {}
	for pieces in sets:
		for piece: Dictionary in pieces.pieces():
			var counts := []
			off_middle = maxf(off_middle, (piece["meshes"][0] as ArrayMesh).get_aabb().get_center().length())
			for mesh: ArrayMesh in piece["meshes"]:
				counts.append(1 + (RenderingServer.mesh_get_surface(mesh.get_rid(), 0).get("lods", []) as Array).size())
			levels[piece["name"]] = counts
			sizes[piece["name"]] = piece["length"]
	report["levels"] = levels
	report["off_middle"] = off_middle
	report["lengths"] = sizes


static func _heap(sets: Array[Resource]) -> Node3D:
	var heap := RubbleField.new()
	heap.piece_sets = sets
	heap.fragment_count = 4000
	heap.footprint = Vector2(4.0, 3.0)
	heap.peak_height = 0.6
	heap.size_min = 0.02
	heap.size_max = 1.5
	heap.size_exponent = 1.4
	heap.kind_shares = PackedFloat32Array([0.1, 0.4, 0.1, 0.4])
	heap.far_range = 0.0  # the threaded path has no distant version
	return heap


## A mixed heap: the smallest and largest scale each piece was given, and whether a second run and the threaded path give
## the same heap.
func _check_heap(report: Dictionary, sets: Array[Resource]) -> void:
	var heap := _heap(sets)
	report["heap"] = heap.generate()
	var names: Array[String] = []
	for pieces in sets:
		for piece: Dictionary in pieces.pieces():
			names.append(piece["name"])
	var scales := {}
	for child in heap.get_children():
		var cell := child as MultiMeshInstance3D
		if cell == null or cell.name == &"Contacts":
			continue
		var shape := int(String(cell.name).get_slice("_", 4))
		if shape < RubbleField.KINDS * RubbleField.VARIANTS:
			continue
		var label := names[shape - RubbleField.KINDS * RubbleField.VARIANTS]
		var buffer := cell.multimesh.buffer
		for i in range(0, buffer.size(), 20):
			var scale := Vector3(buffer[i], buffer[i + 4], buffer[i + 8]).length()
			var known: Array = scales.get(label, [INF, 0.0])
			scales[label] = [minf(known[0], scale), maxf(known[1], scale)]
	report["scales"] = scales
	var first: String = heap.stats["fingerprint"]
	report["repeats"] = heap.generate()["fingerprint"] == first
	var threaded := _heap(sets)
	var data: Dictionary = threaded.prepare_offline_data()
	var state := {}
	while not threaded.apply_prepared_step(data, state):
		pass
	report["threaded_matches"] = threaded.stats["fingerprint"] == first \
			and threaded.stats["collision_hulls"] == heap.stats["collision_hulls"] \
			and threaded.stats["triangles"] == heap.stats["triangles"]
	threaded.free()
	heap.free()


## A bank against a wall along -Z: how far any piece reaches into the wall.
func _check_bank(report: Dictionary, sets: Array[Resource]) -> void:
	var bank := _heap(sets)
	bank.banked = true
	bank.footprint = Vector2(4.0, 1.4)
	bank.generate()
	var into_wall := 0.0
	for child in bank.get_children():
		var cell := child as MultiMeshInstance3D
		if cell == null or cell.name == &"Contacts":
			continue
		var buffer := cell.multimesh.buffer
		for i in range(0, buffer.size(), 20):
			var reach := RubbleField._reach(buffer, i, cell.multimesh.mesh.get_aabb().size)
			into_wall = maxf(into_wall, -0.7 - (buffer[i + 11] - reach.z))
	report["bank_into_wall"] = into_wall
	bank.free()
