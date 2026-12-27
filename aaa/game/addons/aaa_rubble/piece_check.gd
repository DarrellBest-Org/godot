extends SceneTree
## Checks heaps made of the scanned pieces headless and prints the result as one line, for the tests:
##
##     godot --headless --path game --script res://addons/aaa_rubble/piece_check.gd

const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")
const HeapFill := preload("res://addons/aaa_rubble/heap_fill.gd")
const SETS: Array[String] = ["brick", "stucco", "concrete", "timber", "rooftile", "shingle", "litter"]


func _initialize() -> void:
	var sets: Array[Resource] = []
	for label in SETS:
		sets.append(load("res://addons/aaa_rubble/pieces/%s.tres" % label))
	var report := {}
	_check_shapes(report, sets)
	_check_heap(report, sets)
	_check_bank(report, sets)
	_check_fill(report, sets)
	_check_litter(report, sets)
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
	heap.kind_shares = PackedFloat32Array([0.1, 0.4, 0.1, 0.4, 0.3, 0.3, 0.0, 0.3])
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


## A heap with its litter and without: whether the rest of it is the same, how many handfuls and draws the litter takes, how
## many of those cast a shadow, and how far the highest handful is over the highest piece.
func _check_litter(report: Dictionary, sets: Array[Resource]) -> void:
	var heap := _heap(sets)
	heap.far_range = 30.0
	var strewn: Dictionary = heap.generate()
	var litter := {"handfuls": 0, "draws": 0, "draws_with_shadow": 0, "large": 0, "over": 0.0, "steepest": 0.0}
	var top := 0.0
	var litter_top := 0.0
	for child in heap.get_children():
		var cell := child as MultiMeshInstance3D
		if cell == null or cell.name == &"Contacts" or cell.visibility_range_begin > 0.0:
			continue
		var ours: bool = cell.material_override == sets[-1].fill()
		if ours:
			litter["draws"] += 1
			litter["draws_with_shadow"] += int(cell.cast_shadow != GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
		if cell.cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY:
			continue  # the same pieces again
		var buffer := cell.multimesh.buffer
		for i in range(0, buffer.size(), 20):
			if not ours:
				top = maxf(top, buffer[i + 7])
				continue
			litter_top = maxf(litter_top, buffer[i + 7])
			litter["handfuls"] += 1
			litter["large"] += int(sets[-1].pieces()[int(buffer[i + 16])]["clump"])
			litter["steepest"] = maxf(litter["steepest"], rad_to_deg(acos(clampf(
					Vector3(buffer[i + 1], buffer[i + 5], buffer[i + 9]).normalized().y, -1.0, 1.0))))
	litter["over"] = litter_top - top
	litter["counted"] = strewn["litter"]
	heap.litter_density = 0.0
	var bare: Dictionary = heap.generate()
	litter["rest_unchanged"] = bare["litter"] == 0 and bare["drawn"] == strewn["drawn"] and bare["kinds"] == strewn["kinds"] \
			and bare["contacts"] == strewn["contacts"]
	report["litter"] = litter
	heap.free()


## Pieces come down until they lie on something: three slabs of 0.4 x 0.1 x 0.4 m, one on the floor, one a meter over it and
## one a meter over bare floor. And a heap's fines: the steepest slope between two points of its body, which stood up in
## cones round every piece while each point took the height of one.
func _check_fill(report: Dictionary, sets: Array[Resource]) -> void:
	var slabs := PackedFloat32Array()
	for at: Vector3 in [Vector3(-1, 0.05, 0), Vector3(-1, 1.05, 0), Vector3(1, 1.05, 0)]:
		slabs.append_array([0.4, 0, 0, at.x, 0, 0.1, 0, at.y, 0, 0, 0.4, at.z, 1, 1, 1, 1, 0, 0, 0, at.y])
	var buffers: Dictionary[Vector3i, PackedFloat32Array] = {Vector3i.ZERO: slabs}
	HeapFill.new(Vector2(4.0, 3.0), func(_x: float, _z: float) -> float: return 0.0).settle(buffers, func(_key: Vector3i) -> Vector3: return Vector3.ONE)
	report["slabs"] = [buffers[Vector3i.ZERO][7], buffers[Vector3i.ZERO][27], buffers[Vector3i.ZERO][47]]

	var heap := _heap(sets)
	heap.far_range = 30.0
	heap.generate()
	var body := (heap.get_node("Body") as MeshInstance3D).mesh.surface_get_arrays(0)
	var points: PackedVector3Array = body[Mesh.ARRAY_VERTEX]
	var steepest := 0.0
	for i in points.size() - 1:
		var step := points[i + 1] - points[i]
		if i % 3 < 2 and Vector2(step.x, step.z).length() > 0.01:
			steepest = maxf(steepest, absf(step.y) / Vector2(step.x, step.z).length())
	report["fines_slope"] = steepest
	heap.free()
