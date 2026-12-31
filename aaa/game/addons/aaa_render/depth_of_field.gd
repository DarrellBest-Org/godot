@tool
class_name AaaDepthOfField
extends AaaComputeEffect
## Depth of field as a camera lens gives it: the blur of every point follows the thin-lens formula from the f-stop, the
## focal length, the focus distance and the sensor's size, so a setting read off a real lens looks as it does on film.
## Lights out of focus become discs, or polygons with `blades`, that keep their energy; blurred things in front of the
## focus spill softly over what is sharp behind them, and a sharp object leaves no halo on a blurred background.
##
## Put it on a Compositor (WorldEnvironment.compositor or Camera3D.compositor), after AaaAutoExposure and before
## AaaMotionBlur and AaaLens. Drive `focus_distance` from an animation, a camera path or a raycast (`focus_on()`), or
## turn on `autofocus`. With `f_stop` 0 (no aperture) or `strength` 0 the frame is untouched, bit for bit; pixels in
## focus always are.
##
## Runs before tonemapping, TAA and FSR 2, on the HDR frame. It adds no noise of its own. Transparent surfaces write
## no depth, so they blur as what is behind them does. An orthographic camera has no lens: it is left alone.
##
## Passes: focus (the lens, one pixel) -> setup (half-resolution layers: behind, in front, in focus) -> shrink ->
## near tiles, spread across then down -> gather -> flood (the nearest visible cell to each
## one a near object hides) -> fill -> composite at full resolution.

enum DebugView {
	OFF,
	BLUR,  ## Blue: blurred behind the focus; red: in front of it; green: in focus.
}

const CONTEXT := &"aaa_dof"
## The lens lives in a context of its own, so remaking the layers does not lose where autofocus was.
const LENS_CONTEXT := &"aaa_dof_lens"
const LAYERS: Array[StringName] = [&"far", &"near", &"focus", &"radii"]
const TILE := 8
const MAX_RINGS := 8
const NEAREST_FOCUS := 0.01  # metres

## The aperture as an f-number (f/1.4 blurs a lot, f/16 hardly at all). 0 turns the effect off.
@export_range(0.0, 32.0, 0.1) var f_stop := 2.8
## Distance to what is sharp, in metres along the view direction. `autofocus` overrides it.
@export_range(0.05, 1000.0, 0.01, "exp", "or_greater", "suffix:m") var focus_distance := 5.0
## The lens's focal length. 0 takes it from the camera's field of view, so the blur always fits the picture; any other
## value blurs as that lens would without changing the framing.
@export_range(0.0, 400.0, 0.1, "suffix:mm") var focal_length := 0.0
## Height of the sensor: 24 for full frame, 18.7 for Super 35, 13 for Micro Four Thirds. A bigger one blurs more at the
## same field of view.
@export_range(4.0, 70.0, 0.1, "suffix:mm") var sensor_height := 24.0
## Scales the blur (1 is what the lens gives, 0 turns the effect off).
@export_range(0.0, 4.0, 0.01) var strength := 1.0

@export_group("Autofocus")
## Focuses on what is at `autofocus_point`.
@export var autofocus := false
## Where on the screen autofocus looks (0.5, 0.5 is the centre).
@export var autofocus_point := Vector2(0.5, 0.5)
## Side of the patch it looks at, as a share of the frame's height. It focuses on the patch's median depth.
@export_range(0.0, 0.5, 0.01) var autofocus_size := 0.05
## Time constant of the focus pull: it covers 63 % of the way in this long. 0 follows at once.
@export_range(0.0, 3.0, 0.01, "suffix:s") var autofocus_smoothing := 0.2

@export_group("Bokeh")
## Number of aperture blades, which out-of-focus lights show as their shape. Under 3 the aperture is round.
@export_range(0, 12) var blades := 0
## How round the blades are: 0 straight, 1 a circle.
@export_range(0.0, 1.0, 0.01) var blade_curvature := 0.0
## Turns the aperture.
@export_range(0.0, 360.0, 0.1, "radians_as_degrees") var blade_rotation := 0.0
## Optical vignetting: towards the frame's corners the lens's barrel hides part of the aperture and lights become cat's
## eyes, half as wide as they are long at 1. The frame is not darkened by it.
@export_range(0.0, 1.0, 0.01) var cat_eye := 0.0
## Brightest linear value a pixel may bring into the blur: a stray glint a thousand times brighter than the scene would
## otherwise become a huge bright disc.
@export_range(1.0, 60000.0, 1.0, "exp") var highlight_clamp := 1000.0

@export_group("Quality")
## Rings of taps per pixel (3: 37 taps, 4: 61, 5: 91, 6: 127). More gives bokeh discs a crisper edge.
@export_range(2, MAX_RINGS) var rings := 5
## The largest blur radius, as a share of the frame's height.
@export_range(0.01, 0.15, 0.001) var max_blur := 0.08
## Draws what the blur works from instead of the blur.
@export var debug_view := DebugView.OFF

## Most rings any depth of field may use, for a quality preset to turn down (AaaQuality); 0 = as authored.
static var ring_limit := 0

var _snap := false
var _trilinear: RID
var _kernel: RID
var _kernel_shape := []


## Focuses on a point in the world, as `camera` sees it.
func focus_on(camera: Camera3D, point: Vector3) -> void:
	focus_distance = maxf(-(camera.global_transform.affine_inverse() * point).z, NEAREST_FOCUS)


## The next frame starts a new shot: autofocus jumps instead of pulling.
func cut() -> void:
	RenderingServer.call_on_render_thread(func() -> void: _snap = true)


## Diameter, in pixels, of the disc a point `distance` metres away becomes in a frame `frame_height` pixels tall, for a
## lens of `focal_mm` focused at `focus_metres`. What the shaders draw, before `max_blur`; for tests and tools.
static func circle_of_confusion(distance: float, focus_metres: float, focal_mm: float, stop: float,
		sensor_mm: float, frame_height: float) -> float:
	var focus_mm := focus_metres * 1000.0
	var on_sensor := focal_mm / stop * focal_mm / (focus_mm - focal_mm) * absf(1.0 - focus_metres / distance)
	return on_sensor / sensor_mm * frame_height


func _shaders() -> Dictionary[StringName, Array]:
	return {
		&"focus": ["res://addons/aaa_render/shaders/dof_focus.glsl", &"single"],
		&"focus_msaa": ["res://addons/aaa_render/shaders/dof_focus.glsl", &"msaa"],
		&"setup": ["res://addons/aaa_render/shaders/dof_setup.glsl", &"single"],
		&"setup_msaa": ["res://addons/aaa_render/shaders/dof_setup.glsl", &"msaa"],
		&"shrink": ["res://addons/aaa_render/shaders/dof_shrink.glsl", &""],
		&"tiles": ["res://addons/aaa_render/shaders/dof_tiles.glsl", &""],
		&"gather": ["res://addons/aaa_render/shaders/dof_gather.glsl", &""],
		&"flood": ["res://addons/aaa_render/shaders/dof_flood.glsl", &""],
		&"fill": ["res://addons/aaa_render/shaders/dof_fill.glsl", &""],
		&"composite": ["res://addons/aaa_render/shaders/dof_composite.glsl", &"single"],
		&"composite_msaa": ["res://addons/aaa_render/shaders/dof_composite.glsl", &"msaa"],
	}


func _render_callback(callback_type: int, render_data: RenderData) -> void:
	if callback_type != EFFECT_CALLBACK_TYPE_POST_TRANSPARENT or not _ready_to_draw() or f_stop <= 0.0 or strength <= 0.0:
		return
	var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene := render_data.get_render_scene_data()
	if buffers == null or scene == null:
		return
	var size := buffers.get_internal_size()
	if size.x < TILE * 2 or size.y < TILE * 2 or scene.get_view_projection(0).is_orthogonal():
		return
	if _rd.texture_get_format(buffers.get_color_layer(0)).format != RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT:
		return
	var half := (size + Vector2i.ONE) / 2
	var ring_count := clampi(rings if ring_limit <= 0 else mini(rings, ring_limit), 2, MAX_RINGS)
	var max_radius := maxf(max_blur * size.y, 1.0)
	var farthest_corner := _update_kernel()
	# The level whose texels are as big as the widest gap between taps, and one more for the filter to blend with.
	var levels := clampi(ceili(log(maxf(max_radius * 0.5 / ring_count, 1.0)) / log(2.0)) + 1, 1, 6)
	var tiles := Vector2i(ceili(half.x / float(TILE)), ceili(half.y / float(TILE)))
	_ensure_layers(buffers, half, levels, tiles)

	var suffix := "_msaa" if buffers.get_msaa_3d() != RenderingServer.VIEWPORT_MSAA_DISABLED else ""
	var msaa := not suffix.is_empty()
	var lens := buffers.get_texture_slice(LENS_CONTEXT, &"lens", 0, 0, 1, 1)
	_rd.draw_command_begin_label("AaaDepthOfField", Color.WHITE)
	for view in buffers.get_view_count():
		var color := buffers.get_color_layer(view)
		var depth := buffers.get_depth_layer(view, msaa)
		var projection := scene.get_view_projection(view)
		var inverse := projection.inverse()
		var unproject := PackedFloat32Array([inverse.z.z, inverse.w.z, inverse.z.w, inverse.w.w])
		if view == 0:
			_dispatch(StringName("focus" + suffix), [_sampled(0, _nearest, depth), _image(1, lens)],
				_focus_push(unproject, size, projection), Vector2i.ONE)

		var layers: Array[RID] = []
		for name in LAYERS:
			layers.append(buffers.get_texture_slice(CONTEXT, name, view, 0, 1, 1))
		var push := unproject.duplicate()
		push.append_array([size.x, size.y, half.x, half.y, max_radius, highlight_clamp, 0.0, 0.0])
		_dispatch(StringName("setup" + suffix), [
			_sampled(0, _nearest, color), _sampled(1, _nearest, depth), _sampled(2, _nearest, lens),
			_image(3, layers[0]), _image(4, layers[1]), _image(5, layers[2]), _image(6, layers[3]),
		], push.to_byte_array(), half)

		var from := layers
		for level in range(1, levels):
			var to: Array[RID] = []
			var uniforms := []
			for i in LAYERS.size():
				to.append(buffers.get_texture_slice(CONTEXT, LAYERS[i], view, level, 1, 1))
				uniforms.append(_sampled(i, _linear, from[i]))
				uniforms.append(_image(i + LAYERS.size(), to[i]))
			var shrunk := Vector2i(maxi(half.x >> level, 1), maxi(half.y >> level, 1))
			_dispatch(&"shrink", uniforms, PackedInt32Array([shrunk.x, shrunk.y, 0, 0]).to_byte_array(), shrunk)
			from = to

		var near_tiles := buffers.get_texture_slice(CONTEXT, &"tiles", view, 0, 1, 1)
		var spare_tiles := buffers.get_texture_slice(CONTEXT, &"tiles_spare", view, 0, 1, 1)
		var spread := ceili(max_radius * 0.5 * farthest_corner / TILE) + 1
		_tiles_pass(layers[3], near_tiles, half, tiles, Vector2i.ZERO, 0, farthest_corner)
		_tiles_pass(near_tiles, spare_tiles, tiles, tiles, Vector2i(1, 0), spread, 1.0)
		_tiles_pass(spare_tiles, near_tiles, tiles, tiles, Vector2i(0, 1), spread, 1.0)

		var whole: Array[RID] = []
		for name in LAYERS:
			whole.append(buffers.get_texture_slice(CONTEXT, name, view, 0, 1, levels))
		var far_blur := buffers.get_texture_slice(CONTEXT, &"far_blur", view, 0, 1, 1)
		var near_blur := buffers.get_texture_slice(CONTEXT, &"near_blur", view, 0, 1, 1)
		var near_fill := buffers.get_texture_slice(CONTEXT, &"near_fill", view, 0, 1, 1)
		var flood := buffers.get_texture_slice(CONTEXT, &"flood", view, 0, 1, 1)
		var spare_flood := buffers.get_texture_slice(CONTEXT, &"flood_spare", view, 0, 1, 1)
		var gather := PackedFloat32Array([half.x, half.y]).to_byte_array()
		gather.append_array(PackedInt32Array([TILE, ring_count]).to_byte_array())
		gather.append_array(PackedFloat32Array([cat_eye, levels - 1, 0.0, 0.0]).to_byte_array())
		_dispatch(&"gather", [
			_sampled(0, _trilinear, whole[0]), _sampled(1, _trilinear, whole[1]), _sampled(2, _trilinear, whole[2]),
			_sampled(3, _trilinear, whole[3]), _sampled(4, _nearest, near_tiles), _buffer(5, _kernel),
			_image(6, far_blur), _image(7, near_blur), _image(8, flood),
		], gather, half)

		# A lens sees past a near object's rim by its blur radius at most, so the first jump need not reach farther.
		var jump := nearest_po2(ceili(max_radius * 0.5 * farthest_corner + 1.0)) / 2
		while jump >= 1:
			_dispatch(&"flood", [_sampled(0, _nearest, flood), _image(1, spare_flood)],
				PackedInt32Array([half.x, half.y, jump, 0]).to_byte_array(), half)
			var written := spare_flood
			spare_flood = flood
			flood = written
			jump /= 2
		_dispatch(&"fill", [
			_sampled(0, _nearest, flood), _sampled(1, _nearest, layers[2]), _sampled(2, _nearest, layers[0]),
			_sampled(3, _nearest, far_blur), _sampled(4, _nearest, near_blur), _sampled(5, _nearest, layers[1]),
			_sampled(6, _nearest, layers[3]), _image(7, near_fill),
		], PackedInt32Array([half.x, half.y, 0, 0]).to_byte_array(), half)

		var finish := unproject.duplicate()
		finish.append_array([size.x, size.y, half.x, half.y, max_radius])
		var finish_bytes := finish.to_byte_array()
		finish_bytes.append_array(PackedInt32Array([debug_view, 0, 0]).to_byte_array())
		_dispatch(StringName("composite" + suffix), [
			_image(0, color), _sampled(1, _nearest, depth), _sampled(2, _nearest, lens), _sampled(3, _linear, far_blur),
			_sampled(4, _linear, near_blur), _sampled(5, _linear, near_fill), _sampled(6, _linear, layers[2]),
		], finish_bytes, size)
	_rd.draw_command_end_label()


func _focus_push(unproject: PackedFloat32Array, size: Vector2i, projection: Projection) -> PackedByteArray:
	var sensor := sensor_height * 0.001
	# The field of view says how far the sensor is from the lens; the blur is worked out from that, so it fits the
	# picture whatever the focal length is called.
	var image_distance := absf(projection.y.y) * sensor * 0.5
	# The clock AaaAutoExposure uses: right under Movie Maker's fixed frame rate too.
	var now := (Engine.get_physics_frames() + Engine.get_physics_interpolation_fraction()) / Engine.physics_ticks_per_second
	var floats := unproject.duplicate()
	floats.append_array([
		size.x, size.y, autofocus_point.x, autofocus_point.y,
		1.0 / maxf(focus_distance, NEAREST_FOCUS), image_distance, focal_length * 0.001, f_stop,
		sensor, strength, now, autofocus_smoothing,
	])
	var push := floats.to_byte_array()
	push.append_array(PackedInt32Array([int(autofocus), int(_snap)]).to_byte_array())
	push.append_array(PackedFloat32Array([autofocus_size, 0.0]).to_byte_array())
	_snap = false
	return push


func _tiles_pass(source: RID, target: RID, source_size: Vector2i, target_size: Vector2i, axis: Vector2i,
		spread: int, reach: float) -> void:
	var push := PackedInt32Array([source_size.x, source_size.y, target_size.x, target_size.y, axis.x, axis.y, TILE,
		spread]).to_byte_array()
	push.append_array(PackedFloat32Array([reach, 0.0, 0.0, 0.0]).to_byte_array())
	_dispatch(&"tiles", [_sampled(0, _nearest, source), _image(1, target)], push, target_size)


## The taps, remade when the aperture's shape changes: a centre, then rings of 6, 12, 18... Returns how far the
## aperture's farthest corner is, in blur radii (a polygon is as big as the disc of the same f-stop, so its corners
## stick out).
func _update_kernel() -> float:
	var straight := 1.0 - blade_curvature if blades >= 3 else 0.0
	var corner := sqrt(TAU / (blades * sin(TAU / blades))) if blades >= 3 else 1.0
	var shape := [blades, blade_curvature, blade_rotation]
	if not _kernel.is_valid() or shape != _kernel_shape:
		_kernel_shape = shape
		var taps := PackedFloat32Array([1.0, 0.0, 0.0, 1.0])
		for ring in range(1, MAX_RINGS + 1):
			for i in ring * 6:
				# Every other ring turned half a step, so taps do not line up into spokes.
				var angle := TAU * (i + 0.5 * (ring % 2)) / (ring * 6)
				var radius := 1.0
				if straight > 0.0:
					var wedge := TAU / blades
					var off_blade := fposmod(angle - blade_rotation, wedge) - wedge * 0.5
					radius = lerpf(1.0, corner * cos(wedge * 0.5) / cos(off_blade), straight)
				taps.append_array([cos(angle), sin(angle), ring, radius])
		var bytes := taps.to_byte_array()
		if _kernel.is_valid():
			_rd.buffer_update(_kernel, 0, bytes.size(), bytes)
		else:
			_kernel = _rd.storage_buffer_create(bytes.size(), bytes)
			_owned.append(_kernel)
	return lerpf(1.0, corner, straight)


func _ensure_layers(buffers: RenderSceneBuffersRD, half: Vector2i, levels: int, tiles: Vector2i) -> void:
	var usage := RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	if not buffers.has_texture(LENS_CONTEXT, &"lens"):
		var lens := buffers.create_texture(LENS_CONTEXT, &"lens", RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT,
			usage | RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT, RenderingDevice.TEXTURE_SAMPLES_1, Vector2i.ONE, 1, 1,
			true, false)
		_rd.texture_clear(lens, Color(0.0, 0.0, 0.0, 0.0), 0, 1, 0, 1)
	if buffers.has_texture(CONTEXT, &"far"):
		var had := buffers.get_texture_format(CONTEXT, &"far")
		if had.width == half.x and had.height == half.y and had.mipmaps == levels:
			return
		buffers.clear_context(CONTEXT)
	var format := RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
	var views := buffers.get_view_count()
	for name in LAYERS:
		buffers.create_texture(CONTEXT, name, format, usage, RenderingDevice.TEXTURE_SAMPLES_1, half, views, levels, true,
			false)
	for name: StringName in [&"far_blur", &"near_blur", &"near_fill", &"flood", &"flood_spare"]:
		buffers.create_texture(CONTEXT, name, format, usage, RenderingDevice.TEXTURE_SAMPLES_1, half, views, 1, true, false)
	for name: StringName in [&"tiles", &"tiles_spare"]:
		buffers.create_texture(CONTEXT, name, format, usage, RenderingDevice.TEXTURE_SAMPLES_1, tiles, views, 1, true, false)


func _build() -> void:
	super()
	if not _built:
		return
	var state := RDSamplerState.new()
	state.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.mip_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	_trilinear = _rd.sampler_create(state)
	_owned.append(_trilinear)


static func _buffer(binding: int, buffer: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	uniform.binding = binding
	uniform.add_id(buffer)
	return uniform
