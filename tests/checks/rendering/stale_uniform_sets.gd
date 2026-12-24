extends Node3D
## Two ways a uniform set was used after it was gone:
## - Particles whose shader starts to use USERDATA while they are out of view get new buffers when they come back.
## - Sets left in UniformSetCacheRD at exit are freed after the cache itself, which crashed.

const PLAIN := "shader_type particles;
void start() { TRANSFORM = EMISSION_TRANSFORM; }
"
const WITH_USERDATA := "shader_type particles;
void start() { TRANSFORM = EMISSION_TRANSFORM; USERDATA1 = vec4(1.0); }
"
const COMPUTE := "#version 450
layout(local_size_x = 1) in;
layout(set = 0, binding = 0) buffer Block { float values[]; } block;
void main() { block.values[0] = 1.0; }
"
const LEFT_SETS := 16


class ErrorCounter extends Logger:
	var count := 0

	func _log_error(_function: String, _file: String, _line: int, code: String, _rationale: String, _editor_notify: bool,
			_error_type: int, _script_backtraces: Array[ScriptBacktrace]) -> void:
		if code.contains("uniform_set"):
			count += 1


var _errors := ErrorCounter.new()
var _camera := Camera3D.new()
var _shader := Shader.new()
var _frame := 0


func _ready() -> void:
	OS.add_logger(_errors)
	_camera.position.z = 5.0
	add_child(_camera)

	_shader.code = PLAIN
	var material := ShaderMaterial.new()
	material.shader = _shader
	var particles := GPUParticles3D.new()
	particles.process_material = material
	particles.draw_pass_1 = BoxMesh.new()
	add_child(particles)

	RenderingServer.call_on_render_thread(_leave_sets_in_the_cache)


func _process(_delta: float) -> void:
	_frame += 1
	match _frame:
		15:
			_camera.rotation.y = PI
		20:
			_shader.code = WITH_USERDATA
		30:
			_camera.rotation.y = 0.0
		60:
			print("OK" if _errors.count == 0 else "FAIL: %d uniform set errors" % _errors.count)
			get_tree().quit(mini(_errors.count, 1))


func _leave_sets_in_the_cache() -> void:
	var rd := RenderingServer.get_rendering_device()
	var source := RDShaderSource.new()
	source.source_compute = COMPUTE
	var shader := rd.shader_create_from_spirv(rd.shader_compile_spirv_from_source(source))
	for i in LEFT_SETS:
		var uniform := RDUniform.new()
		uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		uniform.add_id(rd.storage_buffer_create(16))
		UniformSetCacheRD.get_cache(shader, 0, [uniform])
