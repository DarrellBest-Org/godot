@tool
class_name AaaWaterSurface
extends Node3D
## A level rectangle of still or slow water: pools, tanks, flooded rooms, ponds. Put it where the surface is (its XZ
## plane; it may be turned about Y, not tilted) over any opaque geometry; the depth buffer tells it how deep it is.
##
## What it does: absorption and scattering along the refracted view ray, rippled refraction, exact Fresnel, reflections
## from its own planar mirror (or, with `planar_mirror` off, from the screen and then the sky and probes), rain rings,
## a dust film, and the sun's caustics on every material in `caustic_receivers`
## (shaders/caustics.gdshaderinc says how a shader takes them).
##
## Ripples are 32 gravity-capillary waves moving by the real dispersion relation, so nothing tiles. The same waves
## bend the sunlight that makes the caustics.
##
## On stock Godot the mirror leaves out everything on `receiver_layer`, so geometry under the surface belongs on that
## layer; the fork's engine clips at the surface instead (see AaaPlanarReflection).

enum Preset { CUSTOM, CLEAR_POOL, GREEN_POOL, MUDDY }

const WAVES := 32
const MAX_LAYERS := 8
const GRAVITY := 9.81
const TENSION := 7.28e-5  # surface tension over density, m3/s2
const IOR := 1.333
const SURFACE_SHADER := preload("res://addons/aaa_water/shaders/water_surface.gdshader")
const CAUSTIC_SHADER := preload("res://addons/aaa_water/shaders/caustics_map.gdshader")
## Per metre, linear RGB. Clear water: pure water's absorption (Pope and Fry 1997) averaged over each primary's band.
## The other two are set by eye to photographs of algae-green pools and silty floodwater, not measured.
const PRESETS := {
	Preset.CLEAR_POOL: {
		"absorption": Vector3(0.34, 0.057, 0.012), "scattering": Vector3(0.006, 0.007, 0.009),
		"ripple_amplitude": 0.0022, "ripple_scale": 0.42, "film": 0.0,
	},
	Preset.GREEN_POOL: {
		"absorption": Vector3(1.7, 0.95, 2.6), "scattering": Vector3(0.34, 0.42, 0.24),
		"ripple_amplitude": 0.0007, "ripple_scale": 0.4, "film": 0.6,
	},
	Preset.MUDDY: {
		"absorption": Vector3(3.8, 5.0, 7.6), "scattering": Vector3(3.2, 3.05, 2.6),
		"ripple_amplitude": 0.0008, "ripple_scale": 0.35, "film": 0.35,
	},
}

## Width (X) and length (Z) in metres.
@export var size := Vector2(4.0, 4.0):
	set(value):
		size = value.max(Vector2(0.05, 0.05))
		_rebuild()
## Sets the water-type properties below; changing one of them afterwards is fine.
@export var preset := Preset.CLEAR_POOL:
	set(value):
		preset = value
		apply_preset(value)

@export_group("Water")
## Light absorbed per metre (linear red, green, blue).
@export var absorption := Vector3(0.34, 0.057, 0.012):
	set(value):
		absorption = value
		_push()
## Light scattered per metre: turbidity, in isotropic-equivalent terms. It gives the water a colour of its own.
@export var scattering := Vector3(0.006, 0.007, 0.009):
	set(value):
		scattering = value
		_push()

@export_group("Ripples")
## Root-mean-square height of the ripples.
@export_range(0.0, 0.02, 0.0001, "suffix:m") var ripple_amplitude := 0.0022:
	set(value):
		ripple_amplitude = value
		_make_waves()
## Wavelength of the strongest ripples.
@export_range(0.05, 4.0, 0.01, "suffix:m") var ripple_scale := 0.42:
	set(value):
		ripple_scale = value
		_make_waves()
## Compass angle the breeze blows toward in the water's plane, from +X toward +Z.
@export_range(-180.0, 180.0, 1.0, "suffix:deg") var wind_direction := 25.0:
	set(value):
		wind_direction = value
		_make_waves()
## How much ripples line up with the wind: 0 all ways (a walled pool, where they bounce about), 1 mostly downwind.
@export_range(0.0, 1.0, 0.01) var wind_focus := 0.35:
	set(value):
		wind_focus = value
		_make_waves()
## Surface drift downwind: carries the ripples, their calmer and livelier patches and the film.
@export_range(0.0, 1.0, 0.001, "suffix:m/s") var wind_drift := 0.015
## How uneven the ripples are from place to place.
@export_range(0.0, 1.0, 0.01) var patchiness := 0.4
@export var wave_seed := 1:
	set(value):
		wave_seed = value
		_make_waves()
## Raindrops per square metre per second; each leaves a ring.
@export_range(0.0, 40.0, 0.1) var rain_rate := 0.0
## Height of a drop's ring.
@export_range(0.0, 0.003, 0.0001, "suffix:m") var rain_ring_height := 0.0006

@export_group("Dust film")
## Floating dust, thickest along walls and in corners.
@export_range(0.0, 1.0, 0.01) var film := 0.0:
	set(value):
		film = value
		_push()

@export_group("Reflection")
## Give the water its own AaaPlanarReflection. Off: screen-space reflections, then the sky and probes.
@export var planar_mirror := true:
	set(value):
		planar_mirror = value
		_update_mirror()
@export_range(0.1, 1.0, 0.05) var mirror_resolution := 0.5:
	set(value):
		mirror_resolution = value
		if _mirror != null:
			_mirror.resolution_scale = value
@export_range(1, 20) var receiver_layer := 20
## Typical distance to what is reflected: ripples bend the reflection in proportion to it.
@export_range(0.1, 100.0, 0.1, "suffix:m") var reflection_distance := 4.0:
	set(value):
		reflection_distance = value
		_push()

@export_group("Caustics")
## The sun. Without one there are no caustics.
@export var sun: DirectionalLight3D
## Materials whose shaders include caustics.gdshaderinc.
@export var caustic_receivers: Array[ShaderMaterial] = []
## 1 is physical, 0 leaves even light.
@export_range(0.0, 1.0, 0.01) var caustic_strength := 1.0
## Depths the pattern is worked out for, up to 8; between two it blends. Name the real floor depths when there are few.
@export var caustic_depths := PackedFloat32Array([0.12, 0.25, 0.45, 0.8, 1.3, 1.9]):
	set(value):
		caustic_depths = value
		_free_caustics()
## Resolution of the caustic map, lowered for big waters to stay inside a 4096 texture.
@export_range(20.0, 200.0, 1.0) var caustic_texels_per_metre := 90.0:
	set(value):
		caustic_texels_per_metre = value
		_free_caustics()

@export_group("Time")
## Off holds the water still; `advance` still moves it.
@export var running := true

## Which water lights each receiving material: one map and one frame fit in it.
static var _lit_by: Dictionary[ShaderMaterial, AaaWaterSurface] = {}

var _material: ShaderMaterial
var _surface: MeshInstance3D
var _mirror: AaaPlanarReflection
var _caustics: SubViewport
var _caustic_materials: Array[ShaderMaterial] = []
var _caustic_field := Vector2.ONE
var _receivers: Array[ShaderMaterial] = []
var _time := 0.0
var _vectors := PackedVector2Array()
var _amplitudes := PackedFloat32Array()
var _phases := PackedFloat32Array()
var _packed_waves: Array[Vector4] = []


func _init() -> void:
	_material = ShaderMaterial.new()
	_material.shader = SURFACE_SHADER
	_make_waves()
	_push()


## The surface's material, for a mirror or a tool that wants to read or set its uniforms.
func surface_material() -> ShaderMaterial:
	return _material


## The planar mirror in use, or null.
func mirror() -> AaaPlanarReflection:
	return _mirror


## How many materials take this water's caustics now.
func receiver_count() -> int:
	return _receivers.size()


## Seconds of water time that have passed.
func time() -> float:
	return _time


## Root-mean-square slope of the ripples: the number that decides how much they bend light.
func rms_slope() -> float:
	var sum := 0.0
	for i in WAVES:
		sum += 0.5 * pow(_amplitudes[i] * _vectors[i].length(), 2.0)
	return sqrt(sum)


func apply_preset(which: Preset) -> void:
	if not PRESETS.has(which):
		return
	for property: String in PRESETS[which]:
		set(property, PRESETS[which][property])


## Moves the water on by some seconds.
func advance(seconds: float) -> void:
	_time += seconds
	var drift := _wind() * wind_drift
	for i in WAVES:
		var k := _vectors[i].length()
		var omega := sqrt(GRAVITY * k + TENSION * k * k * k)
		_phases[i] = fposmod(_phases[i] - (omega + _vectors[i].dot(drift)) * seconds, TAU)
	_push_waves()


func _enter_tree() -> void:
	_rebuild()
	_update_mirror()


func _exit_tree() -> void:
	_release()


func _process(delta: float) -> void:
	if Engine.is_editor_hint():
		return
	if running:
		advance(delta)
	else:
		_push_waves()
	_update_frame()
	_update_caustics()


func _wind() -> Vector2:
	return Vector2.from_angle(deg_to_rad(wind_direction))


## Wavelengths spread evenly in log scale from 2.4 times to a fourteenth of `ripple_scale`, jittered so no two waves
## share a ratio. Slope falls slowly toward short waves (viscosity eats them) and fast toward long ones (a pool is too
## small for them).
func _make_waves() -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = wave_seed
	_vectors.resize(WAVES)
	_amplitudes.resize(WAVES)
	var fresh := _phases.size() != WAVES
	_phases.resize(WAVES)
	var variance := 0.0
	for i in WAVES:
		var share := (i + rng.randf()) / WAVES
		var length := ripple_scale * 2.4 * pow(1.0 / 34.0, share)
		var k := TAU / length
		# Golden-angle headings cover the circle evenly at every scale; the wind then pulls them round.
		var turn := wrapf(i * 2.39996 + rng.randf() * 0.7, -PI, PI)
		turn *= 1.0 - 0.8 * wind_focus
		_vectors[i] = Vector2.from_angle(deg_to_rad(wind_direction) + turn) * k
		var ratio := ripple_scale / length
		var slope := pow(ratio, -1.05) if ratio > 1.0 else pow(ratio, 1.6)
		_amplitudes[i] = slope / k * rng.randf_range(0.7, 1.3)
		variance += 0.5 * _amplitudes[i] * _amplitudes[i]
		var phase := rng.randf() * TAU
		if fresh:
			_phases[i] = phase
	var gain := ripple_amplitude / sqrt(variance)
	for i in WAVES:
		_amplitudes[i] *= gain
	_push_waves()


func _push_waves() -> void:
	_packed_waves.resize(WAVES)
	for i in WAVES:
		_packed_waves[i] = Vector4(_vectors[i].x, _vectors[i].y, _amplitudes[i], _phases[i])
	var drift := _wind() * wind_drift * _time
	var targets: Array[ShaderMaterial] = [_material]
	targets.append_array(_caustic_materials)
	for target in targets:
		target.set_shader_parameter(&"water_waves", _packed_waves)
		target.set_shader_parameter(&"water_patches", Vector4(patchiness, 6.0 * ripple_scale, drift.x, drift.y))
		target.set_shader_parameter(&"water_rain", Vector4(rain_rate, rain_ring_height, fposmod(_time, 3600.0), 0.0))
	_material.set_shader_parameter(&"film_drift", drift)


func _push() -> void:
	if _material == null:
		return
	_material.set_shader_parameter(&"absorption", absorption)
	_material.set_shader_parameter(&"scattering", scattering)
	_material.set_shader_parameter(&"film", film)
	_material.set_shader_parameter(&"reflection_distance", reflection_distance)
	_material.set_shader_parameter(&"half_size", size * 0.5)


func _update_frame() -> void:
	_material.set_shader_parameter(&"water_from_world", Projection(global_transform.affine_inverse()))


func _rebuild() -> void:
	_push()
	if not is_inside_tree():
		return
	if _surface == null:
		_surface = MeshInstance3D.new()
		_surface.name = "Surface"
		_surface.mesh = PlaneMesh.new()
		_surface.material_override = _material
		_surface.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_surface.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		add_child(_surface, false, Node.INTERNAL_MODE_FRONT)
	_surface.layers = 1 << (receiver_layer - 1)
	(_surface.mesh as PlaneMesh).size = size
	if _mirror != null:
		_mirror.extent = size
	_update_frame()
	_free_caustics()


func _update_mirror() -> void:
	if not is_inside_tree() or Engine.is_editor_hint():
		return
	if planar_mirror and _mirror == null:
		_mirror = AaaPlanarReflection.new()
		_mirror.name = "Mirror"
		_mirror.materials = [_material]
		_mirror.extent = size
		_mirror.receiver_layer = receiver_layer
		_mirror.resolution_scale = mirror_resolution
		add_child(_mirror, false, Node.INTERNAL_MODE_FRONT)
	elif not planar_mirror and _mirror != null:
		remove_child(_mirror)  # releases the material: its strength goes to 0
		_mirror.queue_free()
		_mirror = null


# --- caustics ------------------------------------------------------------------------------------------

## The direction sunlight travels in the water's frame, or zero when it does not reach the water.
func _sun_travel() -> Vector3:
	if sun == null or not sun.is_inside_tree() or not sun.is_visible_in_tree():
		return Vector3.ZERO
	var travel := (global_transform.basis.orthonormalized().inverse() * -sun.global_basis.z).normalized()
	return travel if travel.y < -0.05 else Vector3.ZERO


func _update_caustics() -> void:
	var travel := _sun_travel()
	if travel == Vector3.ZERO or caustic_receivers.is_empty() or caustic_depths.is_empty():
		_release()
		if _caustics != null:
			_caustics.render_target_update_mode = SubViewport.UPDATE_DISABLED
		return
	if _caustics == null:
		_build_caustics()
		_push_waves()
	_caustics.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	for material in _caustic_materials:
		material.set_shader_parameter(&"sun_travel", travel)
	_claim()
	var flat := _refract(travel)
	var from_world := Projection(global_transform.affine_inverse())
	var depths := _depths()
	depths.resize(MAX_LAYERS)
	for material in _receivers:
		material.set_shader_parameter(&"caustics_map", _caustics.get_texture())
		material.set_shader_parameter(&"caustics_from_world", from_world)
		material.set_shader_parameter(&"caustics_field", Vector4(_caustic_field.x, _caustic_field.y, size.x * 0.5, size.y * 0.5))
		material.set_shader_parameter(&"caustics_depths", depths)
		material.set_shader_parameter(&"caustics_layers", _depths().size())
		material.set_shader_parameter(&"caustics_sun", flat)
		material.set_shader_parameter(&"caustics_strength", caustic_strength)
		material.set_shader_parameter(&"caustics_entering", 1.0 - fresnel(-travel.y))
		material.set_shader_parameter(&"caustics_blur", 0.25 * _unresolved_slope() + 0.0035)
		material.set_shader_parameter(&"caustics_turbidity", scattering.y)


## Slope of the waves too short for the caustic grid: they do not focus, they blur (each ray turns by about a quarter
## of the slope it meets). The sun's half-degree disc adds 0.0035.
func _unresolved_slope() -> float:
	var step := _grid_step()
	var sum := 0.0
	for i in WAVES:
		var phase := _vectors[i] * step
		var keep := exp(-phase.length_squared() / 14.0)
		sum += 0.5 * pow(_amplitudes[i] * _vectors[i].length(), 2.0) * (1.0 - keep * keep)
	return sqrt(sum)


func _depths() -> PackedFloat32Array:
	var depths := caustic_depths.duplicate()
	depths.sort()
	return depths.slice(0, MAX_LAYERS)


func _texel_density() -> float:
	var field := _field()
	return minf(caustic_texels_per_metre, minf(4096.0 / field.x, 4096.0 / (field.y * _depths().size())))


## The water plus a margin, so light bent across the edge still arrives.
func _field() -> Vector2:
	return size + Vector2(0.6, 0.6)


## Two texels between grid vertices, but no more than 400 vertices along the longer side.
func _grid_step() -> float:
	var field := _field()
	return maxf(2.0 / _texel_density(), maxf(field.x, field.y) / 400.0)


func _build_caustics() -> void:
	var depths := _depths()
	var density := _texel_density()
	var pixels := Vector2i((_field() * density).ceil())
	_caustic_field = Vector2(pixels) / density
	_caustics = SubViewport.new()
	_caustics.name = "Caustics"
	_caustics.disable_3d = true
	_caustics.use_hdr_2d = true
	_caustics.transparent_bg = true
	_caustics.size = Vector2i(pixels.x, pixels.y * depths.size())
	var mesh := _grid(pixels, _grid_step() * density)
	for i in depths.size():
		var material := ShaderMaterial.new()
		material.shader = CAUSTIC_SHADER
		material.set_shader_parameter(&"field_size", _caustic_field)
		material.set_shader_parameter(&"texels_per_metre", density)
		material.set_shader_parameter(&"grid_step", _grid_step())
		material.set_shader_parameter(&"layer_depth", depths[i])
		_caustic_materials.append(material)
		var layer := MeshInstance2D.new()
		layer.mesh = mesh
		layer.material = material
		layer.position = Vector2(0.0, pixels.y * i)
		_caustics.add_child(layer)
	add_child(_caustics, false, Node.INTERNAL_MODE_FRONT)


static func _grid(pixels: Vector2i, step: float) -> ArrayMesh:
	var columns := ceili(pixels.x / step)
	var rows := ceili(pixels.y / step)
	var vertices := PackedVector2Array()
	for row in rows + 1:
		for column in columns + 1:
			vertices.append(Vector2(float(column) / columns * pixels.x, float(row) / rows * pixels.y))
	var indices := PackedInt32Array()
	for row in rows:
		for column in columns:
			var a := row * (columns + 1) + column
			var b := a + columns + 1
			# Diagonals alternate, so the triangles lean no particular way.
			if (row + column) % 2 == 0:
				indices.append_array([a, a + 1, b, a + 1, b + 1, b])
			else:
				indices.append_array([a, a + 1, b + 1, a, b + 1, b])
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func _free_caustics() -> void:
	if _caustics != null:
		_release()
		_caustics.queue_free()
		_caustics = null
	_caustic_materials.clear()


func _claim() -> void:
	for material in _receivers.duplicate():
		if material not in caustic_receivers:
			_let_go(material)
	for material in caustic_receivers:
		if material == null or material in _receivers:
			continue
		var owner_now: AaaWaterSurface = _lit_by.get(material) if is_instance_valid(_lit_by.get(material)) else null
		if owner_now != null and owner_now != self:
			continue  # one water per material: the first keeps it
		_lit_by[material] = self
		_receivers.append(material)


func _let_go(material: ShaderMaterial) -> void:
	material.set_shader_parameter(&"caustics_layers", 0)
	material.set_shader_parameter(&"caustics_map", null)
	_receivers.erase(material)
	if _lit_by.get(material) == self:
		_lit_by.erase(material)


func _release() -> void:
	for material in _receivers.duplicate():
		_let_go(material)


static func _refract(travel: Vector3) -> Vector3:
	var flat := Vector2(travel.x, travel.z) / IOR
	return Vector3(flat.x, -sqrt(1.0 - flat.length_squared()), flat.y)


## Unpolarised reflectance of still water for light arriving at this cosine from the vertical (Fresnel's equations).
static func fresnel(cosine: float) -> float:
	var c := clampf(cosine, 0.0, 1.0)
	var g := sqrt(IOR * IOR - 1.0 + c * c)
	var s := (c - g) / (c + g)
	var p := (c * (g + c) - 1.0) / (c * (g - c) + 1.0)
	return 0.5 * s * s * (1.0 + p * p)
