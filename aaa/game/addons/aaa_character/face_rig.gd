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
var _parameters := {}
var _materials: Array[ShaderMaterial] = []
var _corners: Image
var _rest: Image


## The rig in a file, or null (with an error) if it is missing or not one.
static func load_file(path: String) -> AaaFaceRig:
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
	var rig := AaaFaceRig.new()
	rig.expressions = count
	rig._parameters = {
		"rig_corners": _texture(corner_rows, Image.FORMAT_RGBAF, body.slice(0, corner_bytes)),
		"rig_rest": _texture(rows, Image.FORMAT_RGBAF, body.slice(corner_bytes, corner_bytes + rest_bytes)),
		"rig_moves": _texture(move_rows, Image.FORMAT_RGBAH, body.slice(corner_bytes + rest_bytes)),
		"rig_rows": rows,
	}
	return rig


static func _texture(rows: int, format: Image.Format, bytes: PackedByteArray) -> ImageTexture:
	return ImageTexture.create_from_image(Image.create_from_data(WIDE, rows, false, format, bytes))


## Makes a material (whose shader includes rig.gdshaderinc) follow this rig.
func drive(material: ShaderMaterial) -> void:
	for key: String in _parameters:
		material.set_shader_parameter(key, _parameters[key])
	_materials.append(material)


## Shows the face with these strengths, one for each expression in the file's order.
func pose(strengths: PackedFloat32Array) -> void:
	var used := []
	for i in mini(strengths.size(), expressions):
		if absf(strengths[i]) > 0.001:
			used.append(Vector2(i, strengths[i]))
	if used.size() > MOST:
		used.sort_custom(func(a: Vector2, b: Vector2) -> bool: return absf(a.y) > absf(b.y))
	var packed := PackedVector2Array(used.slice(0, MOST))
	packed.resize(MOST)
	for material in _materials:
		material.set_shader_parameter("rig_used", mini(used.size(), MOST))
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
