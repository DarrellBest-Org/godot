extends SceneTree
# Walks a character over a course and writes what it did, frame by frame, for measure.py:
#   godot --headless --fixed-fps 60 --path . --script course.gd -- out.json [seed=N] [property=value ...]
# Without a seed it is the fixed course below; with one, 25 random legs. Properties are those of MotionMatcher or
# MotionDatabase, such as foot_lock=0.

const TOES := ["LeftToes", "RightToes"]
const JOINTS := ["Hips", "Head", "LeftHand", "RightHand", "LeftFoot", "RightFoot", "LeftLowerLeg", "RightLowerLeg"]

# Seconds, metres per second, heading in degrees.
var legs := [
	[1.5, 0.0, 0.0], [3.5, 1.4, 0.0], [3.0, 1.4, 90.0], [2.0, 0.0, 90.0], [3.0, 1.4, 180.0], [3.0, 1.4, 225.0],
	[3.0, 1.4, 60.0], [2.0, 0.0, 60.0], [2.5, 1.4, 60.0], [1.5, 3.0, 0.0], [2.0, 1.4, 0.0], [2.5, 0.0, 0.0],
]
var actor := Node3D.new()
var skeleton: Skeleton3D
var database := MotionDatabase.new()
var matcher := MotionMatcher.new()
var out_path := ""
var time := 0.0
var total := 0.0
var starts := []
var frames := []


static func data_file(file: String) -> String:
	return ProjectSettings.globalize_path("res://").path_join("../../data/motion_matching").path_join(file).simplify_path()


static func tags_by_name(library: AnimationLibrary) -> Dictionary:
	var tags := {}
	for animation in library.get_animation_list():
		tags[animation] = ["idle", "walk", "run", "turn", "crouch"].filter(func(tag): return tag in String(animation))
	return tags


func _initialize() -> void:
	var arguments := OS.get_cmdline_user_args()
	out_path = arguments[0]
	skeleton = load(data_file("motion_skeleton.scn")).instantiate()
	database.animation_library = load(data_file("motion_library.res"))
	database.animation_tags = tags_by_name(database.animation_library)
	matcher.excluded_tags = ["crouch"]
	for argument in arguments.slice(1):
		var pair := argument.split("=")
		if pair[0] == "seed":
			make_random_legs(int(pair[1]))
		else:
			(matcher if pair[0] in matcher else database).set(pair[0], float(pair[1]))
	assert(database.build(skeleton) == OK)
	matcher.database = database
	skeleton.add_child(matcher)
	actor.add_child(skeleton)
	root.add_child(actor)
	matcher.modification_processed.connect(record)
	for leg in legs:
		starts.append(total)
		total += leg[0]


func make_random_legs(random_seed: int) -> void:
	var random := RandomNumberGenerator.new()
	random.seed = random_seed
	legs = []
	var heading := 0.0
	for i in 25:
		heading += random.randf_range(-180, 180) if random.randf() < 0.6 else random.randf_range(-40, 40)
		legs.append([random.randf_range(0.4, 3.0), [0.0, 0.0, 0.8, 1.2, 1.4, 1.4, 1.4, 1.8, 2.8][random.randi() % 9], heading])


func _process(delta: float) -> bool:
	var left := time
	matcher.desired_velocity = Vector3.ZERO
	for leg in legs:
		if left < leg[0]:
			matcher.desired_velocity = Vector3.BACK.rotated(Vector3.UP, deg_to_rad(leg[2])) * leg[1]
			break
		left -= leg[0]
	time += delta
	if time > total:
		var file := FileAccess.open(out_path, FileAccess.WRITE)
		file.store_string(JSON.stringify({"frames": frames, "starts": starts, "searches": matcher.get_search_count()}))
		file.close()
		return true
	return false


func joint(bone: String) -> Vector3:
	return skeleton.global_transform * skeleton.get_bone_global_pose(skeleton.find_bone(bone)).origin


# The pose can only be seen while the skeleton's modifiers run.
func record() -> void:
	if matcher.get_current_frame() < 0:
		return
	var contacts := database.get_frame_contacts(matcher.get_current_frame())
	var ahead := matcher.predict(1.0).origin
	var position := skeleton.global_position
	var feet := []
	for foot in 2:
		var toe := joint(TOES[foot])
		feet.append([toe.x, toe.y, toe.z, matcher.has_foot_contact(foot), bool(contacts >> foot & 1)])
	frames.append({
		"time": time, "position": [position.x, position.z], "in_1s": [ahead.x, ahead.z], "feet": feet,
		"joints": JOINTS.map(func(bone): var at := joint(bone); return [at.x, at.y, at.z]),
		"animation": matcher.get_current_animation(),
	})
