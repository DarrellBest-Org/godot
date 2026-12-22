@tool
class_name AaaAutoExposure
extends CompositorEffect
## Auto exposure tuned for interiors: brightens a dark room and darkens a view into the light, within a few stops
## of the exposure the scene was authored at (Environment.tonemap_exposure stays the base). Put it on a
## Compositor (WorldEnvironment.compositor or Camera3D.compositor), before other effects whose thresholds should
## see the exposed frame (AaaLens).
##
## Why not Godot's own (CameraAttributes.auto_exposure_enabled): it meters the plain mean of max(R, G, B) over
## the whole frame, so a window 50x brighter than the room on a tenth of the frame sets the exposure by itself and
## the room goes dark; and it only ever adapts, so a teleported camera (a test shot, a respawn) is exposed for where
## it was. This effect:
## - meters log luminance in a histogram, ignoring the darkest `ignore_dark` and brightest `ignore_bright` of the
##   frame (windows, lamps, sky), weighting the centre more (`centre_weight`);
## - scales the HDR frame by 2^(key - metered) stops, clamped to [-max_darken, +max_brighten], easing toward it at
##   `speed` (per second);
## - snaps at once on the first frame and when the camera jumps (moves more than `snap_distance` or turns more
##   than `snap_angle` degrees in one frame), so shots taken right after a teleport are repeatable. A resize, an MSAA
##   or a 3D scale change is neither: the exposure carries on through it.
## All of it runs on the GPU (one 256-thread meter and one apply pass); nothing is read back unless an agent asks:
## request_readout() reads the state once, on the next frame, and readout() returns it.
## `hold` freezes the exposure where it is (the meter keeps metering), so an A/B of two lightings is seen at one
## exposure. Held from its first frame, it meters that frame once and keeps the result.

const METER_SHADER := "res://addons/aaa_render/shaders/exposure_meter.glsl"
const APPLY_SHADER := "res://addons/aaa_render/shaders/exposure_apply.glsl"
const GROUP := 8

## The metered log2 luminance (scene light, before tonemap_exposure) that gets no correction. Calibrate it on a
## view the scene was authored for: there the effect changes nothing.
@export_range(-12.0, 8.0, 0.01) var key := -3.0
## Largest brightening, in stops.
@export_range(0.0, 6.0, 0.01) var max_brighten := 1.5
## Largest darkening, in stops.
@export_range(0.0, 6.0, 0.01) var max_darken := 1.5
## Share of the frame's (weighted) pixels at the dark end that the meter ignores.
@export_range(0.0, 0.45, 0.01) var ignore_dark := 0.05
## Share at the bright end that the meter ignores: windows, lamps and sky seen from inside.
@export_range(0.0, 0.45, 0.01) var ignore_bright := 0.15
## 0 meters the frame evenly; 1 weights the centre (a Gaussian, about half the frame wide) almost alone.
@export_range(0.0, 1.0, 0.01) var centre_weight := 0.5
## How fast the exposure follows the meter: the gap closes by 1 - e^(-speed * seconds).
@export_range(0.1, 20.0, 0.1) var speed := 1.5
## A camera that moves farther than this in one frame (metres) has jumped: the exposure snaps.
@export_range(0.0, 100.0, 0.1) var snap_distance := 2.0
## A camera that turns more than this in one frame (degrees) has jumped.
## (90 degrees in a frame is 5400 degrees a second at 60 fps: a cut, not a flick of the mouse.)
@export_range(0.0, 180.0, 1.0) var snap_angle := 90.0
## Keep the exposure where it is: no easing and no snaps (the meter still meters, for readout()).
@export var hold := false

var _rd: RenderingDevice
var _meter_shader: RID
var _apply_shader: RID
var _meter_pipeline: RID
var _apply_pipeline: RID
## The shaders (from _create_pipelines) and the state textures, changed on the render thread only; the free on delete
## reads this same array there.
var _owned: Array[RID] = []
## Per render target: the camera transform and time of its last frame (to find jumps and frame times), its exposure
## state texture and a weak reference to its buffers. The state is not one of the buffers' own textures: they drop
## those on every resize, MSAA or scale change, and the exposure (held or easing) must outlive that.
var _last: Dictionary[RID, Array] = {}
## Readout: asked for on the main thread, filled on the render thread, so both go through the mutex.
var _readout_mutex := Mutex.new()
var _readout_wanted := false
## Counts requests; a readout carries the serial it served, so a caller can tell it is fresh.
var _readout_serial := 0
var _readout: Dictionary = {}


func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	_rd = RenderingServer.get_rendering_device()
	if _rd != null:
		RenderingServer.call_on_render_thread(_create_pipelines)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _rd != null:
		# Freed on the render thread, after any frame still using them. A shader frees its pipelines with it.
		# The array, not its contents, is captured: the render thread runs _create_pipelines (queued first) before
		# this, so the shaders are in it even when the effect is freed before its first frame.
		var rd := _rd
		var owned := _owned
		RenderingServer.call_on_render_thread(func() -> void:
			for rid in owned:
				if rid.is_valid():
					rd.free_rid(rid))


func _create_pipelines() -> void:
	_meter_shader = _compile(METER_SHADER)
	_apply_shader = _compile(APPLY_SHADER)
	_owned.append_array([_meter_shader, _apply_shader])
	if not (_meter_shader.is_valid() and _apply_shader.is_valid()):
		return
	_meter_pipeline = _rd.compute_pipeline_create(_meter_shader)
	_apply_pipeline = _rd.compute_pipeline_create(_apply_shader)


func _compile(path: String) -> RID:
	var file := load(path) as RDShaderFile
	if file == null:
		push_error("AaaAutoExposure: cannot load %s" % path)
		return RID()
	var spirv := file.get_spirv()
	if not spirv.compile_error_compute.is_empty():
		push_error("AaaAutoExposure: %s: %s" % [path, spirv.compile_error_compute])
		return RID()
	return _rd.shader_create_from_spirv(spirv)


func _render_callback(callback_type: int, render_data: RenderData) -> void:
	if callback_type != EFFECT_CALLBACK_TYPE_POST_TRANSPARENT:
		return
	if not _apply_pipeline.is_valid():
		_serve({"error": "shaders failed to compile"})
		return
	var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene := render_data.get_render_scene_data() as RenderSceneDataRD
	if buffers == null or scene == null:
		return
	var size := buffers.get_internal_size()
	if size.x < 1 or size.y < 1:
		return

	# Frame time and jumps, per render target (each viewport keeps its own exposure).
	var target := buffers.get_render_target()
	var camera := scene.get_cam_transform()
	# Game time, not wall time: physics frames step with the game (fixed steps under Movie Maker; they keep counting
	# while the SceneTree is paused, so a pause menu still adapts), so a recording adapts as fast as play does.
	# Engine.time_scale changes what a step is worth, not how many there are, so it is applied below.
	# The interpolation fraction (kept by the main loop whether or not physics interpolation is on) makes it smooth
	# between ticks. Both reads run on the main thread in the default thread model; with a separate render thread a
	# tick boundary between them can make one frame's step up to a tick short and the next a tick long, which the
	# easing absorbs.
	var now := (Engine.get_physics_frames() + Engine.get_physics_interpolation_fraction()) / Engine.physics_ticks_per_second
	var snap := false
	var seconds := 0.0
	if _last.has(target):
		var previous: Transform3D = _last[target][0]
		seconds = clampf((now - float(_last[target][1])) * Engine.time_scale, 0.0, 0.5)
		var turned := rad_to_deg(previous.basis.get_rotation_quaternion().angle_to(camera.basis.get_rotation_quaternion()))
		snap = previous.origin.distance_to(camera.origin) > snap_distance or turned > snap_angle
	else:
		_forget_freed_targets()
	# A new state is all zeros, which the meter shader takes as a first frame: it snaps, held or not.
	var state: RID = _last[target][2] if _last.has(target) else _create_state()
	_last[target] = [camera, now, state, weakref(buffers)]
	var adapt := 0.0 if hold else 1.0 - exp(-speed * seconds)
	snap = snap and not hold

	# In stereo the first eye is metered and every eye gets its exposure, so both eyes match.
	for view in buffers.get_view_count():
		var color := buffers.get_color_layer(view)
		var uniforms := [_image(0, color), _image(1, state)]
		if view > 0:
			_dispatch(_apply_pipeline, _apply_shader, uniforms, PackedFloat32Array([size.x, size.y, 0.0, 0.0]), size,
				Vector2i(GROUP, GROUP))
			continue
		_dispatch(_meter_pipeline, _meter_shader, uniforms, PackedFloat32Array([
			size.x, size.y, key, max_brighten,
			max_darken, ignore_dark, ignore_bright, centre_weight,
			adapt, 1.0 if snap else 0.0, 0.0, 0.0,
		]), Vector2i(1, 1), Vector2i(1, 1))
		_dispatch(_apply_pipeline, _apply_shader, uniforms, PackedFloat32Array([size.x, size.y, 0.0, 0.0]), size,
			Vector2i(GROUP, GROUP))
	_read_state(state)


## Render thread: a zeroed 1 x 1 state texture (see exposure_meter.glsl). Copy-from lets readout() fetch it.
func _create_state() -> RID:
	var format := RDTextureFormat.new()
	format.format = RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	var zeros := PackedByteArray()
	zeros.resize(16)
	var state := _rd.texture_create(format, RDTextureView.new(), [zeros])
	_owned.append(state)
	return state


## Render thread, when a new render target shows up: drops the state of those whose viewport is gone.
func _forget_freed_targets() -> void:
	for target: RID in _last.keys():
		if (_last[target][3] as WeakRef).get_ref() == null:
			var state: RID = _last[target][2]
			_owned.erase(state)
			_rd.free_rid(state)
			_last.erase(target)


## Asks for the exposure state; it is read on the next frame this effect renders (one GPU sync, only then).
## Returns the request's serial: readout()["serial"] reaches it once the request is served.
func request_readout() -> int:
	_readout_mutex.lock()
	_readout_wanted = true
	_readout_serial += 1
	var serial := _readout_serial
	_readout_mutex.unlock()
	return serial


## The state read after the last request_readout(), or {} before one was served. Stops and log2 luminance are of
## scene light (before Environment.tonemap_exposure): `exposure_stops` is applied now, `target_stops` is where it
## eases to, `metered_log2` is what the meter saw (key - metered = the unclamped correction). `serial` is the
## request it served (see request_readout).
## shortcut: one effect instance shared by several viewports serves a request from whichever renders first; give
## each viewport its own instance if they must be told apart.
func readout() -> Dictionary:
	_readout_mutex.lock()
	var copy := _readout.duplicate()
	_readout_mutex.unlock()
	return copy


## Render thread: serves a pending request_readout().
func _read_state(state: RID) -> void:
	_readout_mutex.lock()
	var wanted := _readout_wanted
	_readout_mutex.unlock()
	if not wanted:
		return
	var values := _rd.texture_get_data(state, 0).to_float32_array()
	if values.size() < 3:
		_serve({"error": "state texture unreadable"})
		return
	_serve({"exposure_stops": values[0], "metered_log2": values[1], "target_stops": values[2], "key": key,
		"hold": hold})


## Stores a pending request's answer with its serial; nothing when no request is pending.
func _serve(result: Dictionary) -> void:
	_readout_mutex.lock()
	if _readout_wanted:
		_readout_wanted = false
		result["serial"] = _readout_serial
		_readout = result
	_readout_mutex.unlock()


func _image(binding: int, texture: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	uniform.binding = binding
	uniform.add_id(texture)
	return uniform


## `group` is the shader's local size: the meter is one 16 x 16 group whatever the frame size.
func _dispatch(pipeline: RID, shader: RID, uniforms: Array, push: PackedFloat32Array, extent: Vector2i,
		group: Vector2i) -> void:
	var uniform_set := UniformSetCacheRD.get_cache(shader, 0, uniforms)
	var bytes := push.to_byte_array()
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, pipeline)
	_rd.compute_list_bind_uniform_set(list, uniform_set, 0)
	_rd.compute_list_set_push_constant(list, bytes, bytes.size())
	_rd.compute_list_dispatch(list, ceili(extent.x / float(group.x)), ceili(extent.y / float(group.y)), 1)
	_rd.compute_list_end()
