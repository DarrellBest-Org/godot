extends Node3D
## The shimmer test floor (build_shimmer.gd). Two jobs: it turns each view a hair as `aaa stability --dolly` creeps
## it forward, like a player who never stands quite still, and it exposes the settings that decide how much the floor
## and the debris shimmer, so the harness's `set` op can compare them inside one run.

## Degrees each view turns per metre it has moved from where it stood. A function of the distance and not of time, so
## every run sees the same frames: 2 mm a frame turns it 0.01 degrees, a twentieth of a pixel at 640x360.
const YAW_PER_METRE := 5.0

## Strength of the analytic filter (surface_filter.gdshaderinc) in the tile and the debris: 1 as shipped, 0 as it was
## before the filter.
@export_range(0.0, 1.0, 0.01) var surface_filter := 1.0:
	set(value):
		surface_filter = value
		if is_inside_tree():
			_filter_materials()
## Viewport.AnisotropicFiltering: 2 is 4x, 4 is 16x. -1 keeps the project's setting.
@export_range(-1, 4) var anisotropy := -1:
	set(value):
		anisotropy = value
		if value >= 0 and is_inside_tree():
			get_viewport().anisotropic_filtering_level = value as Viewport.AnisotropicFiltering
@export_range(-2.0, 2.0, 0.01) var mipmap_bias := 0.0:
	set(value):
		mipmap_bias = value
		if is_inside_tree():
			get_viewport().texture_mipmap_bias = value
## Viewport.MSAA: 0 off, 1 is 2x, 2 is 4x. -1 keeps the quality preset's.
@export_range(-1, 3) var msaa := -1:
	set(value):
		msaa = value
		if value >= 0 and is_inside_tree():
			get_viewport().msaa_3d = value as Viewport.MSAA
## The engine's own specular filter (rendering/anti_aliasing/screen_space_roughness_limiter): x amount, y limit.
## Godot's defaults are 0.25 and 0.18; an amount of 0 turns it off.
@export var roughness_limiter := Vector2(0.25, 0.18):
	set(value):
		roughness_limiter = value
		RenderingServer.screen_space_roughness_limiter_set_active(value.x > 0.0, value.x, value.y)

var _homes: Dictionary[Camera3D, Transform3D] = {}


func _ready() -> void:
	for view: Camera3D in get_tree().get_nodes_in_group(&"aaa_view"):
		_homes[view] = view.global_transform
	_filter_materials()


func _process(_delta: float) -> void:
	for view in _homes:
		var home := _homes[view]
		var moved := view.global_position.distance_to(home.origin)
		view.global_basis = Basis(Vector3.UP, deg_to_rad(YAW_PER_METRE * moved)) * home.basis


## Every ShaderMaterial in the scene that has the filter.
func _filter_materials() -> void:
	var seen: Dictionary[Material, bool] = {}
	for node in find_children("*", "GeometryInstance3D", true, false):
		var used: Array[Material] = [(node as GeometryInstance3D).material_override]
		var mesh: Mesh = node.get(&"mesh")
		if node is MultiMeshInstance3D and (node as MultiMeshInstance3D).multimesh != null:
			mesh = (node as MultiMeshInstance3D).multimesh.mesh
		if mesh != null:
			for surface in mesh.get_surface_count():
				used.append(mesh.surface_get_material(surface))
		for material in used:
			if material is ShaderMaterial and not seen.has(material):
				seen[material] = true
				(material as ShaderMaterial).set_shader_parameter(&"surface_filter_set", surface_filter)
