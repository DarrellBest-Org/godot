@tool
class_name AaaStainedGlass
extends Node3D
## One stained-glass image drives three things (Afterlight): the colour of a window's glass, the light a lightmap
## bake passes through it, and the coloured patch the sun throws through it onto the room.
##
## - Glass: every surface of `window` whose material name contains "glass" gets a see-through material showing
##   `image` (alpha = opacity), mapped across the glass's own extent, and joins the lightmap bake (plain glass is
##   left out of it). Set in the editor too (a tool script), so the editor's bake sees it: Godot's lightmapper tints
##   light crossing a see-through surface by its albedo and alpha. In the pool this mostly dims the sky light that
##   window lets in (about 6 of 255 levels on the basin wall below it); the colour shows in the patch, not the bake.
## - Floor pattern: at run time a Decal projects `image` along `sun`'s direction from the window onto whatever the
##   light falls on, as emitted colour (a DirectionalLight3D cannot carry a projector texture, and its real-time
##   light passes see-through glass untinted). Limits: it is placed once, a physics frame after the scene is ready,
##   so it does not follow a sun that moves later; it is not shadowed (the window's mullions and anything between
##   the window and the floor do not cut it); it hides while the sun is hidden. Fine for a fixed sun, as in the pool.
##
## The image's alpha is opacity: lead lines 1, glass about 0.86 (`aaa glass` makes one). Left out of clay mode
## (`aaa reference`), whose clear glass and grey surfaces must show the lighting alone.

## The RGBA image (alpha = opacity).
@export var image: Texture2D:
	set(value):
		image = value
		if is_inside_tree():
			apply_glass()
## The window: a node whose mesh surfaces include its glass (material name containing "glass").
@export var window: NodePath
## The light whose direction projects the floor pattern.
@export var sun: NodePath
## Strength of the projected patch's colour (Decal emission energy).
@export_range(0.0, 16.0, 0.05) var patch_energy := 1.2
## How brightly the glass glows with its own colours: daylight coming through it. The interior lights its inner
## face only dimly, so without this the panes read as dark tints over the bright sky instead of lit colour.
@export_range(0.0, 16.0, 0.05) var glow := 0.8
## How far past the window the patch may reach (meters along the light).
@export_range(1.0, 200.0, 0.5) var reach := 40.0

var _decal: Decal
var _glass_surfaces := 0


func _ready() -> void:
	apply_glass()
	if not Engine.is_editor_hint():
		add_to_group(&"aaa_state")
		_place_patch.call_deferred()


## Gives the window's glass surfaces the image, mapped over the glass's world rectangle. Returns the rectangle's
## corners (world, glass plane: bottom-left, bottom-right, top-right, top-left), or [] when there is no glass.
func apply_glass() -> PackedVector3Array:
	var target := get_node_or_null(window) as Node3D
	if target == null or image == null or _in_clay_mode():
		return PackedVector3Array()
	var surfaces: Array = []  # [MeshInstance3D, surface index]
	var low := Vector3.INF
	var high := -Vector3.INF
	for node in [target] + target.find_children("*", "MeshInstance3D", true, false):
		var mesh_node := node as MeshInstance3D
		if mesh_node == null or mesh_node.mesh == null:
			continue
		for index in mesh_node.mesh.get_surface_count():
			var material := mesh_node.mesh.surface_get_material(index)
			if material == null or not material.resource_name.to_lower().contains("glass"):
				continue
			surfaces.append([mesh_node, index])
			var vertices: PackedVector3Array = mesh_node.mesh.surface_get_arrays(index)[Mesh.ARRAY_VERTEX]
			for vertex in vertices:
				var world := mesh_node.global_transform * vertex
				low = low.min(world)
				high = high.max(world)
	if surfaces.is_empty():
		return PackedVector3Array()
	var size := high - low
	# The glass faces X or Z; world triplanar mapping samples the plane it faces (xy or zy, v flipped).
	# shortcut: X-facing glass may show the image left-right flipped (Godot's triplanar negates the X face's u)
	# and so mismatch the patch; only Z-facing glass is checked (the pool's); flip uv1_scale.z when one is added.
	var across_x := size.x >= size.z
	var width := size.x if across_x else size.z
	var start := low.x if across_x else low.z
	var glass := StandardMaterial3D.new()
	glass.resource_name = "stained_glass"
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	glass.albedo_texture = image
	glass.roughness = 0.15
	glass.emission_enabled = true
	glass.emission_texture = image
	glass.emission_energy_multiplier = glow
	glass.cull_mode = BaseMaterial3D.CULL_DISABLED
	glass.uv1_triplanar = true
	glass.uv1_world_triplanar = true
	glass.uv1_triplanar_sharpness = 8.0
	glass.uv1_scale = Vector3(1.0 / width, 1.0 / size.y, 1.0 / width)
	glass.uv1_offset = Vector3(-start / width, -high.y / size.y, -start / width)
	for entry: Array in surfaces:
		(entry[0] as MeshInstance3D).set_surface_override_material(entry[1], glass)
		# Plain glass is left out of the bake (the kit sets it GI_MODE_DISABLED); this pane joins it so the
		# lightmapper's rays crossing it take its colour.
		(entry[0] as MeshInstance3D).gi_mode = GeometryInstance3D.GI_MODE_STATIC
	_glass_surfaces = surfaces.size()
	if across_x:
		return PackedVector3Array([Vector3(low.x, low.y, low.z), Vector3(high.x, low.y, low.z),
				Vector3(high.x, high.y, low.z), Vector3(low.x, high.y, low.z)])
	return PackedVector3Array([Vector3(low.x, low.y, low.z), Vector3(low.x, low.y, high.z),
			Vector3(low.x, high.y, high.z), Vector3(low.x, high.y, low.z)])


## Projects the image along the sun from the window onto the first surfaces the light reaches: rays through the
## glass's corners and middle find how far that is, and a Decal spans those distances.
func _place_patch() -> void:
	if _in_clay_mode():
		return
	var light := get_node_or_null(sun) as Node3D
	var corners := apply_glass()
	if light == null or corners.is_empty():
		return
	await get_tree().physics_frame
	var along := -light.global_basis.z.normalized()  # the direction the light travels
	var middle := (corners[0] + corners[2]) * 0.5
	var space := get_world_3d().direct_space_state
	var near := INF
	var far := -INF
	for start in [middle] + Array(corners):
		var from: Vector3 = start + along * 0.3  # past the wall the glass sits in
		var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + along * reach))
		if not hit.is_empty():
			# Depth along the light from the middle, where the decal box is centred (a corner's own ray length
			# is off by the corner's offset along the light, up to a meter in the pool).
			var depth: float = ((hit["position"] as Vector3) - middle).dot(along)
			near = minf(near, depth)
			far = maxf(far, depth)
	if far == -INF:
		return
	# The decal's -Y is the light's direction; its X and Z span the window as seen along the light.
	var right := corners[1] - corners[0]
	var up := corners[3] - corners[0]
	var flat_right := right - along * right.dot(along)
	var flat_down := -(up - along * up.dot(along))
	var y_axis := -along
	var z_axis := flat_down.normalized()
	var x_axis := y_axis.cross(z_axis).normalized()
	_decal = Decal.new()
	_decal.name = "StainedGlassPatch"
	_decal.add_to_group(&"aaa_no_reference")
	_decal.texture_emission = image
	_decal.emission_energy = patch_energy
	_decal.albedo_mix = 0.0
	_decal.normal_fade = 0.3  # only surfaces facing the light
	_decal.size = Vector3(flat_right.length(), far - near + 2.0, flat_down.length())  # 1 m past each end, beyond the fades
	add_child(_decal)
	_decal.visible = light.is_visible_in_tree()
	light.visibility_changed.connect(func() -> void: _decal.visible = light.is_visible_in_tree())  # no sun, no patch
	_decal.global_transform = Transform3D(Basis(x_axis, y_axis, z_axis), middle + along * (near + far) * 0.5)


## Clay mode (`aaa reference`'s variant, which holds a clay_override.gd node) shows the lighting alone: no coloured
## glass, no pane in the bake and no patch. While the variant is made, clay_scene.gd flags the root first (its
## clay node arrives a frame after this node is ready); in the saved variant the clay node is looked up by script
## path, as the editor (baking it) does not run that script, so a class check would miss it there.
func _in_clay_mode() -> bool:
	if get_tree().root.has_meta(&"aaa_clay"):  # clay_scene.gd sets it before instancing, so _ready sees it
		return true
	var scene: Node = owner if owner != null else get_tree().current_scene
	if scene == null:
		return false
	return scene.find_children("*", "Node", true, false).any(func(node: Node) -> bool:
		var script := node.get_script() as Script
		return script != null and script.resource_path == "res://addons/aaa_render/clay_override.gd")


## For tests and the harness: how many glass surfaces took the image, and where the patch went once placed.
func aaa_get_state() -> Dictionary:
	if _decal == null:
		return {"stained_glass": {String(name): {"glass_surfaces": _glass_surfaces}}}
	return {"stained_glass": {String(name): {
		"glass_surfaces": _glass_surfaces,
		"patch_position": [_decal.global_position.x, _decal.global_position.y, _decal.global_position.z],
		"patch_visible": _decal.visible,
		"patch_size": [_decal.size.x, _decal.size.y, _decal.size.z],
	}}}
