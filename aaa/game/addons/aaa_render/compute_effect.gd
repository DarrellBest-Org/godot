@tool
class_name AaaComputeEffect
extends CompositorEffect
## What a compositor effect made of compute passes needs: shaders compiled on the render thread, freed with the effect,
## and a call that runs one of them. An effect lists its shaders in `_shaders()`, checks `_ready_to_draw()` in its
## render callback, then calls `_dispatch()` per pass.

const GROUP := 8

var _rd: RenderingDevice
var _nearest: RID
var _linear: RID
var _compiled: Dictionary[StringName, RID] = {}
var _pipelines: Dictionary[StringName, RID] = {}
## Every RID to free (freeing a shader frees its pipelines and cached uniform sets). Filled on the render thread.
var _owned: Array[RID] = []
var _built := false


func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	_rd = RenderingServer.get_rendering_device()
	if _rd != null:
		RenderingServer.call_on_render_thread(_build)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _rd != null:
		# The array, not its contents, is captured: _build was queued first and fills it before this runs.
		var rd := _rd
		var owned := _owned
		RenderingServer.call_on_render_thread(func() -> void:
			for rid in owned:
				if rid.is_valid():
					rd.free_rid(rid))


## The effect's passes: name -> [shader path, version of it (&"" for a file with one)].
func _shaders() -> Dictionary[StringName, Array]:
	return {}


## Whether every pass compiled (a failure is reported once, and the effect then leaves the frame alone).
func _ready_to_draw() -> bool:
	return _built


func _build() -> void:
	var passes := _shaders()
	for pass_name in passes:
		var shader := _compile(passes[pass_name][0], passes[pass_name][1])
		if not shader.is_valid():
			return
		_owned.append(shader)
		_compiled[pass_name] = shader
		_pipelines[pass_name] = _rd.compute_pipeline_create(shader)
	_nearest = _sampler(RenderingDevice.SAMPLER_FILTER_NEAREST)
	_linear = _sampler(RenderingDevice.SAMPLER_FILTER_LINEAR)
	_built = true


func _compile(path: String, version: StringName) -> RID:
	var file := load(path) as RDShaderFile
	if file == null:
		push_error("%s: cannot load %s" % [get_script().get_global_name(), path])
		return RID()
	var spirv := file.get_spirv(version)
	if not spirv.compile_error_compute.is_empty():
		push_error("%s: %s: %s" % [get_script().get_global_name(), path, spirv.compile_error_compute])
		return RID()
	return _rd.shader_create_from_spirv(spirv)


func _sampler(filter: RenderingDevice.SamplerFilter) -> RID:
	var state := RDSamplerState.new()
	state.min_filter = filter
	state.mag_filter = filter
	state.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	state.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	var sampler := _rd.sampler_create(state)
	_owned.append(sampler)
	return sampler


## Half-float textures that live with the viewport's buffers, remade when a size changes.
func _ensure_textures(buffers: RenderSceneBuffersRD, context: StringName, sizes: Dictionary[StringName, Vector2i]) -> void:
	var stale := false
	for texture_name in sizes:
		if buffers.has_texture(context, texture_name):
			var format := buffers.get_texture_format(context, texture_name)
			stale = stale or Vector2i(format.width, format.height) != sizes[texture_name]
	if stale:
		buffers.clear_context(context)
	var usage := RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	for texture_name in sizes:
		if not buffers.has_texture(context, texture_name):
			buffers.create_texture(context, texture_name, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, usage,
				RenderingDevice.TEXTURE_SAMPLES_1, sizes[texture_name], buffers.get_view_count(), 1, true, false)


func _image(binding: int, texture: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	uniform.binding = binding
	uniform.add_id(texture)
	return uniform


func _sampled(binding: int, sampler: RID, texture: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	uniform.binding = binding
	uniform.add_id(sampler)
	uniform.add_id(texture)
	return uniform


## Runs a pass over `extent` invocations (shaders use 8 x 8 groups).
func _dispatch(pass_name: StringName, uniforms: Array, push: PackedByteArray, extent: Vector2i) -> void:
	var list := _begin_pass(pass_name, uniforms, push)
	_rd.compute_list_dispatch(list, ceili(extent.x / float(GROUP)), ceili(extent.y / float(GROUP)), 1)
	_rd.compute_list_end()


## Runs a pass over as many groups as three integers at `offset` in `groups` say (a storage buffer made with
## STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT, which the pass itself must not bind).
func _dispatch_indirect(pass_name: StringName, uniforms: Array, push: PackedByteArray, groups: RID, offset: int) -> void:
	var list := _begin_pass(pass_name, uniforms, push)
	_rd.compute_list_dispatch_indirect(list, groups, offset)
	_rd.compute_list_end()


func _begin_pass(pass_name: StringName, uniforms: Array, push: PackedByteArray) -> int:
	var uniform_set := UniformSetCacheRD.get_cache(_compiled[pass_name], 0, uniforms)
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, _pipelines[pass_name])
	_rd.compute_list_bind_uniform_set(list, uniform_set, 0)
	if not push.is_empty():
		_rd.compute_list_set_push_constant(list, push, push.size())
	return list
