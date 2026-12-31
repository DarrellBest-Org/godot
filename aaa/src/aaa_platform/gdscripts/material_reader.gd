extends RefCounted
## What a ShaderMaterial says about its surface, read from its parameters by their usual names: it has no BaseMaterial3D
## fields. Shared by the bakers that turn materials into textures (impostor_bake.gd, hlod_tool.gd).

const ResourcePaths := preload("resource_paths.gd")

const ALBEDO_TEXTURES := ["albedo_texture", "texture_albedo", "albedo_tex", "albedo", "base_color_texture", "main_texture"]
const NORMAL_TEXTURES := ["normal_texture", "texture_normal", "normal_tex", "normal_map", "normalmap"]
const COLOURS := ["albedo_color", "albedo", "base_color", "color", "tint"]
const CUTOFFS := ["alpha_scissor_threshold", "alpha_scissor", "alpha_cutoff", "cutoff", "alpha_threshold"]


## The first of `names` that is a "texture", a "colour" or a "number"; else null. What the material sets wins over the
## shader's own defaults, which get_shader_parameter leaves out (it returns null for them).
static func first_param(source: ShaderMaterial, names: Array, kind: String) -> Variant:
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


static func _default_param(shader: Shader, name: String, kind: String) -> Variant:
	if shader == null:
		return null
	if kind == "texture":  # a sampler's default is kept by the Shader resource, not in the shader's code
		return shader.get_default_texture_parameter(name)
	return RenderingServer.shader_get_parameter_default(shader.get_rid(), name)


## Whether a shader makes parts of its surface clear: it writes ALPHA or ALPHA_SCISSOR_THRESHOLD, or discards. Read
## from its code with the includes followed and the comments left out; code under an #if counts either way.
static func cuts_out(shader: Shader) -> bool:
	if shader == null:
		return false
	var cut := RegEx.create_from_string("\\b(ALPHA|ALPHA_SCISSOR_THRESHOLD)\\s*[-+*/]?=(?!=)|\\bdiscard\\b")
	return cut.search(_shader_code(shader.code, shader.resource_path, [])) != null


## Every file a shader's code includes, to the end, as res:// paths.
static func includes(shader: Shader) -> Array:
	var seen := []
	if shader != null:
		_shader_code(shader.code, shader.resource_path, seen)
	return seen


static func _shader_code(code: String, path: String, seen: Array) -> String:
	var plain := RegEx.create_from_string("(?s)/\\*.*?\\*/|//[^\\n]*").sub(_hide_paths(code), "", true)
	for found in RegEx.create_from_string("#include\\s+\"([^\"]+)\"").search_all(plain):
		var file := found.get_string(1).replace("\u0001", "//")
		if file.is_relative_path():
			file = path.get_base_dir().path_join(file)
		file = ResourcePaths.of_dependency(file).simplify_path()
		if file in seen or not ResourceLoader.exists(file):
			continue
		seen.append(file)
		var include := load(file) as ShaderInclude
		if include != null:
			plain += "\n" + _shader_code(include.code, file, seen)
	return plain


## "res://" inside an #include would read as a comment: its slashes are swapped out while comments are removed.
static func _hide_paths(code: String) -> String:
	return RegEx.create_from_string("(#include\\s+\"\\w+:)//").sub(code, "$1\u0001", true)
