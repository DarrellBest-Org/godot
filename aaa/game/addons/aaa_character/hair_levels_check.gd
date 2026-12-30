extends SceneTree
## Two equal people with the same hair do the same under one camera that goes away and comes back: one keeps its finest
## mesh, one changes its levels of detail as in a game. For tests/test_body.py, which draws nothing with it but needs a
## graphics card:
##
##     godot --path game --script res://addons/aaa_character/hair_levels_check.gd -- <body folder> <groom>
##
## The groom is in metres from the bone "Head". Prints "BUILD HAIR LEVELS {json}": for each way of the camera which levels were
## shown, how far (mm) the hair of the two ever was apart, how deep it was in the skin of each, how many times a point lay
## against it, and how far a bone was from where it was drawn. In the middle of each way both are gone over again, as after a change of clothes.

const STEP := 1.0 / 60.0
const FRAMES := 240
const Arms := preload("res://addons/aaa_character/solid_body_check.gd")

var _bodies: Array[AaaBody] = []
var _motions: Array[Node] = []
var _camera := Camera3D.new()
var _clock := 0.0  # goes on from way to way: an arm that is suddenly elsewhere may be in anything


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 2:
		push_error("usage: hair_levels_check.gd -- <body folder> <groom>")
		quit(1)
		return
	root.size = Vector2i(1000, 1000)
	root.add_child(_camera)
	for i in 2:
		var body := AaaBody.from(args[0])
		root.add_child(body)
		body.wear("suit")
		body.fixed_level = 1 - i
		body.far_helpers = true  # or the arms of the two differ
		body.skeleton.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
		var motion := _put_on(body, args[1])
		if motion == null:
			push_error("%s cannot be put on" % args[1])
			quit(1)
			return
		motion.at_once = true
		motion.set_process(false)
		_bodies.append(body)
		_motions.append(motion)
	# A new mesh makes the skeleton work once more, which rounds its bones otherwise, and a lock that is squeezed by an arm can
	# then slip to its other side. What is asked here is what the levels do to the hair of one and the same movement.
	_motions[1].set("_drawn", _motions[0].get("_drawn"))
	var report := {}
	for way: String in ["out", "back", "to and fro", "cuts"]:
		report[way] = await _walk(way)
	print(_mark(), JSON.stringify(report))
	quit()


func _mark() -> String:
	return "BUILD HAIR LEVELS "


## Gives a body what moves, and returns that.
func _put_on(body: AaaBody, what: String) -> Node:
	var on := BoneAttachment3D.new()
	on.bone_name = "Head"
	body.skeleton.add_child(on)
	var hair := AaaHair.new()
	hair.groom = what
	on.add_child(hair)
	var motion := AaaHairMotion.new()
	motion.skeleton = body.skeleton
	motion.body.append(body.skin)
	motion.body.append_array(AaaWardrobe.all_in(body.wardrobe.worn(&"suit"), "MeshInstance3D"))
	motion.finest = body._show_finest
	hair.add_child(motion)
	return motion


func _walk(way: String) -> Dictionary:
	var out := {"levels": {}, "apart": 0.0, "deep": [0.0, 0.0], "touched": 0, "bones": 0.0}
	for frame in FRAMES:
		var share := frame / (FRAMES - 1.0)
		var away: float = {
			"out": lerpf(0.8, 14.0, share), "back": lerpf(14.0, 0.8, share), "to and fro": 5.0 + 4.0 * sin(frame * 0.3),
			"cuts": 1.0 if frame % 40 < 20 else 13.0,
		}[way]
		_camera.position = Vector3(0.0, 1.2, away)
		for body in _bodies:
			Arms.pose(body.skeleton, _clock)
			var neck := body.skeleton.find_bone("Neck")
			body.skeleton.set_bone_pose_rotation(neck, Quaternion(Vector3.UP, 0.6 * sin(TAU * _clock)) * body.skeleton.get_bone_rest(neck).basis.get_rotation_quaternion())
			body.position.x = 0.15 * sin(TAU * 0.7 * _clock)
		_clock += STEP
		await process_frame  # it chooses its level
		for body in _bodies:
			body.skeleton.advance(STEP)
		_same_shapes()
		for motion in _motions:
			motion.set("_delta", STEP)
			if frame == FRAMES / 2:
				motion.refresh()
				motion.set("_changed", -1000)
		await RenderingServer.frame_post_draw
		out.levels[_bodies[1].level] = true
		out.bones = maxf(out.bones, _bones_off(_bodies[0], _motions[0]))  # the other one goes by the same
		var places: Array[PackedFloat32Array] = []
		for i in 2:
			var found := _found(_motions[i])
			places.append(found[0])
			if frame > 3:
				out.deep[i] = maxf(out.deep[i], found[1])
				out.touched += found[2]
		for i in places[0].size():
			out.apart = maxf(out.apart, absf(places[0][i] - places[1][i]) * 1000.0)
	out.levels = out.levels.keys()
	return out


func _same_shapes() -> void:
	pass


## How far (mm) a bone that the hair goes by is from where the skin was drawn with it, after all modifiers of the skeleton.
func _bones_off(body: AaaBody, motion: Node) -> float:
	var most := 0.0
	var skin := body.skin.skin
	var drawn := body.skin.get_skin_reference().get_skeleton()
	var used: Array[int] = motion.get("_bones")
	var seen: AaaDrawnPoses = motion.get("_drawn")
	for i in skin.get_bind_count():
		var named := skin.get_bind_name(i)
		var bone := body.skeleton.find_bone(named) if named != &"" else skin.get_bind_bone(i)
		var at := body.skeleton.get_bone_global_rest(bone).origin
		if bone in used:
			most = maxf(most, (seen.pose(bone) * body.skeleton.get_bone_global_rest(bone).affine_inverse() * at).distance_to(RenderingServer.skeleton_bone_get_transform(drawn, i) * at) * 1000.0)
	return most


## Where its guides are, how deep (mm) the free part of any is in what it lies on, and how many points lie against it.
func _found(motion: Node) -> Array:
	var device := RenderingServer.get_rendering_device()
	var gpu: Dictionary = motion.get("_gpu")
	var places := device.buffer_get_data(gpu.places).to_float32_array()
	var skin := device.buffer_get_data(gpu.samples).to_float32_array()
	var nearest := device.buffer_get_data(gpu.nearest).to_int32_array()
	var held := device.buffer_get_data(gpu.laid).to_float32_array()
	var deep := 0.0
	var touched := 0
	for p in places.size() / 4:
		if held[4 * p + 3] > 0.0:
			continue
		var at := Vector3(places[4 * p], places[4 * p + 1], places[4 * p + 2])
		var off := 0.0
		var all := 0.0
		var close := INF
		var first := Vector3.ZERO
		for k in 4:
			var s := 16 * nearest[4 * p + k]
			var to := at - Vector3(skin[s], skin[s + 1], skin[s + 2])
			var normal := Vector3(skin[s + 4], skin[s + 5], skin[s + 6])
			first = normal if k == 0 else first
			if normal.dot(first) > 0.2:  # not the other side of an ear or an arm
				off += to.dot(normal) / (to.length_squared() + 1e-5)
				all += 1.0 / (to.length_squared() + 1e-5)
			close = minf(close, to.length())
		if close < 0.02:
			deep = maxf(deep, -off / all * 1000.0)
			touched += int(off / all < 0.01)
	return [places, deep, touched]
