class_name AaaPerceptionDebug
extends Node3D
## Lazy debug visualiser for `AaaPerceiver`: draws the sight cone and near all-round circle, latest sample rays
## (green clear, red occluded), fading memory markers and a billboarded state label. Never created while
## `AaaPerceiver.debug_draw` is false, so disabled debug drawing costs nothing.

const MAX_RAYS := 32
const ARC_STEPS := 16
const C_UNAWARE := Color(0.25, 0.85, 0.45)
const C_SUSPICIOUS := Color(0.95, 0.72, 0.15)
const C_ALERT := Color(0.95, 0.22, 0.18)
const C_CLEAR := Color(0.2, 0.95, 0.35)
const C_BLOCKED := Color(0.95, 0.2, 0.25)
const C_MEMORY := Color(0.25, 0.75, 1.0)

var _mesh := ImmediateMesh.new()
var _label := Label3D.new()
var _last_label := ""
var _ray_from := PackedVector3Array()
var _ray_to := PackedVector3Array()
var _ray_clear := PackedByteArray()
var _ray_count := 0


func _init() -> void:
	name = "PerceptionDebug"
	top_level = true
	_ray_from.resize(MAX_RAYS)
	_ray_to.resize(MAX_RAYS)
	_ray_clear.resize(MAX_RAYS)
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.vertex_color_use_as_albedo = true
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	var lines := MeshInstance3D.new()
	lines.name = "Lines"
	lines.mesh = _mesh
	lines.material_override = mat
	lines.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(lines)
	_label.name = "StateLabel"
	_label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_label.no_depth_test = true
	_label.pixel_size = 0.005
	_label.font_size = 32
	_label.outline_size = 6
	add_child(_label)


func clear_rays() -> void:
	_ray_count = 0


func record_ray(from: Vector3, to: Vector3, clear: bool) -> void:
	if _ray_count < MAX_RAYS:
		_ray_from[_ray_count] = from
		_ray_to[_ray_count] = to
		_ray_clear[_ray_count] = 1 if clear else 0
		_ray_count += 1


func redraw(
		eye: Vector3, basis: Basis, range_m: float, fov_deg: float, near_r: float, state: String, top: float,
		mem_pos: PackedVector3Array, mem_cert: PackedFloat32Array, mem_flags: PackedByteArray,
		heard_pos: Vector3, heard_cert: float) -> void:
	_mesh.clear_surfaces()
	var col := C_ALERT if state == "ALERT" else (C_SUSPICIOUS if state == "SUSPICIOUS" else C_UNAWARE)
	_mesh.surface_begin(Mesh.PRIMITIVE_LINES)
	_draw_cone(eye, basis, range_m, deg_to_rad(clampf(fov_deg * 0.5, 0.5, 179.0)), near_r, col)
	for i in _ray_count:
		_line(_ray_from[i], _ray_to[i], C_CLEAR if _ray_clear[i] != 0 else C_BLOCKED)
	for i in mem_flags.size():
		if (mem_flags[i] & 1) != 0 and mem_cert[i] > 0.0:
			_draw_memory(eye, mem_pos[i], mem_cert[i])
	if heard_cert > 0.0:
		_draw_memory(eye, heard_pos, heard_cert)
	_mesh.surface_end()
	_label.position = eye + Vector3(0.0, 0.45, 0.0)
	_label.modulate = col
	var text := "%s %d%%" % [state, int(roundf(top * 100.0))]
	if text != _last_label:
		_last_label = text
		_label.text = text


func _draw_cone(eye: Vector3, basis: Basis, range_m: float, half_fov: float, near_r: float, col: Color) -> void:
	var fwd := -basis.z.normalized()
	var right := basis.x.normalized()
	var up := basis.y.normalized()
	var rim_r := sin(half_fov) * range_m
	var rim_c := eye + fwd * (cos(half_fov) * range_m)
	_line(eye, rim_c + right * rim_r, col)
	_line(eye, rim_c - right * rim_r, col)
	_line(eye, rim_c + up * rim_r, col)
	_line(eye, rim_c - up * rim_r, col)
	var p_rim := rim_c + right * rim_r
	var p_arc := eye + (fwd * cos(-half_fov) + right * sin(-half_fov)) * range_m
	var p_near := eye + right * near_r
	for step in range(1, ARC_STEPS + 1):
		var frac := float(step) / float(ARC_STEPS)
		var phi := frac * TAU
		var rim := rim_c + (right * cos(phi) + up * sin(phi)) * rim_r
		_line(p_rim, rim, col)
		p_rim = rim
		var ang := lerpf(-half_fov, half_fov, frac)
		var arc := eye + (fwd * cos(ang) + right * sin(ang)) * range_m
		_line(p_arc, arc, col)
		p_arc = arc
		if near_r > 0.01:
			var np := eye + (right * cos(phi) + fwd * sin(phi)) * near_r
			_line(p_near, np, col * 0.85)
			p_near = np


func _draw_memory(eye: Vector3, pos: Vector3, cert: float) -> void:
	var c := C_MEMORY * clampf(0.25 + 0.75 * cert, 0.25, 1.0)
	_line(pos - Vector3(0.25, 0.0, 0.0), pos + Vector3(0.25, 0.0, 0.0), c)
	_line(pos - Vector3(0.0, 0.25, 0.0), pos + Vector3(0.0, 0.25, 0.0), c)
	_line(pos - Vector3(0.0, 0.0, 0.25), pos + Vector3(0.0, 0.0, 0.25), c)
	_line(eye, pos, c * 0.6)


func _line(a: Vector3, b: Vector3, c: Color) -> void:
	_mesh.surface_set_color(c)
	_mesh.surface_add_vertex(a)
	_mesh.surface_set_color(c)
	_mesh.surface_add_vertex(b)
