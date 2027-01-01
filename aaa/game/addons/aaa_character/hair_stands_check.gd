extends SceneTree
## How far the skin of a head sticks out over the points that stand for it in AaaHairMotion, where it is folded, as ears
## and a nose are:
##
##     godot --headless --path game --script res://addons/aaa_character/hair_stands_check.gd -- <head.glb>
##
## Prints "BUILD HAIR STANDS {json}": the most in millimetres, where, how many points there are, and how many vertices
## stick out more than 6 mm. Loose hair stays 7 mm off those points. What lies lower than 10 cm under the middle is left
## out: there the head is cut off, inside the neck of a body.

const WIDE := 0.02  # metres: points further away than that are not looked at
const LOWEST := -0.1


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var state := GLTFState.new()
	var document := GLTFDocument.new()
	var args := OS.get_cmdline_user_args()
	if args.is_empty() or document.append_from_file(args[0], state) != OK:
		push_error("usage: hair_stands_check.gd -- <head.glb>")
		quit(1)
		return
	var head := document.generate_scene(state)
	root.add_child(head)
	var skin: MeshInstance3D = head.find_child("Skin*", true, false)
	print("BUILD HAIR STANDS ", JSON.stringify(_measure(skin.mesh, skin.global_transform)))
	quit(0)


func _measure(mesh: Mesh, rest: Transform3D) -> Dictionary:
	var search := AaaHairMotion.Search.new()
	search.near = AABB(-Vector3.ONE, 2.0 * Vector3.ONE)
	var bound: Array[int] = [-1]
	var binds: Array[Transform3D] = []
	search.meshes.append({"mesh": mesh, "copy": null, "shapes": {}, "hidden": [], "bound": bound, "binds": binds, "rest": rest, "neck": -1, "built_at_rest": true, "own": 1.0, "relative": true})
	AaaHairMotion._sift(search)
	var data := search.skin.to_float32_array()
	var cells := {}
	for i in range(0, data.size(), AaaHairMotion.SKIN_BYTES / 4):
		var at := Vector3(data[i], data[i + 1], data[i + 2])
		var cell := Vector3i((at / WIDE).floor())
		if not cells.has(cell):
			cells[cell] = []
		cells[cell].append([at, Vector3(data[i + 4], data[i + 5], data[i + 6]), data[i + 3]])
	var most := 0.0
	var where := Vector3.ZERO
	var over := 0
	for surface in mesh.get_surface_count():
		for vertex: Vector3 in mesh.surface_get_arrays(surface)[Mesh.ARRAY_VERTEX]:
			var place := rest * vertex
			if place.y < LOWEST:
				continue
			var off := _off(place, cells)
			over += int(off > 0.006)
			if off > most:
				most = off
				where = place
	return {"most": snappedf(1000.0 * most, 0.01), "where": [where.x, where.y, where.z], "over": over, "points": data.size() * 4 / AaaHairMotion.SKIN_BYTES}


## As `off_skin` in hair_motion.glsl has it. 0 where the skin is not folded.
func _off(place: Vector3, cells: Dictionary) -> float:
	var near := []
	var cell := Vector3i((place / WIDE).floor())
	for x in range(-1, 2):
		for y in range(-1, 2):
			for z in range(-1, 2):
				for one: Array in cells.get(cell + Vector3i(x, y, z), []):
					near.append([place.distance_squared_to(one[0]), one])
	near.sort_custom(func(a: Array, b: Array) -> bool: return a[0] < b[0])
	if near.is_empty():
		return WIDE
	if near[0][1][2] < 1.5:
		return 0.0
	var off := 0.0
	var all := 0.0
	for one: Array in near.slice(0, 4):
		if (one[1][1] as Vector3).dot(near[0][1][1]) >= 0.2:
			var share: float = 1.0 / (one[0] + 1e-5)
			off += share * (place - one[1][0]).dot(one[1][1])
			all += share
	return off / all
