@tool
class_name AaaGrade
extends AaaComputeEffect
## Film grade on the HDR frame, where a colourist's controls still have all the light to work with: white balance, an
## exposure, tint and saturation for shadows, midtones and highlights, contrast about middle grey, and local exposure.
## Put it on a Compositor after AaaMotionBlur and before AaaLens. As authored by default it leaves the frame untouched.
##
## Local exposure does what a photographer does with fill light and a graduated filter: each region is brought part of
## the way to middle grey, by how bright its surroundings are, so a window keeps its trees and sky while the room keeps
## its shadows, and the fine contrast inside each region stays. Regions follow brightness edges (a bilateral grid), so
## there is no halo round a window.
##
## Brightness is in stops from `middle_grey`: shadows are full at 5 stops below it, highlights at 4 above.

const CONTEXT := &"aaa_grade"
const GRID_ROWS := 34  ## Tiles down the frame.
const SLABS := 33  ## grade.glslinc's BINS, and the whole-tile slab.
const LUMA := Vector3(0.2126, 0.7152, 0.0722)

## Scene light that comes out as middle grey: 0.18 divided by the Environment's `tonemap_exposure`.
@export_range(0.001, 1.0, 0.001, "exp") var middle_grey := 0.18

@export_group("Balance")
## Warmer (up, towards orange) or cooler (down, towards blue).
@export_range(-1.0, 1.0, 0.01) var temperature := 0.0
## Towards magenta (up) or green (down).
@export_range(-1.0, 1.0, 0.01) var tint := 0.0
## How far tones spread from middle grey: 1 as drawn, 1.2 a fifth more stops.
@export_range(0.5, 2.0, 0.01) var contrast := 1.0

@export_group("Shadows", "shadow_")
## Exposure of the shadows, in stops.
@export_range(-4.0, 4.0, 0.01) var shadow_stops := 0.0
## Colour the shadows lean to (white: none). Only the hue moves.
@export_color_no_alpha var shadow_tint := Color.WHITE
@export_range(0.0, 2.0, 0.01) var shadow_saturation := 1.0

@export_group("Midtones", "midtone_")
@export_range(-4.0, 4.0, 0.01) var midtone_stops := 0.0
@export_color_no_alpha var midtone_tint := Color.WHITE
@export_range(0.0, 2.0, 0.01) var midtone_saturation := 1.0

@export_group("Highlights", "highlight_")
@export_range(-4.0, 4.0, 0.01) var highlight_stops := 0.0
@export_color_no_alpha var highlight_tint := Color.WHITE
@export_range(0.0, 2.0, 0.01) var highlight_saturation := 1.0

@export_group("Local exposure", "local_")
## How far bright regions are brought down towards middle grey (0 not at all, 1 all the way).
@export_range(0.0, 1.0, 0.01) var local_highlights := 0.0
## How far dark regions are brought up towards middle grey.
@export_range(0.0, 1.0, 0.01) var local_shadows := 0.0
## Contrast of the fine detail inside each region (1 as drawn).
@export_range(0.5, 2.0, 0.01) var local_detail := 1.0
## How much of a plain blur joins the edge-following one. More keeps natural falloff, too much brings halos.
@export_range(0.0, 1.0, 0.01) var local_falloff := 0.3


func _shaders() -> Dictionary[StringName, Array]:
	return {
		&"grid": ["res://addons/aaa_render/shaders/grade_grid.glsl", &""],
		&"blur": ["res://addons/aaa_render/shaders/grade_blur.glsl", &""],
		&"apply": ["res://addons/aaa_render/shaders/grade_apply.glsl", &""],
	}


func _render_callback(_callback_type: int, render_data: RenderData) -> void:
	var regions := local_highlights > 0.0 or local_shadows > 0.0 or local_detail != 1.0
	if not _ready_to_draw() or not (regions or _grades()):
		return
	var buffers := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	if buffers == null:
		return
	var size := buffers.get_internal_size()
	if size.x < GROUP or size.y < GROUP:
		return
	var tile := maxi(ceili(size.y / float(GRID_ROWS)), 4)
	var tiles := Vector2i(ceili(size.x / float(tile)), ceili(size.y / float(tile)))
	var atlas := Vector2i(tiles.x * SLABS, tiles.y)
	if regions:
		_ensure_textures(buffers, CONTEXT, {&"grid": atlas, &"swap": atlas})
	else:
		_ensure_textures(buffers, CONTEXT, {&"grid": Vector2i.ONE})
	var push := _controls(tile, Vector2(tiles) if regions else Vector2.ZERO).to_byte_array()
	_rd.draw_command_begin_label("AaaGrade", Color.WHITE)
	for view in buffers.get_view_count():
		var color := buffers.get_color_layer(view)
		var grid := buffers.get_texture_slice(CONTEXT, &"grid", view, 0, 1, 1)
		if regions:
			var swap := buffers.get_texture_slice(CONTEXT, &"swap", view, 0, 1, 1)
			var sorted := PackedInt32Array([size.x, size.y, tiles.x, tiles.y, tile]).to_byte_array()
			sorted.append_array(PackedFloat32Array([middle_grey, 0.0, 0.0]).to_byte_array())
			# Three blurs swap the textures three times, so the sorted frame starts in "swap" to end in "grid".
			_dispatch(&"grid", [_image(0, color), _image(1, swap)], sorted, tiles)
			for axis in 3:
				var from := swap if axis % 2 == 0 else grid
				var to := grid if axis % 2 == 0 else swap
				_dispatch(&"blur", [_sampled(0, _nearest, from), _image(1, to)],
					PackedInt32Array([tiles.x, tiles.y, axis, 0]).to_byte_array(), atlas)
		_dispatch(&"apply", [_image(0, color), _sampled(1, _linear, grid)], push, size)
	_rd.draw_command_end_label()


## Whether any control outside local exposure is off its rest.
func _grades() -> bool:
	return temperature != 0.0 or tint != 0.0 or contrast != 1.0 \
			or shadow_stops != 0.0 or midtone_stops != 0.0 or highlight_stops != 0.0 \
			or shadow_saturation != 1.0 or midtone_saturation != 1.0 or highlight_saturation != 1.0 \
			or shadow_tint != Color.WHITE or midtone_tint != Color.WHITE or highlight_tint != Color.WHITE


## grade_apply.glsl's push constant.
func _controls(tile: int, tiles: Vector2) -> PackedFloat32Array:
	var white := white_balance(temperature, tint)
	var controls := PackedFloat32Array()
	for row in 3:
		controls.append_array([white.x[row], white.y[row], white.z[row], [middle_grey, tile, contrast][row]])
	for zone: Array in [
		[shadow_tint, shadow_stops, shadow_saturation],
		[midtone_tint, midtone_stops, midtone_saturation],
		[highlight_tint, highlight_stops, highlight_saturation],
	]:
		var lean := _lean(zone[0])
		controls.append_array([lean.x + zone[1], lean.y + zone[1], lean.z + zone[1], zone[2]])
	controls.append_array([local_highlights, local_shadows, local_detail, local_falloff, tiles.x, tiles.y, 0.0, 0.0])
	return controls


## A tint as stops per channel, without its own brightness.
static func _lean(colour: Color) -> Vector3:
	var linear := colour.srgb_to_linear()
	var rgb := Vector3(linear.r, linear.g, linear.b).max(Vector3.ONE * 0.001)
	rgb /= rgb.dot(LUMA)
	return Vector3(log(rgb.x), log(rgb.y), log(rgb.z)) / log(2.0)


## The matrix that takes light from D65 to a white moved along the daylight curve (`warmth`) and across it (`pink`), in
## the eye's cone space (CAT02), so skin and foliage shift as they would under that light.
static func white_balance(warmth: float, pink: float) -> Basis:
	var x := 0.31271 + warmth * (0.05 if warmth > 0.0 else 0.1) * 1.0
	var y := 2.87 * x - 3.0 * x * x - 0.27509507 - pink * 0.05
	var to_cone := Basis(Vector3(0.7328, -0.7036, 0.0030), Vector3(0.4296, 1.6975, 0.0136), Vector3(-0.1624, 0.0061, 0.9834))
	var to_xyz := Basis(Vector3(0.4124, 0.2126, 0.0193), Vector3(0.3576, 0.7152, 0.1192), Vector3(0.1805, 0.0722, 0.9505))
	var from := to_cone * _xyz(0.31271, 2.87 * 0.31271 - 3.0 * 0.31271 * 0.31271 - 0.27509507)
	var to := to_cone * _xyz(x, y)
	var rgb_to_cone := to_cone * to_xyz
	return rgb_to_cone.inverse() * Basis.from_scale(to / from) * rgb_to_cone


static func _xyz(x: float, y: float) -> Vector3:
	return Vector3(x / y, 1.0, (1.0 - x - y) / y)
