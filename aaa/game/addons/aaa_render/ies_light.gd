@tool
class_name AaaIesLight
extends Node
## Applies an IES photometric projector made by `aaa ies` to a SpotLight3D or OmniLight3D, reading the projector PNG,
## spot angle and peak candela from the JSON sidecar written beside the image.
##
## Put this node as a child of the light (or point `light` at one). Godot's Forward+ renderer only computes a light's
## projector transform when shadows are active, so `apply()` enables `shadow_enabled` on the target light. On a
## SpotLight3D it sets `spot_angle_attenuation` near zero (`SPOT_ANGLE_ATTENUATION`) so the IES texture owns the
## angular distribution instead of Godot's cosine cone fade.

## Near-zero cone edge fade: Godot evaluates `1 - pow(spot_rim, 1 / spot_angle_attenuation)`, so 0.001 keeps the cone
## flat at 1.0 out to ~99% of `spot_angle` while avoiding division by zero.
const SPOT_ANGLE_ATTENUATION := 0.001

## Path to the JSON sidecar written beside the projector PNG by `aaa ies` (res:// or absolute path).
@export_file("*.json") var profile_path := "":
	set(value):
		profile_path = value
		if is_inside_tree():
			apply()
## Target SpotLight3D or OmniLight3D. Leave empty to drive this node's parent.
@export var light: NodePath:
	set(value):
		light = value
		if is_inside_tree():
			apply()
## Multiplier from peak candela to Godot's light energy (or luminous intensity scale when physical light units are on).
@export_range(0.00001, 100.0, 0.00001, "exp") var energy_scale := 1.0:
	set(value):
		energy_scale = value
		if is_inside_tree():
			apply()
## Sets inverse-square distance attenuation (`2.0`) on the light so floor illumination matches candela / d^2.
@export var use_inverse_square := true:
	set(value):
		use_inverse_square = value
		if is_inside_tree():
			apply()

var _applied := false
var _profile: Dictionary = {}
var _texture: Texture2D
var _texture_path := ""


func _ready() -> void:
	if not Engine.is_editor_hint():
		add_to_group(&"aaa_state")
	if not profile_path.is_empty():
		apply()


## Loads `profile_path` and configures the target light's projector, angle, attenuation and energy.
func apply() -> bool:
	_applied = false
	_profile = {}
	var target := _target_light()
	if target == null or profile_path.is_empty():
		update_configuration_warnings()
		return false
	var text := FileAccess.get_file_as_string(profile_path)
	if text.is_empty():
		push_error("AaaIesLight: cannot read IES JSON at %s" % profile_path)
		update_configuration_warnings()
		return false
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		push_error("AaaIesLight: invalid JSON in %s" % profile_path)
		update_configuration_warnings()
		return false
	var data: Dictionary = parsed
	var kind := String(data.get("kind", ""))
	var image_name := String(data.get("image", ""))
	var peak_cd := float(data.get("peak_candela", 0.0))
	if image_name.is_empty() or peak_cd <= 0.0:
		push_error("AaaIesLight: missing image or positive peak_candela in %s" % profile_path)
		return false
	if kind == "spot" and not (target is SpotLight3D):
		push_error("AaaIesLight: spot profile %s requires a SpotLight3D, got %s" % [profile_path, target.get_class()])
		update_configuration_warnings()
		return false
	if kind == "omni" and not (target is OmniLight3D):
		push_error("AaaIesLight: omni profile %s requires an OmniLight3D, got %s" % [profile_path, target.get_class()])
		update_configuration_warnings()
		return false

	var image_path := profile_path.get_base_dir().path_join(image_name)
	if image_path != _texture_path or _texture == null:
		var loaded := _load_texture(image_path)
		if loaded == null:
			push_error("AaaIesLight: cannot load projector texture at %s" % image_path)
			return false
		# Clear light_projector before dropping our reference to the previous texture: Light3D::set_projector
		# releases its old Ref before unregistering the old RID from the decal atlas.
		target.light_projector = null
		_texture = loaded
		_texture_path = image_path

	target.shadow_enabled = true
	if target.light_projector != _texture:
		target.light_projector = _texture
	var physical := bool(ProjectSettings.get_setting("rendering/lights_and_shadows/use_physical_light_units", false))
	if target is SpotLight3D:
		var spot := target as SpotLight3D
		if data.get("spot_angle_deg") != null:
			spot.spot_angle = clampf(float(data["spot_angle_deg"]), 1.0, 89.0)
		spot.spot_angle_attenuation = SPOT_ANGLE_ATTENUATION
		if use_inverse_square:
			spot.spot_attenuation = 2.0
		if physical:
			spot.light_intensity_lumens = peak_cd * PI * energy_scale
		else:
			spot.light_energy = peak_cd * energy_scale
	elif target is OmniLight3D:
		var omni := target as OmniLight3D
		if use_inverse_square:
			omni.omni_attenuation = 2.0
		if physical:
			omni.light_intensity_lumens = peak_cd * 4.0 * PI * energy_scale
		else:
			omni.light_energy = peak_cd * energy_scale

	_profile = data
	_applied = true
	update_configuration_warnings()
	return true


func aaa_get_state() -> Dictionary:
	return {"ies_light": {String(name): {
		"applied": _applied,
		"kind": String(_profile.get("kind", "")),
		"peak_candela": float(_profile.get("peak_candela", 0.0)),
		"total_lumens": float(_profile.get("total_lumens", 0.0)),
		"spot_angle_deg": _profile.get("spot_angle_deg"),
	}}}


func _get_configuration_warnings() -> PackedStringArray:
	var warnings := PackedStringArray()
	var target := _target_light()
	if target == null:
		warnings.append("Place AaaIesLight under a SpotLight3D or OmniLight3D, or set `light`.")
	if profile_path.is_empty():
		warnings.append("Set `profile_path` to the JSON sidecar written by `aaa ies`.")
	elif not _applied:
		warnings.append("IES profile could not be applied; check the Output log.")
	return warnings


func _target_light() -> Light3D:
	var node: Node = get_node_or_null(light) if not light.is_empty() else get_parent()
	if node is SpotLight3D or node is OmniLight3D:
		return node as Light3D
	return null


static func _load_texture(path: String) -> Texture2D:
	if path.begins_with("res://") and ResourceLoader.exists(path):
		var loaded := ResourceLoader.load(path)
		if loaded is Texture2D:
			return loaded as Texture2D
	var img := Image.load_from_file(ProjectSettings.globalize_path(path))
	if img == null or img.is_empty():
		return null
	return ImageTexture.create_from_image(img)
