class_name SCIMenu
extends RefCounted
## The SCI0 menu bar: AddMenu, SetMenu, GetMenu, DrawMenuBar and MenuSelect.
## Ported from ScummVM engines/sci/graphics/menu.cpp and engine/kmenu.cpp.
##
## Items are dicts {menu, id, text, right, key, mod, enabled, tag, said,
## text_ptr, sep, w, rw}. MenuSelect checks an event against the shortcut keys
## and said specs; Esc (or a click on the bar) opens the menus, which then read
## events straight from the kernel's queue until an item is chosen.

const ATTR_SAID = 0x6d
const ATTR_TEXT = 0x6e
const ATTR_KEYPRESS = 0x6f
const ATTR_ENABLED = 0x70
const ATTR_TAG = 0x71

const MOD_CTRL = 4
const MOD_ALT = 8
const MOD_NON_STICKY = 0x0F

const KEY_ESC = 27
const KEY_ENTER = 13
const KEY_TAB = 9
const KEY_UP = 0x4800
const KEY_DOWN = 0x5000
const KEY_LEFT = 0x4B00
const KEY_RIGHT = 0x4D00
const KEY_F1 = 0x3B00

const EV_SAID = 0x80

const BAR_RECT = [0, 0, 320, 9]
const MENU_LINE = [0, 9, 320, 10]
const MENU_PORT_RECT = [0, 0, 320, 10]

var vm: SCIVM
var gfx: SCIGfx
var text: SCIText
var kernel

var menus: Array = [] # {id, text, w}
var items: Array = []
var _cur_menu := 1
var _cur_item := 1
var _menu_rect := [0, 0, 0, 0]
var _menu_save := 0
var _bar_save := 0
var _old_port = null

func _init(machine: SCIVM, k) -> void:
	vm = machine
	kernel = k
	gfx = k.gfx
	text = k.text

func reset() -> void:
	menus = []
	items = []
	_cur_menu = 1
	_cur_item = 1
	_menu_save = 0
	_bar_save = 0
	_old_port = null

func save_state() -> Dictionary:
	return {"menus": menus.duplicate(true), "items": items.duplicate(true)}

func load_state(d: Dictionary) -> void:
	reset()
	menus = d.menus
	items = d.items

func _bytes(a: int) -> PackedByteArray:
	return vm.text_arg(a, 0) if a else PackedByteArray()

static func _lower(c: int) -> int:
	return c + 32 if c >= 0x41 and c <= 0x5a else c

static func _upper(c: int) -> int:
	return c - 32 if c >= 0x61 and c <= 0x7a else c

static func _atoi(b: PackedByteArray, p: int) -> int:
	while p < b.size() and b[p] == 0x20:
		p += 1
	var n = 0
	while p < b.size() and b[p] >= 0x30 and b[p] <= 0x39:
		n = n * 10 + b[p] - 0x30
		p += 1
	return n

## AddMenu(title, content): a menu with ':'-separated items
func kAddMenu(a: Array) -> int:
	var title = _bytes(a[0])
	var content = _bytes(a[1])
	var size = content.size()
	menus.append({"id": menus.size() + 1, "text": title, "w": 0})
	var menu_id = menus.size()
	var cur = 0
	var count = 0
	while true:
		count += 1
		var it = {"menu": menu_id, "id": count, "text": PackedByteArray(), "right": PackedByteArray(),
			"key": 0, "mod": 0, "enabled": true, "tag": 0, "said": 0, "text_ptr": a[1] + cur,
			"sep": false, "w": 0, "rw": 0}
		var begin = cur
		var tag_pos = 0
		var right_pos = 0
		var ctrl_pos = 0
		var alt_pos = 0
		var func_pos = 0
		while cur < size and content[cur] != 0x3A: # ':'
			match content[cur]:
				0x3D: # '=' tag (a right-aligned "=" is a speed key, not a tag)
					if right_pos != cur - 1:
						tag_pos = cur
				0x60: # '`' right-aligned text
					right_pos = cur
				0x5E: # '^' Ctrl
					ctrl_pos = cur
				0x40: # '@' Alt
					alt_pos = cur
				0x23: # '#' function key, once the right-aligned part began
					if right_pos:
						func_pos = cur
			cur += 1
		var end = cur
		if ctrl_pos and ctrl_pos + 1 < size:
			content[ctrl_pos] = 0x03
			it.mod = MOD_CTRL
			it.key = _lower(content[ctrl_pos + 1])
			content[ctrl_pos + 1] = _upper(content[ctrl_pos + 1])
		if alt_pos and alt_pos + 1 < size:
			content[alt_pos] = 0x02
			it.mod = MOD_ALT
			it.key = _lower(content[alt_pos + 1])
			content[alt_pos + 1] = _upper(content[alt_pos + 1])
		if func_pos and func_pos + 1 < size:
			content[func_pos] = 0x46 # 'F'
			var d = content[func_pos + 1]
			if d >= 0x31 and d <= 0x39:
				it.key = KEY_F1 + ((d - 0x31) << 8)
			elif d == 0x30:
				it.key = KEY_F1 + (9 << 8)
		var text_end = end
		if right_pos:
			text_end = right_pos
		elif tag_pos:
			text_end = tag_pos
		var seps = 0
		var p = begin
		while p < text_end:
			var c = content[p]
			if c == 0x21 or c == 0x2D or c == 0x20: # '!' '-' ' '
				seps += 1
			elif c == 0x25 or c == 0x23: # '%' '#'
				seps += 2
				p += 1
			p += 1
		if seps == text_end - begin:
			it.sep = true
		else:
			it.text = content.slice(begin, text_end)
		if right_pos:
			var r_end = end
			if tag_pos and tag_pos >= right_pos + 1:
				r_end = tag_pos
			var r = content.slice(right_pos + 1, r_end)
			if r.size() > 0 and r[-1] == 0x20:
				r.resize(r.size() - 1)
			it.right = r
			var rs = r.get_string_from_ascii()
			if rs == "-" or rs == "+" or rs == "=":
				it.key = r[0]
			if it.key == KEY_F1 + (9 << 8):
				var f = rs.find("F0")
				if f >= 0:
					it.right = (rs.substr(0, f + 1) + "1" + rs.substr(f + 1)).to_ascii_buffer()
		if tag_pos:
			it.tag = _atoi(content, tag_pos + 1)
		items.append(it)
		cur = end + 1
		if cur >= size:
			break
	return vm.acc

func _find(menu_id: int, item_id: int):
	for it in items:
		if it.menu == menu_id and it.id == item_id:
			return it
	return null

## SetMenu(menu << 8 | item, attribute, value, ...)
func kSetMenu(a: Array) -> int:
	var it = _find(a[0] >> 8, a[0] & 0xFF)
	if it == null:
		return vm.acc
	var i = 1
	while i < a.size():
		var v = a[i + 1] if i + 1 < a.size() else 0
		match a[i]:
			ATTR_ENABLED:
				it.enabled = v != 0
			ATTR_SAID:
				it.said = v
			ATTR_TEXT:
				it.text = _bytes(v)
				it.text_ptr = v
			ATTR_KEYPRESS:
				it.key = _lower(v)
				it.mod = 0
			ATTR_TAG:
				it.tag = v
		i += 2
	return vm.acc

func kGetMenu(a: Array) -> int:
	var it = _find(a[0] >> 8, a[0] & 0xFF)
	if it == null or a.size() < 2:
		return 0
	match a[1]:
		ATTR_ENABLED:
			return 1 if it.enabled else 0
		ATTR_SAID:
			return it.said
		ATTR_TEXT:
			return it.text_ptr
		ATTR_KEYPRESS:
			return it.key
		ATTR_TAG:
			return it.tag
	return 0

## DrawMenuBar(show): the menu titles, or (0) a cleared bar
func kDrawMenuBar(a: Array) -> int:
	if a.size() > 0 and a[0] != 0:
		var old = gfx.cur_port
		gfx.cur_port = gfx.menu_port
		_calc_widths(false)
		_draw_bar()
		gfx.bits_show(BAR_RECT)
		gfx.cur_port = old
	else:
		text.draw_status(PackedByteArray(), 0, 0)
	return vm.acc

func _font() -> Dictionary:
	return text.font(0)

func _width(b: PackedByteArray) -> int:
	return text.text_width(b, 0, b.size(), _font())

func _calc_widths(with_items: bool) -> void:
	for m in menus:
		m.w = _width(m.text)
	if with_items:
		for it in items:
			it.w = _width(it.text)
			it.rw = _width(it.right)

func _draw_bar() -> void:
	var p = gfx.menu_port
	gfx.fill_rect(BAR_RECT, SCIGfx.MASK_VISUAL, 15, 0, 0)
	gfx.fill_rect(MENU_LINE, SCIGfx.MASK_VISUAL, 0, 0, 0)
	p.fg = 0
	p.curx = 8
	p.cury = 1
	for m in menus:
		text.draw_text(m.text, 0, m.text.size())

func _font_h() -> int:
	return gfx.menu_port.font_h

## MenuSelect(event [, pause sound]): the chosen item as menu << 8 | item, or 0
func kMenuSelect(a: Array) -> int:
	var ev = a[0]
	var type = vm.get_prop(ev, vm.sel.type)
	var chosen = null
	var force = false
	match type:
		SCIKernel.EV_KEY_DOWN:
			var key = vm.get_prop(ev, vm.sel.message)
			var mods = vm.get_prop(ev, vm.sel.modifiers)
			if (mods & MOD_NON_STICKY) == MOD_CTRL and key > 0 and key < 27:
				key += 96
			if key == KEY_ESC:
				chosen = _interactive_keyboard()
				force = true
			elif key != 0:
				for it in items:
					var k = key
					var m = mods
					if k == KEY_TAB:
						m = MOD_CTRL
						k = 0x69 # 'i'
					m &= 0xFF
					if it.key == k and it.mod == m and it.enabled:
						chosen = it
						break
		EV_SAID:
			var parser = kernel.parser
			for it in items:
				if it.said and it.enabled and parser.said(it.said) != SCIParser.SAID_NO_MATCH:
					chosen = it
					break
		SCIKernel.EV_MOUSE_DOWN:
			if SCIVM.s16(vm.get_prop(ev, vm.sel.y)) < 10:
				chosen = _interactive_mouse()
				force = true
	_close()
	if chosen != null or force:
		vm.set_prop(ev, vm.sel.get("claimed", -1), 1)
	if chosen != null:
		return (chosen.menu << 8) | chosen.id
	return 0

func _close() -> void:
	if _menu_save:
		gfx.bits_restore(_menu_save)
		gfx.bits_show([_menu_rect[0], _menu_rect[1], _menu_rect[2], _menu_rect[1] + 1])
		gfx.bits_show(_menu_rect)
		_menu_save = 0
	if _bar_save:
		gfx.bits_restore(_bar_save)
		gfx.bits_show(MENU_PORT_RECT)
		_bar_save = 0
	if _old_port != null:
		gfx.cur_port = _old_port
		_old_port = null

func _get_item(menu_id: int, item_id: int, menu_changed: bool):
	if menu_id > menus.size():
		menu_id = 1
	if menu_id <= 0:
		menu_id = menus.size()
	var first = null
	var last = null
	for it in items:
		if it.menu == menu_id:
			if it.id == item_id:
				return it
			if first == null:
				first = it
			if last == null or it.id > last.id:
				last = it
	if item_id <= 0 or menu_changed:
		return last
	return first

func _draw_menu(old_id: int, new_id: int) -> void:
	if _menu_save:
		gfx.bits_restore(_menu_save)
		gfx.bits_show([_menu_rect[0], _menu_rect[1], _menu_rect[2], _menu_rect[1] + 1])
		gfx.bits_show(_menu_rect)
		_menu_save = 0
	if new_id == 0:
		# the pointer left the titles: only the old title goes back to normal
		var x = 7
		var n = 0
		for m in menus:
			n += 1
			if n == old_id:
				text.invert_rect([x + 1, BAR_RECT[1], x + m.w + 1, BAR_RECT[3]])
			x += m.w
		gfx.bits_show(BAR_RECT)
		_menu_rect = [0, 0, 0, 0]
		return
	var mr = [0, BAR_RECT[3], 0, 0]
	var tr = [7, BAR_RECT[1], 7, BAR_RECT[3]]
	var nr = 0
	for m in menus:
		nr += 1
		tr[0] = tr[2]
		tr[2] += m.w
		if nr == new_id:
			mr[0] = tr[0]
		if nr == new_id or nr == old_id:
			text.invert_rect([tr[0] + 1, tr[1], tr[2] + 1, tr[3]])
	gfx.bits_show(BAR_RECT)
	mr[3] = mr[1] + 2
	var max_w = 0
	var max_rw = 0
	for it in items:
		if it.menu == new_id:
			mr[3] += _font_h()
			max_w = maxi(max_w, it.w)
			max_rw = maxi(max_rw, it.rw)
	mr[2] = mr[0] + 16 + 4 + 2 + max_w + max_rw
	if max_rw == 0:
		mr[2] -= 5
	if mr[2] > SCIGfx.W:
		var d = mr[2] - SCIGfx.W
		mr[0] -= d
		mr[2] -= d
	_menu_save = gfx.bits_save(mr, SCIGfx.MASK_VISUAL)
	gfx.fill_rect(mr, SCIGfx.MASK_VISUAL, 0, 0, 0)
	mr = [mr[0] + 1, mr[1], mr[2] - 1, mr[3] - 1]
	gfx.fill_rect(mr, SCIGfx.MASK_VISUAL, 15, 0, 0)
	mr[0] += 8
	var top = mr[1] + 1
	var p = gfx.menu_port
	for it in items:
		if it.menu != new_id:
			continue
		if not it.sep:
			p.greyed = not it.enabled
			p.curx = mr[0]
			p.cury = top
			text.draw_text(it.text, 0, it.text.size())
			p.curx = mr[2] - it.rw - 5
			p.cury = top
			text.draw_text(it.right, 0, it.right.size())
		else:
			var y = top + (_font_h() >> 1) - 1
			var x = mr[0] - 7
			while x < mr[2] - 1:
				if x >= 0 and x < SCIGfx.W and y >= 0 and y < SCIGfx.H:
					gfx.vis[y * SCIGfx.W + x] = 0
				x += 2
		top += _font_h()
	p.greyed = false
	gfx.fill_rect(MENU_LINE, SCIGfx.MASK_VISUAL, 0, 0, 0)
	mr[0] -= 9
	mr[2] += 1
	mr[3] += 1
	_menu_rect = mr
	gfx.bits_show(_menu_rect)

func _invert_item(item_id: int) -> void:
	if item_id <= 0:
		return
	var r = _menu_rect.duplicate()
	r[1] += (item_id - 1) * _font_h() + 1
	r[3] = r[1] + _font_h()
	r[0] += 1
	r[2] -= 1
	text.invert_rect(r)
	gfx.bits_show(r)

func _start() -> void:
	_old_port = gfx.cur_port
	gfx.cur_port = gfx.menu_port
	text._set_font(gfx.menu_port, 0)
	_calc_widths(true)
	_bar_save = gfx.bits_save(MENU_PORT_RECT, SCIGfx.MASK_VISUAL)
	gfx.menu_port.fg = 0
	gfx.menu_port.bg = 15
	_draw_bar()

func _menu_at(x: int) -> int:
	var cx = 8
	for m in menus:
		if x >= cx and x < cx + m.w:
			return m.id
		cx += m.w
	return 0

func _item_at(x: int, y: int, menu_id: int) -> int:
	if menu_id == 0 or x < _menu_rect[0] or x >= _menu_rect[2]:
		return 0
	var cy = 10
	var found = 0
	for it in items:
		if it.menu == menu_id:
			cy += _font_h()
			if found == 0 and cy > y:
				found = it.id
	return found

func _interactive_keyboard():
	if items.is_empty():
		return null
	var cur = _find(_cur_menu, _cur_item)
	if cur == null:
		cur = items[0]
	var new_menu = cur.menu
	var new_id = cur.id
	_start()
	_draw_menu(0, cur.menu)
	_invert_item(cur.id)
	gfx.bits_show(MENU_PORT_RECT)
	gfx.bits_show(_menu_rect)
	while not vm.halted:
		var e = kernel.take_event()
		match e.type:
			SCIKernel.EV_KEY_DOWN:
				var key = e.message
				var next = cur
				var guard = 0
				while true:
					match key:
						KEY_ESC:
							_cur_menu = cur.menu
							_cur_item = cur.id
							return null
						KEY_ENTER:
							if cur.enabled:
								_cur_menu = cur.menu
								_cur_item = cur.id
								return cur
						KEY_LEFT:
							new_menu -= 1
							new_id = 1
						KEY_RIGHT:
							new_menu += 1
							new_id = 1
						KEY_UP:
							new_id -= 1
						KEY_DOWN:
							new_id += 1
					if new_menu != cur.menu or new_id != cur.id:
						next = _get_item(new_menu, new_id, new_menu != cur.menu)
						new_menu = next.menu
						new_id = next.id
						if key == KEY_LEFT or key == KEY_RIGHT:
							key = KEY_DOWN # skip separators downwards
					guard += 1
					if not next.sep or guard > 64:
						break
				if new_menu != cur.menu or new_id != cur.id:
					if new_menu != cur.menu:
						_draw_menu(cur.menu, new_menu)
					else:
						_invert_item(cur.id)
					_invert_item(new_id)
					cur = next
			SCIKernel.EV_MOUSE_DOWN:
				if e.y < 10:
					var m = _menu_at(e.x)
					if m:
						var next = _get_item(m, 1, m != cur.menu)
						if m != cur.menu:
							_draw_menu(cur.menu, m)
						else:
							_invert_item(cur.id)
						_invert_item(next.id)
						cur = next
						new_menu = cur.menu
						new_id = cur.id
				else:
					var i = _item_at(e.x, e.y, new_menu)
					if i:
						var it = _get_item(new_menu, i, false)
						if it.enabled and not it.sep:
							_cur_menu = it.menu
							_cur_item = it.id
							return it
			_:
				kernel.idle_sleep()
	return null

func _interactive_mouse():
	var cur_menu = 0
	var cur_id = 0
	var new_menu = 0
	var new_id = 0
	var cur = null
	var first = true
	_start()
	gfx.bits_show(MENU_PORT_RECT)
	while not vm.halted:
		var e = kernel.take_event()
		if e.type == SCIKernel.EV_MOUSE_UP:
			if cur_menu == 0 or cur_id == 0 or cur == null:
				return null
			if not cur.enabled or cur.sep:
				return null
			return cur
		if e.type == SCIKernel.EV_NONE:
			kernel.idle_sleep()
		if e.y < 10:
			new_menu = _menu_at(e.x)
			new_id = 0
		else:
			new_id = _item_at(e.x, e.y, new_menu)
			cur = _get_item(cur_menu, new_id, false) if cur_menu else null
		if new_id != cur_id:
			_invert_item(cur_id)
			_invert_item(new_id)
			cur_id = new_id
		if new_menu != cur_menu:
			_draw_menu(cur_menu, new_menu)
			if first:
				gfx.bits_show(BAR_RECT)
				first = false
			cur_menu = new_menu
	return null
