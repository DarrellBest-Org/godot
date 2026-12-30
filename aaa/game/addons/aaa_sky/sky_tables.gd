class_name AaaSkyTables
extends RefCounted
## The GPU side of AaaSky: the tables its sky shader, haze and clouds read, and the compute passes that fill them.
## AaaSky asks for passes on the main thread; they run on the render thread. Nothing is read back.

const SHADERS: Dictionary[StringName, String] = {
	&"transmittance": "res://addons/aaa_sky/shaders/transmittance.glsl",
	&"multiple": "res://addons/aaa_sky/shaders/multiple.glsl",
	&"sky_view": "res://addons/aaa_sky/shaders/sky_view.glsl",
	&"cloud_noise": "res://addons/aaa_sky/shaders/cloud_noise.glsl",
	&"clouds": "res://addons/aaa_sky/shaders/clouds.glsl",
	&"cloud_shadow": "res://addons/aaa_sky/shaders/cloud_shadow.glsl",
	&"cloud_shadow_fade": "res://addons/aaa_sky/shaders/cloud_shadow_fade.glsl",
	&"air_mean": "res://addons/aaa_sky/shaders/air_mean.glsl",
}
const TRANSMITTANCE_SIZE := Vector2i(256, 64)
const MULTIPLE_SIZE := Vector2i(128, 32)
const SKY_SIZE := Vector2i(256, 256)
const NOISE_SIZE := 128
const DETAIL_SIZE := 64
const WEATHER_SIZE := 512
const WEATHER_SLICES := 2
const SHADOW_SIZE := 512
const PARAM_VECTORS := 18
const HALF := RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT

## What materials read. Their contents change in place.
var transmittance := Texture2DRD.new()
var sky_view := Texture2DRD.new()
## The same sky lit by the moon.
var moon_view := Texture2DRD.new()
## The glow of a city on one side, laid out from that side; only drawn while `city_on_one_side`.
var city_view := Texture2DRD.new()
var city_on_one_side := false
## Three cloud domes: one shown, one it fades from, one being drawn.
var domes: Array[Texture2DRD] = [Texture2DRD.new(), Texture2DRD.new(), Texture2DRD.new()]
var shadow := Texture2DRD.new()
## Set on the render thread, for AaaSkyHaze, which runs there.
var params: RID
var moon_params: RID
var city_params: RID
var transmittance_rid: RID
var multiple_rid: RID
## The clouds' shadows in the air, and their mean.
var air_shadow_rid: RID
var air_mean_rid: RID
var linear: RID
var repeat: RID
var failed := false
var dome_size := 0

var _rd: RenderingDevice
var _owned: Array[RID] = []
var _shaders: Dictionary[StringName, RID] = {}
var _pipelines: Dictionary[StringName, RID] = {}
var _sky_rid: RID
var _moon_sky_rid: RID
var _city_sky_rid: RID
## Which of the two skies lights the clouds from their own lamp.
var _clouds_by_moon := false
var _dome_rids: Array[RID] = []
## The parameters a dome began with, so all its tiles agree while the sun and wind go on.
var _cloud_params: RID
var _shadow_rid: RID
## The two last maps, which `_shadow_rid` fades between.
var _shadow_rids: Array[RID] = []
var _air_rids: Array[RID] = []
var _noise_rids: Array[RID] = []
var _noise_ready := false
## The frame the last cloud tile was recorded in.
var _tile_frame := -1


func _init(dome_side: int) -> void:
	_rd = RenderingServer.get_rendering_device()
	dome_size = dome_side
	if _rd != null:
		RenderingServer.call_on_render_thread(_create)


static func available() -> bool:
	return RenderingServer.get_rendering_device() != null


func _notification(what: int) -> void:
	if what != NOTIFICATION_PREDELETE or _rd == null:
		return
	# The materials' textures let go first; then the render thread frees, after any frame still reading them.
	for texture: Texture2DRD in [transmittance, sky_view, moon_view, city_view, shadow, domes[0], domes[1], domes[2]]:
		texture.texture_rd_rid = RID()
	var rd := _rd
	var owned := _owned
	RenderingServer.call_on_render_thread(func() -> void:
		for rid in owned:
			if rid.is_valid():
				rd.free_rid(rid))


## Fills the parameter blocks of the sky and haze, one for each lamp; every later pass sees them. `by_city` is empty
## while no city stands out on one side.
func set_params(by_sun: PackedFloat32Array, by_moon: PackedFloat32Array, by_city: PackedFloat32Array) -> void:
	assert(by_sun.size() == PARAM_VECTORS * 4 and by_moon.size() == PARAM_VECTORS * 4)
	RenderingServer.call_on_render_thread(func() -> void:
		_fill(params, by_sun.to_byte_array())
		_fill(moon_params, by_moon.to_byte_array())
		city_on_one_side = not by_city.is_empty()
		if city_on_one_side:
			_fill(city_params, by_city.to_byte_array()))


## The same for the clouds and their shadow, which one lamp lights.
func set_cloud_params(values: PackedFloat32Array, by_moon: bool) -> void:
	assert(values.size() == PARAM_VECTORS * 4)
	RenderingServer.call_on_render_thread(func() -> void:
		_clouds_by_moon = by_moon
		_fill(_cloud_params, values.to_byte_array()))


## The tables that depend only on what the air is made of.
func update_air() -> void:
	RenderingServer.call_on_render_thread(func() -> void:
		_run(&"transmittance", [_block(), _image(1, transmittance_rid)], TRANSMITTANCE_SIZE)
		_run(&"multiple", [_block(), _sampled(1, transmittance_rid), _image(2, multiple_rid)], MULTIPLE_SIZE))


func update_sky() -> void:
	RenderingServer.call_on_render_thread(func() -> void:
		var lamps := [[params, _sky_rid], [moon_params, _moon_sky_rid]]
		if city_on_one_side:
			lamps.append([city_params, _city_sky_rid])
		for lamp: Array in lamps:
			_run(&"sky_view", [block(lamp[0]), _sampled(1, transmittance_rid), _sampled(2, multiple_rid),
				_image(3, lamp[1])], SKY_SIZE))


## Draws `extent` texels of cloud dome `dome` from `origin`. Several in one frame reach the GPU one at a time.
func update_clouds(dome: int, origin: Vector2i, extent: Vector2i, max_steps: int) -> void:
	RenderingServer.call_on_render_thread(func() -> void:
		_make_noise()
		if _tile_frame == Engine.get_process_frames():
			_hand_over()
		_tile_frame = Engine.get_process_frames()
		_run(&"clouds", [block(_cloud_params), _sampled(1, transmittance_rid), _sampled(2, multiple_rid),
			_sampled(3, _moon_sky_rid if _clouds_by_moon else _sky_rid), _image(4, _dome_rids[dome]),
			_sampled(5, _sky_rid if _clouds_by_moon else _moon_sky_rid)], extent,
			PackedInt32Array([origin.x, origin.y, extent.x, extent.y, max_steps, 0, 0, 0]).to_byte_array(), true))


func update_shadow(map: int) -> void:
	RenderingServer.call_on_render_thread(func() -> void:
		_make_noise()
		_run(&"cloud_shadow", [block(_cloud_params), _image(1, _shadow_rids[map]), _image(2, _air_rids[map])],
			Vector2i(SHADOW_SIZE, SHADOW_SIZE), PackedByteArray(), true))


## Makes `shadow` out of `share` of map `newest` and the rest of the other one, which lies `offset_km` from it
## and is `side_km` wide. The same for the air's, which lie along `axes`: the newest one's (x, y) and the other's.
func fade_shadow(newest: int, offset_km: Vector2, side_km: float, share: float, axes: Vector4) -> void:
	RenderingServer.call_on_render_thread(func() -> void:
		_run(&"cloud_shadow_fade", [_sampled(1, _shadow_rids[1 - newest]), _sampled(2, _shadow_rids[newest]),
			_image(3, _shadow_rid), _sampled(4, _air_rids[1 - newest]), _sampled(5, _air_rids[newest]),
			_image(6, air_shadow_rid)], Vector2i(SHADOW_SIZE, SHADOW_SIZE),
			PackedFloat32Array([offset_km.x, offset_km.y, side_km, share, axes.x, axes.y, axes.z, axes.w]).to_byte_array())
		_run(&"air_mean", [_sampled(1, air_shadow_rid), _image(2, air_mean_rid)], Vector2i.ONE))


## Hands shadow map `map` to `done` as SHADOW_SIZE squared floats: some frames later, or before returning (which waits
## for the GPU) when `now`.
func read_shadow(map: int, done: Callable, now: bool) -> void:
	RenderingServer.call_on_render_thread(func() -> void:
		if failed:
			return
		if now:
			done.call_deferred(_rd.texture_get_data(_shadow_rids[map], 0).to_float32_array())
		else:
			_rd.texture_get_data_async(_shadow_rids[map], 0, func(bytes: PackedByteArray) -> void:
				done.call_deferred(bytes.to_float32_array())))


func _create() -> void:
	for shader: StringName in SHADERS:
		_shaders[shader] = compile(_rd, SHADERS[shader])
		if not _shaders[shader].is_valid():
			failed = true
			return
		_owned.append(_shaders[shader])  # a shader frees its pipeline with it
		_pipelines[shader] = _rd.compute_pipeline_create(_shaders[shader])
	linear = _sampler(RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE)
	repeat = _sampler(RenderingDevice.SAMPLER_REPEAT_MODE_REPEAT)
	var empty := PackedByteArray()
	empty.resize(PARAM_VECTORS * 16)
	params = _rd.uniform_buffer_create(empty.size(), empty)
	_cloud_params = _rd.uniform_buffer_create(empty.size(), empty)
	moon_params = _rd.uniform_buffer_create(empty.size(), empty)
	city_params = _rd.uniform_buffer_create(empty.size(), empty)
	_owned.append_array([params, moon_params, city_params, _cloud_params])
	transmittance_rid = _texture(TRANSMITTANCE_SIZE, RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT)
	multiple_rid = _texture(MULTIPLE_SIZE, HALF)
	_sky_rid = _texture(SKY_SIZE, HALF)
	_moon_sky_rid = _texture(SKY_SIZE, HALF)
	_city_sky_rid = _texture(SKY_SIZE, HALF)
	for i in 3:
		_shadow_rids.append(_texture(Vector2i(SHADOW_SIZE, SHADOW_SIZE), RenderingDevice.DATA_FORMAT_R32_SFLOAT))
		_rd.texture_clear(_shadow_rids[i], Color.WHITE, 0, 1, 0, 1)
		_air_rids.append(_texture(Vector2i(SHADOW_SIZE, SHADOW_SIZE), HALF))
		_rd.texture_clear(_air_rids[i], Color.WHITE, 0, 1, 0, 1)
	_shadow_rid = _shadow_rids.pop_back()
	air_shadow_rid = _air_rids.pop_back()
	air_mean_rid = _texture(Vector2i.ONE, HALF)
	_rd.texture_clear(air_mean_rid, Color.WHITE, 0, 1, 0, 1)
	for i in domes.size():
		_dome_rids.append(_texture(Vector2i(dome_size, dome_size), HALF))
		_rd.texture_clear(_dome_rids[i], Color(0.0, 0.0, 0.0, 1.0), 0, 1, 0, 1)
		domes[i].texture_rd_rid = _dome_rids[i]
	for size: Vector3i in [Vector3i.ONE * NOISE_SIZE, Vector3i.ONE * DETAIL_SIZE, Vector3i(WEATHER_SIZE, WEATHER_SIZE, WEATHER_SLICES)]:
		_noise_rids.append(_texture(Vector2i(size.x, size.y), HALF, size.z))
	transmittance.texture_rd_rid = transmittance_rid
	sky_view.texture_rd_rid = _sky_rid
	moon_view.texture_rd_rid = _moon_sky_rid
	city_view.texture_rd_rid = _city_sky_rid
	shadow.texture_rd_rid = _shadow_rid


func _fill(buffer: RID, bytes: PackedByteArray) -> void:
	if not failed:
		_rd.buffer_update(buffer, 0, bytes.size(), bytes)


## Sends what is recorded so far to the GPU and waits for it, so what comes next is a submission of its own. Windows and
## Linux reset the GPU when one runs for 2 seconds, and a whole cloud dome can on a weak one. The main RenderingDevice
## has no `submit`: reading a texture back is what makes it send its work early.
func _hand_over() -> void:
	if not failed:
		_rd.texture_get_data(air_mean_rid, 0)


func _make_noise() -> void:
	if _noise_ready or failed:
		return
	_noise_ready = true
	for kind in 3:
		var depth := [NOISE_SIZE, DETAIL_SIZE, WEATHER_SLICES][kind] as int
		var side := [NOISE_SIZE, DETAIL_SIZE, WEATHER_SIZE][kind] as int
		_run(&"cloud_noise", [_image(0, _noise_rids[kind])], Vector2i(side, side),
			PackedInt32Array([kind, 0, 0, 0]).to_byte_array(), false, Vector3i(4, 4, 4), depth)
		_hand_over()


func _run(pass_name: StringName, uniforms: Array, extent: Vector2i, push := PackedByteArray(), noise := false,
		group := Vector3i(8, 8, 1), depth := 1) -> void:
	if failed:
		return
	var shader := _shaders[pass_name]
	var uniform_set := UniformSetCacheRD.get_cache(shader, 0, uniforms)
	var noise_set := RID()
	if noise:
		var volumes: Array[RDUniform] = []
		for i in 3:
			volumes.append(sampled(i, repeat, _noise_rids[i]))
		noise_set = UniformSetCacheRD.get_cache(shader, 1, volumes)
	_rd.draw_command_begin_label("AaaSky " + pass_name, Color.SKY_BLUE)
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, _pipelines[pass_name])
	_rd.compute_list_bind_uniform_set(list, uniform_set, 0)
	if noise:
		_rd.compute_list_bind_uniform_set(list, noise_set, 1)
	if not push.is_empty():
		_rd.compute_list_set_push_constant(list, push, push.size())
	_rd.compute_list_dispatch(list, ceili(extent.x / float(group.x)), ceili(extent.y / float(group.y)),
		ceili(depth / float(group.z)))
	_rd.compute_list_end()
	_rd.draw_command_end_label()


func _texture(size: Vector2i, format: RenderingDevice.DataFormat, depth := 0) -> RID:
	var description := RDTextureFormat.new()
	description.width = size.x
	description.height = size.y
	description.format = format
	if depth > 0:
		description.texture_type = RenderingDevice.TEXTURE_TYPE_3D
		description.depth = depth
	description.usage_bits = (RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT)
	var rid := _rd.texture_create(description, RDTextureView.new())
	_owned.append(rid)
	return rid


func _sampler(mode: RenderingDevice.SamplerRepeatMode) -> RID:
	var state := RDSamplerState.new()
	state.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.repeat_u = mode
	state.repeat_v = mode
	state.repeat_w = mode
	var rid := _rd.sampler_create(state)
	_owned.append(rid)
	return rid


func _block() -> RDUniform:
	return block(params)


func _sampled(binding: int, texture: RID) -> RDUniform:
	return sampled(binding, linear, texture)


func _image(binding: int, texture: RID) -> RDUniform:
	return image(binding, texture)


static func block(buffer: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	uniform.binding = 0
	uniform.add_id(buffer)
	return uniform


static func sampled(binding: int, sampler: RID, texture: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	uniform.binding = binding
	uniform.add_id(sampler)
	uniform.add_id(texture)
	return uniform


static func image(binding: int, texture: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	uniform.binding = binding
	uniform.add_id(texture)
	return uniform


static func compile(rd: RenderingDevice, path: String) -> RID:
	var file := load(path) as RDShaderFile
	if file == null:
		push_error("AaaSky: cannot load %s" % path)
		return RID()
	var spirv := file.get_spirv()
	if not spirv.compile_error_compute.is_empty():
		push_error("AaaSky: %s: %s" % [path, spirv.compile_error_compute])
		return RID()
	return rd.shader_create_from_spirv(spirv)
