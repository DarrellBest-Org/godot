extends SceneTree
## Moves a small curtain of hair in front of a ball for tests/test_hair_motion.py to measure:
##
##     godot --path game --script res://addons/aaa_character/hair_motion_check.gd -- <groom> [<another> <one without guides> <one with the guides of another>]
##
## The groom hangs from y = 0 with its guides beside it, on a head a tenth larger than it was combed for. Prints "BUILD HAIR MOTION {json}": millimetres unless it says
## something else. With other grooms it says how it fares when the hair gets those one after the other. The time between frames is given, not measured, so a run can be compared with the next.

const STEP := 1.0 / 60.0
const BALL := Vector3(0.0, -0.15, 0.08)
const ROUND := 0.05
const SIZE := 1.1

var _hair: AaaHair
var _motion: AaaHairMotion
var _stand: Node3D
var _asked := []
var _inside: Array[SubViewport] = []  # what is seen from the middle of the ball, all round


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	AaaHair.at_once = true
	var args := OS.get_cmdline_user_args()
	if args.size() not in [1, 4]:
		push_error("usage: hair_motion_check.gd -- <groom>")
		quit(1)
		return
	var camera := Camera3D.new()
	camera.position = Vector3(0.0, -0.1, 1.0)
	root.add_child(camera)
	var ball := MeshInstance3D.new()
	var shape := SphereMesh.new()
	shape.radius = ROUND
	shape.height = 2.0 * ROUND
	ball.mesh = shape
	ball.position = BALL
	ball.layers = 2
	root.add_child(ball)
	_stand = Node3D.new()
	root.add_child(_stand)
	_hair = AaaHair.new()
	_hair.groom = args[0]
	_hair.scale = Vector3.ONE * SIZE
	_stand.add_child(_hair)
	if RenderingServer.get_rendering_device() == null:
		await _without_device()
		return
	if args.size() == 4:
		print("BUILD HAIR MOTION ", JSON.stringify(await _changed(args, ball)))
		quit(0)
		return
	var report := {}
	var first := await _swing(ball)
	report.merge(first[0])
	var second := await _swing(ball)
	report["same"] = first[1] == second[1]
	report["finest"] = _asked.duplicate()

	_motion.wind = Vector3(5.0, 0.0, 0.0)
	await _frames(90)
	report["wind"] = _tips(_places()).x * 1000.0
	report["drawn"] = _drawn()
	_motion.wind = Vector3.ZERO
	await _frames(180)
	# Put somewhere else in one frame, it hangs there as it did here.
	var before := _tips(_places())
	_stand.position.x += 5.0
	await _frames(1)
	report["jump"] = before.distance_to(_tips(_places())) * 1000.0
	_stand.position.x -= 5.0
	await _frames(1)

	var material := _hair.material_override as ShaderMaterial
	report["near"] = [material.get_shader_parameter("guided"), material.get_shader_parameter("guide_share")]
	camera.position.z = 0.85 * _motion.far
	await _frames(2)
	report["half"] = [material.get_shader_parameter("guided"), material.get_shader_parameter("guide_share")]
	camera.position.z = 1.1 * _motion.far
	await _frames(2)
	report["far"] = [material.get_shader_parameter("guided")]
	camera.position.z = 1.0
	await _frames(2)
	report["back"] = [material.get_shader_parameter("guided")]
	report["seldom"] = []
	for away: float in [0.9, 1.5, 2.5]:
		camera.position.z = away * _motion.seldom
		report["seldom"].append(await _moves(30))
	camera.position.z = 1.0
	await _frames(2)
	report["time_budget"] = await _time_budget(camera)
	report["levels"] = _levels()
	report["edge"] = await _edge(camera)
	report["led"] = [_led()]
	for share: float in [1.0, 0.1]:  # a game goes close up, and away again
		_hair.density = share
		await _frames(1)
		report["led"].append(_led())
	report["beside"] = await _beside()
	report["shaped"] = _shaped(ball)
	report["corner"] = await _corner()
	report["turned_neck"] = await _turned_neck()
	_motion.queue_free()
	await _frames(2)
	report["gone"] = [material.get_shader_parameter("guided")]
	print("BUILD HAIR MOTION ", JSON.stringify(report))
	quit(0)


## The hair gets other grooms while it moves: for each how many guides move it, how many strands are built and how many of
## those no guide leads, and whether it moves. Then how it looks beside one that had that groom from the start.
func _changed(args: PackedStringArray, ball: MeshInstance3D) -> Dictionary:
	var out := {"steps": [], "looks": []}
	root.get_camera_3d().position.z = 0.4
	var add := func() -> void:
		_motion = AaaHairMotion.new()
		_motion.body = [ball]
		_motion.at_once = true
		_hair.add_child(_motion)
		_motion.set_process(false)
	add.call()
	await _frames(3)
	for step: Array in [[0, 0.25], [0, 1.0], [0, 0.25], [1, 0.25], [2, 0.25], [0, 0.25], [3, 0.25], [1, 0.25], [1, 1.0]]:
		if _hair.groom != args[step[0]]:
			_hair.groom = args[step[0]]
		if _hair.density != step[1]:
			_hair.density = step[1]
		await _frames(3)
		out.steps.append(_leads())
		if step == [1, 0.25]:
			_motion.settle()
			await _frames(3)
			out.looks.append(root.get_texture().get_image())
	_hair.density = 0.25
	_hair.groom = args[0]
	_motion.free()
	_hair.groom = args[1]
	add.call()
	await _frames(6)
	var fresh := root.get_texture().get_image()
	_hair.visible = false
	await _frames(2)
	var none := root.get_texture().get_image()
	out.looks = out.looks.map(func(one: Image) -> float: return _apart(one, fresh))
	out["seen"] = _apart(none, fresh)
	# Back and forth faster than it is known what each lies on, and gone in the middle of that.
	_hair.visible = true
	AaaHair.at_once = false
	_motion.at_once = false
	_motion.set_process(true)
	for i in 24:
		_hair.groom = args[[0, 1, 2][i % 3]]
		await _frames(1 + i % 3)
	_hair.groom = args[1]
	var tries := 0
	var there := func() -> bool:  # the hair from before stays, and moves, until then
		return _hair.drawn == args[1] and not _hair.is_building() and (_hair.material_override as ShaderMaterial).get_shader_parameter("guided") == true
	while not there.call() and tries < 600:
		await _frames(1)
		tries += 1
	await _frames(3)
	out["fast"] = _leads()
	out["ending"] = AaaAside.going()
	_hair.groom = args[0]
	await _frames(1)
	_motion.free()
	await _frames(2)
	return out


func _leads() -> Array:
	var guided: bool = (_hair.material_override as ShaderMaterial).get_shader_parameter("guided") == true
	var strands: int = _hair.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX].size() / (2 * _hair.points)
	if not guided:
		return [0, strands, 0, false]
	var shares: Image = (_hair.material_override.get_shader_parameter("guide_shares") as ImageTexture).get_image()
	var without := 0
	for i in strands:
		var of := shares.get_pixel(i % shares.get_width(), i / shares.get_width())
		without += int(fmod(of.r, 1.0) + fmod(of.g, 1.0) + fmod(of.b, 1.0) < 0.5)
	return [_places().size() / int(_motion.get("_points")), strands, without, true]


## The share of pixels in which two pictures differ.
static func _apart(a: Image, b: Image) -> float:
	var out := 0
	for y in a.get_height():
		for x in a.get_width():
			out += int(absf(a.get_pixel(x, y).get_luminance() - b.get_pixel(x, y).get_luminance()) > 0.02)
	return out / float(a.get_width() * a.get_height())


## As in the Compatibility renderer: it hangs as it was combed, whatever is asked of it.
func _without_device() -> void:
	_motion = AaaHairMotion.new()
	_hair.add_child(_motion)
	_motion.wind = Vector3(5.0, 0.0, 0.0)
	for i in 5:
		_motion.refresh()
		_motion.active = i % 2 == 0
		await process_frame
	var guided: Variant = (_hair.material_override as ShaderMaterial).get_shader_parameter("guided")
	print("BUILD HAIR MOTION ", JSON.stringify({"device": false, "drawn": _hair.mesh != null, "guided": guided == true}))
	quit(0)


## Shakes the hair against the ball and lets it come to rest. Gives what it measured, and every place on the way.
func _swing(ball: MeshInstance3D) -> Array:
	if is_instance_valid(_motion):
		_motion.free()
	_motion = AaaHairMotion.new()
	_motion.body = [ball]
	_asked.clear()
	_motion.finest = _asked.append
	_motion.at_once = true
	_hair.add_child(_motion)
	_motion.set_process(false)
	await _frames(30)
	var rest := _places()
	var combed := PackedVector3Array()
	var numbers: PackedFloat32Array = _motion.get("_combed").to_float32_array()
	for i in rest.size():
		combed.append(SIZE * Vector3(numbers[4 * i], numbers[4 * i + 1], numbers[4 * i + 2]))
	var all := PackedVector3Array()
	var out := {"rest": _furthest(rest, combed), "swing": 0.0, "stretch": 0.0, "inside": 0.0, "touched": 0, "strands_in": [0, 0], "drawn_in": [0, 0]}
	for i in 120:
		_stand.position.z = 0.1 * sin(TAU * i * STEP)
		await _frames(1)
		var now := _places()
		all.append_array(now)
		out.swing = maxf(out.swing, _furthest(now, combed))
		if i % 2 == 0:
			for with in 2:
				out.strands_in[with] += _strands_in(with == 1)
				out.drawn_in[with] += await _drawn_in(with == 1)
		for p in now.size():
			var off := (now[p] + _stand.position).distance_to(BALL) - ROUND
			out.inside = maxf(out.inside, -off * 1000.0)
			out.touched += int(off < 0.008)
			if p % int(_motion.get("_points")) > 0:
				var long := combed[p].distance_to(combed[p - 1])
				out.stretch = maxf(out.stretch, absf(now[p].distance_to(now[p - 1]) / long - 1.0))
	_stand.position.z = 0.0
	await _frames(240)
	out["stops"] = _furthest(_places(), rest)
	return [out, all]


## How deep it gets into either side of a corner, as where a collar stands on a neck, when it is shaken into that: a wall behind it
## and a ledge under its ends. And how often it touches them.
func _corner() -> Array:
	const WALL := -0.03
	const LEDGE := -0.28  # just under them
	var sides: Array[MeshInstance3D] = []
	for way: Vector3 in [Vector3.BACK, Vector3.UP]:
		var side := MeshInstance3D.new()
		var shape := PlaneMesh.new()
		shape.size = Vector2(0.4, 0.08 if way == Vector3.UP else 0.3)
		shape.subdivide_width = 39
		shape.subdivide_depth = 7 if way == Vector3.UP else 29
		side.mesh = shape
		side.basis = Basis(Quaternion(Vector3.UP, way))
		side.position = Vector3(0.0, LEDGE, WALL + 0.04) if way == Vector3.UP else Vector3(0.0, LEDGE + 0.12, WALL)
		root.add_child(side)
		sides.append(side)
	_motion.free()
	_motion = AaaHairMotion.new()
	_motion.body = sides
	_motion.at_once = true
	_hair.add_child(_motion)
	_motion.set_process(false)
	await _frames(30)
	var out := [0.0, 0]
	for i in 240:
		_stand.position.z = -0.015 * sin(2.0 * TAU * i * STEP)
		_stand.position.y = -0.05 * absf(sin(TAU * i * STEP))
		await _frames(1)
		var now := _places()
		for p in now.size():
			var at := now[p] + _stand.position
			if p % int(_motion.get("_points")) < 4 or absf(at.x) > 0.15:
				continue
			var off := minf(at.z - WALL, at.y - LEDGE)
			if at.z < WALL + 0.02 and at.y < LEDGE + 0.02:
				out[0] = maxf(out[0], -off * 1000.0)
				out[1] += 1
	_stand.position = Vector3.ZERO
	for side in sides:
		side.free()
	return out


## Hair that was combed close beside a head, where the neck under it then turns up and into the place it was combed to: how
## deep (millimetres) that leaves it in the neck, and how many points were looked at. The head stays closer to them than the
## neck.
func _turned_neck() -> Array:
	const HEAD := -0.0025
	const NECK := 0.003
	const EDGE := -0.15  # where the one goes over into the other
	const UP := 0.03
	var head := AaaHead.new()
	root.add_child(head)
	var sides: Array[MeshInstance3D] = []
	for of: Node in [head, root]:
		var side := MeshInstance3D.new()
		var shape := PlaneMesh.new()
		shape.size = Vector2(0.4, 0.2)
		shape.subdivide_width = 79
		shape.subdivide_depth = 39
		side.mesh = shape
		side.basis = Basis(Quaternion(Vector3.UP, Vector3.BACK))
		side.position = Vector3(0.0, EDGE + (0.1 if of == head else -0.1), HEAD)
		of.add_child(side)
		sides.append(side)
	_motion.free()
	_motion = AaaHairMotion.new()
	_motion.body = sides
	_motion.head = head
	_motion.at_once = true
	_hair.add_child(_motion)
	_motion.set_process(false)
	await _frames(30)
	var combed := _places()
	for i in 20:
		sides[1].position = Vector3(0.0, EDGE - 0.1 + UP * (i + 1) / 20.0, lerpf(HEAD, NECK, (i + 1) / 20.0))
		await _frames(1)
	await _frames(30)
	var out := [0.0, 0]
	var now := _places()
	for p in now.size():
		var at := combed[p]
		if at.y > EDGE + UP - 0.008 or at.y < EDGE + 0.008 or at.z < HEAD + 0.001 or at.z > 0.0 or absf(at.x) > 0.15:
			continue
		out[0] = maxf(out[0], 1000.0 * (NECK - now[p].z))
		out[1] += 1
	sides[1].free()
	head.free()
	return out


## LOD defers a draw, but must not discard a later individually capped frame's elapsed time.
func _time_budget(camera: Camera3D) -> Array:
	var was_processing := _motion.is_processing()
	_motion.set_process(false)
	var out := []
	for case: Array in [[1.5, [0.016, 0.040]], [2.5, [0.016, 0.016, 0.040]], [1.5, [0.016, 0.080]]]:
		camera.position.z = float(case[0]) * _motion.seldom
		_motion.set("_rested", 0)
		_motion.set("_delta", 0.0)
		var before: float = _motion.get("_time")
		var elapsed := []
		for delta: float in case[1]:
			_motion.set("_delta", float(_motion.get("_delta")) + delta)
			await RenderingServer.frame_post_draw
			elapsed.append(float(_motion.get("_time")) - before)
		out.append(elapsed)
	camera.position.z = 1.0
	_motion.set_process(was_processing)
	return out


## In how many of so many frames it moves, in a wind that is never still.
func _moves(count: int) -> int:
	_motion.wind = Vector3(5.0, 0.0, 0.0)
	_motion.gusts = 1.0
	var out := 0
	var was := _places()
	for i in count:
		_motion.set("_delta", float(_motion.get("_delta")) + STEP)
		await RenderingServer.frame_post_draw
		var now := _places()
		out += int(now != was)
		was = now
	_motion.wind = Vector3.ZERO
	return out


## For each level of detail: the size of a pixel in millimetres where it begins, the share of the strands that it has, and how
## many of those that it has not hair.gdshader would still draw there.
func _levels() -> Array:
	var material := _hair.material_override as ShaderMaterial
	var all := RenderingServer.mesh_get_surface(_hair.mesh.get_rid(), 0)
	var arrays := _hair.mesh.surface_get_arrays(0)
	var randoms: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV2]
	var few := absf((arrays[Mesh.ARRAY_TEX_UV] as PackedVector2Array)[0].x)
	var width: float = material.get_shader_parameter("width") if material.get_shader_parameter("width") != null else AaaHair.WIDTH
	var per := 2 * _hair.points
	var strands := randoms.size() / per
	var out := []
	for level: Dictionary in all.get("lods", []):
		var bytes: PackedByteArray = level.index_data
		var there := {}
		var size := 2 if randoms.size() <= 65536 else 4
		for i in bytes.size() / size:
			there[(bytes.decode_u16(2 * i) if size == 2 else bytes.decode_u32(4 * i)) / per] = true
		var pixel: float = level.edge_length * _hair.lod_bias
		var drawn := maxf(width * few, pixel * AaaHair.MIN_PIXELS)
		var share := maxf(width * few / drawn, minf(AaaHair.MIN_SHARE * few, 1.0))
		var missed := 0
		for s in strands:
			missed += int(not there.has(s) and randoms[s * per].x < share * AaaHair.FADE)
		out.append([pixel * 1000.0, float(there.size()) / strands, missed])
	return out


## At the edge of a very wide view, where a thing is much farther away than it is deep: for each level of detail, a little beyond
## where it begins, the share of the triangles that are still drawn, how much the picture differs from that with all of them, as a
## share of what the hair darkens, and how many pixels that is. First as it is, then for a game that wants coarser meshes, then with more
## pixels than are shown.
func _edge(camera: Camera3D) -> Array:
	var was := camera.transform
	var fov := camera.fov
	var full := 1e6
	camera.fov = 120.0
	camera.cull_mask = 1  # not the ball
	var size := (_hair.global_transform * _hair.custom_aabb).size.length()
	var middle: Vector3 = _hair.global_transform * _hair.custom_aabb.get_center()
	var all := RenderingServer.mesh_get_surface(_hair.mesh.get_rid(), 0)
	var out := []
	for how: Array in [[1.0, 1.0], [4.0, 1.0], [1.0, 1.5]]:
		root.mesh_lod_threshold = how[0]
		root.scaling_3d_scale = how[1]
		_hair.fit_levels()
		var fitted := _hair.lod_bias
		for level: Dictionary in all.get("lods", []):
			var pixel: float = level.edge_length * SIZE * fitted / how[0]
			# The engine goes by what is nearest of the box that it keeps round the hair.
			var far := 1.02 * pixel * root.size.y / (2.0 * tan(deg_to_rad(60.0))) + 0.5 * size
			camera.position = middle + Vector3(0.0, 0.0, far)
			camera.rotation = Vector3(0.0, deg_to_rad(60.0), 0.0)
			var seen := []
			for bias: float in [full, fitted]:
				_hair.lod_bias = bias
				for i in 3:
					await RenderingServer.frame_post_draw
				seen.append([_picture(), root.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_PRIMITIVES_IN_FRAME)])
			var whole: PackedByteArray = seen[0][0]
			var light: PackedByteArray = seen[1][0]
			var covers := 0
			var other := 0
			for i in whole.size():
				covers += absi(whole[i] - whole[0])
				other += absi(whole[i] - light[i])
			out.append([how[0], how[1], float(seen[1][1]) / seen[0][1], float(other) / maxi(covers, 1), covers / maxf(whole[0], 1.0)])
	root.mesh_lod_threshold = 1.0
	root.scaling_3d_scale = 1.0
	_hair.fit_levels()
	camera.transform = was
	camera.fov = fov
	camera.cull_mask = 0xFFFFF
	await _frames(2)
	return out


func _picture() -> PackedByteArray:
	var picture := root.get_texture().get_image()
	picture.convert(Image.FORMAT_L8)
	return picture.get_data()


## How far the strands that are built are rooted from the guide that they mostly go with: 19 of 20 are nearer.
func _led() -> float:
	var shares: Image = (_hair.material_override.get_shader_parameter("guide_shares") as ImageTexture).get_image()
	var places: PackedVector3Array = _hair.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var numbers: PackedFloat32Array = _motion.get("_combed").to_float32_array()
	var per: int = 4 * int(_motion.get("_points"))
	var out := []
	for strand in places.size() / (2 * _hair.points):
		var guide := int(shares.get_pixel(strand % shares.get_width(), strand / shares.get_width()).r) * per
		out.append(places[strand * 2 * _hair.points].distance_to(Vector3(numbers[guide], numbers[guide + 1], numbers[guide + 2])) * 1000.0)
	out.sort()
	return out[int(0.95 * out.size())]


## What it lies on, found on another thread: whether that is the same, whether the hair hung still and then moved, how much of
## the motion was seen in its first frame, and whether one that goes in the middle of it does no harm.
func _beside() -> Dictionary:
	var wanted: PackedByteArray = _motion.get("_skin")
	var ball: Array[MeshInstance3D] = _motion.body
	var material := _hair.material_override as ShaderMaterial
	_motion.free()
	for again in 2:
		_motion = AaaHairMotion.new()
		_motion.body = ball
		_hair.add_child(_motion)
		_motion.set_process(false)
		await _frames(1)
		if again == 0:
			_motion.free()
	var out := {"still": not material.get_shader_parameter("guided")}
	var tries := 0
	while not material.get_shader_parameter("guided") and tries < 600:
		await _frames(1)
		tries += 1
	out.first = material.get_shader_parameter("guide_share")
	out.same = _motion.get("_skin") == wanted
	await _frames(30)
	out.last = material.get_shader_parameter("guide_share")
	return out


## How far the points that stand for a body are off it, when a slider has moved it and clothes hide a part of it.
func _shaped(ball: MeshInstance3D) -> float:
	var arrays := ball.mesh.surface_get_arrays(0)
	var moved: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX].duplicate()
	for i in moved.size():
		moved[i].x += 0.03
	var shape := []
	shape.resize(Mesh.ARRAY_MAX)
	shape[Mesh.ARRAY_VERTEX] = moved
	shape[Mesh.ARRAY_NORMAL] = arrays[Mesh.ARRAY_NORMAL]
	shape[Mesh.ARRAY_TANGENT] = arrays[Mesh.ARRAY_TANGENT]
	var most := 0.0
	for mode: Mesh.BlendShapeMode in [Mesh.BLEND_SHAPE_MODE_NORMALIZED, Mesh.BLEND_SHAPE_MODE_RELATIVE]:
		var mesh := ArrayMesh.new()
		mesh.add_blend_shape(&"wide")
		mesh.blend_shape_mode = mode
		if mode == Mesh.BLEND_SHAPE_MODE_RELATIVE:
			var by := PackedVector3Array()
			by.resize(moved.size())
			by.fill(Vector3(0.03, 0.0, 0.0))
			shape = shape.duplicate()
			shape[Mesh.ARRAY_VERTEX] = by
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [shape])
		var hidden := PackedByteArray()
		hidden.resize(moved.size())
		hidden[0] = 1
		for whole in [true, false]:
			ball.mesh = mesh if whole else AaaWardrobe.trim(mesh, [hidden])
			ball.set("blend_shapes/wide", 1.0)
			_motion.call("_gather")
			var points: PackedFloat32Array = (_motion.get("_skin") as PackedByteArray).to_float32_array()
			if points.is_empty():
				return INF
			for i in range(0, points.size(), 16):
				var at := Vector3(points[i], points[i + 1], points[i + 2])
				most = maxf(most, absf(at.distance_to(ball.position + Vector3(0.03, 0.0, 0.0)) - ROUND) * 1000.0)
	return most


func _frames(count: int) -> void:
	for i in count:
		if is_instance_valid(_motion):
			_motion.set("_delta", STEP)
		await RenderingServer.frame_post_draw


func _places() -> PackedVector3Array:
	var gpu: Dictionary = _motion.get("_gpu")
	var numbers := RenderingServer.get_rendering_device().buffer_get_data(gpu.places).to_float32_array()
	var out := PackedVector3Array()
	for i in numbers.size() / 4:
		out.append(Vector3(numbers[4 * i], numbers[4 * i + 1], numbers[4 * i + 2]))
	return out


## How many points of the strands that are drawn lie more than half a millimetre in the ball, as hair.gdshader places them:
## with what their guides say of the skin under them, or without.
func _strands_in(with_ground: bool) -> int:
	var gpu: Dictionary = _motion.get("_gpu")
	var maps := []
	for map: String in ["turns", "shifts", "grounds"]:
		maps.append(RenderingServer.get_rendering_device().texture_get_data(gpu[map], 0).to_float32_array())
	var each := func(map: int, guide: int, at: float) -> Vector4:
		var i := mini(int(at), int(gpu.points) - 2)
		var k: int = 4 * (guide * int(gpu.points) + i)
		var from: PackedFloat32Array = maps[map]
		return Vector4(from[k], from[k + 1], from[k + 2], from[k + 3]).lerp(Vector4(from[k + 4], from[k + 5], from[k + 6], from[k + 7]), at - i)
	var shares: Image = (_hair.material_override.get_shader_parameter("guide_shares") as ImageTexture).get_image()
	var arrays := _hair.mesh.surface_get_arrays(0)
	var out := 0
	for v in range(0, arrays[Mesh.ARRAY_VERTEX].size(), 2):
		var strand := v / (2 * _hair.points)
		var of := shares.get_pixel(strand % shares.get_width(), strand / shares.get_width())
		var up := minf(0.001 * floorf(of.a) + 2.0 * fmod(of.a, 1.0) * arrays[Mesh.ARRAY_TEX_UV][v].y, 1.0) * (int(gpu.points) - 1)
		var place := Vector3.ZERO
		var ground := Vector4.ZERO
		var whole := 0.0
		for share: float in [of.r, of.g, of.b]:
			var turn: Vector4 = each.call(0, int(share), up)
			var shift: Vector4 = each.call(1, int(share), up)
			var much := fmod(share, 1.0)
			place += much * (Quaternion(turn.x, turn.y, turn.z, turn.w).normalized() * arrays[Mesh.ARRAY_VERTEX][v] + Vector3(shift.x, shift.y, shift.z))
			ground += much * each.call(2, int(share), up)
			whole += much
		place /= whole
		var way := Vector3(ground.x, ground.y, ground.z)
		if with_ground and way.length() > 1e-3:
			var deep := 0.001 + 0.004 * fmod(strand * 0.618034, 1.0) - (way.dot(place) - ground.w) / way.length()
			place += way.normalized() * maxf(deep, 0.0) * minf(way.length() / whole, 1.0)
		out += int((_hair.global_transform * place).distance_to(BALL) < ROUND - 0.0005)
	return out


## How many pixels show hair that is drawn more than a millimetre in the ball, by the shader itself: from the middle of it, where a
## shell just under its surface hides all other hair.
func _drawn_in(with_ground: bool) -> int:
	if _inside.is_empty():
		var shell := MeshInstance3D.new()
		var shape := SphereMesh.new()
		shape.radius = ROUND - 0.001
		shape.height = 2.0 * shape.radius
		var plain := StandardMaterial3D.new()
		plain.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		plain.cull_mode = BaseMaterial3D.CULL_DISABLED
		plain.albedo_color = Color.MAGENTA
		shape.material = plain
		shell.mesh = shape
		shell.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		shell.layers = 1 << 19  # only for these cameras
		shell.position = BALL
		root.add_child(shell)
		for way: Vector3 in [Vector3.LEFT, Vector3.RIGHT, Vector3.UP, Vector3.DOWN, Vector3.FORWARD, Vector3.BACK]:
			var view := SubViewport.new()
			view.size = Vector2i(128, 128)
			view.render_target_update_mode = SubViewport.UPDATE_DISABLED
			var eye := Camera3D.new()
			eye.fov = 90.0
			eye.near = 0.002
			eye.far = 1.0
			eye.cull_mask = 1 | 1 << 19
			view.add_child(eye)
			root.add_child(view)
			eye.look_at_from_position(BALL, BALL + way, Vector3.UP if way.y == 0.0 else Vector3.BACK)
			_inside.append(view)
	var material := _hair.material_override as ShaderMaterial
	var ground: Texture2D = material.get_shader_parameter("guide_grounds")
	if not with_ground:
		material.set_shader_parameter("guide_grounds", ImageTexture.create_from_image(Image.create_empty(1, 1, false, Image.FORMAT_RGBAF)))
	for view in _inside:
		view.render_target_update_mode = SubViewport.UPDATE_ONCE
	_motion.set("_delta", 0.0)  # it stays where it is
	await RenderingServer.frame_post_draw
	material.set_shader_parameter("guide_grounds", ground)
	var out := 0
	for view in _inside:
		var seen := view.get_texture().get_image()
		seen.convert(Image.FORMAT_RGB8)
		var bytes := seen.get_data()
		for i in range(0, bytes.size(), 3):
			out += int(bytes[i] < 200 or bytes[i + 1] > 55 or bytes[i + 2] < 200)
	return out


## How far the strands that a guide leads are drawn from it.
func _drawn() -> float:
	var gpu: Dictionary = _motion.get("_gpu")
	var turns := RenderingServer.get_rendering_device().texture_get_data(gpu.turns, 0).to_float32_array()
	var shifts := RenderingServer.get_rendering_device().texture_get_data(gpu.shifts, 0).to_float32_array()
	var numbers: PackedFloat32Array = _motion.get("_combed").to_float32_array()
	var out := PackedVector3Array()
	for i in range(0, numbers.size(), 4):
		var turn := Quaternion(turns[i], turns[i + 1], turns[i + 2], turns[i + 3]).normalized()
		out.append(SIZE * (turn * Vector3(numbers[i], numbers[i + 1], numbers[i + 2]) + Vector3(shifts[i], shifts[i + 1], shifts[i + 2])))
	return _furthest(out, _places())


func _tips(places: PackedVector3Array) -> Vector3:
	var points: int = _motion.get("_points")
	var sum := Vector3.ZERO
	for i in range(points - 1, places.size(), points):
		sum += places[i]
	return sum / (places.size() / points)


func _furthest(a: PackedVector3Array, b: PackedVector3Array) -> float:
	var most := 0.0
	for i in a.size():
		most = maxf(most, a[i].distance_to(b[i]))
	return most * 1000.0
