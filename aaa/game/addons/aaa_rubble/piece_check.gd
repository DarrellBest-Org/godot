extends SceneTree
## Checks heaps made of the scanned pieces headless and prints the result as one line, for the tests:
##
##     godot --headless --path game --script res://addons/aaa_rubble/piece_check.gd

const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")
const SETS: Array[String] = ["brick", "stucco", "concrete", "timber", "rooftile"]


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


## Every piece: the triangles of its three versions, how far the middle of its box in the shapes' texture is from the
## origin, and its length. Every set: how many levels of detail a batch of all its shapes has, by the finest version.
func _check_shapes(report: Dictionary, sets: Array[Resource]) -> void:
	var triangles := {}
	var levels := []
	var off_middle := 0.0
	var sizes := {}
	for pieces in sets:
		for piece: Dictionary in pieces.pieces():
			off_middle = maxf(off_middle, _box_in_texture(pieces, piece["shape"]).get_center().length())
			triangles[piece["name"]] = piece["triangles"]
			sizes[piece["name"]] = piece["length"]
		var all := PackedInt32Array(range(pieces.pieces().size()))
		var own := []
		for finest in 3:
			var mesh: ArrayMesh = pieces.batch_mesh(all, finest)
			own.append(1 + (RenderingServer.mesh_get_surface(mesh.get_rid(), 0).get("lods", []) as Array).size())
		levels.append(own)
	report["levels"] = levels
	report["triangles"] = triangles
	report["off_middle"] = off_middle
	report["lengths"] = sizes


## The box of a shape's three versions as the shader finds them in the texture.
static func _box_in_texture(pieces: Resource, shape: int) -> AABB:
	var image: Image = (pieces.fill().get_shader_parameter(&"piece_shapes") as Texture2D).get_image()
	var width := image.get_width()
	var table: int = pieces.fill().get_shader_parameter(&"piece_table_size")
	var points: Array[Vector3] = []
	for version in 3:
		var entry := image.get_pixel(shape * 3 + version, 0)
		for corner in int(entry.g):
			var at := ceili(float(table) / width) * width + (int(entry.r) + corner) * 3
			@warning_ignore("integer_division")
			var place := image.get_pixel(at % width, at / width)
			points.append(Vector3(place.r, place.g, place.b))
	var box := AABB(points[0], Vector3.ZERO)
	for point in points:
		box = box.expand(point)
	return box


static func _heap(sets: Array[Resource]) -> Node3D:
	var heap := RubbleField.new()
	heap.piece_sets = sets
	heap.fragment_count = 4000
	heap.footprint = Vector2(4.0, 3.0)
	heap.peak_height = 0.6
	heap.size_min = 0.02
	heap.size_max = 1.5
	heap.size_exponent = 1.4
	heap.kind_shares = PackedFloat32Array([0.1, 0.4, 0.1, 0.4, 0.3, 0.3])
	heap.far_range = 0.0  # the threaded path has no distant version
	return heap


## A mixed heap: the smallest and largest scale each piece was given, and whether a second run and the threaded path give
## the same heap.
func _check_heap(report: Dictionary, sets: Array[Resource]) -> void:
	var heap := _heap(sets)
	report["heap"] = heap.generate()
	var scales := {}
	for child in heap.get_children():
		var cell := child as MultiMeshInstance3D
		if cell == null or cell.name == &"Contacts":
			continue
		var pieces := _set_of(cell, sets)
		if pieces == null:
			continue
		var buffer := cell.multimesh.buffer
		for i in range(0, buffer.size(), 20):
			var label: String = pieces.pieces()[int(buffer[i + 16])]["name"]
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


## The set a cell draws the shapes of, or null for one of the kit's.
static func _set_of(cell: MultiMeshInstance3D, sets: Array[Resource]) -> Resource:
	for pieces in sets:
		if cell.material_override == pieces.fill():
			return pieces
	return null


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
			var pieces := _set_of(cell, sets)
			var box: Vector3 = Vector3.ONE if pieces == null else pieces.pieces()[int(buffer[i + 16])]["box"]
			var reach := RubbleField._reach(buffer, i, box)
			into_wall = maxf(into_wall, -0.7 - (buffer[i + 11] - reach.z))
	report["bank_into_wall"] = into_wall
	bank.free()
