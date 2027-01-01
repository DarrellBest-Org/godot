extends SceneTree
## Whether bodies and heads that are got ready beside the game are the same as others, and which of them comes:
## godot --headless --path . -s res://addons/aaa_character/bring_check.gd -- <body folder> <head folder> <no head's folder>
## Prints "BUILD BRING <json>".


func _initialize() -> void:
	_run.call_deferred()


func _until(so: Callable) -> bool:
	for i in 3000:
		if so.call():
			return true
		await process_frame
	return false


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var out := {}
	var kit := AaaBody.prepare(args[0])
	out["waits"] = not kit.done
	await _until(func() -> bool: return kit.done)
	var body := AaaBody.from(args[0])
	out["from_it"] = body._kit == kit.made
	kit = null
	root.add_child(body)
	out["dressed"] = body.wear("suit")
	var twin := AaaBody.from(args[0])
	root.add_child(twin)
	out["shares"] = twin.skin.mesh == body._levels[0].mesh and twin._kit == body._kit and twin.skeleton != body.skeleton
	twin.info["measured"] = {}
	out["own_info"] = not (body.info.measured as Dictionary).is_empty()

	var brought: Array[bool] = []
	body.head_brought.connect(func(worked: bool) -> void: brought.append(worked))
	body.bring_head(args[1])
	out["later"] = body.head == null
	out["came"] = await _until(func() -> bool: return not brought.is_empty())
	out["whole"] = body.head != null and body.head.find_children("*", "AaaHair", true, false).all(func(hair: AaaHair) -> bool: return hair.mesh != null)
	var first := body.head
	body.bring_head(args[1], 0.1)
	body.bring_head(args[1], 0.2)
	out["stays"] = body.head == first
	await _until(func() -> bool: return brought.size() > 1)
	for i in 30:
		await process_frame
	out["last_counts"] = brought == [true, true] and is_equal_approx(body.head.hair_density, 0.2)
	first = body.head
	body.bring_head(args[2])
	await _until(func() -> bool: return brought.size() > 2)
	out["refused"] = brought == [true, true, false] and body.head == first
	body.bring_head(args[1], 0.3)
	body.free()
	twin.free()
	out["ends"] = await _until(func() -> bool: return AaaAside.going() == 0)
	print("BUILD BRING ", JSON.stringify(out))
	quit()
