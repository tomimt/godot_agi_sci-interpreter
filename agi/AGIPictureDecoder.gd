class_name AGIPictureDecoder
extends RefCounted
## Pixel-exact AGI PICTURE interpreter, a port of the original interpreter's
## behaviour (see ScummVM engines/agi/picture.cpp). Draws into 160x168 index
## buffers: visual (cleared to white, 15) and priority/control (cleared to red, 4).
## A fill only spreads over pixels that still have the clear color.

const WIDTH = 160
const HEIGHT = 168
const MASK_BG = 0
const MASK_LINE = 1
const MASK_FILL = 2

var vis_buf: PackedByteArray
var pri_buf: PackedByteArray
## Optional per-pixel record of what drew it (MASK_*), for debug tools. Indexed
## y * WIDTH + x; left alone if empty.
var pixel_mask: PackedByteArray
var drawing_commands: PackedByteArray

var _c_pos := 0
var _c_scr_on := false
var _c_pri_on := false
var _c_scr_color := 15
var _c_pri_color := 4
var _c_pat_code := 0
var _c_pat_num := 0
var _c_mask_val := MASK_LINE

static func new_visual_buffer() -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(WIDTH * HEIGHT)
	b.fill(15)
	return b

static func new_priority_buffer() -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(WIDTH * HEIGHT)
	b.fill(4)
	return b

## Draw picture data into the given buffers (modified in place). With clear,
## the buffers are reset first (draw.pic); without it the picture is drawn over
## what is already there (overlay.pic).
func decode(data: PackedByteArray, vis: PackedByteArray, pri: PackedByteArray, clear: bool = true) -> void:
	vis_buf = vis
	pri_buf = pri
	drawing_commands = data
	if clear:
		vis_buf.fill(15)
		pri_buf.fill(4)
		if not pixel_mask.is_empty():
			pixel_mask.fill(MASK_BG)

	_c_pos = 0
	_c_scr_on = false
	_c_pri_on = false
	_c_scr_color = 15
	_c_pri_color = 4
	_c_pat_code = 0
	_c_pat_num = 0
	_c_mask_val = MASK_LINE

	var d = drawing_commands
	while _c_pos < d.size():
		var op = d[_c_pos]
		_c_pos += 1
		match op:
			0xF0:
				_c_scr_color = _c_next_byte()
				_c_scr_on = true
			0xF1:
				_c_scr_on = false
			0xF2:
				_c_pri_color = _c_next_byte()
				_c_pri_on = true
			0xF3:
				_c_pri_on = false
			0xF4:
				_c_corner(true)
			0xF5:
				_c_corner(false)
			0xF6:
				_c_line_absolute()
			0xF7:
				_c_line_short()
			0xF8:
				_c_fill_all()
			0xF9:
				_c_pat_code = _c_next_byte()
			0xFA:
				_c_plot_brush()
			0xFF:
				break
			_:
				pass # Unknown opcode / stray parameter byte: skip it

const _CIRCLE_LIST = [0, 1, 4, 9, 16, 25, 37, 50]
const _CIRCLE_DATA = [
	0x8000,
	0x0000, 0xE000, 0x0000,
	0x7000, 0xF800, 0xF800, 0xF800, 0x7000,
	0x3800, 0x7C00, 0xFE00, 0xFE00, 0xFE00, 0x7C00, 0x3800,
	0x1C00, 0x7F00, 0xFF80, 0xFF80, 0xFF80, 0xFF80, 0xFF80, 0x7F00, 0x1C00,
	0x0E00, 0x3F80, 0x7FC0, 0x7FC0, 0xFFE0, 0xFFE0, 0xFFE0, 0x7FC0, 0x7FC0, 0x3F80, 0x1F00, 0x0E00,
	0x0F80, 0x3FE0, 0x7FF0, 0x7FF0, 0xFFF8, 0xFFF8, 0xFFF8, 0xFFF8, 0xFFF8, 0x7FF0, 0x7FF0, 0x3FE0, 0x0F80,
	0x07C0, 0x1FF0, 0x3FF8, 0x7FFC, 0x7FFC, 0xFFFE, 0xFFFE, 0xFFFE, 0xFFFE, 0xFFFE, 0x7FFC, 0x7FFC, 0x3FF8, 0x1FF0, 0x07C0
]


func _c_next_byte() -> int:
	if _c_pos >= drawing_commands.size():
		return 0xFF
	var b = drawing_commands[_c_pos]
	_c_pos += 1
	return b

func _c_param() -> int:
	# Next parameter byte, or -1 (without consuming it) if the next byte is an opcode
	if _c_pos >= drawing_commands.size():
		return -1
	var b = drawing_commands[_c_pos]
	if b >= 0xF0:
		return -1
	_c_pos += 1
	return b

func _c_coords() -> Vector2i:
	# Like ScummVM getNextCoordinates: a lone x is consumed and ignored
	var x = _c_param()
	if x < 0: return Vector2i(-1, -1)
	var y = _c_param()
	if y < 0: return Vector2i(-1, -1)
	return Vector2i(x, y)

func _c_put(x: int, y: int):
	if x < 0 or x >= WIDTH or y < 0 or y >= HEIGHT:
		return
	var idx = y * WIDTH + x
	if _c_scr_on:
		vis_buf[idx] = _c_scr_color
	if _c_pri_on:
		pri_buf[idx] = _c_pri_color
	if (_c_scr_on or _c_pri_on) and idx < pixel_mask.size():
		pixel_mask[idx] = _c_mask_val

func _c_line(x1: int, y1: int, x2: int, y2: int):
	x1 = clampi(x1, 0, WIDTH - 1)
	x2 = clampi(x2, 0, WIDTH - 1)
	y1 = clampi(y1, 0, HEIGHT - 1)
	y2 = clampi(y2, 0, HEIGHT - 1)

	if x1 == x2:
		for y in range(mini(y1, y2), maxi(y1, y2) + 1):
			_c_put(x1, y)
		return
	if y1 == y2:
		for x in range(mini(x1, x2), maxi(x1, x2) + 1):
			_c_put(x, y1)
		return

	var step_x = 1
	var delta_x = x2 - x1
	if delta_x < 0:
		step_x = -1
		delta_x = -delta_x
	var step_y = 1
	var delta_y = y2 - y1
	if delta_y < 0:
		step_y = -1
		delta_y = -delta_y

	var count: int
	var detdelta: int
	var error_x: int
	var error_y: int
	if delta_y > delta_x:
		count = delta_y
		detdelta = delta_y
		error_x = delta_y / 2
		error_y = 0
	else:
		count = delta_x
		detdelta = delta_x
		error_x = 0
		error_y = delta_x / 2

	var x = x1
	var y = y1
	_c_put(x, y)
	while count > 0:
		error_y += delta_y
		if error_y >= detdelta:
			error_y -= detdelta
			y += step_y
		error_x += delta_x
		if error_x >= detdelta:
			error_x -= detdelta
			x += step_x
		_c_put(x, y)
		count -= 1

func _c_corner(y_first: bool):
	var p = _c_coords()
	if p.x < 0: return
	var x1 = p.x
	var y1 = p.y
	_c_put(x1, y1)
	var vertical = y_first
	while true:
		var v = _c_param()
		if v < 0: break
		if vertical:
			_c_line(x1, y1, x1, v)
			y1 = v
		else:
			_c_line(x1, y1, v, y1)
			x1 = v
		vertical = not vertical

func _c_line_absolute():
	var p = _c_coords()
	if p.x < 0: return
	_c_put(p.x, p.y)
	while true:
		var n = _c_coords()
		if n.x < 0: break
		_c_line(p.x, p.y, n.x, n.y)
		p = n

func _c_line_short():
	var p = _c_coords()
	if p.x < 0: return
	var x1 = p.x
	var y1 = p.y
	_c_put(x1, y1)
	while true:
		var disp = _c_param()
		if disp < 0: break
		var dx = (disp >> 4) & 0x0F
		var dy = disp & 0x0F
		if dx & 0x08: dx = -(dx & 0x07)
		if dy & 0x08: dy = -(dy & 0x07)
		_c_line(x1, y1, x1 + dx, y1 + dy)
		x1 += dx
		y1 += dy

func _c_fill_all():
	while true:
		var p = _c_coords()
		if p.x < 0: break
		_c_fill(p.x, p.y)

func _c_fill_check(x: int, y: int) -> bool:
	if x < 0 or x >= WIDTH or y < 0 or y >= HEIGHT:
		return false
	var idx = y * WIDTH + x
	if not _c_pri_on and _c_scr_on and _c_scr_color != 15:
		return vis_buf[idx] == 15
	if _c_pri_on and not _c_scr_on and _c_pri_color != 4:
		return pri_buf[idx] == 4
	return _c_scr_on and vis_buf[idx] == 15 and _c_scr_color != 15

func _c_fill(x: int, y: int):
	if not _c_scr_on and not _c_pri_on:
		return
	# _c_fill_check() and _c_put() inlined (calls per pixel cost more than the
	# work): the fill spreads over visual white (on_vis) or priority red, and
	# writes what _c_put() would. Subclass _c_put() hooks don't act on fills.
	var on_vis: bool
	if _c_scr_on and _c_scr_color != 15:
		on_vis = true
	elif _c_pri_on and not _c_scr_on and _c_pri_color != 4:
		on_vis = false
	else:
		return # _c_fill_check() is false everywhere
	if x < 0 or x >= WIDTH or y < 0 or y >= HEIGHT:
		return
	var scr_on = _c_scr_on
	var pri_on = _c_pri_on
	var scr_color = _c_scr_color
	var pri_color = _c_pri_color
	var mask_size = pixel_mask.size()
	var stack := PackedInt32Array([y * WIDTH + x])
	while not stack.is_empty():
		var p = stack[stack.size() - 1]
		stack.resize(stack.size() - 1)
		var py = p / WIDTH
		var row = py * WIDTH
		if (vis_buf[p] != 15) if on_vis else (pri_buf[p] != 4):
			continue
		var c = p - row - 1
		while c >= 0 and ((vis_buf[row + c] == 15) if on_vis else (pri_buf[row + c] == 4)):
			c -= 1
		c += 1
		var span_up = true
		var span_down = true
		while c < WIDTH:
			var o = row + c
			if (vis_buf[o] != 15) if on_vis else (pri_buf[o] != 4):
				break
			if scr_on:
				vis_buf[o] = scr_color
			if pri_on:
				pri_buf[o] = pri_color
			if o < mask_size:
				pixel_mask[o] = MASK_FILL
			if py > 0 and ((vis_buf[o - WIDTH] == 15) if on_vis else (pri_buf[o - WIDTH] == 4)):
				if span_up:
					stack.push_back(o - WIDTH)
					span_up = false
			else:
				span_up = true
			if py < HEIGHT - 1 and ((vis_buf[o + WIDTH] == 15) if on_vis else (pri_buf[o + WIDTH] == 4)):
				if span_down:
					stack.push_back(o + WIDTH)
					span_down = false
			else:
				span_down = true
			c += 1

func _c_plot_brush():
	while true:
		if _c_pat_code & 0x20:
			var n = _c_param()
			if n < 0: break
			_c_pat_num = n
		var p = _c_coords()
		if p.x < 0: break
		_c_plot_pattern(p.x, p.y)

func _c_plot_pattern(x: int, y: int):
	# Brush plot, ported from NAGI via ScummVM. pat_code bit 0x20 = splatter,
	# 0x10 = square (otherwise circle), low 3 bits = size.
	var pen_size = _c_pat_code & 0x07
	var circle_idx = _CIRCLE_LIST[pen_size]

	var pen_x = x * 2 - pen_size
	if pen_x < 0: pen_x = 0
	var limit = WIDTH * 2 - 2 * pen_size
	if pen_x >= limit: pen_x = limit
	pen_x /= 2
	var pen_start_x = pen_x

	var pen_y = y - pen_size
	if pen_y < 0: pen_y = 0
	limit = (HEIGHT - 1) - 2 * pen_size
	if pen_y >= limit: pen_y = limit

	var t = (_c_pat_num | 0x01) & 0xFF
	var rows = pen_size * 2 + 1
	var pen_final_y = pen_y + rows
	var pen_width = rows * 2
	var square = (_c_pat_code & 0x10) != 0
	var splatter = (_c_pat_code & 0x20) != 0

	while pen_y < pen_final_y:
		var circle_word = _CIRCLE_DATA[circle_idx] if circle_idx < _CIRCLE_DATA.size() else 0
		circle_idx += 1
		var counter = 0
		while counter <= pen_width:
			if square or ((0x8000 >> (counter >> 1)) & circle_word) != 0:
				if splatter:
					var lsb = t & 1
					t = t >> 1
					if lsb != 0:
						t = t ^ 0xB8
				if not splatter or (t & 0x03) == 0x02:
					_c_put(pen_x, pen_y)
			pen_x += 1
			counter += 4
		pen_x = pen_start_x
		pen_y += 1

