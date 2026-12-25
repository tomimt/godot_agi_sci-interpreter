class_name SCIKernel
extends RefCounted
## SCI0 kernel functions, called by SCIVM by the names in vocab 999: a method
## kName(args: Array) -> int per function (args unsigned 16-bit, the result goes
## to acc). Ported from ScummVM engines/sci/engine/k*.cpp. Functions without a
## method here are logged once by the VM and return 0.

var vm: SCIVM
var gfx: SCIGfx
var sound: SCISound
var text: SCIText
var parser: SCIParser
var menu: SCIMenu
var file: SCIFile
var path: SCIPath
## Called by Wait with the ticks asked for; returns when the frame is done
var wait_hook: Callable
var start_msec := 0
var last_wait := 0
var restarting := false
var _save_dir := 0

## With realtime, Wait sleeps the VM thread until its ticks have passed and an
## idle GetEvent loop sleeps a little (set by the host; headless runs leave it off)
var realtime := false
var _polls := 0
const THROTTLE_MSEC = 30 # shortest cycle that animated (ScummVM's speedThrottler)
var _throttle_last := 0

## Input from the host: events are {type, message, modifiers, x, y} in screen
## coordinates (320x200); mouse_x/y and modifiers are the current state
const EV_NONE = 0
const EV_MOUSE_DOWN = 1
const EV_MOUSE_UP = 2
const EV_KEY_DOWN = 4
const EV_DIRECTION = 64
var events: Array = []
var event_mutex := Mutex.new()
var mouse_x := 160
var mouse_y := 100
var modifiers := 0

## The mouse cursor the game asked for (SetCursor): resource number, -1 hidden.
## cursor_serial is bumped on changes; warp is a position to move the mouse to.
var cursor_id := -1
var cursor_serial := 0
var cursor_warp = null

## kMemorySegment's buffer: data a game keeps across a restart (not saved)
var memory_segment := PackedByteArray()
const MEMORY_SEGMENT_MAX = 256

func _init(machine: SCIVM) -> void:
	vm = machine
	start_msec = Time.get_ticks_msec()
	last_wait = start_msec
	gfx = SCIGfx.new(vm)
	sound = SCISound.new(vm)
	text = SCIText.new(vm, gfx)
	parser = SCIParser.new(vm)
	menu = SCIMenu.new(vm, self)
	file = SCIFile.new(vm, self)
	path = SCIPath.new(vm)
	vm.set_kernel(self, [self, gfx, sound, text, parser, menu, file, path])

# --- saved games and restarts --------------------------------------------------

## Kernel state a saved game needs besides the heap
func save_state() -> Dictionary:
	return {"gfx": gfx.save_state(), "sound": sound.save_state(), "menu": menu.save_state(),
		"synonyms": parser.synonyms.duplicate(true), "pronoun": parser.pronoun_ref,
		"cursor": cursor_id, "save_dir": _save_dir, "parser_ptr": parser._parser_ptr}

## After SCIVM.load_state: heap pointers kept here are used only if the
## restored heap has them allocated
func load_state(d: Dictionary) -> void:
	gfx.load_state(d.gfx)
	sound.load_state(d.sound)
	menu.load_state(d.menu)
	parser.synonyms = d.synonyms
	parser.pronoun_ref = d.pronoun
	parser.parser_valid = false
	parser.parser_event = 0
	_save_dir = d.save_dir if vm.is_allocated(d.save_dir) else 0
	parser._parser_ptr = d.parser_ptr if vm.is_allocated(d.parser_ptr) else 0
	cursor_id = d.cursor
	cursor_serial += 1

## Before the game starts again (SCIVM.reset_memory has emptied the heap)
func reset_for_restart() -> void:
	gfx.reset_ports()
	sound.reset()
	menu.reset()
	parser.synonyms = []
	parser.pronoun_ref = 0x1000
	parser.parser_valid = false
	parser.parser_event = 0
	parser._parser_ptr = 0
	_save_dir = 0
	restarting = true

func _s(v: int) -> int:
	return SCIVM.s16(v)

func ticks() -> int:
	return (Time.get_ticks_msec() - start_msec) * 60 / 1000

# --- resources and scripts ---------------------------------------------------

func kLoad(a: Array) -> int:
	return a[1] if a.size() > 1 else 0

func kUnLoad(_a: Array) -> int:
	return 0

func kLock(_a: Array) -> int:
	return 0

# --- SCI01 additions (ScummVM kmisc.cpp, klists.cpp, kgraphics.cpp) ------------

## Memory(op, ...): 1/2 allocate (size), 3 free, 4 copy (dest, src, size),
## 5 peek a word, 6 poke a word. Only peek returns something of its own.
func kMemory(a: Array) -> int:
	if a.is_empty():
		return vm.acc
	match a[0]:
		1, 2:
			var n = a[1] if a.size() > 1 else 0
			var p = vm.alloc(n + 2 + (n & 1))
			if p == 0:
				printerr("[SCI] Memory: allocating %d bytes failed" % n)
			return p
		3:
			if a.size() > 1:
				vm.release(a[1])
		4:
			if a.size() > 3:
				var dest = a[1]
				var src = a[2]
				var n = mini(a[3], SCIVM.HEAP_END - maxi(dest, src))
				if n > 0:
					var bytes = vm.heap.slice(src, src + n)
					for i in n:
						vm.heap[dest + i] = bytes[i]
		5:
			return vm.rw(a[1]) if a.size() > 1 else vm.acc
		6:
			if a.size() > 2:
				vm.ww(a[1], a[2])
	return vm.acc

## MemorySegment(op, address, size): 0 keeps up to 256 bytes (size 0: the
## string there), 1 copies them back; both return the address
func kMemorySegment(a: Array) -> int:
	if a.size() < 2:
		return vm.acc
	var addr = a[1]
	if a[0] == 0:
		var n = a[2] if a.size() > 2 else 0
		if n == 0:
			n = vm.read_bytes(addr).size() + 1
		n = mini(n, MEMORY_SEGMENT_MAX)
		memory_segment = vm.heap.slice(addr, mini(addr + n, SCIVM.HEAP_END))
	else:
		vm.write_bytes(addr, memory_segment, false)
	return addr

## Sort(source, dest, order): the source collection's elements, ordered by
## what `order doit: value` returns (ascending), go into dest's list as new
## nodes. An empty source leaves dest alone.
func kSort(a: Array) -> int:
	if a.size() < 3:
		return vm.acc
	var source = a[0]
	var dest = a[1]
	var order = a[2]
	var s_size = vm.sel.get("size", -1)
	var s_elements = vm.sel.get("elements", -1)
	var s_doit = vm.sel.get("doit", -1)
	if s_size < 0 or s_elements < 0 or s_doit < 0:
		return vm.acc
	var count = vm.get_prop(source, s_size)
	if count == 0:
		return vm.acc
	var items = []
	var node = vm.rw(vm.get_prop(source, s_elements)) if vm.get_prop(source, s_elements) else 0
	while node and items.size() < count:
		var value = vm.rw(node + 6)
		items.append({"key": vm.rw(node + 4), "value": value, "order": vm.invoke(order, s_doit, [value])})
		node = vm.rw(node + 2)
	items.sort_custom(func(x, y): return x.order < y.order)
	var out = vm.get_prop(dest, s_elements)
	if out == 0:
		out = kNewList([])
		vm.set_prop(dest, s_elements, out)
		vm.set_prop(dest, s_size, items.size())
	for it in items:
		kAddToEnd([out, kNewNode([it.value, it.key])])
	return vm.acc

## Palette: EGA games have no palettes to change (ScummVM ignores it below
## 64 colors)
func kPalette(_a: Array) -> int:
	return vm.acc

## CD audio and lip sync: floppy games have none
func kDoAudio(_a: Array) -> int:
	return 0

func kDoSync(_a: Array) -> int:
	return vm.acc

func kFlushResources(_a: Array) -> int:
	return 0

func kScriptID(a: Array) -> int:
	return vm.script_export(a[0], a[1] if a.size() > 1 else 0)

func kDisposeScript(a: Array) -> int:
	vm.unload_script(a[0])
	return vm.acc

func kClone(a: Array) -> int:
	return vm.clone(a[0])

func kDisposeClone(a: Array) -> int:
	vm.dispose_clone(a[0])
	return vm.acc

func kIsObject(a: Array) -> int:
	return 1 if vm.is_object(a[0]) else 0

func kRespondsTo(a: Array) -> int:
	return 1 if vm.lookup(a[0], a[1])[0] != SCIVM.SEL_NONE else 0

# --- lists: a list is {first, last}, a node {pred, succ, key, value} -------------

func kNewList(_a: Array) -> int:
	return vm.alloc(4)

func kDisposeList(a: Array) -> int:
	var l = a[0]
	if l == 0:
		return 0
	var n = vm.rw(l)
	while n:
		var next = vm.rw(n + 2)
		vm.release(n)
		n = next
	vm.release(l)
	return 0

func kNewNode(a: Array) -> int:
	var n = vm.alloc(8)
	vm.ww(n + 4, a[1] if a.size() > 1 else a[0])
	vm.ww(n + 6, a[0])
	return n

func kFirstNode(a: Array) -> int:
	return vm.rw(a[0]) if a[0] else 0

func kLastNode(a: Array) -> int:
	return vm.rw(a[0] + 2) if a[0] else 0

func kEmptyList(a: Array) -> int:
	return 1 if a[0] == 0 or vm.rw(a[0]) == 0 else 0

func kNextNode(a: Array) -> int:
	return vm.rw(a[0] + 2) if a[0] else 0

func kPrevNode(a: Array) -> int:
	return vm.rw(a[0]) if a[0] else 0

func kNodeValue(a: Array) -> int:
	return vm.rw(a[0] + 6) if a[0] else 0

func kAddToFront(a: Array) -> int:
	var l = a[0]
	var n = a[1]
	var first = vm.rw(l)
	vm.ww(n, 0)
	vm.ww(n + 2, first)
	if first:
		vm.ww(first, n)
	else:
		vm.ww(l + 2, n)
	vm.ww(l, n)
	return vm.acc

func kAddToEnd(a: Array) -> int:
	var l = a[0]
	var n = a[1]
	var last = vm.rw(l + 2)
	vm.ww(n, last)
	vm.ww(n + 2, 0)
	if last:
		vm.ww(last + 2, n)
	else:
		vm.ww(l, n)
	vm.ww(l + 2, n)
	return vm.acc

func kAddAfter(a: Array) -> int:
	var l = a[0]
	var after = a[1]
	var n = a[2]
	if after == 0:
		return kAddToFront([l, n])
	var next = vm.rw(after + 2)
	vm.ww(n, after)
	vm.ww(n + 2, next)
	vm.ww(after + 2, n)
	if next:
		vm.ww(next, n)
	else:
		vm.ww(l + 2, n)
	return vm.acc

func kFindKey(a: Array) -> int:
	if a[0] == 0:
		return 0
	var n = vm.rw(a[0])
	while n:
		if vm.rw(n + 4) == a[1]:
			return n
		n = vm.rw(n + 2)
	return 0

func kDeleteKey(a: Array) -> int:
	var l = a[0]
	var n = kFindKey(a)
	if n == 0:
		return 0
	var pred = vm.rw(n)
	var succ = vm.rw(n + 2)
	if pred:
		vm.ww(pred + 2, succ)
	else:
		vm.ww(l, succ)
	if succ:
		vm.ww(succ, pred)
	else:
		vm.ww(l + 2, pred)
	vm.release(n)
	return 1

# --- math -----------------------------------------------------------------------

func kRandom(a: Array) -> int:
	var lo = _s(a[0])
	var hi = _s(a[1]) if a.size() > 1 else lo
	if hi < lo:
		var t = lo; lo = hi; hi = t
	return randi_range(lo, hi) & 0xFFFF

func kAbs(a: Array) -> int:
	return absi(_s(a[0]))

func kSqrt(a: Array) -> int:
	return int(sqrt(absi(_s(a[0]))))

## ScummVM kGetAngle_SCI0: grads folded into "degrees"
func kGetAngle(a: Array) -> int:
	return get_angle(_s(a[0]), _s(a[1]), _s(a[2]), _s(a[3]))

static func get_angle(x1: int, y1: int, x2: int, y2: int) -> int:
	var xrel = x2 - x1
	var yrel = y1 - y2
	if y1 < y2:
		yrel = -yrel
	if x2 < x1:
		xrel = -xrel
	if xrel == 0 and yrel == 0:
		return 0
	var angle = 100 * xrel / (xrel + yrel)
	if y1 < y2:
		angle = 200 - angle
	if x2 < x1:
		angle = 400 - angle
	angle -= (angle + 9) / 10
	return angle

func kGetDistance(a: Array) -> int:
	var xd = _s(a[3]) if a.size() > 3 else 0
	var yd = _s(a[2]) if a.size() > 2 else 0
	var ang = _s(a[5]) if a.size() > 5 else 0
	var xrel = int((_s(a[1]) - xd) / cos(deg_to_rad(ang)))
	var yrel = _s(a[0]) - yd
	return int(sqrt(float(xrel * xrel + yrel * yrel))) & 0xFFFF

func kSinMult(a: Array) -> int:
	return int(_s(a[1]) * sin(deg_to_rad(_s(a[0])))) & 0xFFFF

func kCosMult(a: Array) -> int:
	return int(_s(a[1]) * cos(deg_to_rad(_s(a[0])))) & 0xFFFF

## Early SCI0 names (LSL2) of SinMult and CosMult, and the tangent pair
## (ScummVM kmath.cpp): angle in degrees, then the factor
func kTimesSin(a: Array) -> int:
	return kSinMult(a)

func kTimesCos(a: Array) -> int:
	return kCosMult(a)

func kTimesTan(a: Array) -> int:
	var p = _s(a[0]) - 90
	var scale = _s(a[1]) if a.size() > 1 else 1
	if p % 90 == 0:
		return 0
	return int(-tan(deg_to_rad(p)) * scale) & 0xFFFF

func kTimesCot(a: Array) -> int:
	var p = _s(a[0])
	var scale = _s(a[1]) if a.size() > 1 else 1
	if p % 90 == 0:
		return 0
	return int(tan(deg_to_rad(p)) * scale) & 0xFFFF

func kSinDiv(a: Array) -> int:
	var s = sin(deg_to_rad(_s(a[0])))
	return int(_s(a[1]) / s) & 0xFFFF if absf(s) > 0.0001 else 0

func kCosDiv(a: Array) -> int:
	var c = cos(deg_to_rad(_s(a[0])))
	return int(_s(a[1]) / c) & 0xFFFF if absf(c) > 0.0001 else 0

# --- time -------------------------------------------------------------------

## Wait until `ticks` ticks (1/60 s) since the last Wait; returns the ticks that
## actually passed
func kWait(a: Array) -> int:
	var want = a[0] if a.size() > 0 else 0
	_polls = 0
	if realtime:
		var target = last_wait + want * 1000 / 60
		while not vm.halted:
			var left = target - Time.get_ticks_msec()
			if left <= 0:
				break
			OS.delay_msec(mini(left, 10))
	elif wait_hook.is_valid():
		wait_hook.call(want)
	var now = Time.get_ticks_msec()
	var delta = (now - last_wait) * 60 / 1000
	last_wait = now
	return delta

func kGetTime(a: Array) -> int:
	if a.size() > 0 and a[0] == 1:
		var t = Time.get_time_dict_from_system()
		return (((t.hour % 12) << 12) | (t.minute << 6) | t.second) & 0xFFFF
	if a.size() > 0 and a[0] == 2:
		var d = Time.get_date_dict_from_system()
		return (((d.year - 1980) << 9) | (d.month << 5) | d.day) & 0xFFFF
	return ticks() & 0xFFFF

# --- input -----------------------------------------------------------------------

## From the host thread
func push_event(type: int, message: int, mods: int) -> void:
	event_mutex.lock()
	events.append({"type": type, "message": message, "modifiers": mods, "x": mouse_x, "y": mouse_y})
	if events.size() > 64:
		events.pop_front()
	event_mutex.unlock()

## For kernel loops that read input themselves (menus): the oldest queued
## event, or a null event at the mouse position
func take_event() -> Dictionary:
	event_mutex.lock()
	var ev = events.pop_front() if not events.is_empty() else null
	var mx = mouse_x
	var my = mouse_y
	event_mutex.unlock()
	if ev == null:
		return {"type": EV_NONE, "message": 0, "modifiers": modifiers, "x": mx, "y": my}
	return ev

## A pause in such a loop: sleeps the VM thread, or lets a headless run's hook act
func idle_sleep() -> void:
	if realtime:
		OS.delay_msec(10)
	elif wait_hook.is_valid():
		wait_hook.call(1)

## GetEvent(mask, event): the oldest queued event whose type is in mask, or a
## null event with the mouse position (ScummVM kGetEvent, SCI0)
func kGetEvent(a: Array) -> int:
	var mask = a[0]
	var obj = a[1]
	var ev = null
	# SCI0 has no sound polling of its own: the driver's cues arrive here (ScummVM)
	sound.update_cues()
	event_mutex.lock()
	for i in events.size():
		if events[i].type & mask:
			ev = events[i]
			events.remove_at(i)
			break
	var mx = mouse_x
	var my = mouse_y
	var mods = modifiers
	event_mutex.unlock()
	# A new event ends the last parsed one: Said no longer matches it (ScummVM
	# kGetEvent). Without this, any key after a typed command ran it again.
	parser.parser_event = 0
	if ev != null:
		mx = ev.x
		my = ev.y
		mods = ev.modifiers
	# DOS SCI got the modifiers from the BIOS shift status, which left 02h in AH
	mods = (mods & 0xFF) | 0x0200
	vm.set_prop(obj, vm.sel.x, mx)
	vm.set_prop(obj, vm.sel.y, my)
	vm.set_prop(obj, vm.sel.modifiers, mods)
	if ev != null:
		vm.set_prop(obj, vm.sel.type, ev.type)
		vm.set_prop(obj, vm.sel.message, ev.message)
		return 1
	vm.set_prop(obj, vm.sel.type, EV_NONE)
	vm.set_prop(obj, vm.sel.message, 0)
	# a script waiting for input polls without Wait: don't spin the CPU
	_polls += 1
	if realtime and _polls > 8:
		OS.delay_msec(5)
	return 0

const KEY_TO_DIR = {0x4700: 8, 0x4800: 1, 0x4900: 2, 0x4B00: 7, 0x4C00: 0, 0x4D00: 3, 0x4F00: 6, 0x5000: 5, 0x5100: 4}

## Turn an arrow key event into a direction event (1 = up, clockwise to 8)
func kMapKeyToDir(a: Array) -> int:
	var obj = a[0]
	if vm.get_prop(obj, vm.sel.type) != EV_KEY_DOWN:
		return vm.acc
	var msg = vm.get_prop(obj, vm.sel.message)
	if KEY_TO_DIR.has(msg):
		vm.set_prop(obj, vm.sel.type, EV_DIRECTION)
		vm.set_prop(obj, vm.sel.message, KEY_TO_DIR[msg])
		return 1
	return 0

## SetCursor(resource, show [, x, y])
func kSetCursor(a: Array) -> int:
	var id = SCIVM.s16(a[0]) if a.size() > 0 else -1
	if a.size() >= 4:
		mouse_x = clampi(SCIVM.s16(a[2]), 0, 319)
		mouse_y = clampi(SCIVM.s16(a[3]), 0, 199)
		cursor_warp = Vector2i(mouse_x, mouse_y)
	if a.size() >= 2 and SCIVM.s16(a[1]) == 0:
		id = -1
	if id != cursor_id:
		cursor_id = id
		cursor_serial += 1
	return vm.acc

# --- strings ------------------------------------------------------------------

func kStrLen(a: Array) -> int:
	return vm.read_bytes(a[0]).size()

func kStrEnd(a: Array) -> int:
	return a[0] + vm.read_bytes(a[0]).size()

func kStrCat(a: Array) -> int:
	var d = vm.read_bytes(a[0])
	vm.write_bytes(a[0] + d.size(), vm.read_bytes(a[1]))
	return a[0]

func kStrCmp(a: Array) -> int:
	var x = vm.read_bytes(a[0])
	var y = vm.read_bytes(a[1])
	var n = _s(a[2]) if a.size() > 2 else 0x7FFF
	var i = 0
	while i < n:
		var cx = x[i] if i < x.size() else 0
		var cy = y[i] if i < y.size() else 0
		if cx != cy:
			return (cx - cy) & 0xFFFF
		if cx == 0:
			break
		i += 1
	return 0

func kStrCpy(a: Array) -> int:
	var src = vm.read_bytes(a[1])
	if a.size() > 2:
		var n = _s(a[2])
		if n >= 0:
			# strncpy: pad with zeros, no terminator when the source is longer
			for i in n:
				vm.heap[a[0] + i] = src[i] if i < src.size() else 0
		else:
			for i in -n:
				vm.heap[a[0] + i] = vm.heap[a[1] + i]
		return a[0]
	vm.write_bytes(a[0], src)
	return a[0]

func kStrAt(a: Array) -> int:
	var addr = (a[0] + _s(a[1])) & 0xFFFF
	var old = vm.heap[addr]
	if a.size() > 2:
		vm.heap[addr] = a[2] & 0xFF
	return old

func kReadNumber(a: Array) -> int:
	var s = vm.read_str(a[0]).strip_edges()
	var neg = false
	var v = 0
	var i = 0
	if s.begins_with("-"):
		neg = true
		i = 1
	if i < s.length() and s[i] == "$":
		i += 1
		while i < s.length() and s[i].is_valid_hex_number():
			v = v * 16 + s[i].hex_to_int()
			i += 1
	else:
		while i < s.length() and s[i] >= "0" and s[i] <= "9":
			v = v * 10 + int(s[i])
			i += 1
	return (-v if neg else v) & 0xFFFF

func kGetFarText(a: Array) -> int:
	vm.write_bytes(a[2], vm.text_arg(a[0], a[1]))
	return a[2]

## Format(dest, fmt | textres index, args...): %d %u %x %c %s with an optional
## - (left), = (center) and field width
func kFormat(a: Array) -> int:
	var fmt: PackedByteArray
	var ai = 2
	if a[1] < SCIVM.TEXT_REF_LIMIT:
		fmt = vm.text_arg(a[1], a[2])
		ai = 3
	else:
		fmt = vm.read_bytes(a[1])
	var out := PackedByteArray()
	var i = 0
	while i < fmt.size():
		var c = fmt[i]
		i += 1
		if c != 37 or i >= fmt.size(): # '%'
			out.append(c)
			continue
		if fmt[i] == 37:
			out.append(37)
			i += 1
			continue
		var align = 0 # 0 right, 1 left, 2 center
		var width = 0
		while i < fmt.size():
			var f = fmt[i]
			if f == 45:
				align = 1
			elif f == 61:
				align = 2
			elif f >= 48 and f <= 57:
				width = width * 10 + f - 48
			else:
				break
			i += 1
		if i >= fmt.size():
			break
		var conv = char(fmt[i])
		i += 1
		var arg = a[ai] if ai < a.size() else 0
		ai += 1
		var piece := PackedByteArray()
		match conv:
			"d", "i": piece = str(_s(arg)).to_ascii_buffer()
			"u": piece = str(arg).to_ascii_buffer()
			"x", "X": piece = ("%x" % arg if conv == "x" else "%X" % arg).to_ascii_buffer()
			"c": piece = PackedByteArray([arg & 0xFF])
			"s":
				if arg < SCIVM.TEXT_REF_LIMIT:
					piece = vm.text_arg(arg, a[ai] if ai < a.size() else 0)
					ai += 1
				else:
					piece = vm.read_bytes(arg)
			_:
				piece = ("%" + conv).to_ascii_buffer()
		var pad = width - piece.size()
		if pad > 0:
			var sp := PackedByteArray()
			sp.resize(pad)
			sp.fill(32)
			if align == 1:
				piece.append_array(sp)
			elif align == 2:
				var l = sp.slice(0, pad / 2)
				l.append_array(piece)
				l.append_array(sp.slice(0, pad - pad / 2))
				piece = l
			else:
				sp.append_array(piece)
				piece = sp
		out.append_array(piece)
	vm.write_bytes(a[0], out)
	return a[0]

# --- system -----------------------------------------------------------------

func kGameIsRestarting(a: Array) -> int:
	var r = 1 if restarting else 0
	# Only an explicit 0 clears the flag (ScummVM kGameIsRestarting): LSL2
	# asks again in room 10 after a restart to skip the phone check.
	if a.size() > 0 and a[0] == 0:
		restarting = false
	# Games call this at the end of each cycle (Game::doit): as ScummVM, a
	# cycle that animated is stretched to THROTTLE_MSEC. Without it a game at
	# speed 0 ran hundreds of cycles a second, and Larry 3's speed test (room
	# 290, cycles in a second into global 123) asked for 99 workouts on each
	# gym machine instead of about 11. ScummVM throttles room 290 always.
	if realtime:
		if vm.rw(vm.globals + 22) == 290 and vm.obj_name(vm.game_object) == "LSL3":
			gfx.animated = true
		if gfx.animated:
			gfx.animated = false
			var left = _throttle_last + THROTTLE_MSEC - Time.get_ticks_msec()
			if left > 0 and not vm.halted:
				OS.delay_msec(left)
			_throttle_last = Time.get_ticks_msec()
	return r

func kHaveMouse(_a: Array) -> int:
	return 1

func kJoystick(_a: Array) -> int:
	return 0

func kMemoryInfo(_a: Array) -> int:
	return vm.largest_free()

func kStackUsage(_a: Array) -> int:
	return 0

func kSetDebug(_a: Array) -> int:
	return 0

func kCheckFreeSpace(_a: Array) -> int:
	return 1

func kValidPath(_a: Array) -> int:
	return 1

func kGetCWD(a: Array) -> int:
	vm.write_bytes(a[0], "C:\\".to_ascii_buffer())
	return a[0]

func kGetSaveDir(_a: Array) -> int:
	if _save_dir == 0:
		_save_dir = vm.new_string("C:\\")
	return _save_dir

func kDeviceInfo(a: Array) -> int:
	match a[0]:
		0: # current device of a path
			vm.write_bytes(a[2], "C:".to_ascii_buffer())
			return a[2]
		1: # current device
			vm.write_bytes(a[1], "C:".to_ascii_buffer())
			return a[1]
		2: # same device?
			return 1 if vm.read_str(a[1]) == vm.read_str(a[2]) else 0
		3: # removable?
			return 0
	return 0
