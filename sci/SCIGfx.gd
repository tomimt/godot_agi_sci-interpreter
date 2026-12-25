class_name SCIGfx
extends RefCounted
## SCI0 graphics for the interpreter: screens, ports, pictures, cels, the
## animation cast and the kernel functions that use them. A port of ScummVM
## engines/sci/graphics (screen.cpp, ports.cpp, paint16.cpp, animate.cpp,
## compare.cpp) and kmovement.cpp (Bresenham motion) for SCI0.
##
## vis/pri/ctl are the 320x200 screen buffers the game draws into; `display` is
## what the player sees. Drawing doesn't show anything by itself: bits_show()
## copies a rectangle of vis to display (ScummVM's bitsShow / copyRectToScreen).
## Animate draws moving cels into vis, shows them and then restores the
## background under them, so vis holds only the background between frames.
##
## Rectangles are [left, top, right, bottom] in the current port's coordinates
## unless a name says screen. Ports are {id, top, left, rect, fg, bg, font,
## curx, cury}; the picture window (pic_port) starts at row 10, below the menu bar.

const W = 320
const H = 200
const MASK_VISUAL = 1
const MASK_PRIORITY = 2
const MASK_CONTROL = 4
const MASK_ALL = 7

# view signal bits (ScummVM ViewSignals)
const SIG_STOP_UPDATE = 0x0001
const SIG_VIEW_UPDATED = 0x0002
const SIG_NO_UPDATE = 0x0004
const SIG_HIDDEN = 0x0008
const SIG_FIXED_PRIORITY = 0x0010
const SIG_ALWAYS_UPDATE = 0x0020
const SIG_FORCE_UPDATE = 0x0040
const SIG_REMOVE_VIEW = 0x0080
const SIG_FROZEN = 0x0100
const SIG_HIT_OBSTACLE = 0x0400
const SIG_DOESNT_TURN = 0x0800
const SIG_IGNORE_ACTOR = 0x4000
const SIG_DISPOSE_ME = 0x8000

var vm: SCIVM
var res: SCIResources
var vis := PackedByteArray()
var pri := PackedByteArray()
var ctl := PackedByteArray()
var display := PackedByteArray()
## Bumped whenever display changes (the host uploads it then)
var display_serial := 0
var display_mutex := Mutex.new()
var pic_not_valid := 0
## Set by Animate; SCIKernel.kGameIsRestarting() throttles the cycle and clears it
var animated := false
var pic_number := -1

## Replacement images and hi-res text (set by the host before the game starts).
## The high nibble of a vis/display byte then tags the pixel (the low nibble is
## its color): TAG_PIC a bare picture pixel of a picture with a replacement
## image (or of any picture with mixed_colors), TAG_TEXT a glyph pixel of a character drawn in hi-res, TAG_TEXT_BG
## the rest of its cell, TAG_CEL a pixel a replaced cel covers. Any plain write
## clears the tag. For the last three, obj holds id << 5 | what is under the
## pixel (a color, plus 16 if that is a replaced picture pixel).
## bits_save/restore keep both.
const TAG_PIC = 0x10
const PORT_TOP = 10 # first screen row of the picture
const TAG_TEXT = 0x20
const TAG_CEL = 0x30
const TAG_TEXT_BG = 0x40
var replace_pictures := false
var replace_views := false
var hires_text := false
## Dithered picture colors shown mixed: bare picture pixels are tagged TAG_PIC
## and `mix` holds, per pixel, the picture's undithered color pair (as
## SCIPicture.raw) and 1 if an overlay drew the pixel over a replaced picture
var mixed_colors := false
var tracking := false # any of the four: _show_screen keeps `out` and the shown lists
var mix := PackedByteArray() # W x H x 2, see mixed_colors
var display_mix := PackedByteArray() # mix as on display
var obj := PackedInt32Array()
var display_obj := PackedInt32Array()
## What the host shows when tracking: a color, or 16 | color for a pixel of the
## replacement picture (display_pic)
var out := PackedByteArray()
var display_pic := -1
## The picture of the last clearing DrawPic: overlays drawn on it keep its image
var base_pic := -1
## 255 where hi-res text may be drawn: the cells of characters still on display,
## minus whatever was drawn over them since
var text_mask := PackedByteArray()
## Visible hi-res text, built on each show: {text, x, y, w, h, color, greyed,
## run_text, run_w} in screen pixels (a whole run, or one character of it)
var shown_text: Array = []
## Visible replaced cels: {id, img, x, y, w, h}
var shown_cels: Array = []
var glyphs := {} # id -> {x, y, w, h, c, fg, p0, run, greyed}
var runs := {} # id -> {text, x, y, w, h, glyphs}
var cels := {} # id -> {id, img, x, y, w, h}
var _counts := {} # id -> its tagged pixels on display
var _ink := {} # character id -> its glyph (TAG_TEXT) pixels on display
var _next_id := 1

var ports := {}
var cur_port: Dictionary
var wmgr_port: Dictionary
var pic_port: Dictionary
var menu_port: Dictionary
## Window manager order, back to front: wmgr_port, pic_port, then open windows
var window_list: Array = []

var _bands := PackedByteArray()
var band_count := 14
var pri_top := 42
var pri_bottom := 190

var _bits := {} # handle -> saved screen area
var _next_bits := 1
var _old_gfx = null # SCI0 early kDrawPic argument style (detected on first use)
var _move_count = null # does kDoBresen handle b_movCnt (detected on first use)
var _kernel_move_done = null # does kDoBresen send moveDone itself (detected on first use)
var _s := {} # selector name -> id

func _init(machine: SCIVM) -> void:
	vm = machine
	res = vm.res
	vis.resize(W * H)
	pri.resize(W * H)
	ctl.resize(W * H)
	display.resize(W * H)
	vis.fill(0)
	obj.resize(W * H)
	display_obj.resize(W * H)
	out.resize(W * H)
	text_mask.resize(W * H)
	mix.resize(W * H * 2)
	display_mix.resize(W * H * 2)
	wmgr_port = _new_port(1, 10, 0, [0, 0, W, H - 10])
	pic_port = _new_port(2, 10, 0, [0, 0, W, H - 10])
	menu_port = _new_port(0xFFFF, 0, 0, [0, 0, W, H])
	window_list = [wmgr_port, pic_port]
	cur_port = pic_port
	_bands_init(14, 42, 190)
	for n in ["view", "loop", "cel", "palette", "x", "y", "z", "priority", "signal",
			"nsLeft", "nsTop", "nsRight", "nsBottom", "lsLeft", "lsTop", "lsRight", "lsBottom",
			"underBits", "brLeft", "brTop", "brRight", "brBottom", "illegalBits", "xStep", "yStep",
			"client", "dx", "dy", "b-i1", "b-i2", "b-di", "b-incr", "b-xAxis", "b-moveCnt",
			"moveSpeed", "canBeHere", "cantBeHere", "moveDone", "doit", "delete", "overlay", "motionCue",
			"mover", "heading", "isBlocked", "looper", "xLast", "yLast"]:
		_s[n] = vm.sel.get(n, -1)

## Closes every window and forgets saved screen areas (restore, restart)
func reset_ports() -> void:
	ports = {1: wmgr_port, 2: pic_port, 0xFFFF: menu_port}
	window_list = [wmgr_port, pic_port]
	cur_port = pic_port
	_bits = {}

func save_state() -> Dictionary:
	return {"pic_number": pic_number, "pic_not_valid": pic_not_valid, "bands": _bands.duplicate(),
		"band_count": band_count, "pri_top": pri_top, "pri_bottom": pri_bottom}

func load_state(d: Dictionary) -> void:
	reset_ports()
	pic_number = d.pic_number
	pic_not_valid = d.pic_not_valid
	_bands = d.bands
	band_count = d.band_count
	pri_top = d.pri_top
	pri_bottom = d.pri_bottom
	# Saves made before old-style games got their own bands have the new default
	if band_count == 14 and pri_top == 42 and pri_bottom == 190 and _uses_old_gfx():
		_bands_init(15, 42, 200)

## A port: origin (top, left) on screen, rect in its own coordinates, pen and
## background colors, font, pen mode (1 erases behind characters, 2 inverts),
## greyed-out text and the text cursor (curx, cury)
func _new_port(id: int, top: int, left: int, rect: Array) -> Dictionary:
	var p = {"id": id, "top": top, "left": left, "rect": rect, "fg": 0, "bg": 15,
		"font": 0, "font_h": 8, "pen_mode": 0, "greyed": false, "curx": 0, "cury": 0}
	ports[id] = p
	return p

# --- object properties ----------------------------------------------------------

func _gp(obj: int, n: String) -> int:
	return SCIVM.s16(vm.get_prop(obj, _s[n]))

func _sp(obj: int, n: String, v: int) -> void:
	vm.set_prop(obj, _s[n], v)

func _hp(obj: int, n: String) -> bool:
	return vm.has_prop(obj, _s[n])

# --- priority bands (ScummVM GfxPorts::priorityBandsInit) -----------------------

## Bands start as 14 down to row 190; SCI0 games with the old graphics
## functions (the DrawPic add-to flag) get 15 down to row 200 once that is
## detected (_uses_old_gfx(); ScummVM kernelInitPriorityBands). Police Quest 2's
## shooting range door has priority 10 at y 137 with 15 bands, 9 with 14; its
## control box then reached up into the booth row and walled Sonny in.
func _bands_init(count: int, top: int, bottom: int) -> void:
	band_count = count
	pri_top = top
	pri_bottom = bottom
	_bands.resize(H + 1)
	_bands.fill(0)
	var band_size = ((bottom - top) * 2000) / count
	for y in range(top, bottom):
		_bands[y] = 1 + ((y - top) * 2000) / band_size
	if count == 15:
		var y = bottom
		while y > 0 and _bands[y - 1] == count:
			y -= 1
			_bands[y] -= 1
	for y in range(bottom, H + 1):
		_bands[y] = count
	# A bottom of 200 is one past the screen (ScummVM and Sierra adjust it)
	if pri_bottom == 200:
		pri_bottom -= 1

## Bands a picture sets itself (SCI01 extended op 8, ScummVM
## GfxPorts::priorityBandsInit(data)): rows before table[0] get 0, rows from
## table[i - 1] to before table[i] get i, the rest 14. They stay until another
## picture sets its own.
func _bands_from_table(table: PackedByteArray) -> void:
	_bands.resize(H + 1)
	var y = 0
	for i in 14:
		while y < table[i] and y <= H:
			_bands[y] = i
			y += 1
	while y <= H:
		_bands[y] = 14
		y += 1
	band_count = 14

func coord_to_priority(y: int) -> int:
	# No test against the top band: Sierra had none (ScummVM, Larry 2's airplane)
	if y < 0:
		return _bands[0]
	if y > pri_bottom:
		return _bands[pri_bottom]
	return _bands[y]

func priority_to_coord(p: int) -> int:
	if p <= band_count:
		for y in pri_bottom + 1:
			if _bands[y] == p:
				return y
	return pri_bottom

# --- rectangles and screen access --------------------------------------------

static func _clip(r: Array, c: Array) -> Array:
	return [maxi(r[0], c[0]), maxi(r[1], c[1]), mini(r[2], c[2]), mini(r[3], c[3])]

static func _empty(r: Array) -> bool:
	return r[0] >= r[2] or r[1] >= r[3]

## A port rectangle clipped to the port and moved to screen coordinates
func _to_screen(r: Array, port: Dictionary = cur_port) -> Array:
	var c = _clip(r, port.rect)
	var s = [c[0] + port.left, c[1] + port.top, c[2] + port.left, c[3] + port.top]
	return _clip(s, [0, 0, W, H])

func fill_rect(r: Array, mask: int, color: int, priority: int, control: int) -> void:
	var s = _to_screen(r)
	if _empty(s):
		return
	for y in range(s[1], s[3]):
		for x in range(s[0], s[2]):
			var o = y * W + x
			if mask & MASK_VISUAL:
				vis[o] = color & 0x0F
			if mask & MASK_PRIORITY:
				pri[o] = priority
			if mask & MASK_CONTROL:
				ctl[o] = control

## Copy part of the screen to the display
func bits_show(r: Array) -> void:
	_show_screen(_to_screen(r))

func _show_screen(s: Array) -> void:
	if _empty(s):
		return
	display_mutex.lock()
	if tracking:
		_show_tracked(s)
	else:
		for y in range(s[1], s[3]):
			var o = y * W
			for x in range(s[0], s[2]):
				display[o + x] = vis[o + x]
	display_serial += 1
	display_mutex.unlock()

## _show_screen with tags: keeps the pixel counts of each id on display, `out`
## and the shown lists
func _show_tracked(s: Array) -> void:
	if (s[2] - s[0]) * (s[3] - s[1]) < SPLICE_AREA:
		_show_tracked_pixels(s)
	else:
		_show_tracked_rows(s)
	if s[1] <= PORT_TOP and s[3] >= H and s[0] <= 0 and s[2] >= W:
		display_pic = base_pic
	_update_shown()

## Shows of at least this many pixels copy the buffers by rows (_splice())
const SPLICE_AREA = 2048

## Small rectangles (cels): pixel by pixel
func _show_tracked_pixels(s: Array) -> void:
	for y in range(s[1], s[3]):
		var o = y * W + s[0]
		for x in range(s[0], s[2]):
			var ov = display[o]
			var nv = vis[o]
			if ov >= TAG_TEXT:
				_uncount(o, ov)
			display[o] = nv
			display_obj[o] = obj[o]
			if mixed_colors:
				display_mix[o * 2] = mix[o * 2]
				display_mix[o * 2 + 1] = mix[o * 2 + 1]
			if nv < TAG_TEXT:
				out[o] = nv
				text_mask[o] = 0
			else:
				_count(o, nv)
				out[o] = _out_pixel(o)
				var t = nv & 0xF0
				text_mask[o] = 255 if (t == TAG_TEXT or t == TAG_TEXT_BG) and glyphs.has(obj[o] >> 5) else 0
			o += 1

## Large rectangles: the counts first (in the same order as pixel by pixel: the
## order of _counts and _ink is the order of the shown lists), then the buffers
## copied by rows, then `out` and text_mask for the text and cel pixels
func _show_tracked_rows(s: Array) -> void:
	var tagged := PackedInt32Array()
	for y in range(s[1], s[3]):
		var o = y * W + s[0]
		for x in range(s[0], s[2]):
			var ov = display[o]
			var nv = vis[o]
			if ov >= TAG_TEXT:
				_uncount(o, ov)
			if nv >= TAG_TEXT:
				_count(o, nv)
				tagged.append(o)
			o += 1
	display = _splice(display, vis, s, 1)
	display_obj = _splice(display_obj, obj, s, 1)
	if mixed_colors:
		display_mix = _splice(display_mix, mix, s, 2)
	out = _splice(out, vis, s, 1)
	if _zeros.size() != W * H:
		_zeros.resize(W * H)
	text_mask = _splice(text_mask, _zeros, s, 1)
	for o in tagged:
		out[o] = _out_pixel(o)
		var t = display[o] & 0xF0
		if (t == TAG_TEXT or t == TAG_TEXT_BG) and glyphs.has(display_obj[o] >> 5):
			text_mask[o] = 255

var _zeros := PackedByteArray()

## dst with rectangle s (screen pixels, `stride` entries each) taken from src,
## copied by rows; dst and src are packed arrays of one type
static func _splice(dst, src, s: Array, stride: int):
	var res = dst.slice(0, 0)
	var prev = 0
	for y in range(s[1], s[3]):
		var a = (y * W + s[0]) * stride
		var b = (y * W + s[2]) * stride
		res.append_array(dst.slice(prev, a))
		res.append_array(src.slice(a, b))
		prev = b
	res.append_array(dst.slice(prev))
	return res

## A tagged display pixel (value v) goes: its id's counts drop
func _uncount(o: int, v: int) -> void:
	var id = display_obj[o] >> 5
	var n = _counts.get(id, 0) - 1
	if n > 0:
		_counts[id] = n
	else:
		_counts.erase(id)
	if v & 0xF0 == TAG_TEXT:
		n = _ink.get(id, 0) - 1
		if n > 0:
			_ink[id] = n
		else:
			_ink.erase(id)

## A tagged pixel (value v, obj entry at o) comes on display
func _count(o: int, v: int) -> void:
	var id = obj[o] >> 5
	_counts[id] = _counts.get(id, 0) + 1
	if v & 0xF0 == TAG_TEXT:
		_ink[id] = _ink.get(id, 0) + 1

## The color shown for display pixel o
func _out_pixel(o: int) -> int:
	var v = display[o]
	var t = v & 0xF0
	if t == TAG_PIC:
		return v
	if t == TAG_TEXT or t == TAG_TEXT_BG:
		# The hi-res character is drawn here (through text_mask)
		if glyphs.has(display_obj[o] >> 5):
			return display_obj[o] & 31
	elif t == TAG_CEL:
		if cels.has(display_obj[o] >> 5):
			return display_obj[o] & 31
	return v & 0x0F

## What a pixel shows, for the obj entry of something drawn over it
func _under(o: int, for_text := false) -> int:
	var v = vis[o]
	var t = v & 0xF0
	if t == TAG_PIC:
		return v
	# For text drawn over hi-res text, a glyph pixel gives what is under it too:
	# the lower text (a drop shadow) is drawn in hi-res, and its bitmap ink
	# showed in the new text's cells
	if t == TAG_CEL or t == TAG_TEXT_BG or (t == TAG_TEXT and for_text):
		return obj[o] & 31
	return v & 0x0F

func new_id() -> int:
	_next_id += 1
	if _next_id >= (1 << 26):
		_next_id = 1
	if (_next_id & 511) == 0 and glyphs.size() + cels.size() > 4000:
		_purge()
	return _next_id

## Forget ids that are nowhere on the screens: not on display, not in the
## buffer the game draws into (text drawn but not shown yet) and not in a saved
## screen area. Purging only what wasn't on display turned such text back into
## the bitmap font when it was shown or restored (often in LSL2).
func _purge() -> void:
	var live := _counts.duplicate()
	_live_ids(vis, obj, live)
	for d in _bits.values():
		if not d.o.is_empty():
			_live_ids(d.v, d.o, live)
	# A shadow or outline (SCIText._end_run()) lives with the run it belongs to
	for id in live.keys():
		var g = glyphs.get(id)
		if g != null and runs.has(g.run) and runs[g.run].has("shadow"):
			var sh = runs.get(runs[g.run].shadow)
			if sh != null:
				for sid in sh.glyphs:
					live[sid] = true
	for id in glyphs.keys():
		if not live.has(id):
			glyphs.erase(id)
	for id in cels.keys():
		if not live.has(id):
			cels.erase(id)
	_purge_runs()

## Adds the ids of the tagged pixels of a screen (v) and its obj entries (o) to live
static func _live_ids(v: PackedByteArray, o: PackedInt32Array, live: Dictionary) -> void:
	var n = mini(v.size(), o.size())
	for i in n:
		if v[i] >= TAG_TEXT:
			live[o[i] >> 5] = true

func _purge_runs() -> void:
	for id in runs.keys():
		var keep = false
		for g in runs[id].glyphs:
			if glyphs.has(g):
				keep = true
				break
		if not keep:
			runs.erase(id)

func _update_shown() -> void:
	var text := []
	var cel_list := []
	# A character is shown while some of its glyph pixels are; what is left of
	# a cell without them (where the original drew nothing) doesn't count
	var run_full := {} # run id -> [ids of characters shown]
	for id in _ink:
		var g = glyphs.get(id)
		if g != null:
			if not run_full.has(g.run):
				run_full[g.run] = []
			run_full[g.run].append(id)
	for id in _counts:
		if cels.has(id):
			cel_list.append(cels[id])
	for rid in run_full:
		var r = runs.get(rid)
		if r == null:
			continue
		# A drop shadow is drawn with the run it shadows (below), while that is shown
		if r.has("shadow_of") and run_full.has(r.shadow_of) and runs.has(r.shadow_of):
			continue
		var ids: Array = run_full[rid]
		# The shadow's ink is mostly in this run's cells (which show what is
		# under them), so it counts while its record is kept
		var sh = runs.get(r.get("shadow", -1))
		var sh_color = 0
		if sh != null:
			var sids = run_full.get(r.shadow, [])
			if not sids.is_empty():
				sh_color = _glyph_color(sids[0])
			elif glyphs.has(sh.glyphs[0]):
				sh_color = glyphs[sh.glyphs[0]].fg
			else:
				sh = null
		# A whole run is drawn as one string (text_mask clips what covers it);
		# runs partly gone, or with characters in other colors, per character
		var cells = r.get("cells", false)
		var whole = ids.size() == r.inked and not cells
		var color = _glyph_color(ids[0])
		if whole:
			for id in ids:
				if _glyph_color(id) != color:
					whole = false
					break
		var dx = sh.x - r.x if sh != null else 0
		var dy = sh.y - r.y if sh != null else 0
		# Shadows are drawn as the text moved; outlines (dx = dy = 0) around it
		var outline = sh != null and dx == 0 and dy == 0
		if outline:
			sh = null
		if whole:
			var e = {"text": r.text, "x": r.x, "y": r.y, "w": r.w, "h": r.h, "color": color,
				"greyed": glyphs[ids[0]].greyed, "run_text": r.text, "run_w": r.w, "base": r.base, "cap": r.cap}
			if outline:
				e["outline"] = sh_color
			if sh != null:
				var s = e.duplicate()
				s.x += dx
				s.y += dy
				s.color = sh_color
				text.append(s)
			text.append(e)
		else:
			var shadows := []
			var mains := []
			for id in ids:
				var g = glyphs[id]
				if g.c > 0x20:
					var e = {"text": String.chr(g.c), "x": g.x, "y": g.y, "w": g.w, "h": g.h,
						"color": _glyph_color(id), "greyed": g.greyed, "run_text": r.text, "run_w": r.w, "base": r.base, "cap": r.cap,
						"cells": cells}
					if outline:
						e["outline"] = sh_color
					if sh != null:
						var s = e.duplicate()
						s.x += dx
						s.y += dy
						s.color = sh_color
						shadows.append(s)
					mains.append(e)
			text.append_array(shadows)
			text.append_array(mains)
	shown_text = text
	shown_cels = cel_list

## A character's color: its first glyph pixel's, which follows inversion, or the
## color it was drawn in if that pixel is covered
func _glyph_color(id: int) -> int:
	var g = glyphs[id]
	var p = g.p0
	if p >= 0 and display[p] & 0xF0 == TAG_TEXT and display_obj[p] >> 5 == id:
		return display[p] & 0x0F
	return g.fg

func show_all() -> void:
	_show_screen([0, 0, W, H])

func bits_save(r: Array, mask: int) -> int:
	var s = _to_screen(r)
	if _empty(s):
		return 0
	var d = {"r": s, "mask": mask, "v": PackedByteArray(), "p": PackedByteArray(), "c": PackedByteArray(), "o": PackedInt32Array(), "m": PackedByteArray()}
	for y in range(s[1], s[3]):
		var a = y * W + s[0]
		var b = y * W + s[2]
		d.v.append_array(vis.slice(a, b))
		if tracking:
			d.o.append_array(obj.slice(a, b))
		if mixed_colors:
			d.m.append_array(mix.slice(a * 2, b * 2))
		d.p.append_array(pri.slice(a, b))
		d.c.append_array(ctl.slice(a, b))
	var h = _next_bits
	while _bits.has(h) or h == 0:
		h = (h % 0xFFFF) + 1
	_next_bits = (h % 0xFFFF) + 1
	_bits[h] = d
	return h

func bits_restore(h: int) -> void:
	var d = _bits.get(h)
	if d == null:
		return
	_bits.erase(h)
	var s = d.r
	var w = s[2] - s[0]
	var i = 0
	for y in range(s[1], s[3]):
		for x in range(s[0], s[2]):
			var o = y * W + x
			if d.mask & MASK_VISUAL:
				vis[o] = d.v[i]
				if i < d.o.size():
					obj[o] = d.o[i]
				if i * 2 < d.m.size():
					mix[o * 2] = d.m[i * 2]
					mix[o * 2 + 1] = d.m[i * 2 + 1]
			if d.mask & MASK_PRIORITY:
				pri[o] = d.p[i]
			if d.mask & MASK_CONTROL:
				ctl[o] = d.c[i]
			i += 1

func bits_free(h: int) -> void:
	_bits.erase(h)

## Sierra's line drawing (GfxScreen::drawLine) in screen coordinates; -1 skips a screen
func draw_line_screen(x0: int, y0: int, x1: int, y1: int, color: int, priority: int, control: int) -> void:
	var dx = x1 - x0
	var dy = y1 - y0
	var n = maxi(absi(dx), absi(dy))
	var pts = []
	if n == 0:
		pts.append(Vector2i(x0, y0))
	elif dy == 0 or dx == 0:
		for i in n + 1:
			pts.append(Vector2i(x0 + signi(dx) * i, y0 + signi(dy) * i))
	else:
		var stepx = signi(dx)
		var stepy = signi(dy)
		var ax = absi(dx) << 1
		var ay = absi(dy) << 1
		var x = x0
		var y = y0
		pts.append(Vector2i(x0, y0))
		pts.append(Vector2i(x1, y1))
		if ax > ay:
			var f = ay - (ax >> 1)
			while x != x1:
				if f >= 0:
					y += stepy
					f -= ax
				x += stepx
				f += ay
				pts.append(Vector2i(x, y))
		else:
			var f = ax - (ay >> 1)
			while y != y1:
				if f >= 0:
					x += stepx
					f -= ay
				y += stepy
				f += ax
				pts.append(Vector2i(x, y))
	for p in pts:
		if p.x < 0 or p.y < 0 or p.x >= W or p.y >= H:
			continue
		var o = p.y * W + p.x
		if color >= 0:
			vis[o] = color & 0x0F
		if priority >= 0:
			pri[o] = priority & 0x0F
		if control >= 0:
			ctl[o] = control & 0x0F

# --- views --------------------------------------------------------------------

func view_loops(nr: int) -> int:
	var v = res.get_view(nr)
	return v.get("loops", []).size()

func view_cels(nr: int, loop: int) -> int:
	var loops = res.get_view(nr).get("loops", [])
	if loops.is_empty():
		return 0
	return loops[clampi(loop, 0, loops.size() - 1)].size()

## A cel with loop and cel clamped into range (GfxView::getCelInfo), or {}.
## With palette >= 0 and a view with EGA color maps, the cel's colors go through
## map `palette` first (GfxView::draw maps before the transparency test, so a
## color mapped to the clear color isn't drawn); the copy is cached in the view.
func get_cel(nr: int, loop: int, cel: int, palette := -1) -> Dictionary:
	var view = res.get_view(nr)
	var loops = view.get("loops", [])
	if loops.is_empty():
		return {}
	var li = clampi(loop, 0, loops.size() - 1)
	var cels = loops[li]
	if cels.is_empty():
		return {}
	var ci = clampi(cel, 0, cels.size() - 1)
	var c = cels[ci]
	if palette < 0 or not view.has("ega_maps"):
		return c
	var m = palette & 7
	if not view.has("mapped"):
		view["mapped"] = {}
	var k = (li << 16) | (ci << 3) | m
	if view.mapped.has(k):
		return view.mapped[k]
	var maps: PackedByteArray = view.ega_maps
	var pix: PackedByteArray = c.pix.duplicate()
	for i in pix.size():
		pix[i] = maps[m * 16 + (pix[i] & 15)]
	var mc = {"w": c.w, "h": c.h, "key": c.key, "pix": pix, "dx": c.dx, "dy": c.dy}
	view.mapped[k] = mc
	return mc

## GfxView::getCelRect: x is the cel's center, y its bottom line
func cel_rect(nr: int, loop: int, cel: int, x: int, y: int, z: int) -> Array:
	var c = get_cel(nr, loop, cel)
	if c.is_empty():
		return [x, y, x, y]
	var l = x + c.dx - (c.w >> 1)
	var b = y + c.dy - z + 1
	return [l, b - c.h, l + c.w, b]

## Draw a cel into rect (its top-left; the size is the cel's) where its priority
## is at least the screen's; priority 255 or more draws only the visual screen
func draw_cel(nr: int, loop: int, cel: int, r: Array, priority: int, palette := -1) -> void:
	var c = get_cel(nr, loop, cel, palette)
	if c.is_empty():
		return
	var full = [r[0], r[1], r[0] + c.w, r[1] + c.h]
	var s = _to_screen(full)
	if _empty(s):
		return
	var ox = full[0] + cur_port.left
	var oy = full[1] + cur_port.top
	var pix: PackedByteArray = c.pix
	var key = c.key
	var w = c.w
	var only_vis = priority >= 255 or priority < 0
	var rep := _cel_replacement(nr, loop, cel)
	if not rep.is_empty():
		_draw_replaced_cel(c, rep, s, ox, oy, priority, only_vis)
		return
	if mixed_colors:
		var pairs := _cel_pairs(c)
		if not pairs.is_empty():
			_draw_mixed_cel(c, pairs, s, ox, oy, priority, only_vis)
			return
	for y in range(s[1], s[3]):
		var row = (y - oy) * w - ox
		var o = y * W
		for x in range(s[0], s[2]):
			var col = pix[row + x]
			if col == key:
				continue
			if only_vis:
				vis[o + x] = col
			elif priority >= pri[o + x]:
				vis[o + x] = col
				pri[o + x] = priority

## draw_cel for a cel with dithered pixels, with mixed_colors: those pixels
## are tagged TAG_PIC, with their color pair in mix (flagged, so a replacement
## picture doesn't show there)
func _draw_mixed_cel(c: Dictionary, pairs: PackedByteArray, s: Array, ox: int, oy: int, priority: int, only_vis: bool) -> void:
	var pix: PackedByteArray = c.pix
	var holes: PackedByteArray = c.mix_holes
	var key = c.key
	var w = c.w
	var rep_pic = replace_pictures and res.has_picture_image(base_pic)
	for y in range(s[1], s[3]):
		var row = (y - oy) * w - ox
		var o = y * W
		for x in range(s[0], s[2]):
			var col = pix[row + x]
			if col == key:
				continue
			if not only_vis:
				if priority < pri[o + x]:
					continue
				pri[o + x] = priority
			var pair = pairs[row + x]
			if holes[row + x]:
				pair = _mix_hole_around(pix, key, w, ox, oy, s, x, y, col & 0x0F, priority, only_vis, rep_pic)
			if pair & 0xF0:
				vis[o + x] = TAG_PIC | col
				mix[(o + x) * 2] = pair
				mix[(o + x) * 2 + 1] = 1
			else:
				vis[o + x] = col

## For a cel pixel dithered with transparency (_cel_pairs' mix_holes) at screen
## (x, y): its pair with the color that shows through the cel's transparent
## pixels next to it, which are tagged with the same pair (unless something
## mixed or replaced is there, or the cel is behind it)
func _mix_hole_around(pix: PackedByteArray, key: int, w: int, ox: int, oy: int, s: Array,
		x: int, y: int, col: int, priority: int, only_vis: bool, rep_pic: bool) -> int:
	var under = -1
	for d in [Vector2i(-1, 0), Vector2i(1, 0), Vector2i(0, -1), Vector2i(0, 1)]:
		var nx = x + d.x
		var ny = y + d.y
		if nx < s[0] or ny < s[1] or nx >= s[2] or ny >= s[3]:
			continue
		if pix[(ny - oy) * w + nx - ox] != key:
			continue
		var n = ny * W + nx
		var v = vis[n]
		var u = v & 0x0F
		if u == col:
			continue
		if under < 0:
			under = u
		if not only_vis and priority < pri[n]:
			continue
		var t = v & 0xF0
		if t > TAG_PIC or (t == TAG_PIC and (mix[n * 2] & 0xF0 or (rep_pic and not mix[n * 2 + 1]))):
			continue
		vis[n] = TAG_PIC | u
		mix[n * 2] = u | ((u ^ col) << 4)
		mix[n * 2 + 1] = 1
	if under < 0:
		return col
	return col | ((col ^ under) << 4)

## Color pairs of a cel's dithered pixels (as SCIPicture.raw bytes, one per cel
## pixel; a plain color elsewhere), or empty if it has none. A pixel is taken
## as dithered when its opaque neighbours (at least two) all differ from it, at
## least two of them agree, and at least two diagonal neighbours repeat its
## color, as SCIPicture._fix_layered_dither() tests, or when it is in a run of
## two alternating colors (a dither one pixel high or wide, at the cel's edge).
## A pixel with only transparent neighbours and its color on the diagonals
## (dithered with transparency) is marked in `mix_holes` instead, and is paired
## with what shows through when drawn (_mix_hole_around()). Cached in the cel.
func _cel_pairs(c: Dictionary) -> PackedByteArray:
	if c.has("mix_pairs"):
		return c.mix_pairs
	var pix: PackedByteArray = c.pix
	var key = c.key
	var w: int = c.w
	var h: int = c.h
	var out := PackedByteArray()
	out.resize(w * h)
	var holes := PackedByteArray()
	holes.resize(w * h)
	var any = false
	var counts := PackedInt32Array()
	counts.resize(16)
	for y in h:
		for x in w:
			var o = y * w + x
			if o >= pix.size():
				break
			var a = pix[o]
			out[o] = a & 0x0F
			if a == key:
				continue
			counts.fill(0)
			var n = 0
			var holes_around = 0
			var dithered = true
			for d in [Vector2i(-1, 0), Vector2i(1, 0), Vector2i(0, -1), Vector2i(0, 1)]:
				var nx = x + d.x
				var ny = y + d.y
				if nx < 0 or ny < 0 or nx >= w or ny >= h:
					continue
				var b = pix[ny * w + nx]
				if b == key:
					holes_around += 1
					continue
				if b == a:
					dithered = false
					break
				counts[b & 0x0F] += 1
				n += 1
			if not dithered:
				continue
			var diag = 0
			var diag_holes = 0
			var diag_in = 0
			for d in [Vector2i(-1, -1), Vector2i(1, -1), Vector2i(-1, 1), Vector2i(1, 1)]:
				var nx = x + d.x
				var ny = y + d.y
				if nx >= 0 and ny >= 0 and nx < w and ny < h:
					diag_in += 1
					var b = pix[ny * w + nx]
					if b == a:
						diag += 1
					elif b == key:
						diag_holes += 1
			if n <= 1 and holes_around >= 2:
				# Dithered with transparency (every other pixel drawn): mixed
				# with what shows through, when drawn. A diagonal line has
				# transparent diagonal neighbours; lettering and outlines don't
				# repeat the color two pixels away.
				if diag_holes == 0 and diag >= 1 and (diag >= 2 or diag_in <= 2):
					var far = 0
					for d in [Vector2i(-2, 0), Vector2i(2, 0), Vector2i(0, -2), Vector2i(0, 2)]:
						var nx = x + d.x
						var ny = y + d.y
						if nx >= 0 and ny >= 0 and nx < w and ny < h and pix[ny * w + nx] == a:
							far += 1
					if far >= 2:
						holes[o] = 1
						any = true
				continue
			var best = -1
			if n >= 2 and diag >= 2:
				for i in 16:
					if counts[i] >= 2 and (best < 0 or counts[i] > counts[best]):
						best = i
			if best < 0:
				# A run of two alternating colors, as a dither one pixel high
				# (or wide) shows at a cel's edge
				best = _alternating(pix, w, h, x, y, 1, 0, key)
				if best < 0:
					best = _alternating(pix, w, h, x, y, 0, 1, key)
			if best < 0:
				continue
			out[o] = (a & 0x0F) | (((a ^ best) & 0x0F) << 4)
			any = true
	if any:
		# Edges of a dithered area: a pixel next to at least two dithered
		# pixels whose pair holds its color joins that pair
		var first := out.duplicate()
		for y in h:
			for x in w:
				var o = y * w + x
				if o >= pix.size():
					break
				var a = pix[o]
				if a == key or first[o] & 0xF0:
					continue
				var other = -1
				var n = 0
				for d in [Vector2i(-1, 0), Vector2i(1, 0), Vector2i(0, -1), Vector2i(0, 1)]:
					var nx = x + d.x
					var ny = y + d.y
					if nx < 0 or ny < 0 or nx >= w or ny >= h:
						continue
					var q = first[ny * w + nx]
					if not q & 0xF0:
						continue
					var c1 = SCIPicture.color1(q)
					var c2 = SCIPicture.color2(q)
					var b = c2 if c1 == a else (c1 if c2 == a else -1)
					if b < 0 or (other >= 0 and b != other):
						continue
					other = b
					n += 1
				if n >= 2:
					out[o] = (a & 0x0F) | (((a ^ other) & 0x0F) << 4)
	c["mix_pairs"] = out if any else PackedByteArray()
	c["mix_holes"] = holes if any else PackedByteArray()
	return c.mix_pairs

## The other color of an a-b-a-b run through cel pixel (x, y) along (dx, dy)
## (its neighbours both that color, and one pixel past them this one's), or -1
static func _alternating(pix: PackedByteArray, w: int, h: int, x: int, y: int, dx: int, dy: int, key: int) -> int:
	if x - dx < 0 or y - dy < 0 or x + dx >= w or y + dy >= h:
		return -1
	var a = pix[y * w + x]
	var b = pix[(y - dy) * w + x - dx]
	if b == key or b == a or pix[(y + dy) * w + x + dx] != b:
		return -1
	var x2 = x - 2 * dx
	var y2 = y - 2 * dy
	if x2 >= 0 and y2 >= 0 and pix[y2 * w + x2] == a:
		return b & 0x0F
	x2 = x + 2 * dx
	y2 = y + 2 * dy
	if x2 < w and y2 < h and pix[y2 * w + x2] == a:
		return b & 0x0F
	return -1

## The replacement image of a cel ({img, cover}), or {}
func _cel_replacement(nr: int, loop: int, cel: int) -> Dictionary:
	if not replace_views or not res.has_view_image(nr):
		return {}
	var loops = res.get_view(nr).get("loops", [])
	if loops.is_empty():
		return {}
	var li = clampi(loop, 0, loops.size() - 1)
	if loops[li].is_empty():
		return {}
	return res.get_view_cel_image(nr, li, clampi(cel, 0, loops[li].size() - 1))

## A cel with a replacement image: where the image covers it (and the cel would
## be seen there), pixels are tagged TAG_CEL with what is under them, and the
## host draws the image there. Opaque pixels it doesn't cover are drawn as usual;
## priority is written as the original cel writes it.
func _draw_replaced_cel(c: Dictionary, rep: Dictionary, s: Array, ox: int, oy: int, priority: int, only_vis: bool) -> void:
	var pix: PackedByteArray = c.pix
	var cover: PackedByteArray = rep.cover
	var key = c.key
	var w = c.w
	var id = new_id()
	var tagged = false
	for y in range(s[1], s[3]):
		var row = (y - oy) * w - ox
		var o = y * W
		for x in range(s[0], s[2]):
			var col = pix[row + x]
			var opaque = col != key
			var covered = row + x < cover.size() and cover[row + x] == 1
			if not opaque and not covered:
				continue
			if not only_vis and priority < pri[o + x]:
				continue
			if covered:
				var under = _under(o + x)
				vis[o + x] = TAG_CEL | (col if opaque else under & 0x0F)
				obj[o + x] = (id << 5) | under
				tagged = true
			else:
				vis[o + x] = col
			if opaque and not only_vis:
				pri[o + x] = priority
	if tagged:
		cels[id] = {"id": id, "img": rep.img, "x": ox, "y": oy, "w": w, "h": c.h}

# --- pictures -------------------------------------------------------------------

func draw_picture(nr: int, clear: bool, palette_no: int) -> void:
	var data = res.get_picture(nr)
	if data.is_empty():
		printerr("[SCI] Picture %d not found" % nr)
		return
	var pic = SCIPicture.new()
	var before := PackedByteArray()
	if tracking:
		# The picture reads the screen as colors (fills and its dither pass);
		# tags come back after
		before = vis.duplicate()
		for i in W * H:
			vis[i] &= 0x0F
	pic.draw_on(data, vis, pri, ctl, clear, palette_no)
	if mixed_colors:
		pic.fix_layered_dither()
	vis = pic.screen_vis()
	pri = pic.screen_pri()
	ctl = pic.screen_ctl()
	if pic.priority_table.size() == 14:
		_bands_from_table(pic.priority_table)
	pic_number = nr
	if clear:
		base_pic = nr
	if tracking:
		# The picture's dither pass reads high nibbles as color pairs: the rows
		# above the picture come back as they were
		for i in PORT_TOP * W:
			vis[i] = before[i]
		var tag = mixed_colors or (replace_pictures and res.has_picture_image(nr))
		var top = PORT_TOP * W
		if clear:
			if tag:
				for i in range(top, W * H):
					vis[i] |= TAG_PIC
			if mixed_colors:
				for i in range(top, W * H):
					mix[i * 2] = pic.raw[i - top]
					mix[i * 2 + 1] = 0
		else:
			# An overlay: the pixels it changed show its original art (mixed
			# with mixed_colors, and marked so a replacement image stays off them)
			for i in range(top, W * H):
				if vis[i] == before[i] & 0x0F:
					vis[i] = before[i]
				elif mixed_colors:
					vis[i] |= TAG_PIC
					mix[i * 2] = pic.raw[i - top]
					mix[i * 2 + 1] = 1

## Old SCI0 games pass DrawPic an "add to picture" flag, later ones a "clear"
## flag (ScummVM GameFeatures::detectGfxFunctionsType): Rm's overlay method
## calls DrawPic with 3 arguments in the old style
func _uses_old_gfx() -> bool:
	if _old_gfx == null:
		_old_gfx = false
		var rm = vm.find_object("Rm")
		var found = false
		if rm:
			var code = vm.method_address(rm, "overlay")
			if code:
				for k in vm.scan_callks(code):
					if k[0] == "DrawPic":
						_old_gfx = k[1] == 6
						found = true
						break
		if not found:
			_old_gfx = _s.motionCue < 0
		print("[SCI] DrawPic style: %s" % ("old (add-to flag)" if _old_gfx else "new (clear flag)"))
		if _old_gfx and band_count == 14 and pri_top == 42 and pri_bottom == 190:
			_bands_init(15, 42, 200)
	return _old_gfx

# --- kernel: pictures and ports ------------------------------------------------

func kDrawPic(a: Array) -> int:
	_uses_old_gfx() # picks the priority bands before the first picture
	var add = false
	if a.size() >= 3:
		add = a[2] != 0
		if not _uses_old_gfx():
			add = not add
	var old = cur_port
	cur_port = pic_port
	draw_picture(a[0], not add, a[3] if a.size() > 3 else 0)
	cur_port = old
	pic_not_valid = 1
	return vm.acc

func kPicNotValid(a: Array) -> int:
	var old = pic_not_valid
	if a.size() > 0:
		pic_not_valid = a[0]
	return old

func kShow(_a: Array) -> int:
	return vm.acc

func kGetPort(_a: Array) -> int:
	return cur_port.id

func kSetPort(a: Array) -> int:
	if a.size() >= 6:
		# set the picture window: rect top, left, bottom, right, then its origin
		_fix_pic_port(SCIVM.s16(a[0]), SCIVM.s16(a[1]), SCIVM.s16(a[2]), SCIVM.s16(a[3]), SCIVM.s16(a[4]), SCIVM.s16(a[5]))
		return vm.acc
	var id = a[0]
	if id == 0:
		cur_port = wmgr_port
	elif ports.has(id):
		cur_port = ports[id]
	else:
		printerr("[SCI] SetPort to unknown port %d" % id)
	return vm.acc

## GfxPorts::kernelSetPicWindow: rect (screen), origin top/left
func _fix_pic_port(top: int, left: int, bottom: int, right: int, pic_top: int, pic_left: int) -> void:
	pic_port.top = pic_top
	pic_port.left = pic_left
	pic_port.rect = [left - pic_left, top - pic_top, right - pic_left, bottom - pic_top]

func kGlobalToLocal(a: Array) -> int:
	var o = a[0]
	_sp(o, "x", _gp(o, "x") - cur_port.left)
	_sp(o, "y", _gp(o, "y") - cur_port.top)
	return vm.acc

func kLocalToGlobal(a: Array) -> int:
	var o = a[0]
	_sp(o, "x", _gp(o, "x") + cur_port.left)
	_sp(o, "y", _gp(o, "y") + cur_port.top)
	return vm.acc

func kShakeScreen(_a: Array) -> int:
	return vm.acc

func kCoordPri(a: Array) -> int:
	var y = SCIVM.s16(a[0])
	if a.size() < 2 or y != 1:
		return coord_to_priority(y)
	return priority_to_coord(a[1])

## Graph(subop, ...): rectangles are given as top, left, bottom, right
func kGraph(a: Array) -> int:
	var s = []
	for v in a:
		s.append(SCIVM.s16(v))
	match a[0]:
		2: # colors
			return 16
		4: # draw line: y0 x0 y1 x1 color [priority control]
			var pr = s[6] if s.size() > 6 else -1
			var ct = s[7] if s.size() > 7 else -1
			draw_line_screen(s[2] + cur_port.left, s[1] + cur_port.top, s[4] + cur_port.left, s[3] + cur_port.top, s[5], pr, ct)
		7: # save box
			return bits_save([s[2], s[1], s[4], s[3]], s[5])
		8: # restore box
			bits_restore(a[1])
		9: # fill with background
			var r = [s[2], s[1], s[4], s[3]]
			fill_rect(r, MASK_VISUAL, cur_port.bg, 0, 0)
			bits_show(r)
		10: # fill with foreground
			var r = [s[2], s[1], s[4], s[3]]
			fill_rect(r, MASK_VISUAL, cur_port.fg, 0, 0)
			bits_show(r)
		11: # fill any: rect, mask, color [priority control]
			var r = [s[2], s[1], s[4], s[3]]
			fill_rect(r, s[5], s[6], s[7] if s.size() > 7 else 0, s[8] if s.size() > 8 else 0)
			bits_show(r)
		12, 13: # update box, redraw box
			bits_show([s[2], s[1], s[4], s[3]])
		14: # adjust priority bands
			_bands_init(15 if _uses_old_gfx() else 14, s[1], s[2])
	return vm.acc

# --- kernel: views ---------------------------------------------------------------

func kNumLoops(a: Array) -> int:
	return view_loops(_gp(a[0], "view"))

func kNumCels(a: Array) -> int:
	return view_cels(_gp(a[0], "view"), _gp(a[0], "loop"))

func kCelWide(a: Array) -> int:
	return get_cel(a[0], SCIVM.s16(a[1]), SCIVM.s16(a[2])).get("w", 0)

func kCelHigh(a: Array) -> int:
	return get_cel(a[0], SCIVM.s16(a[1]), SCIVM.s16(a[2])).get("h", 0)

## DrawCel(view, loop, cel, left, top, priority): drawn at its top-left and shown
func kDrawCel(a: Array) -> int:
	var c = get_cel(a[0], SCIVM.s16(a[1]), SCIVM.s16(a[2]))
	if c.is_empty():
		return vm.acc
	var p = SCIVM.s16(a[5]) if a.size() > 5 else -1
	var r = [SCIVM.s16(a[3]), SCIVM.s16(a[4]), SCIVM.s16(a[3]) + c.w, SCIVM.s16(a[4]) + c.h]
	# SCI01 passes a palette (EGA color map) after the priority
	draw_cel(a[0], SCIVM.s16(a[1]), SCIVM.s16(a[2]), r, 255 if p < 0 else p, a[6] if a.size() > 6 else -1)
	if not pic_not_valid:
		bits_show(r)
	return vm.acc

func _set_ns_rect(o: int, r: Array) -> void:
	if _hp(o, "nsTop"):
		_sp(o, "nsLeft", r[0])
		_sp(o, "nsTop", r[1])
		_sp(o, "nsRight", r[2])
		_sp(o, "nsBottom", r[3])

func kSetNowSeen(a: Array) -> int:
	var o = a[0]
	var r = cel_rect(_gp(o, "view"), _gp(o, "loop"), _gp(o, "cel"), _gp(o, "x"), _gp(o, "y"), _gp(o, "z") if _hp(o, "z") else 0)
	_set_ns_rect(o, r)
	return vm.acc

## The base rectangle used for collisions: cel width, yStep high, at y
func kBaseSetter(a: Array) -> int:
	var o = a[0]
	if not _hp(o, "brLeft"):
		return vm.acc
	var view = vm.get_prop(o, _s.view)
	if view == 0xFFFF:
		return vm.acc
	var y = _gp(o, "y")
	var r = cel_rect(view, _gp(o, "loop"), _gp(o, "cel"), _gp(o, "x"), y, _gp(o, "z") if _hp(o, "z") else 0)
	_sp(o, "brLeft", r[0])
	_sp(o, "brRight", r[2])
	_sp(o, "brTop", y + 1 - _gp(o, "yStep"))
	_sp(o, "brBottom", y + 1)
	return vm.acc

## Turn an actor to the loop for an angle (kDirLoopWorker, SCI0 late)
func kDirLoop(a: Array) -> int:
	var o = a[0]
	var angle = a[1]
	if _gp(o, "signal") & SIG_DOESNT_TURN:
		return vm.acc
	var use = -1
	if angle > 315 or angle < 45:
		use = 3
	elif angle > 135 and angle < 225:
		use = 2
	if use == -1:
		use = 1 if angle >= 180 else 0
	if view_loops(_gp(o, "view")) > 2 or use < 2:
		_sp(o, "loop", use)
	return vm.acc

# --- kernel: control screen tests -------------------------------------------

## Bits of the control (or priority) colors under a picture-window rectangle
func on_control(mask: int, r: Array) -> int:
	var s = _to_screen(r, pic_port)
	var result = 0
	if _empty(s):
		return 0
	var buf = pri if mask & MASK_PRIORITY else ctl
	for y in range(s[1], s[3]):
		var o = y * W
		for x in range(s[0], s[2]):
			result |= 1 << buf[o + x]
	return result

func kOnControl(a: Array) -> int:
	var mask = MASK_CONTROL
	var b = 0
	if a.size() != 2 and a.size() != 4:
		mask = a[0]
		b = 1
	var l = SCIVM.s16(a[b])
	var t = SCIVM.s16(a[b + 1])
	var r = [l, t, l + 1, t + 1]
	if a.size() > 3:
		r = [l, t, SCIVM.s16(a[b + 2]), SCIVM.s16(a[b + 3])]
	return on_control(mask, r) & 0xFFFF

func _br(o: int) -> Array:
	return [_gp(o, "brLeft"), _gp(o, "brTop"), _gp(o, "brRight"), _gp(o, "brBottom")]

## GfxCompare::kernelCanBeHere; 1 if the object may stand where it is
func kCanBeHere(a: Array) -> int:
	var o = a[0]
	var r = _br(o)
	if r[0] > r[2] or r[1] > r[3]:
		return 1
	var result = on_control(MASK_CONTROL, r) & vm.get_prop(o, _s.illegalBits)
	if result == 0 and (_gp(o, "signal") & (SIG_IGNORE_ACTOR | SIG_REMOVE_VIEW)) == 0 and a.size() > 1 and a[1]:
		var node = vm.rw(a[1])
		while node:
			var other = vm.rw(node + 6)
			if other != o and (_gp(other, "signal") & (SIG_IGNORE_ACTOR | SIG_REMOVE_VIEW | SIG_NO_UPDATE)) == 0:
				var c = _br(other)
				if c[2] > r[0] and c[0] < r[2] and c[3] > r[1] and c[1] < r[3]:
					result = 1
					break
			node = vm.rw(node + 2)
	return 1 if result == 0 else 0

# --- kernel: motion (kmovement.cpp) -----------------------------------------

func kInitBresen(a: Array) -> int:
	var mover = a[0]
	var client = vm.get_prop(mover, _s.client)
	var factor = SCIVM.s16(a[1]) if a.size() > 1 else 1
	var mx = _gp(mover, "x")
	var my = _gp(mover, "y")
	var xstep = _gp(client, "xStep") * factor
	var ystep = _gp(client, "yStep") * factor
	var step = (ystep if xstep < ystep else xstep) * 2
	var deltax = mx - _gp(client, "x")
	var deltay = my - _gp(client, "y")
	var dx = 0
	var dy = 0
	var i1 = 0
	var i2 = 0
	var di = 0
	var incr = 0
	var xaxis = 0
	while true:
		dx = xstep
		dy = ystep
		incr = 1
		if absi(deltax) >= absi(deltay):
			xaxis = 1
			if deltax < 0:
				dx = -dx
			dy = _tdiv(dx * deltay, deltax) if deltax else 0
			i1 = ((dx * deltay) - (dy * deltax)) * 2
			if deltay < 0:
				incr = -1
				i1 = -i1
			i2 = i1 - deltax * 2
			di = i1 - deltax
			if deltax < 0:
				i1 = -i1
				i2 = -i2
				di = -di
		else:
			xaxis = 0
			if deltay < 0:
				dy = -dy
			dx = _tdiv(dy * deltax, deltay) if deltay else 0
			i1 = ((dy * deltax) - (dx * deltay)) * 2
			if deltax < 0:
				incr = -1
				i1 = -i1
			i2 = i1 - deltay * 2
			di = i1 - deltay
			if deltay < 0:
				i1 = -i1
				i2 = -i2
				di = -di
			break
		if xstep <= ystep or xstep == 0 or ystep >= absi(dy + incr):
			break
		step -= 1
		if step == 0:
			break
		xstep -= 1
	_sp(mover, "dx", dx)
	_sp(mover, "dy", dy)
	_sp(mover, "b-i1", i1)
	_sp(mover, "b-i2", i2)
	_sp(mover, "b-di", di)
	_sp(mover, "b-incr", incr)
	_sp(mover, "b-xAxis", xaxis)
	return vm.acc

## C-style division (towards zero)
static func _tdiv(a: int, b: int) -> int:
	var q = absi(a) / absi(b)
	return q if (a < 0) == (b < 0) else -q

## Does Motion's doit leave b-moveCnt to the kernel? (ScummVM
## autoDetectMoveCountType: games that ignore it call Abs before DoBresen)
func _handles_move_count() -> bool:
	if _move_count == null:
		_move_count = true
		var motion = vm.find_object("Motion")
		var code = vm.method_address(motion, "doit") if motion else 0
		if code:
			var abs_seen = false
			for k in vm.scan_callks(code):
				if k[0] == "Abs":
					abs_seen = true
				elif k[0] == "DoBresen":
					_move_count = not abs_seen
					break
		if _s["b-moveCnt"] < 0:
			_move_count = false
	return _move_count

## Whether DoBresen ends the move itself, as SCI1 EGA's does (ScummVM:
## SCI_VERSION_1_EGA_ONLY and up): the game's Motion doit is only the DoBresen
## call (Quest for Glory 2). SCI0's checks the position and sends moveDone
## itself; there the hero of QFG2's inn walked on the spot forever.
func _kernel_moves_done() -> bool:
	if _kernel_move_done == null:
		_kernel_move_done = false
		var motion = vm.find_object("Motion")
		var pc = vm.method_address(motion, "doit") if motion else 0
		var guard = 0
		while pc > 0 and pc < vm.heap.size() - 3 and guard < 400:
			var b = vm.heap[pc]
			if b >> 1 == 0x24:
				break
			pc += 1 + SCIVM.operand_size(b)
			if b >> 1 == 0x21:
				var k = vm.heap[pc - 2] if b & 1 else vm.heap.decode_u16(pc - 3)
				if k < vm.kernel_names.size() and vm.kernel_names[k] == "DoBresen":
					_kernel_move_done = vm.heap[pc] >> 1 == 0x24
					break
			guard += 1
	return _kernel_move_done

func kDoBresen(a: Array) -> int:
	var mover = a[0]
	var client = vm.get_prop(mover, _s.client)
	var completed = false
	var handle_count = _handles_move_count()
	var sci1 = _kernel_moves_done()
	if sci1:
		_sp(client, "signal", _gp(client, "signal") & ~SIG_HIT_OBSTACLE)
	var move_cnt = 1
	var speed = 0
	if handle_count:
		move_cnt = _gp(mover, "b-moveCnt") + 1
		speed = _gp(client, "moveSpeed")
	if speed < move_cnt:
		move_cnt = 0
		var cx = _gp(client, "x")
		var cy = _gp(client, "y")
		var mx = _gp(mover, "x")
		var my = _gp(mover, "y")
		var xaxis = _gp(mover, "b-xAxis")
		var dx = _gp(mover, "dx")
		var dy = _gp(mover, "dy")
		var incr = _gp(mover, "b-incr")
		var i1 = _gp(mover, "b-i1")
		var i2 = _gp(mover, "b-i2")
		var di = _gp(mover, "b-di")
		var org = [i1, i2, di]
		if sci1 and _hp(mover, "xLast"):
			_sp(mover, "xLast", cx)
			_sp(mover, "yLast", cy)
		# back up the client's properties, restored on a collision
		var oi = vm.objects.get(client)
		var nvars = oi.nvars if oi else 0
		var backup = vm.heap.slice(client, client + nvars * 2)
		if xaxis:
			completed = absi(mx - cx) < absi(dx)
		else:
			completed = absi(my - cy) < absi(dy)
		if completed:
			cx = mx
			cy = my
		else:
			cx += dx
			cy += dy
			if di < 0:
				di += i1
			else:
				di += i2
				if xaxis == 0:
					cx += incr
				else:
					cy += incr
		_sp(client, "x", cx)
		_sp(client, "y", cy)
		var collision = false
		if _s.cantBeHere >= 0 and vm.lookup(client, _s.cantBeHere)[0] != SCIVM.SEL_NONE:
			vm.acc = 0
			collision = vm.invoke(client, _s.cantBeHere) != 0
		else:
			collision = vm.invoke(client, _s.canBeHere) == 0
		if collision:
			for i in backup.size():
				vm.heap[client + i] = backup[i]
			i1 = org[0]
			i2 = org[1]
			di = org[2]
			_sp(client, "signal", _gp(client, "signal") | SIG_HIT_OBSTACLE)
		_sp(mover, "b-i1", i1)
		_sp(mover, "b-i2", i2)
		_sp(mover, "b-di", di)
		# SCI1 ends the move here; SCI0's Motion doit does that itself
		if sci1:
			if handle_count:
				_sp(mover, "b-moveCnt", move_cnt)
			if cx == mx and cy == my:
				vm.invoke(mover, _s.moveDone)
			return vm.acc
	if handle_count:
		_sp(mover, "b-moveCnt", move_cnt)
	return 1 if completed else 0

# DoAvoider(avoider [, timesStep]): Avoid's step (ScummVM kDoAvoider). Runs the
# client's mover, and when the client is blocked tries the other headings in 45
# degree turns (direction picked at random per blocked spell, kept in the
# avoider's heading) and returns the first where it can be, else -1. Actors with
# an avoider are moved only through this: without the mover's doit, Larry 2's
# airport agents chased him forever and never grabbed him.
func kDoAvoider(a: Array) -> int:
	var avoider = a[0]
	var times = SCIVM.s16(a[1]) if a.size() > 1 else 1
	if not vm.is_object(avoider):
		return 0xFFFF
	var client = vm.get_prop(avoider, _s.client)
	if not vm.is_object(client):
		return 0xFFFF
	var mover = vm.get_prop(client, _s.mover)
	if mover == 0 or not vm.is_object(mover):
		return 0xFFFF
	vm.invoke(mover, _s.doit)
	mover = vm.get_prop(client, _s.mover)
	if mover == 0 or not vm.is_object(mover) or not vm.is_object(avoider):
		return 0xFFFF
	var cx = _gp(client, "x")
	var cy = _gp(client, "y")
	var mx = _gp(mover, "x")
	var my = _gp(mover, "y")
	var heading = _gp(avoider, "heading")
	var result = 0xFFFF
	if vm.invoke(client, _s.isBlocked) == 0:
		if heading == -1:
			return 0xFFFF
		heading = -1
		var angle = SCIKernel.get_angle(cx, cy, mx, my)
		var looper = vm.get_prop(client, _s.looper)
		if looper and vm.is_object(looper):
			vm.invoke(looper, _s.doit, [angle, client])
		else:
			kDirLoop([client, angle])
	else:
		if heading == -1:
			heading = 45 if randi() & 1 else -45
		var ch = (_gp(client, "heading") / 45) * 45
		var xs = _gp(client, "xStep") * times
		var ys = _gp(client, "yStep") * times
		var nh = ch
		while true:
			var nx = cx
			var ny = cy
			if nh in [45, 90, 135]:
				nx += xs
			elif nh in [225, 270, 315]:
				nx -= xs
			if nh in [0, 45, 315]:
				ny -= ys
			elif nh in [135, 180, 225]:
				ny += ys
			_sp(client, "x", nx & 0xFFFF)
			_sp(client, "y", ny & 0xFFFF)
			if vm.invoke(client, _s.canBeHere) != 0:
				result = nh
				break
			nh += heading
			if nh >= 360:
				nh -= 360
			if nh < 0:
				nh += 360
			if nh == ch:
				_sp(client, "x", cx & 0xFFFF)
				_sp(client, "y", cy & 0xFFFF)
				break
	_sp(avoider, "heading", heading & 0xFFFF)
	return result

# SetJump(mover, dx, dy, gy): the starting xStep/yStep of a jump arc that
# lands dx, dy away under gravity gy (ScummVM kSetJump).
func kSetJump(a: Array) -> int:
	if a.size() < 4:
		return vm.acc
	var obj = a[0]
	var dx = SCIVM.s16(a[1])
	var dy = SCIVM.s16(a[2])
	var gy = maxi(SCIVM.s16(a[3]), 0)
	var negative = dx < 0
	dx = absi(dx)
	var c = 1
	if dx != 0:
		if dx + dy < 0:
			c = (2 * absi(dy)) / dx
		else:
			c = maxi(_tdiv(dx * 3 / 2 - dy, dx), 1)
	var tmp = c * dx + dy
	var vx = 0
	if tmp != 0 and dx != 0:
		var q = gy / (2.0 * tmp)
		vx = int(dx * sqrt(q)) if q > 0.0 else 0
	if negative:
		vx = -vx
	var vy = 0
	if dy < 0 and vx == 0:
		vy = int(sqrt(float(gy) * absi(2 * dy))) + 1
	else:
		vy = c * vx
	_sp(obj, "xStep", vx & 0xFFFF)
	_sp(obj, "yStep", -absi(vy) & 0xFFFF)
	return vm.acc

# --- kernel: the animation cast (GfxAnimate) -------------------------------------

func _list_objects(list: int) -> Array:
	var out = []
	var node = vm.rw(list) if list else 0
	while node:
		out.append(vm.rw(node + 6))
		node = vm.rw(node + 2)
	return out

## Unlink list entries that are no longer objects. Saves made before script
## unloading kept inherited classes (SQ3 after room 15) have such entries in the
## cast; the doit pass stopped at them, so actors after them never moved.
func _drop_dead_nodes(list: int) -> void:
	var node = vm.rw(list)
	var guard = 0
	while node and guard < 1000:
		guard += 1
		var succ = vm.rw(node + 2)
		var o = vm.rw(node + 6)
		# A clone whose class was unloaded under it (saves made before
		# SCIVM._inherited_from() counted clones) is dead too
		var orphan_clone = vm.is_object(o) and vm.rw(o + 4) & SCIVM.INFO_CLONE \
			and not (vm.is_object(vm.rw(o + 2)) and vm.objects[vm.rw(o + 2)].is_class)
		if orphan_clone:
			vm.dispose_clone(o)
		if orphan_clone or not vm.is_object(o):
			var pred = vm.rw(node)
			if pred:
				vm.ww(pred + 2, succ)
			else:
				vm.ww(list, succ)
			if succ:
				vm.ww(succ, pred)
			else:
				vm.ww(list + 2, pred)
			print("[SCI] Dropped a dead object $%04x from the cast" % o)
		node = succ

## Cast entries sorted by y, then z, then list order (makeSortedList)
func _sorted_cast(list: int) -> Array:
	var out = []
	var i = 0
	for o in _list_objects(list):
		out.append({"obj": o, "order": i, "view": vm.get_prop(o, _s.view),
			"loop": _gp(o, "loop"), "cel": _gp(o, "cel"), "x": _gp(o, "x"), "y": _gp(o, "y"),
			"z": _gp(o, "z") if _hp(o, "z") else 0, "priority": _gp(o, "priority"),
			"signal": vm.get_prop(o, _s.signal), "rect": [], "show": false,
			"palette": _gp(o, "palette") if _hp(o, "palette") else -1})
		i += 1
	out.sort_custom(func(p, q):
		if p.y != q.y:
			return p.y < q.y
		if p.z != q.z:
			return p.z < q.z
		return p.order < q.order)
	return out

func kAnimate(a: Array) -> int:
	animated = true
	var list = a[0] if a.size() > 0 else 0
	var cycle = a.size() > 1 and a[1] != 0
	var old_pnv = pic_not_valid
	if list == 0:
		if pic_not_valid:
			_animate_show_pic()
		return vm.acc
	_drop_dead_nodes(list)
	if cycle:
		# call doit on every object that isn't frozen
		var node = vm.rw(list)
		while node and not vm.halted:
			var o = vm.rw(node + 6)
			if not (vm.get_prop(o, _s.signal) & SIG_FROZEN):
				vm.invoke(o, _s.doit)
				if not vm.is_allocated(node):
					break
			node = vm.rw(node + 2)
		if vm.halted:
			return vm.acc
	var old_port = cur_port
	cur_port = pic_port
	var cast = _sorted_cast(list)
	# fill
	for e in cast:
		var loops = view_loops(e.view)
		if e.loop >= loops:
			e.loop = 0
			_sp(e.obj, "loop", 0)
		elif e.loop < 0:
			e.loop = loops - 1
		var cels = view_cels(e.view, e.loop)
		if e.cel >= cels:
			e.cel = 0
			_sp(e.obj, "cel", 0)
		elif e.cel < 0:
			e.cel = cels - 1
		e.rect = cel_rect(e.view, e.loop, e.cel, e.x, e.y, e.z)
		_set_ns_rect(e.obj, e.rect)
		if not (e.signal & SIG_FIXED_PRIORITY):
			e.priority = coord_to_priority(e.y)
			_sp(e.obj, "priority", e.priority)
		var sg = e.signal
		if sg & SIG_NO_UPDATE:
			if (sg & (SIG_FORCE_UPDATE | SIG_VIEW_UPDATED)) or (sg & SIG_HIDDEN and not (sg & SIG_REMOVE_VIEW)) \
					or (not (sg & SIG_HIDDEN) and sg & SIG_REMOVE_VIEW) or (sg & SIG_ALWAYS_UPDATE):
				old_pnv += 1
			e.signal &= ~SIG_STOP_UPDATE
		else:
			if sg & SIG_STOP_UPDATE or sg & SIG_ALWAYS_UPDATE:
				old_pnv += 1
			e.signal &= ~SIG_FORCE_UPDATE
	if old_pnv:
		_animate_update(cast)
	# draw the moving cels
	for e in cast:
		if not (e.signal & (SIG_NO_UPDATE | SIG_HIDDEN | SIG_ALWAYS_UPDATE)):
			_sp(e.obj, "underBits", bits_save(e.rect, MASK_ALL))
			draw_cel(e.view, e.loop, e.cel, e.rect, e.priority, e.get("palette", -1))
			e.show = true
			e.signal &= ~SIG_REMOVE_VIEW
	if old_pnv:
		_animate_show_pic()
	# show what changed
	for e in cast:
		if e.show or not (e.signal & (SIG_REMOVE_VIEW | SIG_NO_UPDATE)) \
				or (not (e.signal & SIG_REMOVE_VIEW) and (e.signal & SIG_NO_UPDATE) and old_pnv):
			var ls = [_gp(e.obj, "lsLeft"), _gp(e.obj, "lsTop"), _gp(e.obj, "lsRight"), _gp(e.obj, "lsBottom")]
			var both = ls
			if not _empty(_clip(ls, e.rect)):
				both = [mini(ls[0], e.rect[0]), mini(ls[1], e.rect[1]), maxi(ls[2], e.rect[2]), maxi(ls[3], e.rect[3])]
			else:
				bits_show(ls)
				both = e.rect
			_sp(e.obj, "lsLeft", e.rect[0])
			_sp(e.obj, "lsTop", e.rect[1])
			_sp(e.obj, "lsRight", e.rect[2])
			_sp(e.obj, "lsBottom", e.rect[3])
			bits_show(both)
			if e.signal & SIG_HIDDEN:
				e.signal |= SIG_REMOVE_VIEW
	# restore the background and delete
	for e in cast:
		_sp(e.obj, "signal", e.signal)
	for i in range(cast.size() - 1, -1, -1):
		var e = cast[i]
		var sg = vm.get_prop(e.obj, _s.signal)
		if (sg & (SIG_NO_UPDATE | SIG_REMOVE_VIEW)) == 0:
			bits_restore(vm.get_prop(e.obj, _s.underBits))
			_sp(e.obj, "underBits", 0)
		if sg & SIG_DISPOSE_ME:
			vm.invoke(e.obj, _s.delete)
	cur_port = old_port
	return vm.acc

## GfxAnimate::update: take down and redraw the cels that don't move
func _animate_update(cast: Array) -> void:
	for i in range(cast.size() - 1, -1, -1):
		var e = cast[i]
		if e.signal & SIG_NO_UPDATE:
			if not (e.signal & SIG_REMOVE_VIEW):
				var h = vm.get_prop(e.obj, _s.underBits)
				if pic_not_valid != 1:
					bits_restore(h)
					e.show = true
				else:
					bits_free(h)
				_sp(e.obj, "underBits", 0)
			e.signal &= ~SIG_FORCE_UPDATE
			if e.signal & SIG_VIEW_UPDATED:
				e.signal &= ~(SIG_VIEW_UPDATED | SIG_NO_UPDATE)
		elif e.signal & SIG_STOP_UPDATE:
			e.signal &= ~SIG_STOP_UPDATE
			e.signal |= SIG_NO_UPDATE
	for e in cast:
		if e.signal & SIG_ALWAYS_UPDATE:
			draw_cel(e.view, e.loop, e.cel, e.rect, e.priority, e.get("palette", -1))
			e.show = true
			e.signal &= ~(SIG_STOP_UPDATE | SIG_VIEW_UPDATED | SIG_NO_UPDATE | SIG_FORCE_UPDATE)
			if not (e.signal & SIG_IGNORE_ACTOR):
				_control_box(e.rect, e.priority)
	for e in cast:
		if e.signal & SIG_NO_UPDATE:
			if e.signal & SIG_HIDDEN:
				e.signal |= SIG_REMOVE_VIEW
			else:
				e.signal &= ~SIG_REMOVE_VIEW
				var mask = MASK_VISUAL | MASK_PRIORITY if e.signal & SIG_IGNORE_ACTOR else MASK_ALL
				_sp(e.obj, "underBits", bits_save(e.rect, mask))
	for e in cast:
		if e.signal & SIG_NO_UPDATE and not (e.signal & SIG_HIDDEN):
			draw_cel(e.view, e.loop, e.cel, e.rect, e.priority, e.get("palette", -1))
			e.show = true
			if not (e.signal & SIG_IGNORE_ACTOR):
				_control_box(e.rect, e.priority)

## Mark a still cel's base on the control screen (color 15) so actors can't walk through it
func _control_box(r: Array, priority: int, control := 15) -> void:
	var rr = r.duplicate()
	rr[1] = clampi(priority_to_coord(priority) - 1, r[1], r[3] - 1)
	fill_rect(rr, MASK_CONTROL, 0, 0, control)

func _animate_show_pic() -> void:
	bits_show_port(pic_port)
	pic_not_valid = 0

func bits_show_port(p: Dictionary) -> void:
	_show_screen(_to_screen(p.rect, p))

## AddToPic(list): draw cels into the picture for good
func kAddToPic(a: Array) -> int:
	var old_port = cur_port
	cur_port = pic_port
	if a.size() >= 7:
		# The 7th argument is the control color of the box under the cel, -1 for
		# none (ScummVM addToPicDrawView); a cast entry gets 15. Police Quest 2's
		# shooting range adds its doorway with control 12, the color that
		# opens the door; with 15 the way out of the booths was walled off.
		var e = {"view": a[0], "loop": SCIVM.s16(a[1]), "cel": SCIVM.s16(a[2]), "x": SCIVM.s16(a[3]),
			"y": SCIVM.s16(a[4]), "z": 0, "priority": SCIVM.s16(a[5]), "signal": 0 if SCIVM.s16(a[6]) != -1 else SIG_IGNORE_ACTOR,
			"control": SCIVM.s16(a[6])}
		_add_to_pic([e])
	elif a.size() > 0 and a[0]:
		_add_to_pic(_sorted_cast(a[0]))
	pic_not_valid = 1
	cur_port = old_port
	return vm.acc

func _add_to_pic(cast: Array) -> void:
	for e in cast:
		if e.priority == -1:
			e.priority = coord_to_priority(e.y)
		e.rect = cel_rect(e.view, e.loop, e.cel, e.x, e.y, e.z)
		draw_cel(e.view, e.loop, e.cel, e.rect, e.priority, e.get("palette", -1))
		if not (e.signal & SIG_IGNORE_ACTOR):
			_control_box(e.rect, e.priority, e.get("control", 15))

# --- output -----------------------------------------------------------------------

## The display as an RGB image with the given 16-color palette
func display_image(palette: Array) -> Image:
	var lut := PackedByteArray()
	for c in palette:
		lut.append_array(PackedByteArray([c.r8, c.g8, c.b8]))
	var rgb := PackedByteArray()
	rgb.resize(W * H * 3)
	display_mutex.lock()
	for i in W * H:
		var o = (display[i] & 0x0F) * 3
		rgb[i * 3] = lut[o]
		rgb[i * 3 + 1] = lut[o + 1]
		rgb[i * 3 + 2] = lut[o + 2]
	display_mutex.unlock()
	return Image.create_from_data(W, H, false, Image.FORMAT_RGB8, rgb)

