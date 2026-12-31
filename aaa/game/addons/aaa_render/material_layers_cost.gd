extends SceneTree
## What five material layers cost the GPU (`aaa material-sheet --cost`, R10):
##
##     godot --gpu-profile --disable-vsync --path game --script res://addons/aaa_render/material_layers_cost.gd
##         -- <request.json>
##
## The request: `out` (folder), `maps` (`albedo`, `normal`, `arm`), `detail` (the same for the layer on top), `width`,
## `height`, `rounds`, `seconds`. One surface fills the picture under a sun and an even sky, and is timed in turn as
## "base" (the maps alone) and "layered" (with every layer of LAYERS). These are the layers StandardMaterial3D has:
## Godot has no thin film, and `rim` stands in for sheen. Writes cost.json, base.png, layered.png and one picture per
## layer alone, so that a layer that draws nothing cannot count as a cheap one.

const PerfRecorder := preload("res://addons/aaa_harness/perf_recorder.gd")
const MaterialSheet := preload("res://addons/aaa_render/material_sheet.gd")

const LAYERS := ["detail", "clearcoat", "rim", "anisotropy", "subsurface"]
const TILT := 60.0  # degrees
const SETTLE_FRAMES := 12  # frames in flight when the material changes, whose timings belong to the other side
const ADAPTERS := {
	RenderingDevice.DEVICE_TYPE_DISCRETE_GPU: "discrete", RenderingDevice.DEVICE_TYPE_INTEGRATED_GPU: "integrated",
	RenderingDevice.DEVICE_TYPE_VIRTUAL_GPU: "virtual", RenderingDevice.DEVICE_TYPE_CPU: "cpu",
}


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var request: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0])) if args.size() == 1 else null
	if not request is Dictionary:
		push_error("usage: material_layers_cost.gd -- <request.json>")
		quit(1)
		return
	var out := String(request["out"])
	var sides := {"base": [], "layered": LAYERS}
	for layer: String in LAYERS:
		sides[layer] = [layer]
	var materials := {}
	for side: String in sides:
		var material := MaterialSheet.surface(request["maps"])
		if material == null:
			quit(1)
			return
		for layer: String in sides[side]:
			if not _add(material, layer, request["detail"]):
				quit(1)
				return
		materials[side] = material

	# Drawn in a viewport of its own: a window is shrunk to fit a small screen.
	var stage := MaterialSheet.stage_of(Vector2i(int(request["width"]), int(request["height"])))
	var view: SubViewport = stage["view"]
	root.add_child(view)
	root.disable_3d = true
	var sun: DirectionalLight3D = stage["sun"]
	sun.look_at_from_position(Vector3(-0.5, 0.5, 0.7), Vector3.ZERO)
	(stage["sky"] as ShaderMaterial).set_shader_parameter(&"energy", 0.3)
	var quad: MeshInstance3D = stage["quad"]
	# Tilted, and made longer to fill the picture all the same: the rim layer does not show from straight on.
	quad.rotation_degrees.x = -TILT
	(quad.mesh as QuadMesh).size.y = 1.0 / cos(deg_to_rad(TILT))
	for side: String in sides:
		quad.material_override = materials[side]
		await _draw(4)
		if not MaterialSheet.save(view, out.path_join("%s.png" % side)):
			quit(1)
			return

	var rounds := []
	for number in int(request["rounds"]):
		var timed := {}
		# Which side goes first alternates, so a clock that drifts one way does not favour a side.
		for side: String in (["base", "layered"] if number % 2 == 0 else ["layered", "base"]):
			quad.material_override = materials[side]
			await _draw(SETTLE_FRAMES)
			var recorder := PerfRecorder.new()
			await recorder.record(self, view, float(request["seconds"]))
			var summary := recorder.summary(false)
			var passes := {}
			for row: Dictionary in summary["passes_gpu_ms"]:
				passes[row["pass"]] = row["median"]
			timed[side] = {
				"gpu_total_ms": summary["gpu_total_ms"].get("median"), "gpu_frames": summary["gpu_frames"], "passes": passes,
			}
		rounds.append(timed)
	var file := FileAccess.open(out.path_join("cost.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify({
		"engine": Engine.get_version_info()["string"], "gpu": RenderingServer.get_video_adapter_name(),
		"device_type": ADAPTERS.get(RenderingServer.get_video_adapter_type(), "other"),
		"vendor": RenderingServer.get_video_adapter_vendor(), "api_version": RenderingServer.get_video_adapter_api_version(),
		"driver_info": Array(OS.get_video_adapter_driver_info()), "size": [view.size.x, view.size.y],
		"layers": LAYERS, "rounds": rounds,
	}, "\t"))
	file.close()
	print("BUILD MATERIAL_LAYERS %d rounds" % rounds.size())
	quit(0)


func _add(material: StandardMaterial3D, layer: String, detail: Dictionary) -> bool:
	match layer:
		"detail":  # a second scanned surface over the first, blended by the second's occlusion map
			material.detail_enabled = true
			material.detail_mask = load(detail["arm"])
			material.detail_albedo = load(detail["albedo"])
			material.detail_normal = load(detail["normal"])
			if material.detail_mask == null or material.detail_albedo == null or material.detail_normal == null:
				push_error("no detail maps at %s" % detail)
				return false
		"clearcoat":
			material.clearcoat_enabled = true
			material.clearcoat = 1.0
			material.clearcoat_roughness = 0.2
		"rim":
			material.rim_enabled = true
			material.rim = 1.0
		"anisotropy":
			material.anisotropy_enabled = true
			material.anisotropy = 0.8
		"subsurface":
			material.subsurf_scatter_enabled = true
			material.subsurf_scatter_strength = 1.0
	return true


func _draw(frames: int) -> void:
	for i in frames:
		await RenderingServer.frame_post_draw
