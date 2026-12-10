class_name A8Hires
extends RefCounted
## Atari 8-bit screen and picture drawing of Sierra's Hi-Res Adventure #6 (The Dark
## Crystal, Atari version). The pictures use the same byte codes as the Apple II
## version (see A2Hires), redrawn by the game's own routines. This is a
## transliteration of that 6502 code ($6BD0-$71FC in memory once the game runs),
## checked pixel for pixel against the original on every picture.
##
## Screen: ANTIC mode F, 320x192 pixels, 40 bytes per row, bit 7 = leftmost pixel.
## In pictures a set bit is dark (luminance 2) on a light background (luminance 12).
## The picture area is the Apple's 280x160 at x = 2 * x + 20 + phase, framed by a
## black border. Colors come from NTSC artifacting: light pixels at odd x show
## blue, at even x orange. (The game asks whether a test triangle looks blue and
## shifts everything by one pixel, `phase`, if not; 1 is its default.)
##
## Pens (F0-F7) and fills are 4x2 bit patterns: for pens, the high nibble covers
## even rows and the low nibble odd rows, indexed by x & 3. Pens 00 and FF are
## solid black and white. Fills write whole bytes where they can: the even and
## odd row bytes of FILL_PATTERNS.

const WIDTH = 320
const HEIGHT = 192
const PITCH = 40
const PIC_ROWS = 160
## The picture with its frame: x from 19 + phase to 300 + phase, rows 0-160
const FRAME_LEFT = 19
const FRAME_RIGHT = 300
const FRAME_BOTTOM = 160

const PEN_PATTERNS = [0x00, 0xcb, 0x5a, 0xff, 0x00, 0x55, 0xaa, 0xff] # opcodes F0-F7
## Fill patterns: even row byte << 8 | odd row byte
const FILL_PATTERNS = [0x0000, 0x0000, 0xffff, 0xffff, 0xccbb, 0x5555, 0x44aa, 0xaaaa,
	0x2288, 0xeebb, 0xeebb, 0x77dd, 0x55aa, 0xaabb, 0xcc33, 0x4411, 0x55aa, 0x2288,
	0x2288, 0x44aa, 0xaa88, 0x4400]

## Color registers in pictures: background $0C, pixels $02 (gray hue)
const LIGHT = Color8(206, 206, 206)
const DARK = Color8(34, 34, 34)

var fb := PackedByteArray()
## Per pixel: 0, or what drew it, for mixed colors: 1 + fill pattern, or
## 64 + pen number for pixels a patterned pen drew
var tags := PackedByteArray()
var phase := 1
## Title screens are light pixels on black and fill the whole width
var is_title := false
var warnings := PackedStringArray()
## For ADLUpscale: every line command's points ({points, pen, smooth}), and per
## pixel the number (from 1) of the polyline that drew it last, 0 = not a line
var polylines: Array[Dictionary] = []
var line_id := PackedInt32Array()
var _cur_line := 0

# Drawing state, named after the game's variables
var _x := 0       # $5B/$5C
var _y := 0       # $5A
var _addr := 0    # $CB/$CC, relative to the screen
var _a0 := 0x7f   # $A0: inverted mask of the current pixel
var _tx := 0      # $8988/$8989
var _ty := 0      # $898F
var _color := 0   # $8987: pen pattern
var _draw := 0    # $898C: pattern in use
var _p9e := 0     # fill bytes for even / odd rows
var _p9f := 0
var _tag := 0
var _pen_tag := 0
var _data := PackedByteArray()
var _pos := 0

func _init() -> void:
	fb.resize(PITCH * HEIGHT)
	tags.resize(WIDTH * HEIGHT)
	line_id.resize(WIDTH * HEIGHT)

## A title screen: run-length data (count, value pairs; count 0 = 256) that
## unpacks into the top 25 pages of the screen
static func from_packed(src: PackedByteArray) -> A8Hires:
	var s = A8Hires.new()
	s.is_title = true
	var out = 0
	var base = 0
	var i = 0
	var limit = 25 * 256
	while out < limit:
		if base + ((i + 1) & 0xff) >= src.size():
			s.warnings.append("title data ends early")
			break
		var n = src[base + i]
		if n == 0:
			n = 256
		i = (i + 1) & 0xff
		var v = src[base + i]
		for k in range(n):
			if out >= limit:
				break
			s.fb[out] = v
			out += 1
		i = (i + 1) & 0xff
		if i == 0:
			base += 256
	return s

# --- Primitives ------------------------------------------------------------------------

func _mask(x: int) -> int:
	return 0xff ^ (0x80 >> (x & 7))

func _move_to() -> void: # $6CD3
	_x = _tx
	_y = _ty
	_addr = _y * PITCH + (_x >> 3)
	_a0 = _mask(_x)

func _rd() -> int:
	if _addr < 0 or _addr >= fb.size():
		return 0
	return fb[_addr]

func _wr(v: int) -> void:
	if _addr >= 0 and _addr < fb.size():
		fb[_addr] = v

func _is_set() -> bool: # $71BE
	return ((_a0 ^ 0xff) & _rd()) != 0

func _plot() -> void: # $6D3E
	var dark: bool
	if _draw == 0:
		dark = true
	elif _draw == 0xff:
		dark = false
	else:
		var sh = (_x & 3) + (4 if _y & 1 else 0)
		dark = (_draw & (0x80 >> sh)) != 0
	if dark:
		_wr(_rd() | (_a0 ^ 0xff))
	else:
		_wr(_rd() & _a0)
	_tag_pixel(_x, _y, _tag if _tag != 0 else _pen_tag)
	if _x >= 0 and _x < WIDTH and _y >= 0 and _y < HEIGHT:
		line_id[_y * WIDTH + _x] = _cur_line if _tag == 0 else 0

func _tag_pixel(x: int, y: int, t: int) -> void:
	if x >= 0 and x < WIDTH and y >= 0 and y < HEIGHT:
		tags[y * WIDTH + x] = t

func _left() -> void: # $6DFB
	_x -= 1
	if _a0 == 0x7f:
		_addr -= 1
	_a0 = _mask(_x)

func _right() -> void: # $6E19
	_x += 1
	if _a0 == 0xfe:
		_addr += 1
	_a0 = _mask(_x)

func _up() -> void: # $6E38
	_y = (_y - 1) & 0xff
	_addr -= PITCH

func _down() -> void: # $6E4D
	_y = (_y + 1) & 0xff
	_addr += PITCH

## Line from the current point to (_tx, _ty), without its first point: Applesoft's
## HGLIN ($6D84)
func _line() -> void:
	var d = (_tx & 0xffff) - (_x & 0xffff)
	var left = d < 0
	var adx = absi(d)
	var a5 = adx & 0xff
	var a6 = (adx >> 8) & 0xff
	var a7 = a5
	var a8 = a6
	var dy = _ty - _y
	var down = dy > 0
	var a9 = 0xff ^ absi(dy)
	var count = (-(adx + absi(dy) + 1)) & 0xffff
	var c = 1
	var r = 0
	# Enter at $6DCC
	r = a7 + a9 + c
	a7 = r & 0xff
	c = 1 if r > 0xff else 0
	r = a8 - (1 - c)
	var next_a8 = r & 0xff
	c = 1 if r >= 0 else 0
	while true:
		a8 = next_a8 # $6DD6
		count = (count + 1) & 0xffff
		if count == 0:
			return
		if c:
			# $6DC4: x step
			if left:
				_left()
			else:
				_right()
			_plot()
			r = a7 + a9 + 1
			a7 = r & 0xff
			c = 1 if r > 0xff else 0
			r = a8 - (1 - c)
			next_a8 = r & 0xff
			c = 1 if r >= 0 else 0
			continue
		# $6DE5: y step
		if down:
			_down()
		else:
			_up()
		_plot()
		r = a7 + a5
		a7 = r & 0xff
		c = 1 if r > 0xff else 0
		var s = a8 + a6 + c
		var overflow = ((a8 ^ s) & (a6 ^ s) & 0x80) != 0
		next_a8 = s & 0xff
		c = 1 if s > 0xff else 0
		if overflow:
			# Falls into $6DF8: one more x step, then out
			if next_a8 & 0x80:
				_left()
			else:
				_right()
			return

# --- Picture interpreter -----------------------------------------------------------------

func _xconv(b: int) -> int: # $6CBD
	return (b + 10) * 2 + phase

## E5: clear to light and draw the frame's left, bottom and right edges ($6E63)
func clear() -> void:
	fb.fill(0)
	tags.fill(0)
	line_id.fill(0)
	_color = 0
	_draw = 0
	_tag = 0
	_pen_tag = 0
	_tx = FRAME_LEFT + phase
	_ty = 0
	_line_begin(false)
	_move_to()
	_plot()
	_ty = FRAME_BOTTOM
	_line()
	_line_point()
	_tx = FRAME_RIGHT + phase
	_line()
	_line_point()
	_ty = 0
	_line()
	_line_point()
	_line_end()

## Top and bottom edges of the frame, drawn after every picture ($6C48)
func _frame() -> void:
	_draw = 0
	_tag = 0
	_pen_tag = 0
	for y in [0, PIC_ROWS - 1]:
		_ty = y
		_tx = FRAME_LEFT + phase
		_line_begin(false)
		_move_to()
		_plot()
		_tx = FRAME_RIGHT + phase
		_line()
		_line_point()
		_line_end()

func draw_picture(data: PackedByteArray) -> void:
	_data = data
	_pos = 0
	while _pos < _data.size():
		var op = _data[_pos]
		_pos += 1
		if op == 0xff:
			break
		match op:
			0xe0:
				_corners(false)
			0xe1:
				_corners(true)
			0xe2:
				_relative_lines()
			0xe3:
				_absolute_lines()
			0xe4:
				_fill()
			0xe5:
				clear()
			_:
				if op >= 0xf0 and op <= 0xf7:
					_color = PEN_PATTERNS[op - 0xf0]
				else:
					warnings.append("unexpected byte %02X at %d" % [op, _pos - 1])
	_frame()

## Next parameter, or -1 at a command or the end. A pen color met here only
## changes the color for the next command: the bytes after it still feed the
## open command (the game's dispatcher returns to it).
func _param() -> int:
	while _pos < _data.size():
		var b = _data[_pos]
		if b >= 0xf0 and b <= 0xf7:
			_color = PEN_PATTERNS[b - 0xf0]
			_pos += 1
			continue
		if b >= 0xe0:
			return -1
		_pos += 1
		return b
	return -1

## Pen and start point of a line command
func _start() -> bool:
	_draw = _color
	_tag = 0
	_pen_tag = 0
	if _color != 0 and _color != 0xff:
		_pen_tag = 64 + PEN_PATTERNS.find(_color)
	var b = _param()
	if b < 0:
		return false
	_tx = _xconv(b)
	b = _param()
	if b < 0:
		return false
	_ty = b
	return true

func _absolute_lines() -> void: # $6FE6
	if not _start():
		return
	_line_begin(true)
	_move_to()
	_plot()
	while true:
		var b = _param()
		if b < 0:
			break
		_tx = _xconv(b)
		b = _param()
		if b < 0:
			break
		_ty = b
		_line()
		_line_point()
	_line_end()

func _relative_lines() -> void: # $6F6C
	if not _start():
		return
	_line_begin(true)
	_move_to()
	_plot()
	while true:
		var b = _param()
		if b < 0:
			break
		var dx = (b & 0x70) >> 3
		var dy = b & 7
		if b & 0x80:
			_tx = (_tx - dx) & 0xffff
		else:
			_tx = (_tx + dx) & 0xffff
		if b & 8 and _ty - dy >= 0:
			_ty -= dy
		else:
			_ty = (_ty + dy) & 0xff
		_line()
		_line_point()
	_line_end()

## Vertical part of a corner: two lines side by side, down (or up) to row b
func _double_vertical(b: int) -> void: # $6F10
	var from_y = _ty
	_line_begin(false, Vector2i(_x, _y))
	_ty = b
	_line()
	_line_end(Vector2i(_x, b))
	_tx += 1
	_ty = from_y
	_line_begin(false)
	_move_to()
	_plot()
	_ty = b
	_line()
	_line_point()
	_line_end()

func _corners(y_first: bool) -> void: # $6EE3 / $6F48
	if not _start():
		return
	if y_first:
		var b = _param()
		if b < 0:
			return
		_line_begin(false)
		_move_to()
		_plot()
		_line_end()
		_double_vertical(b)
	var first = not y_first
	while true:
		var b = _param()
		if b < 0:
			return
		if first:
			# The start point is drawn only once the next x has been read
			_line_begin(false)
			_move_to()
			_plot()
			first = false
		else:
			_line_begin(false, Vector2i(_x, _y))
		_tx = _xconv(b)
		_line()
		_line_point()
		_line_end()
		b = _param()
		if b < 0:
			return
		_double_vertical(b)

func _fill() -> void: # $701C
	var n = _param()
	if n < 0:
		return
	if n >= FILL_PATTERNS.size():
		warnings.append("invalid fill pattern %d" % n)
		n = 0
	var pat = FILL_PATTERNS[n]
	_p9e = pat >> 8
	_p9f = pat & 0xff
	_draw = (_p9e & 0xf0) | (_p9f & 0x0f)
	while true:
		var b = _param()
		if b < 0:
			return
		_tx = _xconv(b)
		b = _param()
		if b < 0:
			return
		_ty = b
		_tag = n + 1
		_fill_seed()
		_tag = 0

## Is the pixel right of the column (x = _tx) clear on the current row?
## Leaves the current point at the column.
func _right_clear() -> bool:
	_ty = _y
	if (_tx & 7) == 7:
		_tx += 1
		_move_to()
		_tx -= 1
		var clear_right = not _is_set()
		_move_to()
		return clear_right
	_a0 = _mask(_x + 1)
	var r = not _is_set()
	_a0 = _mask(_x)
	return r

## Rows from the seed up while the column pixel and the one right of it are clear,
## then from the seed down ($703B-$71BB)
func _fill_seed() -> void:
	var seed_y = _ty
	_move_to()
	if _is_set():
		return
	var going_up = true
	var state = 0 # 0 = fill this row (up phase), 1 = step up, 2 = step down, 3 = turn
	var guard = 0
	while guard < 100000:
		guard += 1
		match state:
			0: # $70B7
				if not _right_clear():
					# On the seed row itself the seed is abandoned
					if (_tx & 7) == 7 and _y == seed_y:
						return
					state = 3
					continue
				_fill_row()
				_ty = _y
				_move_to()
				state = 1 if going_up else 2
			1: # $70AB
				if _y == 0:
					state = 3
					continue
				_up()
				if _is_set():
					state = 3
					continue
				state = 0
			2: # $7063
				_down()
				if _is_set():
					return
				if not _right_clear():
					return
				_fill_row()
				_ty = _y
				_move_to()
			3: # $7105
				going_up = false
				_ty = seed_y
				_move_to()
				state = 2

## Scan left to the edge, then fill right to the next one ($710E)
func _fill_row() -> void:
	var bytewise = _rd() == 0
	if bytewise:
		_x &= ~7
	while true:
		if not bytewise:
			# $711B: pixel by pixel to the byte's start
			var hit = false
			while _x & 7:
				_left()
				if _is_set():
					hit = true
					break
			if hit:
				break
		# $712C: whole empty bytes
		while true:
			_addr -= 1
			if _rd() != 0:
				break
			_x -= 8
		_x -= 1
		_a0 = _mask(_x)
		if _is_set():
			break
		bytewise = false
	# $7158
	while true:
		_right()
		if _is_set():
			return
		if _x & 7:
			_plot()
			continue
		if _rd() == 0:
			var v: int
			if _draw == 0 or _draw == 0xff:
				v = _draw ^ 0xff
			else:
				v = _p9f if _y & 1 else _p9e
			while true:
				_wr(v)
				for k in range(8):
					_tag_pixel(_x + k, _y, _tag)
					if _x + k < WIDTH and _y < HEIGHT:
						line_id[_y * WIDTH + _x + k] = 0
				_addr += 1
				_x += 8
				if _rd() != 0:
					break
		if _is_set():
			return
		_plot()

# --- Line recording (for ADLUpscale) -------------------------------------------------

## Start a polyline at `p`, or at the target point (_tx, _ty)
func _line_begin(smooth: bool, p := Vector2i(-1, -1)) -> void:
	if p.x < 0:
		p = Vector2i(_tx, _ty)
	polylines.append({"points": PackedVector2Array([Vector2(p)]), "pen": _draw, "smooth": smooth})
	_cur_line = polylines.size()

## Add `p`, or the target point, to the current polyline
func _line_point(p := Vector2i(-1, -1)) -> void:
	if p.x < 0:
		p = Vector2i(_tx, _ty)
	var pts: PackedVector2Array = polylines[_cur_line - 1].points
	pts.append(Vector2(p))
	polylines[_cur_line - 1].points = pts

func _line_end(last := Vector2i(-1, -1)) -> void:
	if last.x >= 0:
		_line_point(last)
	_cur_line = 0

## Display color of a pen pattern for smoothed lines
static func pen_color(pen: int) -> Color:
	_init_colors()
	if pen == 0:
		return DARK
	if pen == 0xff:
		return LIGHT
	var i = PEN_PATTERNS.find(pen)
	return _mix_pen[i] if i >= 0 else DARK

## The picture `scale` times larger with smoothed lines (ADLUpscale); title
## screens are returned as they are
func to_hires_image(scale: int, mixed: bool = false) -> Image:
	if is_title:
		return to_image(-1, mixed)
	var low = to_image(-1, mixed, true)
	var lines := []
	for pl in polylines:
		lines.append({"points": pl.points, "color": pen_color(pl.pen), "smooth": pl.smooth})
	return ADLUpscale.render(low, line_id, WIDTH, FRAME_LEFT + phase, lines, scale)

# --- Output -------------------------------------------------------------------------

static var _mix_fill: Array[Color] = []
static var _mix_pen: Array[Color] = []
static var _blue: Color
static var _orange: Color

## Pixels are half a color clock wide like the Apple's dots, so the same NTSC
## model (A2Hires.ntsc_color) applies: pixel x covers phases (2x + 3) % 4 and
## (2x + 4) % 4, which puts lone light pixels at odd x on blue.
static func _pattern_color(even: int, odd: int) -> Color:
	var lit = [0.0, 0.0, 0.0, 0.0]
	for row in [even, odd]:
		for x in range(8):
			if (row >> (7 - x)) & 1 == 0:
				lit[(2 * x + 3) % 4] += 1.0 / 8.0
				lit[(2 * x + 4) % 4] += 1.0 / 8.0
	return _shade(A2Hires.ntsc_color(lit))

static func _shade(c: Color) -> Color:
	# The model's black and white become the two luminances in use
	return Color(lerpf(DARK.r, LIGHT.r, c.r), lerpf(DARK.g, LIGHT.g, c.g), lerpf(DARK.b, LIGHT.b, c.b))

static func _init_colors() -> void:
	if not _mix_fill.is_empty():
		return
	for p in FILL_PATTERNS:
		# Like _fill_row: a pattern whose pen byte is 00 / FF fills solid black / white
		var pen = ((p >> 8) & 0xf0) | (p & 0x0f)
		if pen == 0:
			_mix_fill.append(DARK)
		elif pen == 0xff:
			_mix_fill.append(LIGHT)
		else:
			_mix_fill.append(_pattern_color(p >> 8, p & 0xff))
	for c in PEN_PATTERNS:
		_mix_pen.append(_pattern_color((c >> 4) * 0x11, (c & 15) * 0x11))
	_blue = _shade(A2Hires.ntsc_color([0, 1, 1, 0]))
	_orange = _shade(A2Hires.ntsc_color([1, 0, 0, 1]))

## The picture (with its frame) or the whole title screen as colors. A light
## pixel next to another light one is white, a lone one takes the color of its
## column, and a dark pixel between two light ones takes their color (NTSC
## artifacting, simplified). With mixed, pixels drawn by a fill or a patterned pen
## show the solid color the pattern blends into. With plain, pixels no fill or
## patterned pen drew are just light or dark (no color fringes; for ADLUpscale,
## which redraws the lines in their pen colors).
func to_image(_rows: int = -1, mixed: bool = false, plain: bool = false) -> Image:
	_init_colors()
	var x0 = 0
	var w = WIDTH
	var h = PIC_ROWS
	var bright = Color.WHITE
	var dim = Color.BLACK
	if not is_title:
		x0 = FRAME_LEFT + phase
		w = FRAME_RIGHT - FRAME_LEFT + 1
		h = FRAME_BOTTOM + 1
		bright = LIGHT
		dim = DARK
	var rgb := PackedByteArray()
	rgb.resize(w * h * 3)
	var light := PackedByteArray()
	light.resize(WIDTH + 2)
	var o = 0
	for y in range(h):
		for x in range(WIDTH):
			var bit = (fb[y * PITCH + (x >> 3)] >> (7 - (x & 7))) & 1
			light[x + 1] = bit if is_title else 1 - bit
		light[0] = 0
		light[WIDTH + 1] = 0
		for x in range(x0, x0 + w):
			var c: Color
			var tag = tags[y * WIDTH + x] if mixed else 0
			if tag != 0:
				c = _mix_pen[tag - 64] if tag >= 64 else _mix_fill[tag - 1]
			elif plain and tags[y * WIDTH + x] == 0:
				c = bright if light[x + 1] else dim
			elif light[x + 1]:
				if light[x] or light[x + 2]:
					c = bright
				else:
					c = _blue if x & 1 else _orange
			elif light[x] and light[x + 2]:
				c = _blue if (x - 1) & 1 else _orange
			else:
				c = dim
			rgb[o] = c.r8
			rgb[o + 1] = c.g8
			rgb[o + 2] = c.b8
			o += 3
	return Image.create_from_data(w, h, false, Image.FORMAT_RGB8, rgb)
