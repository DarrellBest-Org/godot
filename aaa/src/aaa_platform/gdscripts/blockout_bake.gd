extends SceneTree
## Headless CLI runner for `aaa blockout bake`:
##
##     godot --headless --path <project> --script blockout_bake.gd -- <scene res://> <out res://> <texel_size> [node_path]
##
## Merges `AaaBlockout` nodes in `<scene>` into ONE static `MeshInstance3D` with `ConcavePolygonShape3D` collision,
## non-overlapping lightmap UV2 and level-metre UV1, saves the baked scene to `<out>`, and prints:
##
##     BUILD BLOCKOUT_BAKE {json}

const BLOCKOUT_NODE_PATH := "res://addons/aaa_blockout/blockout_node.gd"


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() < 3:
		_fail("usage: blockout_bake.gd -- <scene res://> <out res://> <texel_size> [node_path]")
		return
	var scene_path := args[0]
	var out_path := args[1]
	var texel_size := args[2].to_float()
	var node_path := args[3] if args.size() >= 4 else ""

	if not ResourceLoader.exists(scene_path):
		_fail("scene not found: %s" % scene_path)
		return
	if not ResourceLoader.exists(BLOCKOUT_NODE_PATH):
		_fail("project has no %s (install addons/aaa_blockout)" % BLOCKOUT_NODE_PATH)
		return
	var blockout_script := load(BLOCKOUT_NODE_PATH) as GDScript
	if blockout_script == null:
		_fail("failed to load %s" % BLOCKOUT_NODE_PATH)
		return
	var packed_in := load(scene_path) as PackedScene
	if packed_in == null:
		_fail("failed to load PackedScene at %s" % scene_path)
		return
	var instance := packed_in.instantiate(PackedScene.GEN_EDIT_STATE_MAIN)
	if instance == null:
		_fail("failed to instantiate %s" % scene_path)
		return

	var res: Dictionary = blockout_script.call(&"bake_scene_blockouts", instance, texel_size, node_path)
	if not res.get("ok", false):
		instance.free()
		_fail(String(res.get("error", "blockout bake failed")))
		return

	var out_dir := ProjectSettings.globalize_path(out_path.get_base_dir())
	DirAccess.make_dir_recursive_absolute(out_dir)
	var packed_out := PackedScene.new()
	var pack_err := packed_out.pack(instance)
	instance.free()
	if pack_err != OK:
		_fail("failed to pack baked scene: %s" % error_string(pack_err))
		return
	var save_err := ResourceSaver.save(packed_out, out_path)
	if save_err != OK:
		_fail("failed to save %s: %s" % [out_path, error_string(save_err)])
		return

	res["scene"] = scene_path
	res["out"] = out_path
	res["texel_size"] = texel_size
	print("BUILD BLOCKOUT_BAKE " + JSON.stringify(res))
	await process_frame
	quit(0)


func _fail(message: String) -> void:
	print("BUILD BLOCKOUT_BAKE " + JSON.stringify({"ok": false, "error": message}))
	# Exit 0 (matching dependency_check.gd) so Godot.run_tool() returns the structured JSON error to blockout.py.
	quit(0)
