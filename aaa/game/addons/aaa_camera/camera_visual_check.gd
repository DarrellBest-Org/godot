extends SceneTree
const Brain := preload("res://addons/aaa_camera/camera_brain.gd")
const Follow := preload("res://addons/aaa_camera/follow_rig.gd")
const Orbit := preload("res://addons/aaa_camera/orbit_rig.gd")
func _initialize() -> void:
	_run.call_deferred()
func _box(world: Node3D, p: Vector3, size: Vector3, c: Color) -> void:
	var body := StaticBody3D.new()
	body.position = p
	var shape := CollisionShape3D.new()
	var b := BoxShape3D.new()
	b.size = size
	shape.shape = b
	body.add_child(shape)
	var mesh := MeshInstance3D.new()
	var m := BoxMesh.new()
	m.size = size
	mesh.mesh = m
	var mat := StandardMaterial3D.new()
	mat.albedo_color = c
	mesh.material_override=mat
	body.add_child(mesh)
	world.add_child(body)
func _run() -> void:
	var world := Node3D.new()
	root.add_child(world)
	_box(world, Vector3(0,-0.25,0), Vector3(22,0.5,32), Color(0.28,0.33,0.4))
	_box(world, Vector3(-2.6,1.4,1), Vector3(0.3,2.8,12), Color(0.52,0.32,0.18))
	_box(world, Vector3(2.6,1.4,1), Vector3(0.3,2.8,12), Color(0.52,0.32,0.18))
	_box(world, Vector3(0,1.4,4), Vector3(5,2.8,0.3), Color(0.52,0.32,0.18))
	var env := WorldEnvironment.new()
	env.environment=Environment.new()
	env.environment.background_mode=Environment.BG_COLOR
	env.environment.background_color=Color(0.18,0.26,0.4)
	env.environment.ambient_light_source=Environment.AMBIENT_SOURCE_COLOR
	env.environment.ambient_light_color=Color(0.85,0.9,1.0)
	env.environment.ambient_light_energy=0.7
	world.add_child(env)
	var light := DirectionalLight3D.new()
	light.rotation_degrees=Vector3(-45,-25,0)
	light.light_energy=1.6
	world.add_child(light)
	var target := Node3D.new()
	target.position=Vector3(0,0,3.0)
	world.add_child(target)
	var mesh := MeshInstance3D.new()
	mesh.position.y=0.9
	var cap := CapsuleMesh.new()
	cap.radius=0.36
	cap.height=1.8
	mesh.mesh=cap
	var mat:=StandardMaterial3D.new()
	mat.albedo_color=Color(0.2,0.65,0.9)
	mesh.material_override=mat
	target.add_child(mesh)
	var cam := Camera3D.new()
	world.add_child(cam)
	cam.current=true
	var brain:=Brain.new()
	brain.manual_step=true
	brain.camera=cam
	brain.default_blend_duration=0.55
	world.add_child(brain)
	var follow:=Follow.new()
	follow.target=target
	follow.distance=3.2
	follow.pivot_offset=Vector3(0,1.3,0)
	brain.add_child(follow)
	var orbit:=Orbit.new()
	orbit.target=target
	orbit.distance=3.4
	orbit.pivot_offset=Vector3(0,1.3,0)
	orbit.active=false
	brain.add_child(orbit)
	await physics_frame
	await physics_frame
	brain.snap_to_active()
	var blocked:=0
	var casts:=0
	var blends:=0
	for i in 360:
		if i < 200:
			target.position.z=3.0-float(i)/60.0*1.6
		if i==200:
			follow.active=false
			orbit.active=true
			orbit.set_angles(0.0, deg_to_rad(-10.0),true)
		if i>=200:
			orbit.add_look_input(0.017,0.0)
		if i==280:
			brain.add_trauma(0.5)
		brain.step(1.0/60.0)
		if brain.wall_avoid.last_blocked:
			blocked+=1
		casts=maxi(casts,brain.last_frame_shape_casts)
		if brain.is_blending():
			blends+=1
		await process_frame
	print("CAMERA VISUAL ",JSON.stringify({"frames":360,"wall_blocked_frames":blocked,"max_casts":casts,"blend_frames":blends,"device":RenderingServer.get_video_adapter_name()}))
	quit()
