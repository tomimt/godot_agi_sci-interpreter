class_name SCIText
extends RefCounted
## SCI0 fonts, text, windows, dialog controls and the status line, on SCIGfx's
## screens and ports. A port of ScummVM engines/sci/graphics/text16.cpp,
## ports.cpp (windows), paint16.cpp (kernelDisplay, frames), controls16.cpp and
## menu.cpp (kernelDrawStatus) for SCI0.
##
## Font resource: u16, u16 character count, u16 line height, u16 offsets per
## character; a character is u8 width, u8 height, then rows of ceil(w/8) bytes,
## leftmost pixel in bit 7. Text is drawn at the port's pen (curx, cury) in its
## pen color; it isn't clipped to the port. Text strings are heap bytes.

const ALIGN_LEFT = 0
const ALIGN_CENTER = 1
const ALIGN_RIGHT = -1

# window styles
const STYLE_TRANSPARENT = 0x01
const STYLE_NOFRAME = 0x02
const STYLE_TITLE = 0x04
const STYLE_USER = 0x80

# control types and states
const CTL_BUTTON = 1
const CTL_TEXT = 2
const CTL_EDIT = 3
const CTL_ICON = 4
const CTL_LIST = 6
const CTL_LIST_ALIAS = 7
const STATE_ENABLED = 0x01
const STATE_SELECTED = 0x08

var vm: SCIVM
var gfx: SCIGfx
var _fonts := {}
var _s := {}

# edit control cursor (GfxControls16)
var _cursor_rect := [0, 0, 0, 0]
var _cursor_visible := false
var _blink_time := 0

func _init(machine: SCIVM, graphics: SCIGfx) -> void:
	vm = machine
	gfx = graphics
	for n in ["type", "state", "nsLeft", "nsTop", "nsRight", "nsBottom", "font", "text", "mode",
			"max", "cursor", "view", "loop", "cel", "priority", "x", "brTop", "lsTop", "topString",
			"message", "modifiers"]:
		_s[n] = vm.sel.get(n, -1)
	_set_font(gfx.wmgr_port, 0)
	_set_font(gfx.pic_port, 0)
	_set_font(gfx.menu_port, 0)

func _gp(obj: int, n: String) -> int:
	return SCIVM.s16(vm.get_prop(obj, _s[n]))

func _sp(obj: int, n: String, v: int) -> void:
	vm.set_prop(obj, _s[n], v)

# --- fonts --------------------------------------------------------------------

func font(id: int) -> Dictionary:
	if _fonts.has(id):
		return _fonts[id]
	var d = vm.res.read_sci(SCIResources.TYPE_FONT, id)
	var f = {"height": 8, "count": 0, "offs": PackedInt32Array(), "data": d}
	if d.size() >= 6:
		f.count = d.decode_u16(2)
		f.height = d.decode_u16(4)
		for i in f.count:
			f.offs.append(d.decode_u16(6 + i * 2) if 8 + i * 2 <= d.size() else 0)
	elif id != 0:
		printerr("[SCI] Font %d not found, using font 0" % id)
		f = font(0)
	_fonts[id] = f
	return f

func char_w(f: Dictionary, c: int) -> int:
	if c >= f.count or f.offs[c] >= f.data.size():
		return 0
	return f.data[f.offs[c]]

func _set_font(port: Dictionary, id: int) -> void:
	port.font = id
	port.font_h = font(id).height

# --- symbol fonts -------------------------------------------------------------
# Some games draw words in made-up alphabets with fonts that put other shapes on
# the letter codes (SQ3: 603 alien letters after Astro Chicken, 601 mirrored
# text). Hi-res text would show them as plain letters, so their text stays as
# bitmaps. A font counts as a symbol font if its capitals A-Z are mostly not
# recognised as those letters in the game's other fonts (6 of 26 on average), or
# are recognised better when mirrored. Normal fonts of SQ3 and Larry 2 and 3
# score 9-20 (and lower mirrored), 603 scores 3.6 and 601 16.6 mirrored.

const _GLYPH_GRID = 6
const SYMBOL_FONT_SCORE = 6.0
var _symbol_fonts := {} # font id -> bool
var _letter_grids := {} # font id -> [26 grids]

func is_symbol_font(id: int) -> bool:
	if _symbol_fonts.has(id):
		return _symbol_fonts[id]
	var mine = _letters(id)
	var plain = 0.0
	var mirrored = 0.0
	var others = 0
	var flipped = []
	for g in mine:
		flipped.append(_mirror_grid(g))
	for other in vm.res.resource_ids(SCIResources.TYPE_FONT):
		if other == id:
			continue
		var refs = _letters(other)
		others += 1
		plain += _recognised(mine, refs)
		mirrored += _recognised(flipped, refs)
	var symbol = false
	if others > 0:
		plain /= others
		mirrored /= others
		symbol = plain < SYMBOL_FONT_SCORE or mirrored > plain
	if symbol:
		print("[SCI] Font %d is a symbol font: its text stays bitmaps" % id)
	_symbol_fonts[id] = symbol
	return symbol

## How many of 26 letter grids are closest to the same letter of refs
func _recognised(grids: Array, refs: Array) -> int:
	var good = 0
	for i in grids.size():
		var best = -1
		var best_v = -2.0
		for j in refs.size():
			var v = 0.0
			var a: PackedFloat32Array = grids[i]
			var b: PackedFloat32Array = refs[j]
			for k in a.size():
				v += a[k] * b[k]
			if v > best_v:
				best_v = v
				best = j
		if best == i:
			good += 1
	return good

func _letters(id: int) -> Array:
	if _letter_grids.has(id):
		return _letter_grids[id]
	var f = font(id)
	var out = []
	for c in range(0x41, 0x5B):
		out.append(_glyph_grid(f, c))
	_letter_grids[id] = out
	return out

func _mirror_grid(g: PackedFloat32Array) -> PackedFloat32Array:
	var n = _GLYPH_GRID
	var out = PackedFloat32Array()
	out.resize(n * n)
	for y in n:
		for x in n:
			out[y * n + x] = g[y * n + n - 1 - x]
	return out

## A glyph's ink scaled to its bounding box on a small grid (bilinear splats),
## zero mean and unit length, so dot products compare shapes
func _glyph_grid(f: Dictionary, c: int) -> PackedFloat32Array:
	var n = _GLYPH_GRID
	var out = PackedFloat32Array()
	out.resize(n * n)
	if c >= f.count or f.offs[c] + 2 > f.data.size():
		return out
	var d: PackedByteArray = f.data
	var p = f.offs[c]
	var w = d[p]
	var h = d[p + 1]
	var rb = (w + 7) >> 3
	var ink = []
	var x0 = w
	var x1 = -1
	var y0 = h
	var y1 = -1
	for y in h:
		for x in w:
			var q = p + 2 + y * rb + (x >> 3)
			if q < d.size() and d[q] & (0x80 >> (x & 7)):
				ink.append(Vector2i(x, y))
				x0 = mini(x0, x)
				x1 = maxi(x1, x)
				y0 = mini(y0, y)
				y1 = maxi(y1, y)
	if ink.is_empty():
		return out
	var bw = float(x1 - x0 + 1)
	var bh = float(y1 - y0 + 1)
	for v in ink:
		var fx = (v.x - x0 + 0.5) / bw * n - 0.5
		var fy = (v.y - y0 + 0.5) / bh * n - 0.5
		for gy in range(maxi(0, floori(fy)), mini(n, floori(fy) + 2)):
			for gx in range(maxi(0, floori(fx)), mini(n, floori(fx) + 2)):
				out[gy * n + gx] += maxf(0.0, 1.0 - absf(gx - fx)) * maxf(0.0, 1.0 - absf(gy - fy))
	var mean = 0.0
	for v in out:
		mean += v
	mean /= out.size()
	var norm = 0.0
	for i in out.size():
		out[i] -= mean
		norm += out[i] * out[i]
	norm = sqrt(maxf(norm, 1e-9))
	for i in out.size():
		out[i] /= norm
	return out

## Where a font's capitals sit: Vector2i(first row, row below the last) of
## the ink of "H" (for hi-res text to share the baseline and cap height)
func _caps(f: Dictionary) -> Vector2i:
	if f.has("caps"):
		return f.caps
	var r = Vector2i(0, f.height)
	for c in [0x48, 0x49, 0x41]:
		if c >= f.count or f.offs[c] + 2 > f.data.size():
			continue
		var p = f.offs[c]
		var w = f.data[p]
		var h = f.data[p + 1]
		var rb = (w + 7) >> 3
		var first = -1
		var last = -1
		for y in h:
			for i in rb:
				var q = p + 2 + y * rb + i
				if q < f.data.size() and f.data[q]:
					if first < 0:
						first = y
					last = y
		if first >= 0:
			r = Vector2i(first, last + 1)
			break
	f.caps = r
	return r

func _port_font() -> Dictionary:
	return font(gfx.cur_port.font)

## Draw one character at screen position (top, left); greyed text masks every
## other pixel (GfxFontFromResource::draw). With an id (hi-res text), its pixels
## are tagged SCIGfx.TAG_TEXT and the glyph is recorded in gfx.glyphs.
func _draw_char(f: Dictionary, c: int, top: int, left: int, color: int, greyed: bool, id := 0, run := 0) -> void:
	if c >= f.count:
		return
	var p = f.offs[c]
	var d: PackedByteArray = f.data
	if p + 2 > d.size():
		return
	color &= 0x0F
	var p0 = -1
	if id:
		# The whole cell belongs to the character: whatever is drawn over any
		# part of it later clips the hi-res character there
		var cw = d[p]
		var ch = maxi(gfx.cur_port.font_h, d[p + 1])
		for y in range(maxi(top, 0), mini(top + ch, SCIGfx.H)):
			for x in range(maxi(left, 0), mini(left + cw, SCIGfx.W)):
				var o = y * SCIGfx.W + x
				gfx.obj[o] = (id << 5) | gfx._under(o, true)
				gfx.vis[o] = SCIGfx.TAG_TEXT_BG | (gfx.vis[o] & 0x0F)
	var w = mini(d[p], SCIGfx.W - left)
	var h = mini(d[p + 1], SCIGfx.H - top)
	var row_bytes = (d[p] + 7) >> 3
	p += 2
	for y in h:
		var mask = (0xAA if (top + y) % 2 else 0x55) if greyed else 0xFF
		for x in w:
			var b = d[p + (x >> 3)] if p + (x >> 3) < d.size() else 0
			if (b & mask) & (0x80 >> (x & 7)) and left + x >= 0 and top + y >= 0:
				var o = (top + y) * SCIGfx.W + left + x
				if id:
					gfx.vis[o] = SCIGfx.TAG_TEXT | color
					if p0 < 0:
						p0 = o
				else:
					gfx.vis[o] = color
		p += row_bytes
	if id:
		gfx.glyphs[id] = {"x": left, "y": top, "w": d[f.offs[c]], "h": gfx.cur_port.font_h,
			"c": c, "fg": color, "p0": p0, "run": run, "greyed": greyed}

# --- text layout (GfxText16) ----------------------------------------------

## How many characters of text from pos fit in max_w, breaking after whole
## words; returns [count, next position] (spaces at the break are skipped)
func get_longest(text: PackedByteArray, pos: int, max_w: int, f: Dictionary) -> Array:
	var count = 0
	var last_space_count = 0
	var last_space_pos = -1
	var width = 0
	var p = pos
	while true:
		var c = text[p] if p < text.size() else 0
		if c == 0x0D:
			if p + 1 < text.size() and text[p + 1] == 0x0A:
				count += 1
				p += 1
			count += 1
			p += 1
			return [count, p]
		if c == 0x0A:
			return [count + 1, p + 1]
		if c == 0:
			return [count, p]
		if c == 0x20:
			last_space_count = count
			last_space_pos = p + 1
		width += char_w(f, c)
		if width > max_w:
			break
		count += 1
		p += 1
	if last_space_count:
		p = last_space_pos
		while p < text.size() and text[p] == 0x20:
			p += 1
		return [last_space_count, p]
	return [count, p]

## Width of len characters from `from` (line breaks have none) and the line height
func text_width(text: PackedByteArray, from: int, length: int, f: Dictionary) -> int:
	var w = 0
	for i in range(from, mini(from + length, text.size())):
		var c = text[i]
		if c != 0x0A and c != 0x0D:
			w += char_w(f, c)
	return w

## The size [w, h] text needs (GfxText16::Size): max_w < 0 puts it on one line,
## 0 means 192 pixels wide
func text_size(text: PackedByteArray, font_id: int, max_w: int) -> Array:
	var f = font(font_id) if font_id >= 0 else _port_font()
	if max_w < 0:
		return [text_width(text, 0, text.size(), f), f.height]
	var limit = max_w if max_w else 192
	var widest = 0
	var total = 0
	var pos = 0
	while pos < text.size() and text[pos] != 0:
		var start = pos
		var r = get_longest(text, pos, limit, f)
		if r[0] == 0:
			break
		widest = maxi(widest, text_width(text, start, r[0], f))
		total += f.height
		pos = r[1]
	return [max_w if max_w else mini(limit, widest), total]

## Draw characters at the port's pen, moving it (GfxText16::Draw)
## While set, hi-res text runs are marked to be shown a character per cell
## (edit controls: typed text must not shift as it grows)
var _cells := false
var _recent_runs := [] # ids of the last runs drawn, for finding drop shadows

func draw_text(text: PackedByteArray, from: int, length: int) -> void:
	var port = gfx.cur_port
	var f = _port_font()
	var run = 0
	var run_rec := {}
	for i in range(from, mini(from + length, text.size())):
		var c = text[i]
		if c == 0x0A or c == 0x0D or c == 0:
			continue
		var w = char_w(f, c)
		if port.pen_mode == 1:
			gfx.fill_rect([port.curx, port.cury, port.curx + w, port.cury + port.font_h], SCIGfx.MASK_VISUAL, port.bg, 0, 0)
		# Hi-res text covers runs of printable ASCII; other characters (game
		# specific symbols) stay bitmaps and split the run
		var printable = gfx.hires_text and c >= 0x20 and c < 0x7F and not is_symbol_font(port.font)
		if printable and not run:
			run = gfx.new_id()
			var m = _caps(f)
			run_rec = {"text": "", "x": port.left + port.curx, "y": port.top + port.cury, "w": 0, "h": port.font_h,
				"base": m.y, "cap": m.y - m.x, "glyphs": [], "inked": 0, "cells": _cells, "font": port.font}
		elif not printable and run:
			_end_run(run, run_rec)
			run = 0
		var id = gfx.new_id() if run else 0
		_draw_char(f, c, port.top + port.cury, port.left + port.curx, port.fg, port.greyed, id, run)
		if run:
			run_rec.text += String.chr(c)
			run_rec.w += w
			if gfx.glyphs.has(id):
				run_rec.glyphs.append(id)
				if gfx.glyphs[id].p0 >= 0:
					run_rec.inked += 1
		port.curx += w
	if run:
		_end_run(run, run_rec)

func _end_run(run: int, rec: Dictionary) -> void:
	if rec.glyphs.is_empty():
		return
	gfx.runs[run] = rec
	# The same text drawn again over earlier text is a drop shadow (a pixel or
	# two away) or, in another font at the same place, an outline (Conquests of
	# Camelot's intro draws each line in font 104, font 103 thickened by a pixel,
	# then in 103 over it). The earlier run is shown with this one (SCIGfx
	# _update_shown()), rather than as the letters of it that stick out.
	for i in range(_recent_runs.size() - 1, -1, -1):
		var other = gfx.runs.get(_recent_runs[i])
		if other == null or other.has("shadow_of") or other.has("shadow"):
			continue
		var dx = other.x - rec.x
		var dy = other.y - rec.y
		var moved = dx != 0 or dy != 0
		if other.text == rec.text and other.h == rec.h and absi(dx) <= 2 and absi(dy) <= 2 \
				and (moved or other.font != rec.font):
			other["shadow_of"] = run
			rec["shadow"] = _recent_runs[i]
			break
	_recent_runs.append(run)
	if _recent_runs.size() > 32:
		_recent_runs.pop_front()

## Text wrapped into rect with an alignment (GfxText16::Box); font -1 is the port's
func text_box(text: PackedByteArray, r: Array, align: int, font_id: int, show := false) -> void:
	var port = gfx.cur_port
	var old_font = port.font
	if font_id >= 0:
		_set_font(port, font_id)
	var f = _port_font()
	var rw = r[2] - r[0]
	var pos = 0
	var line = 0
	while pos < text.size() and text[pos] != 0:
		var start = pos
		var res = get_longest(text, pos, rw, f)
		if res[0] == 0:
			break
		var w = text_width(text, start, res[0], f)
		var off = 0
		if align == ALIGN_RIGHT:
			off = rw - w
		elif align == ALIGN_CENTER:
			off = (rw - w) / 2
		port.curx = r[0] + off
		port.cury = r[1] + line
		draw_text(text, start, res[0])
		if show:
			gfx.bits_show([r[0] + off, r[1] + line, r[0] + off + w, r[1] + line + port.font_h])
		line += port.font_h
		pos = res[1]
	_set_font(port, old_font)

# --- painting in the current port --------------------------------------------

func paint_rect(r: Array) -> void:
	gfx.fill_rect(r, SCIGfx.MASK_VISUAL, gfx.cur_port.fg, 0, 0)

func erase_rect(r: Array) -> void:
	gfx.fill_rect(r, SCIGfx.MASK_VISUAL, gfx.cur_port.bg, 0, 0)

func frame_rect(r: Array) -> void:
	paint_rect([r[0], r[1], r[0] + 1, r[3]])
	paint_rect([r[2] - 1, r[1], r[2], r[3]])
	paint_rect([r[0], r[1], r[2], r[1] + 1])
	paint_rect([r[0], r[3] - 1, r[2], r[3]])

## Swap the pen and background colors in a rectangle (GfxPaint16::invertRect)
func invert_rect(r: Array) -> void:
	var s = gfx._to_screen(r)
	if SCIGfx._empty(s):
		return
	var fg = gfx.cur_port.fg & 0x0F
	var bg = gfx.cur_port.bg & 0x0F
	for y in range(s[1], s[3]):
		for x in range(s[0], s[2]):
			var o = y * SCIGfx.W + x
			var v = gfx.vis[o]
			var c = v & 0x0F
			# Only text tags survive: a recolored picture or cel pixel is plain
			var t = v & 0xF0
			var text_px = t == SCIGfx.TAG_TEXT or t == SCIGfx.TAG_TEXT_BG
			var tag = t if text_px else 0
			if c == fg:
				gfx.vis[o] = tag | bg
			elif c == bg:
				gfx.vis[o] = tag | fg
			# A hi-res character's background is inverted with it
			if text_px:
				var u = gfx.obj[o] & 0x0F
				var id = gfx.obj[o] & ~31
				if u == fg:
					gfx.obj[o] = id | bg
				elif u == bg:
					gfx.obj[o] = id | fg

static func _grow(r: Array, n: int) -> Array:
	return [r[0] - n, r[1] - n, r[2] + n, r[3] + n]

# --- windows (GfxPorts::addWindow / drawWindow / removeWindow) ------------------

func _free_window_id() -> int:
	var id = 3
	while gfx.ports.has(id):
		id += 1
	return id

## dims are in window manager coordinates (below the menu bar)
func add_window(dims: Array, restore, title: PackedByteArray, style: int, priority: int) -> Dictionary:
	var wm = gfx.wmgr_port
	var id = _free_window_id()
	var w = gfx._new_port(id, 0, 0, [0, 0, 0, 0])
	gfx.window_list.append(w)
	_set_font(w, 0)
	var r = dims.duplicate()
	r[0] &= ~1 # Sierra kept windows on even columns (EGA byte alignment)
	if r[2] - r[0] > SCIGfx.W:
		r[0] = 0
		r[2] = SCIGfx.W - 1
		if style != STYLE_USER and not (style & STYLE_NOFRAME):
			r[2] -= 1
	var rect = r
	w.style = style
	w.title = title
	w.saved1 = 0
	w.saved2 = 0
	w.drawn = false
	w.save_mask = 0
	if not (style & STYLE_TRANSPARENT):
		w.save_mask = SCIGfx.MASK_VISUAL if priority == -1 else SCIGfx.MASK_VISUAL | SCIGfx.MASK_PRIORITY
	var d = rect.duplicate()
	if style != STYLE_USER and not (style & STYLE_NOFRAME):
		d = _grow(d, 1)
		if style & STYLE_TITLE:
			d[1] -= 10
			d[3] += 1
	# keep the window inside the window manager port
	var old_top = d[1]
	var old_left = d[0]
	var wr = wm.rect
	if wr[1] > d[1]:
		d = [d[0], wr[1], d[2], wr[1] + d[3] - d[1]]
	if wr[3] < d[3]:
		d = [d[0], wr[3] - (d[3] - d[1]), d[2], wr[3]]
	if wr[2] < d[2]:
		d = [wr[2] - (d[2] - d[0]), d[1], wr[2], d[3]]
	if wr[0] > d[0]:
		d = [wr[0], d[1], wr[0] + d[2] - d[0], d[3]]
	rect = [rect[0] + d[0] - old_left, rect[1] + d[1] - old_top, rect[2] + d[0] - old_left, rect[3] + d[1] - old_top]
	w.dims = d
	w.restore = restore if restore != null else d.duplicate()
	w.top = rect[1] + wm.top
	w.left = rect[0]
	w.rect = [0, 0, rect[2] - rect[0], rect[3] - rect[1]]
	gfx.cur_port = w
	return w

func draw_window(w: Dictionary) -> void:
	if w.drawn:
		return
	w.drawn = true
	var old = gfx.cur_port
	gfx.cur_port = gfx.wmgr_port
	var wm = gfx.wmgr_port
	var old_fg = wm.fg
	wm.fg = 0
	var style = w.style
	if not (style & STYLE_TRANSPARENT):
		w.saved1 = gfx.bits_save(w.restore, SCIGfx.MASK_VISUAL)
		if w.save_mask & SCIGfx.MASK_PRIORITY:
			w.saved2 = gfx.bits_save(w.restore, SCIGfx.MASK_PRIORITY)
			if not (style & STYLE_USER):
				gfx.fill_rect(w.restore, SCIGfx.MASK_PRIORITY, 0, 15, 0)
	if style != STYLE_USER:
		var r = w.dims.duplicate()
		if not (style & STYLE_NOFRAME):
			r[1] += 1
			r[0] += 1
			frame_rect(r) # shadow
			r = [r[0] - 1, r[1] - 1, r[2] - 1, r[3] - 1]
			frame_rect(r)
			if style & STYLE_TITLE:
				var tr = [r[0], r[1], r[2], r[1] + 10]
				frame_rect(tr)
				tr = _grow(tr, -1)
				gfx.fill_rect(tr, SCIGfx.MASK_VISUAL, 8, 0, 0) # grey title bar
				if not w.title.is_empty():
					wm.fg = 15
					text_box(w.title, tr, ALIGN_CENTER, 0)
					wm.fg = 0
				r = [r[0], r[1] + 9, r[2], w.dims[3] - 1]
			r = _grow(r, -1)
		if not (style & STYLE_TRANSPARENT):
			gfx.fill_rect(r, SCIGfx.MASK_VISUAL, w.bg, 0, 0)
		gfx.bits_show(w.dims)
	wm.fg = old_fg
	gfx.cur_port = old

func remove_window(w: Dictionary, reanimate: bool) -> void:
	gfx.cur_port = gfx.wmgr_port
	gfx.bits_restore(w.saved1)
	gfx.bits_restore(w.saved2)
	w.saved1 = 0
	w.saved2 = 0
	gfx.bits_show(w.restore)
	gfx.window_list.erase(w)
	gfx.ports.erase(w.id)
	gfx.cur_port = gfx.window_list.back()

# --- kernel: windows and text ----------------------------------------------

## NewWindow(top, left, bottom, right, title, style, priority, pen, back)
func kNewWindow(a: Array) -> int:
	var s = []
	for v in a:
		s.append(SCIVM.s16(v))
	var extra = 4 if a.size() >= 13 else 0
	var dims = [s[1], s[0], s[3], s[2]]
	var restore = null
	if a.size() >= 13:
		var rr = [s[5], s[4], s[7], s[6]]
		if rr[1] != 0 and rr[0] != 0 and rr[3] != rr[1] and rr[2] != rr[0]:
			restore = rr
	var title = PackedByteArray()
	var tp = a[4 + extra] if a.size() > 4 + extra else 0
	var style = s[5 + extra] if a.size() > 5 + extra else 0
	if tp >= SCIVM.TEXT_REF_LIMIT and style & STYLE_TITLE:
		title = vm.read_bytes(tp)
	var priority = s[6 + extra] if a.size() > 6 + extra else -1
	var w = add_window(dims, restore, title, style & 0xFFFF, priority)
	w.fg = (a[7 + extra] if a.size() > 7 + extra else 0) & 0xFF
	w.bg = (a[8 + extra] if a.size() > 8 + extra else 255) & 0xFF
	draw_window(w)
	return w.id

func kDisposeWindow(a: Array) -> int:
	var w = gfx.ports.get(a[0])
	if w != null and w.has("dims"):
		remove_window(w, a.size() > 1 and a[1] != 0)
	return vm.acc

## TextSize(rect, text, font, maxWidth): rect gets [0, 0, height, width]
func kTextSize(a: Array) -> int:
	var text = vm.text_arg(a[1], 0)
	var max_w = SCIVM.s16(a[3]) if a.size() > 3 else 0
	var sz = text_size(text, SCIVM.s16(a[2]), max_w)
	vm.ww(a[0], 0)
	vm.ww(a[0] + 2, 0)
	vm.ww(a[0] + 4, sz[1])
	vm.ww(a[0] + 6, sz[0])
	return vm.acc

## Display(text | textres index, commands...): 100 move pen x y, 101 alignment,
## 102 pen color, 103 background, 104 greyed, 105 font, 106 width, 107 save
## under (returns the handle), 108 restore under, 121 don't show
func kDisplay(a: Array) -> int:
	var text: PackedByteArray
	var i = 1
	if a[0] < SCIVM.TEXT_REF_LIMIT:
		text = vm.text_arg(a[0], a[1] if a.size() > 1 else 0)
		i = 2
	else:
		text = vm.read_bytes(a[0])
	var port = gfx.cur_port
	var saved = port.duplicate()
	var align = ALIGN_LEFT
	var back = -1
	var width = -1
	var redraw = true
	var save_under = false
	var result = 0
	port.pen_mode = 0
	port.fg = 0
	port.greyed = false
	while i < a.size():
		var cmd = a[i]
		i += 1
		match cmd:
			100:
				port.curx = SCIVM.s16(a[i]) if i < a.size() else 0
				port.cury = SCIVM.s16(a[i + 1]) if i + 1 < a.size() else 0
				i += 2
			101:
				align = SCIVM.s16(a[i]) if i < a.size() else 0
				i += 1
			102:
				port.fg = a[i] & 0xFF if i < a.size() else 0
				i += 1
			103:
				back = a[i] & 0xFF if i < a.size() else -1
				i += 1
			104:
				port.greyed = i < a.size() and a[i] != 0
				i += 1
			105:
				if i < a.size():
					_set_font(port, a[i])
				i += 1
			106:
				width = SCIVM.s16(a[i]) if i < a.size() else -1
				i += 1
			107:
				save_under = true
			108:
				# restore what a save-under kept and stop
				if i < a.size():
					var d = gfx._bits.get(a[i])
					gfx.bits_restore(a[i])
					if d:
						gfx._show_screen(d.r)
				i = a.size()
			121:
				redraw = false
			_:
				printerr("[SCI] Unknown Display command %d" % cmd)
	var sz = text_size(text, -1, width)
	var r = [port.curx, port.cury, port.curx + sz[0], port.cury + sz[1]]
	if save_under:
		result = gfx.bits_save(r, SCIGfx.MASK_VISUAL)
	if back != -1:
		gfx.fill_rect(r, SCIGfx.MASK_VISUAL, back, 0, 0)
	text_box(text, r, align, -1)
	if gfx.pic_not_valid == 0 and redraw:
		gfx.bits_show(r)
	var cx = port.curx
	var cy = port.cury
	if not gfx._uses_old_gfx():
		for k in saved:
			port[k] = saved[k]
	port.curx = cx
	port.cury = cy
	return result

## DrawStatus(text [, pen, back]): the status line in the menu bar
func kDrawStatus(a: Array) -> int:
	if a.size() == 0 or a[0] == 0:
		return vm.acc
	draw_status(vm.text_arg(a[0], 0), SCIVM.s16(a[1]) if a.size() > 1 else 0, a[2] & 0xFF if a.size() > 2 else 15)
	return vm.acc

func draw_status(text: PackedByteArray, pen: int, back: int) -> void:
	var old = gfx.cur_port
	gfx.cur_port = gfx.menu_port
	var bar = [0, 0, SCIGfx.W, 9]
	gfx.fill_rect(bar, SCIGfx.MASK_VISUAL, back, 0, 0)
	gfx.menu_port.fg = pen
	gfx.menu_port.curx = 0
	gfx.menu_port.cury = 1
	draw_text(text, 0, text.size())
	gfx.bits_show(bar)
	gfx.cur_port = old

# --- kernel: dialog controls (GfxControls16) -----------------------------------

func _ns_rect(o: int) -> Array:
	var l = _gp(o, "nsLeft")
	var t = _gp(o, "nsTop")
	var r = maxi(_gp(o, "nsRight"), l)
	var b = maxi(_gp(o, "nsBottom"), t)
	return [l, t, r, b]

func _text_of(o: int) -> PackedByteArray:
	var p = vm.get_prop(o, _s.text)
	return vm.text_arg(p, 0) if p else PackedByteArray()

func kDrawControl(a: Array) -> int:
	_draw_control(a[0], false)
	return vm.acc

func kHiliteControl(a: Array) -> int:
	_draw_control(a[0], true)
	return vm.acc

func _draw_control(o: int, hilite: bool) -> void:
	var type = _gp(o, "type")
	var style = _gp(o, "state")
	var r = _ns_rect(o)
	var font_id = _gp(o, "font")
	var text = _text_of(o)
	match type:
		CTL_BUTTON:
			if hilite:
				invert_rect(r)
				gfx.bits_show(r)
				return
			r = _grow(r, 1)
			erase_rect(r)
			frame_rect(r)
			r = _grow(r, -2)
			gfx.cur_port.greyed = not (style & STATE_ENABLED)
			text_box(text, r, ALIGN_CENTER, font_id)
			gfx.cur_port.greyed = false
			r = _grow(r, 1)
			if style & STATE_SELECTED:
				frame_rect(r)
			if not gfx.pic_not_valid:
				gfx.bits_show(_grow(r, 1))
		CTL_TEXT:
			if hilite:
				invert_rect(r)
				gfx.bits_show(r)
				return
			erase_rect(_grow(r, 1))
			text_box(text, r, _gp(o, "mode"), font_id)
			if style & STATE_SELECTED:
				frame_rect(r)
			if not gfx.pic_not_valid:
				gfx.bits_show(r)
		CTL_EDIT:
			var cur = mini(_gp(o, "cursor"), text.size())
			var outer = _grow(r, 1)
			_cursor_visible = false
			erase_rect(outer)
			_cells = true
			text_box(text, r, ALIGN_LEFT, font_id)
			_cells = false
			frame_rect(outer)
			if style & STATE_SELECTED:
				var old_font = gfx.cur_port.font
				_set_font(gfx.cur_port, font_id)
				_cursor_draw(r, text, cur)
				_set_font(gfx.cur_port, old_font)
			if not gfx.pic_not_valid:
				gfx.bits_show(outer)
		CTL_ICON:
			if hilite:
				invert_rect(r)
				gfx.bits_show(r)
				return
			var loop = _gp(o, "loop")
			var cel = _gp(o, "cel")
			loop = loop - 256 if loop & 0x80 else loop
			cel = cel - 256 if cel & 0x80 else cel
			var pr = _gp(o, "priority") if vm.has_prop(o, _s.priority) else -1
			var c = gfx.get_cel(vm.get_prop(o, _s.view), loop, cel)
			if not c.is_empty():
				var cr = [r[0], r[1], r[0] + c.w, r[1] + c.h]
				gfx.draw_cel(vm.get_prop(o, _s.view), loop, cel, cr, 255 if pr < 0 else pr)
				if not gfx.pic_not_valid:
					gfx.bits_show(cr)
			if style & 0x20:
				frame_rect(r)
			if not gfx.pic_not_valid:
				gfx.bits_show(r)
		CTL_LIST, CTL_LIST_ALIAS:
			if hilite:
				return
			_draw_list(o, r, type == CTL_LIST_ALIAS, style)
		_:
			pass

## A list box: strings of `x` bytes each from `text`, up/down arrows, the
## entry at `cursor` inverted, the first shown at lsTop/brTop
func _draw_list(o: int, r: Array, alias: bool, style: int) -> void:
	var max_chars = maxi(1, _gp(o, "x"))
	var base = vm.get_prop(o, _s.text)
	var cursor_off = vm.get_prop(o, _s.cursor)
	var upper_off = vm.get_prop(o, _s.topString) if _s.topString >= 0 else (vm.get_prop(o, _s.brTop) if vm.has_prop(o, _s.brTop) else vm.get_prop(o, _s.lsTop))
	var entries = []
	var upper = 0
	var cursor = 0
	var p = base
	while base and vm.heap[p] != 0 and entries.size() < 500:
		if p == upper_off:
			upper = entries.size()
		if p == cursor_off:
			cursor = entries.size()
		entries.append(vm.read_bytes(p))
		p += max_chars
	var port = gfx.cur_port
	var old_font = port.font
	erase_rect(r)
	var wr = _grow(r, 1)
	frame_rect(wr)
	wr[1] += 1
	text_box(PackedByteArray([0x18]), wr, ALIGN_CENTER, 0)
	wr[1] = wr[3] - 10
	text_box(PackedByteArray([0x19]), wr, ALIGN_CENTER, 0)
	wr[1] = r[1] + 9
	wr[3] -= 10
	frame_rect(wr)
	wr = _grow(wr, -1)
	_set_font(port, _gp(o, "font"))
	var fh = port.font_h
	wr[3] = wr[1] + fh
	var last_y = r[3] - fh
	for i in range(upper, entries.size()):
		erase_rect(wr)
		var e: PackedByteArray = entries[i]
		if not e.is_empty():
			port.curx = wr[0]
			port.cury = wr[1]
			draw_text(e, 0, mini(max_chars, e.size()))
			if not alias and i == cursor:
				invert_rect(wr)
		wr[1] += fh
		wr[3] += fh
		if wr[3] > last_y:
			break
	_set_font(port, old_font)
	if alias and style & STATE_SELECTED:
		frame_rect(_grow(r, 1))
	if not gfx.pic_not_valid:
		gfx.bits_show(_grow(r, 1))

func _cursor_draw(r: Array, text: PackedByteArray, pos: int) -> void:
	if _cursor_visible:
		return
	var f = _port_font()
	var x = r[0] + text_width(text, 0, pos, f)
	var w = 1 if pos >= text.size() else char_w(f, text[pos])
	_cursor_rect = [x, r[1], x + w, r[1] + f.height]
	invert_rect(_cursor_rect)
	gfx.bits_show(_cursor_rect)
	_cursor_visible = true
	_blink_time = Time.get_ticks_msec() + 500

func _cursor_erase() -> void:
	if _cursor_visible:
		invert_rect(_cursor_rect)
		gfx.bits_show(_cursor_rect)
		_cursor_visible = false

## EditControl(control, event): edit a text field with a key event; otherwise
## blink its cursor (GfxControls16::kernelTexteditChange)
func kEditControl(a: Array) -> int:
	var o = a[0]
	if o == 0 or _gp(o, "type") != CTL_EDIT:
		return vm.acc
	var ev = a[1] if a.size() > 1 else 0
	var cursor = vm.get_prop(o, _s.cursor)
	var max_chars = vm.get_prop(o, _s.max)
	var tp = vm.get_prop(o, _s.text)
	if tp == 0:
		return vm.acc
	var text = vm.read_bytes(tp)
	cursor = mini(cursor, text.size())
	var changed = false
	var add = -1
	if ev and vm.get_prop(ev, _s.type) == SCIKernel.EV_KEY_DOWN:
		var key = vm.get_prop(ev, _s.message)
		var mods = vm.get_prop(ev, _s.modifiers)
		match key:
			0x08:
				if cursor > 0:
					cursor -= 1
					text.remove_at(cursor)
					changed = true
			0x5300:
				if cursor < text.size():
					text.remove_at(cursor)
					changed = true
			0x4700:
				cursor = 0
				changed = true
			0x4F00:
				cursor = text.size()
				changed = true
			0x4B00:
				if cursor > 0:
					cursor -= 1
					changed = true
			0x4D00:
				if cursor < text.size():
					cursor += 1
					changed = true
			_:
				if (key == 3 or key == 99) and mods & 4:
					cursor = 0
					text = PackedByteArray()
					changed = true
				elif key > 31 and key < 256 and text.size() < max_chars:
					add = key
					changed = true
	var r = _ns_rect(o)
	if changed:
		var port = gfx.cur_port
		var old_font = port.font
		_set_font(port, _gp(o, "font"))
		if add >= 0:
			var f = _port_font()
			if text_width(text, 0, text.size(), f) + char_w(f, add) >= r[2] - r[0]:
				_set_font(port, old_font)
				return vm.acc
			text.insert(cursor, add)
			cursor += 1
		_cursor_erase()
		erase_rect(r)
		_cells = true
		text_box(text, r, ALIGN_LEFT, -1)
		_cells = false
		gfx.bits_show(r)
		_cursor_draw(r, text, cursor)
		_set_font(port, old_font)
		vm.write_bytes(tp, text)
	elif Time.get_ticks_msec() >= _blink_time:
		invert_rect(_cursor_rect)
		gfx.bits_show(_cursor_rect)
		_cursor_visible = not _cursor_visible
		_blink_time = Time.get_ticks_msec() + 500
	_sp(o, "cursor", cursor)
	return vm.acc
