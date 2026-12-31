class_name AaaHairMotion
extends Node
## Makes the hair of an `AaaHair` swing, hang and blow, and keeps it off the skin and clothes under it. Add it as a child of
## the hair; `AaaBody.put_on_head` does so by itself for hair that is long enough.
##
## About two hundred guides are moved on the graphics card (hair_motion.glsl) and every strand goes with the three it lies
## closest to. They are in a file beside the groom, `scalp.guides`, that guides.py writes. Hair that hangs as it was
## combed stays exactly as it was combed. The same frames give the same motion, with `at_once`.

const SHADER := "res://addons/aaa_character/shaders/hair_motion.glsl"
const MAGIC := "AHG1"
const SPACING := 0.014  # metres between the points that stand for the skin
const LONGEST := 0.05  # seconds: a frame that takes longer counts as this much
const WAIT := 250  # milliseconds that skin and clothes have to stay as they are before they are gone over again
const SETTLES := 12  # tenths of a second that it hangs before it is first seen
const FROM_COMBED := 128 + 16 + 12  # where in the frame's bytes it says to begin from the combed shape
const GROWS := 0.3  # seconds in which it begins to move, once it knows what it lies on
const JUMP := 1.0  # metres in one frame: who goes so far has been put there, and the hair goes along
const SKIN_BYTES := 64
const BLOCK := 16  # points for the skin that the shader goes over or leaves out together
const WIDE := 2048  # strands in a row of the map of their guides, as in hair.gdshader

## What it slides over. Meshes with a skin go with `skeleton`, others with the node they are on.
var body: Array[MeshInstance3D] = []
var skeleton: Skeleton3D
## The head it grows on, if it bends its neck with a body.
var head: AaaHead
## Called with true before it goes over `body`, and with false after, for meshes that are lighter from afar.
var finest := Callable()
@export var active := true:
	set(value):
		active = value
		_again = true
		_show(active and _ready_to_move())
## Metres a second, in the world.
@export var wind := Vector3.ZERO
## How much the wind swirls: 0 not at all.
@export_range(0.0, 2.0, 0.01) var gusts := 0.6
## How firmly it keeps the shape it was combed in. Lacquered hair has 5, wet hair 0.3.
@export_range(0.0, 10.0, 0.01) var stiffness := 1.0
## How firmly locks that lie side by side stay together. 0 lets each go its own way.
@export_range(0.0, 5.0, 0.01) var cling := 1.0
## How soon it stops swinging.
@export_range(0.0, 10.0, 0.01) var damping := 1.0
## How much it drags over skin and clothes.
@export_range(0.0, 1.0, 0.01) var friction := 0.15
## Steps a second, at least.
@export_range(60, 960, 10) var rate := 240
## Metres that a guide stays off the skin. Hair that was combed closer stays that close.
@export_range(0.0, 0.03, 0.001) var gap := 0.006
## Metres from the camera, with a field of view of 75 degrees, at which it stands still again: a head is then a few
## dozen pixels high. It goes over into that bit by bit. 0 for never.
@export_range(0.0, 100.0, 0.5) var far := 15.0
## Goes over the skin and clothes at once and not on another thread, some tenths of a second in which the game stands still: for
## films and tests, which have to be the same each time.
@export var at_once := false

var _hair: AaaHair
var _loaded := ""  # the groom that the guides are of
var _dealt := 0.0  # and the density they were dealt out for
var _guides := 0
var _points := 0
var _combed: PackedByteArray
var _all_shares: PackedByteArray  # of every strand in the file, 16 bytes each
var _shares: ImageTexture  # of those that are built
var _turns := Texture2DRD.new()
var _shifts := Texture2DRD.new()
var _reach: AABB
var _combed_at: Transform3D  # where the hair was when the skin under it was gone over
var _size := 1.0  # heads are scaled to fit their bodies; hair moves in metres
var _skin: PackedByteArray
var _samples := 0
var _drawn: AaaDrawnPoses
var _bones: Array[int] = []  # of the skeleton, in the order they are sent
var _unposed: Array[Transform3D] = []
var _rigid: Array[Node3D] = []
var _rigid_rest: Array[Transform3D] = []
var _was: Array[Transform3D] = []
var _hair_was: Transform3D
var _time := 0.0
var _delta := 0.0
var _again := true
var _stale := true
var _shown := false
var _search: Search  # going on
var _ending: Array[int] = []  # tasks of searches that nobody waits for any more
var _found := false
var _grown := 1.0  # it goes over from its combed shape into motion
var _changed := 0
var _gravity := Vector3.DOWN * 9.81
# On the render thread
var _rd: RenderingDevice
var _gpu := {}


func _ready() -> void:
	_hair = get_parent() as AaaHair
	if _hair == null:
		push_error("AaaHairMotion: its parent must be an AaaHair")
		return
	_gravity = ProjectSettings.get_setting("physics/3d/default_gravity_vector") * ProjectSettings.get_setting("physics/3d/default_gravity")
	_rd = RenderingServer.get_rendering_device()
	if _rd == null:  # the Compatibility renderer, or no picture at all: the hair stays as it was combed
		return
	_load()
	_hair.rebuilt.connect(_dealt_again)
	if skeleton != null:
		_drawn = AaaDrawnPoses.new(skeleton)
	RenderingServer.frame_pre_draw.connect(_send)


func _exit_tree() -> void:
	if RenderingServer.frame_pre_draw.is_connected(_send):
		RenderingServer.frame_pre_draw.disconnect(_send)
	_let_go()
	for task in _ending:
		while not WorkerThreadPool.is_task_completed(task):
			RenderingServer.force_sync()  # it may be waiting for a mesh, which this thread has to hand over
		WorkerThreadPool.wait_for_task_completion(task)
	_ending.clear()


func _process(delta: float) -> void:
	_delta += delta
	for i in range(_ending.size() - 1, -1, -1):
		if WorkerThreadPool.is_task_completed(_ending[i]):
			WorkerThreadPool.wait_for_task_completion(_ending[i])
			_ending.remove_at(i)


## Hangs as it is combed from now on, and keeps nothing of what it knew about the skin or on the graphics card. A search
## that is going on ends by itself: no frame waits for it.
func _let_go() -> void:
	if _search != null and _search.task != -1:
		_search.stop = true
		_ending.append(_search.task)
	_search = null
	_found = false
	_stale = true
	_changed = 0
	_again = true
	_show(false)
	if _rd != null:
		RenderingServer.call_on_render_thread(_free.bind(_rd, _gpu))
	_gpu = {}
	_turns = Texture2DRD.new()  # the old ones may still get what is on its way there
	_shifts = Texture2DRD.new()


## Puts the hair back into its combed shape at the next frame: after a cut in a film, or a jump to somewhere else.
func settle() -> void:
	_again = true


## How much of it is seen from here: 1 near, 0 from `far` on.
func _seen() -> float:
	var camera := get_viewport().get_camera_3d()
	if camera == null or far <= 0.0:
		return 1.0
	return smoothstep(far, 0.7 * far, camera.global_position.distance_to(_hair.global_position) * tan(deg_to_rad(camera.fov * 0.5)) / tan(deg_to_rad(37.5)))


## Has to be called when the skin or the clothes under the hair have changed. `AaaBody` does it.
func refresh() -> void:
	_stale = true
	_changed = Time.get_ticks_msec()


## Where the program does not run, the hair stays as it was combed.
func _give_up() -> void:
	_guides = 0
	_show(false)


func _ready_to_move() -> bool:
	return _guides > 0 and _rd != null and is_inside_tree()


## The guides of the groom that the hair has now, or none.
func _load() -> void:
	_guides = 0
	_loaded = _hair.groom
	_dealt = _hair.density
	if _hair.mesh != null and _read(_hair.groom.get_basename() + ".guides"):
		_gpu = {"guides": _guides, "points": _points, "at_rest": _combed, "maps": [_turns, _shifts]}
		_deal()


func _read(path: String) -> bool:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return false
	if file.get_length() < 16 or file.get_buffer(4).get_string_from_ascii() != MAGIC:
		push_error("AaaHairMotion: %s holds no guides" % path)
		return false
	var guides := file.get_32()
	_points = file.get_32()
	var strands := file.get_32()
	if guides < 1 or _points < 2 or _points > 32 or file.get_length() != 16 + guides * _points * 16 + strands * 16:
		push_error("AaaHairMotion: %s is damaged" % path)
		return false
	var groom := FileAccess.open(_hair.groom, FileAccess.READ)
	groom.seek(4)
	if groom.get_32() != strands:
		push_error("AaaHairMotion: %s belongs to another groom: guides.py makes it anew" % path)
		return false
	_combed = file.get_buffer(guides * _points * 16)
	var numbers := _combed.to_float32_array()
	_reach = AABB(Vector3(numbers[0], numbers[1], numbers[2]), Vector3.ZERO)
	for i in guides * _points:
		_reach = _reach.expand(Vector3(numbers[i * 4], numbers[i * 4 + 1], numbers[i * 4 + 2]))
	_all_shares = file.get_buffer(strands * 16)
	_guides = guides
	return true


## Tells each strand that is built its guides: the shader knows a strand by its number in the mesh.
func _deal() -> void:
	var some := AaaHair.picked(_all_shares.size() / 16, _hair.density)
	var from := _all_shares.to_int32_array()
	var shares := PackedInt32Array()
	shares.resize(WIDE * ceili(some.size() / float(WIDE)) * 4)
	for i in some.size():
		for k in 4:
			shares[i * 4 + k] = from[some[i] * 4 + k]
	_shares = ImageTexture.create_from_image(Image.create_from_data(WIDE, shares.size() / (WIDE * 4), false, Image.FORMAT_RGBAF, shares.to_byte_array()))


## Another share of the same strands goes with the guides that are there. Anything else is other hair.
func _dealt_again() -> void:
	if _hair.mesh == null or _hair.groom != _loaded or _hair.density == _dealt:
		_let_go()
		_load()
		return
	_dealt = _hair.density
	if _guides == 0:
		return
	_deal()
	if _shown:
		_show(true)


func _show(on: bool) -> void:
	if _hair == null or not _hair.material_override is ShaderMaterial:
		return
	var material := _hair.material_override as ShaderMaterial
	material.set_shader_parameter("guided", on)
	_shown = on
	if on:
		material.set_shader_parameter("guide_shares", _shares)
		material.set_shader_parameter("guide_turns", _turns)
		material.set_shader_parameter("guide_shifts", _shifts)
		material.set_shader_parameter("guide_count", _guides)
		material.set_shader_parameter("guide_points", _points)
		material.set_shader_parameter("strand_points", _hair.points)
		_hair.custom_aabb = _hair.mesh.get_aabb().merge(AABB(_hair.mesh.get_aabb().get_center(), Vector3.ZERO).grow(_reach.size.length()))
	else:
		for map: String in ["guide_turns", "guide_shifts"]:
			material.set_shader_parameter(map, null)
		_hair.custom_aabb = AABB()


## What is gone over on another thread, so that no frame waits for it: copies, and nothing of the scene but the meshes.
class Search:
	var meshes: Array[Dictionary] = []
	var near: AABB
	var rig: AaaFaceRig  # says how far a vertex of the head goes with the neck
	var combed_at: Transform3D
	var size := 1.0
	var bones: Array[int] = []
	var unposed: Array[Transform3D] = []
	var rigid: Array[Node3D] = []
	var rigid_rest: Array[Transform3D] = []
	var skin: PackedByteArray  # what it found
	var stop := false
	var task := -1


## Goes over the skin and clothes near the hair for the points that stand for them, in the space of the skeleton at rest.
func _gather() -> void:
	var search := _collect()
	_sift(search)
	_take(search)


## What it needs of the scene. The meshes themselves are read where they are sifted: to unpack the shapes of a body takes
## longer than all the rest.
func _collect() -> Search:
	_stale = false
	var search := Search.new()
	search.size = _size
	search.combed_at = _rest_of(_hair).orthonormalized()
	search.near = (search.combed_at * AABB(_reach.position * _size, _reach.size * _size)).grow(0.12)
	var slots := {}
	if finest.is_valid():
		finest.call(true)
	for mesh in body:
		if not is_instance_valid(mesh) or mesh.mesh == null or not mesh.is_visible_in_tree():
			continue
		var bound: Array[int] = []
		var binds: Array[Transform3D] = []
		var rest := Transform3D.IDENTITY
		var neck := -1
		var built_at_rest := true
		if mesh.skin != null and skeleton != null:
			for i in mesh.skin.get_bind_count():
				var named := mesh.skin.get_bind_name(i)
				var bone := skeleton.find_bone(named) if named != &"" else mesh.skin.get_bind_bone(i)
				if not slots.has(bone):
					slots[bone] = search.bones.size()
					search.bones.append(bone)
					search.unposed.append(skeleton.get_bone_global_rest(bone).affine_inverse())
				bound.append(slots[bone])
				binds.append(skeleton.get_bone_global_rest(bone) * mesh.skin.get_bind_pose(i))
				built_at_rest = built_at_rest and binds[-1].is_equal_approx(Transform3D.IDENTITY)
		else:
			rest = _rest_of(mesh)
			bound = [-1 - search.rigid.size()]
			search.rigid.append(mesh)
			search.rigid_rest.append(rest.affine_inverse())
			if head != null and head.is_ancestor_of(mesh) and head.has_neck():
				neck = -1 - search.rigid.size()
				search.rigid.append(head)
				search.rigid_rest.append(_rest_of(head).affine_inverse())
				search.rig = head.neck_rig()
		var names := PackedStringArray()  # a TrimmedMesh does not say them itself
		for property in mesh.get_property_list():
			if property.name.begins_with("blend_shapes/"):
				names.append(property.name.trim_prefix("blend_shapes/"))
		var source: Variant = mesh.mesh if mesh.mesh is ArrayMesh else mesh.mesh.get(&"source")  # a TrimmedMesh has one
		var shapes := {}
		for i in mesh.get_blend_shape_count():
			if mesh.get_blend_shape_value(i) != 0.0 and not names[i].begins_with("left_") and not names[i].begins_with("right_"):
				shapes[i] = mesh.get_blend_shape_value(i)
		search.meshes.append({
			"mesh": mesh.mesh, "shapes": shapes, "bound": bound, "binds": binds, "rest": rest, "neck": neck, "built_at_rest": built_at_rest,
			"own": 1.0 if head != null and head.is_ancestor_of(mesh) else 0.0,
			"relative": source is ArrayMesh and source.blend_shape_mode == Mesh.BLEND_SHAPE_MODE_RELATIVE,
		})
	if finest.is_valid():
		finest.call(false)
	return search


## Goes by what was found from now on.
func _take(search: Search) -> void:
	_combed_at = search.combed_at
	_bones = search.bones
	_unposed = search.unposed
	_rigid = search.rigid
	_rigid_rest = search.rigid_rest
	_skin = search.skin
	_samples = _skin.size() / SKIN_BYTES


## The long part: some tenths of a second for a body and its clothes.
static func _sift(search: Search) -> void:
	var cells := {}
	var near := search.near
	for mesh in search.meshes:
		var bound: Array[int] = mesh.bound
		var binds: Array[Transform3D] = mesh.binds
		var rest: Transform3D = mesh.rest
		var neck: int = mesh.neck
		var built_at_rest: bool = mesh.built_at_rest
		var relative: bool = mesh.relative
		var own: float = mesh.own
		var mine := {}
		var from: Mesh = mesh.mesh
		for surface in from.get_surface_count():
			if search.stop:
				return
			var arrays := from.surface_get_arrays(surface)
			if arrays[Mesh.ARRAY_NORMAL] == null:
				continue
			var shapes := []
			if not (mesh.shapes as Dictionary).is_empty():
				var moved := from.surface_get_blend_shape_arrays(surface)
				for i: int in mesh.shapes:
					shapes.append([mesh.shapes[i], moved[i][Mesh.ARRAY_VERTEX]])
			var places: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
			var index: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array(range(places.size()))
			var held: Variant = arrays[Mesh.ARRAY_BONES]
			var weights: Variant = arrays[Mesh.ARRAY_WEIGHTS]
			var per := 0 if held == null else int(held.size() / places.size())
			var done := PackedByteArray()
			done.resize(places.size())
			for v in index:
				if search.stop:
					return
				if done[v] == 1:
					continue
				done[v] = 1
				var place := places[v]
				for shape: Array in shapes:
					place += shape[0] * (shape[1][v] if relative else shape[1][v] - places[v])
				var cell := Vector3i.ZERO
				if built_at_rest:  # as it nearly always is: most of the vertices need no more than this
					var there := rest * place
					cell = Vector3i((there / SPACING).floor())
					if mine.has(cell) or not near.has_point(there):
						continue
				var normal := normals[v]
				var four := [[0.0, 0], [0.0, 0], [0.0, 0], [0.0, 0]]
				if per > 0 and not binds.is_empty():
					var all := []
					for k in per:
						all.append([weights[v * per + k], held[v * per + k]])
					all.sort_custom(func(a: Array, b: Array) -> bool: return a[0] > b[0])
					var to := Transform3D(Basis(Vector3.ZERO, Vector3.ZERO, Vector3.ZERO), Vector3.ZERO)
					var whole := 0.0
					for k in 4:
						whole += all[k][0]
					for k in 4:
						var much: float = all[k][0] / maxf(whole, 1e-6)
						var bind := binds[all[k][1]]
						to = Transform3D(Basis(to.basis.x + bind.basis.x * much, to.basis.y + bind.basis.y * much, to.basis.z + bind.basis.z * much), to.origin + bind.origin * much)
						four[k] = [much, bound[all[k][1]]]
					place = to * place
					normal = (to.basis * normal).normalized()
				else:
					var goes: float = AaaHead.share_of_neck(search.rig, arrays, v) if neck != -1 else 0.0
					four[0] = [1.0 - goes, bound[0]]
					four[1] = [goes, neck if neck != -1 else bound[0]]
					place = rest * place
					normal = (rest.basis * normal).normalized()
				if not near.has_point(place):
					continue
				cell = Vector3i((place / SPACING).floor())
				mine[cell] = true
				# Of skin and cloth, or two clothes, in one place the outer one counts.
				if cells.has(cell) and cells[cell][0].dot(cells[cell][1]) >= place.dot(cells[cell][1]) - 0.002:
					continue
				cells[cell] = [place, normal, four, own]
	var kept := cells.keys().filter(func(cell: Vector3i) -> bool: return not _covered(cells, cell, cells[cell]))
	var at := PackedVector3Array(kept.map(func(cell: Vector3i) -> Vector3: return cells[cell][0]))
	var out := StreamPeerBuffer.new()
	for i in together(at):
		var one: Array = cells[kept[i]]
		_put4(out, one[0], one[3])
		_put4(out, one[1], 0.0)
		for k in 4:  # nodes come after the bones
			out.put_u32(one[2][k][1] if one[2][k][1] >= 0 else search.bones.size() - 1 - one[2][k][1])
		for k in 4:
			out.put_float(one[2][k][0])
	search.skin = out.data_array


## Puts points that lie together next to each other, `BLOCK` at a time: the shaders leave out whole blocks that are far away.
## Halves them across their longest side until that few are left. `at` says where each is; gives their order.
static func together(at: PackedVector3Array) -> PackedInt32Array:
	var out := PackedInt32Array()
	var parts: Array[PackedInt32Array] = [PackedInt32Array(range(at.size()))]
	while not parts.is_empty():
		var part: PackedInt32Array = parts.pop_back()
		if part.size() <= BLOCK:
			out.append_array(part)
			continue
		var room := AABB(at[part[0]], Vector3.ZERO)
		for i in part:
			room = room.expand(at[i])
		var axis := room.get_longest_axis_index()
		var sorted := []
		for i in part:
			sorted.append([at[i][axis], i])
		sorted.sort()
		var half := ceili(part.size() / float(2 * BLOCK)) * BLOCK  # only the last block may be smaller
		var low := PackedInt32Array()
		var high := PackedInt32Array()
		for k in sorted.size():
			if k < half:
				low.append(sorted[k][1])
			else:
				high.append(sorted[k][1])
		parts.append(high)
		parts.append(low)
	return out


## Whether something else is worn just over this, or this is the inside of a hem or a collar.
static func _covered(cells: Dictionary, cell: Vector3i, one: Array) -> bool:
	var with := 0
	for x in range(-1, 2):
		for y in range(-1, 2):
			for z in range(-1, 2):
				var other: Variant = cells.get(cell + Vector3i(x, y, z))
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


## Where a node is in the skeleton's space when that is at rest.
func _rest_of(node: Node3D) -> Transform3D:
	var out := Transform3D.IDENTITY
	var at: Node = node
	while at is Node3D and at != skeleton:
		if at is BoneAttachment3D and skeleton != null:
			return skeleton.get_bone_global_rest(skeleton.find_bone(at.bone_name)) * out
		out = (at as Node3D).transform * out
		at = at.get_parent()
	return out if skeleton != null else node.global_transform


func _send() -> void:
	if not active or not _ready_to_move() or not _hair.is_visible_in_tree():
		_again = true
		return
	if _hair.points == 0:
		return
	var share := _seen()
	if share <= 0.0:  # too small to tell: it goes back to its combed shape on the way there, and nothing is worked out
		if not _again:
			_show(false)
		_again = true
		return
	var size := _hair.global_basis.get_scale().x
	if not is_equal_approx(size, _size):
		_size = size
		_stale = true
		_found = false
		_again = true
		_show(false)
	# While somebody drags a slider it goes by the skin as it was.
	if _stale and _search == null and (not _found or Time.get_ticks_msec() - _changed > WAIT):
		_search = _collect()
		if not at_once:
			_search.task = WorkerThreadPool.add_task(_sift.bind(_search), false, "AaaHairMotion")
	var begin := false
	if _search != null and (_search.task == -1 or WorkerThreadPool.is_task_completed(_search.task)):
		if _search.task == -1:
			_sift(_search)
		else:
			WorkerThreadPool.wait_for_task_completion(_search.task)
		if _search.size == _size:
			_take(_search)
			if not _found and not at_once:
				_grown = 0.0
			_found = true
			_again = true
			begin = true
		_search = null
	if not _found:  # it hangs as it was combed until then
		_delta = 0.0
		return
	var here := _hair.global_transform.orthonormalized()
	var now := _posed()
	_grown = minf(_grown + _delta / GROWS, 1.0)
	share *= smoothstep(0.0, 1.0, _grown)
	var delta := minf(_delta, LONGEST)
	_delta = 0.0
	if not _again and here.origin.distance_to(_hair_was.origin) > JUMP:
		# As if all had stood there already.
		var by := here * _hair_was.affine_inverse()
		for i in _was.size():
			_was[i] = by * _was[i]
		_hair_was = here
	if _again or _was.size() != now.size():
		_was = now.duplicate()
		_hair_was = here
	if delta <= 0.0 and not _again:
		return
	_time += delta
	# It was combed on somebody who stood; without a skeleton, upright in its own axes.
	var down := (_combed_at.basis.inverse() if skeleton != null else Basis.IDENTITY) * _gravity
	var steps := maxi(ceili(delta * rate - 1e-3), 1)
	var frame := StreamPeerBuffer.new()
	var origin := here.origin
	_put(frame, Transform3D(here.basis, Vector3.ZERO))
	_put(frame, Transform3D(_hair_was.basis, Vector3.ZERO))
	_put4(frame, origin - _hair_was.origin, 0.1 if _again else delta)
	_put4(frame, _gravity, 0.0)
	_put4(frame, down, 4.0 * damping)
	_put4(frame, wind, gusts)
	frame.put_float(2.4 * stiffness)
	frame.put_float(28.0 * stiffness)
	frame.put_float(friction)
	frame.put_float(_time)
	for number: int in [_guides, _points, _samples, maxi(ceili(0.1 * rate), 1) if _again else steps]:
		frame.put_32(number)
	_put4(frame, Vector3(gap, now.size(), 20.0 * cling), _size)
	var bones := StreamPeerBuffer.new()
	for all: Array[Transform3D] in [now, _was]:
		for one in all:
			_put(bones, Transform3D(one.basis, one.origin - origin))
	var rest := PackedByteArray()
	if _again:  # its room is measured where it was combed
		var standing := StreamPeerBuffer.new()
		for twice in 2:
			for one in now:
				_put(standing, Transform3D(Basis.IDENTITY, -_combed_at.origin))
		rest = standing.data_array
	RenderingServer.call_on_render_thread(_run.bind(_gpu, frame.data_array, bones.data_array, rest, _combed_at.basis,
		_skin if begin else PackedByteArray(), _samples, _again, _size))
	if _again:
		_show(true)
	(_hair.material_override as ShaderMaterial).set_shader_parameter("guide_share", share)
	_again = false
	_was = now
	_hair_was = here


func _posed() -> Array[Transform3D]:
	var out: Array[Transform3D] = []
	for i in _bones.size():
		out.append(skeleton.global_transform * _drawn.pose(_bones[i]) * _unposed[i])
	for i in _rigid.size():
		if not is_instance_valid(_rigid[i]) or not _rigid[i].is_inside_tree():  # taken off, and not gone over again yet
			out.append(_was[out.size()] if _was.size() > out.size() else Transform3D.IDENTITY)
			continue
		var bent := head.neck_movement if _rigid[i] == head else Transform3D.IDENTITY
		out.append(_rigid[i].global_transform * bent * _rigid_rest[i])
	if out.is_empty():
		out.append(Transform3D.IDENTITY)
	return out


static func _put(out: StreamPeerBuffer, by: Transform3D) -> void:
	for column: Vector3 in [by.basis.x, by.basis.y, by.basis.z]:
		_put4(out, column, 0.0)
	_put4(out, by.origin, 1.0)


static func _put4(out: StreamPeerBuffer, three: Vector3, last: float) -> void:
	out.put_float(three.x)
	out.put_float(three.y)
	out.put_float(three.z)
	out.put_float(last)


# From here on the render thread.

func _run(gpu: Dictionary, frame: PackedByteArray, bones: PackedByteArray, rest: PackedByteArray, upright: Basis, skin: PackedByteArray, samples: int, again: bool, size: float) -> void:
	var guides: int = gpu.guides  # of the hair it was asked for, which may be other hair by now
	var all: int = guides * gpu.points
	if not gpu.has("pipelines") and not _build(gpu):
		_give_up.call_deferred()
		return
	if not skin.is_empty() or not gpu.has("sets"):
		_dress(gpu, skin, bones.size(), samples)
	if again:
		var combed: PackedFloat32Array = (gpu.at_rest as PackedByteArray).to_float32_array()
		for i in combed.size():
			if i % 4 < 3:
				combed[i] *= size
		_rd.buffer_update(gpu.combed, 0, combed.size() * 4, combed.to_byte_array())
		var standing := StreamPeerBuffer.new()
		_put(standing, Transform3D(upright, Vector3.ZERO))
		var first := standing.data_array + frame.slice(64)
		first.encode_float(FROM_COMBED, 1.0)
		_rd.buffer_update(gpu.frame, 0, first.size(), first)
		_rd.buffer_update(gpu.bones, 0, rest.size(), rest)
		_dispatch(gpu, [[&"skin", samples], [&"block", ceili(samples / float(BLOCK))], [&"near", all], [&"room", all], [&"lay", guides]])
	var after := [[&"clear", all], [&"clear", all], [&"show", guides]]
	_rd.buffer_update(gpu.frame, 0, frame.size(), frame)
	_rd.buffer_update(gpu.bones, 0, bones.size(), bones)
	if again:
		# It has hung there for a while already when it is first seen.
		var passes := [[&"place", all]]
		for round in SETTLES:
			passes.append_array([[&"near", all], [&"move", guides]])
		_dispatch(gpu, [[&"skin", samples], [&"block", ceili(samples / float(BLOCK))]] + passes + after)
	else:
		_dispatch(gpu, [[&"skin", samples], [&"block", ceili(samples / float(BLOCK))], [&"near", all], [&"move", guides]] + after)


func _build(gpu: Dictionary) -> bool:
	var file := load(SHADER) as RDShaderFile
	if file == null or not file.base_error.is_empty():
		push_error("AaaHairMotion: %s" % (SHADER if file == null else file.base_error))
		return false
	gpu.owned = []
	var pipelines := {}
	for version: StringName in file.get_version_list():
		var spirv := file.get_spirv(version)
		if not spirv.compile_error_compute.is_empty():
			push_error("AaaHairMotion: %s" % spirv.compile_error_compute)
			return false
		var shader := _rd.shader_create_from_spirv(spirv)
		gpu.owned.append(shader)
		gpu.shader = shader
		pipelines[version] = [shader, _rd.compute_pipeline_create(shader)]
	gpu.pipelines = pipelines
	var blank := PackedByteArray()
	blank.resize(gpu.guides * gpu.points * 16)
	gpu.frame = _rd.uniform_buffer_create(272)
	gpu.combed = _rd.storage_buffer_create(gpu.at_rest.size(), gpu.at_rest)
	gpu.places = _rd.storage_buffer_create(blank.size(), blank)
	gpu.speeds = _rd.storage_buffer_create(blank.size(), blank)
	for one: String in ["nearest", "friends", "clings", "laid"]:
		gpu[one] = _rd.storage_buffer_create(blank.size(), blank)
	for kind: String in ["turns", "shifts"]:
		var format := RDTextureFormat.new()
		format.width = gpu.points
		format.height = gpu.guides
		format.format = RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT
		format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
		gpu[kind] = _rd.texture_create(format, RDTextureView.new())
	for one: String in ["frame", "combed", "places", "speeds", "nearest", "friends", "clings", "laid", "turns", "shifts"]:
		gpu.owned.append(gpu[one])
	gpu.maps[0].texture_rd_rid = gpu.turns
	gpu.maps[1].texture_rd_rid = gpu.shifts
	return true


## Buffers for what it slides over, which changes with the clothes.
func _dress(gpu: Dictionary, skin: PackedByteArray, bones: int, samples: int) -> void:
	for one: String in ["skin", "bones", "samples", "blocks"]:
		if gpu.has(one):
			gpu.owned.erase(gpu[one])
			_rd.free_rid(gpu[one])  # and the sets that use it
	var some := skin if not skin.is_empty() else PackedByteArray([])
	if some.is_empty():
		some.resize(SKIN_BYTES)
	gpu.skin = _rd.storage_buffer_create(some.size(), some)
	gpu.bones = _rd.storage_buffer_create(bones)
	gpu.samples = _rd.storage_buffer_create(maxi(samples, 1) * 64)
	gpu.blocks = _rd.storage_buffer_create(maxi(ceili(samples / float(BLOCK)), 1) * 16)
	for one: String in ["skin", "bones", "samples", "blocks"]:
		gpu.owned.append(gpu[one])
	gpu.sets = {}


func _dispatch(gpu: Dictionary, passes: Array) -> void:
	var list := _rd.compute_list_begin()
	for one: Array in passes:
		if one[1] == 0:
			continue
		var pipeline: Array = gpu.pipelines[one[0]]
		if not gpu.sets.has(one[0]):
			var uniforms: Array[RDUniform] = []
			for binding in 14:
				var uniform := RDUniform.new()
				uniform.binding = binding
				uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER if binding == 0 else (RenderingDevice.UNIFORM_TYPE_IMAGE if binding in [8, 9] else RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER)
				uniform.add_id(gpu[["frame", "combed", "places", "speeds", "skin", "bones", "samples", "nearest", "turns", "shifts", "friends", "clings", "laid", "blocks"][binding]])
				uniforms.append(uniform)
			gpu.sets[one[0]] = _rd.uniform_set_create(uniforms, pipeline[0], 0)
		_rd.compute_list_bind_compute_pipeline(list, pipeline[1])
		_rd.compute_list_bind_uniform_set(list, gpu.sets[one[0]], 0)
		_rd.compute_list_dispatch(list, ceili(one[1] / 64.0), 1, 1)
		_rd.compute_list_add_barrier(list)
	_rd.compute_list_end()


static func _free(rd: RenderingDevice, gpu: Dictionary) -> void:
	for map: Texture2DRD in gpu.get("maps", []):
		map.texture_rd_rid = RID()
	for rid: RID in gpu.get("owned", []):
		if rid.is_valid():
			rd.free_rid(rid)
