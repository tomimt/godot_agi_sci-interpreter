class_name SCIPicture
extends RefCounted
## SCI0 (EGA) picture decoder: a port of ScummVM engines/sci/graphics/picture.cpp
## (drawVectorData, vectorFloodFill, vectorPattern*) and the parts of screen.cpp
## it uses (drawLine, vectorIsFillMatch, dither). Keep it exact: no heuristics.
##
## The screen is 320x200 and the picture port starts at row 10 (the menu bar
## above it), as in the original. After decode(), vis/pri/ctl hold the 320x190
## picture area: vis as EGA colors 0-15 (dithered), pri and ctl as 0-15.
## While drawing, a visual pixel holds two colors c1 | (c1 ^ c2) << 4; dither()
## picks one per pixel in a checkerboard at the end.

const SCREEN_W = 320
const SCREEN_H = 200
const PORT_TOP = 10
const PIC_H = 190

const MASK_VISUAL = 1
const MASK_PRIORITY = 2
const MASK_CONTROL = 4

const PATTERN_RECTANGLE = 0x10
const PATTERN_USE_TEXTURE = 0x20
const PATTERN_PENSIZE = 0x07

const DEFAULT_EGA_PALETTE = [
	0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
	0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0x88,
	0x88, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x88,
	0x88, 0xf9, 0xfa, 0xfb, 0xfc, 0xfd, 0xfe, 0xff,
	0x08, 0x19, 0x2a, 0x3b, 0x4c, 0x5d, 0x6e, 0x88,
]

const CIRCLES = [
	[0x01],
	[0x72, 0x02],
	[0xCE, 0xF7, 0x7D, 0x0E],
	[0x1C, 0x3E, 0x7F, 0x7F, 0x7F, 0x3E, 0x1C, 0x00],
	[0x38, 0xF8, 0xF3, 0xDF, 0x7F, 0xFF, 0xFD, 0xF7, 0x9F, 0x3F, 0x38],
	[0x70, 0xC0, 0x1F, 0xFE, 0xE3, 0x3F, 0xFF, 0xF7, 0x7F, 0xFF, 0xE7, 0x3F, 0xFE, 0xC3, 0x1F, 0xF8, 0x00],
	[0xF0, 0x01, 0xFF, 0xE1, 0xFF, 0xF8, 0x3F, 0xFF, 0xDF, 0xFF, 0xF7, 0xFF, 0xFD, 0x7F, 0xFF, 0x9F, 0xFF,
		0xE3, 0xFF, 0xF0, 0x1F, 0xF0, 0x01],
	[0xE0, 0x03, 0xF8, 0x0F, 0xFC, 0x1F, 0xFE, 0x3F, 0xFE, 0x3F, 0xFF, 0x7F, 0xFF, 0x7F, 0xFF, 0x7F, 0xFF,
		0x7F, 0xFF, 0x7F, 0xFE, 0x3F, 0xFE, 0x3F, 0xFC, 0x1F, 0xF8, 0x0F, 0xE0, 0x03],
]

# Spray texture bytes; bits are read from bit 0 up (ScummVM's bool table holds
# the same bits). Bit 7 of the last byte is never used.
const TEXTURE_BYTES = [
	0x04, 0x29, 0x40, 0x24, 0x09, 0x41, 0x25, 0x45,
	0x41, 0x90, 0x50, 0x44, 0x48, 0x08, 0x42, 0x28,
	0x89, 0x52, 0x89, 0x88, 0x10, 0x48, 0xA4, 0x08,
	0x44, 0x15, 0x28, 0x24, 0x00, 0x0A, 0x24, 0x20,
]

const TEXTURE_OFFSET = [
	0x00, 0x18, 0x30, 0xc4, 0xdc, 0x65, 0xeb, 0x48,
	0x60, 0xbd, 0x89, 0x04, 0x0a, 0xf4, 0x7d, 0x6d,
	0x85, 0xb0, 0x8e, 0x95, 0x1f, 0x22, 0x0d, 0xdf,
	0x2a, 0x78, 0xd5, 0x73, 0x1c, 0xb4, 0x40, 0xa1,
	0xb9, 0x3c, 0xca, 0x58, 0x92, 0x34, 0xcc, 0xce,
	0xd7, 0x42, 0x90, 0x0f, 0x8b, 0x7f, 0x32, 0xed,
	0x5c, 0x9d, 0xc8, 0x99, 0xad, 0x4e, 0x56, 0xa6,
	0xf7, 0x68, 0xb7, 0x25, 0x82, 0x37, 0x3a, 0x51,
	0x69, 0x26, 0x38, 0x52, 0x9e, 0x9a, 0x4f, 0xa7,
	0x43, 0x10, 0x80, 0xee, 0x3d, 0x59, 0x35, 0xcf,
	0x79, 0x74, 0xb5, 0xa2, 0xb1, 0x96, 0x23, 0xe0,
	0xbe, 0x05, 0xf5, 0x6e, 0x19, 0xc5, 0x66, 0x49,
	0xf0, 0xd1, 0x54, 0xa9, 0x70, 0x4b, 0xa4, 0xe2,
	0xe6, 0xe5, 0xab, 0xe4, 0xd2, 0xaa, 0x4c, 0xe3,
	0x06, 0x6f, 0xc6, 0x4a, 0x75, 0xa3, 0x97, 0xe1,
]

static var _texture := PackedByteArray() # the bit table, twice (512 entries)

## 320x190 results of decode()
var vis := PackedByteArray()
## The visual screen before dithering: c1 | (c1 ^ c2) << 4 per pixel (one color
## when the high nibble is 0). See color1(), color2(). Layered dithers are
## rewritten as the pair they show (_fix_layered_dither), for mixed colors.
var raw := PackedByteArray()
## Line commands as polylines, for the smoothed 2x/4x picture (ADLUpscale): each
## {points: PackedVector2Array in picture pixels, color: Color8(raw byte, 0, 0),
## smooth: true}. line_id (320x190) holds, per pixel, which polyline (k + 1) drew
## its visual color last, or 0 when a fill or pattern did.
var polylines: Array = []
var line_id := PackedInt32Array()
var pri := PackedByteArray()
var ctl := PackedByteArray()

# 320x200 working screens
var _v := PackedByteArray()
var _p := PackedByteArray()
var _c := PackedByteArray()
var _li := PackedInt32Array()
var _cur_line := 0
## The priority bands the last picture set (extended op 8, SCI01): the first
## row of each of priorities 1 to 14, or empty. SCIGfx applies them.
var priority_table := PackedByteArray()
var _palette_base := 0 # 40 * the EGA palette kDrawPic picked

static func _init_texture() -> void:
	if not _texture.is_empty():
		return
	var bits := PackedByteArray()
	for i in 32 * 8:
		bits.append((TEXTURE_BYTES[i >> 3] >> (i & 7)) & 1)
	bits.resize(255) # the last bit isn't part of the table
	_texture = bits + bits

func decode(data: PackedByteArray) -> bool:
	_init_texture()
	var n = SCREEN_W * SCREEN_H
	_v = PackedByteArray(); _v.resize(n); _v.fill(15)
	_p = PackedByteArray(); _p.resize(n)
	_c = PackedByteArray(); _c.resize(n)
	_li = PackedInt32Array(); _li.resize(n)
	polylines = []
	_cur_line = 0
	priority_table = PackedByteArray()
	var ok = _draw_vector_data(data)
	raw = _v.slice(PORT_TOP * SCREEN_W)
	line_id = _li.slice(PORT_TOP * SCREEN_W)
	_dither()
	vis = _v.slice(PORT_TOP * SCREEN_W)
	pri = _p.slice(PORT_TOP * SCREEN_W)
	ctl = _c.slice(PORT_TOP * SCREEN_W)
	_fix_layered_dither()
	return ok

## For the game (kDrawPic): draw over existing 320x200 screens (visual colors
## 0-15, priority, control; packed arrays are copied on write, so the results
## are in screen_vis(), screen_pri(), screen_ctl()), with EGA palette
## `palette_no` (0-3). With `clear`, the picture area is first cleared to white
## visual and priority/control 0, as kDrawPic does without its add-to flag.
func draw_on(data: PackedByteArray, v: PackedByteArray, p: PackedByteArray, c: PackedByteArray, clear: bool, palette_no := 0) -> bool:
	_init_texture()
	_v = v
	_p = p
	_c = c
	if clear:
		for i in range(PORT_TOP * SCREEN_W, SCREEN_W * SCREEN_H):
			_v[i] = 15
			_p[i] = 0
			_c[i] = 0
	_li = PackedInt32Array(); _li.resize(SCREEN_W * SCREEN_H)
	polylines = []
	_cur_line = 0
	_palette_base = clampi(palette_no, 0, 3) * 40
	priority_table = PackedByteArray()
	var ok = _draw_vector_data(data)
	_palette_base = 0
	raw = _v.slice(PORT_TOP * SCREEN_W)
	_dither()
	return ok

## After draw_on: rewrite raw as decode() does (_fix_layered_dither), for the
## game's mixed colors
func fix_layered_dither() -> void:
	vis = _v.slice(PORT_TOP * SCREEN_W)
	_fix_layered_dither()

func screen_vis() -> PackedByteArray:
	return _v

func screen_pri() -> PackedByteArray:
	return _p

func screen_ctl() -> PackedByteArray:
	return _c
## Artists often fill with a dither of white and a color X, then fill again over
## the white half with Y: the screen shows an X/Y checkerboard, but raw holds
## white/X bytes next to Y bytes, so mixing raw bytes leaves a checkerboard. Such
## pixels (a two-color byte whose neighbours mostly differ, or a one-color byte
## next to a two-color one) are rewritten as the pair they show with their four
## neighbours, if those all differ from it, at least two agree and at least two
## diagonal neighbours show the pixel's own color. Checkerboards of two plain
## colors (Police Quest 2's walls; no two-color byte anywhere) are found the same
## way: a one-color pixel whose neighbours all show one other color and whose
## diagonals all show its own, and the pixels next to it. The pair keeps
## its phase, so the dithered picture is unchanged; only the mixed colors differ.
func _fix_layered_dither() -> void:
	var out := raw.duplicate()
	var counts := PackedInt32Array()
	counts.resize(16)
	var nb := PackedInt32Array([0, 0, 0, 0]) # neighbour offsets, -1 off screen
	var checker := _plain_checker()
	var last_row = PIC_H - 1
	# Only two-color and checkerboard pixels and their neighbours can change:
	# mark them first, so the test below skips the plain areas
	var cand := PackedByteArray()
	cand.resize(raw.size())
	for y in PIC_H:
		for x in SCREEN_W:
			var o = y * SCREEN_W + x
			if raw[o] & 0xF0 or checker[o]:
				cand[o] = 1
				if x > 0:
					cand[o - 1] = 1
				if x < SCREEN_W - 1:
					cand[o + 1] = 1
				if y > 0:
					cand[o - SCREEN_W] = 1
				if y < last_row:
					cand[o + SCREEN_W] = 1
	for y in PIC_H:
		for x in SCREEN_W:
			var o = y * SCREEN_W + x
			if not cand[o]:
				continue
			nb[0] = o - 1 if x > 0 else -1
			nb[1] = o + 1 if x < SCREEN_W - 1 else -1
			nb[2] = o - SCREEN_W if y > 0 else -1
			nb[3] = o + SCREEN_W if y < last_row else -1
			var c = raw[o]
			var same = 0
			var two_nb = false
			var near = false
			for k in 4:
				var n = nb[k]
				if n < 0:
					continue
				var r = raw[n]
				if r == c:
					same += 1
				if r & 0xF0:
					two_nb = true
				if checker[n]:
					near = true
			if c & 0xF0:
				if same >= 2:
					continue
			elif not two_nb and not checker[o] and not near:
				continue
			# The neighbours all show another color; b is the most common one
			# shown at least twice (the lowest color on a tie)
			var a = vis[o]
			var mixed_ok = true
			for k in 4:
				var n = nb[k]
				if n >= 0:
					var v = vis[n]
					if v == a:
						mixed_ok = false
						break
					counts[v] += 1
			var b = -1
			if mixed_ok:
				for k in 4:
					var n = nb[k]
					if n >= 0:
						var v = vis[n]
						if counts[v] >= 2 and (b < 0 or counts[v] > counts[b] or (counts[v] == counts[b] and v < b)):
							b = v
			for k in 4:
				if nb[k] >= 0:
					counts[vis[nb[k]]] = 0
			if b < 0:
				continue
			# A checkerboard repeats the pixel diagonally; a lone spray dot doesn't
			var diag = 0
			if y > 0:
				if x > 0 and vis[o - SCREEN_W - 1] == a:
					diag += 1
				if x < SCREEN_W - 1 and vis[o - SCREEN_W + 1] == a:
					diag += 1
			if y < last_row:
				if x > 0 and vis[o + SCREEN_W - 1] == a:
					diag += 1
				if x < SCREEN_W - 1 and vis[o + SCREEN_W + 1] == a:
					diag += 1
			if diag < 2:
				continue
			# color1 shows where (x ^ y) is even, color2 where it is odd
			var c1 = b if (x ^ y) & 1 else a
			var c2 = a if (x ^ y) & 1 else b
			out[o] = c1 | ((c1 ^ c2) << 4)
	raw = out

## One-color pixels inside a checkerboard of two plain colors: the four
## neighbours (at least three on screen) show one other color, the diagonals
## the pixel's own
func _plain_checker() -> PackedByteArray:
	var out := PackedByteArray()
	out.resize(raw.size())
	var last_col = SCREEN_W - 1
	var last_row = PIC_H - 1
	for y in PIC_H:
		for x in SCREEN_W:
			var o = y * SCREEN_W + x
			if raw[o] & 0xF0:
				continue
			var a = vis[o]
			var b = -1
			var n = 0
			var v: int
			if x > 0:
				v = vis[o - 1]
				if v == a:
					continue
				b = v
				n += 1
			if x < last_col:
				v = vis[o + 1]
				if v == a or (b >= 0 and v != b):
					continue
				b = v
				n += 1
			if y > 0:
				v = vis[o - SCREEN_W]
				if v == a or (b >= 0 and v != b):
					continue
				b = v
				n += 1
			if y < last_row:
				v = vis[o + SCREEN_W]
				if v == a or (b >= 0 and v != b):
					continue
				n += 1
			if n < 3:
				continue
			if y > 0 and ((x > 0 and vis[o - SCREEN_W - 1] != a) or (x < last_col and vis[o - SCREEN_W + 1] != a)):
				continue
			if y < last_row and ((x > 0 and vis[o + SCREEN_W - 1] != a) or (x < last_col and vis[o + SCREEN_W + 1] != a)):
				continue
			out[o] = 1
	return out

func _draw_vector_data(data: PackedByteArray) -> bool:
	var color = 0
	var priority = 255
	var control = 255
	var x = 0
	var y = 0
	var palettes := PackedByteArray()
	for i in 4:
		palettes.append_array(PackedByteArray(DEFAULT_EGA_PALETTE))
	var pattern_code = 0
	var pattern_texture = 0
	var pos = 0
	var size = data.size()
	var xy: Vector2i
	while pos < size:
		var op = data[pos]
		pos += 1
		match op:
			0xF0: # set color
				if pos >= size: return false
				var ci = _palette_base + data[pos]
				color = palettes[ci] if ci < palettes.size() else 0 # from the chosen palette on
				pos += 1
				color = (color ^ (color << 4)) & 0xFF
			0xF1: # disable visual
				color = 255
			0xF2: # set priority (the default EGA priority table maps n to n)
				if pos >= size: return false
				priority = data[pos] & 0x0F
				pos += 1
			0xF3:
				priority = 255
			0xFB: # set control
				if pos >= size: return false
				control = data[pos] & 0x0F
				pos += 1
			0xFC:
				control = 255
			0xF7, 0xF5, 0xF6: # short, medium, long lines
				if pos + 3 > size: return false
				xy = _abs_coords(data, pos); pos += 3
				x = xy.x; y = xy.y
				_begin_line(x, y, color)
				while pos < size and data[pos] < 0xF0:
					var ox = x
					var oy = y
					if op == 0xF7:
						var b = data[pos]; pos += 1
						if b & 0x80: x -= (b >> 4) & 7
						else: x += b >> 4
						if b & 0x08: y -= b & 7
						else: y += b & 7
					elif op == 0xF5:
						if pos + 2 > size: return false
						var b = data[pos]; pos += 1
						if b & 0x80: y -= b & 0x7F
						else: y += b
						b = data[pos]; pos += 1
						if b & 0x80: x -= 128 - (b & 0x7F)
						else: x += b
					else:
						if pos + 3 > size: return false
						xy = _abs_coords(data, pos); pos += 3
						x = xy.x; y = xy.y
					_draw_line(ox, oy + PORT_TOP, x, y + PORT_TOP, color, priority, control)
					_add_line_point(x, y)
				_cur_line = 0
			0xF8: # fill
				while pos < size and data[pos] < 0xF0:
					if pos + 3 > size: return false
					xy = _abs_coords(data, pos); pos += 3
					_flood_fill(xy.x, xy.y, color, priority, control)
			0xF9: # set pattern
				if pos >= size: return false
				pattern_code = data[pos]
				pos += 1
			0xF4, 0xFD, 0xFA: # short, medium, absolute patterns
				var first = true
				while pos < size and (first or data[pos] < 0xF0) and (op != 0xFA or data[pos] < 0xF0):
					if pattern_code & PATTERN_USE_TEXTURE:
						if pos >= size: return false
						pattern_texture = (data[pos] >> 1) & 0x7F
						pos += 1
					if first or op == 0xFA:
						if pos + 3 > size: return false
						xy = _abs_coords(data, pos); pos += 3
						x = xy.x; y = xy.y
					elif op == 0xF4:
						var b = data[pos]; pos += 1
						if b & 0x80: x -= (b >> 4) & 7
						else: x += b >> 4
						if b & 0x08: y -= b & 7
						else: y += b & 7
					else:
						if pos + 2 > size: return false
						var b = data[pos]; pos += 1
						if b & 0x80: y -= b & 0x7F
						else: y += b
						b = data[pos]; pos += 1
						if b & 0x80: x -= 128 - (b & 0x7F)
						else: x += b
					_pattern(x, y, color, priority, control, pattern_code, pattern_texture)
					first = false
			0xFE: # extended
				if pos >= size: return false
				var xop = data[pos]
				pos += 1
				match xop:
					0: # set palette entries
						while pos + 1 < size and data[pos] < 0xF0:
							var idx = data[pos]
							if idx < palettes.size():
								palettes[idx] = data[pos + 1]
							pos += 2
					1: # set a whole palette
						if pos + 41 > size: return false
						var pal = data[pos]
						pos += 1
						if pal < 4:
							for i in 40:
								palettes[pal * 40 + i] = data[pos + i]
						pos += 40
					2: pos += 41 # mono
					3, 5: pos += 1
					4, 6: pass
					7: # embedded cel (SCI01)
						if pos + 5 > size: return false
						xy = _abs_coords(data, pos); pos += 3
						var cel_size = data.decode_u16(pos)
						pos += 2
						_draw_embedded_cel(data, pos, xy.x, xy.y, priority)
						pos += cel_size
					8: # priority bands (SCI01)
						if pos + 14 > size: return false
						priority_table = data.slice(pos, pos + 14)
						pos += 14
					_:
						printerr("[SCI] Unsupported extended picture op %d" % xop)
						return false
			0xFF:
				return true
			_:
				printerr("[SCI] Unsupported picture op %X at %d" % [op, pos - 1])
				return false
	return false

## An EGA cel inside the picture (ScummVM GfxPicture::drawCelData with isEGA):
## u16 width, u16 height, displacement, clear color, then (from byte 8) RLE
## bytes, run << 4 | color. With a priority below 16 a pixel is drawn where it
## isn't behind the priority screen, and sets it; otherwise visual only.
func _draw_embedded_cel(data: PackedByteArray, at: int, cx: int, cy: int, priority: int) -> void:
	if at + 8 > data.size():
		return
	var w = data.decode_u16(at)
	var h = data.decode_u16(at + 2)
	var clear = data[at + 6]
	var n = w * h
	if w == 0 or h == 0 or n > SCREEN_W * SCREEN_H:
		return
	var pix := PackedByteArray()
	pix.resize(n)
	var p = at + 8
	var i = 0
	while i < n and p < data.size():
		var b = data[p]
		p += 1
		var c = b & 0x0F
		for k in mini(b >> 4, n - i):
			pix[i + k] = c
		i += b >> 4
	var use_pri = priority < 16
	var top = cy + PORT_TOP
	for yy in h:
		var y = top + yy
		if y >= SCREEN_H:
			break
		for xx in w:
			var x = cx + xx
			if x >= SCREEN_W:
				break
			var c = pix[yy * w + xx]
			if c == clear:
				continue
			var o = y * SCREEN_W + x
			if use_pri:
				if priority < _p[o]:
					continue
				_p[o] = priority
			_v[o] = c # a plain color (only dithered pairs use the high nibble)
			_li[o] = 0

static func _abs_coords(data: PackedByteArray, pos: int) -> Vector2i:
	var b = data[pos]
	return Vector2i(data[pos + 1] + ((b & 0xF0) << 4), data[pos + 2] + ((b & 0x0F) << 8))

func _put(x: int, y: int, mask: int, color: int, priority: int, control: int) -> void:
	var o = y * SCREEN_W + x
	if mask & MASK_VISUAL:
		_v[o] = color
		_li[o] = _cur_line
	if mask & MASK_PRIORITY:
		_p[o] = priority
	if mask & MASK_CONTROL:
		_c[o] = control

static func _mask(color: int, priority: int, control: int) -> int:
	return (MASK_VISUAL if color != 255 else 0) | (MASK_PRIORITY if priority != 255 else 0) | (MASK_CONTROL if control != 255 else 0)

## Sierra's Bresenham (GfxScreen::drawLine), in screen coordinates
func _draw_line(x0: int, y0: int, x1: int, y1: int, color: int, priority: int, control: int) -> void:
	var left = clampi(x0, 0, SCREEN_W - 1)
	var top = clampi(y0, 0, SCREEN_H - 1)
	var right = clampi(x1, 0, SCREEN_W - 1)
	var bottom = clampi(y1, 0, SCREEN_H - 1)
	var pv = color != 255
	var pp = priority != 255
	var pc = control != 255
	var li = _cur_line
	var o: int
	if top == bottom:
		if right < left:
			var t = right; right = left; left = t
		for i in range(left, right + 1):
			o = top * SCREEN_W + i
			if pv:
				_v[o] = color
				_li[o] = li
			if pp:
				_p[o] = priority
			if pc:
				_c[o] = control
		return
	if left == right:
		if top > bottom:
			var t = top; top = bottom; bottom = t
		for i in range(top, bottom + 1):
			o = i * SCREEN_W + left
			if pv:
				_v[o] = color
				_li[o] = li
			if pp:
				_p[o] = priority
			if pc:
				_c[o] = control
		return
	var dy = bottom - top
	var dx = right - left
	var stepy = -1 if dy < 0 else 1
	var stepx = -1 if dx < 0 else 1
	dy = absi(dy) << 1
	dx = absi(dx) << 1
	o = top * SCREEN_W + left
	if pv:
		_v[o] = color
		_li[o] = li
	if pp:
		_p[o] = priority
	if pc:
		_c[o] = control
	o = bottom * SCREEN_W + right
	if pv:
		_v[o] = color
		_li[o] = li
	if pp:
		_p[o] = priority
	if pc:
		_c[o] = control
	if dx > dy:
		var fraction = dy - (dx >> 1)
		while left != right:
			if fraction >= 0:
				top += stepy
				fraction -= dx
			left += stepx
			fraction += dy
			o = top * SCREEN_W + left
			if pv:
				_v[o] = color
				_li[o] = li
			if pp:
				_p[o] = priority
			if pc:
				_c[o] = control
	else:
		var fraction = dx - (dy >> 1)
		while top != bottom:
			if fraction >= 0:
				left += stepx
				fraction -= dy
			top += stepy
			fraction += dx
			o = top * SCREEN_W + left
			if pv:
				_v[o] = color
				_li[o] = li
			if pp:
				_p[o] = priority
			if pc:
				_c[o] = control

## GfxPicture::vectorFloodFill; x, y in picture coordinates
func _flood_fill(x: int, y: int, color: int, priority: int, control: int) -> void:
	var px = x
	var py = y + PORT_TOP
	if px < 0 or px >= SCREEN_W or py < 0 or py >= SCREEN_H:
		return
	var screen_mask = _mask(color, priority, control)
	# The visible color, as the original compares it (searchColor uses the
	# picture coordinates' checkerboard, vectorIsFillMatch the screen's)
	var c = _v[py * SCREEN_W + px]
	var s_color = ((c ^ (c >> 4)) & 0x0F) if (x ^ y) & 1 else (c & 0x0F)
	var s_pri = _p[py * SCREEN_W + px]
	var s_ctl = _c[py * SCREEN_W + px]
	if screen_mask & MASK_VISUAL:
		if color == 15 or s_color != 15:
			return
	elif screen_mask & MASK_PRIORITY:
		if priority == 0 or s_pri != 0:
			return
	elif screen_mask & MASK_CONTROL:
		if control == 0 or s_ctl != 0:
			return
	if (screen_mask & MASK_VISUAL) and s_color == color:
		screen_mask &= ~MASK_VISUAL
	if (screen_mask & MASK_PRIORITY) and s_pri == priority:
		screen_mask &= ~MASK_PRIORITY
	if (screen_mask & MASK_CONTROL) and s_ctl == control:
		screen_mask &= ~MASK_CONTROL
	if screen_mask == 0:
		return
	# What is matched (vectorIsFillMatch): the visible visual color (mode 0;
	# a pixel shows its second dither color where screen x ^ y is odd),
	# priority (1) or control (2). The loops below test and write pixels
	# inline: function calls per pixel made fills several times slower.
	var mode = 0 if screen_mask & MASK_VISUAL else (1 if screen_mask & MASK_PRIORITY else 2)
	var put_v = screen_mask & MASK_VISUAL
	var put_p = screen_mask & MASK_PRIORITY
	var put_c = screen_mask & MASK_CONTROL
	var li = _cur_line
	var border_top = PORT_TOP
	var border_right = SCREEN_W - 1
	var border_bottom = PORT_TOP + PIC_H - 1
	var stack := PackedInt32Array([py * SCREEN_W + px])
	var b: int
	while not stack.is_empty():
		var p = stack[stack.size() - 1]
		stack.resize(stack.size() - 1)
		var cy = p / SCREEN_W
		var cx = p - cy * SCREEN_W
		var row = cy * SCREEN_W
		var odd = cy & 1
		if mode == 0:
			b = _v[p]
			if (((b ^ (b >> 4)) & 0x0F) if (cx & 1) ^ odd else (b & 0x0F)) != s_color:
				continue
		elif (_p[p] if mode == 1 else _c[p]) != (s_pri if mode == 1 else s_ctl):
			continue
		if put_v:
			_v[p] = color
			_li[p] = li
		if put_p:
			_p[p] = priority
		if put_c:
			_c[p] = control
		# Spread left, then right, along the row
		var to_left = cx
		var to_right = cx
		for k in 2:
			var dir = k * 2 - 1
			var sx = cx
			while sx + dir >= 0 and sx + dir <= border_right:
				var o = row + sx + dir
				if mode == 0:
					b = _v[o]
					if (((b ^ (b >> 4)) & 0x0F) if ((sx + dir) & 1) ^ odd else (b & 0x0F)) != s_color:
						break
				elif (_p[o] if mode == 1 else _c[o]) != (s_pri if mode == 1 else s_ctl):
					break
				sx += dir
				if put_v:
					_v[o] = color
					_li[o] = li
				if put_p:
					_p[o] = priority
				if put_c:
					_c[o] = control
			if dir < 0:
				to_left = sx
			else:
				to_right = sx
		# Seed the rows above and below: one point per run of matching pixels
		var up = cy > border_top
		var down = cy < border_bottom
		var a_set = false
		var b_set = false
		for sx in range(to_left, to_right + 1):
			var phase = (sx & 1) ^ odd # the rows above and below have the other phase
			if up:
				var o = row - SCREEN_W + sx
				var ok: bool
				if mode == 0:
					b = _v[o]
					ok = (((b ^ (b >> 4)) & 0x0F) if phase == 0 else (b & 0x0F)) == s_color
				else:
					ok = (_p[o] if mode == 1 else _c[o]) == (s_pri if mode == 1 else s_ctl)
				if ok:
					if not a_set:
						stack.push_back(o)
						a_set = true
				else:
					a_set = false
			if down:
				var o = row + SCREEN_W + sx
				var ok: bool
				if mode == 0:
					b = _v[o]
					ok = (((b ^ (b >> 4)) & 0x0F) if phase == 0 else (b & 0x0F)) == s_color
				else:
					ok = (_p[o] if mode == 1 else _c[o]) == (s_pri if mode == 1 else s_ctl)
				if ok:
					if not b_set:
						stack.push_back(o)
						b_set = true
				else:
					b_set = false

## GfxPicture::vectorPattern; x, y in picture coordinates
func _pattern(x: int, y: int, color: int, priority: int, control: int, code: int, texture: int) -> void:
	var size = code & PATTERN_PENSIZE
	var left = x - size
	var top = y - size
	var w = size * 2 + 2
	var h = size * 2 + 1
	if left < 0:
		left = 0
	if top < 0:
		top = 0
	top += PORT_TOP
	if left + w > SCREEN_W + 1:
		left = SCREEN_W + 1 - w
	if top + h > SCREEN_H:
		top = SCREEN_H - h
	var m = _mask(color, priority, control)
	var t = texture & 0x7F
	var tex = TEXTURE_OFFSET[t] if t < TEXTURE_OFFSET.size() else 0 # the table has 120 entries, the rest are 0
	var use_tex = code & PATTERN_USE_TEXTURE
	if code & PATTERN_RECTANGLE:
		for yy in range(top, top + h):
			for xx in range(left, left + w):
				if use_tex:
					var on = _texture[tex]
					tex += 1
					if not on:
						continue
				_box_pixel(xx, yy, m, color, priority, control)
	else:
		var circle: Array = CIRCLES[size]
		var ci = 0
		var bitmap: int = circle[0]
		var bit_no = 0
		for yy in range(top, top + h):
			for xx in range(left, left + w):
				if bit_no == 8:
					ci += 1
					bitmap = circle[ci] if ci < circle.size() else 0
					bit_no = 0
				if bitmap & 1:
					var on = true
					if use_tex:
						on = _texture[tex] != 0
						tex += 1
					if on and xx >= 0 and xx < SCREEN_W and yy >= 0 and yy < SCREEN_H:
						var o = yy * SCREEN_W + xx
						if m & MASK_VISUAL:
							_v[o] = color
							_li[o] = _cur_line
						if m & MASK_PRIORITY:
							_p[o] = priority
						if m & MASK_CONTROL:
							_c[o] = control
				bit_no += 1
				bitmap >>= 1

## A rectangle pattern pixel; a column past the right edge wraps to the start
## of the next row with the other dither color (vectorPatternBoxPixel)
func _box_pixel(x: int, y: int, m: int, color: int, priority: int, control: int) -> void:
	if x < 0 or y < 0 or y >= SCREEN_H:
		return
	if x < SCREEN_W:
		_put(x, y, m, color, priority, control)
	elif y < SCREEN_H - 1:
		if color & 0xF0:
			color ^= (color << 4) & 0xFF
			color = ((color << 4) | (color >> 4)) & 0xFF
			color ^= (color << 4) & 0xFF
		_put(0, y + 1, m, color, priority, control)

## GfxScreen::dither: two-color pixels take one of their colors by checkerboard
func _dither() -> void:
	for y in SCREEN_H:
		var row = y * SCREEN_W
		for x in SCREEN_W:
			var c = _v[row + x]
			if c & 0xF0:
				c = (c ^ (c << 4)) & 0xFF
				_v[row + x] = (c >> 4) if (x ^ y) & 1 else (c & 0x0F)

## Start recording a line command's polyline (nothing to record when the visual
## screen is off)
func _begin_line(x: int, y: int, color: int) -> void:
	_cur_line = 0
	if color == 255:
		return
	polylines.append({"points": PackedVector2Array([_clamp_point(x, y)]), "color": Color8(color, 0, 0), "smooth": true})
	_cur_line = polylines.size()

func _add_line_point(x: int, y: int) -> void:
	if _cur_line == 0:
		return
	# Take the points out of the record while appending: an array the record
	# still holds is copied on each append
	var rec: Dictionary = polylines[_cur_line - 1]
	var pts: PackedVector2Array = rec.points
	rec.points = PackedVector2Array()
	pts.append(_clamp_point(x, y))
	rec.points = pts

static func _clamp_point(x: int, y: int) -> Vector2:
	return Vector2(clampi(x, 0, SCREEN_W - 1), clampi(y, 0, PIC_H - 1))

## The two colors of a raw (undithered) pixel: color1 shows where (x ^ y) is
## even, color2 where it is odd
static func color1(c: int) -> int:
	return c & 0x0F

static func color2(c: int) -> int:
	return (c ^ (c >> 4)) & 0x0F
