class_name AaaQuality
extends RefCounted
## Rendering quality presets: one place that maps a name to the costly Forward+ features, so a game, a
## settings screen and the test harness all mean the same thing by "medium". Each preset only turns
## features off or down from what the scene's Environment authored: it never enables an effect the scene
## did not ask for.

const PRESETS: Dictionary[String, Dictionary] = {
	"low": {
		"scale": 0.75, "msaa": Viewport.MSAA_DISABLED, "shadow_size": 2048,
		"ssao": false, "ssil": false, "ssr": false, "volumetric_fog": false, "glow": true,
		"motion_blur_samples": 8,
	},
	"medium": {
		"scale": 1.0, "msaa": Viewport.MSAA_2X, "shadow_size": 4096,
		"ssao": true, "ssil": false, "ssr": false, "volumetric_fog": true, "glow": true,
		"motion_blur_samples": 16,
	},
	"high": {
		"scale": 1.0, "msaa": Viewport.MSAA_4X, "shadow_size": 8192,
		"ssao": true, "ssil": true, "ssr": true, "volumetric_fog": true, "glow": true,
		"motion_blur_samples": 0,  # as authored
	},
}
const DEFAULT := "medium"

## What the scene's environment had on before any preset touched it, by the Environment's instance id: a reference here
## would keep every level's environment, with its sky, in memory for the rest of the game.
static var _authored: Dictionary[int, Dictionary] = {}


static func names() -> PackedStringArray:
	return PackedStringArray(PRESETS.keys())


## Applies `preset` to `viewport` and `environment` (which may be null). Returns false for an unknown name.
static func apply(preset: String, viewport: Viewport, environment: Environment) -> bool:
	if not PRESETS.has(preset):
		return false
	var p: Dictionary = PRESETS[preset]
	viewport.scaling_3d_scale = p["scale"]
	viewport.msaa_3d = p["msaa"]
	AaaMotionBlur.sample_limit = p["motion_blur_samples"]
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
	return true
