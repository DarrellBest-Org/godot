@tool
class_name AaaSunShafts
extends CompositorEffect
## Screen-space sun shafts ("god rays"): light from the open sky and sunlit surfaces smeared toward the sun's
## place on screen, added to the frame before tonemapping. Godot's volumetric fog lights shafts too, but its
## froxel grid is coarse (a window's shaft blurs into a haze); this pass draws them at screen resolution, so
## each mullion casts its own ray. Put it on a Compositor (WorldEnvironment.compositor or Camera3D.compositor)
## and set sun_direction to the direction toward the sun, as the DirectionalLight3D shines from.
##
## Three compute passes at half resolution: mask (sky + bright pixels near the sun), radial blur twice
## (samples^2 taps, after Mitchell, GPU Gems 3 ch. 13), composite. It skips the frame when the sun is behind
## the camera, and fades the shafts as the sun leaves the frame. A lens starburst marks the sun's disc when
## the depth buffer shows open sky around it.

const MASK_SHADER := "res://addons/aaa_render/shaders/sun_shafts_mask.glsl"
const BLUR_SHADER := "res://addons/aaa_render/shaders/sun_shafts_blur.glsl"
const COMPOSITE_SHADER := "res://addons/aaa_render/shaders/sun_shafts_composite.glsl"
const CONTEXT := &"aaa_sun_shafts"
const GROUP := 8

## World-space direction toward the sun (unit length).
@export var sun_direction := Vector3(0.0, 1.0, 0.0)
## Colour of the shafts; multiplied with the light that casts them.
@export var tint := Color(1.0, 0.86, 0.68)
## Strength of the shafts added to the frame.
@export_range(0.0, 8.0, 0.01) var intensity := 1.0
## How far each ray reaches toward the sun, as a fraction of the way there.
@export_range(0.1, 1.5, 0.01) var density := 0.85
## Fall-off of light along a ray (per sample of the first pass).
@export_range(0.8, 1.0, 0.001) var decay := 0.97
## Samples per pass; the shafts get samples^2 taps in total.
@export_range(8, 64, 1) var samples := 32
## Lit surfaces brighter than this (linear luminance) cast shafts too, not only the sky.
@export_range(0.0, 20.0, 0.01) var luminance_threshold := 2.5
## Sky brighter than this is clamped, so the sun's disc does not swamp the shafts.
@export_range(0.1, 50.0, 0.1) var sky_cap := 6.0
## Distance from the sun on screen (in frame heights) past which nothing casts a shaft.
@export_range(0.1, 4.0, 0.01) var falloff_radius := 1.4
## Strength of the lens starburst on the sun's disc (0 = none). Dimmed by whatever stands in front of the sun.
@export_range(0.0, 20.0, 0.01) var starburst := 2.0
## Radius (in frame heights) around the sun that is tested for open sky before the starburst is drawn.
@export_range(0.001, 0.1, 0.001) var sun_radius := 0.012

var _rd: RenderingDevice
var _mask_shader: RID
var _blur_shader: RID
var _composite_shader: RID
var _mask_pipeline: RID
var _blur_pipeline: RID
var _composite_pipeline: RID
var _sampler: RID
## Every RID to free (a shader frees its pipelines), filled on the render thread by _create_pipelines.
var _owned: Array[RID] = []
var _frame := 0


func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	_rd = RenderingServer.get_rendering_device()
	if _rd != null:
		RenderingServer.call_on_render_thread(_create_pipelines)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _rd != null:
		# The render thread alone may free them (with a separate one, freeing here is refused and leaks). The array, not
		# its contents, is captured: _create_pipelines (queued first) fills it before this runs.
		var rd := _rd
		var owned := _owned
		RenderingServer.call_on_render_thread(func() -> void:
			for rid in owned:
				if rid.is_valid():
					rd.free_rid(rid))


func _create_pipelines() -> void:
	_mask_shader = _compile(MASK_SHADER)
	_blur_shader = _compile(BLUR_SHADER)
	_composite_shader = _compile(COMPOSITE_SHADER)
	_owned.append_array([_mask_shader, _blur_shader, _composite_shader])
	if not (_mask_shader.is_valid() and _blur_shader.is_valid() and _composite_shader.is_valid()):
		return
	_mask_pipeline = _rd.compute_pipeline_create(_mask_shader)
	_blur_pipeline = _rd.compute_pipeline_create(_blur_shader)
	_composite_pipeline = _rd.compute_pipeline_create(_composite_shader)
	var state := RDSamplerState.new()
	state.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	state.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	_sampler = _rd.sampler_create(state)
	_owned.append(_sampler)


func _compile(path: String) -> RID:
	var file := load(path) as RDShaderFile
	if file == null:
		push_error("AaaSunShafts: cannot load %s" % path)
		return RID()
	var spirv := file.get_spirv()
	if not spirv.compile_error_compute.is_empty():
		push_error("AaaSunShafts: %s: %s" % [path, spirv.compile_error_compute])
		return RID()
	return _rd.shader_create_from_spirv(spirv)


func _render_callback(callback_type: int, render_data: RenderData) -> void:
	if callback_type != EFFECT_CALLBACK_TYPE_POST_TRANSPARENT or not _composite_pipeline.is_valid():
		return
	if intensity <= 0.0:
		return
	var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene := render_data.get_render_scene_data() as RenderSceneDataRD
	if buffers == null or scene == null:
		return
	var size := buffers.get_internal_size()
	if size.x < 2 or size.y < 2:
		return
	var half := Vector2i(maxi(size.x / 2, 1), maxi(size.y / 2, 1))
	_ensure_textures(buffers, half)
	_frame += 1

	for view in buffers.get_view_count():
		# Per view: in stereo each eye has its own projection (directions ignore the eye's offset).
		var sun := _sun_on_screen(scene.get_cam_transform(), scene.get_view_projection(view))
		if sun.z <= 0.0:
			continue
		var sun_uv := Vector2(sun.x, sun.y)
		var color := buffers.get_color_layer(view)
		var depth := buffers.get_depth_layer(view)
		var mask := buffers.get_texture_slice(CONTEXT, &"mask", view, 0, 1, 1)
		var ping := buffers.get_texture_slice(CONTEXT, &"ping", view, 0, 1, 1)

		_dispatch(_mask_pipeline, _mask_shader, [
			_image(0, color), _sampled(1, depth), _image(2, mask),
		], PackedFloat32Array([
			sun_uv.x, sun_uv.y, half.x, half.y,
			luminance_threshold, sky_cap, falloff_radius, float(size.x) / float(size.y),
		]), half)
		_dispatch(_blur_pipeline, _blur_shader, [_sampled(0, mask), _image(1, ping)], PackedFloat32Array([
			sun_uv.x, sun_uv.y, half.x, half.y, density, decay, samples, float(_frame % 97),
		]), half)
		_dispatch(_blur_pipeline, _blur_shader, [_sampled(0, ping), _image(1, mask)], PackedFloat32Array([
			sun_uv.x, sun_uv.y, half.x, half.y, density / float(samples), 1.0, samples, float(_frame % 89) + 0.5,
		]), half)
		var fade := sun.z
		_dispatch(_composite_pipeline, _composite_shader, [
			_image(0, color), _sampled(1, mask), _sampled(2, depth),
		], PackedFloat32Array([
			tint.r, tint.g, tint.b, 1.0, size.x, size.y, intensity * fade, float(size.x) / float(size.y),
			sun_uv.x, sun_uv.y, starburst if sun.z >= 1.0 else 0.0, sun_radius,
		]), size)


## The sun's place on screen as (u, v, weight): weight is 0 when the sun is behind the camera and falls off
## as it leaves the frame.
func _sun_on_screen(camera: Transform3D, projection: Projection) -> Vector3:
	var toward := camera.basis.inverse() * sun_direction.normalized()
	var clip := projection * Vector4(toward.x, toward.y, toward.z, 0.0)
	if clip.w <= 1e-4:
		return Vector3.ZERO
	var ndc := Vector2(clip.x, clip.y) / clip.w
	# The render data's projection already carries the Vulkan y flip: +y in NDC is down the image.
	var uv := Vector2(ndc.x * 0.5 + 0.5, 0.5 + ndc.y * 0.5)
	var outside := maxf(maxf(-uv.x, uv.x - 1.0), maxf(-uv.y, uv.y - 1.0))
	var weight := clampf(1.0 - maxf(outside, 0.0) / 1.0, 0.0, 1.0)
	return Vector3(uv.x, uv.y, weight)


func _ensure_textures(buffers: RenderSceneBuffersRD, half: Vector2i) -> void:
	if buffers.has_texture(CONTEXT, &"mask"):
		var format := buffers.get_texture_format(CONTEXT, &"mask")
		if format.width == half.x and format.height == half.y:
			return
		buffers.clear_context(CONTEXT)
	var usage := RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	var layers := buffers.get_view_count()
	for texture_name: StringName in [&"mask", &"ping"]:
		buffers.create_texture(CONTEXT, texture_name, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, usage,
			RenderingDevice.TEXTURE_SAMPLES_1, half, layers, 1, true, false)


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
	var bytes := push.to_byte_array()
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, pipeline)
	_rd.compute_list_bind_uniform_set(list, uniform_set, 0)
	_rd.compute_list_set_push_constant(list, bytes, bytes.size())
	_rd.compute_list_dispatch(list, ceili(extent.x / float(GROUP)), ceili(extent.y / float(GROUP)), 1)
	_rd.compute_list_end()
