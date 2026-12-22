extends SceneTree
## Lays litter headless and prints what came out as one line, for tests and quick measurements:
##
##     godot --headless --path game --script res://addons/aaa_litter/litter_check.gd -- 7
##
## Argument: seed (default 1). The floor is 6 x 4 m with a wall along -Z and a box kept clear in the middle.

const Layout := preload("res://addons/aaa_litter/litter_layout.gd")
const LitterField := preload("res://addons/aaa_litter/litter_field.gd")
const Paper := preload("res://addons/aaa_litter/litter_paper.gd")
const CLEAR := AABB(Vector3(-0.5, 0.0, -0.4), Vector3(1.0, 2.0, 0.8))


## Ground that rises by 0.2 m a meter along X, standing in for a heap.
class Slope extends Node3D:
	func surface_at(x: float, _z: float) -> float:
		return 0.5 + 0.2 * x


func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	var field := LitterField.new()
	field.seed = int(args[0]) if args.size() > 0 else 1
	field.walls = PackedVector2Array([Vector2(-3, -2), Vector2(3, -2)])
	field.exclude = [CLEAR] as Array[AABB]
	field.solid_bags = true
	var stats := field.generate()  # not in the tree, so _ready does not generate it a second time
	stats.erase("seconds")
	stats.merge(_measure(field, null))
	stats["repeats"] = field.generate()["fingerprint"] == stats["fingerprint"]
	stats["bodies"] = field.find_children("*", "CollisionObject3D", true, false).size()
	stats["near_wall"] = _near_wall(field)
	field.clustering = 0.0
	field.generate()
	stats["near_wall_even"] = _near_wall(field)
	field.solid_bags = false
	field.generate()
	stats["bodies_when_off"] = field.find_children("*", "CollisionObject3D", true, false).size()
	_check_slope(stats)
	_check_alone(stats)
	field.density = 0.0
	field.generate()
	stats["nodes_when_empty"] = field.get_child_count()
	stats["sheet_areas"] = _sheet_areas()
	print("BUILD LITTER %s" % JSON.stringify(stats))
	field.free()
	quit(0)


## Every corner drawn: how far any lies outside the area, inside the clear box, and below the ground (m).
func _measure(field: LitterField, ground: Slope) -> Dictionary:
	var out := {"outside": -INF, "corners_in_clear_box": 0, "deepest": -INF, "lowest": INF}
	var half := field.area * 0.5
	for child in field.get_children():
		var node := child as MultiMeshInstance3D
		if node == null or node.name == &"Contacts":
			continue
		var corners := node.multimesh.mesh.get_faces()
		for at in range(0, node.multimesh.buffer.size(), 16):
			var place := LitterField._transform(node.multimesh.buffer, at)
			for corner in corners:
				var p := place * corner
				out["outside"] = maxf(out["outside"], maxf(absf(p.x) - half.x, absf(p.z) - half.y))
				if CLEAR.has_point(Vector3(p.x, 1.0, p.z)):
					out["corners_in_clear_box"] += 1
				var under := ground.surface_at(p.x, p.z) if ground != null else 0.0
				out["deepest"] = maxf(out["deepest"], under - p.y)
				out["lowest"] = minf(out["lowest"], p.y - under)
	return out


## Share of the pieces within a drift's reach of the wall.
func _near_wall(field: LitterField) -> float:
	var near := 0
	var all := 0
	for child in field.get_children():
		var node := child as MultiMeshInstance3D
		if node == null or node.name == &"Contacts":
			continue
		for at in range(0, node.multimesh.buffer.size(), 16):
			all += 1
			near += 1 if node.multimesh.buffer[at + 11] < -2.0 + field.drift_width * 1.5 else 0
	return float(near) / all


func _check_slope(stats: Dictionary) -> void:
	var scene := Node3D.new()
	var slope := Slope.new()
	slope.name = "Slope"
	scene.add_child(slope)
	var field := LitterField.new()
	scene.add_child(field)
	field.ground = ^"../Slope"
	stats["slope_pieces"] = field.generate()["sheets"]
	stats["slope_deepest"] = _measure(field, slope)["deepest"]
	scene.free()


## One piece at a time on a bare floor: the highest that any of them hovers, and the most it sinks (m).
func _check_alone(stats: Dictionary) -> void:
	var hover := 0.0
	var sunk := 0.0
	for kind: StringName in LitterField._shapes:
		for mesh: Mesh in LitterField._shapes[kind]:
			var layout := Layout.new()
			layout.area = Vector2(4.0, 4.0)
			var rng := RandomNumberGenerator.new()
			rng.seed = 3
			layout.begin(rng)
			var place := layout.lay(LitterField._imprints[mesh], 0.05 if kind == &"scraps" else 1.0, 0.0, 0.01)
			var low := INF
			for corner in mesh.get_faces():
				low = minf(low, (place * corner).y)
			hover = maxf(hover, low)
			sunk = maxf(sunk, -low)
	stats["alone_hover"] = hover
	stats["alone_sunk"] = sunk


## Surface of each office sheet against that of a flat one: folding must not stretch paper.
func _sheet_areas() -> Array[float]:
	var areas: Array[float] = []
	for mesh in Paper.sheets(LitterField.SHAPES):
		var corners := mesh.get_faces()
		var sum := 0.0
		for i in range(0, corners.size(), 3):
			sum += (corners[i + 1] - corners[i]).cross(corners[i + 2] - corners[i]).length() * 0.5
		areas.append(sum / (Paper.A4.x * Paper.A4.y))
	return areas
