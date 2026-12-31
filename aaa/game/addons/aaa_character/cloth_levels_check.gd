extends "res://addons/aaa_character/hair_levels_check.gd"
## The same for something that sew.py made, worn over the suit:
##
##     godot --path game --script res://addons/aaa_character/cloth_levels_check.gd -- <body folder> <garment>
##
## Prints "BUILD CLOTH LEVELS {json}" with the same numbers for the net of the garment, and for each way of the camera also how
## deep (mm) a hand or forearm was in the cloth, and in the body.

var _first: AaaBody
var _in_cloth := 0.0
var _in_body := 0.0


func _mark() -> String:
	return "BUILD CLOTH LEVELS "


func _put_on(body: AaaBody, what: String) -> Node:
	if not body.wear(what, &"top"):
		return null
	_first = body if _first == null else _first
	if body == _first:  # its joints are done when its skeleton is
		body.skeleton.skeleton_updated.connect(_same_shapes)
	body.skeleton.skeleton_updated.connect(func() -> void:
		_in_body = maxf(_in_body, 1000.0 * maxf(body.solid_body.deepest(0), body.solid_body.deepest(1))))
	return body.cloth_motion.get(&"top")


func _walk(way: String) -> Dictionary:
	_in_cloth = 0.0
	_in_body = 0.0
	var out: Dictionary = await super(way)
	out.hand_in_cloth = _in_cloth
	out.hand_in_body = _in_body
	return out


func _bone_name(number: int) -> String:
	return _bodies[0].skeleton.get_bone_name(number)


## The joints bend the clothes and what is under them by what the bones do, and those are rounded otherwise too. So one
## person's joints do it for both.
func _same_shapes() -> void:
	if _bodies.size() < 2:
		return
	for driver in _bodies[1].joints:
		driver.active = false
	var from := _shapes(_bodies[0])
	var to := _shapes(_bodies[1])
	for i in from.size():
		for property in to[i].get_property_list():
			if property.name.begins_with("blend_shapes/"):
				to[i].set(property.name, from[i].get(property.name))


func _shapes(body: AaaBody) -> Array[MeshInstance3D]:
	var out: Array[MeshInstance3D] = [body.skin]
	for slot: StringName in [&"suit", &"top"]:
		out.append(AaaWardrobe.all_in(body.wardrobe.worn(slot), "MeshInstance3D")[0])
	return out


func _found(motion: Node) -> Array:
	var device := RenderingServer.get_rendering_device()
	var gpu: Dictionary = motion.get("_gpu")
	var places := device.buffer_get_data(gpu.places).to_float32_array()
	var skin := device.buffer_get_data(gpu.samples).to_float32_array()
	var nearest := device.buffer_get_data(gpu.nearest).to_int32_array()
	var balls := device.buffer_get_data(gpu.balls).to_float32_array()
	var deep := 0.0
	var touched := 0
	for p in places.size() / 4:
		var at := Vector3(places[4 * p], places[4 * p + 1], places[4 * p + 2])
		var off := 0.0
		var all := 0.0
		var first := Vector3.ZERO
		for k in 4:
			var s := 16 * nearest[4 * p + k]
			var to := at - Vector3(skin[s], skin[s + 1], skin[s + 2])
			var normal := Vector3(skin[s + 4], skin[s + 5], skin[s + 6])
			first = normal if k == 0 else first
			if normal.dot(first) > 0.2:
				off += to.dot(normal) / (to.length_squared() + 1e-5)
				all += 1.0 / (to.length_squared() + 1e-5)
		deep = maxf(deep, -off / all * 1000.0)
		touched += int(off / all < 0.01)
		if skin[16 * p + 3] == 1.0:  # not a sleeve, which goes round the arm
			for b in mini((motion.get("balls") as Array).size(), 128) if motion == _motions[0] else 0:
				if "UpperArm" in _bone_name(motion.balls[b][0]):  # that may lie in the side of the chest itself
					continue
				var away := at.distance_to(Vector3(balls[8 * b], balls[8 * b + 1], balls[8 * b + 2]))
				_in_cloth = maxf(_in_cloth, (balls[8 * b + 3] - away) * 1000.0)
	return [places, deep, touched]
