class_name AaaLightning
extends Node3D
## Lightning for AaaSky: at random, as often as its weather says, a flash lights the clouds from inside and the ground
## below, sometimes with a bolt under the clouds. `struck` tells the game where, and when to play the thunder.
##
## A flash is two to five strokes within half a second, as real ones are. Flicker like that can cause seizures: give
## players `flash_limit` in the options.
##
## Between flashes it costs nothing.

## A flash began at `at`, on the ground or, without a bolt, in the cloud; its thunder is heard `thunder_delay` seconds
## later.
signal struck(at: Vector3, distance_m: float, thunder_delay: float, bolt: bool)

enum FlashLimit {
	FULL,  ## as it is
	SOFT,  ## one slow, weak swell of light to a flash, two seconds or more apart; bolts stand still
	NONE,  ## no light at all; `struck` still tells of thunder
}

const SOUND := 343.0
## Light that a stroke sends each way (lumen seconds a steradian: 1 MJ of light), over the sun's 128,000 lux.
const STROKE := 1.6e7 / 128000.0
const COLOUR := Color(0.80, 0.87, 1.0)
const SWELL_SECONDS := 1.4
const SWELLS_APART := 3.4

@export var sky: AaaSky
@export var flash_limit := FlashLimit.FULL
@export_group("Without a weather")
## Flashes a minute, when `follow_weather` is off.
@export_range(0.0, 30.0, 0.1) var flashes_a_minute := 4.0
@export var follow_weather := true
@export_group("Flashes")
## The same number gives the same flashes at the same times.
@export var random_seed := 1
@export_range(0.0, 1.0, 0.01) var bolt_share := 0.3
## How far away they are, evenly over the land between.
@export_range(0.1, 30.0, 0.1) var nearest_km := 1.0
@export_range(0.1, 30.0, 0.1) var farthest_km := 9.0
## Times as bright as real. By day real ones hardly light the ground; at night they do.
@export_range(0.0, 20.0, 0.01) var strength := 1.0
## The most a flash lights the ground: 1 is the noon sun.
@export_range(0.0, 10.0, 0.01) var brightest := 0.6
## Without shadows a flash also lights the inside of houses.
@export var shadows := true

## How strong the light of the flash is now, 0 to about 1.
var glow := 0.0

var _light := DirectionalLight3D.new()
var _bolt := MeshInstance3D.new()
var _bolt_material := ShaderMaterial.new()
var _dice := RandomNumberGenerator.new()
var _wait := -1.0
var _count := 0
var _age := INF
var _since := INF
var _strokes := PackedVector3Array()  # when, how strong, how long it takes to fall to a third
var _source := Vector3.ZERO
var _has_bolt := false


func _ready() -> void:
	top_level = true
	global_transform = Transform3D.IDENTITY
	_light.visible = false
	_light.light_color = COLOUR
	_light.sky_mode = DirectionalLight3D.SKY_MODE_LIGHT_ONLY
	add_child(_light)
	_bolt_material.shader = load("res://addons/aaa_sky/shaders/bolt.gdshader")
	_bolt.material_override = _bolt_material
	_bolt.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_bolt.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	_bolt.ignore_occlusion_culling = true
	_bolt.visible = false
	add_child(_bolt)


func _exit_tree() -> void:
	if is_instance_valid(sky) and glow > 0.0:
		sky.flash(Vector3.ZERO, Color.BLACK)
	glow = 0.0
	_age = INF


func _process(delta: float) -> void:
	_since += delta
	var rate := flashes_a_minute
	if follow_weather and sky != null:
		rate = sky.weather().lightning
	if _wait < 0.0:
		_draw_wait()
	# Counted in flashes to come, so that it follows a rate that changes.
	_wait -= delta * rate / 60.0
	if _wait <= 0.0 and rate > 0.0 and _since > (SWELLS_APART if flash_limit == FlashLimit.SOFT else 1.0):
		_strike_somewhere()
	if _age < INF:
		_show(delta)


func _draw_wait() -> void:
	_count += 1
	_dice.seed = hash([random_seed, _count])
	_wait = -log(maxf(1.0 - _dice.randf(), 1e-6))


func _strike_somewhere() -> void:
	var away := sqrt(_dice.randf_range(nearest_km * nearest_km, maxf(farthest_km, nearest_km) ** 2)) * 1000.0
	var turn := _dice.randf() * TAU
	var bolt := _dice.randf() < bolt_share
	strike(_eye() + Vector3(cos(turn), 0.0, sin(turn)) * away / _scale(), bolt)


## A flash now, over this spot, for a story or a test.
func strike(over: Vector3, bolt := true) -> void:
	if flash_limit == FlashLimit.SOFT and _since < SWELLS_APART:
		return  # one flash too many for whoever chose this
	var base := (sky.cloud_base_km if sky != null else 1.0) * 1000.0
	var thick := (sky.cloud_thickness_km if sky != null else 1.0) * 1000.0
	var land := -(sky.origin_height_m if sky != null else 0.0)
	var foot := Vector3(over.x, land / _scale(), over.z)
	var top := foot + Vector3(0.0, (base + (0.05 if bolt else 0.4) * minf(thick, 2000.0)) / _scale(), 0.0)
	_has_bolt = bolt
	# The middle of a bolt gives its light, or the heart of the lit cloud.
	_source = foot.lerp(top, 0.6) if bolt else top
	_age = 0.0
	_since = 0.0
	_draw_strokes()
	_draw_wait()
	if bolt and flash_limit != FlashLimit.NONE:
		_bolt.mesh = _make_bolt(top - foot)
		_bolt.position = foot
		_bolt.custom_aabb = _bolt.mesh.get_aabb().merge(AABB(_eye() - foot, Vector3.ZERO)).grow(100.0)
	var at := foot if bolt else top
	var distance := _eye().distance_to(at) * _scale()
	struck.emit(at, distance, distance / SOUND, bolt)


## Two to five strokes, 40 to 130 ms apart; the first is the strongest, and the last often glows on for a while.
func _draw_strokes() -> void:
	_strokes.clear()
	var at := 0.0
	for i in _dice.randi_range(2, 5):
		var fall := _dice.randf_range(0.018, 0.04)
		_strokes.append(Vector3(at, 1.0 if i == 0 else _dice.randf_range(0.35, 0.9), fall))
		at += _dice.randf_range(0.04, 0.13)
	if _dice.randf() < 0.4:
		_strokes[-1].z *= 3.0


## How strong the flash is on average between two moments, so that no stroke falls between two pictures.
func _light_between(from: float, to: float) -> float:
	if flash_limit == FlashLimit.SOFT:
		return 0.25 * sin(PI * clampf(to / SWELL_SECONDS, 0.0, 1.0)) ** 2
	var sum := 0.0
	for stroke in _strokes:
		if to > stroke.x:
			sum += stroke.y * stroke.z * (exp(-maxf(from - stroke.x, 0.0) / stroke.z) - exp(-(to - stroke.x) / stroke.z))
	return sum / maxf(to - from, 0.001)


func _show(delta: float) -> void:
	delta = maxf(delta, 0.001)
	var before := _age
	_age += delta
	glow = _light_between(before, _age) if flash_limit != FlashLimit.NONE else 0.0
	var over := _age > (SWELL_SECONDS if flash_limit == FlashLimit.SOFT else _strokes[-1].x + _strokes[-1].z * 6.0)
	if over or glow <= 0.0:
		glow = 0.0
		_light.visible = false
		_bolt.visible = false
		if sky != null:
			sky.flash(Vector3.ZERO, Color.BLACK)
		if over:
			_age = INF
		return
	var eye := _eye()
	var toward := _source - eye
	var away := maxf(toward.length() * _scale(), 200.0)
	var clear := exp(-3.912 * away / ((sky.visibility_km if sky != null else 20.0) * 1000.0))
	var real := STROKE / 0.03 * strength * (sky.brighter() if sky != null else 1.0) * (sky.energy if sky != null else 1.0)
	var ground := _limit(real / (away * away))
	_light.shadow_enabled = shadows
	var way := toward.normalized()
	_light.global_basis = Basis.looking_at(-way, Vector3.UP if absf(way.y) < 0.99 else Vector3.RIGHT)
	# Light out of a cloud comes from much of the sky: most of it is the sky's own to give.
	_light.light_energy = ground * glow * (1.0 if _has_bolt else 0.35)
	_light.light_specular = 0.25 if _has_bolt else 0.0
	_light.visible = true
	# Half of a stroke's light comes out below, from a patch of cloud `spread` wide.
	var spread := 0.8 if _has_bolt else 1.2
	var patch := _limit(real * 2.0 / (PI * spread * spread * 1e6)) * (0.5 if _has_bolt else 1.0)
	if sky != null:
		var above := Vector3(_source.x, sky.cloud_base_km * 1000.0 / _scale(), _source.z)
		sky.flash(above, COLOUR * (patch * glow * clear), spread)
	_bolt.visible = _has_bolt
	if _has_bolt:
		var first := clampf(1.0 - before / maxf(_strokes[1].x, 0.01), 0.0, 1.0)
		# Its channel is brighter than anything by day, too.
		var day := sky.energy if sky != null else 1.0
		var white := Color(0.9, 0.93, 1.0) * (maxf(30.0 * patch, 3.0 * day) * minf(glow, 1.0) * clear)
		_bolt_material.set_shader_parameter(&"light", Vector3(white.r, white.g, white.b))
		_bolt_material.set_shader_parameter(&"branches", 1.0 if flash_limit == FlashLimit.SOFT else 0.15 + 0.85 * first)


## Nears `brightest` without passing it.
func _limit(light: float) -> float:
	return light / (1.0 + light / maxf(brightest, 0.0001))


func _eye() -> Vector3:
	var camera := get_viewport().get_camera_3d() if is_inside_tree() else null
	return camera.global_position if camera != null else Vector3.ZERO


func _scale() -> float:
	return sky.metres_per_unit if sky != null else 1.0


## A channel from `top` down to the ground at (0, 0, 0), with branches that fork off downward.
func _make_bolt(top: Vector3) -> ArrayMesh:
	var tall := top.length()
	var aside := Vector3(_dice.randfn(), 0.0, _dice.randfn()) * tall * 0.25
	var made := [PackedVector3Array(), PackedVector3Array(), PackedVector2Array(), PackedColorArray(), PackedInt32Array()]
	var trunk := _crooked(top + aside, Vector3.ZERO, 6)
	_add_ribbon(made, trunk, 1.0, 1.0, 0.12)
	for i in _dice.randi_range(5, 9):
		var from := _dice.randi_range(trunk.size() / 12, trunk.size() * 3 / 4)
		_fork(made, trunk, from, tall * _dice.randf_range(0.2, 0.65), 0.45, 2)
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = made[0]
	arrays[Mesh.ARRAY_NORMAL] = made[1]
	arrays[Mesh.ARRAY_TEX_UV] = made[2]
	arrays[Mesh.ARRAY_COLOR] = made[3]
	arrays[Mesh.ARRAY_INDEX] = made[4]
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func _fork(made: Array, parent: PackedVector3Array, from: int, long: float, weight: float, deeper: int) -> void:
	var onward := (parent[mini(from + 4, parent.size() - 1)] - parent[from]).normalized()
	var aside := onward.cross(Vector3(_dice.randfn(), _dice.randfn(), _dice.randfn())).normalized()
	var way := onward.rotated(aside, _dice.randf_range(0.4, 1.0))
	way.y = minf(way.y, 0.05)
	var end := parent[from] + way.normalized() * long
	end.y = maxf(end.y, 5.0)
	var branch := _crooked(parent[from], end, clampi(int(log(long * _scale() / 14.0) / log(2.0)), 3, 5))
	_add_ribbon(made, branch, weight, weight * 0.25, 0.0)
	if deeper > 0:
		for i in _dice.randi_range(1, 2):
			var next := _dice.randi_range(1, branch.size() - 3)
			_fork(made, branch, next, long * _dice.randf_range(0.2, 0.5), weight * 0.55, deeper - 1)


## A line from one place to another whose every half strays to the side, and each half of it again.
func _crooked(from: Vector3, to: Vector3, times: int) -> PackedVector3Array:
	var points := PackedVector3Array([from, to])
	var stray := from.distance_to(to) * 0.085
	for round_ in times:
		var finer := PackedVector3Array()
		for i in points.size() - 1:
			finer.append(points[i])
			var aside := Vector3(_dice.randfn(), _dice.randfn() * 0.5, _dice.randfn()) * stray
			finer.append((points[i] + points[i + 1]) * 0.5 + aside)
		finer.append(points[-1])
		points = finer
		stray *= 0.56
	return points


## `weight` is its width and light against the trunk's; the first `hidden` share of it comes out of the cloud.
func _add_ribbon(made: Array, points: PackedVector3Array, weight: float, end_weight: float,
		hidden: float) -> void:
	var places: PackedVector3Array = made[0]
	var ways: PackedVector3Array = made[1]
	var sides: PackedVector2Array = made[2]
	var weights: PackedColorArray = made[3]
	var corners: PackedInt32Array = made[4]
	var first := places.size()
	for i in points.size():
		var way := (points[mini(i + 2, points.size() - 1)] - points[maxi(i - 2, 0)]).normalized()
		var strong := lerpf(weight, end_weight, i / float(points.size() - 1))
		var shown := smoothstep(0.0, hidden, i / float(points.size() - 1)) if hidden > 0.0 else 1.0
		for side in 2:
			places.append(points[i])
			ways.append(way)
			sides.append(Vector2(side, 0.0))
			weights.append(Color(strong, strong * shown, 0.0))
		if i > 0:
			var at := first + i * 2
			corners.append_array([at - 2, at - 1, at, at - 1, at + 1, at])
	made[0] = places
	made[1] = ways
	made[2] = sides
	made[3] = weights
	made[4] = corners
