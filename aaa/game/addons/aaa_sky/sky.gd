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

enum MoonFrom {
	CLOCK,  ## place, date and `hour`, whatever the sun follows
	ANGLES,  ## `moon_elevation` and `moon_bearing`; how much of it is lit follows from where the sun is
}

const SKY_SHADER := "res://addons/aaa_sky/shaders/sky.gdshader"
## Sun height (sine) moved before the tables are drawn again: 0.02 degrees.
const SUN_STEP := 0.00035
## A cloud dome is drawn in TILES * TILES frames and fades in over as many.
const TILES := 8

## Sine of the sun's height below which the moon takes over as the lamp of the clouds and of `sun_light`.
const MOON_TAKES_OVER := -0.035
## Light of this clear sky, without the sun itself, on level ground (log10 of lux), with the sun 10, 8, 6... degrees up,
## to 18 below the horizon.
const TWILIGHT: Array[float] = [3.7, 3.63, 3.55, 3.43, 3.23, 2.91, 2.41, 1.65, 0.67, -0.36, -1.25, -2.06, -3.01, -3.18, -3.19]
const SUN_LUX := 128000.0
## Where the direction to the lamp begins among the parameters of _params().
const LAMP_AT := 36
## The full moon's light over the sun's (magnitudes -12.73 and -26.74), and its colour: the moon is a grey-brown rock.
const FULL_MOON := 2.49e-6
const MOON_TINT := Vector4(0.80, 0.94, 1.0, 1.10)
## B-V colour indices, as of the stars.
const PLANET_COLOURS: Dictionary[StringName, float] = {
	&"mercury": 0.97, &"venus": 0.81, &"mars": 1.43, &"jupiter": 0.87, &"saturn": 1.09,
}
## Zenith brightness that street light adds for each step of Bortle's scale, in cd/m2, and what the ground must send
## up for 1 cd/m2 of it under air with 30 km of visibility.
const BORTLE: Array[float] = [0.0, 0.00001, 0.00005, 0.00016, 0.0005, 0.0015, 0.003, 0.0057, 0.017]
const CITY_UP := 9.9
## The glow of the night air straight up, in cd/m2.
const AIRGLOW := 0.00012

## The cloud shaders' own cover setting (y) that hides a share x of the sky from below, measured with the default
## cloud sizes (tests/test_sky.py holds it).
const COVER: Array[Vector2] = [
	Vector2(0, 0), Vector2(0.023, 0.08), Vector2(0.064, 0.15), Vector2(0.116, 0.2), Vector2(0.185, 0.25),
	Vector2(0.268, 0.3), Vector2(0.359, 0.35), Vector2(0.454, 0.4), Vector2(0.547, 0.45), Vector2(0.636, 0.5),
	Vector2(0.789, 0.6), Vector2(0.901, 0.7), Vector2(0.99, 0.79), Vector2(1, 1),
]

## The same measurement with the small clouds in the second weather slice.
const FAIR_COVER: Array[Vector2] = [
	Vector2(0, 0), Vector2(0.008, 0.055), Vector2(0.02, 0.11), Vector2(0.05, 0.177), Vector2(0.1, 0.233),
	Vector2(0.15, 0.267), Vector2(0.2, 0.296), Vector2(0.3, 0.346), Vector2(0.4, 0.391), Vector2(0.6, 0.473),
	Vector2(0.7, 0.51), Vector2(0.78, 0.56), Vector2(1, 1),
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
## Brightest the sun's disc is drawn (its real value is about 14000 times `energy`).
@export var sun_disc_limit := 400.0

@export_group("Night")
## Moon, stars, the air's own glow and city light. Off: only what twilight leaves.
@export var night := true
## How many times brighter than real the night is drawn, so it fits the same picture as day: the real full moon is 19
## stops below the sun, at 30000 it is 4. It comes in as an eye adapts, from the sun 10 degrees up to the end of dusk,
## and sun, moon, stars, twilight and city light keep their real proportions to each other. 1 leaves all of it to the
## game's own exposure.
@export_range(1.0, 100000.0, 1.0, "exp") var night_brightness := 30000.0
## How far the eye makes up for a night with less light than the full moon gives: 0 not at all, so a moonless night is
## nearly black, 0.5 half of the missing stops, 1 all of them.
@export_range(0.0, 1.0, 0.01) var dark_adaptation := 0.7
@export var moon_from := MoonFrom.CLOCK
@export_range(-90.0, 90.0, 0.01) var moon_elevation := 45.0
@export_range(0.0, 360.0, 0.01) var moon_bearing := 140.0
## Its light and disc against the real ones; 1 and 1 are real.
@export_range(0.0, 10.0, 0.01) var moon_strength := 1.0
@export_range(0.5, 10.0, 0.01) var moon_size := 1.0
## Brightest the moon's disc is drawn (by night its real value is about 1000).
@export var moon_disc_limit := 1.5
## The white glow that a lens, or the eye, adds within a few degrees of the moon: 1 is what photographs show, 0 leaves it
## to the game's own bloom.
@export_range(0.0, 5.0, 0.01) var moon_glare := 1.0
## A light of its own for the moon. Without one it borrows `sun_light` while the sun is down.
@export var moon_light: DirectionalLight3D
## 1 is what long exposures show.
@export_range(0.0, 10.0, 0.01) var star_strength := 1.0
## How much stars flicker, the more the lower they stand; planets hardly do. 0 not at all, as in a long exposure.
@export_range(0.0, 2.0, 0.01) var twinkling := 1.0
## How much street light there is round the camera, on Bortle's scale of night skies: 1 none for a hundred kilometres,
## 4 open country, 6 a suburb, 9 the middle of Los Angeles. It lights the air and the clouds from below.
@export_range(1.0, 9.0, 0.1) var light_pollution := 3.0
## Sodium lamps are deep orange, white LEDs nearly neutral; most cities are a mixture.
@export var city_light := Color(1.0, 0.86, 0.68)
## The share of that light, straight up, that comes from one city some 19 km away, so the sky and the clouds glow on its
## side. 0: from all round.
@export_range(0.0, 1.0, 0.01) var city_share := 0.0
## Where that city lies: 0 north (-Z), 90 east (+X).
@export_range(0.0, 360.0, 0.1) var city_bearing := 0.0

@export_group("Clouds")
## Share of the sky under cumulus: 0 clear, 0.35 fair weather, 0.6 broken, 1 overcast.
@export_range(0.0, 1.0, 0.01) var cloud_cover := 0.35
@export_range(0.2, 6.0, 0.05) var cloud_base_km := 1.3
@export_range(0.1, 6.0, 0.05) var cloud_thickness_km := 1.2
## Light lost per kilometre in the heart of a cloud (its edges are thinner): 30 thin, 90 a white cumulus.
@export_range(1.0, 120.0, 1.0) var cloud_density := 90.0
## High ice cloud, 0 to 1.
@export_range(0.0, 1.0, 0.01) var cirrus := 0.25
## Altocumulus, small cloudlets in patches and rows: 0 none, 0.4 patches, 1 a sheet over most of the sky.
@export_range(0.0, 1.0, 0.01) var altocumulus := 0.0
@export_range(2.0, 7.0, 0.1) var altocumulus_height_km := 4.0
## Makes the low clouds a storm's: towers that fill `cloud_thickness_km` beside low, thin cloud, over ragged bases.
@export_range(0.0, 1.0, 0.01) var storminess := 0.0
## Rain seen from afar, as grey shafts under the heaviest clouds: 0 none, 1 a downpour. What falls round the camera is
## for the game to draw.
@export_range(0.0, 1.0, 0.01) var rain := 0.0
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
## Contrast of the shafts of light that break through clouds: 1 is what perfectly even haze gives. Real haze is
## patchy and thickest under the clouds, which photographs show as about twice that.
@export_range(0.0, 4.0, 0.05) var shaft_strength := 2.0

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

## The moon as seen now. Its `direction` is where it stands, up or not.
var moon := AaaNightClock.Moon.new()
## The share of its disc that is lit, 0 to 1.
var moon_lit := 0.0
## The share of its light that the Earth's shadow takes: above 0 only in a lunar eclipse.
var moon_eclipsed := 0.0
var moon_colour := Color.WHITE
## The planets the eye can see, by name, up or not.
var planets: Dictionary[StringName, AaaNightClock.Planet] = {}
var moon_energy := 0.0

var _tables: AaaSkyTables
var _air: AaaSkyAir
var _material := ShaderMaterial.new()
var _air_key := []
var _sky_key := []
var _cloud_key := []
var _drawn_sun := Vector3.ZERO
var _drawn_moon := Vector3.ZERO
var _drawn_stars := Vector3.ZERO
## The part of the weather that the sky itself has no use for, and where it is going (null: nowhere).
var _weather := AaaWeather.new()
var _weather_to: AaaWeather
var _weather_seconds := 20.0
var _stars: AaaStars
## Turns the world's directions into the star catalogue's.
var _to_stars := Basis.IDENTITY
## One texel that the shader reads the time from (in shares of a minute) and how strongly stars flicker. TIME itself, or
## any changed parameter, would make Godot draw the sky's reflection map again every frame; a changed texel does not.
var _flicker := Image.create_empty(1, 1, false, Image.FORMAT_RGF)
var _flicker_texture := ImageTexture.create_from_image(_flicker)
## How many times brighter than real everything is drawn now.
var _adapted := 1.0
var _moon_solar := Vector4.ZERO
var _moon_surface := 0.0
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
## The cloud shadow map as last read back, and where its dome was drawn. It fades in from the one before, which lies
## `_shade_offset` maps from it.
var _shade := PackedFloat32Array()
var _shade_before := PackedFloat32Array()
var _shade_offset := Vector2.ZERO
var _shade_fade := 1.0
var _shade_map := 0
var _shade_place := Vector4.ZERO
var _shade_side := 1.0
## Toward the lamp on the ground when the two maps were drawn: the newest one's (x, y) and the other's.
var _shade_axes := Vector4(1.0, 0.0, 1.0, 0.0)
var _mean_shade := 1.0
var _mean_before := 1.0
var _mean_now := 1.0


func _ready() -> void:
	if not AaaSkyTables.available():
		push_warning("AaaSky needs a RenderingDevice (Forward+ or Mobile); the sky stays as it is.")
		set_process(false)
		return
	_material.shader = load(SKY_SHADER)
	_stars = AaaStars.new(white_kelvin)
	_material.set_shader_parameter(&"star_cells", _stars.cells)
	_material.set_shader_parameter(&"star_list", _stars.list)
	_material.set_shader_parameter(&"moon_map", _stars.moon)
	_material.set_shader_parameter(&"milky_way", _stars.milky_way)
	_material.set_shader_parameter(&"flicker", _flicker_texture)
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
	_material.set_shader_parameter(&"moon_view", _tables.moon_view)
	_material.set_shader_parameter(&"city_view", _tables.city_view)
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


## Eases into another kind of weather: most of the way in twice `seconds`, all of it in about five times that. 0 is at once.
## It starts from whatever the sky is like now, so the game may change its mind at any time.
func change_weather(to: AaaWeather, seconds := 20.0) -> void:
	_weather = weather()
	_weather_to = to
	_weather_seconds = seconds
	if seconds <= 0.0:
		_ease_weather(0.0)
		refresh()


## The weather as it is now, somewhere between the last one and the next.
func weather() -> AaaWeather:
	var now := _weather.toward(_weather, 0.0)
	for property in AaaWeather.PROPERTIES:
		if property in self:
			now.set(property, get(property))
	return now


func _ease_weather(delta: float) -> void:
	_weather = _weather.toward(_weather_to, 1.0 - exp(-delta / _weather_seconds) if _weather_seconds > 0.0 else 1.0)
	var there := _weather.distance_to(_weather_to) < 0.002
	if there:
		_weather = _weather_to.toward(_weather_to, 0.0)
		_weather_to = null
	for property in AaaWeather.PROPERTIES:
		if property not in self:
			continue
		var value: Variant = _weather.get(property)
		# The air's tables are made again for each change, so on the way it changes by whole percents.
		if not there and property in [&"visibility_km", &"haze_height_km"]:
			value = exp(snappedf(log(value), 0.01))
		set(property, value)


## The editor saves the scene without the sky and haze made here: a saved haze stays in the Compositor when the scene
## opens again and _ready adds a new one, so every save added another.
func _notification(what: int) -> void:
	if haze == null:
		return
	if what == NOTIFICATION_EDITOR_PRE_SAVE:
		_exit_tree()
	elif what == NOTIFICATION_EDITOR_POST_SAVE:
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


## Toward what lights the clouds and casts their shadows: the sun, or the moon once the sun is down.
func lamp_direction() -> Vector3:
	return moon.direction if _by_moon() else sun_direction


## The share of the light, the sun's or at night the moon's, that clouds let through to a place, 0 to 1,
## averaged over `radius` metres: for gameplay, and what dims `sun_light`. It lags the sky by a second or so.
func sun_share(at: Vector3, radius := 60.0) -> float:
	var lamp := lamp_direction()
	if _shade.is_empty() or not _shading() or lamp.y <= 0.0:
		return 1.0
	var size := AaaSkyTables.SHADOW_SIZE
	var texel := _shade_side / size
	var now := _wind_shift + cloud_offset_km
	# The map is of sea level: higher up, the same ray to the sun meets it farther toward the light's far side.
	var up := (at.y * metres_per_unit + origin_height_m) * 0.001 / maxf(lamp.y, 0.05)
	var place := Vector2(at.x, at.z) * metres_per_unit * 0.001 - Vector2(lamp.x, lamp.z) * up
	place -= now - Vector2(_shade_place.x, _shade_place.y)
	var middle := (place - Vector2(_shade_place.z, _shade_place.w)) / texel + Vector2.ONE * (size * 0.5)
	var before := middle + _shade_offset * size
	var reach := maxf(radius * 0.001 / texel, 0.5) * 0.5
	var sum := 0.0
	for y in range(-2, 3):
		for x in range(-2, 3):
			var aside := Vector2(x, y) * reach
			sum += lerpf(_shade_at(_shade_before, before + aside), _shade_at(_shade, middle + aside), _shade_fade)
	return sum / 25.0


## Between the four nearest texels: the light of a whole scene hangs on this, and would flash as they pass one by one.
func _shade_at(map: PackedFloat32Array, texel: Vector2) -> float:
	var most := AaaSkyTables.SHADOW_SIZE - 1
	var at := (texel - Vector2(0.5, 0.5)).clampf(0.0, most - 0.001)
	var i := int(at.y) * (most + 1) + int(at.x)
	var part := at - at.floor()
	return lerpf(lerpf(map[i], map[i + 1], part.x), lerpf(map[i + most + 1], map[i + most + 2], part.x), part.y)


## Centre (x, z) and side of the shadow map in world units, moving with the wind.
func cloud_shadow_area() -> Vector3:
	var units := 1000.0 / metres_per_unit
	var drift := _wind_shift + cloud_offset_km - Vector2(_shade_place.x, _shade_place.y)
	return Vector3(_shade_place.z + drift.x, _shade_place.w + drift.y, _shade_side) * units


## Lights the clouds from inside at a place in the world, as lightning does (`AaaLightning` calls it): `light` is how
## bright its middle looks, `spread_km` how far it reaches. Black turns it off.
func flash(at: Vector3, light: Color, spread_km := 1.2) -> void:
	var from_eye := (at - _eye_units()) * metres_per_unit * 0.001
	_material.set_shader_parameter(&"flash", Vector4(from_eye.x, maxf(from_eye.y, 0.05), from_eye.z, spread_km))
	_material.set_shader_parameter(&"flash_light", Vector3(light.r, light.g, light.b))


func _process(delta: float) -> void:
	if _tables == null or _tables.failed:
		return
	if _weather_to != null:
		_ease_weather(delta)
	if clouds_move:
		_wind_shift += wind * delta * 0.001
	_update(false)
	_twinkle(delta)
	if _cloudy():
		_fade = minf(_fade + 1.0 / (TILES * TILES), 1.0)
		if _shade_fade < 1.0:
			_fade_shade(minf(_shade_fade + 1.0 / (TILES * TILES), 1.0))
		if not _drawing and _fade >= 1.0 and (clouds_move or _clouds_stale):
			# The full shadow map costs about as much as the heaviest tile. Start the tiles next frame.
			_begin_dome()
		elif _drawing:
			_draw_tile()
		_drive_light()  # its shadows move with the wind
	_feed_material()


func _cloudy() -> bool:
	return _shading() or cirrus > 0.0


## Whether there is cloud thick enough to take the sun's light away.
func _shading() -> bool:
	return cloud_cover > 0.0 or altocumulus > 0.0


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
	_find_moon()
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
		cloud_size_km, cloud_detail_km, cloud_detail, cloud_height_variation, cloud_offset_km, shadow_side_km,
		altocumulus, altocumulus_height_km, storminess, rain]
	var new_clouds := cloud_key != _cloud_key
	_cloud_key = cloud_key
	# The eye's height matters to the sky only over tens of metres.
	var sky_key := [snappedf(_eye.y, 0.02), sun_disc_limit, night, night_brightness, dark_adaptation, moon_strength,
		moon_size, moon_disc_limit, moon_glare, star_strength, light_pollution, city_light, city_share, city_bearing]
	var new_sky := (new_air or sky_key != _sky_key or sun_direction.distance_to(_drawn_sun) > SUN_STEP
		or moon.direction.distance_to(_drawn_moon) > SUN_STEP
		or night and _to_stars.x.distance_to(_drawn_stars) > SUN_STEP)
	if new_air or new_sky or new_clouds:
		_sky_key = sky_key
		_tables.set_params(_params(false, _city() * (1.0 - city_share)), _params(true, Vector4.ZERO),
			_city_params())
		_clouds_stale = true
	if new_air:
		_tables.update_air()
	if new_sky:
		_drawn_sun = sun_direction
		_drawn_moon = moon.direction
		_drawn_stars = _to_stars.x
		_tables.update_sky()
		_measure_lamps()
		haze.moonlit = moon_energy > 0.0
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


func _find_moon() -> void:
	var days := AaaNightClock.days_since_2000(year, month, day, hour - utc_offset)
	moon = AaaNightClock.moon(latitude, longitude, days)
	if moon_from == MoonFrom.ANGLES:
		var up := moon.direction
		moon.direction = AaaSunClock.from_angles(moon_elevation, moon_bearing)
		# It keeps showing us the same face.
		moon.to_moon *= Basis(Quaternion(moon.direction, up))
		moon.shadow = Quaternion(up, moon.direction) * moon.shadow
	_to_stars = AaaNightClock.stars_to_local(latitude, longitude, days).transposed()
	var below := clampf(5.0 - rad_to_deg(asin(clampf(sun_direction.y, -1.0, 1.0))) * 0.5, 0.0, TWILIGHT.size() - 1.001)
	var lux := lerpf(TWILIGHT[int(below)], TWILIGHT[int(below) + 1], fposmod(below, 1.0))
	var phase := PI - sun_direction.angle_to(moon.direction)
	# A sun put elsewhere than the clock's can't be behind the Earth.
	if phase > 0.1:
		moon.umbra = 0.0
	var unshaded := moon.sunlight()
	moon_eclipsed = 1.0 - 0.5 * (unshaded.y + unshaded.z)
	_adapted = 1.0
	if night and night_brightness > 1.0:
		# The night itself, by what is left to see by: moon, city and the sky's own glow.
		var full := FULL_MOON * SUN_LUX
		var left := (pow(10.0, TWILIGHT[-1]) + _city_zenith() * TAU
			+ full * moon_strength * AaaNightClock.phase_light(phase) * (1.0 - moon_eclipsed) * maxf(moon.direction.y, 0.0))
		var most := log(night_brightness * pow(maxf(full / left, 1.0), dark_adaptation)) / log(10.0)
		# The way there: always a little slower than the light falls, so dusk never gets brighter again.
		var gain := (TWILIGHT[0] - lux) * 0.93
		_adapted = pow(10.0, gain / pow(1.0 + pow(gain / most, 16.0), 0.0625))
	moon_lit = 0.5 + 0.5 * cos(phase)
	var light := FULL_MOON * pow(AaaNightClock.MOON_MEAN_KM / moon.distance_km, 2.0) * moon_strength * _adapted
	_moon_solar = AaaSkyAir.SOLAR * MOON_TINT * unshaded * light * AaaNightClock.phase_light(phase) if night else Vector4.ZERO
	# The brightness of its lit ground: a dusty surface seen at this phase, whose whole disc gives that light.
	var half := clampf(phase * 0.5, 0.001, PI * 0.5 - 0.001)
	var disc := maxf(1.0 - sin(half) * tan(half) * log(1.0 / tan(half * 0.5)), 0.001)
	_moon_surface = AaaNightClock.phase_light(phase) / disc


## How many times brighter than real everything is drawn at this hour, for a game's own lamps to follow.
func brighter() -> float:
	return _adapted


## True while the moon, not the sun, lights the clouds and the ground.
func _by_moon() -> bool:
	return night and sun_direction.y < MOON_TAKES_OVER and moon.direction.y > 0.0


## What street light adds to the clear sky straight up, in cd/m2.
func _city_zenith() -> float:
	var step := clampf(light_pollution - 1.0, 0.0, 7.999)
	return lerpf(BORTLE[int(step)], BORTLE[int(step) + 1], fposmod(step, 1.0))


## The light street lamps send up from the ground, as the sky's own four wavelengths and unit.
func _city() -> Vector4:
	if not night or light_pollution <= 1.0:
		return Vector4.ZERO
	var zenith := _city_zenith()
	var tint := city_light.srgb_to_linear()
	var bands := Vector4(tint.b, tint.g, 0.5 * (tint.g + tint.r), tint.r)
	var grey := 0.2126 * tint.r + 0.7152 * tint.g + 0.0722 * tint.b
	return AaaSkyAir.SOLAR * bands * (zenith * CITY_UP / SUN_LUX * _adapted / maxf(grey, 0.01))


func _city_toward() -> Vector2:
	return Vector2.from_angle(deg_to_rad(city_bearing - 90.0))


## The parameters of the glow over a city on one side: a sky without a lamp, laid out from that side.
func _city_params() -> PackedFloat32Array:
	if city_share <= 0.0 or _city() == Vector4.ZERO:
		return PackedFloat32Array()
	var values := _params(false, _city() * city_share, 1.0)
	var toward := _city_toward() * 0.01
	values[LAMP_AT] = toward.x
	values[LAMP_AT + 1] = -1.0
	values[LAMP_AT + 2] = toward.y
	return values


## Lets the stars flicker on. It costs nothing by day or when it is off.
func _twinkle(delta: float) -> void:
	var strength := twinkling if night and star_strength > 0.0 and sun_direction.y < 0.0 else 0.0
	var now := _flicker.get_pixel(0, 0)
	if strength == 0.0 and now.g == 0.0:
		return
	_flicker.set_pixel(0, 0, Color(fposmod(now.r + delta / 60.0, 1.0), strength, 0.0))
	_flicker_texture.update(_flicker)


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


func _measure_lamps() -> void:
	var light := _air.sunlight(_eye.y, sun_direction.y) * _adapted
	sun_energy = maxf(light.x, maxf(light.y, light.z))
	sun_colour = _colour_of(light)
	light = _air.light_through(_moon_solar, _eye.y, moon.direction.y)
	moon_energy = maxf(light.x, maxf(light.y, light.z))
	moon_colour = _colour_of(light)


func _colour_of(light: Vector3) -> Color:
	var most := maxf(light.x, maxf(light.y, light.z))
	var linear := light / most if most > 1e-12 else Vector3.ONE
	return Color(linear.x, linear.y, linear.z).linear_to_srgb()


func _eye_units() -> Vector3:
	return Vector3(_eye.x, _eye.y - origin_height_m * 0.001, _eye.z) * 1000.0 / metres_per_unit


func _drive_light() -> void:
	if not drive_light:
		return
	var by_moon := _by_moon()
	# A light that leads the sun can't also be the moon.
	var borrowed := by_moon and moon_light == null and sun_from != SunFrom.LIGHT
	if moon_light != null:
		_drive(moon_light, moon.direction, moon_colour, moon_energy if by_moon else 0.0, by_moon)
	if sun_light == null:
		return
	if borrowed:
		_drive(sun_light, moon.direction, moon_colour, moon_energy, true)
	else:
		_drive(sun_light, sun_direction, sun_colour, sun_energy, not by_moon)


## `shaded`: this light is the one that the cloud shadow map belongs to.
func _drive(light: DirectionalLight3D, toward: Vector3, colour: Color, strength: float, shaded: bool) -> void:
	if not (light == sun_light and sun_from == SunFrom.LIGHT) and light.is_inside_tree():
		var up := Vector3.UP if absf(toward.y) < 0.999 else Vector3.FORWARD
		light.global_basis = Basis.looking_at(-toward, up)
	light.light_color = colour
	if not _cast_shadows(light, shaded) and shaded and dim_light_under_clouds:
		strength *= sun_share(_eye_units(), 150.0)
	light.light_energy = strength
	light.visible = strength > 1e-9
	light.sky_mode = DirectionalLight3D.SKY_MODE_LIGHT_ONLY


## Lays the cloud shadow map over the ground through the light's projector. Only the fork's engine can (`aaa/4.7`); with
## any other this returns false, and the whole light dims with the shade at the camera.
func _cast_shadows(light: DirectionalLight3D, shaded: bool) -> bool:
	if not can_cast_shadows():
		return false
	var cast := shaded and dim_light_under_clouds and _shading() and _tables != null
	var map: Texture2D = _tables.shadow if cast else null
	if light.light_projector != map:
		light.light_projector = map
	if cast:
		var area := cloud_shadow_area()
		light.set(&"projector_area", Rect2(area.x - area.z * 0.5, area.y - area.z * 0.5, area.z, area.z))
		light.set(&"projector_height", -origin_height_m / metres_per_unit)
		light.set(&"projector_outside", _mean_shade)
	return true


## True when clouds cast moving shadows, false when they dim the whole sun.
static func can_cast_shadows() -> bool:
	return (ClassDB.class_has_method(&"DirectionalLight3D", &"set_projector_area")
		and RenderingServer.get_current_rendering_method() == "forward_plus")


## `one_side`: the share of `city` that lies on one side.
func _params(by_moon: bool, city: Vector4, one_side := 0.0) -> PackedFloat32Array:
	var lamp := moon.direction if by_moon else sun_direction
	var solar := _moon_solar if by_moon else AaaSkyAir.SOLAR * _adapted
	var shift := _wind_shift + cloud_offset_km
	var side := _city_toward() * one_side
	# Fade the shape and the matching cover curve together. Closed decks and storms keep their old profile.
	var fair := (1.0 - smoothstep(0.35, 0.78, cloud_cover)) * (1.0 - smoothstep(0.0, 0.65, storminess))
	var cover := lerpf(_cover_setting(COVER), _cover_setting(FAIR_COVER), fair)
	var values := PackedFloat32Array()
	for vector: Vector4 in [
		_air.rayleigh, _air.aerosol, _air.aerosol_loss, _air.ozone, solar,
		_air.rows[0], _air.rows[1], _air.rows[2],
		Vector4(_air.aerosol_height, haze_forward, ground_colour_brightness, _eye.y),
		Vector4(lamp.x, lamp.y, lamp.z, 1.0 - cloud_cover),
		Vector4(cloud_base_km, cloud_thickness_km, cover, cloud_density),
		Vector4(shift.x, shift.y, _eye.x, _eye.z),
		Vector4(weather_size_km, cloud_size_km, cloud_detail_km, cloud_detail),
		Vector4(8.5, cirrus, 24.0, cloud_height_variation),
		Vector4(_eye.x, _eye.z, shadow_side_km, fair), city,
		Vector4(altocumulus_height_km, altocumulus, storminess, rain),
		Vector4(side.x, side.y, 0.0, 0.0),
	]:
		values.append_array([vector.x, vector.y, vector.z, vector.w])
	return values


func _cover_setting(curve: Array[Vector2]) -> float:
	for i in range(1, curve.size()):
		if cloud_cover <= curve[i].x:
			return remap(cloud_cover, curve[i - 1].x, curve[i].x, curve[i - 1].y, curve[i].y)
	return 1.0


## Takes shadow map `map` as the newest. It fades in like the clouds, or with `at_once` is there now.
func _keep_shade(shade: PackedFloat32Array, map: int, place: Vector4, side_km: float, axis: Vector2,
		at_once: bool) -> void:
	if map != _shade_map:
		return  # a newer one was asked for since
	# Only maps of the same size fade.
	at_once = at_once or _shade.is_empty() or side_km != _shade_side
	_shade_before = shade if at_once else _shade
	_shade = shade
	_shade_offset = Vector2.ZERO if at_once else Vector2(place.z - _shade_place.z + _shade_place.x - place.x,
		place.w - _shade_place.w + _shade_place.y - place.y) / side_km
	_shade_place = place
	_shade_axes = Vector4(axis.x, axis.y, _shade_axes.x, _shade_axes.y)
	_shade_side = side_km
	var sum := 0.0
	for i in range(0, shade.size(), 7):
		sum += shade[i]
	_mean_before = _mean_shade
	_mean_now = sum * 7.0 / maxf(shade.size(), 1.0)
	_fade_shade(1.0 if at_once else 0.0)
	_drive_light()
	_shade_haze()


func _fade_shade(share: float) -> void:
	_shade_fade = share
	_mean_shade = lerpf(_mean_before, _mean_now, share)
	_tables.fade_shadow(_shade_map, _shade_offset * _shade_side, _shade_side, share, _shade_axes)


## `wait`: read the shadow back at once.
func _begin_dome(wait := false) -> void:
	_tables.set_cloud_params(_params(_by_moon(), _city(), city_share), _by_moon())
	var shift := _wind_shift + cloud_offset_km
	_dome_places[_next] = Vector4(shift.x, shift.y, _eye.x, _eye.z)
	_shade_map = 1 - _shade_map
	var axis := Vector2(lamp_direction().x, lamp_direction().z)
	axis = axis.normalized() if axis.length() > 1e-4 else Vector2.RIGHT
	_tables.update_shadow(_shade_map)
	_tables.read_shadow(_shade_map, _keep_shade.bind(_shade_map, _dome_places[_next], shadow_side_km, axis, wait),
		wait)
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
	_feed_night()


func _feed_night() -> void:
	_set_once(&"has_night", night)
	if not night:
		return
	var moon_rgb := _air.to_rgb(AaaSkyAir.SOLAR * MOON_TINT) / PI
	var colour := moon_colour.srgb_to_linear()
	var through := Vector3(colour.r, colour.g, colour.b) * moon_energy
	var radius := moon.radius * moon_size
	var full := FULL_MOON * moon_strength * _adapted
	var real := full * _moon_surface / (moon.radius * moon.radius)
	_material.set_shader_parameter(&"moon", moon.direction)
	_material.set_shader_parameter(&"moon_radius", radius)
	_material.set_shader_parameter(&"to_moon", moon.to_moon)
	_material.set_shader_parameter(&"moon_disc", moon_rgb * minf(real, moon_disc_limit) * energy)
	_material.set_shader_parameter(&"shadow", moon.shadow)
	_material.set_shader_parameter(&"shadow_size", Vector2(moon.umbra, moon.penumbra) if moon.in_shadow() else Vector2.ZERO)
	# The sunlit side is held at `moon_disc_limit`; the copper beside it may come up to its own brightness, but as eyes and
	# cameras go by the brightest thing in view, to no more than a hint while much of the sunlit side is left.
	var most := 0.7 / (1.0 + 30.0 * (1.0 - moon_eclipsed)) / AaaNightClock.SHADOW_LIGHT.w
	var side := smoothstep(moon.umbra, moon.penumbra, moon.shadow.length() + 1.0) if moon.in_shadow() else 1.0
	_material.set_shader_parameter(&"shadow_exposure",
		clampf(1.5 / maxf(side, 0.03), 1.0, maxf(real / moon_disc_limit, 1.0)))
	_material.set_shader_parameter(&"moon_glare", through * moon_glare)
	_material.set_shader_parameter(&"moon_glare_most", 0.3 * moon_disc_limit * energy)
	_material.set_shader_parameter(&"shadow_gain", clampf(real / moon_disc_limit, 1.0, most))
	_feed_planets()
	_material.set_shader_parameter(&"has_city", city_share > 0.0 and light_pollution > 1.0)
	var toward := _city_toward()
	_material.set_shader_parameter(&"city", Vector3(toward.x, 0.0, toward.y))
	_material.set_shader_parameter(&"to_stars", _to_stars)
	_material.set_shader_parameter(&"star_scale", star_strength * energy * _adapted / SUN_LUX)
	_material.set_shader_parameter(&"milky_way_most",
		Vector3(0.68, 0.70, 0.74) * (AaaStars.MILKY_WAY_MOST * PI * energy * _adapted / SUN_LUX))
	_material.set_shader_parameter(&"airglow", Vector3(1.0, 1.0, 1.0) * (AIRGLOW * PI * energy * _adapted / SUN_LUX))


## Lays the cloud shadow map over the haze. It has shafts only where some of the light gets through.
func _shade_haze() -> void:
	haze.shaded = not _shade.is_empty() and _shading() and cloud_cover < 1.0 and lamp_direction().y > 0.0
	haze.shaded_lamp = int(_by_moon())
	haze.shaft_strength = shaft_strength
	haze.lamp = lamp_direction()
	var area := cloud_shadow_area() * metres_per_unit * 0.001
	haze.shade = Vector4(area.x, area.y, _shade_axes.x, _shade_axes.y)


func _feed_planets() -> void:
	var days := AaaNightClock.days_since_2000(year, month, day, hour - utc_offset)
	planets = AaaNightClock.planets(latitude, longitude, days)
	var white := AaaSkyAir.daylight(white_kelvin)
	var places := PackedVector3Array()
	var lights := PackedVector3Array()
	for planet in planets:
		if planets[planet].direction.y > 0.0:
			places.append(planets[planet].direction)
			lights.append(AaaStars.colour(PLANET_COLOURS[planet]) / white * AaaStars.light(planets[planet].magnitude))
	_material.set_shader_parameter(&"planet_count", places.size())
	places.resize(PLANET_COLOURS.size())
	lights.resize(PLANET_COLOURS.size())
	_material.set_shader_parameter(&"planets", places)
	_material.set_shader_parameter(&"planet_light", lights)


func _feed_material() -> void:
	_shade_haze()
	_set_once(&"has_clouds", _cloudy())
	if not _cloudy():
		return
	_set_once(&"clouds_now", _tables.domes[_now])
	_set_once(&"clouds_before", _tables.domes[_before])
	var now := _wind_shift + cloud_offset_km
	_set_once(&"shift_now", _seen_shift(_dome_places[_now], now))
	_set_once(&"shift_before", _seen_shift(_dome_places[_before], now))
	_set_once(&"clouds_fade", _fade)
	var seen_at := cloud_base_km + cloud_thickness_km * 0.3 if cloud_cover > 0.0 else altocumulus_height_km
	_set_once(&"cloud_height", maxf(seen_at - _eye.y, 0.1))


## How far to move the point a dome is read at: against the wind since it was drawn, along with the eye.
func _seen_shift(place: Vector4, wind_now: Vector2) -> Vector3:
	return Vector3(place.x - wind_now.x + _eye.x - place.z, 0.0, place.y - wind_now.y + _eye.z - place.w)


## A changed parameter makes Godot draw the sky's reflection map again, so only real changes are passed on.
func _set_once(parameter: StringName, value: Variant) -> void:
	if _material.get_shader_parameter(parameter) != value:
		_material.set_shader_parameter(parameter, value)


func _first3(v: Vector4) -> Vector3:
	return Vector3(v.x, v.y, v.z)
