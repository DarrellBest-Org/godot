extends Node3D
## Textures and buffers that are freed soon after their upload. The engine must not hand a freed one to the driver, which
## crashes on it or not as it likes. The Vulkan validation layer always notices: run with --gpu-validation.

const FRAMES := 240
const THREADS := 3
const KINDS: Array[String] = ["texture", "volume", "array", "cubemap", "buffer"]


class ErrorCounter extends Logger:
	var count := 0

	func _log_error(_function: String, _file: String, _line: int, code: String, rationale: String, _editor_notify: bool,
			_error_type: int, _script_backtraces: Array[ScriptBacktrace]) -> void:
		if (code + rationale).contains("VUID") or (code + rationale).contains("Validation"):
			count += 1


var _errors := ErrorCounter.new()
var _device := RenderingServer.get_rendering_device()
var _kinds := KINDS
var _threads: Array[Thread] = []
var _running := true
var _lock := Mutex.new()
var _uploads: Array = [] # RID, frame to free it in.
var _frame := 0
var _count := 0


func _ready() -> void:
	OS.add_logger(_errors)
	var camera := Camera3D.new()
	add_child(camera)
	if OS.has_environment("KIND"):
		_kinds = [OS.get_environment("KIND")]
	for i in THREADS:
		var thread := Thread.new()
		thread.start(_upload_on_thread.bind(i))
		_threads.append(thread)


func _process(_delta: float) -> void:
	_frame += 1
	if _is_time_to_upload():
		for i in 4:
			_upload(randi())
	RenderingServer.call_on_render_thread(_free_old.bind(_frame))
	if _frame == FRAMES:
		_running = false
		for thread in _threads:
			thread.wait_to_finish()
		RenderingServer.call_on_render_thread(_free_old.bind(FRAMES * 2))
	if _frame == FRAMES + 10:
		print("%d uploads. %s" % [_count, "OK" if _errors.count == 0 else "FAIL: %d validation errors" % _errors.count])
		get_tree().quit(mini(_errors.count, 1))


func _upload_on_thread(seed_value: int) -> void:
	var random := RandomNumberGenerator.new()
	random.seed = seed_value
	while _running:
		if _is_time_to_upload():
			_upload(random.randi())
		OS.delay_usec(500)


# With breaks, so that a part of an upload that the engine lost sight of comes up when its texture is long gone.
func _is_time_to_upload() -> bool:
	return _frame % 16 < 8


func _upload(random: int) -> void:
	var rid := _create(_kinds[random % _kinds.size()], 16 << ((random >> 8) % 3))
	_lock.lock()
	_uploads.append([rid, _frame + (random >> 16) % 4])
	_count += 1
	_lock.unlock()


func _create(kind: String, size: int) -> RID:
	var data := PackedByteArray()
	if kind == "buffer":
		data.resize(size * 1024)
		return _device.vertex_buffer_create(data.size(), data)
	var format := RDTextureFormat.new()
	format.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
	format.width = size
	format.height = size
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	match kind:
		"volume":
			format.texture_type = RenderingDevice.TEXTURE_TYPE_3D
			format.depth = 8
		"array":
			format.texture_type = RenderingDevice.TEXTURE_TYPE_2D_ARRAY
			format.array_layers = 8
		"cubemap":
			format.texture_type = RenderingDevice.TEXTURE_TYPE_CUBE
			format.array_layers = 6
	data.resize(size * size * format.depth * 4)
	var layers: Array[PackedByteArray] = []
	for i in format.array_layers:
		layers.append(data)
	return _device.texture_create(format, RDTextureView.new(), layers)


func _free_old(frame: int) -> void:
	_lock.lock()
	var kept: Array = []
	for upload: Array in _uploads:
		if upload[1] <= frame:
			_device.free_rid(upload[0])
		else:
			kept.append(upload)
	_uploads = kept
	_lock.unlock()
