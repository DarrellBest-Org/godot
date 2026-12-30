extends SceneTree
const VehicleSetup := preload("res://addons/aaa_vehicle/vehicle_setup.gd")
const Vehicle := preload("res://addons/aaa_vehicle/vehicle.gd")
func _initialize() -> void:
	_run.call_deferred()
func _run() -> void:
	var args:=OS.get_cmdline_user_args()
	var hz:=int(args[0])
	var visual:=args.size()>1
	Engine.physics_ticks_per_second=hz
	Engine.max_physics_steps_per_frame=maxi(16,int(hz/10))
	var arena:=Node3D.new()
	root.add_child(arena)
	var floor_body:=StaticBody3D.new()
	var col:=CollisionShape3D.new()
	col.shape=WorldBoundaryShape3D.new()
	floor_body.add_child(col)
	arena.add_child(floor_body)
	var setup:=VehicleSetup.new()
	var car:=Vehicle.new()
	car.setup=setup
	car.position=Vector3(0,setup.static_ride_height_m()+0.02,0)
	car.can_sleep=false
	arena.add_child(car)
	car.set_controls(0.0,1.0,0.0)
	var cam:Camera3D
	var label:Label
	if visual:
		var ground:=MeshInstance3D.new()
		var ground_mesh:=PlaneMesh.new()
		ground_mesh.size=Vector2(30,400)
		ground.mesh=ground_mesh
		var gm:=StandardMaterial3D.new()
		gm.albedo_color=Color(0.25,0.28,0.30)
		ground.material_override=gm
		ground.position.z=-100
		arena.add_child(ground)
		for k in 40:
			var mark:=MeshInstance3D.new()
			var bm:=BoxMesh.new()
			bm.size=Vector3(0.18,0.01,2)
			mark.mesh=bm
			mark.position=Vector3(2.2,0.01,10-float(k)*6)
			var white:=StandardMaterial3D.new()
			white.albedo_color=Color(0.9,0.9,0.9)
			mark.material_override=white
			arena.add_child(mark)
		var chassis:=MeshInstance3D.new()
		var cm:=BoxMesh.new()
		cm.size=Vector3(1.7,0.55,3.6)
		chassis.mesh=cm
		var body_mat:=StandardMaterial3D.new()
		body_mat.albedo_color=Color(0.12,0.45,0.72)
		chassis.material_override=body_mat
		car.add_child(chassis)
		var cabin:=MeshInstance3D.new()
		var cab:=BoxMesh.new()
		cab.size=Vector3(1.3,0.45,1.5)
		cabin.mesh=cab
		cabin.position=Vector3(0,0.5,0.1)
		cabin.material_override=body_mat
		car.add_child(cabin)
		var env:=WorldEnvironment.new()
		env.environment=Environment.new()
		env.environment.background_mode=Environment.BG_COLOR
		env.environment.background_color=Color(0.25,0.38,0.55)
		env.environment.ambient_light_source=Environment.AMBIENT_SOURCE_COLOR
		env.environment.ambient_light_color=Color(0.8,0.9,1)
		env.environment.ambient_light_energy=0.8
		arena.add_child(env)
		var light:=DirectionalLight3D.new()
		light.rotation_degrees=Vector3(-50,-30,0)
		light.light_energy=1.5
		arena.add_child(light)
		cam=Camera3D.new()
		arena.add_child(cam)
		cam.current=true
		label=Label.new()
		label.position=Vector2(30,30)
		label.add_theme_font_size_override("font_size",36)
		root.add_child(label)
		for _i in 3:
			await process_frame
	for _s in roundi(hz*0.5):
		if visual:
			_view(cam,label,car,"READY")
		await physics_frame
	car.set_controls(1,0,0)
	var accel_ticks:=0
	while car.speed_mps<100.0/3.6 and accel_ticks < hz*15:
		if visual:
			_view(cam,label,car,"ACCELERATE")
		await physics_frame
		accel_ticks+=1
	var start_speed:=car.speed_mps
	var start_pos:=car.global_position
	car.set_controls(0,1,0)
	var brake_ticks:=0
	while car.speed_mps>0.2 and brake_ticks<hz*15:
		if visual:
			_view(cam,label,car,"BRAKE")
		await physics_frame
		brake_ticks+=1
	var distance:=car.global_position.distance_to(start_pos)
	print("CROSS RATE BRAKE ",JSON.stringify({"hz":hz,"accel_s":float(accel_ticks)/hz,"start_kmh":start_speed*3.6,"stop_kmh":car.speed_mps*3.6,"brake_m":distance,"predicted_m":setup.predicted_braking_distance_m(start_speed*3.6,9.8),"finite":car.global_position.is_finite(),"brake_s":float(brake_ticks)/hz}))
	if visual:
		for _i in 30:
			_view(cam,label,car,"STOPPED  |  %.1f m" % distance)
			await physics_frame
	quit()
func _view(cam:Camera3D,label:Label,car:Vehicle,phase:String) -> void:
	cam.global_position=car.global_position+Vector3(6,4,7)
	cam.look_at(car.global_position+Vector3(0,0.6,0))
	label.text="%s   %.1f km/h" % [phase,car.speed_mps*3.6]
