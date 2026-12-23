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
var _packed := PackedVector2Array()


func _init() -> void:
	_packed.resize(MOST)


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
## Zero heap allocations per call: selects up to MOST strongest active shapes in place.
func pose(strengths: PackedFloat32Array) -> void:
	var count := 0
	var limit := mini(strengths.size(), expressions)
	for i in limit:
		var s := strengths[i]
		var mag := absf(s)
		if mag <= 0.001:
			continue
		if count < MOST:
			_packed[count] = Vector2(i, s)
			count += 1
		else:
			var min_idx := 0
			var min_mag := absf(_packed[0].y)
			for j in range(1, MOST):
				var m := absf(_packed[j].y)
				if m < min_mag:
					min_mag = m
					min_idx = j
			if mag > min_mag:
				_packed[min_idx] = Vector2(i, s)
	for j in range(count, MOST):
		_packed[j] = Vector2.ZERO
	for material in _materials:
		material.set_shader_parameter("rig_used", count)
		material.set_shader_parameter("rig_strength", _packed)


## Moves the end of the neck against the head, in the head's own space; the skin between them bends.
func bend_neck(movement: Transform3D) -> void:
	for material in _materials:
		material.set_shader_parameter("rig_neck_moved", not movement.is_equal_approx(Transform3D.IDENTITY))
		material.set_shader_parameter("rig_neck", Projection(movement))
