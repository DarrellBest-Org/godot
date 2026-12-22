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
## Angular blur of the patch's edges (degrees, one standard deviation of the light's spread): the patch is this much
## softer for every meter it travels. The sun alone is about 0.27 (nearly sharp); sky light and the glass's own
## texture make real patches look softer. 0 keeps one sharp decal.
@export_range(0.0, 30.0, 0.1) var penumbra_degrees := 2.0:
	set(value):
		penumbra_degrees = value
		_queue_rebuild()
## Strength of the wide scattered-light copy, as a share of `patch_energy`. 0 for none.
@export_range(0.0, 2.0, 0.01) var halo := 0.2:
	set(value):
		halo = value
		_queue_rebuild()
## How wide that scattered copy spreads (one standard deviation, as a share of the window's width).
@export_range(0.01, 1.0, 0.01) var halo_spread := 0.2:
	set(value):
		halo_spread = value
		_queue_rebuild()
## Energy of the coloured bounce light where the patch lands (the glass's average colour, no shadow). 0 for none.
@export_range(0.0, 16.0, 0.05) var bounce := 0.6:
	set(value):
		bounce = value
		_queue_rebuild()
## How many decals the patch is cut into along the light (1 = one, as sharp as the image).
@export_range(1, 8, 1) var layers := 5:
	set(value):
		layers = value
		_queue_rebuild()

const WORK_WIDTH := 256  # the light image is blurred at about this many texels across

var _decals: Array[Decal] = []
var _bounce_light: OmniLight3D
var _sun_node: Node3D
var _glass_surfaces := 0
var _placed := false
var _generation := 0
var _light_tint := Color.WHITE
var _centre := Vector3.ZERO  # the middle of the patch's reach, as the single decal used to be centred
var _landing := Vector3.ZERO  # where the ray through the window's middle lands
var _sigmas: PackedFloat32Array = PackedFloat32Array()  # meters, per layer, for the state report


func _ready() -> void:
	apply_glass()
	if not Engine.is_editor_hint():
		add_to_group(&"aaa_state")
		_place_patch.call_deferred()


func _queue_rebuild() -> void:
	if _placed:
		_placed = false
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
## glass's corners and middle find how far that is, and decals span those distances.
func _place_patch() -> void:
	if _in_clay_mode():
		return
	_clear_patch()
	var generation := _generation
	var light := get_node_or_null(sun) as Node3D
	var corners := apply_glass()
	if light == null or corners.is_empty():
		return
	await get_tree().physics_frame
	if generation != _generation:
		return
	var along := -light.global_basis.z.normalized()  # the direction the light travels
	var middle := (corners[0] + corners[2]) * 0.5
	var space := get_world_3d().direct_space_state
	var near := INF
	var far := -INF
	var middle_hit := {}
	for start in [middle] + Array(corners):
		var from: Vector3 = start + along * 0.3  # past the wall the glass sits in
		var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + along * reach))
		if not hit.is_empty():
			if start == middle:
				middle_hit = hit
			# Depth along the light from the middle, where the decal box is centred (a corner's own ray length
			# is off by the corner's offset along the light, up to a meter in the pool).
			var depth: float = ((hit["position"] as Vector3) - middle).dot(along)
			near = minf(near, depth)
			far = maxf(far, depth)
	if far == -INF:
		return
	# The decals' -Y is the light's direction; their X and Z span the window as seen along the light.
	var right := corners[1] - corners[0]
	var up := corners[3] - corners[0]
	var flat_right := right - along * right.dot(along)
	var flat_down := -(up - along * up.dot(along))
	var y_axis := -along
	var z_axis := flat_down.normalized()
	var x_axis := y_axis.cross(z_axis).normalized()
	var frame := Basis(x_axis, y_axis, z_axis)

	# How far each layer is from the window, and how much that blurs it.
	var count := maxi(layers, 1) if penumbra_degrees > 0.0 else 1
	var centres := PackedFloat32Array()
	var half := (far - near + 2.0) * 0.5  # one layer's half thickness (a lone layer spans everything, 1 m past each end)
	if count > 1:
		half = (far - near) / float(count - 1)
		for i in count:
			centres.append(near + half * i)
	else:
		centres.append((near + far) * 0.5)
	var spread := tan(deg_to_rad(penumbra_degrees))
	var sigmas := PackedFloat32Array()  # meters
	for centre in centres:
		sigmas.append(maxf(centre, 0.0) * spread)
	var halo_sigma := halo_spread * flat_right.length()
	var widest := halo_sigma if halo > 0.0 else 0.0
	for sigma in sigmas:
		widest = maxf(widest, sigma)
	# Margin around the window's outline so blurred light is not cut at the decal's edge.
	var margin := minf(widest * 3.5, flat_right.length() * 2.0)
	var width := flat_right.length() + 2.0 * margin
	var depth_size := flat_down.length() + 2.0 * margin

	var source := _padded_light_image(margin / flat_right.length(), margin / flat_down.length())
	_light_tint = _average_tint(source)
	var px_per_meter := float(source.get_width()) / width
	for i in count:
		var layer_image := source if sigmas[i] * px_per_meter < 0.5 else _blurred(source, sigmas[i] * px_per_meter)
		var layer := _make_decal("StainedGlassPatch" if i == 0 else "StainedGlassPatch%d" % i, layer_image,
				patch_energy * _refocus(source, layer_image, 4.0))
		layer.size = Vector3(width, half * 2.0 if count > 1 else far - near + 2.0, depth_size)
		layer.global_transform = Transform3D(frame, middle + along * centres[i])
		# Neighbouring layers are triangular windows that add to one, so the blur grades smoothly with depth.
		layer.upper_fade = 1.0
		layer.lower_fade = 1.0
	if halo > 0.0 and patch_energy > 0.0:
		var scattered_image := _blurred(source, halo_sigma * px_per_meter)
		var scattered := _make_decal("StainedGlassHalo", scattered_image,
				patch_energy * halo * _refocus(source, scattered_image, 8.0))
		scattered.size = Vector3(width, far - near + 2.0, depth_size)
		scattered.global_transform = Transform3D(frame, middle + along * (near + far) * 0.5)
	_sigmas = sigmas
	_centre = middle + along * (near + far) * 0.5
	_landing = middle_hit.get("position", Vector3.ZERO)
	if bounce > 0.0 and not middle_hit.is_empty():
		_bounce_light = OmniLight3D.new()
		_bounce_light.name = "StainedGlassBounce"
		_bounce_light.add_to_group(&"aaa_no_reference")
		_bounce_light.light_color = _light_tint
		_bounce_light.light_energy = bounce
		_bounce_light.light_specular = 0.0
		_bounce_light.shadow_enabled = false
		_bounce_light.light_bake_mode = Light3D.BAKE_DISABLED
		_bounce_light.omni_range = maxf(width, depth_size) * 1.5
		add_child(_bounce_light)
		# Just off the surface the middle of the patch lands on.
		_bounce_light.global_position = (middle_hit["position"] as Vector3) + (middle_hit["normal"] as Vector3) * 0.6
	_sun_node = light
	if not light.visibility_changed.is_connected(_follow_sun):
		light.visibility_changed.connect(_follow_sun)  # no sun, no patch
	_follow_sun()
	_placed = true


func _make_decal(decal_name: String, texture: Image, energy: float) -> Decal:
	var decal := Decal.new()
	decal.name = decal_name
	decal.add_to_group(&"aaa_no_reference")
	decal.texture_emission = ImageTexture.create_from_image(texture)
	decal.emission_energy = energy
	decal.albedo_mix = 0.0
	decal.normal_fade = 0.3  # only surfaces facing the light
	add_child(decal)
	_decals.append(decal)
	return decal


func _clear_patch() -> void:
	_generation += 1
	for decal in _decals:
		decal.queue_free()
	_decals.clear()
	if _bounce_light != null:
		_bounce_light.queue_free()
		_bounce_light = null
	_placed = false


func _follow_sun() -> void:
	var lit := _sun_node != null and _sun_node.is_visible_in_tree()
	for decal in _decals:
		decal.visible = lit
	if _bounce_light != null:
		_bounce_light.visible = lit


## The light that gets through: the image's colour times its opacity (lead lines let none through), on black, with a
## black margin round it (shares of the width and the height) for blurred light to spread into. Mipmapped.
func _padded_light_image(margin_x: float, margin_y: float) -> Image:
	var picture := image.get_image()
	if picture.is_compressed():
		picture.decompress()
	picture.convert(Image.FORMAT_RGBA8)
	var factor := float(WORK_WIDTH) / float(picture.get_width())
	if factor < 1.0:
		picture.resize(WORK_WIDTH, maxi(int(round(picture.get_height() * factor)), 1), Image.INTERPOLATE_LANCZOS)
	var pad_x := int(ceil(margin_x * picture.get_width()))
	var pad_y := int(ceil(margin_y * picture.get_height()))
	var canvas := Image.create_empty(picture.get_width() + 2 * pad_x, picture.get_height() + 2 * pad_y, false,
			Image.FORMAT_RGBA8)
	canvas.fill(Color.BLACK)
	canvas.blend_rect(picture, Rect2i(Vector2i.ZERO, picture.get_size()), Vector2i(pad_x, pad_y))
	return canvas


## Gaussian-like blur (three box passes) of an RGBA8 image, `sigma` texels, edges treated as black. Done on a
## shrunken copy when the blur is wide, so it stays cheap in script.
func _blurred(source: Image, sigma: float) -> Image:
	var shrink := maxi(int(sigma / 3.0), 1)
	var small := source.duplicate() as Image
	var w := maxi(source.get_width() / shrink, 4)
	var h := maxi(source.get_height() / shrink, 4)
	if shrink > 1:
		small.resize(w, h, Image.INTERPOLATE_LANCZOS)
	var small_sigma := sigma / float(shrink)
	var radius := maxi(int(round((sqrt(4.0 * small_sigma * small_sigma + 1.0) - 1.0) * 0.5)), 1)
	var bytes := small.get_data()
	var values := PackedFloat32Array()
	values.resize(w * h * 3)
	for i in w * h:
		# Light adds up in linear space; the decal reads the texture as sRGB, so blur the decoded values.
		values[i * 3] = pow(bytes[i * 4] / 255.0, 2.2)
		values[i * 3 + 1] = pow(bytes[i * 4 + 1] / 255.0, 2.2)
		values[i * 3 + 2] = pow(bytes[i * 4 + 2] / 255.0, 2.2)
	for _pass in 3:
		values = _box(values, w, h, radius, true)
		values = _box(values, w, h, radius, false)
	for i in w * h:
		bytes[i * 4] = clampi(int(round(pow(values[i * 3], 1.0 / 2.2) * 255.0)), 0, 255)
		bytes[i * 4 + 1] = clampi(int(round(pow(values[i * 3 + 1], 1.0 / 2.2) * 255.0)), 0, 255)
		bytes[i * 4 + 2] = clampi(int(round(pow(values[i * 3 + 2], 1.0 / 2.2) * 255.0)), 0, 255)
		bytes[i * 4 + 3] = 255
	var out := Image.create_from_data(w, h, false, Image.FORMAT_RGBA8, bytes)
	if shrink > 1:
		out.resize(source.get_width(), source.get_height(), Image.INTERPOLATE_BILINEAR)
	return out


## One box-blur pass over interleaved RGB floats, window 2 * radius + 1, zero beyond the edges.
static func _box(values: PackedFloat32Array, w: int, h: int, radius: int, horizontal: bool) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(values.size())
	var lines := h if horizontal else w
	var length := w if horizontal else h
	var step := 3 if horizontal else w * 3
	var line_step := w * 3 if horizontal else 3
	var inverse := 1.0 / float(2 * radius + 1)
	for line in lines:
		var base := line * line_step
		for channel in 3:
			var sum := 0.0
			for i in mini(radius, length - 1) + 1:
				sum += values[base + i * step + channel]
			for i in length:
				out[base + i * step + channel] = sum * inverse
				var entering := i + radius + 1
				if entering < length:
					sum += values[base + entering * step + channel]
				var leaving := i - radius
				if leaving >= 0:
					sum -= values[base + leaving * step + channel]
	return out


## Blurring spreads the same light over more ground, so a soft patch would fade away. This is the energy factor that
## keeps its brightest part about as bright as the sharp one's (the ratio of the two images' peaks, at most `limit`).
func _refocus(sharp: Image, soft: Image, limit: float) -> float:
	if soft == sharp:
		return 1.0
	return clampf(_peak(sharp) / maxf(_peak(soft), 0.001), 1.0, limit)


## The brightest part of an image once smoothed to a coarse grid (a lead line alone does not count).
func _peak(light_image: Image) -> float:
	var grid := light_image.duplicate() as Image
	grid.resize(16, 32, Image.INTERPOLATE_LANCZOS)
	var peak := 0.0
	for y in grid.get_height():
		for x in grid.get_width():
			var c := grid.get_pixel(x, y)
			peak = maxf(peak, pow(maxf(c.r, maxf(c.g, c.b)), 2.2))  # linear light
	return peak


## The glass's average colour, scaled to full brightness (the bounce light's colour).
func _average_tint(light_image: Image) -> Color:
	var tiny := light_image.duplicate() as Image
	tiny.resize(8, 16, Image.INTERPOLATE_LANCZOS)
	var total := Vector3.ZERO
	for y in tiny.get_height():
		for x in tiny.get_width():
			var c := tiny.get_pixel(x, y)
			total += Vector3(c.r, c.g, c.b)
	total /= float(tiny.get_width() * tiny.get_height())
	var peak := maxf(maxf(total.x, total.y), maxf(total.z, 0.001))
	return Color(total.x / peak, total.y / peak, total.z / peak)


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
	if _decals.is_empty():
		return {"stained_glass": {String(name): {"glass_surfaces": _glass_surfaces}}}
	var first := _decals[0]
	return {"stained_glass": {String(name): {
		"glass_surfaces": _glass_surfaces,
		"patch_position": [_centre.x, _centre.y, _centre.z],
		"patch_visible": first.visible,
		"patch_size": [first.size.x, first.size.y, first.size.z],
		"landing": [_landing.x, _landing.y, _landing.z],
		"decals": _decals.size(),
		"blur_meters": Array(_sigmas),
		"has_halo": _decals.any(func(decal: Decal) -> bool: return decal.name == &"StainedGlassHalo"),
		"bounce": _bounce_light != null,
		"bounce_visible": _bounce_light != null and _bounce_light.visible,
		"bounce_color": [_light_tint.r, _light_tint.g, _light_tint.b],
	}}}
