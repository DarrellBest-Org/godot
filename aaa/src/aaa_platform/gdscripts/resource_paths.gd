extends RefCounted
## Reading ResourceLoader.get_dependencies. Shared by dependency_check.gd and hlod_tool.gd.


## A dependency is "path", "uid://...::Type::path" or "uid://...": prefer the uid when it resolves, since the
## path in a scene is only a hint once the file has a uid.
static func of_dependency(dependency: String) -> String:
	var parts := dependency.split("::")
	var hinted := parts[parts.size() - 1]
	if parts[0].begins_with("uid://"):
		var id := ResourceUID.text_to_id(parts[0])
		if id != ResourceUID.INVALID_ID and ResourceUID.has_id(id):
			return ResourceUID.get_id_path(id)
		return "" if hinted.begins_with("uid://") else hinted
	return hinted
