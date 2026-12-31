class_name AaaClothMotion
extends Node
## Makes a garment that sew.py made swing, blow and slide over the body. Add it as a child of the garment's mesh; `AaaBody.wear`
## does so by itself.
##
## A net of about a thousand points is moved on the graphics card (cloth_motion.glsl) and every vertex goes with the four
## it lies closest to. The net is in a file beside the garment, `<part>.net`. Cloth that hangs still is exactly as it was
## sewn. The same frames give the same motion, with `at_once`.

const SHADER := "res://addons/aaa_character/shaders/cloth_motion.glsl"
const GOES := 8  # points of the net that a vertex goes with at most
const MAGIC := "ACN2"
const BESIDE := 16  # neighbours of a point in the file
const POINT_BYTES := 16 + BESIDE * 4
const SPACING := 0.02  # metres between the points that stand for what is under it
const LONGEST := 0.05  # seconds: a frame that takes longer counts as this much
const WAIT := 250  # milliseconds that a body has to stay as it is before it is gone over again
const GROWS := 0.3  # seconds in which it begins to move, once it knows what it lies on
const JUMP := 1.0  # metres in one frame: who goes so far has been put there, and the cloth goes along
const MOST_BALLS := 128
const TRUNK := 1
const LEFT := 2
const RIGHT := 4
const SWINGS := 0.1  # metres that cloth leaves its place at most, unless it hangs from the hips
const SEARCHES := 12  # rounds of that for each search of the nearest skin
const TIGHT := 24  # times in a frame that cloth which does is drawn tight
const OVER := 16  # in the file, beside a slit: this side lies over the other
const SLIT := 256  # the number of the slit is counted in these
const ARM: Array[String] = ["Arm", "Hand", "Thumb", "Index", "Middle", "Ring", "Little"]  # in the names of an arm's bones
const NAMES: Array[String] = ["frame", "skins", "shapes", "amounts", "bones", "samples", "knots", "places", "others", "before", "speeds", "nearest", "moves", "balls", "blocks", "layers"]
const BLOCK := 16  # points for the body that the shader goes over or leaves out together

## The file with its net.
var net := ""
## What it is worn over: the skin first, and other clothes. Their hidden parts count too.
var body: Array[MeshInstance3D] = []
var skeleton: Skeleton3D
## Called with true before it goes over `body`, and with false after, for meshes that are lighter from afar.
var finest := Callable()
## What pushes it aside from outside, as hands do: for each the number of its bone, where it is from there, and how big.
var balls: Array = []
@export var active := true:
	set(value):
		active = value
		_again = true
		if not active:
			_show(false)
## Metres a second, in the world.
@export var wind := Vector3.ZERO
## How much the wind swirls: 0 not at all.
@export_range(0.0, 2.0, 0.01) var gusts := 0.6
## How firmly it is drawn to where the body carries it. 0 lets it hang by its threads alone.
@export_range(0.0, 10.0, 0.01) var stiffness := 1.0
## How firmly its folds open.
@export_range(0.0, 1.0, 0.01) var bend := 0.3
## How soon it stops swinging.
@export_range(0.0, 30.0, 0.01) var damping := 1.0
## How much it drags over the body.
@export_range(0.0, 1.0, 0.01) var friction := 0.2
## Steps a second, at least.
@export_range(60, 960, 10) var rate := 240
## Times in each step that the threads are brought back to their length: an even number.
@export_range(2, 40, 2) var rounds := 16
## Metres that it stays off the body, where it did not lie closer when it was sewn.
@export_range(0.0, 0.03, 0.001) var gap := 0.01
## Metres from the camera, with a field of view of 75 degrees, at which it stops moving. 0 for never.
@export_range(0.0, 100.0, 0.5) var far := 15.0
## Goes over the body at once and not on another thread, some tenths of a second in which the game stands still: for films and
## tests, which have to be the same each time.
@export var at_once := false

var _mesh: MeshInstance3D
var _points := 0
var _vertices: PackedInt32Array  # the garment's vertex of each point
var _touches: PackedInt32Array
var _knots: PackedByteArray
var _hangs := false
var _layers := PackedInt32Array([0])  # for each side of each slit the points of the other
var _shares: ImageTexture
var _moves := Texture2DRD.new()
var _skins: PackedByteArray
var _deltas: PackedByteArray
var _samples := 0
var _shape_names: PackedStringArray  # those that a joint moves
var _shape_numbers := {}  # by name: which of the garment's or the skin's shapes says how much, and in which mesh
var _drawn: AaaDrawnPoses
var _bones: Array[int] = []
var _was: Array[Transform3D] = []
var _amounts_was: PackedFloat32Array
var _origin_was: Vector3
var _balls_was := PackedVector3Array()
var _time := 0.0
var _delta := 0.0
var _again := true
var _stale := true
var _search: Search  # going on
var _found := false
var _grown := 1.0  # it goes over from what the body alone does into motion
var _changed := 0
var _gravity := Vector3.DOWN * 9.81
# On the render thread
var _rd: RenderingDevice
var _gpu := {}


func _ready() -> void:
	_mesh = get_parent() as MeshInstance3D
	if _mesh == null or skeleton == null:
		push_error("AaaClothMotion: its parent must be a garment's mesh, and it needs the skeleton")
		return
	_gravity = ProjectSettings.get_setting("physics/3d/default_gravity_vector") * ProjectSettings.get_setting("physics/3d/default_gravity")
	if not _read():
		return
	_rd = RenderingServer.get_rendering_device()
	if _rd == null:  # the Compatibility renderer, or no picture at all: it goes with the body alone
		return
	_mesh.extra_cull_margin = maxf(_mesh.extra_cull_margin, 0.15)
	_drawn = AaaDrawnPoses.new(skeleton)
	RenderingServer.frame_pre_draw.connect(_send)


func _exit_tree() -> void:
	if RenderingServer.frame_pre_draw.is_connected(_send):
		RenderingServer.frame_pre_draw.disconnect(_send)
	if _search != null and _search.task != -1:
		_search.stop = true
		while not WorkerThreadPool.is_task_completed(_search.task):
			RenderingServer.force_sync()  # it may be waiting for a mesh, which this thread has to hand over
		WorkerThreadPool.wait_for_task_completion(_search.task)
	_search = null
	_found = false
	_stale = true
	_show(false)
	_moves.texture_rd_rid = RID()
	if _rd != null:
		RenderingServer.call_on_render_thread(_free.bind(_rd, _gpu))
		_gpu = {}


func _process(delta: float) -> void:
	_delta += delta


## Puts the cloth back where the body carries it at the next frame: after a cut in a film, or a jump to somewhere else.
func settle() -> void:
	_again = true


## Has to be called when the body's shape or what is worn under it has changed. `AaaBody` does it.
func refresh() -> void:
	_stale = true
	_changed = Time.get_ticks_msec()


func _read() -> bool:
	var file := FileAccess.open(net, FileAccess.READ)
	if file == null:
		return false
	if file.get_buffer(4).get_string_from_ascii() != MAGIC:
		push_error("AaaClothMotion: %s holds no net" % net)
		return false
	var points := file.get_32()
	var vertices := file.get_32()
	if file.get_length() != 12 + points * POINT_BYTES + vertices * GOES * 4:
		push_error("AaaClothMotion: %s is damaged" % net)
		return false
	var knots := StreamPeerBuffer.new()
	var sides := {}  # of slits: their points
	var on := PackedInt32Array()
	for i in points:
		_vertices.append(file.get_32())
		var loose := file.get_float()
		var off := file.get_float()
		_hangs = _hangs or loose > SWINGS + 0.001
		var touches := file.get_32()
		_touches.append(touches & (TRUNK | LEFT | RIGHT))
		on.append(touches - _touches[i])
		if on[i] > 0:
			sides.get_or_add(on[i], PackedInt32Array()).append(i)
		knots.put_data(file.get_buffer(BESIDE * 4))
		knots.put_float(loose)
		knots.put_float(off)
		knots.put_u32(_touches[i])
		knots.put_u32(0)
	_knots = knots.data_array
	_layers.clear()
	for side: int in sides:
		var other: PackedInt32Array = sides.get(side ^ (OVER | 2 * OVER), PackedInt32Array())
		for i: int in sides[side]:  # where the others begin, how many there are, and whether it lies over them
			_knots.encode_u32((i + 1) * (_knots.size() / points) - 4, _layers.size() | mini(other.size(), 0x1fff) << 14 | int(side & OVER > 0) << 31)
		_layers.append_array(other)
	if _layers.is_empty():
		_layers.append(0)
	var wide := 2048
	var rows := ceili(vertices * GOES / 4.0 / wide)
	var shares := file.get_buffer(vertices * GOES * 4)
	shares.resize(wide * rows * 16)
	_shares = ImageTexture.create_from_image(Image.create_from_data(wide, rows, false, Image.FORMAT_RGBAF, shares))
	_points = points
	return true


func _show(on: bool) -> void:
	if _mesh == null:
		return
	for i in _mesh.get_surface_override_material_count():
		var material := _mesh.get_surface_override_material(i) as ShaderMaterial
		if material == null:
			continue
		material.set_shader_parameter("netted", on)
		material.set_shader_parameter("net_shares", _shares if on else null)
		material.set_shader_parameter("net_moves", _moves if on else null)


## How much of it is seen from here: 1 near, 0 from `far` on.
func _seen() -> float:
	var camera := get_viewport().get_camera_3d()
	if camera == null or far <= 0.0:
		return 1.0
	return smoothstep(far, 0.7 * far, camera.global_position.distance_to(_mesh.global_position) * tan(deg_to_rad(camera.fov * 0.5)) / tan(deg_to_rad(37.5)))


## Which part of a person a bone belongs to: TRUNK, LEFT or RIGHT for an arm down to its fingers.
static func part_of(bone: String) -> int:
	if ARM.any(func(part: String) -> bool: return part in bone):
		return LEFT if bone.begins_with("Left") else RIGHT
	return TRUNK


static func _names(mesh: MeshInstance3D) -> PackedStringArray:
	var out := PackedStringArray()  # a TrimmedMesh does not say them itself
	for property in mesh.get_property_list():
		if property.name.begins_with("blend_shapes/"):
			out.append(property.name.trim_prefix("blend_shapes/"))
	return out


## What is gone over on another thread, so that no frame waits for it: copies, and nothing of the scene but the meshes.
class Search:
	var meshes: Array[Dictionary] = []  # the garment first
	var bones: Array[int] = []
	var points := 0
	var vertices: PackedInt32Array
	var touches: PackedInt32Array
	var fits := true  # whether the net is of this garment
	var samples := 0
	var skins: PackedByteArray
	var deltas: PackedByteArray
	var shape_names: PackedStringArray
	var stop := false
	var task := -1


## Goes over the garment and what is under it for the points that stand for them, in the shape that they are built in.
func _gather() -> void:
	var search := _collect()
	_sift(search)
	_take(search)


## What it needs of the scene. The meshes are read where they are sifted: to unpack their shapes takes longer than the rest.
func _collect() -> Search:
	_stale = false
	var search := Search.new()
	search.points = _points
	search.vertices = _vertices
	search.touches = _touches
	var slots := {}
	if finest.is_valid():
		finest.call(true)
	for mesh: MeshInstance3D in [_mesh] + body:
		if not is_instance_valid(mesh) or mesh.mesh == null or mesh.skin == null:
			continue
		var bound: Array[int] = []
		var sides: Array[int] = []
		for i in mesh.skin.get_bind_count():
			var named := String(mesh.skin.get_bind_name(i))
			var bone := skeleton.find_bone(named) if named != "" else mesh.skin.get_bind_bone(i)
			named = skeleton.get_bone_name(bone)
			if not slots.has(bone):
				slots[bone] = search.bones.size()
				search.bones.append(bone)
			bound.append(slots[bone])
			sides.append(part_of(named))
		var names := _names(mesh)
		var fixed := {}
		var driven: Array[int] = []
		for i in names.size():
			if names[i].begins_with("left_") or names[i].begins_with("right_"):
				driven.append(i)
			elif mesh.get_blend_shape_value(i) != 0.0:
				fixed[i] = mesh.get_blend_shape_value(i)
		var source: Variant = mesh.mesh if mesh.mesh is ArrayMesh else mesh.mesh.get(&"source")  # a TrimmedMesh has one
		search.meshes.append({
			"on": mesh, "mesh": mesh.mesh, "bound": bound, "sides": sides, "names": names, "fixed": fixed, "driven": driven,
			"relative": source is ArrayMesh and source.blend_shape_mode == Mesh.BLEND_SHAPE_MODE_RELATIVE,
		})
	if finest.is_valid():
		finest.call(false)
	return search


## Goes by what was found from now on.
func _take(search: Search) -> void:
	if not search.fits:
		push_error("AaaClothMotion: %s is not the net of %s" % [net, _mesh.name])
		_points = 0
		return
	_bones = search.bones
	_samples = search.samples
	_skins = search.skins
	_deltas = search.deltas
	_shape_names = search.shape_names
	_shape_numbers.clear()
	for mesh in search.meshes:
		for i: int in mesh.names.size():
			if mesh.names[i] in _shape_names and not _shape_numbers.has(mesh.names[i]):
				_shape_numbers[mesh.names[i]] = [mesh.on, i, mesh.mesh]


static func _sift(search: Search) -> void:
	var found := []  # [place, normal, what it is, bones, weights, {shape: how far}]
	found.resize(search.points)
	var wanted := {}
	for i in search.points:
		wanted[search.vertices[i]] = i
	_go_over(search, search.meshes[0], wanted, func(number: int, one: Array) -> void:
		one[2] = search.touches[wanted[number]]
		found[wanted[number]] = one)
	if search.stop:
		return
	search.fits = not null in found
	if not search.fits:
		return
	var room := AABB(found[0][0], Vector3.ZERO)
	for one: Array in found:
		room = room.expand(one[0])
	room = room.grow(0.15)
	var cells := {}
	for mesh in search.meshes.slice(1):
		_go_over(search, mesh, {}, func(_number: int, one: Array) -> void:
			if not room.has_point(one[0]):
				return
			var at := Vector3i((one[0] / SPACING).floor())
			var cell := Vector4i(at.x, at.y, at.z, one[2])
			# Of two in one place the outer one counts.
			if not cells.has(cell) or (cells[cell][0] as Vector3).dot(cells[cell][1]) < (one[0] as Vector3).dot(cells[cell][1]) - 0.002:
				cells[cell] = one, room)
	if search.stop:
		return
	var kept := cells.keys().filter(func(cell: Vector4i) -> bool: return not _covered(cells, cell, cells[cell]))
	for what: int in [TRUNK, LEFT, RIGHT]:  # cloth that does not touch arms has no use for theirs
		var some := kept.filter(func(cell: Vector4i) -> bool: return cell.w == what)
		var at := PackedVector3Array(some.map(func(cell: Vector4i) -> Vector3: return cells[cell][0]))
		for i in AaaHairMotion.together(at):
			found.append(cells[some[i]])
	search.samples = found.size() - search.points
	var used := {}
	for one: Array in found:
		used.merge(one[5])
	search.shape_names = PackedStringArray(used.keys())
	var skins := StreamPeerBuffer.new()
	var deltas := StreamPeerBuffer.new()
	for one: Array in found:
		_put4(skins, one[0], one[2])
		_put4(skins, one[1], 0.0)
		for k in 4:
			skins.put_u32(one[3][k])
		for k in 4:
			skins.put_float(one[4][k])
		for named in search.shape_names:
			_put4(deltas, one[5].get(named, Vector3.ZERO), 0.0)
	search.skins = skins.data_array
	search.deltas = deltas.data_array
	if search.deltas.is_empty():
		search.deltas.resize(16)


## Whether something else is worn just over this, or this is the inside of a hem.
static func _covered(cells: Dictionary, cell: Vector4i, one: Array) -> bool:
	var with := 0
	for x in range(-1, 2):
		for y in range(-1, 2):
			for z in range(-1, 2):
				var other: Variant = cells.get(cell + Vector4i(x, y, z, 0))
				if other == null or is_same(other, one):
					continue
				var alike := (other[1] as Vector3).dot(one[1])
				with += int(alike > 0.3) - int(alike < -0.3)
				if alike > 0.7:
					var to: Vector3 = other[0] - one[0]
					var up := to.dot(one[1])
					if up > 0.003 and up > 0.75 * to.length():
						return true
	return with < 0


## Calls `take` with the number and what is known of each vertex of a mesh, its hidden ones too. Without `room` it goes over
## the garment, whose numbers are those that sew.py gave, and only the `wanted` ones count.
static func _go_over(search: Search, mesh: Dictionary, wanted: Dictionary, take: Callable, room := AABB()) -> void:
	var from: Mesh = mesh.mesh
	var relative: bool = mesh.relative
	var bound: Array[int] = mesh.bound
	var sides: Array[int] = mesh.sides
	var arrays := from.surface_get_arrays(0)  # the skin's second surface is a head
	var places: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
	var held: PackedInt32Array = arrays[Mesh.ARRAY_BONES]
	var weights: PackedFloat32Array = arrays[Mesh.ARRAY_WEIGHTS]
	var numbers: Variant = arrays[Mesh.ARRAY_TEX_UV2]
	var per := held.size() / places.size()
	var fixed := []
	var driven := {}
	if not mesh.fixed.is_empty() or not mesh.driven.is_empty():
		var shapes := from.surface_get_blend_shape_arrays(0)
		for i: int in mesh.driven:
			driven[mesh.names[i]] = shapes[i][Mesh.ARRAY_VERTEX]
		for i: int in mesh.fixed:
			fixed.append([mesh.fixed[i], shapes[i][Mesh.ARRAY_VERTEX]])
	var full := {}
	for v in places.size():
		if search.stop:
			return
		var number := v
		if room.size == Vector3.ZERO:
			number = roundi(numbers[v].x * 256.0) + roundi(numbers[v].y * 256.0) * 256
			if not wanted.has(number):
				continue
		else:  # one of each place is enough
			if not room.has_point(places[v]):
				continue
			var cell := Vector3i((places[v] / (0.5 * SPACING)).floor())
			if full.has(cell):
				continue
			full[cell] = true
		var place := places[v]
		for shape: Array in fixed:
			place += shape[0] * (shape[1][v] if relative else shape[1][v] - places[v])
		var all := []
		for k in per:
			all.append([weights[v * per + k], held[v * per + k]])
		all.sort_custom(func(a: Array, b: Array) -> bool: return a[0] > b[0])
		var whole := maxf(all[0][0] + all[1][0] + all[2][0] + all[3][0], 1e-6)
		var moves := {}
		for named: String in driven:
			var by: Vector3 = driven[named][v] if relative else driven[named][v] - places[v]
			if by.length_squared() > 1e-8:
				moves[named] = by
		take.call(number, [place, normals[v], sides[all[0][1]],
			range(4).map(func(k: int) -> int: return bound[all[k][1]]),
			range(4).map(func(k: int) -> float: return all[k][0] / whole), moves])


func _send() -> void:
	if not active or _points == 0 or not _mesh.is_visible_in_tree():
		_again = true
		return
	var share := _seen()
	if share <= 0.0:
		if not _again:
			_show(false)
		_again = true
		return
	# While somebody drags a slider it goes by the body as it was.
	if _stale and _search == null and (not _found or Time.get_ticks_msec() - _changed > WAIT):
		_search = _collect()
		if not at_once:
			_search.task = WorkerThreadPool.add_task(_sift.bind(_search), false, "AaaClothMotion")
	var begin := false
	if _search != null and (_search.task == -1 or WorkerThreadPool.is_task_completed(_search.task)):
		if _search.task == -1:
			_sift(_search)
		else:
			WorkerThreadPool.wait_for_task_completion(_search.task)
		_take(_search)
		_search = null
		if _points == 0:
			_show(false)
			return
		if not _found and not at_once:
			_grown = 0.0
		_found = true
		_again = true
		begin = true
	if not _found:  # it goes with the body alone until then
		_delta = 0.0
		return
	_grown = minf(_grown + _delta / GROWS, 1.0)
	share *= smoothstep(0.0, 1.0, _grown)
	var origin := skeleton.global_position
	var now: Array[Transform3D] = []
	for bone in _bones:
		now.append(skeleton.global_transform * _drawn.pose(bone) * skeleton.get_bone_global_rest(bone).affine_inverse())
	var amounts := PackedFloat32Array()
	for named in _shape_names:
		var from: Array = _shape_numbers[named]
		if not is_instance_valid(from[0]):
			amounts.append(0.0)
			continue
		var on: MeshInstance3D = from[0]
		if on.mesh != from[2]:  # a lighter one has other numbers
			from[1] = on.find_blend_shape_by_name(named)
			from[2] = on.mesh
		amounts.append(on.get_blend_shape_value(from[1]) if from[1] >= 0 else 0.0)
	var held := PackedVector3Array()
	for ball: Array in balls:
		held.append(skeleton.global_transform * (_drawn.pose(ball[0]) * (ball[1] as Vector3)))
	var delta := minf(_delta, LONGEST)
	_delta = 0.0
	if not _again and origin.distance_to(_origin_was) > JUMP:
		for i in _was.size():
			_was[i].origin += origin - _origin_was
		for i in _balls_was.size():
			_balls_was[i] += origin - _origin_was
		_origin_was = origin
	if _again or _was.size() != now.size():
		_was = now.duplicate()
		_amounts_was = amounts
		_origin_was = origin
	if _again or _balls_was.size() != held.size():
		_balls_was = held
	if delta <= 0.0 and not _again:
		return
	delta = maxf(delta, 1e-4)
	_time += delta
	var steps := maxi(ceili(delta * rate - 1e-3), 1)
	var frame := StreamPeerBuffer.new()
	_put(frame, Transform3D(_mesh.global_basis, Vector3.ZERO))
	_put4(frame, origin - _origin_was, delta)
	_put4(frame, _gravity, 2.0 * damping)
	_put4(frame, wind, gusts)
	for number: float in [6.0 * stiffness, bend, friction, _time]:
		frame.put_float(number)
	for number: int in [_points, _samples, steps, _shape_names.size()]:
		frame.put_32(number)
	_put4(frame, Vector3(gap, now.size(), maxi(_bones.find(skeleton.find_bone("Spine")), 0)), minf(held.size(), MOST_BALLS))
	_put4(frame, _mesh.global_position - origin, 0.0)
	var bones := StreamPeerBuffer.new()
	for all: Array[Transform3D] in [now, _was]:
		for one in all:
			_put(bones, Transform3D(one.basis, one.origin - origin))
	var pushes := StreamPeerBuffer.new()
	for i in mini(held.size(), MOST_BALLS):
		_put4(pushes, held[i] - origin, balls[i][2])
		_put4(pushes, _balls_was[i] - origin, balls[i][2])
	var much := amounts + _amounts_was
	if much.is_empty():
		much.append(0.0)
	RenderingServer.call_on_render_thread(_run.bind(_gpu, frame.data_array, bones.data_array, much.to_byte_array(), pushes.data_array,
		_skins if begin else PackedByteArray(), _deltas if begin else PackedByteArray(), _points, _samples, steps, rounds, _again))
	if _again:
		_show(true)
	for i in _mesh.get_surface_override_material_count():
		var material := _mesh.get_surface_override_material(i) as ShaderMaterial
		if material != null:
			material.set_shader_parameter("net_share", share)
	_again = false
	_was = now
	_amounts_was = amounts
	_origin_was = origin
	_balls_was = held


static func _put(out: StreamPeerBuffer, by: Transform3D) -> void:
	for column: Vector3 in [by.basis.x, by.basis.y, by.basis.z]:
		_put4(out, column, 0.0)
	_put4(out, by.origin, 1.0)


static func _put4(out: StreamPeerBuffer, three: Vector3, last: float) -> void:
	out.put_float(three.x)
	out.put_float(three.y)
	out.put_float(three.z)
	out.put_float(last)


func _give_up() -> void:
	_points = 0
	_show(false)


# From here on the render thread.

func _run(gpu: Dictionary, frame: PackedByteArray, bones: PackedByteArray, amounts: PackedByteArray, pushes: PackedByteArray, skins: PackedByteArray, deltas: PackedByteArray, points: int, samples: int, steps: int, often: int, again: bool) -> void:
	if not gpu.has("pipelines") and not _build(gpu, points):
		_give_up.call_deferred()
		return
	if not skins.is_empty():
		_dress(gpu, {"skins": skins, "shapes": deltas, "bones": bones, "amounts": amounts}, points + samples)
	_rd.buffer_update(gpu.frame, 0, frame.size(), frame)
	_rd.buffer_update(gpu.bones, 0, bones.size(), bones)
	_rd.buffer_update(gpu.amounts, 0, amounts.size(), amounts)
	if not pushes.is_empty():
		_rd.buffer_update(gpu.balls, 0, pushes.size(), pushes)
	var passes := [[&"skin", points + samples, 0]]
	if again:
		passes.append([&"start", points, 0])
	if samples > 0:
		passes.append([&"block", ceili(samples / float(BLOCK)), 0])
		passes.append([&"near", points, 0])
	for number in range(1, steps + 1):
		passes.append([&"begin", points, number])
		for round in maxi(often / 2, 1):
			passes.append_array([[&"there", points, number], [&"back", points, number]])
		passes.append([&"end", points, number])
		if _layers.size() > 1:
			passes.append([&"over", points, number])
	if samples > 0:
		passes.append_array([[&"clear", points, 0], [&"clear", points, 0]])
		if _hangs:
			for round in TIGHT:  # by turns with the body, or its push would leave a crumple where a thigh begins
				var clear := &"clear" if round % SEARCHES == SEARCHES - 1 else &"clear_again"  # by the skin found last
				passes.append_array([[&"taut", points, 0], [&"taut_back", points, 0], [clear, points, 0]])
	if _layers.size() > 1:
		passes.append([&"over", points, steps])
	passes.append([&"show", points, 0])
	_dispatch(gpu, passes)


func _build(gpu: Dictionary, points: int) -> bool:
	var file := load(SHADER) as RDShaderFile
	if file == null or not file.base_error.is_empty():
		push_error("AaaClothMotion: %s" % (SHADER if file == null else file.base_error))
		return false
	gpu.owned = []
	var pipelines := {}
	for version: StringName in file.get_version_list():
		var spirv := file.get_spirv(version)
		if not spirv.compile_error_compute.is_empty():
			push_error("AaaClothMotion: %s" % spirv.compile_error_compute)
			return false
		var shader := _rd.shader_create_from_spirv(spirv)
		gpu.owned.append(shader)
		pipelines[version] = [shader, _rd.compute_pipeline_create(shader)]
	gpu.pipelines = pipelines
	var blank := PackedByteArray()
	blank.resize(points * 16)
	gpu.frame = _rd.uniform_buffer_create(192)
	gpu.knots = _rd.storage_buffer_create(_knots.size(), _knots)
	for one: String in ["places", "others", "before", "speeds", "nearest"]:
		gpu[one] = _rd.storage_buffer_create(blank.size(), blank)
	gpu.balls = _rd.storage_buffer_create(MOST_BALLS * 32)
	gpu.layers = _rd.storage_buffer_create(_layers.size() * 4, _layers.to_byte_array())
	var format := RDTextureFormat.new()
	format.width = points
	format.height = 3
	format.format = RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	gpu.moves = _rd.texture_create(format, RDTextureView.new())
	for one: String in ["frame", "knots", "places", "others", "before", "speeds", "nearest", "moves", "balls", "layers"]:
		gpu.owned.append(gpu[one])
	_moves.texture_rd_rid = gpu.moves
	return true


## Buffers for the body, which changes with its shape and what is worn.
func _dress(gpu: Dictionary, given: Dictionary, all: int) -> void:
	for one: String in ["skins", "shapes", "bones", "amounts", "samples"]:
		if gpu.has(one):
			gpu.owned.erase(gpu[one])
			_rd.free_rid(gpu[one])  # and the sets that use it
		gpu[one] = _rd.storage_buffer_create(given[one].size(), given[one]) if given.has(one) else _rd.storage_buffer_create(all * 64)
		gpu.owned.append(gpu[one])
	if gpu.has("blocks"):
		gpu.owned.erase(gpu.blocks)
		_rd.free_rid(gpu.blocks)
	gpu.blocks = _rd.storage_buffer_create(maxi(ceili(all / float(BLOCK)), 1) * 16)
	gpu.owned.append(gpu.blocks)
	gpu.sets = {}


func _dispatch(gpu: Dictionary, passes: Array) -> void:
	var list := _rd.compute_list_begin()
	for one: Array in passes:
		var pipeline: Array = gpu.pipelines[one[0]]
		if not gpu.sets.has(one[0]):
			var uniforms: Array[RDUniform] = []
			for binding in NAMES.size():
				var uniform := RDUniform.new()
				uniform.binding = binding
				uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER if binding == 0 else (RenderingDevice.UNIFORM_TYPE_IMAGE if NAMES[binding] == "moves" else RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER)
				uniform.add_id(gpu[NAMES[binding]])
				uniforms.append(uniform)
			gpu.sets[one[0]] = _rd.uniform_set_create(uniforms, pipeline[0], 0)
		_rd.compute_list_bind_compute_pipeline(list, pipeline[1])
		_rd.compute_list_bind_uniform_set(list, gpu.sets[one[0]], 0)
		var number := PackedInt32Array([one[2], 0, 0, 0]).to_byte_array()
		_rd.compute_list_set_push_constant(list, number, number.size())
		_rd.compute_list_dispatch(list, ceili(one[1] / 64.0), 1, 1)
		_rd.compute_list_add_barrier(list)
	_rd.compute_list_end()


static func _free(rd: RenderingDevice, gpu: Dictionary) -> void:
	for rid: RID in gpu.get("owned", []):
		if rid.is_valid():
			rd.free_rid(rid)
