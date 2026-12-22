@tool
class_name AaaSplatCloud
extends MultiMeshInstance3D
## 3D Gaussian splat cloud drawn as camera-facing 3-sigma quads in one instanced MultiMesh.
##
## Loads an ``ASP1`` binary file produced by ``aaa splats`` (``aaa/src/aaa_platform/splats.py``). Positions,
## rotations, 3-sigma bounds and spherical harmonics (degrees 0..3) are stored in Godot's node-local frame
## (+X right, +Y up, -Z forward). Static splat attributes live in GPU textures (``pos_tex``, ``scale_rot_tex``,
## ``sh_tex``); only the back-to-front draw order is updated as the camera moves.
##
## Sorting runs off the main thread in a ``WorkerThreadPool`` task using a stable 2-pass 11-bit radix sort
## (22-bit depth resolution, ascending view-space Z = back to front). Two order textures are double-buffered: the
## worker fills its private scratch buffer, and on completion the main thread uploads the inactive texture and
## swaps the shader uniform atomically, so no rendered frame ever sees a half-written order.
##
## Colour space: 3DGS spherical harmonics are trained in sRGB. ``splat.gdshader`` evaluates SH in sRGB and
## converts to linear light (IEC 61966-2-1) before outputting ``ALBEDO``, so splats composite cleanly with
## Godot's linear HDR pipeline, tonemapping and ordinary meshes (depth-tested, no depth writes).

const MAGIC := "ASP1"
const VERSION := 1
const HEADER_SIZE := 48
const POS_WIDTH := 1024
const SH_PER_ROW := 256
const SH_TEXELS := [1, 3, 7, 12]
const RADIX_BITS := 11
const RADIX_SIZE := 2048
const RADIX_MASK := 2047
const KEY_MAX := 4194303
const SHADER := "res://addons/aaa_splats/shaders/splat.gdshader"

## ``ASP1`` binary splat file written by ``aaa splats``.
@export_file("*.splat") var splat_file := "":
	set(value):
		splat_file = value
		if is_inside_tree():
			load_splats(splat_file)
## Minimum view-direction turn, in degrees, before launching a new back-to-front sort.
@export_range(0.0, 45.0, 0.1) var sort_angle_degrees := 1.0
## Minimum camera movement in node-local metres before launching a new sort.
@export_range(0.0, 10.0, 0.01) var sort_distance_m := 0.25
## Screen-space EWA low-pass variance, in pixels squared (0.3 in Kerbl et al.).
@export_range(0.0, 2.0, 0.01) var low_pass_variance := 0.3:
	set(value):
		low_pass_variance = value
		if _material != null:
			_material.set_shader_parameter(&"low_pass_variance", low_pass_variance)

## Number of loaded splats.
var splat_count := 0
## Spherical harmonics degree (0..3) of the loaded cloud.
var sh_degree := 0
## 3-sigma local-space bounding box of the loaded cloud, in metres.
var bounds := AABB()
## Provenance and import metadata embedded in the file (``source``, ``author``, ``licence``, ...).
var metadata: Dictionary = {}
## Increments each time a completed sort order is swapped onto the shader.
var sort_generation := 0
## Duration of the most recently completed CPU sort on the worker thread, in milliseconds.
var last_sort_ms := 0.0

var _material: ShaderMaterial
var _positions := PackedFloat32Array()
var _order_w := POS_WIDTH
var _order_h := 1
var _order_images: Array[Image] = []
var _order_textures: Array[ImageTexture] = []
var _active_slot := 0
var _pending_slot := 1

var _sort_task := -1
var _has_sorted := false
var _last_sort_dir := Vector3.BACK
var _last_cam_local := Vector3.ZERO
# Exclusively written by _sort_worker while _sort_task != -1; read on main thread only after completion.
var _sort_dir := Vector3.BACK
var _sort_depths := PackedFloat32Array()
var _sort_keys := PackedInt32Array()
var _sort_tmp := PackedInt32Array()
var _sort_out := PackedInt32Array()
var _sort_c0 := PackedInt32Array()
var _sort_c1 := PackedInt32Array()
var _pending_bytes := PackedByteArray()


func _ready() -> void:
	cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	if splat_file != "" and splat_count == 0:
		load_splats(splat_file)


func _exit_tree() -> void:
	_wait_for_sort_task()


## Whether a background ``WorkerThreadPool`` depth sort is currently running.
func is_sorting() -> bool:
	return _sort_task != -1


## Forces a re-sort on the next frame regardless of camera movement thresholds.
func request_sort() -> void:
	_has_sorted = false


## Loads an ``ASP1`` binary splat file, uploads its attribute textures and builds the instanced MultiMesh.
## Returns ``false`` (with an error) if the file is missing or malformed.
func load_splats(path: String) -> bool:
	_wait_for_sort_task()
	_clear()
	if path == "":
		return false
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		push_error("AaaSplatCloud: cannot open %s" % path)
		return false
	if file.get_length() < HEADER_SIZE or file.get_buffer(4).get_string_from_ascii() != MAGIC:
		push_error("AaaSplatCloud: %s is not an ASP1 splat file" % path)
		return false
	var version := file.get_32()
	var count := file.get_32()
	var degree := file.get_32()
	var low := Vector3(file.get_float(), file.get_float(), file.get_float())
	var high := Vector3(file.get_float(), file.get_float(), file.get_float())
	var meta_bytes := file.get_32()
	var flags := file.get_32()
	if version != VERSION or flags != 0 or degree < 0 or degree >= SH_TEXELS.size() or meta_bytes % 4 != 0:
		push_error("AaaSplatCloud: %s has unsupported header (v%d, degree %d, flags %d)" % [path, version, degree, flags])
		return false
	var texels: int = SH_TEXELS[degree]
	var pos_bytes_len := count * 16
	var sr_bytes_len := count * 16
	var sh_bytes_len := count * texels * 8
	if file.get_length() != HEADER_SIZE + meta_bytes + pos_bytes_len + sr_bytes_len + sh_bytes_len:
		push_error("AaaSplatCloud: %s length does not match header" % path)
		return false
	var meta_text := file.get_buffer(meta_bytes).get_string_from_utf8()
	var parsed: Variant = JSON.parse_string(meta_text)
	if not (parsed is Dictionary):
		push_error("AaaSplatCloud: %s has corrupt metadata JSON" % path)
		return false

	metadata = parsed as Dictionary
	sh_degree = degree
	splat_count = count
	bounds = AABB(low, (high - low).max(Vector3.ZERO))
	if count == 0:
		sort_generation = 1
		return true

	var pos_raw := file.get_buffer(pos_bytes_len)
	var sr_raw := file.get_buffer(sr_bytes_len)
	var sh_raw := file.get_buffer(sh_bytes_len)
	_positions = pos_raw.to_float32_array()

	var pos_h := ceili(count / float(POS_WIDTH))
	var sh_h := ceili(count / float(SH_PER_ROW))
	var pos_tex := _make_texture(POS_WIDTH, pos_h, Image.FORMAT_RGBAF, _pad_bytes(pos_raw, POS_WIDTH * pos_h * 16))
	var sr_tex := _make_texture(
		POS_WIDTH * 2, pos_h, Image.FORMAT_RGBAH, _pad_bytes(sr_raw, POS_WIDTH * 2 * pos_h * 8)
	)
	var sh_tex := _make_texture(
		SH_PER_ROW * texels, sh_h, Image.FORMAT_RGBAH, _pad_bytes(sh_raw, SH_PER_ROW * texels * sh_h * 8)
	)

	_order_w = POS_WIDTH
	_order_h = pos_h
	var padded_order := _order_w * _order_h
	_sort_depths.resize(count)
	_sort_keys.resize(count)
	_sort_tmp.resize(count)
	_sort_out.resize(padded_order)
	_sort_c0.resize(RADIX_SIZE)
	_sort_c1.resize(RADIX_SIZE)
	for i in count:
		_sort_out[i] = i
	for i in range(count, padded_order):
		_sort_out[i] = 0
	var initial_bytes := _sort_out.to_byte_array()
	_order_images = []
	_order_textures = []
	for _slot in 2:
		var img := Image.create_from_data(_order_w, _order_h, false, Image.FORMAT_RGBA8, initial_bytes)
		_order_images.append(img)
		_order_textures.append(ImageTexture.create_from_image(img))
	_active_slot = 0

	var mat := ShaderMaterial.new()
	mat.shader = load(SHADER) as Shader
	mat.set_shader_parameter(&"pos_tex", pos_tex)
	mat.set_shader_parameter(&"scale_rot_tex", sr_tex)
	mat.set_shader_parameter(&"sh_tex", sh_tex)
	mat.set_shader_parameter(&"order_tex", _order_textures[_active_slot])
	mat.set_shader_parameter(&"splat_count", count)
	mat.set_shader_parameter(&"sh_degree", degree)
	mat.set_shader_parameter(&"sh_texels", texels)
	mat.set_shader_parameter(&"low_pass_variance", low_pass_variance)
	_material = mat
	material_override = mat

	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = false
	mm.use_custom_data = false
	mm.mesh = _build_quad_mesh()
	mm.instance_count = count
	var identity := PackedFloat32Array([1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0])
	while identity.size() < count * 12:
		identity.append_array(identity)
	identity.resize(count * 12)
	mm.buffer = identity
	multimesh = mm
	custom_aabb = bounds
	cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_has_sorted = false
	sort_generation = 1 if count <= 1 else 0
	return true


func _process(_delta: float) -> void:
	if _sort_task != -1 and WorkerThreadPool.is_task_completed(_sort_task):
		WorkerThreadPool.wait_for_task_completion(_sort_task)
		_sort_task = -1
		var img := _order_images[_pending_slot]
		img.set_data(_order_w, _order_h, false, Image.FORMAT_RGBA8, _pending_bytes)
		_order_textures[_pending_slot].update(img)
		_active_slot = _pending_slot
		if _material != null:
			_material.set_shader_parameter(&"order_tex", _order_textures[_active_slot])
		sort_generation += 1

	if _sort_task != -1 or splat_count <= 1 or not visible:
		return
	var viewport := get_viewport()
	if viewport == null:
		return
	var camera := viewport.get_camera_3d()
	if camera == null:
		return
	var mv := camera.global_transform.affine_inverse() * global_transform
	var row_z := Vector3(mv.basis.x.z, mv.basis.y.z, mv.basis.z.z)
	var dir := row_z.normalized() if row_z.length_squared() > 1e-12 else Vector3.BACK
	var cam_local := global_transform.affine_inverse() * camera.global_position
	var turned := acos(clampf(_last_sort_dir.dot(dir), -1.0, 1.0)) >= deg_to_rad(sort_angle_degrees)
	var moved := _last_cam_local.distance_to(cam_local) >= sort_distance_m
	if not _has_sorted or turned or moved:
		_has_sorted = true
		_last_sort_dir = dir
		_last_cam_local = cam_local
		_sort_dir = row_z
		_pending_slot = 1 - _active_slot
		_sort_task = WorkerThreadPool.add_task(_sort_worker)


## Runs on a ``WorkerThreadPool`` thread: stable 2-pass 11-bit radix sort by ascending view-space Z (back to front).
func _sort_worker() -> void:
	var t0 := Time.get_ticks_usec()
	var n := splat_count
	var dx := _sort_dir.x
	var dy := _sort_dir.y
	var dz := _sort_dir.z
	var min_z := INF
	var max_z := -INF
	var pos := _positions
	for i in n:
		var base := i * 4
		var z := pos[base] * dx + pos[base + 1] * dy + pos[base + 2] * dz
		_sort_depths[i] = z
		if z < min_z:
			min_z = z
		if z > max_z:
			max_z = z
	var span := max_z - min_z
	if span <= 1e-12:
		for i in n:
			_sort_out[i] = i
		_pending_bytes = _sort_out.to_byte_array()
		last_sort_ms = (Time.get_ticks_usec() - t0) / 1000.0
		return
	_sort_c0.fill(0)
	_sort_c1.fill(0)
	var scale := float(KEY_MAX) / span
	for i in n:
		var key := clampi(int((_sort_depths[i] - min_z) * scale), 0, KEY_MAX)
		_sort_keys[i] = key
		_sort_c0[key & RADIX_MASK] += 1
		_sort_c1[key >> RADIX_BITS] += 1
	var sum0 := 0
	var sum1 := 0
	for b in RADIX_SIZE:
		var c0 := _sort_c0[b]
		_sort_c0[b] = sum0
		sum0 += c0
		var c1 := _sort_c1[b]
		_sort_c1[b] = sum1
		sum1 += c1
	for i in n:
		var b0 := _sort_keys[i] & RADIX_MASK
		var dst := _sort_c0[b0]
		_sort_tmp[dst] = i
		_sort_c0[b0] = dst + 1
	for i in n:
		var idx := _sort_tmp[i]
		var b1 := _sort_keys[idx] >> RADIX_BITS
		var dst := _sort_c1[b1]
		_sort_out[dst] = idx
		_sort_c1[b1] = dst + 1
	_pending_bytes = _sort_out.to_byte_array()
	last_sort_ms = (Time.get_ticks_usec() - t0) / 1000.0


func _wait_for_sort_task() -> void:
	if _sort_task != -1:
		WorkerThreadPool.wait_for_task_completion(_sort_task)
		_sort_task = -1


func _clear() -> void:
	splat_count = 0
	sh_degree = 0
	bounds = AABB()
	metadata = {}
	sort_generation = 0
	_has_sorted = false
	_positions = PackedFloat32Array()
	_order_images = []
	_order_textures = []
	_material = null
	material_override = null
	multimesh = null


static func _pad_bytes(data: PackedByteArray, target: int) -> PackedByteArray:
	if data.size() >= target:
		return data
	var out := data.duplicate()
	out.resize(target)
	return out


static func _make_texture(width: int, height: int, format: Image.Format, bytes: PackedByteArray) -> ImageTexture:
	return ImageTexture.create_from_image(Image.create_from_data(width, height, false, format, bytes))


static func _build_quad_mesh() -> ArrayMesh:
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = PackedVector3Array([
		Vector3(-1.0, -1.0, 0.0),
		Vector3(1.0, -1.0, 0.0),
		Vector3(1.0, 1.0, 0.0),
		Vector3(-1.0, 1.0, 0.0),
	])
	arrays[Mesh.ARRAY_INDEX] = PackedInt32Array([0, 1, 2, 0, 2, 3])
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh
