@tool
class_name AaaPlanarReflection
extends Node3D
## A mirror for one flat, upward-facing plane (water, puddles on a level floor): a second camera, reflected in
## the plane, renders the scene into a texture each frame, and the receiving materials look it up at the
## world position of each fragment. Screen-space reflections only find what is already on screen and fade at
## the frame's edge; this sees windows and sky behind the player, as a real puddle does.
##
## The plane is this node's XZ plane (it must be level). Receivers are ShaderMaterials that declare
## `reflection_texture`, `reflection_view_projection`, `reflection_plane_y` and `reflection_strength`
## (surface_tile.gdshader does). Godot's Camera3D has no oblique near plane, so geometry below the plane must
## be kept out of the mirror's view through visual layers: put the receiving floor on `receiver_layer` and
## the mirror leaves that layer out.

## Receivers: materials that sample the reflection.
@export var materials: Array[ShaderMaterial] = []
## Strength set on the receivers (0 turns the planar reflection off).
@export_range(0.0, 4.0, 0.01) var strength := 1.0
## Mirror texture size as a share of the main viewport.
@export_range(0.1, 1.0, 0.05) var resolution_scale := 0.5
## Visual layer (1-20) of the receiving surfaces, which the mirror camera does not render.
@export_range(1, 20) var receiver_layer := 20

var _viewport: SubViewport
var _camera: Camera3D


func _ready() -> void:
	if Engine.is_editor_hint():
		return
	_viewport = SubViewport.new()
	_viewport.name = "Mirror"
	_viewport.use_hdr_2d = true
	_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	_viewport.msaa_3d = Viewport.MSAA_DISABLED
	_viewport.positional_shadow_atlas_size = 0
	_camera = Camera3D.new()
	_camera.cull_mask = 0xFFFFF & ~(1 << (receiver_layer - 1))
	_viewport.add_child(_camera)
	add_child(_viewport, false, Node.INTERNAL_MODE_FRONT)
	_camera.current = true
	var world := get_viewport().find_world_3d()
	if world != null and world.environment != null:
		_camera.environment = _mirror_environment(world.environment)
	for material in materials:
		material.set_shader_parameter(&"reflection_texture", _viewport.get_texture())


func _exit_tree() -> void:
	for material in materials:
		if material != null:
			material.set_shader_parameter(&"reflection_strength", 0.0)


## The scene's environment, but linear and without screen-space passes: the mirror stores scene light (HDR),
## and the main camera's tonemapper and post effects apply once, when the puddle is drawn.
func _mirror_environment(source: Environment) -> Environment:
	var environment := source.duplicate() as Environment
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	environment.tonemap_exposure = 1.0
	environment.adjustment_enabled = false
	environment.glow_enabled = false
	environment.ssr_enabled = false
	environment.ssao_enabled = false
	environment.ssil_enabled = false
	return environment


func _process(_delta: float) -> void:
	if _camera == null:
		return
	var main := get_viewport().get_camera_3d()
	if main == null:
		return
	var size := Vector2i(get_viewport().get_visible_rect().size * resolution_scale)
	if _viewport.size != size:
		_viewport.size = size
	var mirrored := mirror_transform(main.global_transform, global_position.y)
	_camera.global_transform = mirrored
	_camera.fov = main.fov
	_camera.near = main.near
	_camera.far = main.far
	_camera.keep_aspect = main.keep_aspect
	var view_projection := _camera.get_camera_projection() * Projection(mirrored.affine_inverse())
	for material in materials:
		material.set_shader_parameter(&"reflection_view_projection", view_projection)
		material.set_shader_parameter(&"reflection_plane_y", global_position.y)
		material.set_shader_parameter(&"reflection_strength", strength)


## The main camera reflected in the level plane y = plane_y, kept a proper rotation (the image comes out
## upside down, which does not matter: receivers project their own world position with this camera).
static func mirror_transform(camera: Transform3D, plane_y: float) -> Transform3D:
	var origin := camera.origin
	origin.y = 2.0 * plane_y - origin.y
	var forward := -camera.basis.z
	forward.y = -forward.y
	var up := Vector3.UP if absf(forward.normalized().y) < 0.999 else Vector3.FORWARD
	return Transform3D(Basis.looking_at(forward, up), origin)
