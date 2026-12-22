extends SceneTree
## Finds broken references in a Godot project, headless. Ships with the platform (not the game), so it runs on
## any project: `godot --headless --path <project> --script <this file> -- [res://folder ...]`.
##
## For every scene, resource and script under the given folders (default res://) it lists dependencies that do
## not exist, then loads each file whose dependencies are all there and lists those that fail to load (a parse
## error, a corrupt file). It also lists every file that some file anywhere in the project depends on ("used"),
## so the caller can tell which assets nothing references. Prints one line:
## BUILD DEPENDENCIES {"scanned": n, "missing": [...], "load_failed": [...], "used": [...]}.

const CHECKED := ["tscn", "scn", "tres", "res", "gd", "gdshader", "material"]
## Files whose dependencies count as uses: the checked ones, plus a lightmap's data (it holds the baked texture).
const USERS := ["tscn", "scn", "tres", "res", "gd", "gdshader", "material", "lmbake"]


func _initialize() -> void:
	var roots := OS.get_cmdline_user_args()
	if roots.is_empty():
		roots = PackedStringArray(["res://"])
	var files: Array[String] = []
	for root in roots:
		_collect(root, files, CHECKED)
	var missing: Array[Dictionary] = []
	var load_failed: Array[String] = []
	for file in files:
		var broken := false
		for dependency in ResourceLoader.get_dependencies(file):
			var target := _dependency_path(dependency)
			if target.is_empty() or not ResourceLoader.exists(target):
				missing.append({"file": file, "dependency": dependency})
				broken = true
		if broken:
			continue  # loading it would only repeat the missing dependency as an engine error
		var resource := ResourceLoader.load(file, "", ResourceLoader.CACHE_MODE_IGNORE)
		if resource == null or (resource is Script and not _parses(resource as Script)):
			load_failed.append(file)
	# Uses come from the whole project, whatever folders were asked for: an asset under them may be used elsewhere.
	var users: Array[String] = []
	_collect("res://", users, USERS)
	var used := {}
	for file in users:
		for dependency in ResourceLoader.get_dependencies(file):
			var target := _dependency_path(dependency)
			if not target.is_empty():
				used[target] = true
	# A used imported model uses its own textures: follow what each used file needs, to the end. A model nothing uses
	# is not followed, so its textures stay unused with it.
	var queue: Array = used.keys()
	while not queue.is_empty():
		for dependency in ResourceLoader.get_dependencies(queue.pop_back()):
			var target := _dependency_path(dependency)
			if not target.is_empty() and not used.has(target):
				used[target] = true
				queue.append(target)
	var report := {"scanned": files.size(), "missing": missing, "load_failed": load_failed, "used": used.keys()}
	print("BUILD DEPENDENCIES %s" % JSON.stringify(report))
	quit(0)


## A script with a parse error still loads, as a Script that cannot be instantiated. One that cannot be
## instantiated for a good reason (an abstract class) parses again cleanly; a healthy script in use is never
## reparsed (Godot refuses to reload a script while instances exist, such as an autoload's).
func _parses(script: Script) -> bool:
	return script.can_instantiate() or script.reload() == OK


## A dependency is "path", "uid://...::Type::path" or "uid://...": prefer the uid when it resolves, since the
## path in a scene is only a hint once the file has a uid.
func _dependency_path(dependency: String) -> String:
	var parts := dependency.split("::")
	var hinted := parts[parts.size() - 1]
	if parts[0].begins_with("uid://"):
		var id := ResourceUID.text_to_id(parts[0])
		if id != ResourceUID.INVALID_ID and ResourceUID.has_id(id):
			return ResourceUID.get_id_path(id)
		return "" if hinted.begins_with("uid://") else hinted
	return hinted


func _collect(folder: String, into: Array[String], extensions: Array) -> void:
	if not folder.ends_with("/"):
		folder += "/"
	var dir := DirAccess.open(folder)
	if dir == null:
		push_error("dependency_check: cannot open %s" % folder)
		return
	if dir.file_exists(".gdignore"):
		return
	for name in dir.get_directories():
		if not name.begins_with("."):
			_collect(folder + name, into, extensions)
	for name in dir.get_files():
		if name.get_extension() in extensions:
			into.append(folder + name)
