class_name ADLViewer
extends Control
## Picture browser for Hi-Res Adventure disk images: The Dark Crystal (Apple II
## or Atari 8-bit) and Ulysses and the Golden Fleece (Apple II):
## title screens and every room picture, with the room's description. ←/→ browse,
## PgUp/PgDn jump by 10, Home/End go to the first/last picture, C toggles mixed
## colors, S cycles the scale (1x, or 2x/4x with smoothed lines: ADLUpscale), Esc
## goes back.

signal closed

var game_dir := ""

## Blend dither patterns into the solid colors they show on a real screen.
## Static so the choice is kept while the program runs.
static var mixed_colors := false
## 1, 2 or 4. Main sets it from the browser's scaler when the viewer opens.
static var picture_scale := 1
const SCALES = [1, 2, 4]

## ADLHiRes6 (The Dark Crystal) or ADLHiRes4 (Ulysses)
var game
var index := 0
var _screens := {} # entry index -> A2Hires or A8Hires
var _cache := {} # "index:mixed" -> ImageTexture
var _color_opt: OptionButton
var _scale_opt: OptionButton
var _texture_rect: TextureRect
var _aspect: AspectRatioContainer
var _title: Label
var _description: Label

# The Apple II screen (280x192) filled a 4:3 monitor, so its dots are a bit narrow.
# Atari mode F pixels are the same width (half a color clock).
const PIXEL_ASPECT = (4.0 / 3.0) / (280.0 / 192.0)

func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	focus_mode = Control.FOCUS_ALL

	var bg = ColorRect.new()
	bg.color = Color.BLACK
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(bg)

	var margin = MarginContainer.new()
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 12)
	add_child(margin)

	var box = VBoxContainer.new()
	box.add_theme_constant_override("separation", 8)
	margin.add_child(box)

	var top = HBoxContainer.new()
	box.add_child(top)
	var back = Button.new()
	back.text = "Back"
	back.focus_mode = Control.FOCUS_NONE
	back.pressed.connect(func(): closed.emit())
	top.add_child(back)
	_title = Label.new()
	_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_title.clip_text = true
	_title.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	top.add_child(_title)
	top.add_child(_caption("Colors:"))
	_color_opt = OptionButton.new()
	_color_opt.tooltip_text = "Dots: Apple II artifact colors pixel by pixel. Mixed colors: dithered fills as one solid color (C)"
	_color_opt.focus_mode = Control.FOCUS_NONE
	_color_opt.add_item("Dots")
	_color_opt.add_item("Mixed colors")
	_color_opt.selected = 1 if mixed_colors else 0
	_color_opt.item_selected.connect(func(i): _set_mixed(i == 1))
	top.add_child(_color_opt)
	top.add_child(_caption("Scaling:"))
	_scale_opt = OptionButton.new()
	_scale_opt.tooltip_text = "Picture resolution: original pixels, or redrawn at 2x/4x with smoothed lines (S)"
	_scale_opt.focus_mode = Control.FOCUS_NONE
	for k in SCALES:
		_scale_opt.add_item("%dx (original)" % k if k == 1 else "%dx smoothed" % k)
	_scale_opt.selected = maxi(0, SCALES.find(picture_scale))
	_scale_opt.item_selected.connect(func(i): _set_scale(SCALES[i]))
	top.add_child(_scale_opt)
	var hint = Label.new()
	hint.text = "← → browse   PgUp/PgDn ±10   Home/End   C colors   S scale   Esc back"
	hint.modulate = Color(1, 1, 1, 0.6)
	# Long labels clip instead of widening the bar past the window
	hint.clip_text = true
	hint.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	hint.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hint.size_flags_stretch_ratio = 0.8
	hint.tooltip_text = hint.text
	hint.mouse_filter = Control.MOUSE_FILTER_PASS
	top.add_child(hint)

	_aspect = AspectRatioContainer.new()
	_aspect.size_flags_vertical = Control.SIZE_EXPAND_FILL
	box.add_child(_aspect)
	_texture_rect = TextureRect.new()
	_texture_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_texture_rect.stretch_mode = TextureRect.STRETCH_SCALE
	_texture_rect.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	_aspect.add_child(_texture_rect)

	_description = Label.new()
	_description.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_description.custom_minimum_size = Vector2(0, 72)
	_description.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	box.add_child(_description)

	game = ADLHiRes4.new() if ADLHiRes4.detect(game_dir) else ADLHiRes6.new()
	var ok = game.open(game_dir)
	for e in game.errors:
		printerr("[ADL] ", e)
	if not ok:
		_title.text = "No supported Hi-Res Adventure disks in: " + game_dir
		_description.text = "\n".join(game.errors)
		return
	print("[ADL] %d disks, %d pictures" % [game.disks.size(), game.entries.size()])
	grab_focus()
	show_entry(0)

func show_entry(i: int) -> void:
	if game == null or game.entries.is_empty():
		return
	index = clampi(i, 0, game.entries.size() - 1)
	var e = game.entries[index]
	var key = "%d:%s:%d" % [index, mixed_colors, picture_scale]
	if not _cache.has(key):
		if not _screens.has(index):
			_screens[index] = game.render(index)
		var img: Image
		if e.kind == "title" or picture_scale <= 1:
			var rows = A2Hires.HEIGHT if e.kind == "title" else A2Hires.PIC_HEIGHT
			img = _screens[index].to_image(rows, mixed_colors)
		else:
			var t0 = Time.get_ticks_msec()
			img = _screens[index].to_hires_image(picture_scale, mixed_colors)
			print("[ADL] %s at %dx: %d ms" % [e.label, picture_scale, Time.get_ticks_msec() - t0])
		_cache[key] = ImageTexture.create_from_image(img)
	var tex: ImageTexture = _cache[key]
	_texture_rect.texture = tex
	_aspect.ratio = float(tex.get_width()) / tex.get_height() * PIXEL_ASPECT
	_title.text = "%s   (%d / %d)" % [e.label, index + 1, game.entries.size()]
	_description.text = e.description

## A toolbar caption for the control after it
func _caption(text: String) -> Label:
	var label = Label.new()
	label.text = text
	return label

func _set_mixed(on: bool) -> void:
	mixed_colors = on
	_color_opt.selected = 1 if on else 0
	show_entry(index)

func _set_scale(k: int) -> void:
	picture_scale = k
	_scale_opt.selected = maxi(0, SCALES.find(k))
	show_entry(index)

func _gui_input(event: InputEvent) -> void:
	_handle_key(event)

func _unhandled_input(event: InputEvent) -> void:
	_handle_key(event)

func _handle_key(event: InputEvent) -> void:
	if not (event is InputEventKey) or not event.pressed:
		return
	var n = game.entries.size() if game != null else 0
	match event.keycode:
		KEY_ESCAPE:
			closed.emit()
		KEY_RIGHT:
			if n > 0:
				show_entry((index + 1) % n)
		KEY_LEFT:
			if n > 0:
				show_entry((index - 1 + n) % n)
		KEY_PAGEDOWN:
			show_entry(index + 10)
		KEY_PAGEUP:
			show_entry(index - 10)
		KEY_HOME:
			show_entry(0)
		KEY_END:
			show_entry(n - 1)
		KEY_C:
			_set_mixed(not mixed_colors)
		KEY_S:
			_set_scale(SCALES[(SCALES.find(picture_scale) + 1) % SCALES.size()])
		_:
			return
	get_viewport().set_input_as_handled()
