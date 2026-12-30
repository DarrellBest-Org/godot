@tool
class_name AaaStainedGlass
extends Node3D
## Sunlight through stained-glass windows, as light: images colour the glass, the bake's light through it, and the
## coloured sunlight it lets into the room.
##
## - Glass: every surface of the `windows` whose material name contains "glass" gets a see-through material showing
##   one of the `images` (alpha = opacity), mapped across that window's glass, and joins the lightmap bake (plain glass
##   is left out of it). Set in the editor too (a tool script), so the editor's bake sees it: Godot's lightmapper tints
##   light crossing a see-through surface by its albedo and alpha, so the bake holds the coloured bounce light.
## - Light: Godot's sun crosses see-through glass untinted, so at run time the panes stop the sun (a shadow-only copy
##   of them) and `samples` SpotLight3Ds shine through all the windows instead. They stand `distance` meters back along
##   the sun's direction, so their rays are nearly parallel, and each carries a photograph of the windows taken from
##   the light: the panes in their colours, everything opaque (lead, steel bars, wall) black, missing panes black
##   too (the sun itself still comes through those). It is ordinary light: it shades by the surface's normal and
##   material, and whatever stands in it casts a shadow.
## - Softness: rippled glass spreads the light by `scatter_degrees`. The lights are aimed across that spread, so the
##   pattern and the shadows in it blur in proportion to the distance they travel, as real light does: crisp near the
##   window, soft on a far floor. The photograph is blurred only enough to hide the steps between the lights.
## - Haze: fog ignores a light's photograph, so one more light, which no surface sees, lights the fog through the
##   window frames in the glass's mean colour.
##
## The photograph is taken once, when the scene is ready or a property changes: for a fixed sun and windows that face
## one way. Left out of clay mode (`aaa reference`) unless its clay override keeps the coloured glass. Headless runs
## draw nothing, so there the lights carry no photograph.

## RGBA images (alpha = opacity; 1 is lead, which lets no light through), used in turn along `windows`.
@export var images: Array[Texture2D] = []:
	set(value):
		images = value
		if is_inside_tree():
			apply_glass()
			_queue_rebuild()
## The windows: nodes whose mesh surfaces include their glass (material name containing "glass"), all facing one way.
@export var windows: Array[NodePath] = []
## The DirectionalLight3D whose light comes through the glass (direction, colour and energy).
@export var sun: NodePath
## Share of the sun's light a perfectly clear pane passes (glass reflects and absorbs some of it; 0.9 is clean glass).
@export_range(0.0, 1.0, 0.01) var transmission := 0.9:
	set(value):
		transmission = value
		_queue_rebuild()
## How far the glass spreads the light: one standard deviation, degrees. 0 is flat glass, whose edges soften by the
## sun's own size only; hand-made glass is about 0.5 to 2.
@export_range(0.0, 5.0, 0.05) var scatter_degrees := 0.6:
	set(value):
		scatter_degrees = value
		_queue_rebuild()
## Lights the spread is made of (1, or 7: one in the middle, six round it). Each has its own shadow map.
@export_enum("One:1", "Seven:7") var samples := 7:
	set(value):
		samples = value
		_queue_rebuild()
## How brightly the glass glows with its own colours: daylight coming through it. The interior lights its inner
## face only dimly, so without this the panes read as dark tints over the bright sky instead of lit colour.
@export_range(0.0, 16.0, 0.05) var glow := 0.15:
	set(value):
		glow = value
		if is_inside_tree():
			apply_glass()
## How far past the windows the light is followed to find where it lands (meters).
@export_range(1.0, 200.0, 0.5) var reach := 40.0
## How far back the lights stand (meters): farther is closer to the sun's parallel rays.
@export_range(20.0, 500.0, 1.0) var distance := 150.0
## Render layer the windows are moved to at run time, so that the lights' shadow maps skip them (their photograph
## already holds the bars and wall, blurred like the panes). The next layer holds the copies of the panes that stop the sun.
## Pick two that nothing else uses.
@export_range(1, 19) var window_layer := 17

const GLASS_NAME := "stained_glass"
const PHOTO_SIZE := 2048  # texels across the photograph
const ALL_LAYERS := 0xFFFFFFFF
const PHOTO_SHADER := "shader_type spatial;
render_mode unshaded, cull_disabled, fog_disabled;
uniform sampler2D glass : source_color, filter_linear_mipmap;
uniform vec3 origin;
uniform vec3 across;  // one over the width, along it
uniform float height;
varying vec3 at;
void vertex() { at = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz; }
void fragment() {
	vec4 c = texture(glass, vec2(dot(at - origin, across), (origin.y - at.y) / height));
	ALBEDO = c.rgb * (1.0 - smoothstep(0.96, 0.99, c.a));
}"

var _lights: Array[SpotLight3D] = []
var _blockers: Array[MeshInstance3D] = []
var _haze: SpotLight3D
var _sun_node: DirectionalLight3D
var _glass: Array = []  # [MeshInstance3D, surface index] of each pane surface
var _panels: Array[Dictionary] = []  # one per window: its node, image and glass rectangle's corners (world)
var _placed := false
var _generation := 0
var _landing := Vector3.ZERO
var _depth := 0.0
var _tint := Color.WHITE  # mean colour of the light the window lets through, brightest channel 1
var _passed := 0.0  # mean share of the sun's light (luminance) over the windows' glass


func _ready() -> void:
	apply_glass()
	if not Engine.is_editor_hint():
		add_to_group(&"aaa_state")
		_build.call_deferred()


func _queue_rebuild() -> void:
	if is_inside_tree() and not Engine.is_editor_hint() and _generation > 0:
		_build.call_deferred()


## Gives each window's glass surfaces its image, mapped over that glass's world rectangle, and fills `_panels`.
func apply_glass() -> void:
	_glass.clear()
	_panels.clear()
	if images.is_empty() or _in_clay_mode():
		return
	for path in windows:
		var target := get_node_or_null(path) as Node3D
		if target != null:
			_apply_to(target, images[_panels.size() % images.size()])


func _apply_to(target: Node3D, image: Texture2D) -> void:
	var low := Vector3.INF
	var high := -Vector3.INF
	var surfaces: Array = []
	for mesh_node in _meshes(target):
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
		return
	var size := high - low
	# The glass faces X or Z; world triplanar mapping samples the plane it faces (xy or zy, v flipped).
	# shortcut: X-facing glass may show the image left-right flipped (Godot's triplanar negates the X face's u)
	# and so mismatch the light; only Z-facing glass is checked (the pool's); flip uv1_scale.z when one is added.
	var across_x := size.x >= size.z
	var width := size.x if across_x else size.z
	var start := low.x if across_x else low.z
	var glass := StandardMaterial3D.new()
	glass.resource_name = GLASS_NAME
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
	_glass.append_array(surfaces)
	var right := Vector3(size.x, 0, 0) if across_x else Vector3(0, 0, size.z)
	var up := Vector3(0, size.y, 0)
	_panels.append({"node": target, "image": image,
			"corners": PackedVector3Array([low, low + right, low + right + up, low + up])})


func _meshes(target: Node3D) -> Array[MeshInstance3D]:
	var found: Array[MeshInstance3D] = []
	for node in [target] + target.find_children("*", "MeshInstance3D", true, false):
		if node is MeshInstance3D and (node as MeshInstance3D).mesh != null:
			found.append(node)
	return found


## Blocks the sun at the panes, photographs the windows from the sun's side and sets the lights up. Only the latest
## call finishes: a newer one (a property changed) makes this one stop at its next wait.
func _build() -> void:
	_generation += 1
	_placed = false  # not `ready` until the new lights stand, though the old ones shine on until then
	var generation := _generation
	var light := get_node_or_null(sun) as DirectionalLight3D
	apply_glass()
	if light == null or _panels.is_empty():
		_clear()
		return
	await get_tree().physics_frame  # colliders exist from here
	if generation != _generation:
		return
	var along := -light.global_basis.z.normalized()  # the way the light travels
	var corners := PackedVector3Array()
	for panel in _panels:
		corners.append_array(panel["corners"])
	var bounds := AABB(corners[0], Vector3.ZERO)
	for corner in corners:
		bounds = bounds.expand(corner)
	var middle := bounds.get_center()
	var from := _middle(_panels[_panels.size() / 2])
	var hit := _first_hit(from, along)
	var depth: float = from.distance_to(hit["position"]) if not hit.is_empty() else reach * 0.25

	# The lights' cone: wide enough for the windows' corners seen from `distance`, and the spread's margin.
	var radius := 0.0
	for corner in corners:
		var offset := corner - middle
		radius = maxf(radius, (offset - along * offset.dot(along)).length())
	var spread := tan(deg_to_rad(scatter_degrees)) if samples > 1 else 0.0
	# Ring radius and photograph blur whose combined variance is the spread's: 3/7 ring^2 + blur^2 = 1, blur = ring / 2.
	var ring := spread * 1.214
	var blur := maxf(spread * 0.607, tan(deg_to_rad(light.light_angular_distance * 0.25))) * depth
	if samples == 1:
		blur = maxf(tan(deg_to_rad(scatter_degrees)), tan(deg_to_rad(light.light_angular_distance * 0.25))) * depth
	var half := atan((radius + blur * 3.0) * 1.1 / (distance - radius))
	var up := Vector3.UP if absf(along.y) < 0.99 else Vector3.RIGHT
	var frame := Transform3D(Basis.looking_at(along, up), middle - along * distance)
	var photo := await _photograph(frame, half, blur)
	if generation != _generation:
		return

	_clear()
	_landing = hit.get("position", Vector3.ZERO)
	_depth = depth
	_isolate_windows()
	get_viewport().positional_shadow_atlas_16_bits = false  # a light this far back needs the depth's full precision
	var texture: ImageTexture = null
	if photo != null:
		texture = ImageTexture.create_from_image(photo)
	var colour := (light.light_color.srgb_to_linear() * _tint).linear_to_srgb()
	for i in samples:
		var offset := Vector2.ZERO if i == 0 else Vector2.from_angle(TAU * (i - 1) / 6.0 + 0.2) * ring
		var aim := (frame.basis * Vector3(offset.x, offset.y, -1.0)).normalized()
		var spot := _parallel_light("StainedGlassLight%d" % i, middle, aim, half)
		spot.light_color = colour
		# Both light types scale their energy by pi.
		spot.light_energy = light.light_energy * transmission / samples
		spot.light_projector = texture
		spot.light_volumetric_fog_energy = 0.0
		spot.shadow_caster_mask = ALL_LAYERS & ~_layer(window_layer) & ~_layer(window_layer + 1)
		_lights.append(spot)
	_haze = _parallel_light("StainedGlassHaze", middle, along, half)
	_haze.light_color = colour
	_haze.light_energy = light.light_energy * transmission * _passed
	_haze.light_volumetric_fog_energy = light.light_volumetric_fog_energy
	_haze.light_cull_mask = 0  # no surface; fog does not read the mask
	_haze.shadow_caster_mask = ALL_LAYERS & ~_layer(window_layer + 1)
	_sun_node = light
	if not light.visibility_changed.is_connected(_follow_sun):
		light.visibility_changed.connect(_follow_sun)
	_follow_sun()
	_placed = true


## A shadowed spot light `distance` meters back from `middle`, shining along `aim`: near enough parallel light.
func _parallel_light(light_name: String, middle: Vector3, aim: Vector3, half: float) -> SpotLight3D:
	var spot := SpotLight3D.new()
	spot.name = light_name
	spot.add_to_group(&"aaa_no_reference")
	spot.spot_range = distance * 4.0
	spot.spot_attenuation = 0.0  # no falloff with distance, as sunlight
	spot.spot_angle = rad_to_deg(half)
	spot.spot_angle_attenuation = 0.02  # flat to the cone's edge: the photograph is black there
	spot.light_bake_mode = Light3D.BAKE_DISABLED
	spot.shadow_enabled = true
	# Depth bias of a centimeter: the engine adds bias / 100 to a depth of (its near plane, 0.025 m) / distance.
	spot.shadow_bias = 0.01 / distance * 0.025 * 100.0
	# Godot scales this by the light's distance as if the cone were 90 degrees wide; this is 4 shadow texels.
	spot.shadow_normal_bias = 0.8 * tan(half)
	add_child(spot)
	var up := Vector3.UP if absf(aim.y) < 0.99 else Vector3.RIGHT
	spot.global_transform = Transform3D(Basis.looking_at(aim, up), middle - aim * distance)
	return spot


static func _middle(panel: Dictionary) -> Vector3:
	return (panel["corners"][0] + panel["corners"][2]) * 0.5


static func _layer(number: int) -> int:
	return 1 << (number - 1)


func _first_hit(from: Vector3, along: Vector3) -> Dictionary:
	var start := from + along * 0.3  # past the wall the glass sits in
	return get_world_3d().direct_space_state.intersect_ray(PhysicsRayQueryParameters3D.create(start, start + along * reach))


## The windows' light as seen from `frame` (a square view of half-angle `half`): panes in their colours on black,
## blurred by `blur` meters (one standard deviation), divided by the mean colour (kept in `_tint`). Null when nothing
## is drawn (headless).
func _photograph(frame: Transform3D, half: float, blur: float) -> Image:
	_tint = Color.WHITE
	_passed = 0.0
	if DisplayServer.get_name() == "headless":
		return null
	var viewport := SubViewport.new()
	viewport.size = Vector2i(PHOTO_SIZE, PHOTO_SIZE)
	viewport.own_world_3d = true
	viewport.use_hdr_2d = true  # linear light, not sRGB
	viewport.msaa_3d = Viewport.MSAA_4X
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color.BLACK
	viewport.add_child(world)
	var camera := Camera3D.new()
	camera.fov = rad_to_deg(half * 2.0)
	camera.near = distance * 0.5
	camera.far = distance * 1.5
	viewport.add_child(camera)
	var shader := Shader.new()
	shader.code = PHOTO_SHADER
	var solid := StandardMaterial3D.new()
	solid.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	solid.albedo_color = Color.BLACK
	solid.cull_mode = BaseMaterial3D.CULL_DISABLED
	var copies: Array = []
	for panel in _panels:
		var corners: PackedVector3Array = panel["corners"]
		var side := corners[1] - corners[0]
		var pane := ShaderMaterial.new()
		pane.shader = shader
		pane.set_shader_parameter(&"glass", panel["image"])
		pane.set_shader_parameter(&"origin", corners[3])
		pane.set_shader_parameter(&"across", side / side.length_squared())
		pane.set_shader_parameter(&"height", corners[3].y - corners[0].y)
		for source in _meshes(panel["node"]):
			var copy := MeshInstance3D.new()
			copy.mesh = source.mesh
			for index in source.mesh.get_surface_count():
				copy.set_surface_override_material(index, pane if [source, index] in _glass else solid)
			viewport.add_child(copy)
			copies.append([copy, source.global_transform])
	add_child(viewport)
	camera.global_transform = frame
	for entry: Array in copies:
		(entry[0] as MeshInstance3D).global_transform = entry[1]
	for _i in 3:
		await RenderingServer.frame_post_draw
	var picture := viewport.get_texture().get_image()
	viewport.queue_free()
	if picture == null or picture.is_empty():
		return null
	return _finish_photo(picture, 2.0 * distance * tan(half) / PHOTO_SIZE, blur)


## Blurs a linear picture by `blur` meters, takes its mean colour out and encodes it as the sRGB a projector reads.
func _finish_photo(picture: Image, meters_per_texel: float, blur: float) -> Image:
	picture.convert(Image.FORMAT_RGBAF)
	# Shrink to about two texels a standard deviation, three box passes there, and let the projector's filter do the rest.
	var shrink := maxi(int(blur / meters_per_texel / 2.0), 1)
	var size := maxi(PHOTO_SIZE / shrink, 64)
	if size < PHOTO_SIZE:
		picture.resize(size, size, Image.INTERPOLATE_TRILINEAR)
	var values := picture.get_data().to_float32_array()
	var sigma := blur / (meters_per_texel * PHOTO_SIZE / size)
	var width := maxi(int(round((sqrt(4.0 * sigma * sigma + 1.0) - 1.0) * 0.5)), 0)  # half-width of each of three boxes
	if width > 0:
		for _pass in 3:
			values = _box(values, size, width, true)
			values = _box(values, size, width, false)
	var total := Vector3.ZERO
	for i in size * size:
		total += Vector3(values[i * 4], values[i * 4 + 1], values[i * 4 + 2])
	var peak := maxf(maxf(total.x, total.y), maxf(total.z, 0.0001))
	_tint = Color(maxf(total.x / peak, 0.05), maxf(total.y / peak, 0.05), maxf(total.z / peak, 0.05))
	var along := (get_node(sun) as Node3D).global_basis.z.normalized()
	var covered := 0.0  # the glass's area as the light sees it
	for panel in _panels:
		var corners: PackedVector3Array = panel["corners"]
		covered += absf((corners[1] - corners[0]).cross(corners[3] - corners[0]).dot(along))
	var texel := meters_per_texel * PHOTO_SIZE / size
	_passed = clampf(peak * texel * texel / maxf(covered, 0.0001), 0.0, 1.0)
	# The tint is on the light's own colour, where the fog takes it from too; the photograph
	# is divided by it. A channel the tint holds down can then pass 1, so everything is scaled to the largest value.
	var bytes := PackedByteArray()
	bytes.resize(size * size * 4)
	var scale := 0.0
	for i in size * size:
		scale = maxf(scale, maxf(values[i * 4] / _tint.r, maxf(values[i * 4 + 1] / _tint.g, values[i * 4 + 2] / _tint.b)))
	scale = maxf(scale, 0.0001)
	for i in size * size:
		bytes[i * 4] = _encode(values[i * 4] / _tint.r / scale)
		bytes[i * 4 + 1] = _encode(values[i * 4 + 1] / _tint.g / scale)
		bytes[i * 4 + 2] = _encode(values[i * 4 + 2] / _tint.b / scale)
		bytes[i * 4 + 3] = 255
	_tint = Color(_tint.r * scale, _tint.g * scale, _tint.b * scale)
	_passed /= scale  # of this colour, for the fog
	return Image.create_from_data(size, size, false, Image.FORMAT_RGBA8, bytes)


static func _encode(v: float) -> int:
	return clampi(int(round((v * 12.92 if v <= 0.0031308 else 1.055 * pow(v, 1.0 / 2.4) - 0.055) * 255.0)), 0, 255)


## One box-blur pass over a square of interleaved RGBA floats (alpha skipped), zero beyond the edges.
static func _box(values: PackedFloat32Array, size: int, radius: int, horizontal: bool) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(values.size())
	var step := 4 if horizontal else size * 4
	var line_step := size * 4 if horizontal else 4
	var inverse := 1.0 / float(2 * radius + 1)
	for line in size:
		for channel in 3:
			var base := line * line_step + channel
			var sum := 0.0
			for i in mini(radius, size - 1) + 1:
				sum += values[base + i * step]
			for i in size:
				out[base + i * step] = sum * inverse
				if i + radius + 1 < size:
					sum += values[base + (i + radius + 1) * step]
				if i - radius >= 0:
					sum -= values[base + (i - radius) * step]
	return out


## Moves the windows to their own render layer (every camera and light still sees it by default) and lets their panes
## stop the sun: a shadow-only opaque copy of the glass.
func _isolate_windows() -> void:
	var solid := StandardMaterial3D.new()
	solid.cull_mode = BaseMaterial3D.CULL_DISABLED
	var clear := StandardMaterial3D.new()  # see-through surfaces cast no shadow: the copy's non-glass surfaces
	clear.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	clear.albedo_color = Color(1, 1, 1, 0)
	for panel in _panels:
		var target: Node3D = panel["node"]
		for node in [target] + target.find_children("*", "VisualInstance3D", true, false):
			if node is VisualInstance3D:
				(node as VisualInstance3D).layers = _layer(window_layer)
	var done: Array[MeshInstance3D] = []
	for entry: Array in _glass:
		var source: MeshInstance3D = entry[0]
		if source in done:
			continue
		done.append(source)
		var blocker := MeshInstance3D.new()
		blocker.name = "%s_sun_blocker" % source.name
		blocker.add_to_group(&"aaa_no_reference")
		blocker.mesh = source.mesh
		for index in source.mesh.get_surface_count():
			blocker.set_surface_override_material(index, solid if [source, index] in _glass else clear)
		blocker.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY
		blocker.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		blocker.layers = _layer(window_layer + 1)
		add_child(blocker)
		blocker.global_transform = source.global_transform
		_blockers.append(blocker)


func _clear() -> void:
	for node: Node in _lights + _blockers:
		node.queue_free()
	_lights.clear()
	_blockers.clear()
	if _haze != null:
		_haze.queue_free()
		_haze = null
	_placed = false


func _follow_sun() -> void:
	var lit := _sun_node != null and _sun_node.is_visible_in_tree()
	for light in _lights:
		light.visible = lit
	if _haze != null:
		_haze.visible = lit


## Clay mode (`aaa reference`'s variant, which holds a clay_override.gd node) shows the lighting alone: no coloured
## glass and no light through it, unless the clay node's `keep` lists "stained_glass". While the variant is made, clay_scene.gd
## flags the root first (its clay node arrives a frame after this node is ready); in the saved variant the clay node is
## looked up by script path, as the editor (baking it) does not run that script, so a class check would miss it there.
func _in_clay_mode() -> bool:
	if get_tree().root.has_meta(&"aaa_clay"):  # clay_scene.gd sets it before instancing, so _ready sees it
		return true
	var scene: Node = owner if owner != null else get_tree().current_scene
	if scene == null:
		return false
	return scene.find_children("*", "Node", true, false).any(func(node: Node) -> bool:
		var script := node.get_script() as Script
		return script != null and script.resource_path == "res://addons/aaa_render/clay_override.gd" \
				and not GLASS_NAME in (node.get(&"keep") as PackedStringArray))


## For the offline reference (scene_export.gd): each window's image file and glass corners, and the share of light the
## clearest pane passes.
func reference_panels() -> Dictionary:
	var panels: Array = []
	for panel in _panels:
		var corners: Array = []
		for corner: Vector3 in panel["corners"]:
			corners.append([corner.x, corner.y, corner.z])
		panels.append({"image": ProjectSettings.globalize_path((panel["image"] as Texture2D).resource_path),
				"corners": corners})
	return {"material": GLASS_NAME, "transmission": transmission, "panels": panels}


## For tests and the harness: how many glass surfaces took the image, and the light once it is set up.
func aaa_get_state() -> Dictionary:
	var state := {"windows": _panels.size(), "glass_surfaces": _glass.size(), "ready": _placed}
	if _placed:
		state.merge({
			"lights": _lights.size(),
			"lit": not _lights.is_empty() and _lights[0].visible,
			"landing": [_landing.x, _landing.y, _landing.z],
			"landing_depth": _depth,
			"scatter_degrees": scatter_degrees,
			"sun_blockers": _blockers.size(),
			"photographed": not _lights.is_empty() and _lights[0].light_projector != null,
			"tint": [_tint.r, _tint.g, _tint.b],
			"passed": _passed,
		})
	return {"stained_glass": {String(name): state}}
