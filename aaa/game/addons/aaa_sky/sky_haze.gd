class_name AaaSkyHaze
extends CompositorEffect
## Distance haze from the same air as the sky: far things lose their own light, blue first, and gain the light the air
## scatters toward the eye, so they fade into the sky behind them whatever the hour. AaaSky makes and feeds it; put it
## first on the Compositor (exposure and lens effects should see the hazed frame). It covers opaque surfaces and what
## is drawn over them; glass and particles get the haze of the surface behind them. Leave Environment's own distance
## fog off with it; volumetric fog still adds what is close.

const VOLUME := Vector3i(32, 32, 32)
const CONTEXT := &"aaa_sky"
const VOLUME_SHADER := "res://addons/aaa_sky/shaders/haze_volume.glsl"
const APPLY_SHADER := "res://addons/aaa_sky/shaders/haze_apply.glsl"

## How far the grid reaches, in kilometres; farther things get its last value.
@export_range(1.0, 100.0, 0.5) var range_km := 40.0

var tables: AaaSkyTables
## Kilometres per unit of the world, and the height of the world's origin above the sky's ground.
var km_per_unit := 0.001
var origin_height := 0.0
## Whether the moon lights the haze as well.
var moonlit := false

var _rd: RenderingDevice
var _volume_shader: RID
var _apply_shader: RID
var _volume_pipeline: RID
var _apply_pipeline: RID
var _nearest: RID
var _owned: Array[RID] = []


func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	access_resolved_color = true
	access_resolved_depth = true
	_rd = RenderingServer.get_rendering_device()
	if _rd != null:
		RenderingServer.call_on_render_thread(_create)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _rd != null:
		var rd := _rd
		var owned := _owned
		RenderingServer.call_on_render_thread(func() -> void:
			for rid in owned:
				if rid.is_valid():
					rd.free_rid(rid))


func _create() -> void:
	_volume_shader = AaaSkyTables.compile(_rd, VOLUME_SHADER)
	_apply_shader = AaaSkyTables.compile(_rd, APPLY_SHADER)
	_nearest = _rd.sampler_create(RDSamplerState.new())
	_owned.append_array([_volume_shader, _apply_shader, _nearest])
	if _volume_shader.is_valid() and _apply_shader.is_valid():
		_volume_pipeline = _rd.compute_pipeline_create(_volume_shader)
		_apply_pipeline = _rd.compute_pipeline_create(_apply_shader)


func _render_callback(_callback_type: int, render_data: RenderData) -> void:
	if tables == null or tables.failed or not _apply_pipeline.is_valid():
		return
	var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene := render_data.get_render_scene_data() as RenderSceneDataRD
	if buffers == null or scene == null:
		return
	var size := buffers.get_internal_size()
	if size.x < 1 or size.y < 1:
		return
	var views := buffers.get_view_count()
	if not buffers.has_texture(CONTEXT, &"added_0"):
		for view in views:
			for layer in ["added_", "kept_"]:
				_make_volume(buffers, StringName(layer + str(view)))
	var camera := scene.get_cam_transform()
	_rd.draw_command_begin_label("AaaSkyHaze", Color.WHITE)
	for view in views:
		var unproject := scene.get_view_projection(view).inverse()
		var corner := camera.basis * _ray(unproject, -1.0, -1.0)
		var across := camera.basis * _ray(unproject, 1.0, -1.0) - corner
		var down := camera.basis * _ray(unproject, -1.0, 1.0) - corner
		var eye := camera * scene.get_view_eye_offset(view)
		var added := buffers.get_texture(CONTEXT, StringName("added_" + str(view)))
		var kept := buffers.get_texture(CONTEXT, StringName("kept_" + str(view)))
		var lamps: Array[RID] = [tables.params]
		if moonlit:
			lamps.append(tables.moon_params)
		for i in lamps.size():
			_dispatch(_volume_pipeline, _volume_shader, [
				AaaSkyTables.block(lamps[i]), AaaSkyTables.sampled(1, tables.linear, tables.transmittance_rid),
				AaaSkyTables.sampled(2, tables.linear, tables.multiple_rid), AaaSkyTables.image(3, added),
				AaaSkyTables.image(4, kept),
			], PackedFloat32Array([
				corner.x, corner.y, corner.z, 0.0, across.x, across.y, across.z, 0.0, down.x, down.y, down.z, range_km,
				origin_height + eye.y * km_per_unit, float(i), 0.0, 0.0,
			]), Vector2i(VOLUME.x, VOLUME.y))
		var push := PackedFloat32Array()
		for column: Vector4 in [unproject.x, unproject.y, unproject.z, unproject.w]:
			push.append_array([column.x, column.y, column.z, column.w])
		push.append_array([size.x, size.y, range_km, km_per_unit])
		_dispatch(_apply_pipeline, _apply_shader, [
			AaaSkyTables.image(0, buffers.get_color_layer(view)),
			AaaSkyTables.sampled(1, _nearest, buffers.get_depth_layer(view)),
			AaaSkyTables.sampled(2, tables.linear, added), AaaSkyTables.sampled(3, tables.linear, kept),
		], push, size)
	_rd.draw_command_end_label()


## The view ray through a point of the screen, one unit long along the view axis.
func _ray(unproject: Projection, x: float, y: float) -> Vector3:
	var at := unproject * Vector4(x, y, 0.5, 1.0)
	var point := Vector3(at.x, at.y, at.z) / at.w
	return point / absf(point.z)


func _make_volume(buffers: RenderSceneBuffersRD, volume: StringName) -> void:
	var format := RDTextureFormat.new()
	format.texture_type = RenderingDevice.TEXTURE_TYPE_3D
	format.format = AaaSkyTables.HALF
	format.width = VOLUME.x
	format.height = VOLUME.y
	format.depth = VOLUME.z
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	buffers.create_texture_from_format(CONTEXT, volume, format, RDTextureView.new(), true)


func _dispatch(pipeline: RID, shader: RID, uniforms: Array, push: PackedFloat32Array, extent: Vector2i) -> void:
	var uniform_set := UniformSetCacheRD.get_cache(shader, 0, uniforms)
	var bytes := push.to_byte_array()
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, pipeline)
	_rd.compute_list_bind_uniform_set(list, uniform_set, 0)
	_rd.compute_list_set_push_constant(list, bytes, bytes.size())
	_rd.compute_list_dispatch(list, ceili(extent.x / 8.0), ceili(extent.y / 8.0), 1)
	_rd.compute_list_end()
