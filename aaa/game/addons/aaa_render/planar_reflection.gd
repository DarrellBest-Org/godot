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
## (surface_tile.gdshader does).
##
## Geometry below the plane must not hide the reflection. On the fork's engine (aaa/4.7) the mirror camera clips
## at the plane itself (Camera3D.oblique_near_plane_enabled), so the mirror can sit on a floor with anything
## beneath it. On a stock Godot there is no oblique near plane: put the receiving floor on `receiver_layer` and
## the mirror leaves that layer out.

## Receivers: materials that sample the reflection. Each material belongs to one mirror (the first to claim
## it); a second mirror naming it reports an error and leaves it alone.
@export var materials: Array[ShaderMaterial] = []
## Strength set on this mirror's receivers (0 turns the planar reflection off).
@export_range(0.0, 4.0, 0.01) var strength := 1.0
## Mirror texture size as a share of the main viewport.
@export_range(0.1, 1.0, 0.05) var resolution_scale := 0.5
## Visual layer (1-20) of the receiving surfaces, which the mirror camera does not render.
@export_range(1, 20) var receiver_layer := 20
## Use the engine's oblique near plane when it has one (the fork's engine). Off keeps the layer method.
@export var use_oblique := true
## How far above the mirror plane the clip sits, so a floor lying exactly on the plane stays out of its own image.
@export_range(0.0, 0.1, 0.001, "suffix:m") var clip_bias := 0.005
## The mirror only works with the engine's oblique near plane (its camera sits under geometry that would hide the
## reflection, and no layer separates that geometry). On a stock Godot it then stays off and claims nothing: the
## receivers keep their probe reflections, and a warning says why.
@export var needs_oblique := false
## Size of the reflecting area (X, Z) around this node. The mirror renders only while it is on screen.
@export var extent := Vector2(16.0, 6.0)
## Layers the mirror shows (the receiving layer is still left out when there is no oblique near plane). Leave out
## what belongs to the player's own view: a first-person tool, a body that only casts a shadow.
@export_flags_3d_render var mirror_layers := 0xFFFFF
## Farthest the mirror draws (0: as far as the main camera). A second render of a large world is what this costs, and
## a puddle rarely shows more than the buildings across the street.
@export_range(0.0, 4000.0, 1.0, "or_greater", "suffix:m") var far_limit := 0.0

## What a scene changes in its environment as time passes, and the mirror must show too.
const FOLLOWED: Array[StringName] = [
	&"background_mode", &"background_color", &"background_energy_multiplier", &"background_intensity", &"sky",
	&"sky_rotation", &"ambient_light_source", &"ambient_light_color", &"ambient_light_energy",
	&"ambient_light_sky_contribution", &"reflected_light_source", &"fog_enabled", &"fog_mode", &"fog_light_color",
	&"fog_light_energy", &"fog_sun_scatter", &"fog_density", &"fog_aerial_perspective", &"fog_sky_affect",
	&"fog_height", &"fog_height_density", &"fog_depth_curve", &"fog_depth_begin", &"fog_depth_end",
]

## Which mirror owns each receiving material: a material can hold only one mirror's image and matrix.
static var _owners: Dictionary[ShaderMaterial, AaaPlanarReflection] = {}

var _viewport: SubViewport
var _camera: Camera3D
var _receivers: Array[ShaderMaterial] = []
var _source: Environment


## Built on first entering the tree, and the receivers claimed on every entry, so a mirror that is moved or
## re-added keeps working (_exit_tree releases them; _ready would not run again).
func _enter_tree() -> void:
	if Engine.is_editor_hint():
		return
	if needs_oblique and not _oblique():
		push_warning("AaaPlanarReflection %s needs the fork engine's oblique near plane (Camera3D.oblique_near_plane_enabled); off on this engine" % get_path())
		return
	if _viewport == null:
		_viewport = SubViewport.new()
		_viewport.name = "Mirror"
		_viewport.use_hdr_2d = true
		_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		_viewport.msaa_3d = Viewport.MSAA_DISABLED
		_viewport.positional_shadow_atlas_size = 0
		_camera = Camera3D.new()
		_viewport.add_child(_camera)
		add_child(_viewport, false, Node.INTERNAL_MODE_FRONT)
		_camera.current = true
	_camera.cull_mask = mirror_layers
	if not _oblique():
		_camera.cull_mask &= ~(1 << (receiver_layer - 1))
	_follow_environment()
	# Attributes of its own too, all neutral: the scene's auto exposure and depth of field belong to the main camera,
	# and applied here as well they would expose the reflection twice.
	_camera.attributes = CameraAttributesPractical.new()
	# An empty compositor of its own: a camera's compositor wins over the world's, so the scene's compositor
	# effects (sun shafts, auto exposure, lens grain) run once, on the main frame, not again on the reflection.
	_camera.compositor = Compositor.new()
	_claim()


## Whether this engine can clip a camera at an arbitrary plane (the fork's aaa/4.7 engine can, stock Godot cannot).
static func engine_has_oblique() -> bool:
	return ClassDB.class_has_method(&"Camera3D", &"set_oblique_near_plane")


## Whether the mirror camera clips at the plane (the engine supports it and `use_oblique` is on).
func _oblique() -> bool:
	return use_oblique and engine_has_oblique()


## How many receiving materials this mirror holds now.
func receiver_count() -> int:
	return _receivers.size()


func _claim() -> void:
	for material in materials:
		if material == null or material in _receivers:
			continue
		if _owners.has(material) and is_instance_valid(_owners[material]) and _owners[material] != self:
			push_error("AaaPlanarReflection %s: material %s already belongs to mirror %s; skipped" % [
				get_path(), material.resource_path, _owners[material].get_path()])
			continue
		_owners[material] = self
		_receivers.append(material)
		material.set_shader_parameter(&"reflection_texture", _viewport.get_texture())


func _exit_tree() -> void:
	for material in _receivers:
		material.set_shader_parameter(&"reflection_strength", 0.0)
		if _owners.get(material) == self:
			_owners.erase(material)
	_receivers.clear()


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
	environment.sdfgi_enabled = false
	environment.volumetric_fog_enabled = false
	return environment


## Keeps the mirror's light and fog with the scene's (a day going by, weather coming in): the copy is made once for each
## environment the world gets (a WorldEnvironment further down the scene enters after the mirror, and a game may swap
## it), so what changes in the original afterwards is carried over here. Writes only what differs.
func _follow_environment() -> void:
	var world := get_viewport().find_world_3d()
	var source: Environment = world.environment if world != null else null
	if source != _source:
		_source = source
		_camera.environment = _mirror_environment(source) if source != null else null
	if _source == null:
		return
	var target := _camera.environment
	for property: StringName in FOLLOWED:
		var value: Variant = _source.get(property)
		if target.get(property) != value:
			target.set(property, value)


func _process(_delta: float) -> void:
	if _camera == null:
		return
	var main := get_viewport().get_camera_3d()
	var wanted := SubViewport.UPDATE_ALWAYS
	if main == null or _receivers.is_empty() or not seen_by(main):
		wanted = SubViewport.UPDATE_DISABLED
	if _viewport.render_target_update_mode != wanted:
		_viewport.render_target_update_mode = wanted
	if wanted == SubViewport.UPDATE_DISABLED:
		return
	_follow_environment()
	var size := Vector2i(get_viewport().get_visible_rect().size * resolution_scale)
	if _viewport.size != size:
		_viewport.size = size
	var mirrored := mirror_transform(main.global_transform, global_position.y)
	_camera.global_transform = mirrored
	_camera.fov = main.fov
	_camera.near = main.near
	_camera.far = minf(main.far, far_limit) if far_limit > 0.0 else main.far
	_camera.keep_aspect = main.keep_aspect
	if _oblique():
		_camera.set(&"oblique_near_plane_enabled", true)
		_camera.set(&"oblique_plane", Plane(Vector3.UP, global_position.y + clip_bias))
	var view_projection := _camera.get_camera_projection() * Projection(mirrored.affine_inverse())
	for material in _receivers:
		material.set_shader_parameter(&"reflection_view_projection", view_projection)
		material.set_shader_parameter(&"reflection_plane_y", global_position.y)
		material.set_shader_parameter(&"reflection_strength", strength)


## Whether any part of the reflecting area is inside the camera's frustum. (A VisibleOnScreenNotifier3D would
## count the mirror's own camera, which always sees the plane.)
func seen_by(camera: Camera3D) -> bool:
	var corners: Array[Vector3] = []
	for x: float in [-0.5, 0.5]:
		for z: float in [-0.5, 0.5]:
			corners.append(global_transform * Vector3(x * extent.x, 0.0, z * extent.y))
	for plane in camera.get_frustum():
		var all_outside := true
		for corner in corners:
			if not plane.is_point_over(corner):
				all_outside = false
				break
		if all_outside:
			return false
	return true


## The main camera reflected in the level plane y = plane_y, kept a proper rotation (the image comes out
## upside down, which does not matter: receivers project their own world position with this camera).
static func mirror_transform(camera: Transform3D, plane_y: float) -> Transform3D:
	var origin := camera.origin
	origin.y = 2.0 * plane_y - origin.y
	var forward := -camera.basis.z
	forward.y = -forward.y
	var up := Vector3.UP if absf(forward.normalized().y) < 0.999 else Vector3.FORWARD
	return Transform3D(Basis.looking_at(forward, up), origin)
