extends Node
## A picture or an array handed to the renderer must arrive as it was at that moment, also when the script writes into the
## same one right after. With the renderer on its own thread it used to read what was written later, or half of it.
## Fonts do this with every new letter. Prints SHARED VALUES OK or FAIL.

const ROUNDS := 20
const SIDE := 64
const COUNT := 64
const SHADER := "shader_type canvas_item;\nuniform vec4 colors[64];\nvoid fragment() { COLOR = colors[int(UV.x * 64.0)]; }"

var _image := Image.create_empty(SIDE, SIDE, false, Image.FORMAT_RGBA8)
var _texture: ImageTexture
var _colors := PackedColorArray()
var _generic: Array[Color] = []


func _ready() -> void:
	_image.fill(Color.WHITE)
	_texture = ImageTexture.create_from_image(_image)
	_colors.resize(COUNT)
	_generic.resize(COUNT)

	var viewport := SubViewport.new()
	viewport.size = Vector2i(SIDE, SIDE * 3)
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(viewport)
	var picture := TextureRect.new()
	picture.texture = _texture
	viewport.add_child(picture)
	var packed := _strip(viewport, 1)
	var generic := _strip(viewport, 2)
	var wrong := {"picture": 0, "packed array": 0, "array": 0}

	for i in ROUNDS:
		var right := Color.GREEN if i % 2 == 0 else Color.BLUE
		# The renderer is kept busy, so everything below waits in its queue.
		RenderingServer.call_on_render_thread(OS.delay_msec.bind(20))
		_paint(right)
		_texture.update(_image)
		packed.set_shader_parameter(&"colors", _colors)
		generic.set_shader_parameter(&"colors", _generic)
		_paint(Color.RED)
		for frame in 4: # A picture can belong to an earlier frame.
			await RenderingServer.frame_post_draw
		var seen := viewport.get_texture().get_image()
		for part: int in wrong.size():
			for x in SIDE:
				if not seen.get_pixel(x, part * SIDE + SIDE / 2).is_equal_approx(right):
					wrong[wrong.keys()[part]] += 1
					break

	var failed := false
	for part: String in wrong:
		print("%s: %d of %d rounds did not show what was handed over" % [part, wrong[part], ROUNDS])
		failed = failed or wrong[part] > 0
	print("SHARED VALUES %s" % ("FAIL" if failed else "OK"))
	get_tree().quit(1 if failed else 0)


func _paint(color: Color) -> void:
	_image.fill(color)
	for i in COUNT:
		_colors[i] = color
		_generic[i] = color


func _strip(viewport: Viewport, row: int) -> ShaderMaterial:
	var rect := ColorRect.new()
	rect.position.y = row * SIDE
	rect.size = Vector2(SIDE, SIDE)
	var material := ShaderMaterial.new()
	material.shader = Shader.new()
	material.shader.code = SHADER
	rect.material = material
	viewport.add_child(rect)
	return material
