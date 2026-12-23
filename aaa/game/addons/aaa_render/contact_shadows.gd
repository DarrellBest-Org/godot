@tool
class_name AaaContactShadows
extends AaaComputeEffect
## Screen-space contact shadows: a short ray from every pixel towards one light through the depth buffer, for the gap a
## shadow map leaves where a thing meets the ground (its texels are too coarse and its bias lifts the shadow off the
## contact). Put it on a Compositor (WorldEnvironment.compositor or Camera3D.compositor), first in the list, with one
## effect per light:
##
##     var contact := AaaContactShadows.new()
##     contact.follow(sun)                       # again whenever the light moves or changes
##     contact.fill_from(environment)            # or set fill_color and fill_energy
##
## Godot hands an effect the finished frame, not each light's part of it, so the light's share of a pixel is worked out:
## `energy * N.L` against `fill` (all other light on the surface), in which the surface's colour cancels. What the
## shadow map has already taken is read off the brightest surface within four pixels, or, where all is dark, a pixel no
## brighter than `fill` could make a white surface is taken to be in shade and left alone. See
## docs/COMMANDS.md, "Contact shadows", for what this gets wrong.
##
## With `strength` at 0 the frame is untouched and the renderer is not asked for normals. Runs before tonemapping.
## Forward+ only: elsewhere the frame is left alone.

enum LightKind { DIRECTIONAL, OMNI, SPOT }
enum Quality { CUSTOM, LOW, MEDIUM, HIGH }

## What `quality` sets. See docs/COMMANDS.md for the work and the error of each: LOW loses half of what the effect is for.
const PRESETS: Dictionary[Quality, Dictionary] = {
	Quality.LOW: {&"steps": 12, &"resolution_scale": 0.5, &"blur": 1.0},
	Quality.MEDIUM: {&"steps": 16, &"resolution_scale": 1.0, &"blur": 1.0},
	Quality.HIGH: {&"steps": 24, &"resolution_scale": 1.0, &"blur": 1.0},
}

const SHADER := "res://addons/aaa_render/shaders/contact_shadows_%s.glsl"
const FORWARD_PLUS := &"forward_clustered"
const NORMALS := &"normal_roughness"
const NORMALS_MSAA := &"normal_roughness_msaa"
## Where in its pixel MSAA's first sample lies (the standard places every desktop GPU uses).
const FIRST_SAMPLE: Dictionary[RenderingServer.ViewportMSAA, Vector2] = {
	RenderingServer.VIEWPORT_MSAA_DISABLED: Vector2(0.5, 0.5),
	RenderingServer.VIEWPORT_MSAA_2X: Vector2(0.75, 0.75),
	RenderingServer.VIEWPORT_MSAA_4X: Vector2(0.375, 0.125),
	RenderingServer.VIEWPORT_MSAA_8X: Vector2(0.5625, 0.3125),
}
## Size of the shaders' Frame block, in bytes.
const FRAME_BYTES := 288
## Side of the shaders' tiles, in pixels.
const TILE := 8
## What `count_work` counts, in the order of the shaders' WORK_ slots.
const WORK: Array[String] = [
	"traced", "marched", "steps", "tile_reads", "trace_reads", "blur_reads", "apply_reads", "darkened", "tiles",
]

## How much of the light a blocked pixel loses (0 = off).
@export_range(0.0, 1.0, 0.01) var strength := 1.0:
	set(value):
		strength = value
		_ask_for_normals()
## Longest shadow, in metres. The shadow fades towards this, where the shadow map takes over.
@export_range(0.01, 2.0, 0.01, "or_greater") var length := 0.2
## How thick things are taken to be, in metres: a ray further than this behind a visible surface passes behind it. Too
## small loses the shadow of a wide thing whose near side is hidden (the shadow map has that one), too large throws a
## false one on lit floor behind it.
@export_range(0.01, 2.0, 0.01, "or_greater") var thickness := 0.03
## Height above a surface's own plane that cannot block its light, in metres.
@export_range(0.0, 0.05, 0.0005) var bias := 0.001
## The same in pixels (the larger counts): far away a pixel covers more than `bias`.
@export_range(0.0, 4.0, 0.05) var bias_pixels := 0.25
## Sets `steps`, `resolution_scale` and `blur` together; reads CUSTOM when they are none of the presets. Only those three
## are saved with a scene.
@export var quality := Quality.HIGH:
	set(value):
		for property: StringName in PRESETS.get(value, {}):
			set(property, PRESETS[value][property])
	get:
		for preset in PRESETS:
			if PRESETS[preset].keys().all(func(property: StringName) -> bool:
					return is_equal_approx(get(property), PRESETS[preset][property])):
				return preset
		return Quality.CUSTOM
## Depth samples along the ray.
@export_range(4, 64, 1) var steps := 24
## Radius of the blur that evens out the noise, in pixels (0 = none).
@export_range(0.0, 6.0, 0.5) var blur := 1.0
## Pixels traced across and down, as a share of the frame's: 1 for every pixel, 0.5 for every second one, from which the
## rest are filled in along their surface. Nothing between: it is one or the other.
@export_range(0.5, 1.0, 0.5) var resolution_scale := 1.0
## Leaves out what cannot change the picture: tiles of the frame where no ray passes over anything that stands above the
## surface, and the parts of the other rays that do not. Off only to check that it changes nothing.
@export var cull := true
## Shows how much of the light gets through (white: all) instead of the shaded frame.
@export var show_shadow := false

@export_group("Light")
@export var light_kind := LightKind.DIRECTIONAL
## World-space direction towards a directional light.
@export var light_direction := Vector3.UP
## World-space place of an omni or spot light.
@export var light_position := Vector3.ZERO
## World-space way a spot light shines.
@export var spot_direction := Vector3.DOWN
@export var light_color := Color.WHITE
@export_range(0.0, 100.0, 0.01, "or_greater") var light_energy := 1.0
## Angular diameter of a directional light in degrees (as Light3D.light_angular_distance).
@export_range(0.0, 20.0, 0.01) var angular_size := 0.5
## Radius of an omni or spot light in metres (as Light3D.light_size).
@export_range(0.0, 1.0, 0.001) var light_size := 0.0
@export_range(0.01, 100.0, 0.01, "or_greater") var light_range := 5.0
@export var light_attenuation := 1.0
## Half angle of a spot light, in degrees.
@export_range(0.1, 89.0, 0.1) var spot_angle := 45.0
@export var spot_attenuation := 1.0

@export_group("Fill")
## All other light on a surface (sky, bounce, other lights), in the same units as `light_energy`.
@export var fill_color := Color.WHITE
@export_range(0.0, 100.0, 0.001, "or_greater") var fill_energy := 0.2

## For tests and tools: counts the work of each frame into `work`. Slow (it waits for the GPU).
var count_work := false
## What the last frame drawn with `count_work` took, by the names in WORK: pixels, points along rays, texture and tile
## reads by pass.
var work: Dictionary[String, int] = {}

## The Frame block, a uniform buffer: with two matrices it does not fit in push constants.
var _frame: RID
var _groups: RID
var _work: RID
## Buffers with an entry for each tile, remade when a frame has more tiles than they hold.
var _fits: RID
var _marks: RID
var _list: RID
var _tiles_held := 0


func _init() -> void:
	super()
	_ask_for_normals()


func _validate_property(property: Dictionary) -> void:
	if property.name == &"quality":
		property.usage &= ~PROPERTY_USAGE_STORAGE


## Takes the light's direction or place, colour, energy, size and reach. Call again when it moves or changes.
func follow(light: Light3D) -> void:
	var at := light.global_transform if light.is_inside_tree() else light.transform
	var back := at.basis.z.normalized()
	light_color = light.light_color
	light_energy = light.light_energy if light.is_visible_in_tree() or not light.is_inside_tree() else 0.0
	light_direction = back
	light_position = at.origin
	spot_direction = -back
	light_size = light.light_size
	if light is DirectionalLight3D:
		light_kind = LightKind.DIRECTIONAL
		angular_size = light.light_angular_distance
	elif light is OmniLight3D:
		light_kind = LightKind.OMNI
		light_range = (light as OmniLight3D).omni_range
		light_attenuation = (light as OmniLight3D).omni_attenuation
	elif light is SpotLight3D:
		var spot := light as SpotLight3D
		light_kind = LightKind.SPOT
		light_range = spot.spot_range
		light_attenuation = spot.spot_attenuation
		spot_angle = spot.spot_angle
		spot_attenuation = spot.spot_angle_attenuation


## Takes the fill from an Environment whose ambient light is a plain colour. Returns false (and changes nothing) for one
## lit by its sky or with no ambient light: set the fill by hand there, and add bounce light to it either way.
func fill_from(environment: Environment) -> bool:
	if environment.ambient_light_source != Environment.AMBIENT_SOURCE_COLOR:
		return false
	fill_color = environment.ambient_light_color
	fill_energy = environment.ambient_light_energy
	return true


## Normals cost a heavier depth pass, so the renderer is asked for them only while the effect is on.
func _ask_for_normals() -> void:
	needs_normal_roughness = strength > 0.0


func _shaders() -> Dictionary[StringName, Array]:
	return _passes(&"single", &"msaa", &"plain")


func _passes(single: StringName, msaa: StringName, plain: StringName) -> Dictionary[StringName, Array]:
	return {
		&"tiles": [SHADER % "tiles", single],
		&"tiles_msaa": [SHADER % "tiles", msaa],
		&"mark": [SHADER % "mark", plain],
		&"list": [SHADER % "list", plain],
		&"trace": [SHADER % "trace", single],
		&"trace_msaa": [SHADER % "trace", msaa],
		&"blur": [SHADER % "blur", plain],
		&"apply": [SHADER % "apply", single],
		&"apply_msaa": [SHADER % "apply", msaa],
	}


func _build() -> void:
	_frame = _rd.uniform_buffer_create(FRAME_BYTES)
	_groups = _rd.storage_buffer_create(24, PackedByteArray(), RenderingDevice.STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT)
	_owned.append_array([_frame, _groups])
	super()


## The passes again, with the counting built in, the first time it is asked for.
func _build_counting() -> bool:
	if _work.is_valid():
		return _compiled.has(&"apply_msaa_count")
	_work = _rd.storage_buffer_create(64)
	_owned.append(_work)
	var passes := _passes(&"single_count", &"msaa_count", &"count")
	for pass_name in passes:
		var shader := _compile(passes[pass_name][0], passes[pass_name][1])
		if not shader.is_valid():
			return false
		_owned.append(shader)
		_compiled[pass_name + "_count"] = shader
		_pipelines[pass_name + "_count"] = _rd.compute_pipeline_create(shader)
	return true


func _hold_tiles(count: int) -> void:
	if count <= _tiles_held:
		return
	for buffer: RID in [_fits, _marks, _list]:
		if buffer.is_valid():
			_owned.erase(buffer)
			_rd.free_rid(buffer)
	_fits = _rd.storage_buffer_create(count * 16)
	_marks = _rd.storage_buffer_create(count * 4)
	_list = _rd.storage_buffer_create(count * 4 + 4)
	_owned.append_array([_fits, _marks, _list])
	_tiles_held = count


func _render_callback(callback_type: int, render_data: RenderData) -> void:
	if callback_type != EFFECT_CALLBACK_TYPE_POST_TRANSPARENT or not _ready_to_draw():
		return
	if strength <= 0.0 or length <= 0.0 or thickness <= 0.0 or light_energy <= 0.0:
		return
	var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene := render_data.get_render_scene_data()
	if buffers == null or scene == null or not buffers.has_texture(FORWARD_PLUS, NORMALS):
		return
	var msaa := buffers.get_msaa_3d() != RenderingServer.VIEWPORT_MSAA_DISABLED
	var sample_at := FIRST_SAMPLE[buffers.get_msaa_3d()]
	var size := buffers.get_internal_size()
	if size.x < 2 or size.y < 2:
		return
	if _rd.texture_get_format(buffers.get_color_layer(0)).format != RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT:
		return
	var stride := 1 if resolution_scale > 0.75 else 2
	var cells := (size + Vector2i.ONE * (stride - 1)) / stride
	var tiles := (size + Vector2i.ONE * (TILE - 1)) / TILE
	# The last pass blurs one traced pixel each way by itself; a wider blur has passes of its own before it.
	var wide := blur > stride
	# Named by the effect, so two of them (two lights) on one viewport do not share textures.
	var context := StringName("aaa_contact_shadows_%d" % get_instance_id())
	var textures: Dictionary[StringName, Vector2i] = {&"shadow": cells}
	if wide:
		textures[&"ping"] = cells
	_ensure_textures(buffers, context, textures)
	_hold_tiles(tiles.x * tiles.y)
	var counting := count_work and _build_counting()
	if counting:
		_rd.buffer_clear(_work, 0, 64)
	var temporal := buffers.get_use_taa() or buffers.get_scaling_3d_mode() == RenderingServer.VIEWPORT_SCALING_3D_MODE_FSR2
	var phase := fposmod((Engine.get_frames_drawn() % 64) * 0.61803399, 1.0) if temporal else 0.0
	_rd.draw_command_begin_label("AaaContactShadows", Color.WHITE)
	for view in buffers.get_view_count():
		var values := _frame_values(scene.get_view_projection(view), scene.get_cam_transform(), size, phase,
			sample_at).to_byte_array()
		# How far, in traced pixels, the last pass can find a mask that is not 0, and then looks from there.
		var far := (ceili(blur / stride) if wide else 0) + (0 if wide and stride == 1 else 1) + 4 / stride
		values.append_array(PackedInt32Array([
			stride, ceili(far * stride / float(TILE)), tiles.x, tiles.y, 1 if cull else 0, 0, 0, 0,
		]).to_byte_array())
		_rd.buffer_update(_frame, 0, values.size(), values)
		_rd.buffer_update(_groups, 0, 24, PackedInt32Array([0, 1, 1, 0, 1, 1]).to_byte_array())
		_rd.buffer_clear(_list, 0, 4)
		var color := buffers.get_color_layer(view)
		var depth := buffers.get_depth_layer(view, msaa)
		var normals := buffers.get_texture_slice(FORWARD_PLUS, NORMALS_MSAA if msaa else NORMALS, view, 0, 1, 1)
		var shadow := buffers.get_texture_slice(context, &"shadow", view, 0, 1, 1)
		var frame := _uniform(0, RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER, _frame)
		var list := _buffer(6, _list)
		var suffix := "_msaa" if msaa else ""
		_run("tiles" + suffix, [frame, _sampled(1, _nearest, depth), _buffer(2, _fits)], counting, tiles)
		_run("mark", [frame, _buffer(2, _fits), _buffer(3, _marks)], counting, tiles)
		_run("list", [frame, _buffer(3, _marks), _buffer(4, _list), _buffer(5, _groups)], counting, tiles)
		_run("trace" + suffix, [
			frame, _sampled(1, _nearest, depth), _sampled(2, _nearest, normals), _image(3, shadow),
			_sampled(4, _nearest, color), _buffer(5, _marks), list,
		], counting, Vector2i.ZERO, stride)
		if wide:
			var ping := buffers.get_texture_slice(context, &"ping", view, 0, 1, 1)
			_run("blur", [frame, _sampled(1, _nearest, shadow), _image(2, ping), list], counting, Vector2i.ZERO, stride,
				_blur_push(Vector2i(1, 0), blur / stride))
			_run("blur", [frame, _sampled(1, _nearest, ping), _image(2, shadow), list], counting, Vector2i.ZERO, stride,
				_blur_push(Vector2i(0, 1), blur / stride))
		# Half resolution always needs filling in; a full one has had its blur if it was wide.
		var last_blur := maxf(minf(blur, stride), 2.0) if stride == 2 else (0.0 if wide else blur)
		_run("apply" + suffix, [
			frame, _image(1, color), _sampled(2, _nearest, shadow), _sampled(3, _nearest, depth),
			_sampled(4, _nearest, normals), list,
		], counting, Vector2i.ZERO, 1, PackedFloat32Array([last_blur, 0.0, 0.0, 0.0]).to_byte_array())
	_rd.draw_command_end_label()
	if counting:
		var counts := _rd.buffer_get_data(_work).to_int32_array()
		for i in WORK.size():
			work[WORK[i]] = counts[i]


## Runs a pass over `extent`, or over the listed tiles if that is zero: a group for each, or at a stride of 2 for four.
func _run(pass_name: String, uniforms: Array, counting: bool, extent: Vector2i, stride := 1,
		push := PackedByteArray()) -> void:
	if counting:
		pass_name += "_count"
		uniforms.append(_buffer(9, _work))
	if extent != Vector2i.ZERO:
		_dispatch(pass_name, uniforms, push, extent)
	else:
		_dispatch_indirect(pass_name, uniforms, push, _groups, 0 if stride == 1 else 12)


func _blur_push(way: Vector2i, radius: float) -> PackedByteArray:
	var push := PackedInt32Array([way.x, way.y]).to_byte_array()
	push.append_array(PackedFloat32Array([radius, 0.0]).to_byte_array())
	return push


## The shaders' Frame block (contact_shadows.glslinc), in its order, up to `sample_at`.
func _frame_values(projection: Projection, camera: Transform3D, size: Vector2i, phase: float,
		sample_at: Vector2) -> PackedFloat32Array:
	var to_view := camera.affine_inverse()
	var directional := light_kind == LightKind.DIRECTIONAL
	var light := (to_view.basis * light_direction).normalized() if directional else to_view * light_position
	var spot := (to_view.basis * spot_direction).normalized()
	var energy := light_color.srgb_to_linear() * light_energy
	var fill := fill_color.srgb_to_linear() * fill_energy
	var values := _floats(projection)
	values.append_array(_floats(projection.inverse()))
	values.append_array([
		light.x, light.y, light.z, float(light_kind),
		spot.x, spot.y, spot.z, cos(deg_to_rad(spot_angle)),
		energy.r, energy.g, energy.b, 1.0 / maxf(light_range, 1e-3),
		fill.r, fill.g, fill.b, strength,
		size.x, size.y, length, thickness,
		bias, bias_pixels, tan(deg_to_rad(angular_size * 0.5)) if directional else light_size, float(steps),
		phase, light_attenuation, spot_attenuation, 1.0 if show_shadow else 0.0,
		sample_at.x, sample_at.y,
	])
	return values


func _uniform(binding: int, type: RenderingDevice.UniformType, id: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = type
	uniform.binding = binding
	uniform.add_id(id)
	return uniform


func _buffer(binding: int, buffer: RID) -> RDUniform:
	return _uniform(binding, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, buffer)


static func _floats(m: Projection) -> PackedFloat32Array:
	return PackedFloat32Array([
		m.x.x, m.x.y, m.x.z, m.x.w, m.y.x, m.y.y, m.y.z, m.y.w,
		m.z.x, m.z.y, m.z.z, m.z.w, m.w.x, m.w.y, m.w.z, m.w.w,
	])
