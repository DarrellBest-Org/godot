class_name AaaValues
extends RefCounted
## Turns a value from JSON or a command line into what a property holds, or says why it cannot. Shared by the
## headless scene tool and the live harness so `set` means the same in both.
##
## - A `res://` string for a property that holds a resource (or nothing yet) loads that resource.
## - A JSON array for a vector, colour, quaternion, rect, basis-free math type is built from its numbers
##   (Godot's own conversion from Array to Vector3 silently gives zero).
## - Anything else converts with `type_convert` where that keeps the value (`_fits`); it turns whatever it cannot
##   convert into zero (and any text into true), so the rest is an error. An Object property only takes a resource.

const COMPONENTS := {
	TYPE_VECTOR2: 2, TYPE_VECTOR2I: 2, TYPE_VECTOR3: 3, TYPE_VECTOR3I: 3, TYPE_VECTOR4: 4, TYPE_VECTOR4I: 4,
	TYPE_COLOR: 4, TYPE_QUATERNION: 4, TYPE_RECT2: 4, TYPE_RECT2I: 4, TYPE_PLANE: 4,
}
const NUMBERS := [TYPE_BOOL, TYPE_INT, TYPE_FLOAT]
const TEXTS := [TYPE_STRING, TYPE_STRING_NAME, TYPE_NODE_PATH]
## Types that hold the same thing in another form.
const KIN := [
	[TYPE_VECTOR2, TYPE_VECTOR2I], [TYPE_VECTOR3, TYPE_VECTOR3I], [TYPE_VECTOR4, TYPE_VECTOR4I],
	[TYPE_RECT2, TYPE_RECT2I], [TYPE_QUATERNION, TYPE_BASIS, TYPE_TRANSFORM3D],
	[TYPE_ARRAY, TYPE_PACKED_BYTE_ARRAY, TYPE_PACKED_INT32_ARRAY, TYPE_PACKED_INT64_ARRAY, TYPE_PACKED_FLOAT32_ARRAY,
		TYPE_PACKED_FLOAT64_ARRAY, TYPE_PACKED_STRING_ARRAY, TYPE_PACKED_VECTOR2_ARRAY, TYPE_PACKED_VECTOR3_ARRAY,
		TYPE_PACKED_COLOR_ARRAY, TYPE_PACKED_VECTOR4_ARRAY],
]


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
	if not _fits(value, target):
		return {"error": "%s does not fit %s" % [
				"no value (or not a Godot literal)" if value == null else var_to_str(value), type_string(target)]}
	return {"value": type_convert(value, target)}


## True when `type_convert(value, target)` means what `value` says.
static func _fits(value: Variant, target: int) -> bool:
	var from := typeof(value)
	if from in NUMBERS:
		return target in NUMBERS or target in TEXTS
	if from in TEXTS:
		var text := String(value)
		match target:
			TYPE_INT: return text.is_valid_int()
			TYPE_FLOAT: return text.is_valid_float()
			TYPE_COLOR: return Color.from_string(text, Color.BLACK) == Color.from_string(text, Color.WHITE)
		return target in TEXTS
	return KIN.any(func(kin: Array) -> bool: return from in kin and target in kin)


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
