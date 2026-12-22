@tool
class_name AaaSky
extends Node
## A physical sky for any scene: the sun's colour and strength, the sky's colour, volumetric clouds and distance haze,
## all from one description of the air and one scale of light. Add the node, point `world` at the WorldEnvironment
## and `sun_light` at a DirectionalLight3D, and either set the sun's angles, let the clock work them out, or let it
## follow a light the game already turns.
##
## Light units: a white surface facing the sun above the air is `energy` bright (as with a DirectionalLight3D of that
## energy); through clear air at noon about 0.85 of it is left, and the sky, its ambient light and the haze follow from
## the same number. Do not add a flat ambient colour or the Environment's own distance fog on top.
##
## The parts can be used alone: `sky` is the Sky, `haze` the CompositorEffect, `sun_colour` and `sun_energy` the
## light, cloud_shadow() the share of the sun that reaches each spot of the ground.
##
## The sky is drawn from near the ground, below the clouds. Needs Forward+ or Mobile (a RenderingDevice).

## The sun's light, sky or air changed (not every frame: only when they do).
signal changed

enum SunFrom {
	ANGLES,  ## `sun_elevation` and `sun_bearing`
	CLOCK,  ## place, date and `hour`
	LIGHT,  ## whatever way `sun_light` points
}

const SKY_SHADER := "res://addons/aaa_sky/shaders/sky.gdshader"
## Sun height (sine) moved before the tables are drawn again: 0.02 degrees.
const SUN_STEP := 0.00035
## A cloud dome is drawn in TILES * TILES frames and fades in over as many.
const TILES := 8

## The cloud shaders' own cover setting (y) that hides a share x of the sky from below, measured with the default
## cloud sizes (tests/test_sky.py holds it).
const COVER: Array[Vector2] = [
	Vector2(0, 0), Vector2(0.023, 0.08), Vector2(0.064, 0.15), Vector2(0.116, 0.2), Vector2(0.185, 0.25),
	Vector2(0.268, 0.3), Vector2(0.359, 0.35), Vector2(0.454, 0.4), Vector2(0.547, 0.45), Vector2(0.636, 0.5),
	Vector2(0.789, 0.6), Vector2(0.901, 0.7), Vector2(0.99, 0.79), Vector2(1, 1),
]

@export_group("Sun")
@export var sun_from := SunFrom.ANGLES
## Degrees above the horizon.
@export_range(-18.0, 90.0, 0.01) var sun_elevation := 45.0
## Compass bearing in degrees: 0 north (-Z), 90 east (+X).
@export_range(0.0, 360.0, 0.01) var sun_bearing := 200.0
@export_range(-90.0, 90.0, 0.0001) var latitude := 34.05
@export_range(-180.0, 180.0, 0.0001) var longitude := -118.25
@export var year := 2026
@export_range(1, 12) var month := 6
@export_range(1, 31) var day := 21
## Local clock time in hours; `utc_offset` is what the clock adds to UTC (summer time included).
@export_range(0.0, 24.0, 0.001) var hour := 12.0
@export_range(-12.0, 14.0, 0.25) var utc_offset := -7.0
@export var sun_light: DirectionalLight3D
## Write the sun's direction, colour and energy to `sun_light` (never its direction when it leads).
@export var drive_light := true
## Let clouds take the sun's light away: as shadows that move over the ground (see `can_cast_shadows`), or with any
## other engine by dimming all of `sun_light` while a cloud stands between the camera and the sun.
@export var dim_light_under_clouds := true

@export_group("Air")
## The distance at which a dark hill fades into the horizon: 200 alpine air, 60 a clear day, 20 a hazy city, 5 mist.
@export_range(1.0, 300.0, 0.5, "exp") var visibility_km := 60.0
## How high the haze reaches (its density falls to a third at this height).
@export_range(0.1, 5.0, 0.05) var haze_height_km := 1.2
## How strongly haze throws light forward, into the glow round the sun.
@export_range(0.0, 0.95, 0.01) var haze_forward := 0.55
@export_range(0.0, 500.0, 1.0) var ozone_dobson := 300.0
@export var ground_colour_brightness := 0.2

@export_group("Light")
@export var energy := 1.0
## The daylight that looks white, in kelvin. Photographs of the outdoors are balanced for about 5500.
@export_range(4000.0, 10000.0, 10.0) var white_kelvin := 5500.0
## What is left of the sky when the sun is far below the horizon.
@export var night_colour := Color(0.0006, 0.0009, 0.0016)
## Brightest the sun's disc is drawn (its real value is about 14000 times `energy`).
@export var sun_disc_limit := 400.0

@export_group("Clouds")
## Share of the sky under cumulus: 0 clear, 0.35 fair weather, 0.6 broken, 1 overcast.
@export_range(0.0, 1.0, 0.01) var cloud_cover := 0.35
@export_range(0.2, 6.0, 0.05) var cloud_base_km := 1.3
@export_range(0.1, 6.0, 0.05) var cloud_thickness_km := 1.2
## Light lost per kilometre in the heart of a cloud (its edges are thinner): 30 thin, 90 a white cumulus.
@export_range(1.0, 120.0, 1.0) var cloud_density := 90.0
## High ice cloud, 0 to 1.
@export_range(0.0, 1.0, 0.01) var cirrus := 0.25
## Size of the pattern clouds gather in, the distance from one cloud to the next, and their detail, in km.
@export var weather_size_km := 18.0
@export var cloud_size_km := 2.0
@export var cloud_detail_km := 0.8
@export_range(0.0, 0.9, 0.01) var cloud_detail := 0.8
## How much a cloud's height follows its width: 0 all alike, 1 wide ones tower over narrow ones.
@export_range(0.0, 1.0, 0.01) var cloud_height_variation := 0.8
## Metres per second, toward (east, south): (+X, +Z).
@export var wind := Vector2(6.0, 2.0)
## Moves the whole cloud field, to choose a sky.
@export var cloud_offset_km := Vector2.ZERO
@export_enum("Low:1024", "Medium:1536", "High:2048") var cloud_resolution := 2048
@export_range(32, 256) var cloud_steps := 224
## Off: clouds stand still and are drawn only when something changes.
@export var clouds_move := true
## Side of the square of ground the cloud shadow map covers, centred on the camera.
@export_range(2.0, 60.0, 0.5) var shadow_side_km := 16.0

@export_group("Haze")
@export var haze_enabled := true
@export_range(1.0, 100.0, 0.5) var haze_range_km := 40.0

@export_group("World")
## Its Environment gets the sky as background, ambient and reflected light, its Compositor the haze.
@export var world: WorldEnvironment
## Size of a unit in metres, and the height of y = 0 above the surrounding land.
@export var metres_per_unit := 1.0
@export var origin_height_m := 5.0

var sky := Sky.new()
var haze: AaaSkyHaze
## Toward the sun.
var sun_direction := Vector3.UP
## The sun's light at the camera under a clear sky, as a DirectionalLight3D takes it.
var sun_colour := Color.WHITE
var sun_energy := 0.0

var _tables: AaaSkyTables
var _air: AaaSkyAir
var _material := ShaderMaterial.new()
var _air_key := []
var _sky_key := []
var _cloud_key := []
var _drawn_sun := Vector3.ZERO
var _eye := Vector3.ZERO  # km
var _wind_shift := Vector2.ZERO  # km
## Where each dome was drawn: wind shift and eye (x, z).
var _dome_places: Array[Vector4] = [Vector4.ZERO, Vector4.ZERO, Vector4.ZERO]
var _now := 0
var _before := 1
var _next := 2
var _fade := 1.0
var _tile := 0
var _drawing := false
## Something the clouds depend on changed since the dome being drawn began.
var _clouds_stale := false
## The cloud shadow map as last read back, and where its dome was drawn.
var _shade := PackedFloat32Array()
var _shade_place := Vector4.ZERO
var _shade_side := 1.0
var _mean_shade := 1.0


func _ready() -> void:
	if not AaaSkyTables.available():
		push_warning("AaaSky needs a RenderingDevice (Forward+ or Mobile); the sky stays as it is.")
		set_process(false)
		return
	_material.shader = load(SKY_SHADER)
	sky.sky_material = _material
	sky.radiance_size = Sky.RADIANCE_SIZE_256
	sky.process_mode = Sky.PROCESS_MODE_REALTIME
	haze = AaaSkyHaze.new()
	_make_tables()
	_attach()
	refresh()


func _make_tables() -> void:
	_tables = AaaSkyTables.new(cloud_resolution)
	haze.tables = _tables
	_material.set_shader_parameter(&"sky_view", _tables.sky_view)
	_material.set_shader_parameter(&"transmittance", _tables.transmittance)
	_drawing = false


func _exit_tree() -> void:
	if world == null or haze == null:
		return
	if world.compositor != null:
		var effects := world.compositor.compositor_effects
		effects.erase(haze)
		world.compositor.compositor_effects = effects
	if world.environment != null and world.environment.sky == sky:
		world.environment.sky = null


func _enter_tree() -> void:
	if haze != null:
		_attach()


## Draws everything now, clouds included, instead of over the next frames: after a jump in time or place.
func refresh() -> void:
	if _tables == null:
		return
	_update(true)
	if _cloudy():
		_begin_dome(true)
		while _drawing:
			_draw_tile()
		_fade = 1.0
	_feed_material()


## The share of the sun's light that clouds let through to the ground, as a texture over the square `cloud_shadow_area`
## describes; it is taken along the sun's direction, at the height of the sky's ground.
func cloud_shadow() -> Texture2D:
	return _tables.shadow if _tables != null else null


## The share of the sun's light, 0 to 1, that clouds let through to a place, averaged over `radius` metres round it:
## for gameplay, and what dims `sun_light`. It lags the sky by a second or so.
func sun_share(at: Vector3, radius := 60.0) -> float:
	if _shade.is_empty() or cloud_cover <= 0.0 or sun_direction.y <= 0.0:
		return 1.0
	var size := AaaSkyTables.SHADOW_SIZE
	var texel := _shade_side / size
	var now := _wind_shift + cloud_offset_km
	# The map is of sea level: higher up, the same ray to the sun meets it farther toward the light's far side.
	var up := (at.y * metres_per_unit + origin_height_m) * 0.001 / maxf(sun_direction.y, 0.05)
	var place := Vector2(at.x, at.z) * metres_per_unit * 0.001 - Vector2(sun_direction.x, sun_direction.z) * up
	place -= now - Vector2(_shade_place.x, _shade_place.y)
	var middle := (place - Vector2(_shade_place.z, _shade_place.w)) / texel + Vector2.ONE * (size * 0.5)
	var reach := maxf(radius * 0.001 / texel, 0.5)
	var sum := 0.0
	for y in range(-2, 3):
		for x in range(-2, 3):
			var texel_at := Vector2i((middle + Vector2(x, y) * reach * 0.5).floor()).clampi(0, size - 1)
			sum += _shade[texel_at.y * size + texel_at.x]
	return sum / 25.0


## Centre (x, z) and side of the shadow map in world units, moving with the wind.
func cloud_shadow_area() -> Vector3:
	var units := 1000.0 / metres_per_unit
	var place := _dome_places[_next if _drawing else _now]
	var drift := _wind_shift + cloud_offset_km - Vector2(place.x, place.y)
	return Vector3(place.z + drift.x, place.w + drift.y, shadow_side_km) * units


func _process(delta: float) -> void:
	if _tables == null or _tables.failed:
		return
	if clouds_move:
		_wind_shift += wind * delta * 0.001
	_update(false)
	if _cloudy():
		_fade = minf(_fade + 1.0 / (TILES * TILES), 1.0)
		if not _drawing and _fade >= 1.0 and (clouds_move or _clouds_stale):
			_begin_dome()
		if _drawing:
			_draw_tile()
		_drive_light()  # its shadows move with the wind
	_feed_material()


func _cloudy() -> bool:
	return cloud_cover > 0.0 or cirrus > 0.0


func _attach() -> void:
	if world == null:
		return
	if world.environment == null:
		world.environment = Environment.new()
	var environment := world.environment
	environment.background_mode = Environment.BG_SKY
	environment.sky = sky
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	environment.ambient_light_sky_contribution = 1.0
	environment.ambient_light_energy = 1.0
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	if world.compositor == null:
		world.compositor = Compositor.new()
	var effects := world.compositor.compositor_effects
	if haze not in effects:
		effects.insert(0, haze)
		world.compositor.compositor_effects = effects


func _update(force: bool) -> void:
	if _tables.dome_size != cloud_resolution:
		_make_tables()
		refresh()
		return
	_find_sun()
	_find_eye()
	haze.enabled = haze_enabled
	haze.range_km = haze_range_km
	haze.km_per_unit = metres_per_unit * 0.001
	haze.origin_height = origin_height_m * 0.001
	var air_key := [visibility_km, haze_height_km, haze_forward, ozone_dobson, white_kelvin, energy,
		ground_colour_brightness]
	var new_air := force or air_key != _air_key
	if new_air:
		_air_key = air_key
		_air = AaaSkyAir.new(visibility_km, haze_height_km, ozone_dobson, white_kelvin, energy)
	var cloud_key := [cloud_cover, cloud_base_km, cloud_thickness_km, cloud_density, cirrus, weather_size_km,
		cloud_size_km, cloud_detail_km, cloud_detail, cloud_height_variation, cloud_offset_km, shadow_side_km]
	var new_clouds := cloud_key != _cloud_key
	_cloud_key = cloud_key
	# The eye's height matters to the sky only over tens of metres.
	var sky_key := [snappedf(_eye.y, 0.02), night_colour, sun_disc_limit]
	var new_sky := new_air or sky_key != _sky_key or sun_direction.distance_to(_drawn_sun) > SUN_STEP
	if new_air or new_sky or new_clouds:
		_sky_key = sky_key
		_tables.set_params(_params(), false)
		_clouds_stale = true
	if new_air:
		_tables.update_air()
	if new_sky:
		_drawn_sun = sun_direction
		_tables.update_sky()
		_measure_sun()
		_feed_sky_constants()
	_drive_light()
	if new_sky or new_clouds:
		changed.emit()


func _find_sun() -> void:
	match sun_from:
		SunFrom.ANGLES:
			sun_direction = AaaSunClock.from_angles(sun_elevation, sun_bearing)
		SunFrom.CLOCK:
			sun_direction = AaaSunClock.direction(latitude, longitude, year, month, day, hour - utc_offset)
		SunFrom.LIGHT:
			if sun_light != null and sun_light.is_inside_tree():
				sun_direction = sun_light.global_basis.z.normalized()


func _find_eye() -> void:
	var camera: Camera3D = null
	if Engine.is_editor_hint():
		var view: SubViewport = Engine.get_singleton(&"EditorInterface").get_editor_viewport_3d(0)
		camera = view.get_camera_3d()
	elif get_viewport() != null:
		camera = (world.get_viewport() if world != null else get_viewport()).get_camera_3d()
	if camera != null:
		_eye = camera.global_position * metres_per_unit * 0.001
	_eye.y = maxf(_eye.y + origin_height_m * 0.001 if camera != null else origin_height_m * 0.001, 0.001)


func _measure_sun() -> void:
	var light := _air.sunlight(_eye.y, sun_direction.y)
	sun_energy = maxf(light.x, maxf(light.y, light.z))
	var linear := light / sun_energy if sun_energy > 1e-6 else Vector3.ONE
	sun_colour = Color(linear.x, linear.y, linear.z).linear_to_srgb()


func _eye_units() -> Vector3:
	return Vector3(_eye.x, _eye.y - origin_height_m * 0.001, _eye.z) * 1000.0 / metres_per_unit


func _drive_light() -> void:
	if not drive_light or sun_light == null:
		return
	if sun_from != SunFrom.LIGHT and sun_light.is_inside_tree():
		var up := Vector3.UP if absf(sun_direction.y) < 0.999 else Vector3.FORWARD
		sun_light.global_basis = Basis.looking_at(-sun_direction, up)
	sun_light.light_color = sun_colour
	var shade := 1.0
	if not _cast_shadows() and dim_light_under_clouds:
		shade = sun_share(_eye_units(), 150.0)
	sun_light.light_energy = sun_energy * shade
	sun_light.visible = sun_energy > 1e-4
	sun_light.sky_mode = DirectionalLight3D.SKY_MODE_LIGHT_ONLY


## Lays the cloud shadow map over the ground through the sun's projector. Only the fork's engine can (`aaa/4.7`); with
## any other this returns false, and the whole light dims with the shade at the camera.
func _cast_shadows() -> bool:
	if not can_cast_shadows():
		return false
	var cast := dim_light_under_clouds and cloud_cover > 0.0 and _tables != null
	var map: Texture2D = _tables.shadow if cast else null
	if sun_light.light_projector != map:
		sun_light.light_projector = map
	if cast:
		var area := cloud_shadow_area()
		sun_light.set(&"projector_area", Rect2(area.x - area.z * 0.5, area.y - area.z * 0.5, area.z, area.z))
		sun_light.set(&"projector_height", -origin_height_m / metres_per_unit)
		sun_light.set(&"projector_outside", _mean_shade)
	return true


## True when clouds cast moving shadows, false when they dim the whole sun.
static func can_cast_shadows() -> bool:
	return (ClassDB.class_has_method(&"DirectionalLight3D", &"set_projector_area")
		and RenderingServer.get_current_rendering_method() == "forward_plus")


func _params() -> PackedFloat32Array:
	var shift := _wind_shift + cloud_offset_km
	var values := PackedFloat32Array()
	for vector: Vector4 in [
		_air.rayleigh, _air.aerosol, _air.aerosol_loss, _air.ozone, AaaSkyAir.SOLAR,
		_air.rows[0], _air.rows[1], _air.rows[2],
		Vector4(_air.aerosol_height, haze_forward, ground_colour_brightness, _eye.y),
		Vector4(sun_direction.x, sun_direction.y, sun_direction.z, 1.0 - cloud_cover),
		Vector4(cloud_base_km, cloud_thickness_km, _cover_setting(), cloud_density),
		Vector4(shift.x, shift.y, _eye.x, _eye.z),
		Vector4(weather_size_km, cloud_size_km, cloud_detail_km, cloud_detail),
		Vector4(8.5, cirrus, 24.0, cloud_height_variation),
		Vector4(_eye.x, _eye.z, shadow_side_km, 0.0),
	]:
		values.append_array([vector.x, vector.y, vector.z, vector.w])
	return values


func _cover_setting() -> float:
	for i in range(1, COVER.size()):
		if cloud_cover <= COVER[i].x:
			return remap(cloud_cover, COVER[i - 1].x, COVER[i].x, COVER[i - 1].y, COVER[i].y)
	return 1.0


func _keep_shade(shade: PackedFloat32Array, place: Vector4, side_km: float) -> void:
	_shade = shade
	var sum := 0.0
	for i in range(0, shade.size(), 7):
		sum += shade[i]
	_mean_shade = sum * 7.0 / maxf(shade.size(), 1.0)
	_shade_place = place
	_shade_side = side_km
	_drive_light()


## `wait`: read the shadow back at once.
func _begin_dome(wait := false) -> void:
	_tables.set_params(_params(), true)
	var shift := _wind_shift + cloud_offset_km
	_dome_places[_next] = Vector4(shift.x, shift.y, _eye.x, _eye.z)
	_tables.update_shadow()
	if cloud_cover > 0.0:
		_tables.read_shadow(_keep_shade.bind(_dome_places[_next], shadow_side_km), wait)
	_drawing = true
	_clouds_stale = false
	_tile = 0


func _draw_tile() -> void:
	var side := ceili(_tables.dome_size / float(TILES))
	var origin := Vector2i(_tile % TILES, _tile / TILES) * side
	_tables.update_clouds(_next, origin, Vector2i(side, side), cloud_steps)
	_tile += 1
	if _tile >= TILES * TILES:
		_drawing = false
		var oldest := _before
		_before = _now
		_now = _next
		_next = oldest
		_fade = 0.0


func _feed_sky_constants() -> void:
	var rows := _air.rows
	_material.set_shader_parameter(&"to_rgb", Basis(_first3(rows[0]), _first3(rows[1]), _first3(rows[2])))
	_material.set_shader_parameter(&"to_rgb_last", Vector3(rows[0].w, rows[1].w, rows[2].w))
	_material.set_shader_parameter(&"solar", AaaSkyAir.SOLAR)
	_material.set_shader_parameter(&"sun", sun_direction)
	_material.set_shader_parameter(&"eye_height", _eye.y)
	_material.set_shader_parameter(&"disc_limit", sun_disc_limit * energy)
	_material.set_shader_parameter(&"night", night_colour)


func _feed_material() -> void:
	_set_once(&"has_clouds", _cloudy())
	if not _cloudy():
		return
	_set_once(&"clouds_now", _tables.domes[_now])
	_set_once(&"clouds_before", _tables.domes[_before])
	var now := _wind_shift + cloud_offset_km
	_set_once(&"shift_now", _seen_shift(_dome_places[_now], now))
	_set_once(&"shift_before", _seen_shift(_dome_places[_before], now))
	_set_once(&"clouds_fade", _fade)
	_set_once(&"cloud_height", maxf(cloud_base_km + cloud_thickness_km * 0.3 - _eye.y, 0.1))


## How far to move the point a dome is read at: against the wind since it was drawn, along with the eye.
func _seen_shift(place: Vector4, wind_now: Vector2) -> Vector3:
	return Vector3(place.x - wind_now.x + _eye.x - place.z, 0.0, place.y - wind_now.y + _eye.z - place.w)


## A changed parameter makes Godot draw the sky's reflection map again, so only real changes are passed on.
func _set_once(parameter: StringName, value: Variant) -> void:
	if _material.get_shader_parameter(parameter) != value:
		_material.set_shader_parameter(parameter, value)


func _first3(v: Vector4) -> Vector3:
	return Vector3(v.x, v.y, v.z)
