extends SceneTree
## Generates a rubble field headless and prints its stats as one line, for tests and quick measurements:
##
##     godot --headless --path game --script res://addons/aaa_rubble/rubble_check.gd -- 1000000 7
##
## Arguments: fragment count (default 100000), seed (default 1).

const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")
const MetalDebris := preload("res://addons/aaa_rubble/metal_debris.gd")
const LargeDebris := preload("res://addons/aaa_rubble/large_debris.gd")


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
		if cell == null or String(cell.name).begins_with("Far"):  # collision, body, distant pieces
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
	# The same pile with the covered pieces left in: its sizes follow the power law, and culling only removes.
	field.fragment_count = mini(field.fragment_count, 100000)
	field.skip_covered = false
	var whole := field.generate()
	field.skip_covered = true
	stats["whole_sizes"] = [whole["small"], whole["medium"], whole["large"]]
	stats["covered_share"] = 1.0 - float(field.generate()["drawn"]) / maxf(1.0, whole["drawn"])
	_check_cells(stats, field)
	_check_meshes(stats)
	_check_litter(stats)
	_check_large_debris(stats)
	_check_metal(stats)
	_check_bank(stats)
	print("BUILD RUBBLE %s" % JSON.stringify(stats))
	field.free()
	quit(0)


## How the pieces are shared out over multimeshes must not move any of them: the pile in cells it sized itself (as
## `field` was just generated) against the same pile in cells of 4 m, then a thin scatter wider than any cell.
func _check_cells(stats: Dictionary, field: Node3D) -> void:
	stats["placement"] = _placement(field)
	stats["cells"] = [field.stats["multimeshes"]]
	field.cell_size = 4.0
	stats["cells"].append(field.generate()["multimeshes"])
	stats["placement_in_4_m_cells"] = _placement(field)
	field.cell_size = 0.0
	var scatter := RubbleField.new()
	scatter.rectangular = true
	scatter.footprint = Vector2(24.0, 10.0)
	scatter.peak_height = 0.01
	scatter.size_min = 0.02
	scatter.size_max = 0.2
	scatter.fragment_count = 1700
	scatter.dust_bed = false
	stats["scatter_multimeshes"] = scatter.generate()["multimeshes"]
	scatter.free()


## Every piece and the collision, whatever cells the pieces are in: a count, a hash of all their data that no order
## changes, the sums of their places, and a hash of the collision shapes.
func _placement(field: Node3D) -> Dictionary:
	var out := {"pieces": 0, "sum": [0.0, 0.0, 0.0]}
	var mixed := 0
	for child in field.get_children():
		var cell := child as MultiMeshInstance3D
		if cell == null or cell.name == &"Contacts" or String(cell.name).begins_with("Far"):
			continue
		var buffer := cell.multimesh.buffer
		for i in range(0, buffer.size(), 20):
			out["pieces"] += 1
			mixed += hash(buffer.slice(i, i + 20))
			for axis in 3:
				out["sum"][axis] += buffer[i + 3 + 4 * axis]
	var solid := 0
	for shape: CollisionShape3D in field.get_node(^"Collision").get_children():
		var points: PackedVector3Array = (shape.shape as ConcavePolygonShape3D).get_faces() \
				if shape.shape is ConcavePolygonShape3D else (shape.shape as ConvexPolygonShape3D).points
		solid = hash([solid, points])
	out["hash"] = str(mixed)
	out["collision"] = str(solid)
	return out


## How far apart the boxes round a near mesh and its distant version are, at most (meters).
static func _box_gap(near: Node, far: Node) -> float:
	var a := (near as MeshInstance3D).mesh.get_aabb()
	var b := (far as MeshInstance3D).mesh.get_aabb()
	var low := (a.position - b.position).abs()
	var high := (a.end - b.end).abs()
	return maxf(low[low.max_axis_index()], high[high.max_axis_index()])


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


## A floor whose near half (z < 0) is covered with 5 cm of soil, standing in for addons/aaa_drift.
class HalfBank extends Node3D:
	func cover_at(_x: float, z: float) -> float:
		return 1.0 if z < 0.0 else -1.0

	func height_at(_x: float, z: float) -> float:
		return 0.05 if z < 0.0 else 0.0


## Thin litter with a soil bank: where its pieces lie, and whether any flake (plaster, tile) is a peg, nearly as
## thick as it is wide.
func _check_litter(stats: Dictionary) -> void:
	var floor_node := Node3D.new()
	var bank := HalfBank.new()
	bank.name = "Bank"
	floor_node.add_child(bank)
	var litter := RubbleField.new()
	floor_node.add_child(litter)
	litter.soil = ^"../Bank"
	litter.rectangular = true
	litter.footprint = Vector2(8.0, 4.0)
	litter.peak_height = 0.01
	litter.size_min = 0.01
	litter.size_max = 0.2
	litter.fragment_count = 8000
	var made := litter.generate()
	var on_soil := 0
	var lowest_on_soil := INF
	var corner := 0
	var pegs := 0
	for child in litter.get_children():
		var cell := child as MultiMeshInstance3D
		if cell == null or cell.name == &"Contacts":
			continue
		var buffer := cell.multimesh.buffer
		for i in range(0, buffer.size(), 20):
			var x := buffer[i + 3]
			var z := buffer[i + 11]
			if z < 0.0:
				on_soil += 1
				lowest_on_soil = minf(lowest_on_soil, buffer[i + 7])
			corner += 1 if absf(x) > 3.6 and absf(z) > 1.6 else 0
			var width := Vector3(buffer[i], buffer[i + 4], buffer[i + 8]).length()
			var thick := Vector3(buffer[i + 1], buffer[i + 5], buffer[i + 9]).length()
			var flake := roundi(buffer[i + 16]) in [RubbleField.Kind.PLASTER, RubbleField.Kind.TILE]
			pegs += 1 if flake and thick > width * 0.6 else 0
	stats["litter_drawn"] = made["drawn"]
	stats["litter_on_soil"] = on_soil
	stats["litter_lowest_on_soil"] = lowest_on_soil
	stats["litter_in_corners"] = corner
	stats["litter_pegs"] = pegs
	stats["litter_contacts"] = made["contacts"]
	floor_node.free()


## A wet bank against a wall along -Z: how far its pieces reach into the wall, its height at the wall's foot and at its
## front, its collision surface, and the wetness of its materials next to that of the material they were made from.
func _check_bank(stats: Dictionary) -> void:
	var shared := RubbleField._kit_material() as ShaderMaterial
	var bank := RubbleField.new()
	bank.banked = true
	bank.wetness = 0.8
	bank.material = shared
	bank.fragment_count = 5000
	bank.footprint = Vector2(4.0, 1.2)
	bank.peak_height = 0.4
	bank.size_max = 0.2
	bank.generate()
	var into_wall := 0.0
	var driest := INF
	for child in bank.get_children():
		var cell := child as MultiMeshInstance3D
		if cell == null or cell.name == &"Contacts":
			continue
		var buffer := cell.multimesh.buffer
		for i in range(0, buffer.size(), 20):
			into_wall = maxf(into_wall, -0.6 - (buffer[i + 11] - RubbleField._reach(buffer, i).z))
		driest = minf(driest, (cell.material_override as ShaderMaterial).get_shader_parameter(&"wetness"))
	var faces := ((bank.get_node(^"Collision/Surface") as CollisionShape3D).shape as ConcavePolygonShape3D).get_faces()
	var facing_down := 0
	var behind := 0.0
	for i in range(0, faces.size(), 3):
		facing_down += 1 if Plane(faces[i], faces[i + 1], faces[i + 2]).normal.y < 0.0 else 0
		behind = maxf(behind, -0.6 - faces[i].z)
	stats["bank_into_wall"] = into_wall
	stats["bank_heights"] = [bank.surface_at(0.0, -0.6), bank.surface_at(0.0, 0.6)]
	stats["bank_collision_facing_down"] = facing_down
	stats["bank_collision_behind"] = behind
	stats["bank_wetness"] = driest
	stats["bank_shared_material_wetness"] = shared.get_shader_parameter(&"wetness")
	bank.free()


## Timbers and slabs on a heap: counts, whether every timber face looks outwards (the mesh encloses a positive volume and
## its normals match its winding), how deep the boxes reach into the heap and how far they stray out of `bounds`.
func _check_large_debris(stats: Dictionary) -> void:
	var floor_node := Node3D.new()
	var pile := RubbleField.new()
	pile.name = "Heap"
	pile.fragment_count = 100
	pile.footprint = Vector2(4.0, 2.4)
	pile.peak_height = 0.6
	floor_node.add_child(pile)
	pile.generate()
	var wreck := LargeDebris.new()
	floor_node.add_child(wreck)
	wreck.heap = ^"../Heap"
	wreck.bounds = Rect2(-3.0, -1.2, 6.0, 2.4)
	wreck.timber_count = 12
	wreck.slab_count = 8
	wreck.solid = true
	var made := wreck.generate()
	var arrays := (wreck.get_node(^"Timbers") as MeshInstance3D).mesh.surface_get_arrays(0)
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
	var volume := 0.0
	var flipped := 0
	for i in range(0, points.size(), 3):
		var outward := (points[i + 2] - points[i]).cross(points[i + 1] - points[i])
		volume += points[i].dot(outward) / 6.0
		flipped += 1 if outward.length() > 1e-9 and outward.dot(normals[i]) < 0.0 else 0
	var deepest := 0.0
	var outside := 0.0
	for shape: CollisionShape3D in wreck.get_node(^"Collision").get_children():
		var half := (shape.shape as BoxShape3D).size * 0.5
		for i in 17:
			for side: float in [-1.0, 0.0, 1.0]:
				var p := shape.transform * Vector3((i / 8.0 - 1.0) * half.x, -half.y, side * half.z)
				deepest = maxf(deepest, pile.surface_at(p.x, p.z) - p.y)
				outside = maxf(outside, maxf(absf(p.x) - 3.0, absf(p.z) - 1.2))
	stats["wreck_triangles"] = [made["triangles"], made["far_triangles"]]
	stats["wreck_far_gap"] = _box_gap(wreck.get_node(^"Timbers"), wreck.get_node(^"FarTimbers"))
	stats["wreck_timbers"] = made["timbers"]
	stats["wreck_slabs"] = made["slabs"]
	stats["wreck_shapes"] = made["shapes"]
	stats["wreck_timber_volume"] = volume
	stats["wreck_flipped_faces"] = flipped
	stats["wreck_deepest"] = deepest
	stats["wreck_outside"] = outside
	floor_node.free()


## Steel on a heap and on a bare floor: counts, faces looking outwards (bars and sections alone, which are closed), how far
## it strays out of `bounds`, whether anything hangs in the air, and that a seed repeats it.
func _check_metal(stats: Dictionary) -> void:
	var floor_node := Node3D.new()
	var pile := RubbleField.new()
	pile.name = "Heap"
	pile.fragment_count = 100
	pile.footprint = Vector2(4.0, 2.4)
	pile.peak_height = 0.6
	floor_node.add_child(pile)
	pile.generate()
	var steel := MetalDebris.new()
	floor_node.add_child(steel)
	steel.heap = ^"../Heap"
	steel.bounds = Rect2(-2.5, -1.2, 5.0, 2.4)
	steel.sheet_count = 0
	stats["metal_closed"] = steel.generate()
	var closed := _steel_faces(steel)
	stats["metal_volume"] = closed["volume"]
	stats["metal_flipped_faces"] = closed["flipped"]
	steel.sheet_count = 3
	stats["metal"] = steel.generate()
	var first := _steel_faces(steel)
	stats["metal_outside"] = first["outside"]
	stats["metal_far_gap"] = _box_gap(steel.get_node(^"Steel"), steel.get_node(^"FarSteel"))
	steel.generate()
	stats["metal_repeats"] = _steel_faces(steel)["points"] == first["points"]
	steel.heap = NodePath()
	steel.rebar_bunches = 0
	steel.generate()
	stats["metal_lowest_on_floor"] = _steel_faces(steel)["lowest"]
	steel.section_count = 0
	steel.sheet_count = 0
	steel.generate()
	stats["metal_nodes_when_empty"] = steel.get_child_count()
	floor_node.free()


func _steel_faces(steel: Node3D) -> Dictionary:
	var arrays := (steel.get_node(^"Steel") as MeshInstance3D).mesh.surface_get_arrays(0)
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
	var limits: Rect2 = steel.get(&"bounds")
	var out := {"volume": 0.0, "flipped": 0, "outside": 0.0, "lowest": INF, "points": points}
	for i in range(0, points.size(), 3):
		var outward := (points[i + 2] - points[i]).cross(points[i + 1] - points[i])
		out["volume"] += points[i].dot(outward) / 6.0
		out["flipped"] += 1 if outward.length() > 1e-9 and outward.dot(normals[i]) < 0.0 else 0
	for point in points:
		out["outside"] = maxf(out["outside"], maxf(maxf(limits.position.x - point.x, point.x - limits.end.x),
				maxf(limits.position.y - point.z, point.z - limits.end.y)))
		out["lowest"] = minf(out["lowest"], point.y)
	return out
