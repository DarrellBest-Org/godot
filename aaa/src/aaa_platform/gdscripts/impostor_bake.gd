extends SceneTree
## Bakes an octahedral impostor of a model: pictures of it from frames x frames directions over the upper
## hemisphere, as an albedo atlas (with alpha) and a normal atlas, for the aaa_render addon's impostor.gdshader.
## Needs a renderer (not --headless):
##
##     godot --path <project> --script impostor_bake.gd -- <res:// model> <out prefix> <frames> <frame px>
##
## Writes <out prefix>_albedo.raw (linear RGBA half floats), _normal.png, _depth.png and, for a plant, _leaf.png (unprocessed: `aaa impostor` bleeds the colours,
## packs depth into the normal atlas's alpha and writes the impostor scene) and prints "BUILD IMPOSTOR {json}" with the bounding sphere the frames were shot with.
##
## Albedo comes from the renderer's unshaded debug draw (the material's colour, no light); normals from an override
## material per surface that keeps the surface's alpha cut-out (leaves) and writes the normal in the model's space.
## A surface with a ShaderMaterial (wind foliage and the like) has no BaseMaterial3D fields to read: the baker takes
## its textures, colour and cut-out from the shader's parameters by their usual names (SHADER_ALBEDO_TEXTURES and
## friends below), or the shader's own defaults for them, and draws its albedo through the same override. A parameter
## that is not there is skipped, and the cut-out only applies to a shader that cuts (_cuts_out).

const NORMAL_SHADER := """
shader_type spatial;
render_mode unshaded, cull_disabled;
// No mipmaps anywhere here: SUPERSAMPLE filters the textures instead (see _read_without_mipmaps).
uniform sampler2D albedo_texture : source_color, filter_linear;
uniform vec4 albedo_color : source_color = vec4(1.0);
uniform bool use_texture = false;
uniform sampler2D normal_texture : hint_normal, filter_linear;
uniform bool use_normal_map = false;
uniform float normal_depth = 1.0;
uniform vec3 uv_scale = vec3(1.0);
uniform vec3 uv_offset = vec3(0.0);
uniform float alpha_scissor = 0.5;
// 0: the normal in the model's space. 1: depth, how far toward the camera from the bounding sphere's centre.
// 2: the colour itself (the albedo pass, used for ShaderMaterial surfaces the renderer's plain draw cannot read).
// 3: roughness. 4: white for a leaf (a surface that cuts out), black for the rest.
uniform int mode = 0;
uniform bool leaf = false;
uniform vec3 center = vec3(0.0);
uniform float radius = 1.0;
uniform float roughness = 0.9;  // the impostor shader's own, for a ShaderMaterial, whose roughness is not read
uniform sampler2D roughness_texture : filter_linear;
uniform vec4 roughness_channel = vec4(0.0);  // all 0: no texture
void fragment() {
	vec2 uv = UV * uv_scale.xy + uv_offset.xy;
	vec4 colour = albedo_color;
	if (use_texture) {
		colour *= texture(albedo_texture, uv);
	}
	if (colour.a < alpha_scissor) {
		discard;
	}
	vec3 encoded = vec3(0.0);
	if (mode == 0) {
		// NORMAL already faces the camera on back faces (Godot flips it for cull_disabled before this runs).
		vec3 normal = NORMAL;
		if (use_normal_map) {
			// As Godot applies NORMAL_MAP (scene_forward_clustered.glsl): z rebuilt, unnormalized TBN, MikkTSpace.
			vec3 map = texture(normal_texture, uv).rgb;
			map.xy = map.xy * 2.0 - 1.0;
			map.z = sqrt(max(0.0, 1.0 - dot(map.xy, map.xy)));
			normal = normalize(mix(normal, TANGENT * map.x + BINORMAL * map.y + normal * map.z, normal_depth));
		}
		normal = normalize((INV_VIEW_MATRIX * vec4(normal, 0.0)).xyz);
		encoded = normal * 0.5 + 0.5;
	} else if (mode == 1) {
		vec3 world = (INV_VIEW_MATRIX * vec4(VERTEX, 1.0)).xyz;
		encoded = vec3(clamp(dot(world - center, INV_VIEW_MATRIX[2].xyz) / radius * 0.5 + 0.5, 0.0, 1.0));
	} else if (mode == 3) {
		float mapped = roughness_channel == vec4(0.0) ? 1.0 : dot(texture(roughness_texture, uv), roughness_channel);
		encoded = vec3(clamp(roughness * mapped, 0.0, 1.0));
	} else if (mode == 4) {
		encoded = vec3(leaf ? 1.0 : 0.0);
	}
	if (mode == 2) {
		ALBEDO = colour.rgb;
	} else {
		// The viewport stores sRGB: undo that conversion so the picture holds the encoded value itself.
		ALBEDO = mix(pow((encoded + 0.055) / 1.055, vec3(2.4)), encoded / 12.92, lessThan(encoded, vec3(0.04045)));
	}
}
"""


## Each picture is drawn this many times larger (a power of two) and averaged down, so a leaf smaller than a texel is
## its share of the texel, not a hit or a miss.
const SUPERSAMPLE := 4
const SHADER_ALBEDO_TEXTURES := ["albedo_texture", "texture_albedo", "albedo_tex", "albedo", "base_color_texture", "main_texture"]
const SHADER_NORMAL_TEXTURES := ["normal_texture", "texture_normal", "normal_tex", "normal_map", "normalmap"]
const SHADER_COLOURS := ["albedo_color", "albedo", "base_color", "color", "tint"]
const SHADER_CUTOFFS := ["alpha_scissor_threshold", "alpha_scissor", "alpha_cutoff", "cutoff", "alpha_threshold"]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 4 or not ResourceLoader.exists(args[0]):
		push_error("usage: impostor_bake.gd -- <res:// model> <out prefix> <frames> <frame px>")
		quit(1)
		return
	var frames := int(args[2])
	var frame_size := int(args[3])
	if frames < 2 or frame_size < 8:
		push_error("frames must be at least 2 and frame px at least 8")
		quit(1)
		return
	var model := _instance(load(args[0]))
	if model == null:
		push_error("%s is neither a scene nor a mesh" % args[0])
		quit(1)
		return
	RenderingServer.set_default_clear_color(Color(0.0, 0.0, 0.0, 0.0))  # clear pixels add nothing to an average
	var viewport := SubViewport.new()
	viewport.size = Vector2i.ONE * frame_size * SUPERSAMPLE
	viewport.own_world_3d = true
	viewport.transparent_bg = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(viewport)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_CLEAR_COLOR
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)
	model.transform = Transform3D.IDENTITY  # bake in the model's own space: a placed copy brings its own transform
	viewport.add_child(model)
	var meshes := model.find_children("*", "MeshInstance3D", true, false)
	if model is MeshInstance3D:
		meshes.append(model)
	var bounds := AABB()
	for i in meshes.size():
		var instance := meshes[i] as MeshInstance3D
		var box := instance.global_transform * instance.get_aabb()
		bounds = box if i == 0 else bounds.merge(box)
	var center := bounds.get_center()
	var radius := maxf(_reach(meshes, center, bounds.size.length() / 2.0), 1e-3)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = radius * 2.0
	camera.near = radius * 0.01
	camera.far = radius * 4.0
	viewport.add_child(camera)
	camera.current = true

	var surfaces := _surfaces(meshes)
	var overrides := _build_overrides(surfaces, center, radius)
	var shader_surfaces := 0
	for entry: Array in surfaces:
		if entry[2] is ShaderMaterial:
			shader_surfaces += 1
	if shader_surfaces > 0:
		print("impostor_bake: %d surfaces use a ShaderMaterial; their colour is read from the shader's parameters" % shader_surfaces)
	_read_without_mipmaps(surfaces)
	viewport.debug_draw = Viewport.DEBUG_DRAW_UNSHADED
	viewport.use_hdr_2d = true  # linear pixels: averaging sRGB ones makes a mix of light and dark too dark
	_apply(surfaces, overrides, 2, true)
	var albedo := await _atlas(viewport, camera, center, radius, frames, frame_size)
	viewport.use_hdr_2d = false
	viewport.debug_draw = Viewport.DEBUG_DRAW_DISABLED
	_apply(surfaces, overrides, 0, false)
	var normal := await _atlas(viewport, camera, center, radius, frames, frame_size)
	for material in overrides:
		material.set_shader_parameter("mode", 1)
	var depth := await _atlas(viewport, camera, center, radius, frames, frame_size)
	var leaves := surfaces.any(func(entry: Array) -> bool: return _is_leaf(entry[2]))
	var leaf: Image = null
	if leaves:
		for material in overrides:
			material.set_shader_parameter("mode", 4)
		leaf = await _atlas(viewport, camera, center, radius, frames, frame_size)
	# One roughness for the whole impostor: the mean over what four level views (a 2 x 2 atlas) show.
	for material in overrides:
		material.set_shader_parameter("mode", 3)
	var roughness := _covered_mean(await _atlas(viewport, camera, center, radius, 2, frame_size))

	var prefix := args[1]
	var pairs := [[normal, prefix + "_normal.png"], [depth, prefix + "_depth.png"]]
	if leaves:
		pairs.append([leaf, prefix + "_leaf.png"])
	# Linear half floats, which PNG cannot hold: `aaa impostor` turns them into the sRGB albedo atlas.
	var raw_path := ProjectSettings.globalize_path(prefix + "_albedo.raw")
	DirAccess.make_dir_recursive_absolute(raw_path.get_base_dir())
	var raw := FileAccess.open(raw_path, FileAccess.WRITE)
	if raw == null:
		push_error("could not write %s (%s)" % [raw_path, error_string(FileAccess.get_open_error())])
		quit(1)
		return
	raw.store_buffer(albedo.get_data())
	raw.close()
	for pair: Array in pairs:
		var path := ProjectSettings.globalize_path(pair[1])
		var error: Error = (pair[0] as Image).save_png(path)
		if error != OK:
			push_error("could not write %s (%s)" % [path, error_string(error)])
			quit(1)
			return
	var report := {
		"model": args[0],
		"frames": frames,
		"frame_size": frame_size,
		"center": [center.x, center.y, center.z],
		"radius": radius,
		"roughness": roughness,
		"aabb": [bounds.position.x, bounds.position.y, bounds.position.z, bounds.size.x, bounds.size.y, bounds.size.z],
		"meshes": meshes.size(),
		"shader_surfaces": shader_surfaces,
		"leaves": leaves,
	}
	print("BUILD IMPOSTOR " + JSON.stringify(report))
	viewport.queue_free()
	await process_frame
	quit(0)


## The farthest any vertex is from `center`: a tree's own sphere is well inside its box's, so its frames are sharper.
## `box_reach` (the box's) when a mesh gives no vertices.
func _reach(meshes: Array[Node], center: Vector3, box_reach: float) -> float:
	var reach := 0.0
	for instance: MeshInstance3D in meshes:
		for surface in instance.mesh.get_surface_count():
			var points: Variant = instance.mesh.surface_get_arrays(surface)[Mesh.ARRAY_VERTEX]
			if not points is PackedVector3Array:
				return box_reach
			for point: Vector3 in points:
				reach = maxf(reach, (instance.global_transform * point).distance_to(center))
	return minf(reach * 1.01, box_reach) if reach > 0.0 else box_reach


func _instance(resource: Resource) -> Node3D:
	if resource is PackedScene:
		return (resource as PackedScene).instantiate() as Node3D
	if resource is Mesh:
		var instance := MeshInstance3D.new()
		instance.mesh = resource
		return instance
	return null


## Hemi-octahedral: grid coordinates 0..1 to a direction with y >= 0 (impostor.gdshader's encode, inverted).
static func _direction(uv: Vector2) -> Vector3:
	var q := uv * 2.0 - Vector2.ONE
	var p := Vector2(q.x + q.y, q.x - q.y) * 0.5
	return Vector3(p.x, 1.0 - absf(p.x) - absf(p.y), p.y).normalized()


## One picture per frame into a frames x frames atlas; frame (column, row) looks from _direction(column, row).
## Averaged down with premultiplied alpha: `aaa impostor` divides it out again. Half floats from an HDR viewport (its
## pixels are linear), else bytes.
func _atlas(viewport: SubViewport, camera: Camera3D, center: Vector3, radius: float, frames: int, frame_size: int) -> Image:
	var format := Image.FORMAT_RGBAH if viewport.use_hdr_2d else Image.FORMAT_RGBA8
	var atlas := Image.create_empty(frames * frame_size, frames * frame_size, false, format)
	for row in frames:
		for column in frames:
			var direction := _direction(Vector2(column, row) / float(frames - 1))
			# The same axes as the shader's quad_axes().
			var reference := Vector3(0.0, 0.0, -1.0) if absf(direction.y) > 0.999 else Vector3.UP
			var right := reference.cross(direction).normalized()
			var up := direction.cross(right)
			camera.global_transform = Transform3D(Basis(right, up, direction), center + direction * radius * 2.0)
			await RenderingServer.frame_post_draw
			await RenderingServer.frame_post_draw
			var picture := viewport.get_texture().get_image()
			picture.convert(format)
			if format == Image.FORMAT_RGBA8:  # the only format it takes; the HDR picture's clear pixels are black already
				picture.premultiply_alpha()
			while picture.get_width() > frame_size:
				picture.shrink_x2()
			atlas.blit_rect(picture, Rect2i(Vector2i.ZERO, picture.get_size()), Vector2i(column, row) * frame_size)
	return atlas


## The mean red of a picture's covered pixels.
func _covered_mean(picture: Image) -> float:
	var total := 0.0
	var covered := 0
	for y in picture.get_height():
		for x in picture.get_width():
			var pixel := picture.get_pixel(x, y)
			if pixel.a > 0.5:
				total += pixel.r / pixel.a
				covered += 1
	return total / covered if covered > 0 else 0.9


## Every surface of every mesh with the material it has now: [instance, surface, source material].
func _surfaces(meshes: Array[Node]) -> Array:
	var found: Array = []
	for node in meshes:
		var instance := node as MeshInstance3D
		for surface in instance.mesh.get_surface_count():
			found.append([instance, surface, instance.get_active_material(surface)])
		instance.material_override = null  # it wins over surface materials; its colour is read below
	return found


## Makes the plain draw read its textures without mipmaps, as the overrides do. The importer averages a mipmap's bytes as
## they are, sRGB and with what lies between the leaves (often black): seen this small, the jacaranda's leaves read a mip
## 2 to 2.7 stops darker than the leaf itself. The samples of a supersampled texel average to the surface's own colour.
func _read_without_mipmaps(surfaces: Array) -> void:
	for entry: Array in surfaces:
		if entry[2] is BaseMaterial3D:
			var material := (entry[2] as BaseMaterial3D).duplicate() as BaseMaterial3D
			var nearest := material.texture_filter in [BaseMaterial3D.TEXTURE_FILTER_NEAREST,
					BaseMaterial3D.TEXTURE_FILTER_NEAREST_WITH_MIPMAPS, BaseMaterial3D.TEXTURE_FILTER_NEAREST_WITH_MIPMAPS_ANISOTROPIC]
			material.texture_filter = BaseMaterial3D.TEXTURE_FILTER_NEAREST if nearest else BaseMaterial3D.TEXTURE_FILTER_LINEAR
			entry[2] = material


## One override material per surface, drawn with `mode` (0 normal, 1 depth, 2 colour, 3 roughness), keeping the surface's alpha
## cut-out. A BaseMaterial3D is read field by field; a ShaderMaterial by the parameter names listed at the top.
func _build_overrides(surfaces: Array, center: Vector3, radius: float) -> Array[ShaderMaterial]:
	var shader := Shader.new()
	shader.code = NORMAL_SHADER
	var made: Array[ShaderMaterial] = []
	for entry: Array in surfaces:
		var source: Material = entry[2]
		var material := ShaderMaterial.new()
		material.shader = shader
		material.set_shader_parameter("center", center)
		material.set_shader_parameter("radius", radius)
		material.set_shader_parameter("leaf", _is_leaf(source))
		made.append(material)
		if source is BaseMaterial3D:
			var base := source as BaseMaterial3D
			material.set_shader_parameter("albedo_color", base.albedo_color)
			material.set_shader_parameter("use_texture", base.albedo_texture != null)
			material.set_shader_parameter("albedo_texture", base.albedo_texture)
			material.set_shader_parameter("uv_scale", base.uv1_scale)
			material.set_shader_parameter("uv_offset", base.uv1_offset)
			if base.uv1_triplanar:
				push_warning("%s uses triplanar UVs: the normal and depth passes sample plain UVs" % base.resource_path)
			var mapped := base.normal_enabled and base.normal_texture != null
			material.set_shader_parameter("use_normal_map", mapped)
			material.set_shader_parameter("normal_texture", base.normal_texture)
			material.set_shader_parameter("normal_depth", base.normal_scale)
			_read_roughness(base, material)
			var cut := base.transparency != BaseMaterial3D.TRANSPARENCY_DISABLED
			material.set_shader_parameter("alpha_scissor", base.alpha_scissor_threshold if cut else 0.0)
		elif source is ShaderMaterial:
			_read_shader_material(source as ShaderMaterial, material)
		else:
			material.set_shader_parameter("alpha_scissor", 0.0)
	return made


func _read_roughness(base: BaseMaterial3D, material: ShaderMaterial) -> void:
	var channels := {
		BaseMaterial3D.TEXTURE_CHANNEL_RED: Vector4(1, 0, 0, 0),
		BaseMaterial3D.TEXTURE_CHANNEL_GREEN: Vector4(0, 1, 0, 0),
		BaseMaterial3D.TEXTURE_CHANNEL_BLUE: Vector4(0, 0, 1, 0),
		BaseMaterial3D.TEXTURE_CHANNEL_ALPHA: Vector4(0, 0, 0, 1),
		BaseMaterial3D.TEXTURE_CHANNEL_GRAYSCALE: Vector4(1, 1, 1, 0) / 3.0,
	}
	var packed := base is ORMMaterial3D  # occlusion, roughness, metallic in one texture; no roughness factor
	var texture: Texture2D = base.orm_texture if packed else base.roughness_texture
	material.set_shader_parameter("roughness", 1.0 if packed and texture != null else base.roughness)
	if texture != null:
		material.set_shader_parameter("roughness_texture", texture)
		material.set_shader_parameter("roughness_channel", channels[BaseMaterial3D.TEXTURE_CHANNEL_GREEN if packed else base.roughness_texture_channel])


## Fills an override from the usual parameter names of a ShaderMaterial (a missing one is skipped, not an error).
func _read_shader_material(source: ShaderMaterial, material: ShaderMaterial) -> void:
	var albedo_texture: Texture2D = _first_param(source, SHADER_ALBEDO_TEXTURES, "texture")
	var normal_texture: Texture2D = _first_param(source, SHADER_NORMAL_TEXTURES, "texture")
	var colour: Variant = _first_param(source, SHADER_COLOURS, "colour")
	var cutoff: Variant = _first_param(source, SHADER_CUTOFFS, "number")
	material.set_shader_parameter("albedo_color", colour if colour != null else Color.WHITE)
	material.set_shader_parameter("use_texture", albedo_texture != null)
	material.set_shader_parameter("albedo_texture", albedo_texture)
	material.set_shader_parameter("use_normal_map", normal_texture != null)
	material.set_shader_parameter("normal_texture", normal_texture)
	# Only a shader that cuts its surface out is cut here: alpha in an opaque shader's texture is packed data (a
	# roughness or height map), not coverage. With no cut-off parameter of its own, cut at the usual half.
	var cut := 0.0
	if _cuts_out(source.shader):
		cut = float(cutoff) if cutoff != null else (0.5 if albedo_texture != null else 0.0)
	material.set_shader_parameter("alpha_scissor", cut)
	if albedo_texture == null:
		push_warning("%s: no albedo texture among %s: it bakes as one colour" % [source.resource_path, SHADER_ALBEDO_TEXTURES])


## The first of `names` that is a "texture", a "colour" or a "number"; else null. What the material sets wins over the
## shader's own defaults, which get_shader_parameter leaves out (it returns null for them).
func _first_param(source: ShaderMaterial, names: Array, kind: String) -> Variant:
	for defaults: bool in [false, true]:
		for name: String in names:
			var value: Variant = _default_param(source.shader, name, kind) if defaults else source.get_shader_parameter(name)
			if kind == "texture" and value is Texture2D:
				return value
			if kind == "colour" and value is Color:
				return value
			if kind == "number" and (value is float or value is int):
				return value
	return null


func _default_param(shader: Shader, name: String, kind: String) -> Variant:
	if shader == null:
		return null
	if kind == "texture":  # a sampler's default is kept by the Shader resource, not in the shader's code
		return shader.get_default_texture_parameter(name)
	return RenderingServer.shader_get_parameter_default(shader.get_rid(), name)


## Whether a shader makes parts of its surface clear: it writes ALPHA or ALPHA_SCISSOR_THRESHOLD, or discards. Read
## from its code with the includes followed and the comments left out; code under an #if counts either way.
func _cuts_out(shader: Shader) -> bool:
	if shader == null:
		return false
	var cut := RegEx.create_from_string("\\b(ALPHA|ALPHA_SCISSOR_THRESHOLD)\\s*[-+*/]?=(?!=)|\\bdiscard\\b")
	return cut.search(_shader_code(shader.code, shader.resource_path, [])) != null


func _shader_code(code: String, path: String, seen: Array) -> String:
	var plain := RegEx.create_from_string("(?s)/\\*.*?\\*/|//[^\\n]*").sub(_hide_paths(code), "", true)
	for found in RegEx.create_from_string("#include\\s+\"([^\"]+)\"").search_all(plain):
		var file := found.get_string(1).replace("\u0001", "//")
		if file.is_relative_path():
			file = path.get_base_dir().path_join(file)
		if file in seen or not ResourceLoader.exists(file):
			continue
		seen.append(file)
		var include := load(file) as ShaderInclude
		if include != null:
			plain += "\n" + _shader_code(include.code, file, seen)
	return plain


## "res://" inside an #include would read as a comment: its slashes are swapped out while comments are removed.
func _hide_paths(code: String) -> String:
	return RegEx.create_from_string("(#include\\s+\"\\w+:)//").sub(code, "$1\u0001", true)


## A surface with a cut-out: a plant's leaves, as against its wood.
func _is_leaf(material: Material) -> bool:
	if material is BaseMaterial3D:
		return (material as BaseMaterial3D).transparency != BaseMaterial3D.TRANSPARENCY_DISABLED
	return material is ShaderMaterial and _cuts_out((material as ShaderMaterial).shader)


## Leaves exported as blended (glTF's BLEND, the usual for scanned plants): drawn plainly they mix with whatever is
## behind them, bark with leaves, while the impostor cuts them out. The override cuts, so colour and normal agree.
func _blends(material: Material) -> bool:
	return material is BaseMaterial3D and (material as BaseMaterial3D).transparency in [
			BaseMaterial3D.TRANSPARENCY_ALPHA, BaseMaterial3D.TRANSPARENCY_ALPHA_DEPTH_PRE_PASS]


## Draws each surface with its override at `mode`; with `only_shader` only the surfaces the plain draw does not read
## right (a ShaderMaterial, a blended one), else all of them.
func _apply(surfaces: Array, overrides: Array[ShaderMaterial], mode: int, only_shader: bool) -> void:
	for i in surfaces.size():
		var entry: Array = surfaces[i]
		var instance: MeshInstance3D = entry[0]
		overrides[i].set_shader_parameter("mode", mode)
		if only_shader and not (entry[2] is ShaderMaterial or _blends(entry[2])):
			instance.set_surface_override_material(entry[1], entry[2] if entry[2] is Material else null)
		else:
			instance.set_surface_override_material(entry[1], overrides[i])
