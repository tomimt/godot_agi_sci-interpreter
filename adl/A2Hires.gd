class_name A2Hires
extends RefCounted
## Apple II hi-res screen plus the vector picture drawing of Sierra's Hi-Res
## Adventures. A port of ScummVM engines/adl (graphics.h GraphicsMan_v2/v3,
## display_a2.cpp Display_A2).
##
## Screen: 280x192 dots, kept as a linear buffer of 40 bytes per row (the Apple's
## own memory is interleaved, see from_screen_memory). In each byte bits 0-6 are
## seven dots, left to right, and bit 7 picks the color group (violet/green or
## blue/orange) for those dots.
##
## Pictures (280x160 area) are byte codes; bytes >= 0xE0 are opcodes:
##   E0 / E1  corner lines, starting with an x / y step (x values are halved)
##   E2       relative lines: one byte per step, bits 4-6 = dx/2, bit 7 = x sign,
##            bits 0-2 = dy, bit 3 = y sign
##   E3       absolute lines (x halved)
##   E4       fill: pattern number, then seed points
##   E5       clear to white
##   F0-F7    pen color: black, green, violet, white, black2, orange, blue, white2
##   FF       end

const WIDTH = 280
const HEIGHT = 192
const PITCH = 40
const PIC_WIDTH = 280
const PIC_HEIGHT = 160

const FILL_PATTERNS = [
	[0x00, 0x00, 0x00, 0x00], [0x80, 0x80, 0x80, 0x80], [0xff, 0xff, 0xff, 0xff], [0x7f, 0x7f, 0x7f, 0x7f],
	[0x2a, 0x55, 0x2a, 0x55], [0xaa, 0xd5, 0xaa, 0xd5], [0x55, 0x2a, 0x55, 0x2a], [0xd5, 0xaa, 0xd5, 0xaa],
	[0x33, 0x66, 0x4c, 0x19], [0xb3, 0xe6, 0xcc, 0x99], [0x22, 0x44, 0x08, 0x11], [0xa2, 0xc4, 0x88, 0x91],
	[0x11, 0x22, 0x44, 0x08], [0x91, 0xa2, 0xc4, 0x88], [0x6e, 0x5d, 0x3b, 0x77], [0xee, 0xdd, 0xbb, 0xf7],
	[0x5d, 0x3b, 0x77, 0x6e], [0xdd, 0xbb, 0xf7, 0xee], [0x66, 0x4c, 0x19, 0x33], [0xe6, 0xcc, 0x99, 0xb3],
	[0x33, 0x66, 0x4c, 0x19], [0xb3, 0xe6, 0xcc, 0x99]]
const PEN_COLORS = [0x00, 0x2a, 0x55, 0x7f, 0x80, 0xaa, 0xd5, 0xff] # opcodes F0-F7

# Display colors ("dots" mode), an approximation of an Apple II on an NTSC color monitor
const BLACK = Color8(0, 0, 0)
const WHITE = Color8(255, 255, 255)
const VIOLET = Color8(205, 75, 245)
const GREEN = Color8(65, 215, 45)
const BLUE = Color8(40, 150, 255)
const ORANGE = Color8(240, 110, 25)

var fb := PackedByteArray()
## Per dot: 0, or 1 + the fill pattern that drew it (for mixed colors)
var fill_mask := PackedByteArray()
## Problems met while drawing (unexpected bytes), for logging
var warnings := PackedStringArray()
## For ADLUpscale: every line command's points ({points, pen, smooth}), and per
## dot the number (from 1) of the polyline that drew it last, 0 = not a line
var polylines: Array[Dictionary] = []
var line_id := PackedInt32Array()
var _cur_line := 0
## GraphicsMan version for fills: 3 (The Dark Crystal) or 2 (Ulysses and older)
var fill_version := 3

var _data := PackedByteArray()
var _pos := 0
var _color := 0
var _offset := Vector2i.ZERO

func _init() -> void:
	fb.resize(PITCH * HEIGHT)
	fill_mask.resize(WIDTH * HEIGHT)
	line_id.resize(WIDTH * HEIGHT)

## A screen from 8 KB of Apple II hi-res memory (rows are interleaved there)
static func from_screen_memory(mem: PackedByteArray) -> A2Hires:
	var s = A2Hires.new()
	if mem.size() < 0x2000:
		return s
	for y in range(HEIGHT):
		var base = (y & 7) * 0x400 + ((y >> 3) & 7) * 0x80 + (y >> 6) * 0x28
		for k in range(PITCH):
			s.fb[y * PITCH + k] = mem[base + k]
	return s

# --- Display_A2 primitives ------------------------------------------------------------

func _write(x: int, y: int, color: int, mask: int) -> void:
	var i = y * PITCH + x / 7
	fb[i] ^= (color ^ fb[i]) & mask

func _bit(x: int, y: int) -> bool:
	return (fb[y * PITCH + x / 7] >> (x % 7)) & 1 != 0

func put_pixel(x: int, y: int, color: int) -> void:
	if x < 0 or x >= PIC_WIDTH or y < 0 or y >= PIC_HEIGHT:
		return
	var mask = 0x80 | (1 << (x % 7))
	# Black and white exist in both color groups: leave the group bit alone
	if (color & 0x7f) == 0x7f or (color & 0x7f) == 0:
		mask &= 0x7f
	# Two-color patterns flip phase in odd bytes
	if (x / 7) & 1:
		var c = (color << 1) & 0xff
		if c >= 0x40 and c < 0xc0:
			color ^= 0x7f
	_write(x, y, color, mask)
	fill_mask[y * WIDTH + x] = 0
	line_id[y * WIDTH + x] = _cur_line

func clear(color: int = 0xff) -> void:
	var c = (color << 1) & 0xff
	var flip = 0x7f if (c >= 0x40 and c < 0xc0) else 0
	for i in range(fb.size()):
		fb[i] = color
		color ^= flip
	fill_mask.fill(0)
	line_id.fill(0)

## Four-connected line (GraphicsMan_v1::drawLine)
func draw_line(x1: int, y1: int, x2: int, y2: int, color: int) -> void:
	var dx = x2 - x1
	var xs = 1
	if dx < 0:
		dx = -dx
		xs = -1
	var dy = y2 - y1
	var ys = -1
	if dy > 0:
		dy = -dy
		ys = 1
	var x = x1
	var y = y1
	var steps = dx - dy + 1
	var err = dx + dy
	while true:
		put_pixel(x, y, color)
		steps -= 1
		if steps == 0:
			return
		if err < 0:
			y += ys
			err += dx
		else:
			x += xs
			err += dy

# --- Fill (GraphicsMan_v3) -----------------------------------------------------------

func _pattern_color(x: int, y: int, pattern: int) -> int:
	return FILL_PATTERNS[pattern][(((y & 1) << 1) + ((x / 7) & 3)) % 4]

func _can_fill(x: int, y: int) -> bool:
	return x + 1 < WIDTH and _bit(x, y) and _bit(x + 1, y)

func _fill_row(x: int, y: int, pattern: int) -> void:
	var color = _pattern_color(x, y, pattern)
	var row = y * WIDTH
	var tag = pattern + 1
	_write(x, y, color, 0x80)
	_write(x, y, color, 1 << (x % 7))
	fill_mask[row + x] = tag
	line_id[row + x] = 0
	# Left: stops at the first unlit dot (v3 tests before setting the group bit)
	var lx = x - 1
	while lx >= 0:
		if not _bit(lx, y):
			break
		if lx % 7 == 6:
			color = _pattern_color(lx, y, pattern)
			_write(lx, y, color, 0x80)
		_write(lx, y, color, 1 << (lx % 7))
		fill_mask[row + lx] = tag
		line_id[row + lx] = 0
		lx -= 1
	# Right: the group bit is set before the dot is tested
	color = _pattern_color(x, y, pattern)
	var rx = x + 1
	while rx < PIC_WIDTH:
		if rx % 7 == 0:
			color = _pattern_color(rx, y, pattern)
			_write(rx, y, color, 0x80)
		if not _bit(rx, y):
			break
		_write(rx, y, color, 1 << (rx % 7))
		fill_mask[row + rx] = tag
		line_id[row + rx] = 0
		rx += 1

## Raw bit at x (may run into the next row's first byte at x = 280, like
## Display_A2::getPixelBit)
func _raw_bit(x: int, y: int) -> bool:
	var i = y * PITCH + x / 7
	if i >= fb.size():
		return false
	return (fb[i] >> (x % 7)) & 1 != 0

func _fill_at(x: int, y: int, pattern: int) -> void:
	if fill_version == 2:
		_fill_at_v2(x, y, pattern)
		return
	if not _can_fill(x, y):
		return
	_fill_row(x, y, pattern)
	var q = y - 1
	while q >= 0 and _can_fill(x, q):
		_fill_row(x, q, pattern)
		q -= 1
	q = y + 1
	while q < PIC_HEIGHT and _can_fill(x, q):
		_fill_row(x, q, pattern)
		q += 1

# GraphicsMan_v2: the seed's own bit decides what is filled (lit or unlit dots),
# the fill first moves up into the open space and then fills going down, and
# moving left sets the color group before testing the dot.
func _can_fill_v2(x: int, y: int, stop: bool) -> bool:
	return _raw_bit(x, y) != stop and _raw_bit(x + 1, y) != stop

func _fill_at_v2(x: int, y: int, pattern: int) -> void:
	var stop = not _bit(x, y)
	var q = y - 1
	while q >= 0 and _can_fill_v2(x, q, stop):
		q -= 1
	q += 1
	while q < PIC_HEIGHT and _can_fill_v2(x, q, stop):
		_fill_row_v2(x, q, pattern, stop)
		q += 1

func _fill_row_v2(x: int, y: int, pattern: int, stop: bool) -> void:
	var color = _pattern_color(x, y, pattern)
	var row = y * WIDTH
	var tag = pattern + 1
	_write(x, y, color, 0x80)
	_write(x, y, color, 1 << (x % 7))
	fill_mask[row + x] = tag
	line_id[row + x] = 0
	var lx = x - 1
	while lx >= 0:
		if lx % 7 == 6:
			color = _pattern_color(lx, y, pattern)
			_write(lx, y, color, 0x80)
		if _bit(lx, y) == stop:
			break
		_write(lx, y, color, 1 << (lx % 7))
		fill_mask[row + lx] = tag
		line_id[row + lx] = 0
		lx -= 1
	color = _pattern_color(x, y, pattern)
	var rx = x + 1
	while rx < PIC_WIDTH:
		if rx % 7 == 0:
			color = _pattern_color(rx, y, pattern)
			_write(rx, y, color, 0x80)
		if _bit(rx, y) == stop:
			break
		_write(rx, y, color, 1 << (rx % 7))
		fill_mask[row + rx] = tag
		line_id[row + rx] = 0
		rx += 1

# --- Picture interpreter --------------------------------------------------------------

## Next parameter byte, or -1 (not consumed) at an opcode or the end of data
func _param() -> int:
	if _pos >= _data.size():
		return -1
	var b = _data[_pos]
	if b >= 0xe0:
		return -1
	_pos += 1
	return b

func _point() -> Vector2i:
	var a = _param()
	if a < 0:
		return Vector2i(-1, -1)
	var b = _param()
	if b < 0:
		return Vector2i(-1, -1)
	return Vector2i((a + _offset.x) << 1, b + _offset.y)

## Draw a picture over the current screen; offset moves it (item pictures)
func draw_picture(data: PackedByteArray, offset := Vector2i.ZERO) -> void:
	_data = data
	_pos = 0
	_color = 0
	_offset = offset
	while _pos < _data.size():
		var op = _data[_pos]
		_pos += 1
		match op:
			0xe0, 0xe1:
				_corners(op == 0xe1)
			0xe2:
				_relative_lines()
			0xe3:
				_absolute_lines()
			0xe4:
				_fill()
			0xe5:
				clear(0xff)
				_color = 0
			0xff:
				return
			_:
				if op >= 0xf0 and op <= 0xf7:
					_color = PEN_COLORS[op - 0xf0]
				else:
					warnings.append("unexpected byte %02X at %d" % [op, _pos - 1])

func _corners(y_first: bool) -> void:
	var p = _point()
	if p.x < 0:
		return
	var do_x = not y_first
	while true:
		if do_x:
			var b = _param()
			if b < 0:
				return
			var n = (b + _offset.x) << 1
			_line_begin(false, p)
			put_pixel(p.x, p.y, _color)
			draw_line(p.x, p.y, n, p.y, _color)
			_line_end(Vector2i(n, p.y))
			p.x = n
		do_x = true
		var b = _param()
		if b < 0:
			return
		var n = b + _offset.y
		# Vertical lines are two dots wide so they keep their color
		_line_begin(false, p)
		put_pixel(p.x, p.y, _color)
		draw_line(p.x, p.y, p.x, n, _color)
		_line_end(Vector2i(p.x, n))
		_line_begin(false, p + Vector2i(1, 0))
		put_pixel(p.x + 1, p.y, _color)
		draw_line(p.x + 1, p.y, p.x + 1, n, _color)
		_line_end(Vector2i(p.x + 1, n))
		p.y = n

func _relative_lines() -> void:
	var p = _point()
	if p.x < 0:
		return
	_line_begin(true, p)
	put_pixel(p.x, p.y, _color)
	while true:
		var n = _param()
		if n < 0:
			break
		var h = (n & 0x70) >> 4
		var l = n & 7
		var q = p
		q.x += -(h << 1) if n & 0x80 else (h << 1)
		q.y += -l if n & 8 else l
		draw_line(p.x, p.y, q.x, q.y, _color)
		_line_point(q)
		p = q
	_line_end()

func _absolute_lines() -> void:
	var p = _point()
	if p.x < 0:
		return
	_line_begin(true, p)
	put_pixel(p.x, p.y, _color)
	while true:
		var q = _point()
		if q.x < 0:
			break
		draw_line(p.x, p.y, q.x, q.y, _color)
		_line_point(q)
		p = q
	_line_end()

# --- Line recording (for ADLUpscale) -------------------------------------------------

func _line_begin(smooth: bool, p: Vector2i) -> void:
	polylines.append({"points": PackedVector2Array([Vector2(p)]), "pen": _color, "smooth": smooth})
	_cur_line = polylines.size()

func _line_point(p: Vector2i) -> void:
	var pts: PackedVector2Array = polylines[_cur_line - 1].points
	pts.append(Vector2(p))
	polylines[_cur_line - 1].points = pts

func _line_end(last := Vector2i(-1, -1)) -> void:
	if last.x >= 0:
		_line_point(last)
	_cur_line = 0

## Display color of a pen byte (PEN_COLORS) for smoothed lines
static func pen_color(pen: int, mixed: bool) -> Color:
	_init_mix()
	match PEN_COLORS.find(pen):
		1:
			return _mix_dots[2] if mixed else GREEN
		2:
			return _mix_dots[0] if mixed else VIOLET
		3, 7:
			return WHITE
		5:
			return _mix_dots[3] if mixed else ORANGE
		6:
			return _mix_dots[1] if mixed else BLUE
	return BLACK

## The picture `scale` times larger with smoothed lines (ADLUpscale)
func to_hires_image(scale: int, mixed: bool = false) -> Image:
	var low = to_image(PIC_HEIGHT, mixed, true)
	var lines := []
	for pl in polylines:
		lines.append({"points": pl.points, "color": pen_color(pl.pen, mixed), "smooth": pl.smooth})
	return ADLUpscale.render(low, line_id, WIDTH, 0, lines, scale)

func _fill() -> void:
	var pattern = _param()
	if pattern < 0:
		return
	if pattern >= FILL_PATTERNS.size():
		warnings.append("invalid fill pattern %d" % pattern)
		return
	while true:
		var p = _point()
		if p.x < 0:
			return
		if p.x < PIC_WIDTH and p.y < PIC_HEIGHT:
			_fill_at(p.x, p.y, pattern)

# --- Output --------------------------------------------------------------------------

# --- Mixed colors ----------------------------------------------------------------------
# On a real Apple II the dots of a dither pattern blur together on the screen.
# NTSC model: each dot is two half-dots (shifted by one when the color group bit
# is set), the color signal repeats every four half-dots, and a color is the sum
# over the four phases of (share of lit half-dots) * basis color. The basis was
# fitted to the Apple II 16-color palette (two lit phases give violet, blue,
# green, orange, one gives the dark colors, all four white).
const NTSC_BASIS = [
	Vector3(0.6583, 0.0833, 0.2333), Vector3(0.1, 0.0417, 0.6833),
	Vector3(-0.1583, 0.4167, 0.2667), Vector3(0.4, 0.4583, -0.1833)]

static var _mix_colors: Array[Color] = []
static var _mix_dots: Array[Color] = []

static func ntsc_color(lit: Array) -> Color:
	var v = Vector3.ZERO
	for k in range(4):
		v += NTSC_BASIS[k] * lit[k]
	return Color(clampf(v.x, 0, 1), clampf(v.y, 0, 1), clampf(v.z, 0, 1))

## The solid color a fill pattern blends into: averaged over one full repeat,
## 28 dots (4 bytes) by 2 rows
static func pattern_mix_color(pattern: int) -> Color:
	var lit = [0.0, 0.0, 0.0, 0.0]
	var total = [0.0, 0.0, 0.0, 0.0]
	for y in range(2):
		for x in range(28):
			var b = FILL_PATTERNS[pattern][(((y & 1) << 1) + ((x / 7) & 3)) % 4]
			var on = (b >> (x % 7)) & 1
			for h in range(2):
				var phase = (2 * x + h + (b >> 7)) % 4
				total[phase] += 1.0
				lit[phase] += on
	for k in range(4):
		lit[k] /= total[k]
	return ntsc_color(lit)

static func _init_mix() -> void:
	if not _mix_colors.is_empty():
		return
	for p in range(FILL_PATTERNS.size()):
		_mix_colors.append(pattern_mix_color(p))
	# Lone dots: even/odd column, color group 0/1 -> violet, blue, green, orange
	_mix_dots = [ntsc_color([1, 1, 0, 0]), ntsc_color([0, 1, 1, 0]),
		ntsc_color([0, 0, 1, 1]), ntsc_color([1, 0, 0, 1])]

## The screen's top `rows` rows as colors. Two lit dots side by side show white;
## a lone dot shows the color of its column parity and color group; an unlit dot
## between two lit ones takes their color (NTSC color artifacting, simplified).
## With mixed, dots drawn by a fill show the solid color the fill's dither
## pattern blends into, and lone dots use the NTSC model's colors. With plain,
## dots no fill drew are just white or black (no color fringes; for ADLUpscale,
## which redraws the lines in their pen colors).
func to_image(rows: int = HEIGHT, mixed: bool = false, plain: bool = false) -> Image:
	if mixed:
		_init_mix()
	var rgb := PackedByteArray()
	rgb.resize(WIDTH * rows * 3)
	var bits := PackedByteArray()
	bits.resize(WIDTH + 2)
	var group := PackedByteArray()
	group.resize(WIDTH + 2)
	var o = 0
	for y in range(rows):
		bits.fill(0)
		for x in range(WIDTH):
			var b = fb[y * PITCH + x / 7]
			bits[x + 1] = (b >> (x % 7)) & 1
			group[x + 1] = b >> 7
		for x in range(WIDTH):
			var c: Color
			var tag = fill_mask[y * WIDTH + x] if mixed else 0
			if tag != 0:
				c = _mix_colors[tag - 1]
			elif plain and fill_mask[y * WIDTH + x] == 0:
				c = WHITE if bits[x + 1] else BLACK
			elif bits[x + 1]:
				if bits[x] or bits[x + 2]:
					c = WHITE
				else:
					c = _dot_color(x, group[x + 1], mixed)
			elif bits[x] and bits[x + 2]:
				c = _dot_color(x - 1, group[x], mixed)
			else:
				c = BLACK
			rgb[o] = c.r8
			rgb[o + 1] = c.g8
			rgb[o + 2] = c.b8
			o += 3
	return Image.create_from_data(WIDTH, rows, false, Image.FORMAT_RGB8, rgb)

static func _dot_color(x: int, grp: int, mixed: bool = false) -> Color:
	if mixed:
		return _mix_dots[(x % 2) * 2 + grp]
	if x % 2 == 0:
		return BLUE if grp else VIOLET
	return ORANGE if grp else GREEN
