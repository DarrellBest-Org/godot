class_name AaaTerrainTile
extends RefCounted
## One square height-field tile of `(tile_cells + 1) x (tile_cells + 1)` vertices plus helpers for exact bilinear
## sampling, border-seamless normals, and hardened 16-bit PNG / EXR height image decoding.
##
## Adjacent tiles duplicate their shared edge vertices (`lx = tile_cells` matches neighbor `lx = 0`), so linear
## sampling inside any tile produces zero seams across tile boundaries.

const PNG_SIG := [137, 80, 78, 71, 13, 10, 26, 10]
const MAX_PNG_DIM := 16384
const MAX_PNG_PIXELS := 67108864  # 8192 x 8192 cap against decompression/memory bombs

var coord := Vector2i.ZERO
var cells := 128
var samples := 129
var heights := PackedFloat32Array()
## Pre-packed float32 byte view of `heights` (filled off-thread to avoid main-thread conversion allocations).
var height_bytes := PackedByteArray()
## RGBA8: R = nx * 0.5 + 0.5, G = nz * 0.5 + 0.5, B = 0, A = hole mask (255 = hole, 0 = solid).
var normals_holes := PackedByteArray()
## RGBA8 material weights for layers 0..3 (sum across weights_a + weights_b = 255).
var weights_a := PackedByteArray()
## RGBA8 material weights for layers 4..7.
var weights_b := PackedByteArray()
## Finite min/max height (metres) over non-hole vertices, used by physics shapes without NaN AABB poisoning.
var min_height := 0.0
var max_height := 0.0
var has_holes := false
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
	min_height = 0.0
	max_height = 0.0
	has_holes = false


## Fills default flat ground (height 0 m, upward normal, no holes, layer 0 = 1.0).
func fill_flat(base_height: float = 0.0) -> void:
	heights.fill(base_height)
	min_height = base_height
	max_height = base_height
	has_holes = false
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
	height_bytes = heights.to_byte_array()


## Recomputes finite min/max height (excluding holes), `has_holes`, and `height_bytes`.
func refresh_bounds() -> void:
	var lo := INF
	var hi := -INF
	var any_hole := false
	var any_solid := false
	var count := samples * samples
	for i in count:
		if normals_holes[i * 4 + 3] >= 128:
			any_hole = true
		else:
			var h := heights[i]
			if h < lo:
				lo = h
			if h > hi:
				hi = h
			any_solid = true
	has_holes = any_hole
	min_height = lo if any_solid else 0.0
	max_height = hi if any_solid else 0.0
	height_bytes = heights.to_byte_array()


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


## Recomputes central-difference normals only on the 4 outer border rings of the tile (fast refresh when an adjacent
## tile was edited).
func recompute_border_normals(cell_size: float, border_height_fn: Callable) -> void:
	var inv_2s := 1.0 / (2.0 * cell_size)
	var gx0 := coord.x * cells
	var gz0 := coord.y * cells
	for z in samples:
		var row := z * samples
		var x_step := 1 if (z == 0 or z == cells) else cells
		var x := 0
		while x <= cells:
			var hl: float = heights[row + x - 1] if x > 0 else float(border_height_fn.call(gx0 + x - 1, gz0 + z))
			var hr: float = heights[row + x + 1] if x < cells else float(border_height_fn.call(gx0 + x + 1, gz0 + z))
			var hd: float = heights[row - samples + x] if z > 0 else float(border_height_fn.call(gx0 + x, gz0 + z - 1))
			var hu: float = heights[row + samples + x] if z < cells else float(border_height_fn.call(gx0 + x, gz0 + z + 1))
			var dh_dx := (hr - hl) * inv_2s
			var dh_dz := (hu - hd) * inv_2s
			var inv_len := 1.0 / sqrt(dh_dx * dh_dx + 1.0 + dh_dz * dh_dz)
			var o := (row + x) * 4
			normals_holes[o] = clampi(roundi((-dh_dx * inv_len * 0.5 + 0.5) * 255.0), 0, 255)
			normals_holes[o + 1] = clampi(roundi((-dh_dz * inv_len * 0.5 + 0.5) * 255.0), 0, 255)
			x += x_step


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
	var w := img.get_width()
	var h := img.get_height()
	if w <= 0 or h <= 0 or w > MAX_PNG_DIM or h > MAX_PNG_DIM or w * h > MAX_PNG_PIXELS:
		return {"ok": false, "error": "invalid height image dimensions: %dx%d" % [w, h]}
	var rf := img
	if rf.get_format() != Image.FORMAT_RF:
		rf = img.duplicate() as Image
		if rf.is_compressed():
			rf.decompress()
		rf.convert(Image.FORMAT_RF)
	var raw := rf.get_data().to_float32_array()
	var n := raw.size()
	if n != w * h:
		return {"ok": false, "error": "decoded height buffer size mismatch"}
	var out := PackedFloat32Array()
	out.resize(n)
	for i in n:
		out[i] = raw[i] * height_scale + height_offset
	return {"ok": true, "width": w, "height": h, "heights": out}


## Hardened 16-bit PNG decoder (color types 0, 2, 4, 6; bit depth 16) preserving exact 1/65535 precision with strict
## IHDR, dimension, bounded-decompression, and filter validation. Returns `{}` for non-16-bit PNGs.
static func _try_decode_png16(path: String, height_scale: float, height_offset: float) -> Dictionary:
	var bytes := FileAccess.get_file_as_bytes(path)
	if bytes.size() < 33:
		return {}
	for i in 8:
		if bytes[i] != PNG_SIG[i]:
			return {}
	var ihdr_len := _u32be(bytes, 8)
	if ihdr_len != 13 or bytes.slice(12, 16).get_string_from_ascii() != "IHDR":
		return {"ok": false, "error": "invalid PNG IHDR chunk"}
	var width := _u32be(bytes, 16)
	var height := _u32be(bytes, 20)
	var bit_depth := bytes[24]
	var color_type := bytes[25]
	var interlace := bytes[28]
	if bit_depth != 16:
		return {}
	if interlace != 0:
		return {"ok": false, "error": "interlaced 16-bit PNG is not supported"}
	if width <= 0 or height <= 0 or width > MAX_PNG_DIM or height > MAX_PNG_DIM or width * height > MAX_PNG_PIXELS:
		return {"ok": false, "error": "invalid 16-bit PNG dimensions: %dx%d" % [width, height]}
	var channels := 1 if color_type == 0 else (3 if color_type == 2 else (2 if color_type == 4 else (4 if color_type == 6 else 0)))
	if channels == 0:
		return {"ok": false, "error": "unsupported 16-bit PNG color type %d" % color_type}
	var idat := PackedByteArray()
	var pos := 8
	while pos + 12 <= bytes.size():
		var clen := _u32be(bytes, pos)
		if clen < 0 or clen > bytes.size() - pos - 12:
			return {"ok": false, "error": "truncated PNG chunk"}
		var ctype := bytes.slice(pos + 4, pos + 8).get_string_from_ascii()
		if ctype == "IDAT":
			idat.append_array(bytes.slice(pos + 8, pos + 8 + clen))
		elif ctype == "IEND":
			break
		pos += 12 + clen
	if idat.is_empty():
		return {"ok": false, "error": "missing PNG IDAT data"}
	var bpp := channels * 2
	var stride := width * bpp
	var expected := height * (stride + 1)
	var raw := idat.decompress_dynamic(expected, FileAccess.COMPRESSION_DEFLATE)
	if raw.size() != expected:
		return {"ok": false, "error": "invalid 16-bit PNG IDAT payload size (got %d, expected %d)" % [raw.size(), expected]}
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
		if flt > 4:
			return {"ok": false, "error": "invalid PNG scanline filter %d" % flt}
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
