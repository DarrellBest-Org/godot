@tool
class_name AaaLens
extends CompositorEffect
## Camera lens character that stock Godot does not draw: anamorphic streaks (bright lights smeared into thin
## horizontal lines, as a cinema lens's cylindrical element does), lateral chromatic aberration (red and blue
## images scaled a little apart, so edges near the frame's corners grow colour fringes) and film grain (seeded
## noise, in stops, so it reads the same in shadows and highlights after tonemapping), plus the film look:
## halation (a red-orange glow around bright light), split toning and a vignette. Put it on a Compositor
## (WorldEnvironment.compositor or Camera3D.compositor). Every effect is off at 0, and with all of them at 0 the
## pass leaves the frame untouched.
##
## Runs before tonemapping, on the HDR frame: streaks come from what is truly bright, not from what clipped.
## Passes: bright (half resolution) -> horizontal blur three times (strides 1, 8, 64: a long smooth tail from
## 3 x 17 taps) -> copy (only with aberration, which must read the frame it writes) -> composite. Both eyes in
## stereo get the same grain pattern. Built and measured on Forward+ (an RGBA16F colour buffer); Mobile is untested.

const BRIGHT_SHADER := "res://addons/aaa_render/shaders/lens_bright.glsl"
const STREAK_SHADER := "res://addons/aaa_render/shaders/lens_streak.glsl"
const COPY_SHADER := "res://addons/aaa_render/shaders/lens_copy.glsl"
const COMPOSITE_SHADER := "res://addons/aaa_render/shaders/lens_composite.glsl"
const CONTEXT := &"aaa_lens"
const GROUP := 8
## Strides of the three horizontal blur passes, in half-resolution pixels (each pass takes 8 taps a side).
const STRIDES := [1.0, 8.0, 64.0]
## Strides of halation's three sideways-and-up-and-down blur pairs.
const HALO_STRIDES := [1.0, 4.0, 16.0]

## Strength of the anamorphic streaks added to the frame (0 = none).
@export_range(0.0, 4.0, 0.01) var streak_intensity := 0.0
## Linear luminance above which a pixel throws a streak.
@export_range(0.0, 50.0, 0.01) var streak_threshold := 4.0
## Most light (linear luminance above the threshold) one pixel can throw into the streaks: a sun glint on wet tile is
## thousands of times brighter than the threshold and would draw a line across the whole frame.
@export_range(0.1, 100.0, 0.1) var streak_cap := 4.0
## Reach of a streak, in frame widths: each blur pass's tap weight falls to 1/e at this distance (three passes in a
## row, so the streak itself is a little shorter; raise it for longer streaks).
@export_range(0.01, 1.0, 0.01) var streak_length := 0.25
## Colour of the streaks: cinema anamorphics flare blue.
@export var streak_tint := Color(0.55, 0.7, 1.0)
## Lateral chromatic aberration: how much bigger the red image is than the green, and the blue smaller, at the
## frame's edge (0.004 = 0.4 %). Grows from nothing at the centre.
@export_range(0.0, 0.02, 0.0001) var aberration := 0.0
## Halation: film's red-orange glow around bright light, scattered in the film base (0 = none). Light above
## `halation_threshold` is blurred wide, both ways, and added back tinted.
@export_range(0.0, 2.0, 0.01) var halation_intensity := 0.0
## Linear luminance above which a pixel halates.
@export_range(0.0, 50.0, 0.01) var halation_threshold := 1.5
## Most light (above the threshold) one pixel can halate, so a sun glint does not flood the frame.
@export_range(0.1, 100.0, 0.1) var halation_cap := 8.0
## Reach of the glow, in frame widths.
@export_range(0.005, 0.5, 0.005) var halation_radius := 0.03
## Colour of the glow: red-orange, as on colour negative.
@export var halation_tint := Color(1.0, 0.35, 0.12)
## Vignette: light lost at the frame's corner, in stops (0 = none).
@export_range(0.0, 4.0, 0.01) var vignette := 0.0
## Where the vignette starts, as a share of the way from the centre to the corner.
@export_range(0.0, 0.95, 0.01) var vignette_start := 0.35
## Split toning: how far shadows and highlights lean to their colours (0 = off). Only the hue moves.
@export_range(0.0, 1.0, 0.01) var split_tone := 0.0
## Colour the shadows lean to (cinema: teal).
@export var shadow_tint := Color(0.55, 0.85, 1.0)
## Colour the highlights lean to (cinema: warm).
@export var highlight_tint := Color(1.0, 0.82, 0.6)
## Film grain, as the spread of the noise in stops (0.05 = a fine grain).
@export_range(0.0, 0.5, 0.001) var grain := 0.0
## Size of a grain, in pixels.
@export_range(1.0, 4.0, 0.1) var grain_size := 1.0
## New grain every frame (film); off holds one pattern (handy for comparing frames).
@export var grain_animated := true
## Seed of the grain pattern: the same seed and frame give the same grain.
## (Only the low 24 bits are used.)
@export var seed := 0

var _rd: RenderingDevice
var _bright_shader: RID
var _streak_shader: RID
var _copy_shader: RID
var _composite_shader: RID
var _bright_pipeline: RID
var _streak_pipeline: RID
var _copy_pipeline: RID
var _composite_pipeline: RID
var _sampler: RID
## Every RID this effect must free (shaders, which free their pipelines, and the sampler), filled on the render
## thread by _create_pipelines.
var _owned: Array[RID] = []
var _frame := 0


func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	_rd = RenderingServer.get_rendering_device()
	if _rd != null:
		RenderingServer.call_on_render_thread(_create_pipelines)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _rd != null:
		# Freed on the render thread, after any frame still using them. Freeing a shader frees its pipelines and the
		# cached uniform sets. The array, not its contents, is captured: _create_pipelines (queued first) fills it
		# on the render thread before this runs, so nothing leaks when the effect is freed before its first frame
		# (review on PR 16; the copied RIDs were all still empty then).
		var rd := _rd
		var owned := _owned
		RenderingServer.call_on_render_thread(func() -> void:
			for rid in owned:
				if rid.is_valid():
					rd.free_rid(rid))


func _create_pipelines() -> void:
	_bright_shader = _compile(BRIGHT_SHADER)
	_streak_shader = _compile(STREAK_SHADER)
	_copy_shader = _compile(COPY_SHADER)
	_composite_shader = _compile(COMPOSITE_SHADER)
	_owned.append_array([_bright_shader, _streak_shader, _copy_shader, _composite_shader])
	for shader: RID in [_bright_shader, _streak_shader, _copy_shader, _composite_shader]:
		if not shader.is_valid():
			return
	_bright_pipeline = _rd.compute_pipeline_create(_bright_shader)
	_streak_pipeline = _rd.compute_pipeline_create(_streak_shader)
	_copy_pipeline = _rd.compute_pipeline_create(_copy_shader)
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
		push_error("AaaLens: cannot load %s" % path)
		return RID()
	var spirv := file.get_spirv()
	if not spirv.compile_error_compute.is_empty():
		push_error("AaaLens: %s: %s" % [path, spirv.compile_error_compute])
		return RID()
	return _rd.shader_create_from_spirv(spirv)


func _render_callback(callback_type: int, render_data: RenderData) -> void:
	if callback_type != EFFECT_CALLBACK_TYPE_POST_TRANSPARENT or not _composite_pipeline.is_valid():
		return
	var streaks := streak_intensity > 0.0
	var halo_on := halation_intensity > 0.0
	if not streaks and not halo_on and aberration <= 0.0 and grain <= 0.0 and vignette <= 0.0 and split_tone <= 0.0:
		return
	var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	if buffers == null:
		return
	var size := buffers.get_internal_size()
	if size.x < 2 or size.y < 2:
		return
	var half := Vector2i(maxi(size.x / 2, 1), maxi(size.y / 2, 1))
	_ensure_textures(buffers, size, half)
	if grain_animated:
		# Wrapped below 2^24: the frame travels as a float, and past that +1 would stop changing the grain.
		_frame = (_frame + 1) & 0xFFFFFF
	# Blur weight per half-resolution pixel: the streak falls to 1/e after streak_length frame widths.
	var falloff := 1.0 / maxf(streak_length * half.x, 1.0)
	var halo_falloff := 1.0 / maxf(halation_radius * half.x, 1.0)

	for view in buffers.get_view_count():
		var color := buffers.get_color_layer(view)
		var bright := buffers.get_texture_slice(CONTEXT, &"bright", view, 0, 1, 1)
		var ping := buffers.get_texture_slice(CONTEXT, &"ping", view, 0, 1, 1)
		var copy := buffers.get_texture_slice(CONTEXT, &"copy", view, 0, 1, 1)
		var halo := buffers.get_texture_slice(CONTEXT, &"halo", view, 0, 1, 1)
		var halo_tmp := buffers.get_texture_slice(CONTEXT, &"halo_tmp", view, 0, 1, 1)
		if streaks:
			_dispatch(_bright_pipeline, _bright_shader, [_image(0, color), _image(1, bright)],
				PackedFloat32Array([size.x, size.y, half.x, half.y, streak_threshold, streak_cap, 0.0, 0.0]), half)
			# Ping-pong: bright -> ping -> bright -> ping, so the streaks end in "ping".
			var from := bright
			var to := ping
			for stride: float in STRIDES:
				_dispatch(_streak_pipeline, _streak_shader, [_sampled(0, from), _image(1, to)],
					PackedFloat32Array([half.x, half.y, stride, falloff, 1.0, 0.0, 0.0, 0.0]), half)
				var swap := from
				from = to
				to = swap
			ping = from
		if halo_on:
			_dispatch(_bright_pipeline, _bright_shader, [_image(0, color), _image(1, halo)],
				PackedFloat32Array([size.x, size.y, half.x, half.y, halation_threshold, halation_cap, 0.0, 0.0]), half)
			# Sideways then up and down at each stride: six passes, ending back in "halo".
			for stride: float in HALO_STRIDES:
				for dir: Vector2 in [Vector2(1.0, 0.0), Vector2(0.0, 1.0)]:
					_dispatch(_streak_pipeline, _streak_shader, [_sampled(0, halo), _image(1, halo_tmp)],
						PackedFloat32Array([half.x, half.y, stride, halo_falloff, dir.x, dir.y, 0.0, 0.0]), half)
					var swap_halo := halo
					halo = halo_tmp
					halo_tmp = swap_halo
		if aberration > 0.0:
			_dispatch(_copy_pipeline, _copy_shader, [_image(0, color), _image(1, copy)],
				PackedFloat32Array([size.x, size.y, 0.0, 0.0]), size)
		_dispatch(_composite_pipeline, _composite_shader, [_image(0, color), _sampled(1, copy), _sampled(2, ping), _sampled(3, halo)],
			PackedFloat32Array([
				streak_tint.r, streak_tint.g, streak_tint.b, streak_intensity if streaks else 0.0,
				size.x, size.y, aberration, grain,
				grain_size, float(seed & 0xFFFFFF), float(_frame), 0.0,
				halation_tint.r, halation_tint.g, halation_tint.b, halation_intensity if halo_on else 0.0,
				vignette, vignette_start, 0.0, 0.0,
				shadow_tint.r, shadow_tint.g, shadow_tint.b, split_tone,
				highlight_tint.r, highlight_tint.g, highlight_tint.b, 0.0,
			]), size)


func _ensure_textures(buffers: RenderSceneBuffersRD, size: Vector2i, half: Vector2i) -> void:
	if buffers.has_texture(CONTEXT, &"copy"):
		var format := buffers.get_texture_format(CONTEXT, &"copy")
		if format.width == size.x and format.height == size.y:
			return
		buffers.clear_context(CONTEXT)
	var usage := RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	var layers := buffers.get_view_count()
	var format := RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
	for texture_name: StringName in [&"bright", &"ping", &"halo", &"halo_tmp"]:
		buffers.create_texture(CONTEXT, texture_name, format, usage, RenderingDevice.TEXTURE_SAMPLES_1, half, layers,
			1, true, false)
	buffers.create_texture(CONTEXT, &"copy", format, usage, RenderingDevice.TEXTURE_SAMPLES_1, size, layers, 1, true,
		false)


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
