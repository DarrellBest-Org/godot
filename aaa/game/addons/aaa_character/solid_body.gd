class_name AaaSolidBody
extends SkeletonModifier3D
## Keeps the arms out of the trunk, the head and the legs, where an animation made for somebody else, or two that are mixed,
## would push them in. An upper arm that hangs in the side of the chest swings out at the shoulder, with the whole arm, just
## as far as that takes. Then forearm and hand come to lie on the body: elbow, wrist and the hand's direction change as little as
## that takes. An arm that touches nothing is left exactly as it is. It remembers on which side of a leg a hand is, so a hand
## that the animation leads through a leg slides over it, and it gives way a moment before it touches. `AaaBody` has one,
## from the outline that `build_body.py` measured (`tubes`, `forearm`, `hands`). Before `AaaForearms` and `PoseDriver3D`.
## An engine that has `LimbCollisionSolver3D` (`aaa/4.7`) does the work itself, much faster; elsewhere this script does.

const ROUNDS := 8
const CAP := 2.0  # where a tube ends, one metre from its end lets a point be this many metres deep
const WRIST := 0.95  # the most (radians) that it bends a wrist, unless the pose bends it further: 54 degrees, as in daily life
const LEAN := 1.1  # the most (radians) that a hand turns in the wrist to lie on the body
const HOME := 0.12  # seconds in which most of the way back to the animation is done
const AHEAD := 0.08  # seconds that an arm looks ahead, and takes to give way
const CUT := 0.3  # metres that a hand moves in one frame only when the animation jumps
const ROOM := 0.05  # metres that a push moves an arm at most before what is near it is looked for again
const TRUNK: Array[String] = ["Spine", "Chest", "UpperChest"]  # what an upper arm is kept out of
const BESIDE: Array[float] = [0.5, 0.65, 0.8, 0.95]  # where along the upper arm; above that lies the armpit, where they always touch
const SWING := 0.18  # the most (radians) that an upper arm swings away from the trunk: 10 degrees, still an arm that hangs
const NEARLY := 0.04  # metres from the trunk at which an arm is watched in every frame
const START := 150.0  # and how fast (metres a second, every second) it speeds up only then: twice a boxer's punch

## For each bone the tube of skin around it: `low` and `high` along the bone, whether it `ends` there, and `far`, how far
## out the skin is.
var tubes := {}:
	set(value):
		tubes = value
		_of = null
## How thick the forearm is from elbow to wrist (metres).
var forearm := PackedFloat32Array([0.045, 0.045, 0.038, 0.03, 0.027]):
	set(value):
		forearm = value
		_of = null
		_limbs_of = null
## Balls that fill the left and the right hand: for each its bone, where it is from there, and its radius.
var hands := [[], []]:
	set(value):
		hands = value
		_of = null
		_limbs_of = null
## Works out only one frame in so many, for people farther away. In between an arm is on its way to where it was pushed.
var every := 1
## Which clothes the body wears of those that its tubes know, such as "suit".
var worn: Array = []:
	set(value):
		worn = value
		_of = null
## Room (metres) that stays between the arms and the body, for clothes that its tubes do not know.
@export_range(-0.02, 0.05, 0.001, "suffix:m") var gap := 0.002
## How much farther (metres) than its skin the upper arm reaches, for a loose sleeve.
@export_range(0.0, 0.05, 0.001, "suffix:m") var sleeve := 0.0
## How fast (metres a second) an arm goes back to where the animation has it, and slides over the body on its way there.
## 0 for at once: each frame then stands for itself, without a memory.
@export_range(0.0, 10.0, 0.1, "suffix:m/s") var quickest := 1.0
## How much of each of the sliders' shapes the body has, as `AaaBodySliders.strengths()` says it: its tubes know the shapes.
var strengths := {}:
	set(value):
		strengths = value
		_of = null

## Whether the engine does the work, if it can. Only to compare the two.
var in_engine := ClassDB.class_exists("LimbCollisionSolver3D"):
	set(value):
		in_engine = value and ClassDB.class_exists("LimbCollisionSolver3D")
		_of = null
		_limbs_of = null
## How much of the way out of the chest an upper arm swings. `AaaBody` fades it out for somebody far away.
var swing := 1.0
## In how many frames it looks once where on the trunk each upper arm touches. In the others it goes by that place alone, which takes
## half as long and comes out the same. `AaaBody` sets it by the distance: it is most of what this costs in a crowd.
var swing_every := 1
## Set by `AaaBody` for somebody far away: it does nothing then, and `active` and `influence` stay as they were set.
var resting := false

static var _made := 0

var _solver: RefCounted  # a `LimbCollisionSolver3D`
var _limbs_of: Skeleton3D  # whose arms it knows

var _turn := 0  # which of `every` frames this is
var _since := 0.0  # seconds since an arm was last worked out
var _of: Skeleton3D
var _solids: Array[Dictionary] = []
var _swung: Array[Quaternion] = []  # how far each upper arm was last swung, as the bone above it has it
var _touch: Array[int] = []  # where it then touched the trunk, first and after that: which part, times 4, and which place along it; -1 for far from it
var _bent: Array[Quaternion] = []  # how shoulders and elbows were bent in the last two frames, before any of this
var _swings := 0
var _trunk: Array[Trunk] = []  # those of them that an upper arm is kept out of
var _arms: Array[Dictionary] = []


func _init() -> void:
	_made += 1
	_swings = _made
	_turn = _made  # so that not everybody has the same frame


## Forgets where the arms were, for a pose that has nothing to do with the last one.
func settle() -> void:
	for arm in _arms:
		for what: String in ["goal", "pose", "step", "last", "now"]:  # without "now", the next frame is not skipped
			arm.erase(what)
	for solid in _solids:
		solid.erase("pose")
	_since = 0.0
	_touch.clear()
	if _solver != null:
		_solver.reset()


func _find(rig: Skeleton3D) -> void:
	_of = rig
	_solids.clear()
	_trunk.clear()
	_touch.clear()  # those were for a body of another shape
	var before := _arms
	_arms = []
	for bone: String in tubes:
		var at := rig.find_bone(bone)
		if at < 0:
			continue
		var tube: Dictionary = tubes[bone]
		var far := PackedFloat32Array()
		var most := 0.0
		for row: Array in tube.far:
			far.append_array(PackedFloat32Array(row))
		var high := float(tube.high)
		var columns: int = tube.far[0].size()
		for shape: String in tube.get("shapes", {}):
			var much: float = strengths.get(shape, 0.0)
			if much > 0.0:
				var change: Dictionary = tube.shapes[shape]
				high += much * change.longer
				for i in far.size():
					far[i] = maxf(far[i] + much * change.far[i / columns][i % columns], 0.0)
		var cloth := PackedFloat32Array()
		cloth.resize(far.size())
		for part: String in worn:
			if part in tube.get("worn", {}):
				for i in far.size():
					cloth[i] = maxf(cloth[i], tube.worn[part][i / columns][i % columns])
		for i in far.size():
			far[i] += cloth[i]
		for value in far:
			most = maxf(most, value)
		var bent: Array[PackedFloat32Array] = []  # with the knee at a right angle, and closed further
		var angles := PackedFloat32Array()
		for knee: Array in tube.get("bent", []):
			angles.append(deg_to_rad(knee[0]))
			bent.append(PackedFloat32Array())
			for row: Array in knee[1]:
				bent[-1].append_array(PackedFloat32Array(row))
		# The farthest that the skin is at any height between two rows, all around: past that nothing need be looked up.
		var rim := PackedFloat32Array()
		for row in tube.far.size():
			var widest := 0.0
			for column in columns:
				var more := 0.0
				for table in bent:
					more = maxf(more, table[row * columns + column])
				widest = maxf(widest, far[row * columns + column] + more)
			if row > 0:
				rim[row - 1] = maxf(rim[row - 1], widest)
			rim.append(widest)
		_solids.append({
			"rim": rim,
			"bent": bent, "below": rig.find_bone(bone.replace("Upper", "Lower")), "angles": angles, "bend": 0.0,
			"bone": at, "low": float(tube.low), "high": high, "ends": bool(tube.ends), "round": "Leg" in bone,
			"far": far, "rows": tube.far.size(), "columns": columns, "most": most + (0.03 if not bent.is_empty() else 0.0),
		})
		if bone in TRUNK:
			_trunk.append(Trunk.new(_solids[-1]))
	for k in 2:
		var side: String = ["Left", "Right"][k]
		var bones := ["UpperArm", "LowerArm", "Hand"].map(func(n: String) -> int: return rig.find_bone(side + n))
		if bones.min() < 0:
			continue
		var balls := []
		for ball: Array in hands[k]:
			if rig.find_bone(ball[0]) >= 0:
				balls.append([rig.find_bone(ball[0]), Vector3(ball[1], ball[2], ball[3]), float(ball[4])])
		var arm := {"bones": bones, "balls": balls}
		if before.size() > _arms.size():  # the same arm on a body of another shape
			arm.merge(before[_arms.size()])
		_arms.append(arm)
	_tell(rig)


## Hands the outline to the engine. What it remembers of the arms stays as long as they are the same.
func _tell(rig: Skeleton3D) -> void:
	if not in_engine:
		_solver = null
		return
	if _solver == null:
		_solver = ClassDB.instantiate("LimbCollisionSolver3D")
		_solver.max_end_bend = WRIST
		_limbs_of = null
	_solver.clear_tubes()
	for solid in _solids:
		var tube: int = _solver.add_tube(solid.bone, solid.low, solid.high, solid.columns, solid.far, solid.ends, solid.round)
		if not solid.bent.is_empty() and solid.below >= 0:
			_solver.set_tube_bend(tube, solid.below, solid.angles[0], solid.bent[0], solid.angles[-1], solid.bent[-1])
	if rig == _limbs_of:
		return
	_limbs_of = rig
	_solver.clear_limbs()
	for arm in _arms:
		var limb: int = _solver.add_limb(arm.bones[0], arm.bones[1], arm.bones[2], forearm)
		for ball: Array in arm.balls:
			_solver.add_limb_ball(limb, ball[0], ball[1], ball[2])


func _process_modification_with_delta(delta: float) -> void:
	if resting:
		return
	var rig := get_skeleton()
	if rig == null or tubes.is_empty():
		return
	if rig != _of:
		_find(rig)
	_mind_cuts(rig, delta)
	_swing(rig)
	if _solver != null:
		_solver.margin = gap
		_solver.return_speed = quickest
		_solver.interval = every
		_solver.solve(rig, delta)
		return
	_since += delta
	if delta > 0.0:
		_turn = (_turn + 1) % every
	if (_turn > 0 or (every > 1 and delta == 0.0)) and _arms.all(func(arm: Dictionary) -> bool: return arm.has("now")):
		for arm in _arms:
			_push(rig, arm, arm.by, _turn % every)
		return
	_place(rig, _since)
	for arm in _arms:
		_clear(rig, arm, _since)
	_since = 0.0


## Starts anew when the animation jumps. That has to be seen before the upper arms are swung: with the swing, a jump can look
## like a very fast movement, and a hand is then thrown on by it. This runs for everybody in every frame, so it only reads how
## shoulder and elbow are bent, which does not make the skeleton work out its bones, and looks closer when that changes fast.
func _mind_cuts(rig: Skeleton3D, delta: float) -> void:
	if delta <= 0.0 or swing <= 0.0:
		return
	var known := _bent.size() == 4 * _arms.size()
	if not known:
		_bent.resize(4 * _arms.size())
	var most := minf(CUT, START * delta * delta)  # metres
	var little := most * most / 24.0  # a hand is at most 0.85 metres from the shoulder: turned by less, it moves half of that
	var cut := false
	for a in _arms.size():
		var bones: Array = _arms[a].bones
		var upper := rig.get_bone_pose_rotation(bones[0])
		var lower := rig.get_bone_pose_rotation(bones[1])
		var i := 4 * a  # how both were a frame ago, and the frame before that
		if known and (1.0 - absf(upper.dot(_bent[i])) > little or 1.0 - absf(lower.dot(_bent[i + 1])) > little):
			var arm := rig.get_bone_rest(bones[1]).origin
			var fore := rig.get_bone_rest(bones[2]).origin
			var before := _bent[i] * (arm + _bent[i + 1] * fore)
			var step := upper * (arm + lower * fore) - before
			var went := before - _bent[i + 2] * (arm + _bent[i + 3] * fore)
			if step.length() > CUT or (step - went).length() > most:
				cut = true
		_bent[i + 2] = _bent[i] if known and not cut else upper
		_bent[i + 3] = _bent[i + 1] if known and not cut else lower
		_bent[i] = upper
		_bent[i + 1] = lower
	if cut:
		settle()


## A tube of the trunk, with nothing to look up by name: this runs for everybody in every frame.
class Trunk:
	var bone: int
	var low: float
	var high: float
	var cap: float  # above which height its end lets a point be only so deep, or INF
	var most: float
	var far: PackedFloat32Array
	var rim: PackedFloat32Array
	var rows: int
	var columns: int
	var back: Transform3D
	var turn: Basis
	var seen := false  # whether those two are of this frame

	func _init(solid: Dictionary) -> void:
		bone = solid.bone
		low = solid.low
		high = solid.high
		cap = high if solid.ends else INF
		most = solid.most
		far = solid.far
		rim = solid.rim
		rows = solid.rows
		columns = solid.columns


## Swings the upper arms out of the trunk. How far depends on nothing but the pose, and changes as evenly.
func _swing(rig: Skeleton3D) -> void:
	if swing <= 0.0 or _trunk.is_empty():
		return
	_swings += 1
	var full := swing_every <= 1 or _swings % swing_every == 0 or _touch.size() != 2 * _arms.size()
	if full:
		_touch.resize(2 * _arms.size())
		_touch.fill(-1)
	for part in _trunk:
		part.seen = false
	var thick := forearm[0] + sleeve + gap
	_swung.resize(_arms.size())
	for a in _arms.size():
		_swung[a] = _needed(rig, a, thick, full)
	# Both at the end: the skeleton goes over its bones after each change.
	for a in _arms.size():
		if _swung[a] != Quaternion.IDENTITY:
			var bone: int = _arms[a].bones[0]
			rig.set_bone_pose_rotation(bone, _swung[a] * rig.get_bone_pose_rotation(bone))


## How far an upper arm has to swing, as the bone above it has it. If not [param full] it looks only where the arm touched the
## trunk, or was nearest to it, when it last looked everywhere.
func _needed(rig: Skeleton3D, a: int, thick: float, full: bool) -> Quaternion:
	if not full and _touch[2 * a] < 0:
		return Quaternion.IDENTITY
	var bones: Array = _arms[a].bones
	var from := rig.get_bone_global_pose(bones[0]).origin
	var along := rig.get_bone_global_pose(bones[1]).origin - from
	var way := along
	for i in 2:
		var most := Vector3.ZERO  # how far the elbow has to go, as the tube has it
		var by: Trunk = null
		var longest := -NEARLY if full else -INF
		var left := 15  # which of the four places no tube has had yet
		var known := -1 if full else _touch[2 * a + i]
		if not full and known < 0:
			known = _touch[2 * a]
		for p in _trunk.size() if full else 1:
			var part := _trunk[p if full else known >> 2]
			if not part.seen:
				var pose := rig.get_bone_global_pose(part.bone)
				part.back = pose.affine_inverse()
				part.turn = pose.basis.orthonormalized()
				part.seen = true
			var start := part.back * from
			var step := part.back.basis * way
			for k in 4:
				if not full and k != known & 3:
					continue
				var at := BESIDE[k]
				var level := start.y + step.y * at
				if full:
					if left & (1 << k) == 0 or level < part.low or level > part.high:
						continue
					left &= ~(1 << k)
				else:
					level = clampf(level, part.low, part.high)
				var x := start.x + step.x * at
				var z := start.z + step.z * at
				var away := sqrt(x * x + z * z)
				if part.most + thick - away <= longest * at:
					continue
				var row := (level - part.low) / (part.high - part.low) * (part.rows - 1)
				if part.rim[mini(int(row), part.rows - 2)] + thick - away <= longest * at:
					continue
				var column := fposmod(atan2(x, z) / TAU, 1.0) * part.columns
				var deep := minf(_at(part.far, row, column, part.rows, part.columns) + thick - away, (part.cap - level) * CAP) / at
				if deep > longest:
					longest = deep
					by = part
					if full:
						_touch[2 * a + i] = p << 2 | k
					most = Vector3(x, 0.0, z) * (deep / away) if away > 1e-4 else Vector3.BACK * deep
			if left == 0:
				break
		if by == null or longest <= 0.0:
			break
		way = (way + by.turn * most).normalized() * along.length()
	if way == along:
		return Quaternion.IDENTITY
	var angle := along.angle_to(way)
	if angle < 1e-4:
		return Quaternion.IDENTITY
	var turn := Quaternion(along.cross(way).normalized(), swing * angle / pow(1.0 + pow(angle / SWING, 4.0), 0.25))
	var parent := rig.get_bone_global_pose(rig.get_bone_parent(bones[0])).basis.get_rotation_quaternion()
	return (parent.inverse() * turn * parent).normalized()


func _place(rig: Skeleton3D, delta := 1.0) -> void:
	for solid in _solids:
		var pose := rig.get_bone_global_pose(solid.bone)
		if delta > 0.0 or not solid.has("pose"):
			solid.was = solid.get("pose", pose)
		solid.pose = pose
		_bend(rig, solid)


## How much of what a bent knee adds to the thigh is there in the pose of now.
func _bend(rig: Skeleton3D, solid: Dictionary) -> void:
	if not solid.bent.is_empty():
		var angle := rig.get_bone_pose_rotation(solid.below).angle_to(rig.get_bone_rest(solid.below).basis.get_rotation_quaternion())
		solid.bend = smoothstep(0.0, solid.angles[0], angle)
		solid.closed = clampf(inverse_lerp(solid.angles[0], solid.angles[-1], angle), 0.0, 1.0) if solid.bent.size() > 1 else 0.0


## Where the body is, `later` frames from now if it goes on as it does.
func _look(later: float) -> void:
	for solid in _solids:
		var pose: Transform3D = solid.pose
		if later > 0.0:
			pose = (solid.was as Transform3D).interpolate_with(pose, 1.0 + later)
		solid.back = pose.affine_inverse()
		solid.turn = pose.basis.orthonormalized()


func _clear(rig: Skeleton3D, arm: Dictionary, delta: float) -> void:
	var upper := rig.get_bone_global_pose(arm.bones[0])
	var lower := rig.get_bone_global_pose(arm.bones[1])
	var hand := rig.get_bone_global_pose(arm.bones[2])
	arm.shoulder = upper.origin
	arm.long = [upper.origin.distance_to(lower.origin), lower.origin.distance_to(hand.origin)]
	arm.from_wrist = PackedVector3Array()
	arm.reach = 0.05
	for ball: Array in arm.balls:
		arm.from_wrist.append(rig.get_bone_global_pose(ball[0]) * (ball[1] as Vector3) - hand.origin)
		arm.reach = maxf(arm.reach, arm.from_wrist[-1].length())
	arm.ahead = hand.basis.y.normalized()  # to the fingertips
	arm.wide = 0.0  # of a ball around the hand, whose middle is halfway to its fingertips
	for k in arm.balls.size():
		arm.wide = maxf(arm.wide, arm.from_wrist[k].distance_to(arm.ahead * arm.reach * 0.5) + arm.balls[k][2])
	var pose: Array[Vector3] = [lower.origin, hand.origin, hand.origin + arm.ahead * arm.reach]
	var by: Array[Vector3] = [Vector3.ZERO, Vector3.ZERO, Vector3.ZERO]  # how far elbow, wrist and fingertips move
	var jumped := arm.has("pose") and _jumps(arm, pose[1], delta)
	if quickest > 0.0 and arm.has("goal") and delta == 0.0:  # the skeleton is brought up to date within a frame
		for k in 3:
			by[k] = arm.by[k]
		_look(0.0)
		_solve(arm, pose, by)
		arm.by = by
	elif quickest > 0.0 and arm.has("goal") and not jumped:
		# Where they will have to be: from where they had to be, on the way back to where the animation has them.
		var later := AHEAD / delta
		var then: Array[Vector3] = []
		for k in 3:
			then.append(pose[k] + (pose[k] - arm.pose[k]) * later)
			var off: Vector3 = arm.goal[k]
			by[k] = off - (off * (1.0 - exp(-delta / HOME))).limit_length(quickest * delta) if off.length() > 1e-4 else Vector3.ZERO
		var on := upper.origin
		arm.shoulder += (on - arm.was) * later
		_look(later)
		_solve(arm, then, by)
		arm.shoulder = on
		arm.goal = by.duplicate()
		# A spring that is as late as that is early.
		var fades := exp(-2.0 / AHEAD * delta)
		for k in 3:
			var off: Vector3 = arm.by[k] - by[k]
			var step: Vector3 = (arm.speed[k] + off * 2.0 / AHEAD) * delta
			arm.speed[k] = (arm.speed[k] - step * 2.0 / AHEAD) * fades
			by[k] = by[k] + (off + step) * fades
			if by[k].length() < 1e-4 and arm.goal[k] == Vector3.ZERO:
				by[k] = Vector3.ZERO
		# What still touches has to give way now.
		var eased := by.duplicate()
		_look(0.0)
		_solve(arm, pose, by)
		for k in 3:
			arm.speed[k] += (by[k] - eased[k]) * 0.5 / delta
	else:
		_look(0.0)
		_solve(arm, pose, by)
		arm.goal = by.duplicate()
		arm.speed = [Vector3.ZERO, Vector3.ZERO, Vector3.ZERO]
	arm.by = by
	if delta > 0.0 or not arm.has("pose"):
		arm.step = pose[1] - arm.pose[1] if arm.has("pose") and not jumped else Vector3.ZERO
		arm.pose = pose
		arm.was = upper.origin
	arm.last = arm.get("now", by)
	arm.now = by.duplicate()
	_push(rig, arm, by, 0)


## Moves elbow, wrist and fingertips by so much, or on the way there from the last time: `step` counts the frames since.
func _push(rig: Skeleton3D, arm: Dictionary, by: Array[Vector3], step: int) -> void:
	if every > 1 and arm.has("last"):
		by = by.duplicate()
		for k in 3:
			by[k] = (arm.last[k] as Vector3).lerp(by[k], (step + 1.0) / every)
	if by[0] == Vector3.ZERO and by[1] == Vector3.ZERO and by[2] == Vector3.ZERO:
		return
	var upper := rig.get_bone_global_pose(arm.bones[0])
	var lower := rig.get_bone_global_pose(arm.bones[1])
	var hand := rig.get_bone_global_pose(arm.bones[2])
	var ahead := hand.basis.y.normalized()
	var pose: Array[Vector3] = [lower.origin, hand.origin, hand.origin + ahead * arm.reach]
	var up := rig.get_bone_global_pose(rig.get_bone_parent(arm.bones[0])).basis.get_rotation_quaternion()
	var shoulder := upper.origin
	var elbow := pose[0] + by[0]
	var wrist := pose[1] + by[1]
	var first := Quaternion((pose[0] - shoulder).normalized(), (elbow - shoulder).normalized()) * upper.basis.get_rotation_quaternion()
	var second := Quaternion((pose[1] - pose[0]).normalized(), (wrist - elbow).normalized()) * lower.basis.get_rotation_quaternion()
	var third := Quaternion(ahead, (pose[2] + by[2] - wrist).normalized()) * hand.basis.get_rotation_quaternion()
	rig.set_bone_pose_rotation(arm.bones[0], up.inverse() * first)
	rig.set_bone_pose_rotation(arm.bones[1], first.inverse() * second)
	rig.set_bone_pose_rotation(arm.bones[2], second.inverse() * third)


## Whether a hand is somewhere else than an arm could have brought it since the last frame.
func _jumps(arm: Dictionary, wrist: Vector3, delta: float) -> bool:
	var step: Vector3 = wrist - arm.pose[1]
	return step.length() > CUT or (delta > 0.0 and (step - arm.get("step", Vector3.ZERO)).length() > START * delta * delta)


## Changes `by`, how far elbow, wrist and fingertips are from `pose`, until the arm is out of the body.
func _solve(arm: Dictionary, pose: Array[Vector3], by: Array[Vector3]) -> void:
	var shoulder: Vector3 = arm.shoulder
	var ahead: Vector3 = arm.ahead
	var reach: float = arm.reach
	var first: float = arm.long[0]
	var second: float = arm.long[1]
	var balls: PackedVector3Array = arm.from_wrist
	var elbow := pose[0] + by[0]
	var wrist := pose[1] + by[1]
	var tip := pose[2] + by[2]
	var beside: Array[Dictionary] = []  # what the forearm can touch
	var around: Array[Dictionary] = []  # and the hand
	var wide: float = arm.wide
	var still := by[0] == Vector3.ZERO and by[1] == Vector3.ZERO and by[2] == Vector3.ZERO
	for i in ROUNDS:
		var moved := false
		if i == 0 or not beside.is_empty() or not around.is_empty():
			beside = _near(0.5 * (elbow + wrist), 0.5 * second + forearm[0] + gap)
			around = _near(0.5 * (wrist + tip), wide + gap)
		if beside.is_empty() and around.is_empty() and still:
			break
		for t in forearm.size():
			var at := t / (forearm.size() - 1.0)
			var push := _out(beside, elbow.lerp(wrist, at), forearm[t] + gap)
			if push != Vector3.ZERO:
				moved = true
				var share := (1.0 - at) * (1.0 - at) + at * at
				elbow += push * (1.0 - at) / share
				wrist += push * at / share
				tip += push * at / share
		var turn := Quaternion(ahead, (tip - wrist).normalized())
		for k in balls.size():
			var push := _out(around, wrist + turn * balls[k], arm.balls[k][2] + gap)
			if push != Vector3.ZERO:
				moved = true
				var at := clampf(balls[k].dot(ahead) / reach, 0.0, 1.0)
				var share := (1.0 - at) * (1.0 - at) + at * at
				wrist += push * (1.0 - at) / share
				tip += push * at / share
				turn = Quaternion(ahead, (tip - wrist).normalized())
		if not moved and (still or i > 0):
			break
		still = false
		# Bones keep their lengths, and the wrist bends only so far.
		var away := shoulder.distance_to(wrist)
		if away > 0.999 * (first + second):
			var back := (shoulder - wrist) * (1.0 - 0.999 * (first + second) / away)
			wrist += back
			tip += back
		for k in 3:
			elbow = wrist + (elbow - wrist).normalized() * second
			elbow = shoulder + (elbow - shoulder).normalized() * first
		var kept := elbow + (wrist - elbow).normalized() * second
		tip += kept - wrist
		wrist = kept
		var way := (tip - wrist).normalized()
		var lean := ahead.angle_to(way)
		if lean > LEAN:
			way = ahead.slerp(way, LEAN / lean)
		var fore := (wrist - elbow).normalized()
		var fold := fore.angle_to(way)
		var most := maxf(WRIST, (pose[1] - pose[0]).angle_to(ahead))
		if fold > most:
			way = fore.slerp(way, most / fold)
		tip = wrist + way * reach
	if still:
		return
	by[0] = elbow - pose[0]
	by[1] = wrist - pose[1]
	by[2] = tip - pose[2]


## The solids that a ball of this size can touch, with some room for what it is pushed in one go.
func _near(point: Vector3, thick: float) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for solid in _solids:
		var at: Vector3 = solid.back * point
		var level := clampf(at.y, solid.low, solid.high)
		if absf(at.y - level) < thick + ROOM and at.distance_to(Vector3(0.0, level, 0.0)) < solid.most + thick + ROOM:
			out.append(solid)
	return out


## The way out of the body for a ball at a point of the skeleton's space, or zero.
func _out(solids: Array[Dictionary], point: Vector3, thick: float) -> Vector3:
	var out := Vector3.ZERO
	for solid in solids:
		var at: Vector3 = solid.back * (point + out)
		var deep := _depth(solid, at, thick)
		if deep > 0.0:
			var away := Vector3(at.x, 0.0, at.z)
			if solid.round:
				away.y = at.y - clampf(at.y, solid.low, solid.high)
			away = away.normalized() if away.length_squared() > 1e-8 else Vector3.BACK
			out += (solid.turn as Basis) * away * deep
	return out


func _depth(solid: Dictionary, at: Vector3, thick: float) -> float:
	var level := clampf(at.y, solid.low, solid.high)
	var over := at.y - level
	if over != 0.0 and not solid.round:
		return 0.0
	var flat := Vector2(at.x, at.z).length()
	var away := sqrt(flat * flat + over * over)
	if away > solid.most + thick:
		return 0.0
	var row: float = (level - solid.low) / (solid.high - solid.low) * (solid.rows - 1)
	if away > solid.rim[mini(int(row), solid.rows - 2)] + thick:
		return 0.0
	var n: int = solid.columns
	var column := fposmod(atan2(at.x, at.z) / TAU, 1.0) * n
	var skin := _at(solid.far, row, column, solid.rows, n)
	if solid.bend > 0.0:
		var more := _at(solid.bent[0], row, column, solid.rows, n)
		if solid.closed > 0.0:
			more = lerpf(more, _at(solid.bent[-1], row, column, solid.rows, n), solid.closed)
		skin += solid.bend * more
	var deep: float = skin + thick - away
	return minf(deep, (solid.high - at.y) * CAP) if solid.ends and not solid.round else deep


## Between the four nearest values of a table around a tube.
static func _at(table: PackedFloat32Array, row: float, column: float, rows: int, n: int) -> float:
	var r := mini(int(row), rows - 2)
	var c := int(column) % n
	var d := (c + 1) % n
	var part := column - floorf(column)
	return lerpf(lerpf(table[r * n + c], table[r * n + d], part), lerpf(table[(r + 1) * n + c], table[(r + 1) * n + d], part), row - r)


## How deep (metres) the deepest point of an arm is in the body, as this sees it. 0 is the left arm, 1 the right.
func deepest(which: int) -> float:
	var rig := get_skeleton()
	if rig != _of:
		_find(rig)
	if _solver != null:
		_solver.margin = gap
		return _solver.get_limb_depth(rig, which)
	for solid in _solids:
		solid.back = rig.get_bone_global_pose(solid.bone).affine_inverse()
		_bend(rig, solid)
	var arm := _arms[which]
	var points := []
	var elbow := rig.get_bone_global_pose(arm.bones[1]).origin
	var wrist := rig.get_bone_global_pose(arm.bones[2]).origin
	for t in forearm.size():
		points.append([elbow.lerp(wrist, t / (forearm.size() - 1.0)), forearm[t]])
	for ball: Array in arm.balls:
		points.append([rig.get_bone_global_pose(ball[0]) * (ball[1] as Vector3), ball[2]])
	var most := 0.0
	for solid in _solids:
		for point: Array in points:
			most = maxf(most, _depth(solid, solid.back * point[0], point[1] + gap))
	return most
