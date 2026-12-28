@tool
class_name AaaSkinScatter
extends CompositorEffect
## Subsurface scattering for skin (and wax, marble, food): light spreads under the surface by real distances, red
## farther than green and blue, while the texture painted on the surface stays sharp. Put it on the Compositor and
## give the character skin.gdshader, which marks its pixels with a profile number and its albedo.
##
## Stock Godot's own pass has one fixed kernel, blurs the albedo along with the light and bleeds across depth edges.
## This one uses Burley's diffusion profile per colour channel in metres, so a face looks the same at any distance,
## field of view and resolution. Up to four profiles are live at a time; pixels of other materials are untouched,
## and Godot's pass can stay on for them. Forward+ only.

const SCATTER_SHADER := "res://addons/aaa_character/shaders/skin_scatter.glsl"
const COPY_SHADER := "res://addons/aaa_character/shaders/skin_copy.glsl"
const CONTEXT := &"aaa_skin"
const GROUP := 8
const PROFILES := 4
const GODOTS_BIAS := 0.05  # what a light has for shadow_transmittance_bias when nobody set it

## How far light spreads under the surface per channel, in millimetres, for each profile number a material can name.
## This is Burley's d: a quarter of the light leaves within about one d, half within two. Defaults: 0 light skin (from the
## coefficients Jensen et al. measured, 2001), 1 dark skin, 2 the white of an eye, 3 wax or marble. Light does not cross from one profile into another.
@export var profiles: Array[Color] = [
	Color(0.80, 0.38, 0.20), Color(0.55, 0.25, 0.15), Color(0.32, 0.15, 0.08), Color(2.5, 1.8, 1.4),
]
## Multiplies every profile's distances: 1 is life size. For characters built at another scale.
@export_range(0.0, 20.0, 0.01, "or_greater") var world_scale := 1.0
## Taps per skin pixel. 24 is enough with TAA or an upscaler, 48 without, 96 for stills.
@export_range(8, 128, 1) var samples := 48
## Turns the tap pattern every frame so temporal anti-aliasing averages it out. Leave off without TAA: it would flicker.
@export var temporal := false

var _rd: RenderingDevice
var _scatter_shader: RID
var _copy_shader: RID
var _scatter_pipeline: RID
var _copy_pipeline: RID
var _sampler: RID
## Every RID this effect must free, filled on the render thread by _create_pipelines.
var _owned: Array[RID] = []
var _frame := 0


func _init() -> void:
	# After the sky the frame is resolved from MSAA, and its specular light still sits in a separate buffer.
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_SKY
	needs_separate_specular = true
	_rd = RenderingServer.get_rendering_device()
	if _rd != null:
		RenderingServer.call_on_render_thread(_create_pipelines)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _rd != null:
		# The array, not its contents, is captured: _create_pipelines (queued first) fills it before this runs.
		var rd := _rd
		var owned := _owned
		RenderingServer.call_on_render_thread(func() -> void:
			for rid in owned:
				if rid.is_valid():
					rd.free_rid(rid))


func _create_pipelines() -> void:
	_scatter_shader = _compile(SCATTER_SHADER)
	_copy_shader = _compile(COPY_SHADER)
	_owned.append_array([_scatter_shader, _copy_shader])
	if not _scatter_shader.is_valid() or not _copy_shader.is_valid():
		return
	_scatter_pipeline = _rd.compute_pipeline_create(_scatter_shader)
	_copy_pipeline = _rd.compute_pipeline_create(_copy_shader)
	_sampler = _rd.sampler_create(RDSamplerState.new())
	_owned.append(_sampler)


func _compile(path: String) -> RID:
	var file := load(path) as RDShaderFile
	if file == null:
		push_error("AaaSkinScatter: cannot load %s" % path)
		return RID()
	var spirv := file.get_spirv()
	if not spirv.compile_error_compute.is_empty():
		push_error("AaaSkinScatter: %s: %s" % [path, spirv.compile_error_compute])
		return RID()
	return _rd.shader_create_from_spirv(spirv)


## Makes the lights in and below a node fit for skin, and returns how many it changed. To see how thin a part is, Godot
## first moves 5 cm into it (shadow_transmittance_bias), which comes out on the other side of a finger or an ear: red
## lines glow on hands with a light behind them. Only lights that still have Godot's own value are changed, to 0. Call it
## again for lights that are added later.
static func fit_lights(under: Node) -> int:
	var changed := 0
	var lights := under.find_children("*", "Light3D", true, false)
	if under is Light3D:
		lights.append(under)
	for light: Light3D in lights:
		if is_equal_approx(light.shadow_transmittance_bias, GODOTS_BIAS):
			light.shadow_transmittance_bias = 0.0
			changed += 1
	return changed


## The profiles as the shader reads them: d per channel, in metres, four of them (missing ones repeat the first).
func profile_distances() -> PackedFloat32Array:
	var out := PackedFloat32Array()
	for index in PROFILES:
		var path := profiles[index] if index < profiles.size() else (profiles[0] if profiles.size() > 0 else Color.BLACK)
		for channel: float in [path.r, path.g, path.b]:
			out.append(channel * 0.001 * world_scale)
		out.append(0.0)
	return out


func _render_callback(callback_type: int, render_data: RenderData) -> void:
	if callback_type != EFFECT_CALLBACK_TYPE_POST_SKY or not _scatter_pipeline.is_valid() or world_scale <= 0.0:
		return
	var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene := render_data.get_render_scene_data()
	if buffers == null or scene == null:
		return
	var size := buffers.get_internal_size()
	if size.x < 1 or size.y < 1:
		return
	_ensure_copy(buffers, size)
	_frame = (_frame + 1) % 64 if temporal else 0
	var distances := profile_distances()
	for view in buffers.get_view_count():
		var color := buffers.get_color_layer(view)
		var copy := buffers.get_texture_slice(CONTEXT, &"light", view, 0, 1, 1)
		var projection := scene.get_view_projection(view)
		_dispatch(_copy_pipeline, _copy_shader, [_sampled(0, color), _image(1, copy)], PackedFloat32Array(), size)
		var push := PackedFloat32Array([projection.x.x, projection.y.y, projection.z.z, projection.w.z,
			size.x, size.y, 1.0 if projection.is_orthogonal() else 0.0, samples])
		push.append_array(distances)
		push.append_array(PackedFloat32Array([_frame, 0.0, 0.0, 0.0]))
		_dispatch(_scatter_pipeline, _scatter_shader,
			[_sampled(0, copy), _sampled(1, buffers.get_depth_layer(view)), _image(2, color)], push, size)


func _ensure_copy(buffers: RenderSceneBuffersRD, size: Vector2i) -> void:
	if buffers.has_texture(CONTEXT, &"light"):
		var format := buffers.get_texture_format(CONTEXT, &"light")
		if format.width == size.x and format.height == size.y:
			return
		buffers.clear_context(CONTEXT)
	buffers.create_texture(CONTEXT, &"light", RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT,
		RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT,
		RenderingDevice.TEXTURE_SAMPLES_1, size, buffers.get_view_count(), 1, true, false)


func _image(binding: int, texture: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	uniform.binding = binding
	uniform.add_id(texture)
	return uniform


func _sampled(binding: int, texture: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	uniform.binding = binding
	uniform.add_id(_sampler)
	uniform.add_id(texture)
	return uniform


func _dispatch(pipeline: RID, shader: RID, uniforms: Array, push: PackedFloat32Array, extent: Vector2i) -> void:
	var uniform_set := UniformSetCacheRD.get_cache(shader, 0, uniforms)
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, pipeline)
	_rd.compute_list_bind_uniform_set(list, uniform_set, 0)
	if not push.is_empty():
		var bytes := push.to_byte_array()
		_rd.compute_list_set_push_constant(list, bytes, bytes.size())
	_rd.compute_list_dispatch(list, ceili(extent.x / float(GROUP)), ceili(extent.y / float(GROUP)), 1)
	_rd.compute_list_end()
