@tool
class_name AaaMotionBlur
extends AaaComputeEffect
## Motion blur as a film camera's open shutter gives it, which stock Godot does not have: every pixel is smeared along
## its own path on screen (the renderer's motion vectors, so a moving object, a skinned character and a turning camera
## each blur by their own speed), for the share of the frame the shutter is open. What is held to the camera (hands, a
## weapon) stays sharp while the world streaks past. Put it on a Compositor (WorldEnvironment.compositor or
## Camera3D.compositor), after AaaAutoExposure and before AaaLens, whose grain must stay sharp.
##
## With `shutter_angle` at 0 the frame is untouched and the renderer is not asked for motion vectors; where nothing
## near a pixel moves, the pixel is untouched too. Runs before tonemapping on the HDR frame, so a moving lamp draws a
## bright streak, and before TAA and FSR 2, which then smooth its noise. A camera cut (`cut_distance`, `cut_angle`)
## is not smeared.
##
## Passes: prep (each pixel's smear and distance) -> longest smear per tile, across then down -> the longest that can
## reach each tile -> gather. Forward+ only: elsewhere the frame is left alone.

enum DebugView {
	OFF,
	VELOCITY,  ## Red and green: the pixel's own smear across and down; blue: the longest smear near it.
}

const PREP_SHADER := "res://addons/aaa_render/shaders/motion_blur_prep.glsl"
const TILES_SHADER := "res://addons/aaa_render/shaders/motion_blur_tiles.glsl"
const NEIGHBOURS_SHADER := "res://addons/aaa_render/shaders/motion_blur_neighbours.glsl"
const GATHER_SHADER := "res://addons/aaa_render/shaders/motion_blur_gather.glsl"
const CONTEXT := &"aaa_motion_blur"
const MIN_TILE := 8
## Viewports remembered at once (each needs its own last camera). Ones not drawn lately are dropped past this.
const MAX_VIEWPORTS := 8

## How long the shutter is open, in degrees of a full frame: 180 is cinema's (half the frame), 360 the whole frame,
## 90 a crisp action look, 0 no blur at all.
@export_range(0.0, 360.0, 1.0) var shutter_angle := 180.0:
	set(value):
		shutter_angle = value
		_ask_for_vectors()
## Taps per pixel. More is smoother on long smears and costs more.
@export_range(2, 64, 2) var samples := 24
## The longest smear each way, as a share of the frame's height.
@export_range(0.005, 0.1, 0.001) var max_blur := 0.05
## How much of the camera's own motion blurs (0 suits players who get motion sick: moving objects still blur).
@export_range(0.0, 1.0, 0.01) var camera_amount := 1.0
## How much of the objects' own motion blurs.
@export_range(0.0, 1.0, 0.01) var object_amount := 1.0
## Below this frame rate the smear stops growing, so a hitch does not turn the picture to soup (0 = no limit).
@export_range(0.0, 60.0, 1.0) var min_fps := 24.0
## A camera whose move this frame differs from its move the frame before by more than this (metres) has cut: that frame
## is not blurred. (A fast car's camera moves far, but as far every frame, and does blur.)
@export_range(0.0, 100.0, 0.1) var cut_distance := 0.5
## A camera that turns more than this in one frame (degrees) has cut: that frame is not blurred. For a
## cut to a view closer than both limits, call `cut()`.
@export_range(0.0, 180.0, 1.0) var cut_angle := 45.0
## Draws what the blur works from instead of the blur.
@export var debug_view := DebugView.OFF

## Most taps any motion blur may take, for a quality preset to turn down (AaaQuality); 0 = as authored.
static var sample_limit := 0


## What one viewport's last frame looked like.
class History:
	var frame := -1
	var time := 0.0
	var camera := Transform3D.IDENTITY
	## The camera's move since the frame before (metres).
	var step := Vector3.ZERO
	var projections: Array[Projection] = []


var _histories: Dictionary[RID, History] = {}
var _cut_asked := false


func _init() -> void:
	super()
	_ask_for_vectors()


## The next frame starts a new shot: it is not blurred.
func cut() -> void:
	RenderingServer.call_on_render_thread(func() -> void: _cut_asked = true)


## Motion vectors cost a pass, so the renderer is asked for them only while the shutter opens.
func _ask_for_vectors() -> void:
	needs_motion_vectors = shutter_angle > 0.0


func _shaders() -> Dictionary[StringName, Array]:
	return {
		&"prep": [PREP_SHADER, &"single"],
		&"prep_msaa": [PREP_SHADER, &"msaa"],
		&"tiles": [TILES_SHADER, &""],
		&"neighbours": [NEIGHBOURS_SHADER, &""],
		&"gather": [GATHER_SHADER, &""],
	}


func _render_callback(callback_type: int, render_data: RenderData) -> void:
	if callback_type != EFFECT_CALLBACK_TYPE_POST_TRANSPARENT or not _ready_to_draw() or shutter_angle <= 0.0:
		return
	var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene := render_data.get_render_scene_data()
	if buffers == null or scene == null:
		return
	var size := buffers.get_internal_size()
	if size.x < MIN_TILE or size.y < MIN_TILE or not buffers.get_velocity_layer(0).is_valid():
		return
	if _rd.texture_get_format(buffers.get_color_layer(0)).format != RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT:
		return
	var last := _histories.get(buffers.get_render_target()) as History
	var now := _remember(buffers, scene)
	if last == null or now.frame - last.frame > 1:
		return
	now.step = now.camera.origin - last.camera.origin
	if _is_cut(last, now):
		return
	# Centred on the frame as drawn: half of the exposure before it, half after.
	var reach := shutter_angle / 360.0 * 0.5
	var elapsed := now.time - last.time
	if min_fps > 0.0 and elapsed * min_fps > 1.0:
		reach /= elapsed * min_fps
	var max_pixels := maxf(max_blur * size.y, 1.0)
	var tile := maxi(ceili(max_pixels), MIN_TILE)
	var tiles := Vector2i(ceili(size.x / float(tile)), ceili(size.y / float(tile)))
	_ensure_textures(buffers, CONTEXT, {
		&"copy": size, &"smear": size, &"rows": Vector2i(tiles.x, size.y), &"tiles": tiles, &"neighbours": tiles,
	})

	var temporal := buffers.get_use_taa() or buffers.get_scaling_3d_mode() == RenderingServer.VIEWPORT_SCALING_3D_MODE_FSR2
	var msaa := buffers.get_msaa_3d() != RenderingServer.VIEWPORT_MSAA_DISABLED
	var taps := samples if sample_limit <= 0 else mini(samples, sample_limit)
	var moved := last.camera.affine_inverse() * now.camera
	_rd.draw_command_begin_label("AaaMotionBlur", Color.WHITE)
	for view in mini(buffers.get_view_count(), last.projections.size()):
		var color := buffers.get_color_layer(view)
		var copy := buffers.get_texture_slice(CONTEXT, &"copy", view, 0, 1, 1)
		var smear := buffers.get_texture_slice(CONTEXT, &"smear", view, 0, 1, 1)
		var rows := buffers.get_texture_slice(CONTEXT, &"rows", view, 0, 1, 1)
		var longest := buffers.get_texture_slice(CONTEXT, &"tiles", view, 0, 1, 1)
		var near := buffers.get_texture_slice(CONTEXT, &"neighbours", view, 0, 1, 1)
		var projection := now.projections[view]
		var inverse := projection.inverse()
		var reprojection := _same_jitter(last.projections[view], projection) * Projection(moved) * inverse
		var prep := _floats(reprojection)
		prep.append_array([
			inverse.z.z, inverse.w.z, inverse.z.w, inverse.w.w,
			size.x, size.y, reach, max_pixels,
			camera_amount, object_amount, 0.0, 0.0,
		])
		_dispatch(&"prep_msaa" if msaa else &"prep", [
			_sampled(0, _nearest, color), _sampled(1, _nearest, buffers.get_velocity_layer(view, msaa)),
			_sampled(2, _nearest, buffers.get_depth_layer(view, msaa)), _image(3, copy), _image(4, smear),
		], prep.to_byte_array(), size)
		var across := Vector2i(tiles.x, size.y)
		_dispatch(&"tiles", [_sampled(0, _nearest, smear), _image(1, rows)],
			PackedInt32Array([size.x, size.y, across.x, across.y, tile, 1, 1, 0]).to_byte_array(), across)
		_dispatch(&"tiles", [_sampled(0, _nearest, rows), _image(1, longest)],
			PackedInt32Array([across.x, across.y, tiles.x, tiles.y, 1, tile, 0, 1]).to_byte_array(), tiles)
		_dispatch(&"neighbours", [_sampled(0, _nearest, longest), _image(1, near)],
			PackedInt32Array([tiles.x, tiles.y, 0, 0]).to_byte_array(), tiles)
		var gather := PackedFloat32Array([size.x, size.y]).to_byte_array()
		gather.append_array(PackedInt32Array([tile, taps]).to_byte_array())
		gather.append_array(PackedFloat32Array([float(now.frame % 64) if temporal else 0.0]).to_byte_array())
		gather.append_array(PackedInt32Array([debug_view]).to_byte_array())
		gather.append_array(PackedFloat32Array([max_pixels, 0.0]).to_byte_array())
		_dispatch(&"gather", [
			_sampled(0, _linear, copy), _sampled(1, _nearest, smear), _sampled(2, _nearest, near), _image(3, color),
		], gather, size)
	_rd.draw_command_end_label()


## This frame's camera, kept as the viewport's history for its next frame.
func _remember(buffers: RenderSceneBuffersRD, scene: RenderSceneData) -> History:
	var now := History.new()
	now.frame = Engine.get_frames_drawn()
	# The clock AaaAutoExposure uses: right under Movie Maker's fixed frame rate too.
	now.time = (Engine.get_physics_frames() + Engine.get_physics_interpolation_fraction()) / Engine.physics_ticks_per_second
	now.camera = scene.get_cam_transform()
	for view in buffers.get_view_count():
		now.projections.append(scene.get_view_projection(view))
	if _histories.size() >= MAX_VIEWPORTS:
		for target: RID in _histories.keys():
			if now.frame - _histories[target].frame > 1:
				_histories.erase(target)
	_histories[buffers.get_render_target()] = now
	return now


func _is_cut(last: History, now: History) -> bool:
	if _cut_asked:
		_cut_asked = false
		return true
	if now.step.distance_to(last.step) > cut_distance:
		return true
	var turn := last.camera.basis.get_rotation_quaternion().angle_to(now.camera.basis.get_rotation_quaternion())
	return rad_to_deg(turn) > cut_angle


## `last` with `now`'s sub-pixel shift: TAA and FSR 2 nudge the projection every frame, which is not motion. (A
## projection's shift sits in z for a perspective one and in w for an orthographic one; a changed zoom is kept.)
static func _same_jitter(last: Projection, now: Projection) -> Projection:
	last.z.x = now.z.x
	last.z.y = now.z.y
	last.w.x = now.w.x
	last.w.y = now.w.y
	return last


static func _floats(m: Projection) -> PackedFloat32Array:
	return PackedFloat32Array([
		m.x.x, m.x.y, m.x.z, m.x.w, m.y.x, m.y.y, m.y.z, m.y.w,
		m.z.x, m.z.y, m.z.z, m.z.w, m.w.x, m.w.y, m.w.z, m.w.w,
	])
