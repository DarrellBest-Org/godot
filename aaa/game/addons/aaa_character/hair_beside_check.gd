extends SceneTree
## Whether hair and its guides are made beside the game and not in its way, and what becomes of hair whose guides are damaged:
## godot --path . -s res://addons/aaa_character/hair_beside_check.gd -- <a groom> <another> <a third> <groom with bad guides>...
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
		"changed": await _changed(args[0], args[1]), "redressed": await _redressed(args[0]),
		"often": await _often(args.slice(0, 3)), "bad": await _bad(args.slice(3)),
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


## The clothes under hair that swings are changed: how far (mm) its tips go in the frame in which it learns of them, and in the
## frames before and after it.
func _redressed(groom: String) -> Dictionary:
	_add(groom)
	await _until(func() -> bool: return _moves() and _motion.get("_grown") == 1.0)
	_motion.set_process(false)  # so that each frame is a sixtieth of a second
	_motion.wind = Vector3(6.0, 0.0, 0.0)
	var out := {"then": -1.0, "else": 0.0, "moves": true}
	var was := await _tips()
	for i in 40:
		if i == 4:
			_motion.refresh()
			_motion.set("_changed", -100000)  # as if some time ago
		var search: bool = _motion.get("_search") != null or _motion.get("_stale")
		var now := await _tips()
		var learnt: bool = search and _motion.get("_search") == null and not _motion.get("_stale")
		if learnt:
			out.then = 1000.0 * now.distance_to(was)
		else:
			out.else = maxf(out.else, 1000.0 * now.distance_to(was))
		out.moves = out.moves and _moves()
		was = now
	_hair.free()
	return out


## Where the ends of the guides are after another frame, on average.
func _tips() -> Vector3:
	_motion.set("_delta", 1.0 / 60.0)
	await process_frame
	await RenderingServer.frame_post_draw
	var gpu: Dictionary = _motion.get("_gpu")
	var numbers := RenderingServer.get_rendering_device().buffer_get_data(gpu.places).to_float32_array()
	var sum := Vector3.ZERO
	for guide: int in gpu.guides:
		var at: int = 4 * (gpu.points * (guide + 1) - 1)
		sum += Vector3(numbers[at], numbers[at + 1], numbers[at + 2])
	return sum / gpu.guides


## How much of its motion is shown.
func _share() -> float:
	var share: Variant = (_hair.material_override as ShaderMaterial).get_shader_parameter("guide_share")
	return (1.0 if share == null else float(share)) if _moves() else 0.0


## Asked for something else again and again, and gone in the middle of it: how many threads' work there ever is, that nothing waits
## for it to end, and that nothing of it is left. Meanwhile it is seen from near, from where it moves half and from where it does
## not move any more.
func _often(grooms: Array) -> Dictionary:
	var out := {"most": 0, "going_when_freed": 0, "bare": 0, "counted": true, "shares": []}
	_add(grooms[0])
	await _until(_moves)
	var camera := root.get_camera_3d()
	var near := camera.position.z
	var away: Array[float] = [near, 1.1 * _motion.far, 0.85 * _motion.far, 2.0 * _motion.far, near]
	for i in 60:
		_hair.density = 0.2 + 0.01 * i  # each is another mesh
		_hair.groom = grooms[(i + 1) % 3]
		camera.position.z = away[i / 12]
		out.most = maxi(out.most, AaaAside.going())
		out.counted = out.counted and Engine.get_meta(&"aaa_going") == AaaAside.going()
		if i % 3 == 0:
			await process_frame
		if i % 12 == 5:  # it moves as much as it should from there, and is changed again
			var seen: float = _motion.call("_seen")
			var right := func() -> bool: return not _hair.is_building() and absf(_share() - seen) < 0.01
			out.shares.append([seen, await _until(right)])
		out.bare += int(_hair.mesh == null)
	camera.position.z = near
	out["ends_right"] = await _until(func() -> bool: return not _hair.is_building() and _moves())
	out["drawn"] = _hair.drawn == _hair.groom and _hair.drawn_density == _hair.density
	_hair.free()
	for i in 12:
		_add(grooms[i % 3])
		camera.position.z = away[i % 5]
		_hair.density = 0.9 - 0.01 * i
		if i % 2 == 0:
			await process_frame
		_hair.free()
		out.going_when_freed = maxi(out.going_when_freed, AaaAside.going())
	camera.position.z = near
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
