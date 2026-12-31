@tool
extends RefCounted
## What a scene would save, as one digest per node, so an edit can be held to exactly what it was asked to change.
##
## `revision` is the same for the same content in another editor session. A built-in resource counts by its class and
## id, not its contents: live edit never changes a resource, and hashing every mesh for each edit would be slow.

var paths: PackedStringArray = []
var revision := ""
var _digests := {}


static func take(root: Node) -> RefCounted:
	var snapshot: RefCounted = new()
	snapshot.call(&"_read", root)
	return snapshot


## Paths whose digest differs from `earlier`'s, added and removed ones included.
func changed_since(earlier: RefCounted) -> PackedStringArray:
	var changed: PackedStringArray = []
	for path: String in _digests:
		if _digests[path] != earlier._digests.get(path):
			changed.append(path)
	for path: String in earlier._digests:
		if not _digests.has(path):
			changed.append(path)
	return changed


## True when the nodes both have come in the same order.
func keeps_order_of(earlier: RefCounted) -> bool:
	var mine := Array(paths).filter(func(path: String) -> bool: return earlier._digests.has(path))
	var theirs := Array(earlier.paths).filter(func(path: String) -> bool: return _digests.has(path))
	return mine == theirs


func _read(root: Node) -> void:
	var packed := PackedScene.new()
	packed.pack(root)
	var state := packed.get_state()
	for i in state.get_node_count():
		var path := str(state.get_node_path(i)).trim_prefix("./")
		var instance := state.get_node_instance(i)
		var entry: Array = [str(state.get_node_type(i)), instance.resource_path if instance != null else "",
				Array(state.get_node_groups(i)).map(func(group: Variant) -> String: return str(group))]
		for p in state.get_node_property_count(i):
			entry.append([str(state.get_node_property_name(i, p)), _describe(state.get_node_property_value(i, p))])
		paths.append(path)
		_digests[path] = var_to_str(entry).sha256_text()
	for i in state.get_connection_count():
		var source := str(state.get_connection_source(i)).trim_prefix("./")
		_digests[source] = (str(_digests.get(source, "")) + "|%s>%s.%s" % [state.get_connection_signal(i),
				state.get_connection_target(i), state.get_connection_method(i)]).sha256_text()
	var lines: PackedStringArray = []
	for path in paths:
		lines.append(path + "=" + _digests[path])
	revision = "\n".join(lines).sha256_text()


static func _describe(value: Variant) -> Variant:
	if value is Resource:
		var resource := value as Resource
		if not resource.is_built_in():
			return "resource " + resource.resource_path
		return "%s %s" % [resource.get_class(), resource.resource_scene_unique_id]
	if value is Object:
		return (value as Object).get_class()
	if value is Array:
		return (value as Array).map(func(item: Variant) -> Variant: return _describe(item))
	if value is Dictionary:
		var described := {}
		for key: Variant in value:
			described[_describe(key)] = _describe(value[key])
		return described
	return value
