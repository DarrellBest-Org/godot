extends Node3D
# Other threads make and free things while the thread that draws looks through a large scene with visible particles.
# It must not run their commands before it is done. SECONDS=<n> runs longer than 10 s.

const BUILDERS := 3
const THINGS_EACH := 3000
const CHANGES_A_FRAME := 4000

var stop := false


func _ready() -> void:
	var camera := Camera3D.new()
	add_child(camera)
	camera.look_at_from_position(Vector3(0, 9, 14), Vector3(0, 0, -4))
	var box := BoxMesh.new()
	# Enough out of sight that several threads look through the scene.
	for i in 20000:
		var thing := MeshInstance3D.new()
		thing.mesh = box
		thing.position = Vector3((i % 200 - 100) * 2.0, 0.0, 400.0 + i / 200 * 2.0)
		add_child(thing)
	for i in 200:
		var particles := GPUParticles3D.new()
		particles.amount = 8
		particles.process_material = ParticleProcessMaterial.new()
		particles.draw_pass_1 = box
		particles.transform_align = GPUParticles3D.TRANSFORM_ALIGN_Z_BILLBOARD
		particles.position = Vector3(i % 20 - 10, 0, -(i / 20) * 2.0)
		add_child(particles)

	var builders: Array[Thread] = []
	for i in BUILDERS:
		builders.append(Thread.new())
		builders[i].start(_make_and_free.bind(box.get_rid(), get_world_3d().scenario))
	var seconds := int(OS.get_environment("SECONDS")) if OS.has_environment("SECONDS") else 10
	var until := Time.get_ticks_msec() + seconds * 1000
	var frames := 0
	while Time.get_ticks_msec() < until:
		await get_tree().process_frame
		frames += 1
	stop = true
	var made := 0
	for builder in builders:
		made += builder.wait_to_finish()
	print("OK: %d things made and freed in %d frames" % [made, frames])
	get_tree().quit()


func _make_and_free(mesh: RID, scenario: RID) -> int:
	var mine: Array[RID] = []
	for i in THINGS_EACH:
		mine.append(RenderingServer.instance_create2(mesh, scenario))
	var made := 0
	var at := 0
	var frame := -1
	var in_frame := 0
	while not stop:
		if Engine.get_process_frames() != frame:
			frame = Engine.get_process_frames()
			in_frame = 0
		if in_frame >= CHANGES_A_FRAME:
			OS.delay_usec(100)
			continue
		for i in 10:
			RenderingServer.free_rid(mine[at])
			mine[at] = RenderingServer.instance_create2(mesh, scenario)
			RenderingServer.instance_set_transform(mine[at], Transform3D(Basis(), Vector3(at % 20 - 10, 0, -at / 20 % 20)))
			at = (at + 7) % THINGS_EACH
		in_frame += 10
		made += 10
		OS.delay_usec(1000)
	for thing in mine:
		RenderingServer.free_rid(thing)
	return made
