@tool
class_name AaaHair
extends MeshInstance3D
## Hair, beard, brows, lashes or fur drawn as strands. Reads a groom (.hair, written by aaa/blender/character/groom.py) and
## builds one mesh of ribbons that hair.gdshader turns to the camera and lights fibre by fibre.
##
## Give it a ShaderMaterial with hair.gdshader as material_override and set its width, roughness and tint there. Roots
## sit on the skin, so make the node a child of the head it was groomed on (at the same place, unscaled).
##
## File: "AHR3", then little-endian uint32 strands and points per strand, float32 bounds minimum (3) and size (3), then per
## strand its colour (3 bytes, sRGB) and the low byte of the face rig triangle it stands on, its skin normal (3 int8) and
## the high byte, then points as uint16 x 3 in the bounds, then per point the light that reaches it through the
## hair about it: its share from all round (a byte) and the way it comes from (3 int8, see groom.openness).

## It has a new mesh: another groom, or another share of its strands.
signal rebuilt

const MAGIC := "AHR3"
const OLD_MAGIC := "AHR2"  # without the light: none of it is hidden
const SHADER := "res://addons/aaa_character/shaders/hair.gdshader"
const USUAL := 0.25  # `density` unless a game asks for more

# As hair.gdshader has them. It leaves out more of the strands the thinner they get on the screen, and the levels of detail leave
# those out of the mesh as well. So nothing is seen of a change of level.
const WIDTH := 0.00008
const MIN_PIXELS := 0.45
const MIN_SHARE := 0.05
const FADE := 1.08
const SAFE := 1.15  # how much farther than it could be a level begins: the engine goes by the nearest of it, and it swings
const SHARES: Array[float] = [0.6, 0.36, 0.22, 0.13, 0.08]  # of the strands that are built
const STRAIGHT := 0.35  # pixels that a strand may be off when points of it are left out
const BENDS := 0.1  # metres: the radius of the tightest bow that hair swings into

## The groom to draw.
@export_file("*.hair") var groom := "":
	set(value):
		groom = value
		if is_inside_tree():
			rebuild()
## Share of the groom's strands to build. Those built are drawn wider, for the ones left out too, so the hair stays as full;
## from about 1.5 m away it looks the same. 1 is every strand, for close-ups: 160 MB a head.
@export_range(0.01, 1.0, 0.01) var density := USUAL:
	set(value):
		density = value
		if is_inside_tree():
			rebuild()


## All hair is built at once and not on another thread, some tenths of a second in which the game stands still: for films and
## tests, which have to be the same each time. Otherwise what was drawn before stays until the new hair is there.
static var at_once := false

## Points along each strand of the groom that is drawn.
var points := 0
## The groom that is drawn, and the share of it. `groom` and `density` say what was asked for last.
var drawn := ""
var drawn_density := 0.0

var _next: Build  # that it waits for
var _left := false  # it left the tree before that was there


## A mesh that somebody asked for. Everybody who asks for the same one gets the same.
class Build:
	signal ended
	var key: String
	var aside: AaaAside  # that it is built in; none if it was there
	var mesh: ArrayMesh
	var wanted := 0
	var done := false


static var _building := {}  # by what they are of
static var _built := {}  # those that somebody still has, as WeakRefs


func _enter_tree() -> void:
	if _left:
		rebuild()
	elif mesh != null:
		fit_levels()  # it may be another viewport


func _exit_tree() -> void:
	_left = _next != null
	_let_go()


func _ready() -> void:
	rebuild()


## Whether it still waits for the hair that was asked for last.
func is_building() -> bool:
	return _next != null


func rebuild() -> void:
	_let_go()
	_left = false
	if material_override == null:
		var material := ShaderMaterial.new()
		material.shader = load(SHADER)
		material_override = material
	if groom == "":
		_show(null)
		return
	var one := want(groom, density, at_once)
	if one.done:
		_show(one.mesh)
		return
	_next = one
	_next.ended.connect(_take, CONNECT_ONE_SHOT)


## Asks for the mesh of a groom, which is built on another thread unless it is there or wanted `now`. Whoever asks may give it
## up with `give_up` before it is done.
static func want(path: String, share: float, now := false) -> Build:
	var key := "%s %s %d" % [path, share, FileAccess.get_modified_time(path)]
	var there: ArrayMesh = _built[key].get_ref() if _built.has(key) else null
	if there == null and not now and _building.has(key):
		_building[key].wanted += 1
		return _building[key]
	var one := Build.new()
	one.key = key
	one.wanted = 1
	one.mesh = there
	if there == null and now:
		one.mesh = build(path, share)
		_keep(key, one.mesh)
	one.done = there != null or now
	if one.done:
		return one
	_building[key] = one
	one.aside = AaaAside.begin(func(aside: AaaAside) -> void: one.mesh = build(path, share, aside))
	one.aside.ended.connect(func() -> void:
		if _building.get(key) == one:
			_building.erase(key)
			_keep(key, one.mesh)
		one.done = true
		one.ended.emit(), CONNECT_ONE_SHOT)
	return one


## What nobody wants any more ends early.
static func give_up(one: Build) -> void:
	one.wanted -= 1
	if one.wanted > 0 or one.done:
		return
	one.aside.stop = true
	if _building.get(one.key) == one:
		_building.erase(one.key)


static func _keep(key: String, made: ArrayMesh) -> void:
	for other: String in _built.keys():
		if _built[other].get_ref() == null:
			_built.erase(other)
	if made != null:
		_built[key] = weakref(made)


func _take() -> void:
	var made := _next.mesh
	_next = null
	_show(made)


func _let_go() -> void:
	if _next == null:
		return
	_next.ended.disconnect(_take)
	give_up(_next)
	_next = null


func _show(made: ArrayMesh) -> void:
	mesh = made
	points = made.get_meta(&"points") if made != null else 0
	drawn = groom if made != null else ""
	drawn_density = density
	fit_levels()
	rebuilt.emit()


## Has to be called when the material is given another width, `min_pixels` or `min_share`, or the viewport another
## `mesh_lod_threshold` or a `scaling_3d_scale` over 1: how far away which strands are left out goes by that.
func fit_levels() -> void:
	var material := material_override as ShaderMaterial
	var given := func(name_: StringName, usual: float) -> float:
		var value: Variant = material.get_shader_parameter(name_) if material != null else null
		return usual if value == null else float(value)
	lod_bias = maxf(given.call(&"width", WIDTH) / WIDTH * MIN_PIXELS / maxf(given.call(&"min_pixels", MIN_PIXELS), 1e-3), 1e-3)
	if given.call(&"min_share", MIN_SHARE) > MIN_SHARE or given.call(&"min_pixels", MIN_PIXELS) <= 0.0:
		lod_bias = 1e6  # all of them are always seen
	elif is_inside_tree():  # a game that wants coarser meshes, or draws more pixels than it shows, sees the same strands all the same
		var view := get_viewport()
		lod_bias *= maxf(view.mesh_lod_threshold, 1.0) * maxf(view.scaling_3d_scale, 1.0)


## Which of a groom's strands are built if a share of them is, by their numbers in the file.
static func picked(strands: int, share: float) -> PackedInt32Array:
	var out := PackedInt32Array()
	out.resize(clampi(roundi(strands * share), 1, strands))
	if out.size() == strands:
		for i in strands:
			out[i] = i
		return out
	# Neighbours in the file are neighbours on the head: one out of every few, or parts of it would be bare.
	var random := RandomNumberGenerator.new()
	random.seed = 2
	var few := strands / float(out.size())
	for i in out.size():
		out[i] = mini(int((i + random.randf()) * few), strands - 1)
	return out


## The ribbon mesh of a groom file, or null (with an error) if the file is missing or not a groom. On another thread, null as
## well as soon as `aside` is asked to stop.
static func build(path: String, share: float = USUAL, aside: AaaAside = null) -> ArrayMesh:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		push_error("AaaHair: cannot open %s" % path)
		return null
	var kind := file.get_buffer(4).get_string_from_ascii() if file.get_length() >= 36 else ""
	if kind != MAGIC and kind != OLD_MAGIC:
		push_error("AaaHair: %s is not a groom" % path)
		return null
	var strands := file.get_32()
	var points := file.get_32()
	var bytes := 10 if kind == MAGIC else 6
	if points < 2 or file.get_length() != 36 + strands * 8 + strands * points * bytes:
		push_error("AaaHair: %s is damaged" % path)
		return null
	var low := Vector3(file.get_float(), file.get_float(), file.get_float())
	var size := Vector3(file.get_float(), file.get_float(), file.get_float())
	var heads := file.get_buffer(strands * 8)
	var body := file.get_buffer(strands * points * 6)
	var light := PackedByteArray()
	if kind == MAGIC:
		light = file.get_buffer(strands * points * 4)
	else:
		light.resize(strands * points * 4)
		for i in strands * points:
			light[i * 4] = 255

	var some := picked(strands, share)
	var count := some.size()
	var few := strands / float(count)
	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var tangents := PackedFloat32Array()
	var colours := PackedColorArray()
	var sides := PackedVector2Array()
	var randoms := PackedVector2Array()
	var offsets := PackedByteArray()  # from the root, as four halves
	var ways := PackedByteArray()  # where the light comes from, as four signed bytes
	var indices := PackedInt32Array()
	var total := count * points * 2
	vertices.resize(total)
	normals.resize(total)
	tangents.resize(total * 4)
	colours.resize(total)
	sides.resize(total)
	randoms.resize(total)
	offsets.resize(total * 8)
	ways.resize(total * 4)
	indices.resize(count * (points - 1) * 6)
	var random := RandomNumberGenerator.new()
	random.seed = 1
	var line := PackedVector3Array()
	line.resize(points)
	var step := size / 65535.0
	for s in count:
		if aside != null and aside.stop:
			return null
		var from := some[s]
		var head := from * 8
		var colour := Color8(heads[head], heads[head + 1], heads[head + 2])
		var normal := Vector3(heads.decode_s8(head + 4), heads.decode_s8(head + 5), heads.decode_s8(head + 6)).normalized()
		var chance := Vector2(random.randf(), heads[head + 3] + 256 * heads[head + 7])
		for p in points:
			var at := (from * points + p) * 6
			line[p] = low + step * Vector3(body.decode_u16(at), body.decode_u16(at + 2), body.decode_u16(at + 4))
		for p in points:
			var offset := line[p] - line[0]
			var direction := (line[mini(p + 1, points - 1)] - line[maxi(p - 1, 0)]).normalized()
			var lit := (from * points + p) * 4
			colour.a8 = light[lit]
			for side in 2:
				var v := (s * points + p) * 2 + side
				vertices[v] = line[p]
				normals[v] = normal
				tangents[v * 4] = direction.x
				tangents[v * 4 + 1] = direction.y
				tangents[v * 4 + 2] = direction.z
				tangents[v * 4 + 3] = 1.0
				colours[v] = colour
				sides[v] = Vector2((side * 2.0 - 1.0) * few, p / float(points - 1))
				randoms[v] = chance
				ways[v * 4] = light[lit + 1]
				ways[v * 4 + 1] = light[lit + 2]
				ways[v * 4 + 2] = light[lit + 3]
				offsets.encode_half(v * 8, offset.x)
				offsets.encode_half(v * 8 + 2, offset.y)
				offsets.encode_half(v * 8 + 4, offset.z)
			if p < points - 1:
				var i := (s * (points - 1) + p) * 6
				var v := (s * points + p) * 2
				indices[i] = v
				indices[i + 1] = v + 1
				indices[i + 2] = v + 2
				indices[i + 3] = v + 1
				indices[i + 4] = v + 3
				indices[i + 5] = v + 2
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_TANGENT] = tangents
	arrays[Mesh.ARRAY_COLOR] = colours
	arrays[Mesh.ARRAY_TEX_UV] = sides
	arrays[Mesh.ARRAY_TEX_UV2] = randoms
	arrays[Mesh.ARRAY_CUSTOM0] = offsets
	arrays[Mesh.ARRAY_CUSTOM1] = ways
	arrays[Mesh.ARRAY_INDEX] = indices
	var levels := _levels(vertices, randoms, indices, points, few, aside)
	if aside != null and aside.stop:
		return null
	var format := Mesh.ARRAY_CUSTOM_RGBA_HALF << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT
	format |= Mesh.ARRAY_CUSTOM_RGBA8_SNORM << Mesh.ARRAY_FORMAT_CUSTOM1_SHIFT
	var out := ArrayMesh.new()
	out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], levels, format)
	out.set_meta(&"points", points)
	return out


## The lighter ones: fewer strands, and then fewer points of each. By the size in metres that is a pixel where each begins.
static func _levels(vertices: PackedVector3Array, randoms: PackedVector2Array, all: PackedInt32Array, points: int, few: float, aside: AaaAside) -> Dictionary:
	var out := {}
	var count := vertices.size() / (2 * points)
	# How far a strand is off when only one point in so many is drawn, for all but one in a hundred of them.
	var strides := {1: 0.0}
	for stride: int in [2, 4]:
		if points < 3 * stride:
			break
		var off := PackedFloat32Array()
		for s in range(0, count, maxi(count / 400, 1)):
			var most := 0.0
			var long := 0.0
			for p in points - 1:
				var from := p - p % stride
				var to := mini(from + stride, points - 1)
				var at := vertices[2 * (s * points + p)]
				long += at.distance_to(vertices[2 * (s * points + p + 1)])
				most = maxf(most, at.distance_to(Geometry3D.get_closest_point_to_segment(at, vertices[2 * (s * points + from)], vertices[2 * (s * points + to)])))
			# However straight it was combed, it bends when it moves.
			off.append(maxf(most, pow(long * stride / (points - 1), 2.0) / (8.0 * BENDS)))
		off.sort()
		strides[stride] = maxf(off[int(0.99 * (off.size() - 1))], 1e-6) / STRAIGHT
	var least := minf(FADE * MIN_SHARE * few, 1.0)
	var begins := []  # metres to a pixel, share of the strands
	for share: float in SHARES + [least]:
		if share >= least and share < 1.0:
			begins.append([SAFE * FADE * WIDTH * few / (MIN_PIXELS * share), share])
	for stride: int in strides:
		if stride > 1:
			begins.append([strides[stride], 1.0])
	begins.sort()
	for i in range(begins.size() - 2, -1, -1):  # two that begin at nearly the same place are one
		if begins[i + 1][0] < 1.1 * begins[i][0]:
			begins[i + 1][1] = minf(begins[i][1], begins[i + 1][1])
			begins.remove_at(i)
	for one: Array in begins:
		var share := 1.0
		for other: Array in begins:
			share = minf(share, other[1]) if other[0] <= one[0] else share
		var stride := 1
		for other: int in strides:
			stride = other if strides[other] <= one[0] else stride
		var indices := PackedInt32Array()
		for s in count:
			if aside != null and aside.stop:
				return {}
			if randoms[2 * s * points].x >= share:
				continue
			if stride == 1:
				indices.append_array(all.slice(s * (points - 1) * 6, (s + 1) * (points - 1) * 6))
				continue
			for p in range(0, points - 1, stride):
				var v := (s * points + p) * 2
				var w := (s * points + mini(p + stride, points - 1)) * 2
				indices.append_array(PackedInt32Array([v, v + 1, w, v + 1, w + 1, w]))
		if not indices.is_empty():
			out[one[0]] = indices
	return out
