@tool
class_name AaaQuality
extends RefCounted
## Rendering quality presets: one place that maps a name to the costly Forward+ features, so a game, a
## settings screen and the test harness all mean the same thing by "medium". Each preset only turns
## features off or down from what the scene's Environment authored: it never enables an effect the scene
## did not ask for. Nodes that scale their own cost (foliage) join QUALITY_GROUP and have a `quality_changed()` method:
## it is called after every apply(), and reads what it needs from `value()`.

const PRESETS: Dictionary[String, Dictionary] = {
	"low": {
		"scale": 0.75, "msaa": Viewport.MSAA_DISABLED, "shadow_size": 2048,
		"ssao": false, "ssil": false, "ssr": false, "volumetric_fog": false, "glow": true,
		"motion_blur_samples": 8, "dof_rings": 3, "surface_filter": 0.0,
		"foliage_density": 0.45, "foliage_distance": 0.17, "ground_cover_shadows": 0,
	},
	"medium": {
		"scale": 1.0, "msaa": Viewport.MSAA_2X, "shadow_size": 4096,
		"ssao": true, "ssil": false, "ssr": false, "volumetric_fog": true, "glow": true,
		"motion_blur_samples": 16, "dof_rings": 4, "surface_filter": 1.0,
		"foliage_density": 0.75, "foliage_distance": 0.33, "ground_cover_shadows": 1,
	},
	"high": {
		"scale": 1.0, "msaa": Viewport.MSAA_4X, "shadow_size": 8192,
		"ssao": true, "ssil": true, "ssr": true, "volumetric_fog": true, "glow": true,
		"motion_blur_samples": 0, "dof_rings": 0, "surface_filter": 1.0,  # as authored
		"foliage_density": 1.0, "foliage_distance": 1.0, "ground_cover_shadows": 2,
	},
}
const DEFAULT := "medium"
const QUALITY_GROUP := &"aaa_quality"
## What holds before any preset is applied: everything as authored.
const AUTHORED := "high"

static var _current := AUTHORED

## What the scene's environment had on before any preset touched it, by the Environment's instance id: a reference here
## would keep every level's environment, with its sky, in memory for the rest of the game.
static var _authored: Dictionary[int, Dictionary] = {}


## One setting of the preset in force: "foliage_density" (share of leaves and weeds drawn), "foliage_distance" (times a
## tree's authored swap distance), "ground_cover_shadows" (0 none, 1 plants, 2 dead leaves too).
static func value(setting: String) -> Variant:
	return PRESETS[_current][setting]


static func names() -> PackedStringArray:
	return PackedStringArray(PRESETS.keys())


## Godot compiles every surface's pipelines ahead of time for the project setting's MSAA, not for the viewport's. When
## the two differ, all of those are waste (memory and load time) and each surface compiles again, at the right count, in
## the frame that first draws it. Nothing but new viewports' defaults reads the setting after start.
static func _prepare_pipelines_for(msaa: Viewport.MSAA) -> void:
	if not Engine.is_editor_hint():  # there it would be saved into project.godot
		ProjectSettings.set_setting("rendering/anti_aliasing/quality/msaa_3d", msaa)


## Applies `preset` to `viewport` and `environment` (which may be null). Returns false for an unknown name.
static func apply(preset: String, viewport: Viewport, environment: Environment) -> bool:
	if not PRESETS.has(preset):
		return false
	var p: Dictionary = PRESETS[preset]
	viewport.scaling_3d_scale = p["scale"]
	viewport.msaa_3d = p["msaa"]
	_prepare_pipelines_for(p["msaa"])
	AaaMotionBlur.sample_limit = p["motion_blur_samples"]
	RenderingServer.global_shader_parameter_set(&"aaa_surface_filter", p["surface_filter"])
	AaaDepthOfField.ring_limit = p["dof_rings"]
	RenderingServer.directional_shadow_atlas_set_size(p["shadow_size"], true)
	if environment != null:
		var id := environment.get_instance_id()
		if not _authored.has(id):
			for known: int in _authored.keys():
				if not is_instance_id_valid(known):
					_authored.erase(known)
			_authored[id] = {
				"ssao": environment.ssao_enabled, "ssil": environment.ssil_enabled,
				"ssr": environment.ssr_enabled, "volumetric_fog": environment.volumetric_fog_enabled,
				"glow": environment.glow_enabled,
			}
		var authored := _authored[id]
		environment.ssao_enabled = authored["ssao"] and p["ssao"]
		environment.ssil_enabled = authored["ssil"] and p["ssil"]
		environment.ssr_enabled = authored["ssr"] and p["ssr"]
		environment.volumetric_fog_enabled = authored["volumetric_fog"] and p["volumetric_fog"]
		environment.glow_enabled = authored["glow"] and p["glow"]
	_current = preset
	if viewport.is_inside_tree():
		viewport.get_tree().call_group(QUALITY_GROUP, &"quality_changed")
	return true
