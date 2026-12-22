extends RefCounted
## What is printed on the litter, as layers of one grey texture (white: bare paper, black: full ink), drawn when first
## needed and shared by every field. Nothing in it can be read: words are rows of strokes shaped like letters.

enum Layer { NEWS_FRONT, NEWS_INNER, LETTER, FORM, CARTON }
const LAYERS := 5
const WIDTH := 1024
const HEIGHT := 1024
const INK := 0.16

static var _shared: Texture2DArray


static func texture() -> Texture2DArray:
	if _shared == null:
		var rng := RandomNumberGenerator.new()
		rng.seed = 5
		var images: Array[Image] = []
		for layer in LAYERS:
			var image := Image.create_empty(WIDTH, HEIGHT, false, Image.FORMAT_L8)
			image.fill(Color.WHITE)
			match layer:
				Layer.NEWS_FRONT, Layer.NEWS_INNER:
					# Two pages side by side: the sheet is a whole spread.
					for page in 2:
						_news_page(image, rng, Rect2i(page * 512 + 26, 34, 460, 956), layer == Layer.NEWS_FRONT and page == 1)
				Layer.LETTER:
					_letter(image, rng)
				Layer.FORM:
					_form(image, rng)
				Layer.CARTON:
					_carton(image)
			image.generate_mipmaps()
			images.append(image)
		_shared = Texture2DArray.new()
		_shared.create_from_images(images)
	return _shared


static func _bar(image: Image, x: int, y: int, width: int, height: int, ink: float) -> void:
	image.fill_rect(Rect2i(x, y, width, height), Color(ink, ink, ink))


## One line of made-up words from `x` to `end`; `tall` is the height of a small letter (pixels). `stretch` is how much
## wider a letter is than on a square page.
static func _words(image: Image, rng: RandomNumberGenerator, x: int, end: int, y: int, tall: int, stroke: int, stretch: float) -> void:
	var at := x
	while at < end:
		for letter in rng.randi_range(2, 9):
			var wide := maxi(stroke + 1, roundi(tall * rng.randf_range(0.5, 0.95) * stretch))
			if at + wide >= end:
				return
			var shape := rng.randi() % 6
			var up := maxi(1, tall / 2) if shape < 2 else 0
			var down := maxi(1, tall / 2) if shape == 2 else 0
			_bar(image, at, y - up, stroke, tall + up + down, INK)
			if shape != 1:
				_bar(image, at + wide - stroke, y, stroke, tall, INK)
				_bar(image, at, y if shape % 2 == 0 else y + tall - stroke, wide, stroke, INK)
			at += wide + maxi(1, stroke)
		at += maxi(2, roundi(tall * 0.8 * stretch))


## A picture as newsprint shows one: soft greys, darker below, with a few big shapes.
static func _picture(image: Image, rng: RandomNumberGenerator, at: Rect2i) -> void:
	var noise := FastNoiseLite.new()
	noise.seed = rng.randi()
	noise.frequency = 0.011
	noise.fractal_octaves = 3
	var horizon := rng.randf_range(0.4, 0.65)
	for y in range(0, at.size.y, 2):
		for x in range(0, at.size.x, 2):
			var down := float(y) / at.size.y
			var grey := 0.62 + 0.45 * noise.get_noise_2d(x, y * 0.7) - 0.3 * smoothstep(horizon - 0.02, horizon + 0.05, down + 0.25 * noise.get_noise_1d(x * 1.5))
			grey = clampf(grey + (0.06 if (x / 2 + y / 2) % 2 == 0 else -0.06), INK, 0.92)
			_bar(image, at.position.x + x, at.position.y + y, 2, 2, grey)


static func _news_page(image: Image, rng: RandomNumberGenerator, page: Rect2i, front: bool) -> void:
	var top := page.position.y
	if front:
		_words(image, rng, page.position.x + 30, page.end.x - 20, top + 24, 44, 11, 1.0)
		top += 104
	_bar(image, page.position.x, top - 10, page.size.x, 2, INK)
	var columns := 4
	var gutter := 12
	var wide := (page.size.x - gutter * (columns - 1)) / columns
	var filled := PackedInt32Array([top, top, top, top])
	# Stories: a headline over some of the columns, now and then a picture, then text.
	var block := 0
	while block < 12:
		block += 1
		var first := 0
		for column in columns:
			if filled[column] < filled[first]:
				first = column
		var span := 1
		var want := rng.randi_range(1, 3 if block > 1 else 4)
		while span < want and first + span < columns and filled[first + span] <= filled[first] + 6:
			span += 1
		var y := filled[first]
		if y > page.end.y - 60:
			break
		var x := page.position.x + first * (wide + gutter)
		var across := span * wide + (span - 1) * gutter
		var size := [9, 13, 18, 24][span - 1] as int
		for line in 2 if span < 4 else 1:
			_words(image, rng, x, x + across - rng.randi_range(0, across / 3), y + size / 2 + 2, size, maxi(2, size / 4), 0.8)
			y += roundi(size * 1.9)
		y += 4
		if span > 1 and rng.randf() < 0.75:
			var tall := mini(roundi(across * rng.randf_range(0.5, 0.75)), page.end.y - y - 10)
			if tall > 30:
				_picture(image, rng, Rect2i(x, y, across, tall))
				y += tall + 8
		var bottom := mini(y + rng.randi_range(90, 260), page.end.y)
		if page.end.y - bottom < 60:
			bottom = page.end.y
		for column in span:
			var left := x + column * (wide + gutter)
			var line := y
			while line < bottom - 5:
				var paragraph_end := rng.randf() < 0.14
				_words(image, rng, left, left + (wide if not paragraph_end else rng.randi_range(wide / 3, wide)), line, 3, 1, 1.0)
				line += 8
			filled[first + column] = bottom + 14
		_bar(image, x, bottom + 5, across, 1, 0.45)


static func _letter(image: Image, rng: RandomNumberGenerator) -> void:
	# The sheet is 210 x 297 mm on a square layer: letters are drawn 1.4 times too wide.
	_words(image, rng, 110, 420, 90, 12, 3, 1.4)
	_bar(image, 110, 124, 800, 2, 0.4)
	for line in 4:
		_words(image, rng, 110, 330 + rng.randi_range(-60, 60), 170 + line * 17, 6, 1, 1.4)
	var y := 280
	while y < 780:
		for line in rng.randi_range(3, 8):
			_words(image, rng, 110, 910 - (rng.randi_range(0, 60)), y, 6, 1, 1.4)
			y += 17
		_words(image, rng, 110, rng.randi_range(300, 700), y, 6, 1, 1.4)
		y += 36


static func _form(image: Image, rng: RandomNumberGenerator) -> void:
	_words(image, rng, 90, 600, 70, 13, 4, 1.4)
	for row in 27:
		var y := 130 + row * 30
		_bar(image, 90, y, 850, 1, 0.45)
		if row < 26:
			if row % 7 == 0:
				_bar(image, 90, y, 850, 30, 0.8)
			_words(image, rng, 100, rng.randi_range(200, 380), y + 12, 6, 1, 1.4)
			for column in 3:
				if rng.randf() < 0.6:
					_words(image, rng, 420 + column * 180, 480 + column * 180, y + 12, 6, 1, 1.4)
	for x: int in [90, 400, 580, 760, 939]:
		_bar(image, x, 130, 1, 781, 0.45)


## Handling marks for one panel of a carton: arrows up over a bar, a glass, a ruled label.
static func _carton(image: Image) -> void:
	for arrow in 2:
		var x := 130 + arrow * 120
		for row in 70:
			_bar(image, x - row * 45 / 70, 150 + row, row * 90 / 70 + 1, 1, INK)
		_bar(image, x - 17, 220, 34, 110, INK)
	_bar(image, 80, 345, 220, 14, INK)
	for row in 90:  # a wine glass: bowl, stem, foot
		var half := roundi(48.0 * sqrt(1.0 - pow(row / 90.0, 2.0)))
		_bar(image, 470 - half, 150 + row, half * 2, 1, INK)
	_bar(image, 464, 235, 12, 90, INK)
	_bar(image, 430, 325, 80, 14, INK)
	var rng := RandomNumberGenerator.new()
	rng.seed = 9
	for line in 3:
		_words(image, rng, 620, 960, 170 + line * 60, 22, 6, 1.0)
	_bar(image, 80, 700, 330, 3, INK)
	_bar(image, 80, 880, 330, 3, INK)
	_bar(image, 80, 700, 3, 183, INK)
	_bar(image, 408, 700, 3, 183, INK)
	for line in 4:
		_words(image, rng, 100, 390, 726 + line * 38, 12, 3, 1.0)
