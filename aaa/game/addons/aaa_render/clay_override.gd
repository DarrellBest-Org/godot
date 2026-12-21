class_name AaaClayOverride
extends Node
## Turns every surface of its parent scene to plain grey clay a frame after the scene is ready (so generated
## meshes are included), and see-through materials (glass, water) fully clear, as the offline reference draws them
## (a tinted or grimy pane is a material question, for the look comparison, not a lighting one). A clay frame shows the
## lighting alone and is compared with an offline path-traced clay render of the same view (`aaa reference`).
## `aaa reference` bakes a clay lightmap for it; in a plain run the lightmap is the game's own (real albedos).

## Linear albedo of the clay (Blender's reference uses the same).
@export var albedo := 0.5
## Materials (by resource name) that keep their own look: neither clay nor clear.
@export var keep: PackedStringArray = PackedStringArray()


## Blended (not alpha-tested) materials are see-through: clear in clay mode and in the offline reference.
static func is_see_through(material: Material) -> bool:
	if material is BaseMaterial3D:
		var transparency := (material as BaseMaterial3D).transparency
		return transparency in [BaseMaterial3D.TRANSPARENCY_ALPHA, BaseMaterial3D.TRANSPARENCY_ALPHA_DEPTH_PRE_PASS]
	if material is ShaderMaterial and (material as ShaderMaterial).shader != null:
		var code := (material as ShaderMaterial).shader.code
		return code.contains("ALPHA =") and not code.contains("ALPHA_SCISSOR_THRESHOLD")
	return false


func _ready() -> void:
	_apply.call_deferred()


func _apply() -> void:
	var clay := StandardMaterial3D.new()
	clay.albedo_color = Color(albedo, albedo, albedo).linear_to_srgb()
	clay.roughness = 0.8
	clay.cull_mode = BaseMaterial3D.CULL_DISABLED
	# Fully clear: lets all light through in the bake (the lightmapper reads albedo alpha) and draws nothing.
	var clear := StandardMaterial3D.new()
	clear.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	clear.albedo_color = Color(1, 1, 1, 0)
	clear.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	# The offline reference leaves instanced scatter out (scene_export.gd), so the clay frame does too.
	for scatter: MultiMeshInstance3D in get_parent().find_children("*", "MultiMeshInstance3D", true, false):
		scatter.visible = false
	for geometry: GeometryInstance3D in get_parent().find_children("*", "GeometryInstance3D", true, false):
		var mesh_instance := geometry as MeshInstance3D
		if mesh_instance == null or mesh_instance.mesh == null:
			geometry.material_override = clay
			continue
		for surface in mesh_instance.mesh.get_surface_count():
			var material := mesh_instance.get_active_material(surface)
			if material != null and material.resource_name in keep:
				continue
			mesh_instance.set_surface_override_material(surface, clear if is_see_through(material) else clay)
	# Fog, screen-space shafts, glow, colour grading and the vignette are not in the offline reference; decals
	# are surface detail.
	for world: WorldEnvironment in get_parent().find_children("*", "WorldEnvironment", true, false):
		world.compositor = null
		if world.environment != null:
			world.environment = world.environment.duplicate()
			world.environment.volumetric_fog_enabled = false
			world.environment.glow_enabled = false
			world.environment.adjustment_enabled = false
	for layer: CanvasLayer in get_parent().find_children("*", "CanvasLayer", true, false):
		layer.visible = false
	for decal: Decal in get_parent().find_children("*", "Decal", true, false):
		decal.visible = false
