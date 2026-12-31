extends SceneTree
## Whether hair and its guides are made beside the game and not in its way, and what becomes of hair whose guides are damaged:
## godot --path . -s res://addons/aaa_character/hair_beside_check.gd -- <a groom> <another> <groom with bad guides>...
## Prints "BUILD HAIR BESIDE <json>".

const WAIT := 1200  # frames at most

var _hair: AaaHair
var _motion: AaaHairMotion


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	root.size = Vector2i(320, 240)
	RenderingServer.set_default_clear_color(Color.WHITE)
	var camera := Camera3D.new()
	camera.position = Vector3(0.0, -0.1, 0.4)
	root.add_child(camera)
	print("BUILD HAIR BESIDE ", JSON.stringify({
		"changed": await _changed(args[0], args[1]), "often": await _often(args[0], args[1]), "bad": await _bad(args.slice(2)),
	}))
	quit(0)


func _add(groom: String) -> void:
	_hair = AaaHair.new()
	_hair.groom = groom
	root.add_child(_hair)
	_motion = AaaHairMotion.new()
	_hair.add_child(_motion)


func _moves() -> bool:
	return (_hair.material_override as ShaderMaterial).get_shader_parameter("guided") == true


## Waits until something is so. Gives how many frames that took, or -1.
func _until(so: Callable) -> int:
	for i in WAIT:
		if so.call():
			return i
		await process_frame
	return -1


## Hair gets another groom while it moves. What was there stays, moves on, and is changed for all of the other at once.
func _changed(one: String, other: String) -> Dictionary:
	_add(one)
	var out := {"waits_first": _hair.mesh == null and _hair.is_building(), "came": await _until(_moves)}
	var before := _hair.mesh
	_hair.groom = other
	out["stays"] = _hair.mesh == before and _hair.is_building() and _moves()
	var still := {"moves": true}
	out["changed"] = await _until(func() -> bool:
		still.moves = still.moves and (_hair.mesh != before or _moves())
		return _hair.mesh != before)
	out["moved_until_then"] = still.moves
	out["came_again"] = await _until(_moves)
	var there: Array = _hair.mesh.surface_get_arrays(0)
	var built := AaaHair.build(other).surface_get_arrays(0)
	out["same"] = range(Mesh.ARRAY_MAX).all(func(i: int) -> bool: return there[i] == built[i])
	var twin := AaaHair.new()
	twin.groom = other
	root.add_child(twin)
	out["shared"] = twin.mesh == _hair.mesh
	twin.free()
	_hair.free()
	return out


## Asked for something else again and again, and gone in the middle of it: how many threads' work there ever is, that nothing waits
## for it to end, and that nothing of it is left.
func _often(one: String, other: String) -> Dictionary:
	var out := {"most": 0, "going_when_freed": 0, "bare": 0}
	_add(one)
	await _until(_moves)
	for i in 60:
		_hair.density = 0.2 + 0.01 * i  # each is another mesh
		_hair.groom = [other, one][i % 2]
		out.most = maxi(out.most, AaaAside.going())
		if i % 3 == 0:
			await process_frame
		out.bare += int(_hair.mesh == null)
	out["ends_right"] = await _until(func() -> bool: return not _hair.is_building() and _moves())
	out["drawn"] = _hair.drawn == _hair.groom and _hair.drawn_density == _hair.density
	_hair.free()
	for i in 12:
		_add([one, other][i % 2])
		_hair.density = 0.9 - 0.01 * i
		if i % 2 == 0:
			await process_frame
		_hair.free()
		out.going_when_freed = maxi(out.going_when_freed, AaaAside.going())
	out["gone_after"] = await _until(func() -> bool: return AaaAside.going() == 0)
	out["left"] = AaaAside.going() + AaaHair._building.size()
	return out


## Hair whose guides are no good looks as hair that has none, all of it, and holds nothing on the graphics card for them.
func _bad(grooms: Array) -> Array:
	var out := []
	for groom: String in grooms:
		_add(groom)
		await _until(func() -> bool: return _hair.mesh != null and AaaAside.going() == 0)
		for i in 10:
			await process_frame
		var with := root.get_texture().get_image()
		var strands: int = _hair.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX].size() / (2 * _hair.points)
		var held: bool = not (_motion.get("_gpu") as Dictionary).is_empty() or _motion.get("_guides") > 0 or _motion.get("_reading") != null
		var moves := _moves()
		_motion.free()
		await process_frame
		await process_frame
		var without := root.get_texture().get_image()
		_hair.visible = false
		await process_frame
		await process_frame
		var none := root.get_texture().get_image()
		out.append({
			"strands": strands, "moves": moves, "held": held, "same": with.get_data() == without.get_data(), "seen": with.get_data() != none.get_data(),
		})
		_hair.free()
	return out
