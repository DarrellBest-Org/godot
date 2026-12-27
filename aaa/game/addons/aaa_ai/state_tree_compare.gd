class_name AaaStateTreeCompare
extends AaaStateTreeCondition
## Compares one blackboard value with a fixed one. A missing value, or one of another type, is never equal, less or
## more. Whole numbers and fractions compare with each other.

enum Op { EQUAL, NOT_EQUAL, LESS, LESS_OR_EQUAL, GREATER, GREATER_OR_EQUAL, IS_SET, IS_NOT_SET }

const OP_WORDS: Array[String] = ["=", "!=", "<", "<=", ">", ">=", "is set", "is not set"]

@export var key: StringName = &""
@export var op := Op.EQUAL
@export var value: Variant = true


static func make(p_key: StringName, p_op: Op, p_value: Variant = null) -> AaaStateTreeCompare:
	var made := AaaStateTreeCompare.new()
	made.key = p_key
	made.op = p_op
	made.value = p_value
	return made


## Short for "this flag is on".
static func is_true(p_key: StringName) -> AaaStateTreeCompare:
	return make(p_key, Op.EQUAL, true)


static func is_false(p_key: StringName) -> AaaStateTreeCompare:
	return make(p_key, Op.EQUAL, false)


func test(run: AaaStateTreeRunner) -> bool:
	var have: Variant = run.values.get(key)
	var kind := typeof(have)
	if op >= Op.IS_SET:
		var found := kind != TYPE_NIL and (kind != TYPE_OBJECT or is_instance_valid(have))
		return found == (op == Op.IS_SET)
	if kind != typeof(value) and not (_is_number(kind) and _is_number(typeof(value))):
		return op == Op.NOT_EQUAL
	match op:
		Op.EQUAL:
			return have == value
		Op.NOT_EQUAL:
			return have != value
		Op.LESS:
			return have < value
		Op.LESS_OR_EQUAL:
			return have <= value
		Op.GREATER:
			return have > value
	return have >= value


func describe() -> String:
	if op >= Op.IS_SET:
		return "%s %s" % [key, OP_WORDS[op]]
	if typeof(value) == TYPE_BOOL and op <= Op.NOT_EQUAL:
		return String(key) if value == (op == Op.EQUAL) else "not %s" % key
	return "%s %s %s" % [key, OP_WORDS[op], value]


func read_keys() -> Array[StringName]:
	return [key]


func signature() -> String:
	return "%s %d %s" % [key, op, var_to_str(value) if op < Op.IS_SET else ""]


func problems(defaults: Dictionary[StringName, Variant]) -> Array[String]:
	if key == &"":
		return ["compares a value without a key"]
	var kind := typeof(value)
	if op >= Op.LESS and op <= Op.GREATER_OR_EQUAL and not (_is_number(kind) or kind in [TYPE_STRING, TYPE_STRING_NAME]):
		return ["asks if '%s' is %s a %s, which has no order" % [key, OP_WORDS[op], type_string(kind)]]
	var default_kind := typeof(defaults.get(key))
	if op < Op.IS_SET and default_kind != TYPE_NIL and default_kind != kind \
			and not (_is_number(default_kind) and _is_number(kind)):
		return ["compares '%s' (%s) with a %s" % [key, type_string(default_kind), type_string(kind)]]
	return []


static func _is_number(kind: int) -> bool:
	return kind == TYPE_FLOAT or kind == TYPE_INT
