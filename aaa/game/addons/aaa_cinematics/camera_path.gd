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
##
## Timing: `seconds` above 0 is the shot's length; the cruise speed is worked out from it and `speed` is not used
## (`cruise_speed()` gives the speed in use). A key's metadata `hold` (seconds) stops the camera on that key for
## that long: it eases to a stop before the key and away after it, as it does at the two ends. Holds count
## towards `seconds`.
##
## Handheld: `shake` above 0 lets the camera's aim wander by up to that many degrees up and down and left and right
## (half as much in roll), slowly and smoothly, `shake_speed` times a second, also while it holds on a key. The
## wander is two sine waves an axis with phases worked out from `shake_seed` in this script: the same every run. The
## camera's position does not shake, so the path's clearance holds. `steady(at)` is the pose without it.
##
## Following a target: with `aim_at` set to a Node3D (a path from this node), the camera rides the keys' positions
## as before but looks at that node, `aim_offset` metres (world axes) from its origin, wherever it is that frame,
## with a level horizon. `aim_frame` says where in the picture it sits: (0.5, 0.5) the middle, (0.33, 0.5) on the left
## third; it stays there through a zoom. The keys' headings are not used then. Handheld shake goes on top. Focus keys are not
## tied to the target: a key's `focus` is still a distance in metres, whatever the camera looks at.

const STEPS_PER_SEGMENT := 256  # arc-length table resolution: cruise speed within 1% on the pool's path (64: 3%)

@export var speed := 2.0  # metres per second while cruising
@export var seconds := 0.0  # above 0: the path takes this long, holds included, and `speed` is not used
@export var ease_seconds := 1.0  # the time spent speeding up at the start and slowing down at the end
@export_range(0.0, 10.0, 0.01, "degrees") var shake := 0.0  # handheld: how far the aim wanders (0: a steady camera)
@export var shake_speed := 0.5  # wanders per second
@export var shake_seed := 1
@export var aim_at := NodePath()  # a Node3D the camera keeps looking at (empty: the keys' headings)
@export var aim_offset := Vector3.ZERO  # metres from that node's origin to the point aimed at, world axes
@export var aim_frame := Vector2(0.5, 0.5)  # where in the picture that point sits: (0, 0) top left, (1, 1) bottom right
## With `focus` keys: the share of the focus distance that stays sharp on each side of it (0.25 at 4 m: 3 to 5 m).
@export_range(0.01, 0.9) var sharp_range := 0.25

var _table_lengths := PackedFloat64Array()  # cumulative arc length at each table entry
var _table_params := PackedFloat64Array()  # the curve parameter (segment index + u) there
var _positions: Array[Vector3] = []
var _rotations: Array[Quaternion] = []
var _built_from: Array[Transform3D] = []  # the key transforms the table was built from
var _timed_from := PackedFloat64Array()  # the timing settings the spans were built from (see _timing)
var _cruise := 0.0  # metres per second between the ramps: `speed`, or what `seconds` needs
## The path in time, one entry per move or hold: [start s, end s, start m, end m, ramp s]. A move runs from one stop
## (the first key, a key with `hold`, the last key) to the next; a hold has the same distance at both ends.
var _spans: Array[PackedFloat64Array] = []
const SENSOR := Vector2(0.036, 0.024)  # metres: full frame, for `aim_through_lens`

var _sheared := false  # the camera's projection is `aim_through_lens`'s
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
	_timed_from = _timing()
	_cruise = speed
	if seconds > 0.0 and _positions.size() >= 2:
		# The time a path takes falls as the speed rises, so halving the range finds the speed that takes `seconds`
		# (not a formula: a move too short to reach full speed has a shorter ramp, which depends on the speed).
		var low := 1e-6
		var high := 1e6
		for step in 64:
			_cruise = sqrt(low * high)
			if _spans_at(_cruise)[-1][1] > seconds:
				low = _cruise
			else:
				high = _cruise
	_spans = _spans_at(_cruise)


## Metres per second between the ramps: `speed`, or the speed `seconds` needs.
func cruise_speed() -> float:
	_ensure_table()
	return _cruise


## The seconds the camera stands still on its keys (their `hold` metadata).
func held() -> float:
	var total := 0.0
	for key in keys():
		total += maxf(float(key.get_meta(&"hold", 0.0)), 0.0)
	return total


func length() -> float:
	_ensure_table()
	return _table_lengths[-1]


## Cruise at the cruise speed, plus a ramp at each end of every move (a ramp covers half the distance it would
## at full speed), plus the holds. With `seconds` set, that.
func duration() -> float:
	_ensure_table()
	return _spans[-1][1] if not _spans.is_empty() else 0.0


## The camera pose `at` seconds into the path (clamped to its start and end), handheld shake included.
func sample(at: float) -> Transform3D:
	var pose := steady(at)
	if not shake > 0.0:  # also a NaN
		return pose
	var wander := shake_at(at)
	# Turned about the camera's own axes: yaw, then pitch, then roll, each a fraction of a degree.
	pose.basis = pose.basis * Basis.from_euler(Vector3(deg_to_rad(wander.x), deg_to_rad(wander.y), deg_to_rad(wander.z)))
	return pose


## The handheld wander `at` seconds in, in degrees: pitch (x), yaw (y) and roll (z). Each of pitch and yaw stays
## within `shake`, roll within half of it.
func shake_at(at: float) -> Vector3:
	var wander := Vector3.ZERO
	for axis in 3:
		# A slow wave and a quicker, weaker one, 2.3 times as fast: the wander repeats only every 10 / shake_speed
		# seconds (20 s as set), longer than a shot.
		var slow := sin(TAU * (shake_speed * at + _phase(axis * 2)))
		var quick := sin(TAU * (shake_speed * 2.3 * at + _phase(axis * 2 + 1)))
		wander[axis] = shake * (0.65 * slow + 0.35 * quick) * (0.5 if axis == 2 else 1.0)
	return wander


## A wave's phase (0 to 1) from `shake_seed`: plain arithmetic, so it does not depend on the engine's random numbers.
func _phase(wave: int) -> float:
	return fposmod(sin(float(shake_seed) * 12.9898 + float(wave) * 78.233) * 43758.5453, 1.0)


## The pose `at` seconds in without the handheld shake: on the curve, turned as the keys say.
func steady(at: float) -> Transform3D:
	_ensure_table()
	if _positions.size() < 2:
		return Transform3D(Basis(_rotations[0]) if not _rotations.is_empty() else Basis(), last_position())
	var parameter := _parameter_at(_distance_at(clampf(at, 0.0, duration())))
	var segment := mini(int(parameter), _positions.size() - 2)
	var u := parameter - segment
	var rotation_now := _rotations[segment].spherical_cubic_interpolate(_rotations[segment + 1],
			_rotations[maxi(segment - 1, 0)], _rotations[mini(segment + 2, _rotations.size() - 1)], u)
	return _aimed(Transform3D(Basis(rotation_now.normalized()), _position_at(parameter)), at)


## The Node3D `aim_at` names, or null (not set, not in the tree, nothing there, or not a Node3D).
func aim_target() -> Node3D:
	return get_node_or_null(aim_at) as Node3D if not aim_at.is_empty() and is_inside_tree() else null


## The point the camera aims at now: the target's place plus `aim_offset`. Call it only when `aim_target()` gives a node.
func aim_point() -> Vector3:
	return aim_target().global_position + aim_offset


## `pose`, the one at `at` seconds, turned to have the target at `aim_frame`, when there is one; the horizon level.
func _aimed(pose: Transform3D, at: float) -> Transform3D:
	var target := aim_target()
	if target == null:
		return pose
	var towards := aim_point() - pose.origin
	# On top of the target there is no direction to look in, and a target at no real place (NaN) gives none
	# either: the keys' heading stays.
	if not towards.is_finite() or towards.length() < 0.01:
		return pose
	towards = towards.normalized()
	if not aim_frame.is_equal_approx(Vector2(0.5, 0.5)):
		return Transform3D(_framed(towards, at), pose.origin)
	# The horizon is level right up to vertical (within 0.08 degrees of it, where single precision gives out).
	# There no horizon is level: the keys' own "up" (which way the top of the frame points) decides.
	var up := Vector3.UP if absf(towards.dot(Vector3.UP)) < 0.999999 else pose.basis.y
	if absf(towards.dot(up)) > 0.999999:
		up = pose.basis.z
	pose.basis = Basis.looking_at(towards, up)
	return pose


## The heading, horizon level, that shows the direction `towards` at `aim_frame`: a pitch, then a turn. A level
## camera cannot show a high or low target far to the side (on a third, 60 degrees of view, 16:9: up to 70 degrees
## above or below), nor tip past straight up or down: beyond that the target slides from `aim_frame`, without a jump.
func _framed(towards: Vector3, at: float) -> Basis:
	var view := camera()
	var fov := lens_at(&"fov", at)
	var half := Vector2.ONE * tan(deg_to_rad(fov if fov > 0.0 else view.fov) / 2.0)
	var picture := view.get_viewport().get_texture().get_size()  # the pixels rendered, not the 2D size
	if view.keep_aspect == Camera3D.KEEP_WIDTH:
		half.y *= picture.y / picture.x
	else:
		half.x *= picture.x / picture.y
	# The target's direction as the camera sees it: right, up, and forward along -Z.
	var seen := Vector3((aim_frame.x * 2.0 - 1.0) * half.x, (1.0 - aim_frame.y * 2.0) * half.y, -1.0).normalized()
	var reach := Vector2(seen.y, seen.z).length()
	var pitch := clampf(asin(clampf(towards.y / reach, -1.0, 1.0)) - atan2(seen.y, -seen.z), -PI / 2.0, PI / 2.0)
	var pitched := Basis(Vector3.RIGHT, pitch) * seen
	return Basis(Vector3.UP, atan2(towards.x, towards.z) - atan2(pitched.x, pitched.z)) * Basis(Vector3.RIGHT, pitch)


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


## The key value `meta` ("fov" or "focus") `at` seconds into the path, or 0 when no key has it.
func lens_at(meta: StringName, at: float) -> float:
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
	var parameter := _parameter_at(_distance_at(clampf(at, 0.0, duration())))
	var segment := mini(int(parameter), values.size() - 2)
	var value := cubic_interpolate(values[segment], values[segment + 1], values[maxi(segment - 1, 0)],
			values[mini(segment + 2, values.size() - 1)], parameter - segment)
	# Kept between the segment's own two keys: a cubic overshoots otherwise, and two equal keys would not hold.
	return clampf(value, minf(values[segment], values[segment + 1]), maxf(values[segment], values[segment + 1]))


## Puts the path's camera where it is `at` seconds in: pose, and fov and focus when keys carry them.
func pose_camera(at: float) -> void:
	var view := camera()
	if _sheared:  # by `aim_through_lens`
		view.projection = Camera3D.PROJECTION_PERSPECTIVE
		_sheared = false
	view.global_transform = sample(at)
	var fov := lens_at(&"fov", at)
	if fov > 0.0:
		view.fov = fov
	var focus := lens_at(&"focus", at)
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


## After `pose_camera(at)`: moves the camera to sample `index` of the lens opening of an `f_stop` lens (full frame, 36 x
## 24 mm) focused where the `focus` keys say, for pictures that are averaged (accumulated depth of field). The view is
## sheared so the plane in focus stays still, and shifted within a pixel, which smooths edges there. The points are a
## low-discrepancy sequence: any 8 or more from 0 on cover the lens, 16 or more evenly. For a perspective camera. Real-time depth of field goes off.
## Returns the point on the lens in metres; nothing changes on a path without `focus` keys.
func aim_through_lens(at: float, index: int, f_stop: float) -> Vector2:
	var focus := lens_at(&"focus", at)
	if focus <= 0.0:
		return Vector2.ZERO
	var view := camera()
	_lens.dof_blur_near_enabled = false
	_lens.dof_blur_far_enabled = false
	var half_tangent := tan(deg_to_rad(view.fov) / 2.0)
	# The camera's fov is across the picture's height, or its width with KEEP_WIDTH.
	var wide := view.keep_aspect == Camera3D.KEEP_WIDTH
	var drawn := view.get_viewport().get_texture().get_size()  # the pixels rendered, not the 2D size
	var radius := (SENSOR.x if wide else SENSOR.y) / 2.0 / half_tangent / f_stop / 2.0
	var angle := TAU * fposmod(index * 0.5698402909980532, 1.0)
	var point := Vector2.from_angle(angle) * radius * sqrt(fposmod(0.5 + index * 0.7548776662466927, 1.0))
	var pixel := 2.0 * view.near * half_tangent / (drawn.x if wide else drawn.y)
	var within := Vector2(fposmod(0.5 + index * 0.8191725133961645, 1.0), fposmod(0.5 + index * 0.6710436067037893, 1.0))
	view.set_frustum(2.0 * view.near * half_tangent, -point * view.near / focus + (within - Vector2(0.5, 0.5)) * pixel,
			view.near, view.far)
	_sheared = true
	view.global_position += view.global_basis.orthonormalized() * Vector3(point.x, point.y, 0.0)
	return point


## Puts back the camera attributes `pose_camera` replaced for a focus key (the harness calls it after playing).
func release_camera() -> void:
	if _sheared:
		camera().projection = Camera3D.PROJECTION_PERSPECTIVE
		_sheared = false
	if _lens != null:
		camera().attributes = _lens_before
		_lens = null
		_lens_before = null


## Why the path cannot play, or "" when it can.
func problem() -> String:
	if seconds <= 0.0 and not (speed > 0.0 and is_finite(speed)):  # with `seconds` set the speed is not used
		return "speed must be above 0 (got %s)" % speed
	if not (shake >= 0.0 and shake <= 10.0):
		return "shake must be 0 to 10 degrees (got %s)" % shake
	if shake > 0.0 and not (shake_speed > 0.0 and is_finite(shake_speed)):
		return "shake_speed must be above 0 (got %s)" % shake_speed
	if not aim_at.is_empty() and is_inside_tree() and aim_target() == null:
		return "aim_at: no Node3D at %s" % aim_at
	if aim_target() != null and (aim_target() == self or is_ancestor_of(aim_target())):
		return "aim_at: %s is this path or part of it: the camera cannot look at itself" % aim_at
	if not aim_offset.is_finite():
		return "aim_offset must be three numbers (got %s)" % aim_offset
	if not (aim_frame.x >= 0.0 and aim_frame.x <= 1.0 and aim_frame.y >= 0.0 and aim_frame.y <= 1.0):
		return "aim_frame must be two numbers from 0 to 1 (got %s)" % aim_frame
	if aim_target() != null and not aim_frame.is_equal_approx(Vector2(0.5, 0.5)) \
			and camera().projection != Camera3D.PROJECTION_PERSPECTIVE:
		return "aim_frame needs a perspective camera"
	if not (ease_seconds >= 0.0 and is_finite(ease_seconds)):
		return "ease_seconds must be 0 or above (got %s)" % ease_seconds
	if keys().size() < 2:
		return "a path needs at least 2 keys (got %d)" % keys().size()
	if length() <= 0.0:
		return "the keys are all at one place"
	if not (seconds >= 0.0 and is_finite(seconds)):
		return "seconds must be 0 (use speed) or above (got %s)" % seconds
	for key in keys():  # before held(): a hold that is not a number would make it one
		var hold := float(key.get_meta(&"hold", 0.0))
		if not (hold >= 0.0 and is_finite(hold)):
			return "key %s: hold must be 0 s or above (got %s)" % [key.name, key.get_meta(&"hold")]
	if seconds > 0.0 and seconds <= held():
		return "seconds (%s) must be longer than the holds on the keys (%s s)" % [seconds, held()]
	if seconds > 0.0 and absf(duration() - seconds) > 1e-3:  # outside the speeds the search covers (1e-6 to 1e6 m/s)
		return "seconds (%s) cannot be met: the path would take %s s" % [seconds, duration()]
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


## The time at which the camera reaches key `index` (on the way, its pose is that key's position). For a key
## with a hold, the start of the hold.
func key_time(index: int) -> float:
	_ensure_table()
	var distance := _table_lengths[index * STEPS_PER_SEGMENT]
	for span in _spans:
		if distance > span[3]:
			continue
		var run := span[3] - span[2]
		var along := distance - span[2]
		var ramp := span[4]
		if run <= 0.0 or along <= 0.0:
			return span[0]
		if along < _cruise * ramp * 0.5:
			return span[0] + sqrt(2.0 * ramp * along / _cruise)
		if along > run - _cruise * ramp * 0.5:
			return span[1] - sqrt(maxf(2.0 * ramp * (run - along) / _cruise, 0.0))
		return span[0] + along / _cruise + ramp * 0.5
	return duration()


func _ensure_table() -> void:
	# A key moved, came or went, or the timing changed.
	if _table_lengths.is_empty() or _key_transforms() != _built_from or _timing() != _timed_from:
		rebuild()


func _key_transforms() -> Array[Transform3D]:
	var found: Array[Transform3D] = []
	for key in keys():
		found.append(key.global_transform)
	return found


## Everything the spans depend on besides the key transforms: speed, seconds, ease_seconds and each key's hold.
func _timing() -> PackedFloat64Array:
	var found := PackedFloat64Array([speed, seconds, ease_seconds])
	for key in keys():
		found.append(float(key.get_meta(&"hold", 0.0)))
	return found


## The spans (see _spans) at cruise speed `cruise`. A move too short to reach full speed eases all the way.
func _spans_at(cruise: float) -> Array[PackedFloat64Array]:
	var spans: Array[PackedFloat64Array] = []
	var clock := 0.0
	var from := 0.0
	var all := keys()
	for index in all.size():
		var at := _table_lengths[index * STEPS_PER_SEGMENT]
		var hold := maxf(float(all[index].get_meta(&"hold", 0.0)), 0.0)
		if index > 0 and (hold > 0.0 or index == all.size() - 1):
			var ramp := minf(ease_seconds, (at - from) / cruise)
			var took := (at - from) / cruise + ramp
			spans.append(PackedFloat64Array([clock, clock + took, from, at, ramp]))
			clock += took
			from = at
		if hold > 0.0:
			spans.append(PackedFloat64Array([clock, clock + hold, at, at, 0.0]))
			clock += hold
	return spans


## Distance travelled at `at` seconds: in a move the speed rises linearly over the first ramp and falls over the
## last; in a hold the camera stays where it is.
func _distance_at(at: float) -> float:
	for span in _spans:
		if at > span[1]:
			continue
		var run := span[3] - span[2]
		var local := maxf(at - span[0], 0.0)
		var ramp := span[4]
		if run <= 0.0:
			return span[2]
		if ramp <= 0.0:
			return span[2] + _cruise * local
		if local < ramp:
			return span[2] + _cruise * local * local / (2.0 * ramp)
		if local > span[1] - span[0] - ramp:
			var left := span[1] - at
			return span[3] - _cruise * left * left / (2.0 * ramp)
		return span[2] + _cruise * (local - ramp * 0.5)
	return _table_lengths[-1]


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
