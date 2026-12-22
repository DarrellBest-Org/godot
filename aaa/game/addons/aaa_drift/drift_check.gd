extends SceneTree
## Generates a drift bank headless and prints its stats and shape as one line, for tests and quick measurements:
##
##     godot --headless --path game --script res://addons/aaa_drift/drift_check.gd -- 7
##
## Argument: seed (default 1). The bank lies in the corner of an 8 x 6 m floor: walls along -X and -Z, a mound out in
## the open and a hole.

const DriftBank := preload("res://addons/aaa_drift/drift_bank.gd")
const HOLE := Rect2(1.0, -2.0, 2.0, 1.0)


func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	var bank := DriftBank.new()
	bank.seed = int(args[0]) if args.size() > 0 else 1
	bank.size = Vector2(8.0, 6.0)
	bank.walls = PackedVector2Array([Vector2(-4, -3), Vector2(4, -3), Vector2(-4, -3), Vector2(-4, 3)])
	bank.mounds = PackedVector4Array([Vector4(2.0, 1.5, 0.6, 0.06)])
	bank.holes = [HOLE] as Array[Rect2]
	var height_before := bank.height_at(-3.9, -2.9)  # asked for before anything was generated
	var stats := bank.generate()  # not in the tree, so _ready does not generate it a second time
	stats["asked_early_matches"] = is_equal_approx(height_before, bank.height_at(-3.9, -2.9))
	stats["corner"] = _mean(bank, Rect2(-4.0, -3.0, 0.3, 0.3))
	stats["wall"] = _mean(bank, Rect2(-3.0, -3.0, 6.0, 0.1))
	stats["open"] = _mean(bank, Rect2(-1.5, 0.0, 2.0, 2.5))
	stats["mound"] = _mean(bank, Rect2(1.9, 1.4, 0.2, 0.2))
	# Along the wall: the share of its length with soil half a meter out. Ragged means neither none nor all.
	var covered := 0
	for i in 160:
		covered += 1 if bank.cover_at(-4.0 + i * 0.05, -2.5) > 0.0 else 0
	stats["covered_half_meter_out"] = covered / 160.0
	_check_mesh(bank, stats)
	print("BUILD DRIFT %s" % JSON.stringify(stats))
	bank.free()
	quit(0)


func _mean(bank: DriftBank, area: Rect2) -> float:
	var sum := 0.0
	for i in 400:
		var at := area.position + area.size * Vector2((i % 20 + 0.5) / 20.0, (floori(i / 20.0) + 0.5) / 20.0)
		sum += bank.height_at(at.x, at.y)
	return sum / 400.0


## The drawn mesh: how high it stands at the soil's rim, whether it faces up, keeps out of the hole and agrees with
## height_at in the middle of every triangle.
func _check_mesh(bank: DriftBank, stats: Dictionary) -> void:
	var arrays := (bank.get_node(^"Soil") as MeshInstance3D).mesh.surface_get_arrays(0)
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var uvs: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV]
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	var rim := 0.0
	for i in points.size():
		if uvs[i].x < 0.02:
			rim = maxf(rim, points[i].y)
	var facing_down := 0
	var in_hole := 0
	var worst := 0.0
	for i in range(0, indices.size(), 3):
		var a := points[indices[i]]
		var b := points[indices[i + 1]]
		var c := points[indices[i + 2]]
		facing_down += 1 if Plane(a, b, c).normal.y <= 0.0 else 0
		var middle := (a + b + c) / 3.0
		in_hole += 1 if HOLE.grow(-0.001).has_point(Vector2(middle.x, middle.z)) else 0
		worst = maxf(worst, absf(bank.height_at(middle.x, middle.z) - middle.y))
	stats["rim_height"] = rim
	stats["facing_down"] = facing_down
	stats["triangles_in_hole"] = in_hole
	stats["height_at_error"] = worst
	var collision := bank.find_children("*", "CollisionObject3D", true, false).size()
	stats["bodies"] = collision
