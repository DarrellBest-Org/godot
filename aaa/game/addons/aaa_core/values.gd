class_name AaaValues
extends RefCounted
## Turns a value from JSON or a command line into what a property holds, or says why it cannot. Shared by the
## headless scene tool and the live harness so `set` means the same in both.
##
## - A `res://` string for a property that holds a resource (or nothing yet) loads that resource.
## - A JSON array for a vector, colour, quaternion, rect, basis-free math type is built from its numbers
##   (Godot's own conversion from Array to Vector3 silently gives zero).
## - Anything else converts with `type_convert`, except into an Object property, which only takes a resource.

const COMPONENTS := {
	TYPE_VECTOR2: 2, TYPE_VECTOR2I: 2, TYPE_VECTOR3: 3, TYPE_VECTOR3I: 3, TYPE_VECTOR4: 4, TYPE_VECTOR4I: 4,
	TYPE_COLOR: 4, TYPE_QUATERNION: 4, TYPE_RECT2: 4, TYPE_RECT2I: 4, TYPE_PLANE: 4,
}


## {"value": converted} or {"error": reason}.
static func coerce(value: Variant, current: Variant) -> Dictionary:
	var target := typeof(current)
	if value is String and (value as String).begins_with("res://") and target in [TYPE_OBJECT, TYPE_NIL]:
		if not ResourceLoader.exists(value):
			return {"error": "no resource at %s" % value}
		return {"value": load(value)}
	if target == TYPE_NIL or typeof(value) == target:
		return {"value": value}
	if target == TYPE_OBJECT:
		if value == null or value is Object:
			return {"value": value}
		return {"error": "this property holds a resource: give a res:// path"}
	if value is Array and COMPONENTS.has(target):
		return _from_array(value, target)
	return {"value": type_convert(value, target)}


static func _from_array(items: Array, target: int) -> Dictionary:
	var count: int = COMPONENTS[target]
	if target == TYPE_COLOR and items.size() == 3:
		items = items + [1.0]
	if items.size() != count:
		return {"error": "expected %d numbers for %s, got %d" % [count, type_string(target), items.size()]}
	for item: Variant in items:
		if not (item is float or item is int):
			return {"error": "expected numbers for %s, got %s" % [type_string(target), items]}
	var n: Array[float] = []
	for item: Variant in items:
		n.append(float(item))
	match target:
		TYPE_VECTOR2: return {"value": Vector2(n[0], n[1])}
		TYPE_VECTOR2I: return {"value": Vector2i(int(n[0]), int(n[1]))}
		TYPE_VECTOR3: return {"value": Vector3(n[0], n[1], n[2])}
		TYPE_VECTOR3I: return {"value": Vector3i(int(n[0]), int(n[1]), int(n[2]))}
		TYPE_VECTOR4: return {"value": Vector4(n[0], n[1], n[2], n[3])}
		TYPE_VECTOR4I: return {"value": Vector4i(int(n[0]), int(n[1]), int(n[2]), int(n[3]))}
		TYPE_COLOR: return {"value": Color(n[0], n[1], n[2], n[3])}
		TYPE_QUATERNION: return {"value": Quaternion(n[0], n[1], n[2], n[3])}
		TYPE_RECT2: return {"value": Rect2(n[0], n[1], n[2], n[3])}
		TYPE_RECT2I: return {"value": Rect2i(int(n[0]), int(n[1]), int(n[2]), int(n[3]))}
		TYPE_PLANE: return {"value": Plane(n[0], n[1], n[2], n[3])}
	return {"error": "cannot build %s from an array" % type_string(target)}
