@tool
extends Node3D
## A camera path for fly-throughs and trailers. Its Node3D children (other than a Camera3D) are the keys, in
## order: each key's transform is a camera pose (position and where it looks, -Z forward). The camera moves along
## a centripetal Catmull-Rom curve through the key positions (no cusps or self-crossing loops at uneven key spacing) at a
## constant `speed`, easing in and out over `ease_seconds` at the two ends, and turns with a spherical cubic
## blend between the key rotations, so neither position nor heading jumps at a key.
##
## The harness plays it (`aaa playtest --camera-path NAME`; with `--record` that is the clip). `sample(t)` gives
## the pose at `t` seconds; `duration()` the time it takes. A Camera3D child is used if there is one (set its fov
## or attributes there), else `camera()` makes one.
##
## Zooms and focus pulls: a key may carry the metadata `fov` (degrees) and `focus` (metres from the camera to the
## sharp plane). Between keys the value follows the same curve parameter as the pose (cubic, so it does not stop
## at a key), kept inside the range the keys give. A key without the value holds the one before it; when no key
## has it the camera's own fov and attributes are left alone. `pose_camera(t)` puts all of it on the camera;
## focus works on a copy of the camera's (or the scene's) CameraAttributesPractical, `release_camera()` undoes it.

const STEPS_PER_SEGMENT := 256  # arc-length table resolution: cruise speed within 1% on the pool's path (64: 3%)

@export var speed := 2.0  # metres per second while cruising
@export var ease_seconds := 1.0  # the time spent speeding up at the start and slowing down at the end
## With `focus` keys: the share of the focus distance that stays sharp on each side of it (0.25 at 4 m: 3 to 5 m).
@export_range(0.01, 0.9) var sharp_range := 0.25

var _table_lengths := PackedFloat64Array()  # cumulative arc length at each table entry
var _table_params := PackedFloat64Array()  # the curve parameter (segment index + u) there
var _positions: Array[Vector3] = []
var _rotations: Array[Quaternion] = []
var _built_from: Array[Transform3D] = []  # the key transforms the table was built from
var _lens: CameraAttributesPractical = null  # this path's own copy of the camera attributes, made at the first focus key
var _lens_before: CameraAttributes = null  # what the camera had before that


func _enter_tree() -> void:
	add_to_group(&"aaa_camera_path")


func keys() -> Array[Node3D]:
	var found: Array[Node3D] = []
	for child in get_children():
		if child is Node3D and not child is Camera3D:
			found.append(child)
	return found


## Builds the arc-length table from the keys as they are now. Call again after moving a key.
func rebuild() -> void:
	_positions.clear()
	_rotations.clear()
	_built_from = _key_transforms()
	for key in keys():
		_positions.append(key.global_position)
		var rotation_now := key.global_basis.orthonormalized().get_rotation_quaternion()
		if not _rotations.is_empty() and _rotations[-1].dot(rotation_now) < 0.0:
			rotation_now = -rotation_now  # the same rotation; keeps each blend on the short way round
		_rotations.append(rotation_now)
	_table_lengths = PackedFloat64Array([0.0])
	_table_params = PackedFloat64Array([0.0])
	var last := _positions[0] if not _positions.is_empty() else Vector3.ZERO
	for segment in maxi(_positions.size() - 1, 0):
		for step in range(1, STEPS_PER_SEGMENT + 1):
			var parameter := segment + float(step) / STEPS_PER_SEGMENT
			var point := _position_at(parameter)
			_table_lengths.append(_table_lengths[-1] + point.distance_to(last))
			_table_params.append(parameter)
			last = point


func length() -> float:
	_ensure_table()
	return _table_lengths[-1]


## Cruise at `speed`, plus a ramp at each end: the ramps cover half the distance they would at full speed.
func duration() -> float:
	return length() / speed + _ease()


## The camera pose `seconds` into the path (clamped to its start and end).
func sample(seconds: float) -> Transform3D:
	_ensure_table()
	if _positions.size() < 2:
		return Transform3D(Basis(_rotations[0]) if not _rotations.is_empty() else Basis(), last_position())
	var parameter := _parameter_at(_distance_at(clampf(seconds, 0.0, duration())))
	var segment := mini(int(parameter), _positions.size() - 2)
	var u := parameter - segment
	var rotation_now := _rotations[segment].spherical_cubic_interpolate(_rotations[segment + 1],
			_rotations[maxi(segment - 1, 0)], _rotations[mini(segment + 2, _rotations.size() - 1)], u)
	return Transform3D(Basis(rotation_now.normalized()), _position_at(parameter))


func last_position() -> Vector3:
	return _positions[-1] if not _positions.is_empty() else global_position


## The Camera3D that plays the path: a Camera3D child, or a new one added as one.
func camera() -> Camera3D:
	for child in get_children():
		if child is Camera3D:
			return child
	var made := Camera3D.new()
	made.name = "Camera"
	add_child(made)
	return made


## The key value `meta` ("fov" or "focus") `seconds` into the path, or 0 when no key has it.
func lens_at(meta: StringName, seconds: float) -> float:
	_ensure_table()
	var values := PackedFloat64Array()
	var known := false
	for key in keys():
		if key.has_meta(meta):
			if not known:
				values.fill(float(key.get_meta(meta)))  # keys before the first that has it start there
			known = true
		values.append(float(key.get_meta(meta)) if key.has_meta(meta) else (values[-1] if known else 0.0))
	if not known:
		return 0.0
	if values.size() < 2:
		return values[0]
	var parameter := _parameter_at(_distance_at(clampf(seconds, 0.0, duration())))
	var segment := mini(int(parameter), values.size() - 2)
	var value := cubic_interpolate(values[segment], values[segment + 1], values[maxi(segment - 1, 0)],
			values[mini(segment + 2, values.size() - 1)], parameter - segment)
	# Kept between the segment's own two keys: a cubic overshoots otherwise, and two equal keys would not hold.
	return clampf(value, minf(values[segment], values[segment + 1]), maxf(values[segment], values[segment + 1]))


## Puts the path's camera where it is `seconds` in: pose, and fov and focus when keys carry them.
func pose_camera(seconds: float) -> void:
	var view := camera()
	view.global_transform = sample(seconds)
	var fov := lens_at(&"fov", seconds)
	if fov > 0.0:
		view.fov = fov
	var focus := lens_at(&"focus", seconds)
	if focus <= 0.0:
		return
	if _lens == null:
		# A copy of the camera's attributes, else the scene's (a camera's replace the environment's, so exposure
		# must carry over): the resource may be shared with other cameras, and only this one gets the blur.
		var source: CameraAttributes = view.attributes if view.attributes != null else view.get_world_3d().camera_attributes
		_lens = source.duplicate() if source != null else CameraAttributesPractical.new()
		_lens_before = view.attributes
	view.attributes = _lens
	var lens := _lens
	# Negative transitions: Godot's physically scaled blur, growing with distance from the sharp range.
	lens.dof_blur_near_enabled = true
	lens.dof_blur_near_distance = focus * (1.0 - sharp_range)
	lens.dof_blur_near_transition = -1.0
	lens.dof_blur_far_enabled = true
	lens.dof_blur_far_distance = focus * (1.0 + sharp_range)
	lens.dof_blur_far_transition = -1.0


## Puts back the camera attributes `pose_camera` replaced for a focus key (the harness calls it after playing).
func release_camera() -> void:
	if _lens != null:
		camera().attributes = _lens_before
		_lens = null
		_lens_before = null


## Why the path cannot play, or "" when it can.
func problem() -> String:
	if not speed > 0.0:
		return "speed must be above 0 (got %s)" % speed
	if keys().size() < 2:
		return "a path needs at least 2 keys (got %d)" % keys().size()
	if length() <= 0.0:
		return "the keys are all at one place"
	for key in keys():
		if key.has_meta(&"fov") and not (float(key.get_meta(&"fov")) >= 1.0 and float(key.get_meta(&"fov")) <= 179.0):
			return "key %s: fov must be 1 to 179 degrees (got %s)" % [key.name, key.get_meta(&"fov")]
		if key.has_meta(&"focus") and not float(key.get_meta(&"focus")) > 0.0:
			return "key %s: focus must be above 0 m (got %s)" % [key.name, key.get_meta(&"focus")]
		if key.has_meta(&"focus") and is_inside_tree():
			var view := camera()
			var source: CameraAttributes = view.attributes if view.attributes != null else view.get_world_3d().camera_attributes
			if source != null and not source is CameraAttributesPractical:
				return "key %s: focus needs CameraAttributesPractical, the camera has %s" % [key.name, source.get_class()]
	return ""


## The time at which the camera reaches key `index` (on the way, its pose is that key's position).
func key_time(index: int) -> float:
	_ensure_table()
	var distance := _table_lengths[index * STEPS_PER_SEGMENT]
	var ramp := _ease()
	var total := duration()
	if distance < speed * ramp * 0.5:
		return sqrt(2.0 * ramp * distance / speed)
	if distance > _table_lengths[-1] - speed * ramp * 0.5:
		return total - sqrt(maxf(2.0 * ramp * (_table_lengths[-1] - distance) / speed, 0.0))
	return distance / speed + ramp * 0.5


func _ensure_table() -> void:
	if _table_lengths.is_empty() or _key_transforms() != _built_from:  # a key moved, came or went
		rebuild()


func _key_transforms() -> Array[Transform3D]:
	var found: Array[Transform3D] = []
	for key in keys():
		found.append(key.global_transform)
	return found


func _ease() -> float:
	return minf(ease_seconds, _table_lengths[-1] / speed)  # a path too short to reach full speed eases all the way


## Distance travelled at `seconds`: speed rises linearly over the first ramp and falls over the last.
func _distance_at(seconds: float) -> float:
	var ramp := _ease()
	var total := duration()
	if ramp <= 0.0:
		return speed * seconds
	if seconds < ramp:
		return speed * seconds * seconds / (2.0 * ramp)
	if seconds > total - ramp:
		var left := total - seconds
		return _table_lengths[-1] - speed * left * left / (2.0 * ramp)
	return speed * (seconds - ramp * 0.5)


func _parameter_at(distance: float) -> float:
	var high := _table_lengths.bsearch(distance)
	if high <= 0:
		return 0.0
	if high >= _table_lengths.size():
		return _table_params[-1]
	var span := _table_lengths[high] - _table_lengths[high - 1]
	var weight := 0.0 if span <= 0.0 else (distance - _table_lengths[high - 1]) / span
	return lerpf(_table_params[high - 1], _table_params[high], weight)


## Centripetal Catmull-Rom (Barry-Goldman) at curve parameter `parameter` (segment index + u). The end keys are
## mirrored to make the missing neighbours, so the curve starts and ends heading at the next and previous key.
func _position_at(parameter: float) -> Vector3:
	var segment := clampi(int(parameter), 0, _positions.size() - 2)
	var u := parameter - segment
	var p1 := _positions[segment]
	var p2 := _positions[segment + 1]
	var p0 := _positions[segment - 1] if segment > 0 else p1 * 2.0 - p2
	var p3 := _positions[segment + 2] if segment + 2 < _positions.size() else p2 * 2.0 - p1
	var t1 := sqrt(maxf(p0.distance_to(p1), 1e-4))
	var t2 := t1 + sqrt(maxf(p1.distance_to(p2), 1e-4))
	var t3 := t2 + sqrt(maxf(p2.distance_to(p3), 1e-4))
	var t := lerpf(t1, t2, u)
	var a1 := p0 * ((t1 - t) / t1) + p1 * (t / t1)
	var a2 := p1 * ((t2 - t) / (t2 - t1)) + p2 * ((t - t1) / (t2 - t1))
	var a3 := p2 * ((t3 - t) / (t3 - t2)) + p3 * ((t - t2) / (t3 - t2))
	var b1 := a1 * ((t2 - t) / t2) + a2 * (t / t2)
	var b2 := a2 * ((t3 - t) / (t3 - t1)) + a3 * ((t - t1) / (t3 - t1))
	return b1 * ((t2 - t) / (t2 - t1)) + b2 * ((t - t1) / (t2 - t1))
