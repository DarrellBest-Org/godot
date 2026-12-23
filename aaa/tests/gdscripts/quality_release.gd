## Test helper: applies quality presets to an environment, lets go of it, and prints "QUALITY_RELEASE <json>": whether it
## came back as authored, and whether it is still in memory.
##     godot --headless --path <project> --script quality_release.gd
extends SceneTree


func _initialize() -> void:
	var environment := Environment.new()
	environment.ssao_enabled = true
	AaaQuality.apply("low", root, environment)
	var off := not environment.ssao_enabled
	AaaQuality.apply("high", root, environment)
	var restored := environment.ssao_enabled and not environment.ssr_enabled
	var watched: WeakRef = weakref(environment)
	environment = null
	print("QUALITY_RELEASE " + JSON.stringify({"off": off, "restored": restored, "held": watched.get_ref() != null}))
	quit()
