class_name SCIGame
extends Control
## Hosts a running SCI0 game. The VM runs on its own thread, as the original ran
## its scripts in one loop: Wait and an idle GetEvent sleep that thread, so
## blocking kernel calls just block. This control shows SCIGfx.display (uploaded
## as palette indices, colored by a shader), keeps 4:3, draws the game's mouse
## cursor and feeds keyboard and mouse events to the kernel. Shift+Esc leaves the
## game (until the game's own menus work). Emits game_exited.

signal game_exited

const RendererScript = preload("res://AGIPictureRenderer.gd")
## PC scan codes of the arrows, Home/End/PgUp/PgDn and keypad 5: SCI's directions
const DIRECTION_KEYS = [0x4800, 0x5000, 0x4B00, 0x4D00, 0x4700, 0x4900, 0x4F00, 0x5100, 0x4C00]

## Pixels of 16 or more are bare picture pixels (SCIGfx.TAG_PIC): with a
## replacement image (use_rep) they take its color, the image covering the
## picture area (rows 10-199), unless an overlay drew them (mix_tex green, 1 of
## 255: compare it as a byte); with
## mixed colors (use_mix) the mixed color of their pair (mix_tex red, an index
## into mix_pal)
const PALETTE_SHADER = """
shader_type canvas_item;
uniform vec4 palette[16];
uniform sampler2D rep_tex : filter_linear;
uniform bool use_rep = false;
uniform sampler2D mix_tex : filter_nearest;
uniform sampler2D mix_pal : filter_nearest;
uniform bool use_mix = false;
void fragment() {
	int i = int(texture(TEXTURE, UV).r * 255.0 + 0.5);
	vec2 m = use_mix ? texture(mix_tex, UV).rg : vec2(0.0);
	if (i >= 16 && use_rep && m.g * 255.0 < 0.5) {
		COLOR = vec4(texture(rep_tex, vec2(UV.x, (UV.y - 0.05) / 0.95)).rgb, 1.0);
	} else if (i >= 16 && use_mix) {
		COLOR = texelFetch(mix_pal, ivec2(int(m.r * 255.0 + 0.5), 0), 0);
	} else {
		COLOR = palette[i & 15];
	}
}
"""

## A replaced cel's image over its rectangle, shown where mask_tex is set
const SPRITE_SHADER = """
shader_type canvas_item;
uniform sampler2D mask_tex : filter_nearest;
void fragment() {
	vec4 c = texture(TEXTURE, UV);
	if (texture(mask_tex, UV).r < 0.5 || c.a < 0.01) {
		discard;
	}
	COLOR = c;
}
"""

## Hi-res text shows only within SCIGfx.text_mask (character cells nothing has
## been drawn over since), widened by a pixel so letters that reach a little
## past their cell aren't cut. rect is the screen's place in SCREEN_UV.
const TEXT_SHADER = """
shader_type canvas_item;
uniform sampler2D mask_tex : filter_nearest;
uniform vec4 rect;
void fragment() {
	vec2 uv = (SCREEN_UV - rect.xy) / rect.zw;
	vec2 px = vec2(1.0 / 320.0, 1.0 / 200.0);
	float m = max(texture(mask_tex, uv).r,
		max(max(texture(mask_tex, uv + vec2(px.x, 0.0)).r, texture(mask_tex, uv - vec2(px.x, 0.0)).r),
			max(texture(mask_tex, uv + vec2(0.0, px.y)).r, texture(mask_tex, uv - vec2(0.0, px.y)).r)));
	if (m < 0.5) {
		discard;
	}
}
"""

## Draws hi-res text (SCIGfx.shown_text) with a proportional system font: a run
## of text stretched to the width the original font gave it, or a single
## character of a run centered in its cell
class TextOverlay extends Control:
	const CAP_HEIGHT = 0.7 # capital height / font size of Segoe UI, Arial and the like
	var items: Array = []
	var palette: Array = []
	var font: Font

	func _init() -> void:
		mouse_filter = Control.MOUSE_FILTER_IGNORE
		set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		var f = SystemFont.new()
		f.font_names = PackedStringArray(["Segoe UI", "Arial", "Helvetica", "DejaVu Sans", "Sans-Serif"])
		f.font_weight = 600
		f.antialiasing = TextServer.FONT_ANTIALIASING_GRAY
		f.hinting = TextServer.HINTING_LIGHT
		font = f
		resized.connect(queue_redraw)

	func _draw() -> void:
		var px = size / Vector2(SCIGfx.W, SCIGfx.H)
		for it in items:
			# The system font's capitals match the bitmap font's, on its baseline
			var fsize = maxi(6, int(it.cap * px.y / CAP_HEIGHT))
			var baseline = (it.y + it.base) * px.y
			var x = it.x * px.x
			var sx: float
			if it.get("cells", false):
				# Typed text: each character centred in its own cell, narrowed
				# only if wider than the cell, so nothing moves as text is added
				var cw = font.get_char_size(it.text.unicode_at(0), fsize).x
				sx = minf(1.0, it.w * px.x / maxf(cw, 1.0))
				x += (it.w * px.x - cw * sx) * 0.5
			else:
				var run_w = font.get_string_size(it.run_text, HORIZONTAL_ALIGNMENT_LEFT, -1, fsize).x
				sx = clampf(it.run_w * px.x / maxf(run_w, 1.0), 0.5, 2.0)
				if it.text.length() == 1 and it.run_text.length() > 1:
					var cw = font.get_char_size(it.text.unicode_at(0), fsize).x * sx
					x += (it.w * px.x - cw) * 0.5
			var color: Color = palette[it.color & 15]
			if it.greyed:
				color.a = 0.55
			draw_set_transform(Vector2(x, 0), 0.0, Vector2(sx, 1.0))
			if it.has("outline"):
				# An outline font's pixel around the letters (SCIText._end_run())
				var oc: Color = palette[it.outline & 15]
				oc.a = color.a
				draw_string_outline(font, Vector2(0, baseline), it.text, HORIZONTAL_ALIGNMENT_LEFT, -1, fsize,
					maxi(1, int(round(px.y * 2.0))), oc)
			draw_string(font, Vector2(0, baseline), it.text, HORIZONTAL_ALIGNMENT_LEFT, -1, fsize, color)
		draw_set_transform(Vector2.ZERO)

var game_dir := ""
var use_enhanced_palette := false
var sound_device := SCISound.Mode.PCJR # PC speaker, PCjr/Tandy, AdLib or Sound Blaster
var hires_text := false
var replace_pictures := false
var replace_views := false
var mixed_colors := false # dithered picture colors shown as one mixed color
## SCIVideo.Mode: EGA, or CGA / CGA black & white / Hercules through the game's
## own driver (SCIVideo.SHADER); those turn off the options above, which are
## for the EGA picture
var video_mode := SCIVideo.Mode.EGA

var res: SCIResources
var vm: SCIVM
var kernel: SCIKernel
var _thread: Thread
var _texture: ImageTexture
var _texture_rect: TextureRect
var _cursor_rect: TextureRect
var _cursor_hotspot := Vector2i.ZERO
var _serial := -1
var _cursor_serial := -1
var _exiting := false
var _playback: AudioStreamGeneratorPlayback
var _material: ShaderMaterial
var _rep_nr := -1
var _sprite_layer: Control
var _sprite_nodes: Array = []
var _sprite_shader: Shader
var _sprite_textures := {} # Image instance id -> ImageTexture
var _text_overlay: TextOverlay
var _text_mask: ImageTexture
var _mix_tex: ImageTexture

func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	focus_mode = Control.FOCUS_ALL
	var bg = ColorRect.new()
	bg.color = Color.BLACK
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(bg)
	var aspect = AspectRatioContainer.new()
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
	var mat = ShaderMaterial.new()
	mat.shader = Shader.new()
	mat.shader.code = PALETTE_SHADER
	var colors := PackedColorArray()
	for c in (RendererScript.AMIGA_PALETTE if use_enhanced_palette else RendererScript.AGI_PALETTE):
		colors.append(c)
	mat.set_shader_parameter("palette", colors)
	_texture_rect.material = mat
	_material = mat
	var video := {}
	if video_mode != SCIVideo.Mode.EGA:
		video = SCIVideo.load_mode(game_dir, video_mode)
		if video.is_empty():
			push_warning("No driver for %s in %s: EGA is used" % [SCIVideo.NAMES[video_mode], game_dir])
		else:
			hires_text = false
			replace_pictures = false
			replace_views = false
			mixed_colors = false
			mat.shader.code = SCIVideo.SHADER
			mat.set_shader_parameter("kind", video.kind)
			mat.set_shader_parameter("colors", video.colors)
			var pat = Image.create_from_data(video.patterns.size(), 1, false, Image.FORMAT_R8, video.patterns)
			mat.set_shader_parameter("pat_tex", ImageTexture.create_from_image(pat))
	if mixed_colors:
		# Every color pair (SCIPicture.raw byte) averaged in linear light, as
		# the browser does
		var lut := PackedByteArray()
		for c in 256:
			var c1: Color = colors[SCIPicture.color1(c)]
			var c2: Color = colors[SCIPicture.color2(c)]
			var m = ((c1.srgb_to_linear() + c2.srgb_to_linear()) / 2.0).linear_to_srgb()
			lut.append_array(PackedByteArray([m.r8, m.g8, m.b8, 255]))
		var pal_img = Image.create_from_data(256, 1, false, Image.FORMAT_RGBA8, lut)
		mat.set_shader_parameter("mix_pal", ImageTexture.create_from_image(pal_img))
		mat.set_shader_parameter("use_mix", true)
	_sprite_layer = Control.new()
	_sprite_layer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	# In screen pixels, scaled to the shown screen in _process()
	_sprite_layer.size = Vector2(SCIGfx.W, SCIGfx.H)
	_sprite_layer.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
	_texture_rect.add_child(_sprite_layer)
	if hires_text:
		_text_overlay = TextOverlay.new()
		_text_overlay.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
		var tm = ShaderMaterial.new()
		tm.shader = Shader.new()
		tm.shader.code = TEXT_SHADER
		_text_overlay.material = tm
		var pal = []
		for c in colors:
			pal.append(c)
		_text_overlay.palette = pal
		_texture_rect.add_child(_text_overlay)
	_cursor_rect = TextureRect.new()
	_cursor_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_cursor_rect.stretch_mode = TextureRect.STRETCH_SCALE
	_cursor_rect.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	_cursor_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_cursor_rect.visible = false
	if not video.is_empty():
		# The cursor's white in the mode's brightest color (CGA palette entry 3,
		# the monochrome color)
		_cursor_rect.modulate = video.colors[3]
	_texture_rect.add_child(_cursor_rect)

	res = SCIResources.new()
	if not res.open(game_dir):
		push_error("No SCI game found in " + game_dir)
		call_deferred("_exit")
		return
	vm = SCIVM.new(res)
	kernel = SCIKernel.new(vm)
	kernel.realtime = true
	kernel.sound.set_mode(sound_device)
	var gfx = kernel.gfx
	gfx.hires_text = hires_text
	gfx.replace_pictures = replace_pictures
	gfx.replace_views = replace_views
	gfx.mixed_colors = mixed_colors
	gfx.tracking = hires_text or replace_pictures or replace_views or mixed_colors
	_setup_audio()
	_thread = Thread.new()
	_thread.start(_run)
	Input.mouse_mode = Input.MOUSE_MODE_HIDDEN
	grab_focus()

## The synthesizer is mixed on this thread from the song positions the VM
## thread keeps (SCISound.mix()), into an AudioStreamGenerator.
func _setup_audio() -> void:
	var gen = AudioStreamGenerator.new()
	gen.mix_rate = kernel.sound.mix_rate
	gen.buffer_length = 0.1
	var player = AudioStreamPlayer.new()
	player.stream = gen
	add_child(player)
	player.play()
	_playback = player.get_stream_playback()

func _feed_audio() -> void:
	if _playback == null:
		return
	var n = _playback.get_frames_available()
	if n > 0:
		_playback.push_buffer(kernel.sound.mix(n))

func _run() -> void:
	vm.run_game()
	if not vm.halted:
		print("[SCI] The game ended")
	call_deferred("_exit")

func _exit() -> void:
	if _exiting:
		return
	_exiting = true
	_stop_thread()
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	game_exited.emit()

func _stop_thread() -> void:
	if vm:
		vm.quit = true
		vm.halted = true
	if _thread and _thread.is_started():
		_thread.wait_to_finish()
	_thread = null

func _exit_tree() -> void:
	_stop_thread()
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE

func _process(_delta: float) -> void:
	if kernel == null or _exiting:
		return
	_feed_audio()
	var gfx = kernel.gfx
	if gfx.display_serial != _serial:
		gfx.display_mutex.lock()
		_serial = gfx.display_serial
		var data: PackedByteArray
		var pic_nr = gfx.display_pic
		var text: Array = gfx.shown_text
		var cels: Array = gfx.shown_cels
		var disp := PackedByteArray()
		var disp_obj := PackedInt32Array()
		var mask := PackedByteArray()
		if _text_overlay:
			mask = gfx.text_mask.duplicate()
		var mixd := PackedByteArray()
		if mixed_colors:
			mixd = gfx.display_mix.duplicate()
		if gfx.tracking:
			data = gfx.out.duplicate()
			if not cels.is_empty():
				disp = gfx.display.duplicate()
				disp_obj = gfx.display_obj.duplicate()
		else:
			data = gfx.display.duplicate()
		gfx.display_mutex.unlock()
		var img = Image.create_from_data(SCIGfx.W, SCIGfx.H, false, Image.FORMAT_R8, data)
		if _texture == null:
			_texture = ImageTexture.create_from_image(img)
			_texture_rect.texture = _texture
			_material.set_shader_parameter("screen_tex", _texture)
		else:
			_texture.update(img)
		if mixed_colors:
			var mimg = Image.create_from_data(SCIGfx.W, SCIGfx.H, false, Image.FORMAT_RG8, mixd)
			if _mix_tex == null:
				_mix_tex = ImageTexture.create_from_image(mimg)
				_material.set_shader_parameter("mix_tex", _mix_tex)
			else:
				_mix_tex.update(mimg)
		if replace_pictures:
			_update_replacement(pic_nr)
		if replace_views:
			_update_sprites(cels, disp, disp_obj)
		if _text_overlay:
			var mimg = Image.create_from_data(SCIGfx.W, SCIGfx.H, false, Image.FORMAT_R8, mask)
			if _text_mask == null:
				_text_mask = ImageTexture.create_from_image(mimg)
				_text_overlay.material.set_shader_parameter("mask_tex", _text_mask)
			else:
				_text_mask.update(mimg)
			_text_overlay.items = text
			_text_overlay.queue_redraw()
	_sprite_layer.scale = _texture_rect.size / Vector2(SCIGfx.W, SCIGfx.H)
	if _text_overlay:
		var vp = get_viewport().get_visible_rect().size
		var r = _texture_rect.get_global_rect()
		_text_overlay.material.set_shader_parameter("rect", Vector4(r.position.x / vp.x, r.position.y / vp.y, r.size.x / vp.x, r.size.y / vp.y))
	_update_mouse()

## Upload the replacement image of the shown picture, if it has one
func _update_replacement(nr: int) -> void:
	if nr == _rep_nr:
		return
	_rep_nr = nr
	var img: Image = res.get_picture_image(nr) if nr >= 0 else null
	if img == null:
		_material.set_shader_parameter("use_rep", false)
		return
	_material.set_shader_parameter("rep_tex", ImageTexture.create_from_image(img))
	_material.set_shader_parameter("use_rep", true)

## Place the replaced cels on display, each masked to the pixels it still has
func _update_sprites(cels: Array, disp: PackedByteArray, disp_obj: PackedInt32Array) -> void:
	if _sprite_shader == null:
		_sprite_shader = Shader.new()
		_sprite_shader.code = SPRITE_SHADER
	for i in range(cels.size()):
		var c = cels[i]
		if i >= _sprite_nodes.size():
			var node = TextureRect.new()
			node.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
			node.stretch_mode = TextureRect.STRETCH_SCALE
			node.mouse_filter = Control.MOUSE_FILTER_IGNORE
			var m = ShaderMaterial.new()
			m.shader = _sprite_shader
			node.material = m
			_sprite_layer.add_child(node)
			_sprite_nodes.append(node)
		var node: TextureRect = _sprite_nodes[i]
		var id = c.img.get_instance_id()
		if not _sprite_textures.has(id):
			_sprite_textures[id] = ImageTexture.create_from_image(c.img)
		node.texture = _sprite_textures[id]
		var mask := PackedByteArray()
		mask.resize(c.w * c.h)
		for y in range(c.h):
			var sy = c.y + y
			if sy < 0 or sy >= SCIGfx.H:
				continue
			for x in range(c.w):
				var sx = c.x + x
				if sx < 0 or sx >= SCIGfx.W:
					continue
				var o = sy * SCIGfx.W + sx
				if disp[o] & 0xF0 == SCIGfx.TAG_CEL and disp_obj[o] >> 5 == c.id:
					mask[y * c.w + x] = 255
		# Each node keeps its mask texture, updated in place while the size stays
		var mask_img = Image.create_from_data(c.w, c.h, false, Image.FORMAT_R8, mask)
		var mask_tex: ImageTexture = node.get_meta("mask_tex") if node.has_meta("mask_tex") else null
		if mask_tex != null and mask_tex.get_size() == Vector2(c.w, c.h):
			mask_tex.update(mask_img)
		else:
			mask_tex = ImageTexture.create_from_image(mask_img)
			node.set_meta("mask_tex", mask_tex)
			var m: ShaderMaterial = node.material
			m.set_shader_parameter("mask_tex", mask_tex)
		node.position = Vector2(c.x, c.y)
		node.size = Vector2(c.w, c.h)
		node.show()
	for i in range(cels.size(), _sprite_nodes.size()):
		_sprite_nodes[i].hide()

## Screen (320x200) position of a viewport position
func _to_screen(p: Vector2) -> Vector2i:
	var r = _texture_rect.get_global_rect()
	if r.size.x <= 0 or r.size.y <= 0:
		return Vector2i.ZERO
	var s = (p - r.position) / r.size * Vector2(SCIGfx.W, SCIGfx.H)
	return Vector2i(clampi(int(s.x), 0, SCIGfx.W - 1), clampi(int(s.y), 0, SCIGfx.H - 1))

func _update_mouse() -> void:
	if kernel.cursor_warp != null:
		var w: Vector2i = kernel.cursor_warp
		kernel.cursor_warp = null
		var r = _texture_rect.get_global_rect()
		get_viewport().warp_mouse(r.position + (Vector2(w) + Vector2(0.5, 0.5)) * r.size / Vector2(SCIGfx.W, SCIGfx.H))
	var m = _to_screen(get_viewport().get_mouse_position())
	kernel.mouse_x = m.x
	kernel.mouse_y = m.y
	if kernel.cursor_serial != _cursor_serial:
		_cursor_serial = kernel.cursor_serial
		_load_cursor(kernel.cursor_id)
	if _cursor_rect.visible:
		var scale = _texture_rect.size / Vector2(SCIGfx.W, SCIGfx.H)
		_cursor_rect.position = Vector2(m - _cursor_hotspot) * scale
		_cursor_rect.size = Vector2(16, 16) * scale

## SCI0 cursor resource (ScummVM GfxCursor::kernelSetShape): 2 words of hotspot
## flags (byte 3 set: hotspot in the middle), then 16 rows of a 16-bit mask A and
## 16 rows of B; A and B pick black, white, transparent or grey
func _load_cursor(id: int) -> void:
	_cursor_rect.visible = false
	if id < 0:
		return
	var d = res.read_sci(SCIResources.TYPE_CURSOR, id)
	if d.size() < 68:
		return
	const COLORS = [Color(0, 0, 0), Color(1, 1, 1), Color(0, 0, 0, 0), Color8(170, 170, 170)]
	var img = Image.create(16, 16, false, Image.FORMAT_RGBA8)
	for y in 16:
		var a = d.decode_u16(4 + y * 2)
		var b = d.decode_u16(36 + y * 2)
		for x in 16:
			var c = ((a >> (15 - x)) & 1) << 1 | ((b >> (15 - x)) & 1)
			img.set_pixel(x, y, COLORS[c])
	_cursor_hotspot = Vector2i(8, 8) if d[3] & 1 else Vector2i.ZERO
	_cursor_rect.texture = ImageTexture.create_from_image(img)
	_cursor_rect.visible = true

func _modifiers(e: InputEventWithModifiers) -> int:
	var m = 0
	if e.shift_pressed:
		m |= 3
	if e.ctrl_pressed:
		m |= 4
	if e.alt_pressed:
		m |= 8
	return m

## PC BIOS key code for a key event: AGI's mapping plus the keys SCI's
## dialogs and edit controls also use.
func _sci_key(e: InputEventKey) -> int:
	match e.keycode:
		KEY_DELETE, KEY_KP_PERIOD:
			if e.keycode == KEY_DELETE or e.unicode == 0:
				return 0x5300
		KEY_INSERT, KEY_KP_0:
			if e.keycode == KEY_INSERT or e.unicode == 0:
				return 0x5200
		KEY_TAB:
			if e.shift_pressed:
				return 0x0F00
	return AGIGame.key_to_agi(e)

func _gui_input(event: InputEvent) -> void:
	_handle_input(event)

func _unhandled_input(event: InputEvent) -> void:
	_handle_input(event)

func _handle_input(event: InputEvent) -> void:
	if kernel == null or _exiting:
		return
	if event is InputEventWithModifiers:
		kernel.modifiers = _modifiers(event)
	if event is InputEventKey and event.pressed:
		if event.keycode == KEY_ESCAPE and event.shift_pressed:
			_exit()
		else:
			var code = _sci_key(event)
			# A held direction key's repeats would read as new presses, and SCI's
			# Ego stops on a second press of the same direction: the ego (or SQ3's
			# gun sight) toggled between moving and stopped and couldn't be aimed.
			if event.echo and code in DIRECTION_KEYS:
				code = 0
			if code != 0:
				kernel.push_event(SCIKernel.EV_KEY_DOWN, code, _modifiers(event))
		get_viewport().set_input_as_handled()
	elif event is InputEventMouseButton and (event.button_index == MOUSE_BUTTON_LEFT or event.button_index == MOUSE_BUTTON_RIGHT):
		var m = _to_screen(get_viewport().get_mouse_position())
		kernel.mouse_x = m.x
		kernel.mouse_y = m.y
		var mods = _modifiers(event)
		if event.button_index == MOUSE_BUTTON_RIGHT:
			mods |= 3 # SCI reads a right click as a shift click
		kernel.push_event(SCIKernel.EV_MOUSE_DOWN if event.pressed else SCIKernel.EV_MOUSE_UP, 0, mods)
		get_viewport().set_input_as_handled()
