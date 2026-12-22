class_name AaaRain
extends Node3D
## Falling rain round the camera, with splashes where it lands and none under roofs. Add one to the scene and point
## `sky` at the AaaSky, whose weather it then follows, or leave that empty and set `amount` and `wind` yourself.
##
## Two draws and no physics; at amount 0 nothing is drawn or computed. The drops are lit by the sky, the sun and the
## lamps near them. Rain farther off than `reach` is the clouds' and the haze's to draw. Needs Forward+ or Mobile, and
## the current camera of this node's viewport.

const FOLDER := "res://addons/aaa_sky/shaders/"
const SPEEDS := 8
## Drop sizes by how much they show, in units of the rain's mean size (Marshall and Palmer 1948, weighted by area).
const SIZES: Array[float] = [1.0, 1.55, 2.0, 2.45, 2.95, 3.5, 4.3, 5.9]
const SPLASH_SECONDS := 0.22
## Depth of the height map of roofs, and how much of it lies below the camera, in metres.
const ROOFS_DEEP := 160.0
const ROOFS_BELOW := 40.0
## It is drawn again when the camera has gone this far.
const ROOFS_STEP := 4.0
## A drop is drawn in place of the many there is no room for, so it is this much easier to see than a real one.
const STANDS_FOR := 20.0

@export var sky: AaaSky
@export_group("Without a sky")
## Millimetres an hour over 25: 0 dry, 0.2 a drizzle, 1 a downpour.
@export_range(0.0, 1.0, 0.01) var amount := 0.0
## Metres per second, toward (+X, +Z), as high up as the clouds.
@export var wind := Vector2(6.0, 2.0)
@export_range(0.0, 1.0, 0.01) var gusts := 0.2
@export_group("Look")
## How easy it is to see: 1 like a photo, more for a game that plays with it.
@export_range(0.0, 4.0, 0.01) var strength := 1.0
## Seconds a picture is open: streaks are as long as the fall in that time. 1/60 is about what an eye sees, 1/250 a
## quick photo.
@export_range(0.001, 0.05, 0.001) var shutter := 0.0167
## What is left of the clouds' wind near the ground.
@export_range(0.0, 1.0, 0.01) var wind_at_ground := 0.35
@export_group("Cost")
@export_range(0, 200000, 8) var drops := 40000
@export_range(0, 20000) var splashes := 6000
## Metres ahead of the camera that drops are drawn.
@export_range(8.0, 60.0, 0.5) var reach := 24.0
@export_group("Roofs")
@export var under_roofs_dry := true
## What keeps rain off. Leave out what moves, and what no one can stand under.
@export_flags_3d_render var roof_layers := 0xFFFFF
## Look for roofs every frame, for a world where they move. Otherwise only when the camera has gone some metres: call
## `find_roofs()` after building or breaking one.
@export var roofs_move := false

## The air's speed near the ground now, gusts and all, in m/s: for the game's trees, cloth and sound.
var air := Vector3.ZERO
## The rain falling now, 0 to 1.
var falling := 0.0

var _drops: GPUParticles3D
var _splashes: GPUParticles3D
var _roofs: GPUParticlesCollisionHeightField3D
var _materials: Array[ShaderMaterial] = []
var _shift := PackedVector3Array()
var _seconds := 0.0
var _clock := 0.0
var _eye := Vector3.INF
var _up_rain := Vector3.UP
var _roofs_at := Vector3.INF
var _aimed := false
var _gust := FastNoiseLite.new()


func _ready() -> void:
	top_level = true
	global_transform = Transform3D.IDENTITY
	process_priority = 1000  # after the camera has moved
	_shift.resize(SPEEDS)
	_gust.frequency = 0.12
	_gust.fractal_octaves = 3
	_drops = _layer("rain_drops.gdshader", "rain.gdshader")
	_splashes = _layer("rain_hits.gdshader", "rain_splash.gdshader")
	_roofs = GPUParticlesCollisionHeightField3D.new()
	_roofs.resolution = GPUParticlesCollisionHeightField3D.RESOLUTION_1024
	_roofs.visible = false
	add_child(_roofs)


func _layer(moves: String, draws: String) -> GPUParticles3D:
	var layer := GPUParticles3D.new()
	var mover := ShaderMaterial.new()
	mover.shader = load(FOLDER + moves)
	var drawer := ShaderMaterial.new()
	drawer.shader = load(FOLDER + draws)
	_materials.append_array([mover, drawer])
	var quad := QuadMesh.new()
	quad.material = drawer
	layer.process_material = mover
	layer.draw_pass_1 = quad
	layer.local_coords = false
	# All are there from the first frame on; the shader alone moves them, so frames in between would only smear them.
	layer.lifetime = 600.0
	layer.explosiveness = 1.0
	layer.fixed_fps = 0
	layer.interpolate = false
	layer.fract_delta = false
	layer.collision_base_size = 0.0
	layer.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	layer.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	layer.visible = false
	add_child(layer)
	return layer


## Looks for roofs again, after something was built or broken near the camera.
func find_roofs() -> void:
	_roofs_at = Vector3.INF


func _process(delta: float) -> void:
	var blowing := wind
	var gusty := gusts
	falling = amount
	if sky != null:
		var weather := sky.weather()
		falling = weather.rain
		blowing = weather.wind
		gusty = weather.gusts
	_seconds += delta
	_blow(blowing * wind_at_ground, gusty)
	var camera := get_viewport().get_camera_3d()
	var raining := falling > 0.001 and camera != null
	if _drops.visible != raining:
		_drops.visible = raining
		_splashes.visible = raining and splashes > 0
		_roofs.visible = raining
		find_roofs()
		_eye = Vector3.INF
	if raining:
		_fall(camera, delta)


## Gusts come and go over some seconds, stronger than the lulls between them are calm, and turn the wind a little.
func _blow(mean: Vector2, gusty: float) -> void:
	var gust := _gust.get_noise_1d(_seconds) * 2.0
	var now := mean * maxf(1.0 + gusty * gust * (1.0 if gust > 0.0 else 0.6), 0.0)
	now = now.rotated(_gust.get_noise_1d(_seconds + 1000.0) * 0.7 * gusty)
	air = Vector3(now.x, 0.0, now.y)


func _fall(camera: Camera3D, delta: float) -> void:
	var eye := camera.global_position
	var moved := (eye - _eye) / maxf(delta, 0.0001) if _eye.is_finite() else Vector3.ZERO
	if moved.length() > 150.0:
		moved = Vector3.ZERO  # it jumped
	_eye = eye
	# Most of the drops go where the camera looks.
	var ahead := -camera.global_basis.z
	var box := Vector3(reach * 1.4, reach * 0.8, reach * 1.4)
	var middle := eye + Vector3(ahead.x, ahead.y * 0.5, ahead.z) * reach * 0.42
	var near := box * 0.3
	var far_shift := PackedVector3Array()
	var near_shift := PackedVector3Array()
	var streaks := PackedVector3Array()
	var widths := PackedFloat32Array()
	# Heavier rain has larger drops, and more of them.
	var slope := 4.1 * pow(maxf(falling * 25.0, 0.1), -0.21)
	var mean_fall := 0.0
	for i in SPEEDS:
		var size := SIZES[i] / slope
		var fall := maxf(9.65 - 10.3 * exp(-0.6 * size), 1.0)  # m/s, Atlas and others 1973
		mean_fall += fall / SPEEDS
		var speed := Vector3(air.x, -fall, air.z)
		_shift[i] = (_shift[i] + speed * delta).posmodv(box * 3.0)  # both boxes go into that a whole number of times
		far_shift.append(((_shift[i] - middle) / box).posmod(1.0))
		near_shift.append(((_shift[i] - (eye + ahead * near.x * 0.35)) / near).posmod(1.0))
		streaks.append((speed - moved) * shutter)
		widths.append(size * 0.001)
	_aimed = _find_roofs(eye, Vector3(-air.x, mean_fall, -air.z).normalized())
	var offset := _roof_offset()
	var share := pow(falling, 0.6)
	_drops.global_position = middle
	_drops.visibility_aabb = AABB(-box, box * 2.0).merge(AABB(offset - box, box * 2.0))
	if _drops.amount != maxi(drops, 1):
		_drops.amount = maxi(drops, 1)
	for pair: Array in [[&"middle", middle], [&"near_middle", eye + ahead * near.x * 0.35], [&"box", box],
			[&"far_shift", far_shift], [&"near_shift", near_shift], [&"streaks", streaks], [&"widths", widths],
			[&"amount", share], [&"test_offset", offset], [&"aimed", _aimed]]:
		_materials[0].set_shader_parameter(pair[0], pair[1])
	_materials[1].set_shader_parameter(&"strength", strength * STANDS_FOR)
	_materials[1].set_shader_parameter(&"test_offset", offset)
	if _splashes.visible:
		_splash(eye, ahead, delta, share, offset)


func _splash(eye: Vector3, ahead: Vector3, delta: float, share: float, offset: Vector3) -> void:
	var side := reach * 0.75
	var middle := eye + Vector3(ahead.x, 0.0, ahead.z) * side * 0.35 - Vector3(0.0, 1.7, 0.0)
	_clock = fposmod(_clock + delta / SPLASH_SECONDS, 1024.0)
	_splashes.global_position = middle
	var room := Vector3(side, ROOFS_DEEP, side)
	_splashes.visibility_aabb = AABB(-room, room * 2.0)
	if _splashes.amount != splashes:
		_splashes.amount = splashes
	for pair: Array in [[&"middle", middle], [&"side", side], [&"clock", _clock],
			[&"step_clock", delta / SPLASH_SECONDS], [&"amount", share], [&"up_rain", _up_rain],
			[&"floor_at", _roofs_at - _up_rain * (ROOFS_BELOW - 1.0)], [&"test_offset", offset], [&"aimed", _aimed]]:
		_materials[2].set_shader_parameter(pair[0], pair[1])
	_materials[3].set_shader_parameter(&"strength", strength * 1.3)
	_materials[3].set_shader_parameter(&"shutter", shutter)
	_materials[3].set_shader_parameter(&"seconds", SPLASH_SECONDS)
	_materials[3].set_shader_parameter(&"test_offset", offset)


## The height map lies square to the rain's own slant, so that rain blows in under the edge of a roof and the lee of a
## house stays dry. It is made again when the camera or the slant has moved enough to tell: true then, and for that
## frame drops and splashes keep what they last knew.
func _find_roofs(eye: Vector3, up_rain: Vector3) -> bool:
	_roofs.heightfield_mask = roof_layers if under_roofs_dry else 0
	_roofs.update_mode = (GPUParticlesCollisionHeightField3D.UPDATE_MODE_ALWAYS if roofs_move
		else GPUParticlesCollisionHeightField3D.UPDATE_MODE_WHEN_MOVED)
	if _roofs_at.is_finite() and eye.distance_to(_roofs_at) < ROOFS_STEP and up_rain.dot(_up_rain) > 0.99:
		return false
	_up_rain = up_rain
	_roofs_at = eye
	var across := reach * 2.4 + ROOFS_STEP * 2.0
	_roofs.size = Vector3(across, ROOFS_DEEP, across)
	var level := Basis(Quaternion(Vector3.UP, up_rain))
	var centre := eye + up_rain * (ROOFS_DEEP * 0.5 - ROOFS_BELOW)
	_roofs.global_transform = Transform3D(level, centre + _roof_offset())
	return true


## Godot draws a slanted height map from a place straight above its middle, not up its own slant
## (RendererSceneRenderRD::render_particle_collider_heightfield), so what it shows lies this far from where it says.
## Drops look themselves up by as much aside.
func _roof_offset() -> Vector3:
	return -(Vector3.UP - _up_rain) * ROOFS_DEEP * 0.5
