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
## the high byte, then points as uint16 x 3 in the bounds, then a byte a point: how much light from all round reaches it
## through the hair about it.

const MAGIC := "AHR3"
const OLD_MAGIC := "AHR2"  # without the light: none of it is hidden
const SHADER := "res://addons/aaa_character/shaders/hair.gdshader"

## The groom to draw.
@export_file("*.hair") var groom := "":
	set(value):
		groom = value
		if is_inside_tree():
			rebuild()
## Share of the groom's strands to build: lower it for characters that are never seen up close.
@export_range(0.01, 1.0, 0.01) var density := 1.0:
	set(value):
		density = value
		if is_inside_tree():
			rebuild()


func _ready() -> void:
	rebuild()


func rebuild() -> void:
	mesh = build(groom, density) if groom != "" else null
	if material_override == null:
		var material := ShaderMaterial.new()
		material.shader = load(SHADER)
		material_override = material


## The ribbon mesh of a groom file, or null (with an error) if the file is missing or not a groom.
static func build(path: String, share: float = 1.0) -> ArrayMesh:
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
	var bytes := 7 if kind == MAGIC else 6
	if points < 2 or file.get_length() != 36 + strands * 8 + strands * points * bytes:
		push_error("AaaHair: %s is damaged" % path)
		return null
	var low := Vector3(file.get_float(), file.get_float(), file.get_float())
	var size := Vector3(file.get_float(), file.get_float(), file.get_float())
	var heads := file.get_buffer(strands * 8)
	var body := file.get_buffer(strands * points * 6)
	var light := PackedByteArray()
	if kind == MAGIC:
		light = file.get_buffer(strands * points)
	else:
		light.resize(strands * points)
		light.fill(255)

	var count := clampi(roundi(strands * share), 1, strands)
	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var tangents := PackedFloat32Array()
	var colours := PackedColorArray()
	var sides := PackedVector2Array()
	var randoms := PackedVector2Array()
	var offsets := PackedByteArray()  # from the root, as four halves
	var indices := PackedInt32Array()
	var total := count * points * 2
	vertices.resize(total)
	normals.resize(total)
	tangents.resize(total * 4)
	colours.resize(total)
	sides.resize(total)
	randoms.resize(total)
	offsets.resize(total * 8)
	indices.resize(count * (points - 1) * 6)
	var random := RandomNumberGenerator.new()
	random.seed = 1
	var line := PackedVector3Array()
	line.resize(points)
	var step := size / 65535.0
	for s in count:
		var head := s * 8
		var colour := Color8(heads[head], heads[head + 1], heads[head + 2])
		var normal := Vector3(heads.decode_s8(head + 4), heads.decode_s8(head + 5), heads.decode_s8(head + 6)).normalized()
		var chance := Vector2(random.randf(), heads[head + 3] + 256 * heads[head + 7])
		for p in points:
			var at := (s * points + p) * 6
			line[p] = low + step * Vector3(body.decode_u16(at), body.decode_u16(at + 2), body.decode_u16(at + 4))
		for p in points:
			var offset := line[p] - line[0]
			var direction := (line[mini(p + 1, points - 1)] - line[maxi(p - 1, 0)]).normalized()
			colour.a8 = light[s * points + p]
			for side in 2:
				var v := (s * points + p) * 2 + side
				vertices[v] = line[p]
				normals[v] = normal
				tangents[v * 4] = direction.x
				tangents[v * 4 + 1] = direction.y
				tangents[v * 4 + 2] = direction.z
				tangents[v * 4 + 3] = 1.0
				colours[v] = colour
				sides[v] = Vector2(side * 2.0 - 1.0, p / float(points - 1))
				randoms[v] = chance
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
	arrays[Mesh.ARRAY_INDEX] = indices
	var format := Mesh.ARRAY_CUSTOM_RGBA_HALF << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT
	var out := ArrayMesh.new()
	out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {}, format)
	return out
