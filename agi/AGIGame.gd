class_name AGIGame
extends Control
## Runs an AGI game: drives AGIInterpreter, shows its 320x200 screen (4:3, like
## the original monitor) and feeds it keyboard input.

signal game_exited

const RendererScript = preload("res://AGIPictureRenderer.gd")

var game_dir := "res://agi_data"
var use_enhanced_palette := false
## Picture resolution multiplier (1 = original). Above 1, pictures are drawn
## smoothed at that resolution; sprites and text keep the original resolution.
var hires_scale := 1
## AGISound.Mode: PC_SPEAKER (one voice) or TANDY (three voices and noise)
var sound_mode := AGISound.Mode.TANDY
## Draw text with a scalable font at the window's resolution instead of the
## 8x8 bitmap font
var hires_text := false
var replace_pictures := false # use hr_views/picture_<nr>.* images (AGIResources)
var replace_views := false # draw sprites from hr_views/view_<nr>.* sheets (AGIResources)
var _sprite_layer: Control # replaced sprites, between the screen and hi-res text
var _sprite_nodes: Array = [] # pooled TextureRects, one per replaced sprite
var _sprite_textures := {} # Image instance id -> ImageTexture
var _sprite_shader: Shader
var _mask_texture: ImageTexture
var _rep_texture: ImageTexture
var _rep_nr := -1
var _ov_texture: ImageTexture
var _ov_nr := -1

var interpreter: AGIInterpreter
var _texture_rect: TextureRect
var _aspect: AspectRatioContainer # keeps the screen 4:3 and centered
var _texture: ImageTexture
var _hi_texture: ImageTexture
var _hi_version := -1
var _material: ShaderMaterial
var _audio: AudioStreamPlayer
var _playback: AudioStreamGeneratorPlayback
var _shake_time := 0.0
var _dirty := true
var _text_overlay: TextOverlay

## Draws the interpreter's text_glyphs over the screen with a monospace system
## font, one glyph centered in each 8x8 character cell.
class TextOverlay extends Control:
	var glyphs := {}
	var palette: Array = []
	var font: Font

	func _init() -> void:
		mouse_filter = Control.MOUSE_FILTER_IGNORE
		set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		var f = SystemFont.new()
		f.font_names = PackedStringArray(["Consolas", "DejaVu Sans Mono", "Menlo", "Courier New", "Monospace"])
		f.font_weight = 600
		f.antialiasing = TextServer.FONT_ANTIALIASING_GRAY
		f.hinting = TextServer.HINTING_LIGHT
		font = f
		resized.connect(queue_redraw)

	func _draw() -> void:
		if glyphs.is_empty():
			return
		var cw = size.x / AGIInterpreter.TEXT_COLS
		var ch = size.y / AGIInterpreter.TEXT_ROWS
		# Fit the font to the cell height, then widen it a little towards the
		# shape of the original (square-celled) font, without overflowing the cell
		var fsize = maxi(6, int(ch * 0.92))
		var adv = font.get_char_size("M".unicode_at(0), fsize).x
		var sx = clampf(cw * 0.85 / maxf(adv, 1.0), 1.0, 1.5)
		var ascent = font.get_ascent(fsize)
		var baseline = (ch - font.get_height(fsize)) * 0.5 + ascent
		draw_set_transform(Vector2.ZERO, 0.0, Vector2(sx, 1.0))
		for key in glyphs:
			var g: Vector2i = glyphs[key]
			var col = (key % AGIInterpreter.SCREEN_W) / 8
			var row = (key / AGIInterpreter.SCREEN_W) / 8
			var w = font.get_char_size(g.x, fsize).x * sx
			var pos = Vector2((col * cw + (cw - w) * 0.5) / sx, row * ch + baseline)
			draw_char(font, pos, String.chr(g.x), fsize, palette[g.y & 15])

func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	focus_mode = Control.FOCUS_ALL

	var bg = ColorRect.new()
	bg.color = Color.BLACK
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(bg)

	var aspect = AspectRatioContainer.new()
	_aspect = aspect
	aspect.ratio = 4.0 / 3.0
	aspect.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	aspect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(aspect)

	_texture_rect = TextureRect.new()
	_texture_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_texture_rect.stretch_mode = TextureRect.STRETCH_SCALE
	_texture_rect.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	_texture_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	aspect.add_child(_texture_rect)

	_build_palette()
	_sprite_layer = Control.new()
	_sprite_layer.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_sprite_layer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_sprite_layer.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
	_texture_rect.add_child(_sprite_layer)
	if hires_text:
		_text_overlay = TextOverlay.new()
		var palette = RendererScript.AMIGA_PALETTE if use_enhanced_palette else RendererScript.AGI_PALETTE
		_text_overlay.palette = Array(palette)
		_texture_rect.add_child(_text_overlay)

	var res = AGIResources.new()
	if not res.open(game_dir):
		push_error("No AGI game found in " + game_dir)
		game_exited.emit()
		return
	interpreter = AGIInterpreter.new()
	interpreter.hires_scale = hires_scale
	interpreter.hires_text = hires_text
	interpreter.replace_pictures = replace_pictures
	interpreter.replace_views = replace_views
	interpreter.sound_mode = sound_mode
	_setup_audio()
	interpreter.quit_requested.connect(_on_quit)
	interpreter.shake_requested.connect(func(count): _shake_time = count * 0.1)
	interpreter.start(res)
	grab_focus()

## The screen is uploaded as palette indices (one byte per pixel); this shader
## maps them to colors, so switching palettes costs nothing per frame. Pixels
## marked HIRES_MARK take their color from the hi-res picture, which covers the
## game area (game_top..game_top + game_height, as fractions of the screen), or
## from a replacement picture image (use_rep), which covers the same area.
## OVERLAY_MARK + color pixels were drawn by an overlay picture and show its
## original art (hi-res if there is one) under the replacement. An overlay with
## an image (ov_tex) is blended over every bare-picture pixel: by its alpha
## (ov_alpha), or with white as transparent when the image has no alpha.
const PALETTE_SHADER = """
shader_type canvas_item;
uniform vec4 palette[16];
uniform sampler2D hi_tex : filter_nearest;
uniform bool use_hi = false;
uniform sampler2D rep_tex : filter_linear;
uniform bool use_rep = false;
uniform sampler2D ov_tex : filter_linear;
uniform bool use_ov = false;
uniform bool ov_alpha = false;
uniform float game_top = 0.04;
uniform float game_height = 0.84;
void fragment() {
	int raw = int(texture(TEXTURE, UV).r * 255.0 + 0.5);
	vec4 color;
	if (raw >= 16) {
		vec2 huv = vec2(UV.x, (UV.y - game_top) / game_height);
		// The original art of this pixel
		int idx = raw >= 32 ? raw - 32 : 0;
		if (use_hi) {
			idx = int(texture(hi_tex, huv).r * 255.0 + 0.5);
		}
		vec4 orig = palette[idx & 15];
		vec4 rep = use_rep ? vec4(texture(rep_tex, huv).rgb, 1.0) : orig;
		color = raw == 16 ? rep : orig;
		if (use_ov) {
			vec4 ov = texture(ov_tex, huv);
			// Without an alpha channel, white is the empty background of the
			// picture: it fades out over the last 15% towards white
			float a = ov_alpha ? ov.a : clamp((1.0 - min(min(ov.r, ov.g), ov.b)) / 0.15, 0.0, 1.0);
			color = mix(rep, vec4(ov.rgb, 1.0), a);
		}
	} else {
		color = palette[raw & 15];
	}
	COLOR = color;
}
"""

func _build_palette() -> void:
	var palette = RendererScript.AMIGA_PALETTE if use_enhanced_palette else RendererScript.AGI_PALETTE
	var shader = Shader.new()
	shader.code = PALETTE_SHADER
	var mat = ShaderMaterial.new()
	mat.shader = shader
	_material = mat
	var colors := PackedColorArray()
	for c in palette:
		colors.append(c)
	mat.set_shader_parameter("palette", colors)
	_texture_rect.material = mat

## Audio comes from an AudioStreamGenerator that pulls samples from the
## interpreter's synthesizer every frame, so the song is timed by the audio clock.
func _setup_audio() -> void:
	var gen = AudioStreamGenerator.new()
	gen.mix_rate = interpreter.sound.mix_rate
	gen.buffer_length = 0.15
	_audio = AudioStreamPlayer.new()
	_audio.stream = gen
	add_child(_audio)
	_audio.play()
	_playback = _audio.get_stream_playback()
	# The dummy driver (no audio device, --headless) never pulls samples: then the
	# interpreter advances the sound itself so "sound done" flags still arrive
	interpreter.audio_driven = _playback != null and AudioServer.get_driver_name() != "Dummy"

func _feed_audio() -> void:
	if _playback == null:
		return
	var n = _playback.get_frames_available()
	if n > 0:
		_playback.push_buffer(interpreter.sound.mix(n))

func _process(delta: float) -> void:
	if interpreter == null:
		return
	_feed_audio()
	if interpreter.tick(delta):
		_dirty = true
	if interpreter == null:
		return # the game quit during this tick (_on_quit)
	if _shake_time > 0.0:
		_shake_time -= delta
		# Shake the container: the screen inside it is centered by the container,
		# and moving the screen itself would lose that (left-aligned after a shake)
		_aspect.position = Vector2(randf_range(-6, 6), randf_range(-4, 4)) if _shake_time > 0.0 else Vector2.ZERO
	if _dirty:
		_dirty = false
		_present()

func _present() -> void:
	_update_hires()
	var fb = interpreter.render_screen()
	var img = Image.create_from_data(AGIInterpreter.SCREEN_W, AGIInterpreter.SCREEN_H, false, Image.FORMAT_R8, fb)
	if _texture == null:
		_texture = ImageTexture.create_from_image(img)
		_texture_rect.texture = _texture
	else:
		_texture.update(img)
	_update_sprites()
	if _text_overlay:
		_text_overlay.glyphs = interpreter.text_glyphs
		_text_overlay.queue_redraw()

func _update_hires() -> void:
	_material.set_shader_parameter("game_top", interpreter.game_row * 8.0 / AGIInterpreter.SCREEN_H)
	if interpreter.hires_version == _hi_version:
		return
	_hi_version = interpreter.hires_version
	_update_replacement()
	_update_overlay_image()
	_material.set_shader_parameter("game_height", float(AGIInterpreter.SCRIPT_HEIGHT) / AGIInterpreter.SCREEN_H)
	var hi: PackedByteArray = interpreter.shown_hi
	if hi.is_empty():
		_material.set_shader_parameter("use_hi", false)
		return
	var s = interpreter.hires_scale
	var img = Image.create_from_data(AGIInterpreter.SCRIPT_WIDTH * s, AGIInterpreter.SCRIPT_HEIGHT * s, false, Image.FORMAT_R8, hi)
	if _hi_texture == null or _hi_texture.get_size() != Vector2(img.get_size()):
		_hi_texture = ImageTexture.create_from_image(img)
		_material.set_shader_parameter("hi_tex", _hi_texture)
	else:
		_hi_texture.update(img)
	_material.set_shader_parameter("use_hi", true)
	_material.set_shader_parameter("game_height", float(AGIInterpreter.SCRIPT_HEIGHT) / AGIInterpreter.SCREEN_H)

func _on_quit() -> void:
	interpreter = null
	game_exited.emit()

func _gui_input(event: InputEvent) -> void:
	_handle_key(event)

func _unhandled_input(event: InputEvent) -> void:
	_handle_key(event)

func _handle_key(event: InputEvent) -> void:
	if interpreter == null or not (event is InputEventKey) or not event.pressed:
		return
	var code = key_to_agi(event)
	if code != 0:
		interpreter.push_key(code)
		_dirty = true
	get_viewport().set_input_as_handled()

## Map a Godot key event to an AGI (PC BIOS) key code.
static func key_to_agi(e: InputEventKey) -> int:
	match e.keycode:
		KEY_UP, KEY_KP_8: return AGIInterpreter.AGI_KEY_UP
		KEY_DOWN, KEY_KP_2: return AGIInterpreter.AGI_KEY_DOWN
		KEY_LEFT, KEY_KP_4: return AGIInterpreter.AGI_KEY_LEFT
		KEY_RIGHT, KEY_KP_6: return AGIInterpreter.AGI_KEY_RIGHT
		KEY_HOME, KEY_KP_7: return AGIInterpreter.AGI_KEY_UP_LEFT
		KEY_PAGEUP, KEY_KP_9: return AGIInterpreter.AGI_KEY_UP_RIGHT
		KEY_END, KEY_KP_1: return AGIInterpreter.AGI_KEY_DOWN_LEFT
		KEY_PAGEDOWN, KEY_KP_3: return AGIInterpreter.AGI_KEY_DOWN_RIGHT
		KEY_KP_5, KEY_CLEAR: return AGIInterpreter.AGI_KEY_STATIONARY
		KEY_ENTER, KEY_KP_ENTER: return AGIInterpreter.AGI_KEY_ENTER
		KEY_ESCAPE: return AGIInterpreter.AGI_KEY_ESCAPE
		KEY_BACKSPACE: return AGIInterpreter.AGI_KEY_BACKSPACE
		KEY_TAB: return 0x09
	if e.keycode >= KEY_F1 and e.keycode <= KEY_F10:
		return (0x3B + (e.keycode - KEY_F1)) << 8
	if e.keycode >= KEY_A and e.keycode <= KEY_Z:
		var letter = e.keycode - KEY_A
		# The BIOS checks Alt before Ctrl: Ctrl+Alt+letter gives the Alt code
		if e.alt_pressed:
			# BIOS scan codes for Alt+letter
			const SCAN = [0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32,
				0x31, 0x18, 0x19, 0x10, 0x13, 0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, 0x15, 0x2C]
			return SCAN[letter] << 8
		if e.ctrl_pressed:
			return letter + 1
	if e.unicode > 0 and e.unicode < 0x80:
		return e.unicode
	return 0

## Upload the replacement image of the shown picture, if it has one
func _update_replacement() -> void:
	var nr = interpreter.shown_pic_image
	if nr == _rep_nr:
		return
	_rep_nr = nr
	var img: Image = interpreter.res.get_picture_image(nr) if nr >= 0 else null
	if img == null:
		_material.set_shader_parameter("use_rep", false)
		return
	_rep_texture = ImageTexture.create_from_image(img)
	_material.set_shader_parameter("rep_tex", _rep_texture)
	_material.set_shader_parameter("use_rep", true)

## Upload the replacement image of the last overlay picture, if it has one.
## With transparency it is blended by alpha, otherwise it is shown only where
## the overlay drew.
func _update_overlay_image() -> void:
	var nr = interpreter.shown_over_image
	if nr == _ov_nr:
		return
	_ov_nr = nr
	var img: Image = interpreter.res.get_picture_image(nr) if nr >= 0 else null
	if img == null:
		_material.set_shader_parameter("use_ov", false)
		return
	_ov_texture = ImageTexture.create_from_image(img)
	_material.set_shader_parameter("ov_tex", _ov_texture)
	# Without transparency, the shader treats white as transparent
	_material.set_shader_parameter("ov_alpha", img.detect_alpha() != Image.ALPHA_NONE)
	_material.set_shader_parameter("use_ov", true)

## A replaced sprite's image is drawn over its cel's rectangle and shows only
## where sprite_mask holds its object id, so whatever covers the original
## sprite (higher priority picture parts, other sprites, text) still covers it.
const SPRITE_SHADER = """
shader_type canvas_item;
uniform sampler2D mask_tex : filter_nearest;
uniform float obj_id = 0.0;
uniform vec4 game_rect; // x, top y, width, height in 160x168 game pixels
void fragment() {
	vec2 gp = game_rect.xy + UV * game_rect.zw;
	float m = texture(mask_tex, (floor(gp) + 0.5) / vec2(160.0, 168.0)).r * 255.0;
	vec4 c = texture(TEXTURE, UV);
	if (abs(m - obj_id) > 0.5 || c.a < 0.01) {
		discard;
	}
	COLOR = c;
}
"""

## Place the replaced sprites the interpreter composed for the shown screen
func _update_sprites() -> void:
	var mask: PackedByteArray = interpreter.sprite_mask
	var sprites: Array = interpreter.shown_sprites if not mask.is_empty() else []
	if not sprites.is_empty():
		var img = Image.create_from_data(AGIInterpreter.SCRIPT_WIDTH, AGIInterpreter.SCRIPT_HEIGHT, false, Image.FORMAT_R8, mask)
		if _mask_texture == null:
			_mask_texture = ImageTexture.create_from_image(img)
		else:
			_mask_texture.update(img)
		if _sprite_shader == null:
			_sprite_shader = Shader.new()
			_sprite_shader.code = SPRITE_SHADER
	var px = _texture_rect.size / Vector2(AGIInterpreter.SCREEN_W, AGIInterpreter.SCREEN_H)
	var top = interpreter.game_row * 8
	for i in range(sprites.size()):
		var s = sprites[i]
		if i >= _sprite_nodes.size():
			var node = TextureRect.new()
			node.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
			node.stretch_mode = TextureRect.STRETCH_SCALE
			node.mouse_filter = Control.MOUSE_FILTER_IGNORE
			var mat = ShaderMaterial.new()
			mat.shader = _sprite_shader
			node.material = mat
			_sprite_layer.add_child(node)
			_sprite_nodes.append(node)
		var node: TextureRect = _sprite_nodes[i]
		var id = s.img.get_instance_id()
		if not _sprite_textures.has(id):
			_sprite_textures[id] = ImageTexture.create_from_image(s.img)
		node.texture = _sprite_textures[id]
		node.position = Vector2(s.x * 2, top + s.y) * px
		node.size = Vector2(s.w * 2, s.h) * px
		var mat: ShaderMaterial = node.material
		mat.set_shader_parameter("mask_tex", _mask_texture)
		mat.set_shader_parameter("obj_id", float(s.id))
		mat.set_shader_parameter("game_rect", Vector4(s.x, s.y, s.w, s.h))
		node.show()
	for i in range(sprites.size(), _sprite_nodes.size()):
		_sprite_nodes[i].hide()
