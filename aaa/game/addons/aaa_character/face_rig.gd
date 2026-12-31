@tool
class_name AaaFaceRig
extends RefCounted
## A head's expressions (head.rig, written by aaa/blender/character/expressions.py) as textures for rig.gdshaderinc, and
## the materials that use them.
##
## File: "ARG1", little-endian uint32 triangles, vertices, expressions and byte length, then that many bytes behind zlib:
## corners (RGBA float), rest positions and how far each follows the neck (RGBA float), and for each expression movements
## and turns (RGBA half), 4096 wide.

const MAGIC := "ARG1"
const WIDE := 4096
## Most expressions at once: the strongest win. As RIG_MOST in rig.gdshaderinc.
const MOST := 16

var expressions := 0
var _tables: Tables
var _parameters := {}
var _materials: Array[ShaderMaterial] = []
var _corners: Image
var _rest: Image
## Three rotating buffers so mutating the next slot never triggers Copy-on-Write against ShaderMaterial.param_cache
## or RenderingServer's MaterialStorage::params holding the previous frame's Variant reference.
var _packed_ring: Array[PackedVector2Array] = []
var _ring_idx := 0


func _init() -> void:
	for _i in 3:
		var buf := PackedVector2Array()
		buf.resize(MOST)
		_packed_ring.append(buf)


## What is in the file: the same for everybody with this face.
class Tables:
	var expressions := 0
	var parameters := {}


static var _known := {}  # those that somebody still has, by file, as WeakRefs


## The rig in a file, or null (with an error) if it is missing or not one.
static func load_file(path: String) -> AaaFaceRig:
	var tables: Tables = _known[_key(path)].get_ref() if _known.has(_key(path)) else null
	if tables == null:
		tables = read(path)
		if tables == null:
			return null
		keep(path, tables)
	var rig := AaaFaceRig.new()
	rig._tables = tables
	rig.expressions = tables.expressions
	rig._parameters = tables.parameters
	return rig


## From the main thread: as long as somebody holds on to them, `load_file` takes no time.
static func keep(path: String, tables: Tables) -> void:
	for other: String in _known.keys():
		if _known[other].get_ref() == null:
			_known.erase(other)
	_known[_key(path)] = weakref(tables)


static func _key(path: String) -> String:
	return "%s %d" % [path, FileAccess.get_modified_time(path)]


## The long part of `load_file`, which may go on on another thread.
static func read(path: String) -> Tables:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		push_error("AaaFaceRig: cannot open %s" % path)
		return null
	if file.get_length() < 20 or file.get_buffer(4).get_string_from_ascii() != MAGIC:
		push_error("AaaFaceRig: %s is not a face rig" % path)
		return null
	var corner_rows := ceili(file.get_32() / float(WIDE))
	var rows := ceili(file.get_32() / float(WIDE))
	var count := file.get_32()
	var length := file.get_32()
	var corner_bytes := corner_rows * WIDE * 16
	var rest_bytes := rows * WIDE * 16
	var move_rows := count * 2 * rows
	var body := PackedByteArray()
	if length == corner_bytes + rest_bytes + move_rows * WIDE * 8:
		body = file.get_buffer(file.get_length() - 20).decompress(length, FileAccess.COMPRESSION_DEFLATE)
	if body.size() != length or length == 0:
		push_error("AaaFaceRig: %s is damaged" % path)
		return null
	var out := Tables.new()
	out.expressions = count
	out.parameters = {
		"rig_corners": _texture(corner_rows, Image.FORMAT_RGBAF, body.slice(0, corner_bytes)),
		"rig_rest": _texture(rows, Image.FORMAT_RGBAF, body.slice(corner_bytes, corner_bytes + rest_bytes)),
		"rig_moves": _texture(move_rows, Image.FORMAT_RGBAH, body.slice(corner_bytes + rest_bytes)),
		"rig_rows": rows,
	}
	return out


static func _texture(rows: int, format: Image.Format, bytes: PackedByteArray) -> ImageTexture:
	return ImageTexture.create_from_image(Image.create_from_data(WIDE, rows, false, format, bytes))


## Makes a material (whose shader includes rig.gdshaderinc) follow this rig.
func drive(material: ShaderMaterial) -> void:
	for key: String in _parameters:
		material.set_shader_parameter(key, _parameters[key])
	_materials.append(material)


## Shows the face with these strengths, one for each expression in the file's order.
## Zero heap allocations per call: rotates a 3-slot ring to avoid PackedVector2Array Copy-on-Write when passed to
## ShaderMaterial.set_shader_parameter().
func pose(strengths: PackedFloat32Array) -> void:
	var packed := _packed_ring[_ring_idx]
	_ring_idx = (_ring_idx + 1) % 3
	var count := 0
	var limit := mini(strengths.size(), expressions)
	for i in limit:
		var s := strengths[i]
		var mag := absf(s)
		if mag <= 0.001:
			continue
		if count < MOST:
			packed[count] = Vector2(i, s)
			count += 1
		else:
			var min_idx := 0
			var min_mag := absf(packed[0].y)
			for j in range(1, MOST):
				var m := absf(packed[j].y)
				if m < min_mag:
					min_mag = m
					min_idx = j
			if mag > min_mag:
				packed[min_idx] = Vector2(i, s)
	for j in range(count, MOST):
		packed[j] = Vector2.ZERO
	for material in _materials:
		material.set_shader_parameter("rig_used", count)
		material.set_shader_parameter("rig_strength", packed)


## Moves the end of the neck against the head, in the head's own space; the skin between them bends.
func bend_neck(movement: Transform3D) -> void:
	for material in _materials:
		material.set_shader_parameter("rig_neck_moved", not movement.is_equal_approx(Transform3D.IDENTITY))
		material.set_shader_parameter("rig_neck", Projection(movement))


## How much a triangle of the rig goes with the neck: 0 for the head, 1 for the end of the neck.
func neck_share(triangle: int) -> float:
	if _corners == null:
		_corners = (_parameters.rig_corners as ImageTexture).get_image()
		_rest = (_parameters.rig_rest as ImageTexture).get_image()
	var corner := _corners.get_pixel(triangle % WIDE, triangle / WIDE)
	var out := 0.0
	for number: float in [corner.r, corner.g, corner.b]:
		var at := roundi(number)
		out += _rest.get_pixel(at % WIDE, at / WIDE).a / 3.0
	return out
