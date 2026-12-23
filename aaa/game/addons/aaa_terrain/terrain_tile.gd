class_name AaaTerrainTile
extends RefCounted
## One square height-field tile of `(tile_cells + 1) x (tile_cells + 1)` vertices plus helpers for exact bilinear
## sampling, border-seamless normals, and 16-bit PNG / EXR height image decoding.
##
## Adjacent tiles duplicate their shared edge vertices (`lx = tile_cells` matches neighbor `lx = 0`), so linear
## sampling inside any tile produces zero seams across tile boundaries.

const PNG_SIG := [137, 80, 78, 71, 13, 10, 26, 10]

var coord := Vector2i.ZERO
var cells := 128
var samples := 129
var heights := PackedFloat32Array()
## RGBA8: R = nx * 0.5 + 0.5, G = nz * 0.5 + 0.5, B = 0, A = hole mask (255 = hole, 0 = solid).
var normals_holes := PackedByteArray()
## RGBA8 material weights for layers 0..3 (sum across weights_a + weights_b = 255).
var weights_a := PackedByteArray()
## RGBA8 material weights for layers 4..7.
var weights_b := PackedByteArray()
## Layer index in the GPU `Texture2DArray` pool (`0` when not resident on GPU).
var gpu_slot := 0
## True when edited so unloaded tiles retain modifications in the backing store.
var dirty := false


## Allocates buffers once for `tile_cells` cells per side (`(tile_cells + 1)^2` vertices). Reused when pooled.
func allocate(tile_cells: int) -> void:
	cells = tile_cells
	samples = tile_cells + 1
	var count := samples * samples
	heights.resize(count)
	normals_holes.resize(count * 4)
	weights_a.resize(count * 4)
	weights_b.resize(count * 4)


## Resets metadata for pooled reuse without reallocating the packed buffers.
func reset(tile_coord: Vector2i) -> void:
	coord = tile_coord
	gpu_slot = 0
	dirty = false


## Fills default flat ground (height 0 m, upward normal, no holes, layer 0 = 1.0).
func fill_flat(base_height: float = 0.0) -> void:
	heights.fill(base_height)
	var count := samples * samples
	for i in count:
		var o := i * 4
		normals_holes[o] = 128
		normals_holes[o + 1] = 128
		normals_holes[o + 2] = 0
		normals_holes[o + 3] = 0
		weights_a[o] = 255
		weights_a[o + 1] = 0
		weights_a[o + 2] = 0
		weights_a[o + 3] = 0
		weights_b[o] = 0
		weights_b[o + 1] = 0
		weights_b[o + 2] = 0
		weights_b[o + 3] = 0


## Exact bilinear height (metres) at tile-local cell coordinates `(lx, lz)` in `[0, cells]`.
func sample_height_local(lx: float, lz: float) -> float:
	var cx := clampf(lx, 0.0, float(cells))
	var cz := clampf(lz, 0.0, float(cells))
	var x0 := mini(int(floor(cx)), cells - 1)
	var z0 := mini(int(floor(cz)), cells - 1)
	var fx := cx - float(x0)
	var fz := cz - float(z0)
	var row0 := z0 * samples
	var row1 := row0 + samples
	var h00 := heights[row0 + x0]
	var h10 := heights[row0 + x0 + 1]
	var h01 := heights[row1 + x0]
	var h11 := heights[row1 + x0 + 1]
	var hx0 := h00 + (h10 - h00) * fx
	var hx1 := h01 + (h11 - h01) * fx
	return hx0 + (hx1 - hx0) * fz


## Exact analytical unit normal of the bilinear height surface at tile-local `(lx, lz)` in `[0, cells]`.
func sample_normal_local(lx: float, lz: float, cell_size: float) -> Vector3:
	var cx := clampf(lx, 0.0, float(cells))
	var cz := clampf(lz, 0.0, float(cells))
	var x0 := mini(int(floor(cx)), cells - 1)
	var z0 := mini(int(floor(cz)), cells - 1)
	var fx := cx - float(x0)
	var fz := cz - float(z0)
	var row0 := z0 * samples
	var row1 := row0 + samples
	var h00 := heights[row0 + x0]
	var h10 := heights[row0 + x0 + 1]
	var h01 := heights[row1 + x0]
	var h11 := heights[row1 + x0 + 1]
	var dh_dx := ((1.0 - fz) * (h10 - h00) + fz * (h11 - h01)) / cell_size
	var dh_dz := ((1.0 - fx) * (h01 - h00) + fx * (h11 - h10)) / cell_size
	return Vector3(-dh_dx, 1.0, -dh_dz).normalized()


## Bilinearly sampled hole mask in `[0, 1]` at tile-local `(lx, lz)` (matches fragment shader `hole > 0.5`).
func sample_hole_local(lx: float, lz: float) -> float:
	var cx := clampf(lx, 0.0, float(cells))
	var cz := clampf(lz, 0.0, float(cells))
	var x0 := mini(int(floor(cx)), cells - 1)
	var z0 := mini(int(floor(cz)), cells - 1)
	var fx := cx - float(x0)
	var fz := cz - float(z0)
	var row0 := z0 * samples
	var row1 := row0 + samples
	var m00 := float(normals_holes[(row0 + x0) * 4 + 3]) / 255.0
	var m10 := float(normals_holes[(row0 + x0 + 1) * 4 + 3]) / 255.0
	var m01 := float(normals_holes[(row1 + x0) * 4 + 3]) / 255.0
	var m11 := float(normals_holes[(row1 + x0 + 1) * 4 + 3]) / 255.0
	return lerpf(lerpf(m00, m10, fx), lerpf(m01, m11, fx), fz)


## Recomputes central-difference normals for every vertex in the tile, preserving existing hole mask bytes.
## `border_height_fn(gx, gz)` supplies heights one cell outside the tile so normals have zero seams across edges.
func recompute_normals(cell_size: float, border_height_fn: Callable) -> void:
	var inv_2s := 1.0 / (2.0 * cell_size)
	var gx0 := coord.x * cells
	var gz0 := coord.y * cells
	for z in samples:
		var row := z * samples
		for x in samples:
			var hl: float = heights[row + x - 1] if x > 0 else float(border_height_fn.call(gx0 + x - 1, gz0 + z))
			var hr: float = heights[row + x + 1] if x < cells else float(border_height_fn.call(gx0 + x + 1, gz0 + z))
			var hd: float = heights[row - samples + x] if z > 0 else float(border_height_fn.call(gx0 + x, gz0 + z - 1))
			var hu: float = heights[row + samples + x] if z < cells else float(border_height_fn.call(gx0 + x, gz0 + z + 1))
			var dh_dx := (hr - hl) * inv_2s
			var dh_dz := (hu - hd) * inv_2s
			var inv_len := 1.0 / sqrt(dh_dx * dh_dx + 1.0 + dh_dz * dh_dz)
			var nx := -dh_dx * inv_len
			var nz := -dh_dz * inv_len
			var o := (row + x) * 4
			normals_holes[o] = clampi(roundi((nx * 0.5 + 0.5) * 255.0), 0, 255)
			normals_holes[o + 1] = clampi(roundi((nz * 0.5 + 0.5) * 255.0), 0, 255)


## Decodes a height image (`Image`, 16-bit PNG path, or EXR/image path) into float32 metres
## (`raw * height_scale + height_offset`). Returns `{"ok": true, "width", "height", "heights"}` or `{"ok": false, "error"}`.
static func decode_height_image(source: Variant, height_scale: float, height_offset: float) -> Dictionary:
	if source is String:
		var path := ProjectSettings.globalize_path(source as String)
		if not FileAccess.file_exists(path):
			return {"ok": false, "error": "height image not found: %s" % path}
		if path.to_lower().ends_with(".png"):
			var png16 := _try_decode_png16(path, height_scale, height_offset)
			if not png16.is_empty():
				return png16
		var loaded := Image.load_from_file(path)
		if loaded == null or loaded.is_empty():
			return {"ok": false, "error": "failed to load height image: %s" % path}
		return _decode_godot_image(loaded, height_scale, height_offset)
	if source is Image:
		var img := source as Image
		if img.is_empty():
			return {"ok": false, "error": "height image is empty"}
		return _decode_godot_image(img, height_scale, height_offset)
	return {"ok": false, "error": "expected Image or file path"}


static func _decode_godot_image(img: Image, height_scale: float, height_offset: float) -> Dictionary:
	var rf := img
	if rf.get_format() != Image.FORMAT_RF:
		rf = img.duplicate() as Image
		if rf.is_compressed():
			rf.decompress()
		rf.convert(Image.FORMAT_RF)
	var raw := rf.get_data().to_float32_array()
	var n := raw.size()
	var out := PackedFloat32Array()
	out.resize(n)
	for i in n:
		out[i] = raw[i] * height_scale + height_offset
	return {"ok": true, "width": rf.get_width(), "height": rf.get_height(), "heights": out}


## Exact 16-bit PNG decoder (color types 0, 2, 4, 6; bit depth 16) so full 1/65535 precision is preserved even if the
## engine's PNG loader strips 16-bit images to 8-bit. Returns `{}` for 8-bit PNGs (handled by `Image.load_from_file`).
static func _try_decode_png16(path: String, height_scale: float, height_offset: float) -> Dictionary:
	var bytes := FileAccess.get_file_as_bytes(path)
	if bytes.size() < 33:
		return {}
	for i in 8:
		if bytes[i] != PNG_SIG[i]:
			return {}
	var width := _u32be(bytes, 16)
	var height := _u32be(bytes, 20)
	var bit_depth := bytes[24]
	var color_type := bytes[25]
	var interlace := bytes[28]
	if bit_depth != 16 or interlace != 0:
		return {}
	var channels := 1 if color_type == 0 else (3 if color_type == 2 else (2 if color_type == 4 else (4 if color_type == 6 else 0)))
	if channels == 0:
		return {}
	var idat := PackedByteArray()
	var pos := 8
	while pos + 12 <= bytes.size():
		var clen := _u32be(bytes, pos)
		var ctype := bytes.slice(pos + 4, pos + 8).get_string_from_ascii()
		if pos + 12 + clen > bytes.size():
			break
		if ctype == "IDAT":
			idat.append_array(bytes.slice(pos + 8, pos + 8 + clen))
		elif ctype == "IEND":
			break
		pos += 12 + clen
	var raw := idat.decompress_dynamic(-1, FileAccess.COMPRESSION_DEFLATE)
	var bpp := channels * 2
	var stride := width * bpp
	if raw.size() < height * (stride + 1):
		return {"ok": false, "error": "truncated 16-bit PNG IDAT data"}
	var prev := PackedByteArray()
	prev.resize(stride)
	var cur := PackedByteArray()
	cur.resize(stride)
	var out := PackedFloat32Array()
	out.resize(width * height)
	var inv_65535 := height_scale / 65535.0
	for y in height:
		var row_off := y * (stride + 1)
		var flt := raw[row_off]
		for x in stride:
			var v := raw[row_off + 1 + x]
			var a := cur[x - bpp] if x >= bpp else 0
			var b := prev[x]
			var c := prev[x - bpp] if x >= bpp else 0
			if flt == 1:
				v = (v + a) & 255
			elif flt == 2:
				v = (v + b) & 255
			elif flt == 3:
				v = (v + ((a + b) >> 1)) & 255
			elif flt == 4:
				v = (v + _paeth(a, b, c)) & 255
			cur[x] = v
		var dst := y * width
		for px in width:
			var off := px * bpp
			var u16 := (cur[off] << 8) | cur[off + 1]
			out[dst + px] = float(u16) * inv_65535 + height_offset
		var swap := prev
		prev = cur
		cur = swap
	return {"ok": true, "width": width, "height": height, "heights": out}


static func _u32be(b: PackedByteArray, off: int) -> int:
	return (b[off] << 24) | (b[off + 1] << 16) | (b[off + 2] << 8) | b[off + 3]


static func _paeth(a: int, b: int, c: int) -> int:
	var p := a + b - c
	var pa := absi(p - a)
	var pb := absi(p - b)
	var pc := absi(p - c)
	if pa <= pb and pa <= pc:
		return a
	return b if pb <= pc else c
