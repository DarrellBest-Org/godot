extends SceneTree
# Times a crowd, everything on the CPU included: prediction, search, poses, foot lock and the skeletons.
#   godot --headless --fixed-fps 60 --path . --script bench.gd -- <characters> [library.res skeleton.scn [seconds]]
# With seconds, only so much of the library is used, taken evenly from all of it. The test data by default.

const Course := preload("res://course.gd")

var matchers: Array[MotionMatcher] = []
var frame := 0
var begin := 0
var frame_times := []
var search_times := []


func _initialize() -> void:
	var arguments := OS.get_cmdline_user_args()
	var library: AnimationLibrary = load(arguments[1] if arguments.size() > 1 else Course.data_file("motion_library.res"))
	var scene: PackedScene = load(arguments[2] if arguments.size() > 2 else Course.data_file("motion_skeleton.scn"))
	if arguments.size() > 3:
		library = take(library, float(arguments[3]))
	var database := MotionDatabase.new()
	database.animation_library = library
	var skeleton: Skeleton3D = scene.instantiate()
	var before := Time.get_ticks_usec()
	database.build(skeleton)
	print("%d frames, %.0f s of motion, %.2f MB, built in %.0f ms" % [
		database.get_frame_count(), database.get_duration(), database.get_memory_usage() / 1048576.0, (Time.get_ticks_usec() - before) / 1000.0])
	skeleton.free()
	for i in int(arguments[0]):
		var actor := Node3D.new()
		var matcher := MotionMatcher.new()
		matcher.database = database
		actor.add_child(scene.instantiate())
		actor.get_child(0).add_child(matcher)
		actor.position = Vector3(i % 10, 0, i / 10) * 3
		root.add_child(actor)
		matchers.append(matcher)


func take(library: AnimationLibrary, seconds: float) -> AnimationLibrary:
	var total := 0.0
	for animation in library.get_animation_list():
		total += library.get_animation(animation).length
	var result := AnimationLibrary.new()
	var owed := 0.0
	for animation in library.get_animation_list():
		owed += library.get_animation(animation).length * seconds / total
		if owed > 0.0:
			result.add_animation(animation, library.get_animation(animation))
			owed -= library.get_animation(animation).length
	return result


func _process(_delta: float) -> bool:
	var now := Time.get_ticks_usec()
	if frame > 60: # From the end of the last call to here, a whole frame went by.
		frame_times.append((now - begin) / 1000.0)
		for matcher in matchers:
			search_times.append(matcher.get_last_search_usec())
	frame += 1
	if frame > 760:
		frame_times.sort()
		search_times.sort()
		print("%d characters: %.2f ms a frame, 95th percentile %.2f. Search %d us, 95th percentile %d, 99th %d." % [
			matchers.size(), frame_times[frame_times.size() / 2], frame_times[frame_times.size() * 95 / 100],
			search_times[search_times.size() / 2], search_times[search_times.size() * 95 / 100], search_times[search_times.size() * 99 / 100]])
		return true
	if frame % 40 == 1:
		for i in matchers.size():
			var heading := float((i * 37 + frame * 13) % 628) / 100.0
			matchers[i].desired_velocity = Vector3.BACK.rotated(Vector3.UP, heading) * [0.0, 1.4, 1.4, 3.0][(i + frame / 40) % 4]
	begin = Time.get_ticks_usec()
	return false
