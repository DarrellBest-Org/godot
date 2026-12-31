@tool
class_name AaaCubeLut
extends ResourceFormatLoader
## Loads a colourist's look, a .cube file as DaVinci Resolve writes it, as the Texture3D that
## `Environment.adjustment_color_correction` takes: `environment.adjustment_color_correction = load("res://look.cube")`.
## Godot finds this loader by its class name, so nothing needs switching on.
##
## The look works on the finished picture (sRGB in, sRGB out, 0 to 1), after the tonemapper. Resolve's 1D shaper, 3D
## table and input ranges are all read, and Adobe's DOMAIN_MIN and DOMAIN_MAX.
##
## The table is resampled on the way in. Godot reads the texture at the colour itself, so 0 and 1 land on the texture's
## edges, where a .cube means the middles of its first and last entries. Handed over as it is, a 17-entry table is off
## by up to half an entry, 3 % of the range. Here each texel holds the look's own answer at the colour Godot reads it
## for, except the first and last, which hold black's and white's so that both stay exact.
##
## The texture is 8 bits a channel on purpose: a viewport with `use_hdr_2d` relies on reading it as sRGB, which Godot
## only does for 8-bit formats.

const SIZE := 64  ## Texels a side: 1 MB, and at most half a step of 64 off beside black and white.
const MAX_TABLE := 256
const MAX_CURVE := 65536


func _get_recognized_extensions() -> PackedStringArray:
	return ["cube"]


func _handles_type(type: StringName) -> bool:
	return ClassDB.is_parent_class(&"ImageTexture3D", type)


func _get_resource_type(path: String) -> String:
	return "ImageTexture3D" if path.get_extension().to_lower() == "cube" else ""


func _load(path: String, _original_path: String, _use_sub_threads: bool, _cache_mode: int) -> Variant:
	var text := FileAccess.get_file_as_string(path)
	if text.is_empty():
		push_error("AaaCubeLut: %s is empty or cannot be read" % path)
		return ERR_FILE_CANT_READ
	var table := parse(text)
	if table.has("error"):
		push_error("AaaCubeLut: %s: %s" % [path, table["error"]])
		return ERR_PARSE_ERROR
	return texture_of(table)


## A .cube file's tables: `curve` and `cube` (PackedVector3Array, either may be empty), `cube_size`, and the inputs their
## first and last entries stand for (`curve_low`, `curve_high`, `cube_low`, `cube_high`). Or `error`, saying what is wrong.
static func parse(text: String) -> Dictionary:
	var sizes := {"LUT_1D_SIZE": 0, "LUT_3D_SIZE": 0}
	var ranges := {
		"DOMAIN_MIN": Vector3.ZERO, "DOMAIN_MAX": Vector3.ONE,
		"LUT_1D_INPUT_RANGE": Vector2(0.0, 1.0), "LUT_3D_INPUT_RANGE": Vector2(0.0, 1.0),
	}
	var given := {}
	var rows := PackedVector3Array()
	var number := 0
	for raw in text.split("\n"):
		number += 1
		var line := raw.replace("\t", " ").strip_edges()
		if line.is_empty() or line.begins_with("#"):
			continue
		var words := line.split(" ", false)
		if words[0] == "TITLE":
			continue
		var keyword := "" if words[0].is_valid_float() else words[0]
		var values := PackedFloat32Array()
		for word in words.slice(0 if keyword.is_empty() else 1):
			values.append(word.to_float())  # 32 bits: a number too large for them turns infinite here.
			if not word.is_valid_float() or not is_finite(values[-1]):
				return {"error": "line %d: '%s' is not a number a look can hold" % [number, word]}
		var wanted := 1 if sizes.has(keyword) else 2 if keyword.ends_with("_INPUT_RANGE") else 3
		if not keyword.is_empty() and not sizes.has(keyword) and not ranges.has(keyword):
			return {"error": "line %d: unknown keyword %s" % [number, keyword]}
		if not keyword.is_empty() and given.has(keyword):
			return {"error": "line %d: a second %s" % [number, keyword]}
		if not keyword.is_empty() and not rows.is_empty():
			return {"error": "line %d: %s after the first row of colour" % [number, keyword]}
		if values.size() != wanted:
			return {"error": "line %d: %d numbers where %d belong" % [number, values.size(), wanted]}
		if keyword.is_empty():
			rows.append(Vector3(values[0], values[1], values[2]))
		elif sizes.has(keyword):
			var most := MAX_TABLE if keyword == "LUT_3D_SIZE" else MAX_CURVE
			var size := words[1].to_float()  # As written: 32 bits would round 2.00000001 to 2.
			if size != floorf(size) or size < 2 or size > most:
				return {"error": "line %d: %s is a whole number from 2 to %d" % [number, keyword, most]}
			sizes[keyword] = int(size)
			given[keyword] = true
		else:
			ranges[keyword] = Vector2(values[0], values[1]) if wanted == 2 else Vector3(values[0], values[1], values[2])
			given[keyword] = true

	var curve_size: int = sizes["LUT_1D_SIZE"]
	var cube_size: int = sizes["LUT_3D_SIZE"]
	var expected := curve_size + cube_size ** 3
	if expected == 0:
		return {"error": "no LUT_1D_SIZE or LUT_3D_SIZE"}
	if rows.size() != expected:
		return {"error": "%d rows of colour where %d belong" % [rows.size(), expected]}
	var table := {"curve": rows.slice(0, curve_size), "cube": rows.slice(curve_size), "cube_size": cube_size}
	for part: String in ["curve", "cube"]:
		var span: Vector2 = ranges["LUT_1D_INPUT_RANGE" if part == "curve" else "LUT_3D_INPUT_RANGE"]
		var own: bool = given.has("LUT_1D_INPUT_RANGE" if part == "curve" else "LUT_3D_INPUT_RANGE")
		# Adobe's domain is the file's input, so it belongs to whichever table comes first.
		var first := part == "curve" or curve_size == 0
		table[part + "_low"] = Vector3.ONE * span.x if own or not first else ranges["DOMAIN_MIN"]
		table[part + "_high"] = Vector3.ONE * span.y if own or not first else ranges["DOMAIN_MAX"]
		for axis in 3:
			if table[part + "_high"][axis] <= table[part + "_low"][axis]:
				return {"error": "an input range that ends before it starts"}
	return table


## The texture for a `parse`d look (see the class description).
static func texture_of(table: Dictionary) -> ImageTexture3D:
	var inputs := PackedVector3Array()
	for i in SIZE:
		inputs.append(Vector3.ONE * (0.0 if i == 0 else 1.0 if i == SIZE - 1 else (i + 0.5) / SIZE))
	if not (table["curve"] as PackedVector3Array).is_empty():
		inputs = _through_curve(inputs, table["curve"], table["curve_low"], table["curve_high"])

	var count: int = table["cube_size"]
	var colours: PackedVector3Array = table["cube"]
	if count == 0:  # A curve alone: the table that changes nothing, its corners the ends of the range.
		count = 2
		colours = PackedVector3Array()
		for corner in 8:
			colours.append(Vector3(corner & 1, corner >> 1 & 1, corner >> 2))
	# One axis at a time: the red one runs fastest in a .cube and in an image, then green, then blue.
	var stride := 1
	for axis in 3:
		var places := PackedFloat32Array()
		for colour in inputs:
			var span: float = table["cube_high"][axis] - table["cube_low"][axis]
			places.append(clampf((colour[axis] - table["cube_low"][axis]) / span, 0.0, 1.0) * (count - 1))
		colours = _stretch(colours, stride, count, places)
		stride *= SIZE
	return pack(colours, SIZE)


## `colours` (red fastest, then green, then blue) as a texture `size` texels a side, as they are.
static func pack(colours: PackedVector3Array, size: int) -> ImageTexture3D:
	var bytes := PackedByteArray()
	bytes.resize(colours.size() * 4)
	var at := 0
	for colour in colours:
		var level := (colour * 255.0).clampf(0.0, 255.0).round()
		bytes[at] = int(level.x)
		bytes[at + 1] = int(level.y)
		bytes[at + 2] = int(level.z)
		bytes[at + 3] = 255
		at += 4
	var slices: Array[Image] = []
	var slice := size * size * 4
	for z in size:
		slices.append(Image.create_from_data(
			size, size, false, Image.FORMAT_RGBA8, bytes.slice(z * slice, (z + 1) * slice)))
	var texture := ImageTexture3D.new()
	texture.create(Image.FORMAT_RGBA8, size, size, size, false, slices)
	return texture


static func _through_curve(
	inputs: PackedVector3Array, curve: PackedVector3Array, low: Vector3, high: Vector3
) -> PackedVector3Array:
	var out := PackedVector3Array()
	for colour in inputs:
		var place := ((colour - low) / (high - low)).clampf(0.0, 1.0) * (curve.size() - 1)
		var through := Vector3.ZERO
		for axis in 3:
			var index := mini(int(place[axis]), curve.size() - 2)
			through[axis] = lerpf(curve[index][axis], curve[index + 1][axis], place[axis] - index)
		out.append(through)
	return out


## `colours` with one axis (`count` long, its neighbours `stride` apart) read at `places` along it.
static func _stretch(
	colours: PackedVector3Array, stride: int, count: int, places: PackedFloat32Array
) -> PackedVector3Array:
	var out := PackedVector3Array()
	@warning_ignore("integer_division")
	var blocks := colours.size() / (stride * count)
	out.resize(blocks * places.size() * stride)
	var at := 0
	for block in blocks:
		for place in places:
			var index := mini(int(place), count - 2)
			var share := place - index
			var from := (block * count + index) * stride
			for i in range(from, from + stride):
				out[at] = colours[i].lerp(colours[i + stride], share)
				at += 1
	return out
