class_name AaaSkyHaze
extends CompositorEffect
## Distance haze from the same air as the sky: far things lose their own light, blue first, and gain the light the air
## scatters toward the eye, so they fade into the sky behind them whatever the hour. AaaSky makes and feeds it; put it
## first on the Compositor (exposure and lens effects should see the hazed frame). Under broken clouds their shadows
## show in it as shafts and dark bands. It covers opaque surfaces and what is drawn over them; a transparent material
## gets the haze of the surface behind it, unless it asks for its own (see `feed`). Environment's own distance fog is for
## weather thicker than this air: tell it how thick (`fog_density`). Volumetric fog still adds what is close.

## Cells across, down and away.
const VOLUME := Vector3i(64, 40, 48)
## Texels of what the clouds' shadows do to the sky: rays in it are finer than the haze's cells.
const SHAFTS := Vector2i(384, 216)
const CONTEXT := &"aaa_sky"
const VOLUME_SHADER := "res://addons/aaa_sky/shaders/haze_volume.glsl"
const SHAFTS_SHADER := "res://addons/aaa_sky/shaders/haze_shafts.glsl"
const APPLY_SHADER := "res://addons/aaa_sky/shaders/haze_apply.glsl"

## How far the grid reaches, in kilometres; farther things get its last value.
@export_range(1.0, 100.0, 0.5) var range_km := 40.0
## Contrast of the shafts of light under clouds: 1 is what this air gives, 0 leaves only an even shade.
@export_range(0.0, 4.0, 0.05) var shaft_strength := 1.0
## Environment's fog_density while its fog is on (exponential mode), 0 without: the haze is then only of the air in front
## of what is seen of that fog. Materials given to `feed` do not know it yet.
@export_range(0.0, 1.0, 0.0001, "or_greater") var fog_density := 0.0

var tables: AaaSkyTables
## Kilometres per unit of the world, and the height of the world's origin above the sky's ground.
var km_per_unit := 0.001
var origin_height := 0.0
## Whether the moon lights the haze as well.
var moonlit := false
## Whether clouds shade it, which lamp they shade (0 the sun, 1 the moon), and their shadow map: its centre in km
## and its axis, both (x, z).
var shaded := false
var shaded_lamp := 0
var shade := Vector4(0.0, 0.0, 1.0, 0.0)
## Toward that lamp.
var lamp := Vector3.UP

var _rd: RenderingDevice
var _volume_shader: RID
var _shafts_shader: RID
var _apply_shader: RID
var _volume_pipeline: RID
var _shafts_pipeline: RID
var _apply_pipeline: RID
var _nearest: RID
var _owned: Array[RID] = []
## Copies of the last frame's volumes for transparent materials, made only once a material asked for them.
var _for_materials: Array[Texture3DRD] = []
## The textures behind them, for the render thread.
var _copies: Array[RID] = []
## What the frame that is being drawn uses. Only the render thread touches it: with the engine's separate render thread,
## the values above change while that frame is drawn, and new tables are set before they exist.
var _look: Look
## The last looks handed over, so that they and their tables are let go here and not on the render thread.
var _handed: Array[Look] = []


class Look:
	var tables: AaaSkyTables
	var range_km: float
	var shaft_strength: float
	var fog_density: float
	var km_per_unit: float
	var origin_height: float
	var moonlit: bool
	var shaded: bool
	var shaded_lamp: int
	var shade: Vector4
	var lamp: Vector3


func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	access_resolved_color = true
	access_resolved_depth = true
	_rd = RenderingServer.get_rendering_device()
	if _rd != null:
		RenderingServer.call_on_render_thread(_create)
		RenderingServer.frame_pre_draw.connect(_hand_over)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _rd != null:
		for texture in _for_materials:
			texture.texture_rd_rid = RID()
		var rd := _rd
		var owned := _owned
		RenderingServer.call_on_render_thread(func() -> void:
			for rid in owned:
				if rid.is_valid():
					rd.free_rid(rid))


## Lets a transparent material whose shader includes haze_material.gdshaderinc take the haze of its own distance. Once is
## enough, until the haze is turned off or on again. With several viewports it is the haze of the one drawn last.
func feed(material: ShaderMaterial) -> void:
	if _rd == null:
		return
	if _for_materials.is_empty():
		_for_materials = [Texture3DRD.new(), Texture3DRD.new()]
		RenderingServer.call_on_render_thread(_create_for_materials)
	material.set_shader_parameter(&"aaa_haze_added", _for_materials[0])
	material.set_shader_parameter(&"aaa_haze_kept", _for_materials[1])
	material.set_shader_parameter(&"aaa_haze_fed", enabled)


func _create_for_materials() -> void:
	for i in 2:
		var rid := _rd.texture_create(_volume_format(), RDTextureView.new())
		_rd.texture_clear(rid, [Color(0.0, 0.0, 0.0, 1.0), Color(1.0, 1.0, 1.0, 0.001)][i], 0, 1, 0, 1)
		_owned.append(rid)
		_for_materials[i].texture_rd_rid = rid
		_copies.append(rid)


## Gives the render thread the values that the next frame is drawn with.
func _hand_over() -> void:
	var look := Look.new()
	look.tables = tables
	look.range_km = range_km
	look.shaft_strength = shaft_strength
	look.fog_density = fog_density
	look.km_per_unit = km_per_unit
	look.origin_height = origin_height
	look.moonlit = moonlit
	look.shaded = shaded
	look.shaded_lamp = shaded_lamp
	look.shade = shade
	look.lamp = lamp
	RenderingServer.call_on_render_thread(_take.bind(look))
	_handed.append(look)
	if _handed.size() > 3:
		_handed.pop_front()


func _take(look: Look) -> void:
	_look = look


func _create() -> void:
	_volume_shader = AaaSkyTables.compile(_rd, VOLUME_SHADER)
	_shafts_shader = AaaSkyTables.compile(_rd, SHAFTS_SHADER)
	_apply_shader = AaaSkyTables.compile(_rd, APPLY_SHADER)
	_nearest = _rd.sampler_create(RDSamplerState.new())
	_owned.append_array([_volume_shader, _shafts_shader, _apply_shader, _nearest])
	if _volume_shader.is_valid() and _shafts_shader.is_valid() and _apply_shader.is_valid():
		_volume_pipeline = _rd.compute_pipeline_create(_volume_shader)
		_shafts_pipeline = _rd.compute_pipeline_create(_shafts_shader)
		_apply_pipeline = _rd.compute_pipeline_create(_apply_shader)


func _render_callback(_callback_type: int, render_data: RenderData) -> void:
	var look := _look
	if look == null or look.tables == null or look.tables.failed or not _apply_pipeline.is_valid():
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
				buffers.create_texture_from_format(CONTEXT, StringName(layer + str(view)), _volume_format(),
					RDTextureView.new(), true)
			buffers.create_texture(CONTEXT, StringName("shafts_" + str(view)), AaaSkyTables.HALF,
				RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT,
				RenderingDevice.TEXTURE_SAMPLES_1, SHAFTS, 1, 1, true, true)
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
		var shafts := buffers.get_texture(CONTEXT, StringName("shafts_" + str(view)))
		var under := look.shade - Vector4(eye.x * look.km_per_unit, eye.z * look.km_per_unit, 0.0, 0.0)
		var lamps: Array[RID] = [look.tables.params]
		if look.moonlit:
			lamps.append(look.tables.moon_params)
		if look.tables.city_on_one_side:
			lamps.append(look.tables.city_params)
		for i in lamps.size():
			_dispatch(_volume_pipeline, _volume_shader, [
				AaaSkyTables.block(lamps[i]), AaaSkyTables.sampled(1, look.tables.linear, look.tables.transmittance_rid),
				AaaSkyTables.sampled(2, look.tables.linear, look.tables.multiple_rid), AaaSkyTables.image(3, added),
				AaaSkyTables.image(4, kept), AaaSkyTables.sampled(5, look.tables.linear, look.tables.air_shadow_rid),
				AaaSkyTables.sampled(6, look.tables.linear, look.tables.air_mean_rid),
			], PackedFloat32Array([
				corner.x, corner.y, corner.z, 0.0, across.x, across.y, across.z, look.shaft_strength, down.x, down.y, down.z, look.range_km,
				look.origin_height + eye.y * look.km_per_unit, float(i), look.km_per_unit, float(look.shaded and i == look.shaded_lamp),
				under.x, under.y, under.z, under.w,
			]), Vector2i(VOLUME.x, VOLUME.y))
		var lamp_block := lamps[mini(look.shaded_lamp, lamps.size() - 1)]
		if look.shaded:
			_dispatch(_shafts_pipeline, _shafts_shader, [
				AaaSkyTables.block(lamp_block), AaaSkyTables.sampled(1, look.tables.linear, look.tables.transmittance_rid),
				AaaSkyTables.image(3, shafts), AaaSkyTables.sampled(5, look.tables.linear, look.tables.air_shadow_rid),
				AaaSkyTables.sampled(6, look.tables.linear, look.tables.air_mean_rid),
			], PackedFloat32Array([
				corner.x, corner.y, corner.z, 0.0, across.x, across.y, across.z, look.shaft_strength, down.x, down.y, down.z, look.range_km,
				look.origin_height + eye.y * look.km_per_unit, 0.0, 0.0, 0.0, under.x, under.y, under.z, under.w,
			]), SHAFTS)
		var push := PackedFloat32Array()
		for column: Vector4 in [unproject.x, unproject.y, unproject.z, unproject.w]:
			push.append_array([column.x, column.y, column.z, column.w])
		var seen_lamp := look.lamp * camera.basis.orthonormalized()
		push.append_array([size.x, size.y, look.range_km, look.km_per_unit, seen_lamp.x, seen_lamp.y, seen_lamp.z, float(look.shaded),
			look.fog_density, 0.0, 0.0, 0.0])
		_dispatch(_apply_pipeline, _apply_shader, [
			AaaSkyTables.block(lamp_block),
			AaaSkyTables.image(4, buffers.get_color_layer(view)),
			AaaSkyTables.sampled(1, _nearest, buffers.get_depth_layer(view)),
			AaaSkyTables.sampled(2, look.tables.linear, added), AaaSkyTables.sampled(3, look.tables.linear, kept),
			AaaSkyTables.sampled(5, look.tables.linear, shafts),
		], push, size)
		if view == 0 and not _copies.is_empty():
			for i in 2:
				_rd.texture_copy([added, kept][i], _copies[i], Vector3.ZERO, Vector3.ZERO, VOLUME,
					0, 0, 0, 0)
	_rd.draw_command_end_label()


## The view ray through a point of the screen, one unit long along the view axis.
func _ray(unproject: Projection, x: float, y: float) -> Vector3:
	var at := unproject * Vector4(x, y, 0.5, 1.0)
	var point := Vector3(at.x, at.y, at.z) / at.w
	return point / absf(point.z)


func _volume_format() -> RDTextureFormat:
	var format := RDTextureFormat.new()
	format.texture_type = RenderingDevice.TEXTURE_TYPE_3D
	format.format = AaaSkyTables.HALF
	format.width = VOLUME.x
	format.height = VOLUME.y
	format.depth = VOLUME.z
	format.usage_bits = (RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT)
	return format


func _dispatch(pipeline: RID, shader: RID, uniforms: Array, push: PackedFloat32Array, extent: Vector2i) -> void:
	var uniform_set := UniformSetCacheRD.get_cache(shader, 0, uniforms)
	var bytes := push.to_byte_array()
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, pipeline)
	_rd.compute_list_bind_uniform_set(list, uniform_set, 0)
	_rd.compute_list_set_push_constant(list, bytes, bytes.size())
	_rd.compute_list_dispatch(list, ceili(extent.x / 8.0), ceili(extent.y / 8.0), 1)
	_rd.compute_list_end()
