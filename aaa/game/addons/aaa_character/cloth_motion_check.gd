extends SceneTree
## Moves a skirt around a post for tests/test_cloth_motion.py to measure:
##
##     godot --path game --script res://addons/aaa_character/cloth_motion_check.gd -- <skirt.json> <skirt.net> [<another.net>]
##
## Prints "BUILD CLOTH MOTION {json}": millimetres unless it says something else. The time between frames is given, not
## measured, so a run can be compared with the next. With another net it only says for both how far the sides of a slit in
## front go through each other. A post with "legs" is two of them, and it says how a skirt over them fares as they stride.

## Moves the bone aside after the animation, as AaaSolidBody and the others do.
class Aside:
	extends SkeletonModifier3D

	func _process_modification_with_delta(_delta: float) -> void:
		get_skeleton().set_bone_pose_position(0, Vector3(0.05, 0.0, 0.0))


const STEP := 1.0 / 60.0

var _rig: Skeleton3D
var _post: MeshInstance3D
var _skirt: MeshInstance3D
var _motion: AaaClothMotion
var _round := 0.0
var _asked := []


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() not in [2, 3]:
		push_error("usage: cloth_motion_check.gd -- <skirt.json> <skirt.net>")
		quit(1)
		return
	var about: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[0]))
	_round = about.round
	var camera := Camera3D.new()
	camera.position = Vector3(0.0, 0.8, 2.0)
	root.add_child(camera)
	_rig = Skeleton3D.new()
	_rig.add_bone("Spine")
	for leg: Array in about.post.get("legs", []):
		_rig.add_bone(leg[0])
		_rig.set_bone_rest(_rig.get_bone_count() - 1, Transform3D(Basis.IDENTITY, Vector3(leg[1], leg[2], 0.0)))
	_rig.reset_bone_poses()
	root.add_child(_rig)
	_post = _mesh(about.post, "left_wide")
	_skirt = _mesh(about.skirt, "")
	if about.post.has("legs"):
		print("BUILD CLOTH MOTION ", JSON.stringify(await _stride(args[1])))
		quit(0)
		return
	var cloth := ShaderMaterial.new()
	cloth.shader = load("res://addons/aaa_character/shaders/cloth.gdshader")
	_skirt.set_surface_override_material(0, cloth)
	if args.size() == 3:
		print("BUILD CLOTH MOTION ", JSON.stringify({"crossed": [await _crossed(args[1], about.over, about.under), await _crossed(args[2], about.over, about.under)]}))
		quit(0)
		return
	var report := {}
	var first := await _swing(args[1])
	report.merge(first[0])
	var second := await _swing(args[1])
	report["same"] = first[1] == second[1]
	report["finest"] = _asked.duplicate()

	report["beside"] = await _beside(args[1], cloth)
	var still := _places()
	_motion.wind = Vector3(8.0, 0.0, 0.0)
	await _frames(60)
	report["wind"] = _furthest(_places(), still)
	_motion.wind = Vector3.ZERO
	await _frames(240)
	# Clothes hide a part of the post, and a joint makes it thicker: the skirt gives way.
	var hidden := PackedByteArray()
	hidden.resize(_post.mesh.surface_get_array_len(0))
	hidden.fill(1)
	_post.mesh = AaaWardrobe.trim(_post.mesh, [hidden])
	_motion.refresh()
	await create_timer(0.4).timeout
	await _frames(30)
	_post.set("blend_shapes/left_wide", 1.0)
	await _frames(60)
	report["narrowest"] = _narrowest(_places(), Vector3.ZERO) * 1000.0
	_post.set("blend_shapes/left_wide", 0.0)
	await _frames(240)
	# The same with another mesh, as a lighter version is, in which that shape has another number.
	_post.mesh = _mesh_from(about.post, ["right_none", "left_wide"])
	_post.set("blend_shapes/left_wide", 1.0)
	await _frames(60)
	report["narrowest_other"] = _narrowest(_places(), Vector3.ZERO) * 1000.0
	_post.set("blend_shapes/left_wide", 0.0)
	await _frames(240)
	# A ball comes to rest just off the post, where the skirt hangs, and goes away again.
	var hung := _places()
	var ball := Vector3(0.0, 0.62, _round + 0.045)
	report["ball_before"] = _in_ball(hung, ball, 0.035)
	_motion.balls = [[0, ball, 0.035]]
	await _frames(30)
	report["ball"] = _in_ball(_places(), ball, 0.035)
	report["ball_inside"] = (_round - _narrowest(_places(), Vector3.ZERO)) * 1000.0
	_motion.balls = []
	await _frames(240)
	report["ball_gone"] = _furthest(_places(), hung)
	report["parts"] = ["LeftThumbDistal", "RightLittleProximal", "LeftUpperArm", "RightHand", "Chest", "LeftUpperLeg", "LeftToes"].map(AaaClothMotion.part_of)
	var plain := _carried()
	var aside := Aside.new()
	_rig.add_child(aside)
	await _frames(3)
	report["aside"] = _furthest(_carried(), plain)
	aside.free()
	await _frames(240)
	var before := _places()
	_rig.position.x += 5.0
	await _frames(1)
	report["jump"] = _furthest(before, _places())  # both from where the skeleton is
	report["on"] = cloth.get_shader_parameter("netted")
	camera.position.z = 1.1 * _motion.far
	await _frames(2)
	report["far"] = cloth.get_shader_parameter("netted")
	camera.position.z = 2.0
	await _frames(2)
	report["back"] = cloth.get_shader_parameter("netted")
	_motion.queue_free()
	await _frames(2)
	report["gone"] = cloth.get_shader_parameter("netted")
	report["under"] = _under(about.post)
	print("BUILD CLOTH MOTION ", JSON.stringify(report))
	quit(0)


## The post gone over on another thread: whether what is found is the same, whether the skirt went with its bone alone until
## then, how much of the motion was seen in its first frame, and whether one that goes in the middle of it does no harm.
func _beside(net: String, cloth: ShaderMaterial) -> Dictionary:
	var wanted: Array = [_motion.get("_skins"), _motion.get("_deltas")]
	_motion.free()
	for again in 2:
		_motion = AaaClothMotion.new()
		_motion.net = net
		_motion.skeleton = _rig
		_motion.body = [_post]
		_skirt.add_child(_motion)
		_motion.set_process(false)
		await _frames(1)
		if again == 0:
			_motion.free()
	var out := {"still": not cloth.get_shader_parameter("netted")}
	var tries := 0
	while not cloth.get_shader_parameter("netted") and tries < 600:
		await _frames(1)
		tries += 1
	out.first = cloth.get_shader_parameter("net_share")
	out.same = [_motion.get("_skins"), _motion.get("_deltas")] == wanted
	await _frames(240)
	out.last = cloth.get_shader_parameter("net_share")
	_motion.at_once = true
	return out


## How many corners are drawn of a suit alone, under a shirt that covers its lower half, and once the shirt is off again.
func _under(about: Dictionary) -> Array:
	var body := AaaBody.new()
	body.wardrobe = AaaWardrobe.new()
	body.wardrobe.skeleton = _rig
	root.add_child(body.wardrobe)
	var corners := func() -> int:
		var mesh := AaaWardrobe.all_in(body.wardrobe.worn(&"suit"), "MeshInstance3D")[0] as MeshInstance3D
		return (mesh.mesh.surface_get_arrays(0)[Mesh.ARRAY_INDEX] as PackedInt32Array).size()
	var suit := Node3D.new()
	var mesh := _mesh(about, "")
	mesh.get_parent().remove_child(mesh)
	mesh.skin.set_bind_name(0, "Spine")
	suit.add_child(mesh)
	body.wardrobe.wear(&"suit", suit)
	body._parts = {&"suit": "suit"}
	var out := [corners.call()]
	body.info = {"covered_parts": {"shirt": {"suit": range(about.points.size() / 6)}}}
	body._parts[&"top"] = "shirt"
	body.wardrobe.wear(&"top", Node3D.new())
	body.call("_hide_under")
	out.append(corners.call())
	body.call("_hide_under")  # twice is as good as once
	out.append(corners.call())
	body._parts.erase(&"top")
	body.call("_hide_under")
	out.append(corners.call())
	body.free()
	return out


func _mesh(about: Dictionary, shape: String) -> MeshInstance3D:
	var out := MeshInstance3D.new()
	out.mesh = _mesh_from(about, [shape] if shape != "" else [])
	out.skin = _rig.create_skin_from_rest_transforms()
	_rig.add_child(out)
	out.skeleton = NodePath("..")
	return out


## Shapes with "wide" in their name make it wider, others do nothing.
static func _mesh_from(about: Dictionary, names: Array) -> ArrayMesh:
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	var points := _three(about.points)
	arrays[Mesh.ARRAY_VERTEX] = points
	arrays[Mesh.ARRAY_NORMAL] = _three(about.normals)
	arrays[Mesh.ARRAY_INDEX] = PackedInt32Array(about.triangles)
	var numbers := PackedVector2Array()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	for i in points.size():
		numbers.append(Vector2(i % 256, i / 256) / 256.0)
		bones.append_array([int(about.bones[i]) if about.has("bones") else 0, 0, 0, 0])
		weights.append_array([1.0, 0.0, 0.0, 0.0])
	arrays[Mesh.ARRAY_TEX_UV2] = numbers
	arrays[Mesh.ARRAY_BONES] = bones
	arrays[Mesh.ARRAY_WEIGHTS] = weights
	var mesh := ArrayMesh.new()
	var shapes: Array[Array] = []
	for shape: String in names:
		mesh.add_blend_shape(shape)
		mesh.blend_shape_mode = Mesh.BLEND_SHAPE_MODE_NORMALIZED
		var wide := []
		wide.resize(Mesh.ARRAY_MAX)
		var moved := points.duplicate()
		for i in moved.size():
			moved[i] += (about.wide if "wide" in shape else 0.0) * (arrays[Mesh.ARRAY_NORMAL] as PackedVector3Array)[i]
		wide[Mesh.ARRAY_VERTEX] = moved
		wide[Mesh.ARRAY_NORMAL] = arrays[Mesh.ARRAY_NORMAL]
		shapes.append(wide)
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, shapes)
	return mesh


static func _three(numbers: Array) -> PackedVector3Array:
	var out := PackedVector3Array()
	for i in range(0, numbers.size(), 3):
		out.append(Vector3(numbers[i], numbers[i + 1], numbers[i + 2]))
	return out


## Shakes and turns the post and lets the skirt come to rest. Gives what it measured, and every place on the way.
func _swing(net: String) -> Array:
	if is_instance_valid(_motion):
		_motion.free()
	_motion = AaaClothMotion.new()
	_motion.net = net
	_motion.skeleton = _rig
	_motion.body = [_post]
	_asked.clear()
	_motion.finest = _asked.append
	_motion.at_once = true
	_skirt.add_child(_motion)
	_motion.set_process(false)
	await _frames(30)
	var sewn := _carried()
	var rest := _places()
	var all := PackedVector3Array()
	var out := {"rest": _furthest(rest, sewn), "swing": 0.0, "stretch": 0.0, "inside": 0.0, "touched": 0}
	var beside: PackedInt32Array = (_motion.get("_knots") as PackedByteArray).to_int32_array()
	for i in 120:
		_rig.position.z = 0.15 * sin(TAU * i * STEP)
		_rig.rotation.y = 0.8 * sin(1.5 * TAU * i * STEP)
		await _frames(1)
		var now := _places()
		var carried := _carried()
		all.append_array(now)
		out.swing = maxf(out.swing, _furthest(now, carried))
		var least := _narrowest(now, Vector3.ZERO)
		out.inside = maxf(out.inside, (_round - least) * 1000.0)
		out.touched += int(least < _round + 0.012)
		for p in now.size():
			for k in 9:
				var other := beside[20 * p + k]
				var long := sewn[p].distance_to(sewn[other])
				if long > 0.0:
					out.stretch = maxf(out.stretch, now[p].distance_to(now[other]) / long - 1.0)
	_rig.transform = Transform3D.IDENTITY
	await _frames(300)
	out["stops"] = _furthest(_places(), rest)
	return [out, all]


## How deep the side of a slit that lies over gets under the other while the post
## shakes and turns.
func _crossed(net: String, over: Array, under: Array) -> float:
	if is_instance_valid(_motion):
		_motion.free()
	_motion = AaaClothMotion.new()
	_motion.net = net
	_motion.skeleton = _rig
	_motion.body = [_post]
	_motion.at_once = true
	_motion.damping = 20.0  # as a coat
	_motion.bend = 0.9
	_skirt.add_child(_motion)
	_motion.set_process(false)
	await _frames(30)
	var sewn := _carried()
	var on: PackedInt32Array = _motion.get("_vertices")
	var pairs := []
	for i in sewn.size():
		for j in sewn.size():
			if over.has(float(on[i])) and under.has(float(on[j])) and sewn[i].distance_to(sewn[j]) < 0.012:
				pairs.append([i, j])
	var most := 0.0
	for i in 120:
		_rig.position.x = 0.1 * sin(TAU * i * STEP)
		_rig.rotation.y = 0.6 * sin(1.5 * TAU * i * STEP)
		await _frames(1)
		var now := _places()
		var carried := _carried()
		for pair: Array in pairs:
			var out := (carried[pair[0]] * Vector3(1.0, 0.0, 1.0)).normalized()
			most = maxf(most, (now[pair[1]] - now[pair[0]]).dot(out))
	_rig.transform = Transform3D.IDENTITY
	return most * 1000.0 if pairs.size() > 5 else -1.0


## Strides and turns under a skirt, then crouches. Gives how far one point goes in a frame, how far the cloth half way between two of the net's points gets into a leg,
## and how much longer than sewn it gets as it strides.
func _stride(net: String) -> Dictionary:
	_motion = AaaClothMotion.new()
	_motion.net = net
	_motion.skeleton = _rig
	_motion.body = [_post]
	_motion.at_once = true
	_motion.damping = 20.0  # as a coat
	_motion.bend = 0.9
	_skirt.add_child(_motion)
	_motion.set_process(false)
	await _frames(30)
	var sewn := _carried()
	var beside: PackedInt32Array = (_motion.get("_knots") as PackedByteArray).to_int32_array()
	var out := {"between": 0.0, "stretch": 0.0, "swing": 0.0, "leap": 0.0}
	var last := _places()
	for i in 240:
		var stride := 0.55 * sin(1.4 * TAU * i * STEP)
		var up := -0.8 * smoothstep(150.0, 210.0, i)
		stride *= 1.0 + up / 1.6
		_rig.set_bone_pose_rotation(1, Quaternion(Vector3.RIGHT, up + stride))
		_rig.set_bone_pose_rotation(2, Quaternion(Vector3.RIGHT, up - stride))
		_rig.rotation.y = 0.7 * sin(0.9 * TAU * i * STEP)
		await _frames(1)
		var now := _places()
		out.swing = maxf(out.swing, _furthest(now, _carried()))
		out.leap = maxf(out.leap, _furthest(now, last))
		last = now
		for p in now.size():
			for k in 9:
				var other := beside[20 * p + k]
				if other <= p:
					continue
				var long := sewn[p].distance_to(sewn[other])
				if long > 0.0 and i < 150:
					out.stretch = maxf(out.stretch, now[p].distance_to(now[other]) / long - 1.0)
				for bone in [1, 2]:
					var at: Vector3 = (Transform3D(_rig.basis) * _rig.get_bone_global_pose(bone)).affine_inverse() * ((now[p] + now[other]) / 2.0)
					if at.y < -0.1:  # where it is not held
						out.between = maxf(out.between, (_round - Vector2(at.x, at.z).length()) * 1000.0)
	return out


func _frames(count: int) -> void:
	for i in count:
		if is_instance_valid(_motion):
			_motion.set("_delta", STEP)
		await RenderingServer.frame_post_draw


## The net's points, from where the skeleton is.
func _places() -> PackedVector3Array:
	return _read("places", 4)


func _carried() -> PackedVector3Array:
	return _read("samples", 16)


func _read(buffer: String, wide: int) -> PackedVector3Array:
	var gpu: Dictionary = _motion.get("_gpu")
	var numbers := RenderingServer.get_rendering_device().buffer_get_data(gpu[buffer]).to_float32_array()
	var out := PackedVector3Array()
	for i in _motion.get("_points"):
		out.append(Vector3(numbers[wide * i], numbers[wide * i + 1], numbers[wide * i + 2]))
	return out


## How deep the deepest point is in a ball.
static func _in_ball(places: PackedVector3Array, ball: Vector3, big: float) -> float:
	var most := 0.0
	for at in places:
		most = maxf(most, big - at.distance_to(ball))
	return most * 1000.0


static func _narrowest(places: PackedVector3Array, axis: Vector3) -> float:
	var least := INF
	for at in places:
		least = minf(least, Vector2(at.x - axis.x, at.z - axis.z).length())
	return least


static func _furthest(a: PackedVector3Array, b: PackedVector3Array) -> float:
	var most := 0.0
	for i in a.size():
		most = maxf(most, a[i].distance_to(b[i]))
	return most * 1000.0
