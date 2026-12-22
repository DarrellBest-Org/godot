extends SceneTree
## Generates a rubble field headless and prints its stats as one line, for tests and quick measurements:
##
##     godot --headless --path game --script res://addons/aaa_rubble/rubble_check.gd -- 1000000 7
##
## Arguments: fragment count (default 100000), seed (default 1).

const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")


func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	var field := RubbleField.new()
	field.fragment_count = int(args[0]) if args.size() > 0 else 100000
	field.seed = int(args[1]) if args.size() > 1 else 1
	field.footprint = Vector2(12.0, 8.0)
	field.peak_height = 2.5
	var stats := field.generate()  # not in the tree, so _ready does not generate it a second time
	var casters := 0
	var non_large_casters := 0
	var unbounded_small := 0
	for child in field.get_children():
		var cell := child as MultiMeshInstance3D
		if cell == null:  # the collision body
			continue
		var large := String(cell.name).begins_with("large")
		if cell.cast_shadow != GeometryInstance3D.SHADOW_CASTING_SETTING_OFF:
			casters += 1
			non_large_casters += 0 if large else 1
		if not large and cell.visibility_range_end <= 0.0:
			unbounded_small += 1
	stats["shadow_casting_cells"] = casters
	stats["non_large_shadow_casting_cells"] = non_large_casters
	stats["unbounded_small_cells"] = unbounded_small
	var body := field.get_node_or_null(^"Collision") as StaticBody3D
	stats["collision_shapes"] = body.get_child_count() if body != null else 0
	# Smallest triangle area of the pile's surface and how many triangles face down: a zero-area fan left a hole.
	var smallest := INF
	var facing_down := 0
	if body != null:
		var faces := ((body.get_node(^"Surface") as CollisionShape3D).shape as ConcavePolygonShape3D).get_faces()
		for i in range(0, faces.size(), 3):
			var area := (faces[i + 1] - faces[i]).cross(faces[i + 2] - faces[i]).length() * 0.5
			smallest = minf(smallest, area)
			facing_down += 1 if Plane(faces[i], faces[i + 1], faces[i + 2]).normal.y < 0.0 else 0
	stats["collision_smallest_triangle"] = smallest if body != null else 0.0
	stats["collision_facing_down"] = facing_down
	_check_meshes(stats)
	print("BUILD RUBBLE %s" % JSON.stringify(stats))
	field.free()
	quit(0)


## The fragment kit's shapes: every mesh closed (its outward face areas cancel), every one broken somewhere, and
## no flat piece (plaster, tile) a needle: its narrowest width across the face against its widest.
func _check_meshes(stats: Dictionary) -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = 1
	var meshes := RubbleField._fragment_meshes(rng)
	var worst_closure := 0.0
	var unbroken := 0
	var flat_aspect := INF
	for index in meshes.size():
		var arrays := meshes[index].surface_get_arrays(0)
		var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var uvs: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV]
		var sum := Vector3.ZERO
		var area := 0.0
		var broken := false
		for i in range(0, points.size(), 3):
			var cross := (points[i + 2] - points[i]).cross(points[i + 1] - points[i])
			sum += cross
			area += cross.length()
			broken = broken or uvs[i].x == RubbleField.BROKEN
		worst_closure = maxf(worst_closure, sum.length() / maxf(area, 1e-9))
		unbroken += 0 if broken else 1
		var stock := index / RubbleField.VARIANTS
		if stock == RubbleField.Kind.PLASTER or stock == RubbleField.Kind.TILE:
			var narrow := INF
			var wide := 0.0
			for step in 36:
				var axis := Vector3(cos(PI * step / 36.0), 0.0, sin(PI * step / 36.0))
				var low := INF
				var high := -INF
				for p in points:
					low = minf(low, p.dot(axis))
					high = maxf(high, p.dot(axis))
				narrow = minf(narrow, high - low)
				wide = maxf(wide, high - low)
			flat_aspect = minf(flat_aspect, narrow / wide)
	stats["kit_meshes"] = meshes.size()
	stats["kit_worst_closure"] = worst_closure
	stats["kit_unbroken"] = unbroken
	stats["kit_flat_min_aspect"] = flat_aspect
