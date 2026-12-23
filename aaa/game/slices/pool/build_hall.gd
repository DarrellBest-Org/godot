extends SceneTree
## Assembles the pool's architecture and fittings from the hall kit and saves them as `pool_hall.tscn`, which
## `build_pool.gd` instances as one node (run this first, then that):
##
##     aaa build res://slices/pool/build_hall.gd
##
## The hall is a civic bath of the 1920s with a name of its own (Halcyon Baths): six great arched windows on the sun
## side (+Z), a gallery on a colonnade along the north side with clerestory windows above it, plaster over brick,
## riveted arches under a boarded vault. Space as in build_pool.gd: X the length (24 m), Z the width (12 m), Y up,
## the finished wall faces at x = +-12 and z = +-6. Wall pieces keep the room on their local -Z.

const KIT := "res://kit/hall/hall_%s.glb"
const SCAN := "res://assets/polyhaven/%s/%s_1k.gltf"
const OUT := "res://slices/pool/pool_hall.tscn"
const HALF_X := 12.0
const HALF_Z := 6.0
const HALL_H := 7.0
const BAYS: Array[float] = [-10.0, -6.0, -2.0, 2.0, 6.0, 10.0]
const JOINTS: Array[float] = [-8.0, -4.0, 0.0, 4.0, 8.0]
const GALLERY_FLOOR := 3.85
const DEPTH := 1.8
## Yaw that turns a wall piece's room side into the hall, by wall.
const SOUTH := 0.0
const NORTH := 180.0
const EAST := 90.0
const WEST := -90.0

## The changing cubicles' two doors that stand open: hinge (x, z), yaw. Their kit piece has bodies for the walls only.
const OPEN_DOORS := [[Vector2(-5.52, -4.99), -58.0], [Vector2(-6.42, -4.99), -21.0]]
const DOOR_SIZE := Vector3(0.83, 1.9, 0.06)

## Pieces that take the light bake. Everything else is lit by the bake's probes: small or thin parts would spend
## lightmap texels without showing it.
const BAKED: PackedStringArray = ["window", "clerestory", "blind", "doorway", "gable", "gallery", "vault"]

## Fittings from the kit: [module, position, yaw, tilt degrees about X then Z (optional)].
const FITTINGS := [
	# The deep end: the stage in the middle, a springboard beside it.
	["dive_tower", Vector3(8.78, 0, 0), -90.0],
	["springboard", Vector3(8.92, 0, 2.05), -90.0],
	["guard_chair", Vector3(1.9, 0, 4.75), 168.0],
	# Heating under the south windows.
	["radiator", Vector3(-10, 0, 5.82), 0.0],
	["radiator", Vector3(-6, 0, 5.82), 0.0],
	["radiator", Vector3(2, 0, 5.82), 180.0],
	["radiator", Vector3(6, 0, 5.82), 0.0],
	# Under the gallery: changing cubicles and the way to the changing rooms.
	["cubicle_row_3", Vector3(-6.0, 0, -5.46), 180.0],
	["double_door", Vector3(2.0, 0, -6.0), 180.0],
	["wall_lamp", Vector3(-2.0, 2.55, -6.0), 180.0],
	["wall_lamp", Vector3(6.0, 2.55, -6.0), 180.0],
	# The east gable: the name of the place and the clock.
	["letters", Vector3(HALF_X, 7.45, 0), 90.0],
	["clock", Vector3(HALF_X, 8.95, 0), 90.0],
	["sign_depth_deep", Vector3(HALF_X, 1.72, -2.6), 90.0],
	["sign_rules", Vector3(-3.75, 1.65, -6.0), 180.0],
	["sign_changing", Vector3(0.25, 2.32, -6.0), 180.0, Vector2(0.0, -2.0)],
	["sign_first_aid", Vector3(4.4, 1.72, -6.0), 180.0],
	["sign_depth_shallow", Vector3(-HALF_X, 1.72, 1.35), -90.0],
	["sign_no_running", Vector3(-HALF_X, 1.72, -2.1), -90.0],
	# Over the passage's door, on the passage's side (its wall is 0.3 m thick).
	["sign_hall", Vector3(-HALF_X - 0.34, 2.72, -1.0), 90.0],
]

## Photographed CC0 models (Poly Haven, aaa_assets.json): [model, position, yaw, tilt].
const SCANS := [
	["metal_office_desk", Vector3(-9.7, 0, -5.45), 178.0],
	["worn_metal_rack", Vector3(8.75, 0, -5.64), 0.0],
	["wheelchair_01", Vector3(-8.0, 0, 4.7), 205.0],
	["korean_fire_extinguisher_01", Vector3(4.45, 0, -5.72), 20.0],
	["life_jacket", Vector3(-5.2, 0.1, 4.4), 70.0, Vector2(-90, 0)],
	["Megaphone_01", Vector3(-9.45, 0.90, -5.4), 130.0],
	["vintage_suitcase", Vector3(-10.9, 0, 2.6), 70.0],
	["wooden_bucket_01", Vector3(3.6, 0, 4.5), 0.0],
	["folding_wooden_stool", Vector3(-1.0, 0, 5.2), 30.0],
	["garden_hose_wall_mounted_01", Vector3(-HALF_X, 1.25, 3.4), 90.0],
	["wooden_broom", Vector3(5.1, 0.13, -5.62), 12.0, Vector2(-9, 0)],
	["fire_alarm", Vector3(0.62, 1.6, -5.99), 0.0],
]

var _root: Node3D
var _pieces: Dictionary[String, PackedScene] = {}


func _initialize() -> void:
	_root = Node3D.new()
	_root.name = "Hall"
	_build_walls()
	_build_roof()
	_build_gallery()
	_build_fittings()
	_build_scans()
	var packed := PackedScene.new()
	var error := packed.pack(_root)
	if error == OK:
		error = ResourceSaver.save(packed, OUT)
	print("BUILD %s %s" % ["OK" if error == OK else "FAIL", OUT])
	_root.free()
	quit(0 if error == OK else 1)


func _build_walls() -> void:
	var walls := _group("Walls")
	var windows := ["window_a", "window_b", "window_c", "window_a", "window_c", "window_b"]
	var upper := ["clerestory_a", "clerestory_b", "clerestory_a", "clerestory_b", "clerestory_b", "clerestory_a"]
	for i in BAYS.size():
		_place(walls, windows[i], Vector3(BAYS[i], 0, HALF_Z), SOUTH)
		_place(walls, upper[i], Vector3(BAYS[i], 0, -HALF_Z), NORTH)
	var east := ["blind_4_a", "blind_4_b", "blind_4_a"]
	for i in 3:
		_place(walls, east[i], Vector3(HALF_X, 0, 4.0 * (i - 1)), EAST)
	_place(walls, "blind_4_b", Vector3(-HALF_X, 0, -4), WEST)
	_place(walls, "doorway_4", Vector3(-HALF_X, 0, 0), WEST)
	_place(walls, "blind_4_a", Vector3(-HALF_X, 0, 4), WEST)
	_place(walls, "gable_a", Vector3(HALF_X, HALL_H, 0), EAST)
	_place(walls, "gable_b", Vector3(-HALF_X, HALL_H, 0), WEST)
	for i in JOINTS.size():
		var pier := "pier_a" if i % 2 == 0 else "pier_b"
		_place(walls, pier, Vector3(JOINTS[i], 0, HALF_Z), SOUTH)
		_place(walls, pier, Vector3(JOINTS[i], 0, -HALF_Z), NORTH)
	for z: float in [-2.0, 2.0]:
		_place(walls, "pier_b", Vector3(HALF_X, 0, z), EAST)
	_place(walls, "pier_a", Vector3(-HALF_X, 0, 2.0), WEST)


func _build_roof() -> void:
	var roof := _group("Roof")
	for i in BAYS.size():
		# The one with a hole in its boards opens to the north, once, over the shallow end.
		_place(roof, "vault_4_b" if i == 1 else "vault_4_a", Vector3(BAYS[i], HALL_H, 0), 180.0 * (i % 2))
	for x in JOINTS:
		_place(roof, "roof_arch", Vector3(x, HALL_H, 0))


func _build_gallery() -> void:
	var gallery := _group("Gallery")
	for i in BAYS.size():
		var broken := i == 3
		var bay := "b" if i in [1, 3, 4] else "a"
		_place(gallery, "gallery_4_" + bay, Vector3(BAYS[i], 0, -HALF_Z), NORTH)
		_place(gallery, "railing_4_b" if broken else "railing_4_a", Vector3(BAYS[i], GALLERY_FLOOR, -3.70), NORTH)
	for i in JOINTS.size():
		_place(gallery, "column_b" if i == 1 or i == 4 else "column_a", Vector3(JOINTS[i], 0, -3.75), 90.0 * i)
	for x: float in [-HALF_X + 0.05, HALF_X - 0.05]:
		_place(gallery, "column_a", Vector3(x, 0, -3.75))


func _build_fittings() -> void:
	var fittings := _group("Fittings")
	for entry: Array in FITTINGS:
		var tilt: Vector2 = entry[3] if entry.size() > 3 else Vector2.ZERO
		var piece := _place(fittings, entry[0], entry[1], entry[2])
		piece.rotation_degrees += Vector3(tilt.x, 0, tilt.y)
	for i in OPEN_DOORS.size():
		var hinge: Vector2 = OPEN_DOORS[i][0]
		var shape := CollisionShape3D.new()
		shape.name = "Shape"
		shape.shape = BoxShape3D.new()
		(shape.shape as BoxShape3D).size = DOOR_SIZE
		shape.position = Vector3(DOOR_SIZE.x / 2.0, DOOR_SIZE.y / 2.0, 0.0)
		var body := StaticBody3D.new()
		body.name = "OpenDoor%d" % (i + 1)
		body.position = Vector3(hinge.x, 0.0, hinge.y)
		body.rotation_degrees.y = OPEN_DOORS[i][1]
		_add(fittings, body)
		_add(body, shape)


func _build_scans() -> void:
	var scans := _group("Furniture")
	for entry: Array in SCANS:
		var path: String = SCAN % [entry[0], entry[0]]
		if not ResourceLoader.exists(path):
			push_warning("missing model %s (run: aaa import)" % path)
			continue
		var model: Node3D = (load(path) as PackedScene).instantiate(PackedScene.GEN_EDIT_STATE_INSTANCE)
		model.position = entry[1]
		var tilt: Vector2 = entry[3] if entry.size() > 3 else Vector2.ZERO
		model.rotation_degrees = Vector3(tilt.x, entry[2], tilt.y)
		_add(scans, model)
		model.name = "%s_%02d" % [entry[0], scans.get_child_count()]
		_lit_by_probes(model)


func _place(parent: Node3D, module: String, at: Vector3, yaw_degrees: float = 0.0) -> Node3D:
	if not _pieces.has(module):
		_pieces[module] = load(KIT % module)
	# Edit state: the saved scene then holds only what differs from the piece, not a copy of its mesh (18 MB of them).
	var piece: Node3D = _pieces[module].instantiate(PackedScene.GEN_EDIT_STATE_INSTANCE)
	piece.position = at
	piece.rotation_degrees.y = yaw_degrees
	_add(parent, piece)
	piece.name = "%s_%02d" % [module, parent.get_child_count()]
	if not BAKED.has(module.get_slice("_", 0)):
		_lit_by_probes(piece)
	return piece


## Editable, so the override is saved with the scene.
func _lit_by_probes(piece: Node3D) -> void:
	_root.set_editable_instance(piece, true)
	for mesh in piece.find_children("*", "GeometryInstance3D", true, false):
		if (mesh as GeometryInstance3D).gi_mode == GeometryInstance3D.GI_MODE_STATIC:
			(mesh as GeometryInstance3D).gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC


func _group(group_name: String) -> Node3D:
	var node := Node3D.new()
	node.name = group_name
	_add(_root, node)
	return node


func _add(parent: Node, node: Node) -> void:
	parent.add_child(node)
	node.owner = _root
