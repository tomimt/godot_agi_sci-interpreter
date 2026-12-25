class_name SCIVM
extends RefCounted
## SCI0 PMachine: runs a game's scripts. Follows ScummVM engines/sci/engine
## (vm.cpp, script.cpp, selector.cpp) for opcode and send semantics, but keeps
## SCI0's own memory model: one flat 64 KB heap with 16-bit addresses. Scripts
## are copied into it and relocated, and objects, locals, the stack, clones and
## lists all live there, so pointers, strings and pointer arithmetic behave as in
## the original. Numbers below TEXT_REF_LIMIT passed as text are text resource
## numbers (the heap starts above them).
##
## The VM is recursive: send/call/callb/calle run the callee to completion, and
## kernel functions call back into scripts with invoke(). Blocking kernel calls
## (Wait, GetEvent) are expected to block the thread the VM runs on.
##
## Objects: an object's address is its first property (-species-). Before it:
## obj-8 magic 0x1234, obj-6 locals offset, obj-4 function area offset (from
## obj), obj-2 property count N. Properties 0..3 are -species-, -super-, -info-,
## name; species and super are class numbers in the script and are replaced by
## class addresses on load. Class blocks follow the values with N property
## selector ids. The function area: u16 count before it, then count selector
## ids, a 0 word and count code offsets (script-relative).
##
## SCI01 games (Quest for Glory 2) split scripts, as Sierra's SCI01 interpreter
## did to save heap: the script image goes to a code area past the 64 KB heap
## (CODE_START up, `heap` grows as needed, _cfree/_csizes), and only its data
## blocks (objects, classes, strings, said specs, locals) are copied into the
## heap. `map` gives where each script offset went (_addr()). Nothing in 16-bit
## memory points at code, so code addresses are only in pc, method and export
## tables; lofsa/lofss turn their pc-relative result into the heap copy.

const STACK_BASE = 0x0400
const STACK_END = 0x1C00
const HEAP_START = 0x1C00
const HEAP_END = 0x10000
const TEXT_REF_LIMIT = 1000
const CODE_START = HEAP_END
const CODE_MAX = 0x1000000
## Script blocks copied into the heap when scripts are split
const DATA_BLOCKS = [1, 4, 5, 6, 9, 10]

const INFO_CLASS = 0x8000
const INFO_CLONE = 0x0001

const SEL_NONE = 0
const SEL_VAR = 1
const SEL_METHOD = 2

var res: SCIResources
var kernel # SCIKernel
var heap := PackedByteArray()

var selector_names := PackedStringArray()
var sel := {} # selector name -> id
var kernel_names := PackedStringArray()
var _kfuncs: Array = [] # Callable or null per kernel number
var _kmissing := {} # kernel numbers already reported as missing

var class_script := PackedInt32Array()
var class_addr := PackedInt32Array()
## nr -> {nr, base, size, locals, nlocals, exports: PackedInt32Array, objs: Array, running, dispose}
var scripts := {}
## object address -> {script, nvars, vars: {selector: index}, methods: {selector: code}, is_class}
var objects := {}

var acc := 0
var prev := 0
var rest := 0
var sp := STACK_BASE
var halted := false
## Set by the host to end the game for good (halted alone may be an abort)
var quit := false
## Restart and restore unwind the whole call stack (halted), then run_game
## starts again: restart from scratch with play, restore from pending_state
## with replay (as ScummVM's abortScriptProcessing)
const ABORT_NONE = 0
const ABORT_RESTART = 1
const ABORT_RESTORE = 2
var abort := ABORT_NONE
var pending_state = null
var game_object := 0
var globals := 0
var depth := 0
var instructions := 0
var trace := false

# heap allocator: free blocks [addr, size] sorted by address
var _free: Array = []
var _sizes := {}
# code area allocator (split scripts): free blocks [addr, size] and sizes
var _cfree: Array = [[CODE_START, CODE_MAX - CODE_START]]
var _csizes := {}
## Scripts are split into code and heap data (SCI01 interpreters)
var split_scripts := false

func _init(resources: SCIResources) -> void:
	res = resources
	heap.resize(HEAP_END)
	_free = [[HEAP_START, HEAP_END - HEAP_START]]
	selector_names = res.vocab_names(997)
	for i in selector_names.size():
		if not sel.has(selector_names[i]):
			sel[selector_names[i]] = i
	kernel_names = res.vocab_names(999)
	# Games call one past vocab 999's list: Joystick in ScummVM's SCI0 table
	if kernel_names.size() == 113:
		kernel_names.append("Joystick")
	# SCI01 lists (Quest for Glory 2) end at ATan; games call Lock, the next
	# name in ScummVM's table
	if kernel_names.size() > 0 and kernel_names[kernel_names.size() - 1] == "ATan":
		kernel_names.append("Lock")
	split_scripts = kernel_names.has("FileIO")
	var v996 = res.read_sci(SCIResources.TYPE_VOCAB, 996)
	var n = v996.size() / 4
	class_script.resize(n)
	class_addr.resize(n)
	for i in n:
		class_script[i] = v996.decode_u16(i * 4 + 2)
	print("[SCI] %d selectors, %d kernel functions, %d classes%s" % [selector_names.size(), kernel_names.size(), n,
		", split scripts" if split_scripts else ""])

## Bind kernel functions: the first object in `providers` with a method k<Name>
func set_kernel(k, providers: Array = []) -> void:
	kernel = k
	if providers.is_empty():
		providers = [k]
	_kfuncs = []
	for name in kernel_names:
		var m = "k" + name
		var f = null
		for p in providers:
			if p.has_method(m):
				f = Callable(p, m)
				break
		_kfuncs.append(f)

## Operand bytes of an instruction (opcode b) after its opcode byte
static func operand_size(b: int) -> int:
	var op = b >> 1
	var v = 1 if b & 1 else 2
	if op >= 0x40 or (op >= 0x17 and op <= 0x1A) or op == 0x1C or op == 0x1F or op == 0x28 or op == 0x2C or (op >= 0x31 and op <= 0x3A):
		return v
	if op == 0x20 or op == 0x21 or op == 0x22 or op == 0x2B:
		return v + 1
	if op == 0x25 or op == 0x2A:
		return 1
	if op == 0x23:
		return v * 2 + 1
	if op == 0x2D:
		return v * 2
	return 0

## The kernel calls in code from `addr` up to its first ret, as [name, arg bytes]
func scan_callks(addr: int) -> Array:
	var out = []
	var pc = addr
	var guard = 0
	while pc < heap.size() - 3 and guard < 4000:
		var b = heap[pc]
		if b >> 1 == 0x24:
			break
		if b >> 1 == 0x21:
			var k = heap[pc + 1] if b & 1 else heap.decode_u16(pc + 1)
			var nb = heap[pc + (2 if b & 1 else 3)]
			out.append([kernel_names[k] if k < kernel_names.size() else "?", nb])
		pc += 1 + operand_size(b)
		guard += 1
	return out

## The object or class with this name, or 0
func find_object(name: String) -> int:
	for o in objects:
		if obj_name(o) == name:
			return o
	return 0

## Code address of a method of a class/object, or 0
func method_address(obj: int, selector_name: String) -> int:
	var r = lookup(obj, sel.get(selector_name, -1))
	return r[1] if r[0] == SEL_METHOD else 0

func sel_name(s: int) -> String:
	return selector_names[s] if s >= 0 and s < selector_names.size() else "sel_%d" % s

# --- heap ---------------------------------------------------------------

func rw(a: int) -> int:
	return heap.decode_u16(a & 0xFFFF) if a < HEAP_END - 1 else 0

func ww(a: int, v: int) -> void:
	if a >= 0 and a < HEAP_END - 1:
		heap.encode_u16(a, v & 0xFFFF)

static func s16(v: int) -> int:
	return ((v & 0xFFFF) ^ 0x8000) - 0x8000

func alloc(size: int) -> int:
	var a = _take(_free, _sizes, size)
	if a == 0:
		printerr("[SCI] Out of heap memory (%d bytes asked)" % size)
		return 0
	for k in _sizes[a]:
		heap[a + k] = 0
	return a

func release(a: int) -> void:
	_give(_free, _sizes, a)

## Room in the code area for a split script's image; the heap array grows to hold it
func _alloc_code(size: int) -> int:
	var a = _take(_cfree, _csizes, size)
	if a == 0:
		printerr("[SCI] Out of code memory (%d bytes asked)" % size)
		return 0
	var end = a + _csizes[a]
	if end > heap.size():
		heap.resize((end + 0xFFFF) & ~0xFFFF)
	return a

static func _take(free: Array, sizes: Dictionary, size: int) -> int:
	size = maxi(2, (size + 1) & ~1)
	for i in free.size():
		var f = free[i]
		if f[1] >= size:
			var a: int = f[0]
			if f[1] == size:
				free.remove_at(i)
			else:
				f[0] += size
				f[1] -= size
			sizes[a] = size
			return a
	return 0

static func _give(free: Array, sizes: Dictionary, a: int) -> void:
	if not sizes.has(a):
		return
	var size = sizes[a]
	sizes.erase(a)
	var i = 0
	while i < free.size() and free[i][0] < a:
		i += 1
	free.insert(i, [a, size])
	# merge with the next and the previous block
	if i + 1 < free.size() and free[i][0] + free[i][1] == free[i + 1][0]:
		free[i][1] += free[i + 1][1]
		free.remove_at(i + 1)
	if i > 0 and free[i - 1][0] + free[i - 1][1] == free[i][0]:
		free[i - 1][1] += free[i][1]
		free.remove_at(i)

func is_allocated(a: int) -> bool:
	return _sizes.has(a)

func free_bytes() -> int:
	var t = 0
	for f in _free:
		t += f[1]
	return t

func largest_free() -> int:
	var t = 0
	for f in _free:
		t = maxi(t, f[1])
	return t

# --- strings --------------------------------------------------------------

## Bytes of the zero-terminated string at a heap address
func read_bytes(a: int) -> PackedByteArray:
	var e = a
	while e < HEAP_END and heap[e] != 0:
		e += 1
	return heap.slice(a, e)

func read_str(a: int) -> String:
	return read_bytes(a).get_string_from_ascii()

## A text argument: a heap string, or text resource `a`, string `index`
func text_arg(a: int, index: int) -> PackedByteArray:
	if a < TEXT_REF_LIMIT:
		var strs = res.text_strings(a)
		return strs[index] if index >= 0 and index < strs.size() else PackedByteArray()
	return read_bytes(a)

func write_bytes(a: int, b: PackedByteArray, terminate := true) -> void:
	for i in b.size():
		if a + i < HEAP_END:
			heap[a + i] = b[i]
	if terminate and a + b.size() < HEAP_END:
		heap[a + b.size()] = 0

## A permanent heap copy of a string (for kernel results like GetSaveDir)
func new_string(s: String) -> int:
	var b = s.to_ascii_buffer()
	var a = alloc(b.size() + 1)
	write_bytes(a, b)
	return a

# --- scripts and objects ------------------------------------------------

func class_address(n: int) -> int:
	if n < 0 or n >= class_addr.size():
		return 0
	if class_addr[n] == 0 and n < class_script.size() and class_script[n] >= 0:
		load_script(class_script[n])
	return class_addr[n]

func load_script(nr: int) -> Dictionary:
	if scripts.has(nr):
		scripts[nr].erase("orphan")
		return scripts[nr]
	var data = res.read_sci(SCIResources.TYPE_SCRIPT, nr)
	if data.is_empty():
		printerr("[SCI] Script %d not found" % nr)
		return {}
	var s = _place_script(nr, data)
	if s.is_empty():
		return s
	scripts[nr] = s
	var p = 0
	var reloc = -1
	var objs = []
	while p + 4 <= data.size():
		var t = data.decode_u16(p)
		if t == 0:
			break
		var bs = data.decode_u16(p + 2)
		if bs < 4:
			break
		match t:
			1, 6:
				objs.append(_addr(s, p + 12))
			7:
				var cnt = data.decode_u16(p + 4)
				for i in cnt:
					var off = data.decode_u16(p + 6 + i * 2) if p + 8 + i * 2 <= data.size() else 0
					s.exports.append(_addr(s, off) if off else 0)
			3:
				# synonyms: u16 pairs (word group, replacement group)
				s["synonyms"] = data.slice(p + 4, p + bs)
			8:
				reloc = p
			10:
				s.locals = _addr(s, p + 4)
				s.nlocals = (bs - 4) / 2
		p += bs
	if reloc >= 0:
		var cnt = data.decode_u16(reloc + 4)
		for i in cnt:
			var q = reloc + 6 + i * 2
			if q + 2 > data.size():
				break
			var off = data.decode_u16(q)
			if off + 2 <= data.size():
				var at = _addr(s, off)
				var to = _addr(s, rw(at)) if at < HEAP_END else HEAP_END
				if to >= HEAP_END:
					printerr("[SCI] Script %d: relocation at %04X isn't heap data" % [nr, off])
				else:
					ww(at, to)
	# register objects and classes first, so species lookups find them
	for o in objs:
		var nvars = rw(o - 2)
		var fa = o + rw(o - 4)
		var mc = rw(fa - 2)
		var methods = {}
		for i in mc:
			methods[rw(fa + i * 2)] = _addr(s, rw(fa + (mc + 1 + i) * 2))
		var is_class = rw(o + 4) & INFO_CLASS != 0
		var oi = {"script": nr, "nvars": nvars, "vars": {}, "methods": methods, "is_class": is_class}
		if is_class:
			for i in nvars:
				oi.vars[rw(o + nvars * 2 + i * 2)] = i
			var species = rw(o)
			# A script may define classes past vocab 996's table (SQ3's room 93:
			# ProgPri14 and others, 86-88, the programmers in the cubicles); the
			# table grows as in ScummVM's Script::initializeClasses.
			if species < 0xFFFF:
				if species >= class_addr.size():
					class_addr.resize(species + 1)
				for i in range(class_script.size(), class_addr.size()):
					class_script.append(-1)
				class_addr[species] = o
				if class_script[species] < 0:
					class_script[species] = nr
		objects[o] = oi
	s.objs = objs
	for o in objs:
		var species = rw(o)
		var sup = rw(o + 2)
		ww(o, class_address(species) if species != 0xFFFF else 0)
		ww(o + 2, class_address(sup) if sup != 0xFFFF else 0)
	for o in objs:
		var oi = objects[o]
		if not oi.is_class:
			var c = objects.get(rw(o + 2))
			if c != null:
				oi.vars = c.vars
			else:
				printerr("[SCI] Object %s in script %d has no class" % [obj_name(o), nr])
	return s

## Copy a script into memory: whole into the heap, or split (code area image,
## data blocks in the heap). The script dict with base (heap block), cbase
## (code block or the heap block) and map ([from, to, heap address] per range).
func _place_script(nr: int, data: PackedByteArray) -> Dictionary:
	var s = {"nr": nr, "base": 0, "cbase": 0, "map": [], "size": data.size(), "locals": 0, "nlocals": 0,
		"exports": PackedInt32Array(), "objs": [], "running": 0, "dispose": false}
	if not split_scripts:
		var base = alloc(data.size())
		if base == 0:
			printerr("[SCI] No room for script %d (%d bytes, %d free)" % [nr, data.size(), free_bytes()])
			return {}
		for i in data.size():
			heap[base + i] = data[i]
		s.base = base
		s.cbase = base
		s.map = [[0, data.size(), base]]
		return s
	var ranges = []
	var dsize = 0
	var p = 0
	while p + 4 <= data.size():
		var t = data.decode_u16(p)
		var bs = data.decode_u16(p + 2)
		if t == 0 or bs < 4:
			break
		bs = mini(bs, data.size() - p)
		if t in DATA_BLOCKS:
			ranges.append([p, p + bs, dsize])
			dsize += bs
		p += bs
	var cbase = _alloc_code(data.size())
	if cbase == 0:
		return {}
	var dbase = 0
	if dsize > 0:
		dbase = alloc(dsize)
		if dbase == 0:
			printerr("[SCI] No room for script %d (%d bytes of data, %d free)" % [nr, dsize, free_bytes()])
			_give(_cfree, _csizes, cbase)
			return {}
	for i in data.size():
		heap[cbase + i] = data[i]
	for r in ranges:
		r[2] += dbase
		for i in r[1] - r[0]:
			heap[r[2] + i] = data[r[0] + i]
	s.base = dbase
	s.cbase = cbase
	s.map = ranges
	return s

## Where offset `off` of script s is: its heap copy, or else the script image
func _addr(s: Dictionary, off: int) -> int:
	for r in s.map:
		if off >= r[0] and off < r[1]:
			return r[2] + off - r[0]
	return s.cbase + off

func unload_script(nr: int) -> void:
	var s = scripts.get(nr)
	if s == null or nr == 0:
		return
	if s.running > 0:
		s.dispose = true
		return
	# A script whose classes live objects of other scripts (or clones) still
	# inherit from stays until they are gone: ScummVM keeps such a script's
	# segment, and in Sierra's interpreter its freed memory still held the code.
	# SQ3's room 15 disposes script 988 (Extra) before its eyes, Extras, are
	# disposed; without this their dispose found no method and they stayed in
	# the cast, which later stopped Animate before the rat in room 6.
	if _inherited_from(s):
		s["orphan"] = true
		return
	_free_script(s)
	_free_orphans()

func _free_script(s: Dictionary) -> void:
	for o in s.objs:
		objects.erase(o)
		for i in class_addr.size():
			if class_addr[i] == o:
				class_addr[i] = 0
	scripts.erase(s.nr)
	release(s.base)
	var cb = s.get("cbase", 0)
	if cb >= CODE_START:
		_give(_cfree, _csizes, cb)

## Whether an object other than script s's own (a clone included) has one of s's classes as its class or superclass
func _inherited_from(s: Dictionary) -> bool:
	var mine = {}
	var own = {}
	for o in s.objs:
		own[o] = true
		if objects[o].is_class:
			mine[o] = true
	if mine.is_empty():
		return false
	# Clones count too, though their metadata names the class's script: LSL2's
	# newRoom disposes script 3 (Door, AutoDoor) before the cast, and the rooms'
	# AutoDoor clones then stayed on screen in later rooms.
	for o in objects:
		if not own.has(o) and (mine.has(rw(o + 2)) or mine.has(rw(o))):
			return true
	return false

## Unload the scripts kept only for objects that inherited from them, once those are gone
func _free_orphans() -> void:
	var again = true
	while again:
		again = false
		for nr in scripts.keys():
			var s = scripts[nr]
			if s.get("orphan", false) and s.running == 0 and not _inherited_from(s):
				_free_script(s)
				again = true

func script_export(nr: int, index: int) -> int:
	var s = load_script(nr)
	if s.is_empty() or index >= s.exports.size():
		return 0
	return s.exports[index]

func is_object(a: int) -> bool:
	return objects.has(a)

func obj_name(o: int) -> String:
	if not objects.has(o):
		return "$%04x" % o
	var n = rw(o + 6)
	return read_str(n) if n >= TEXT_REF_LIMIT else "obj_%04x" % o

## [kind, address, script] for a selector of an object: a property address or
## method code (searched up the -super- chain)
func lookup(obj: int, s: int) -> Array:
	var oi = objects.get(obj)
	if oi == null:
		return [SEL_NONE]
	var idx = oi.vars.get(s, -1)
	if idx >= 0:
		return [SEL_VAR, obj + idx * 2]
	var o = obj
	var guard = 0
	while oi != null and guard < 64:
		var m = oi.methods.get(s, -1)
		if m >= 0:
			return [SEL_METHOD, m, oi.script]
		o = rw(o + 2)
		oi = objects.get(o) if o else null
		guard += 1
	return [SEL_NONE]

func get_prop(obj: int, s: int) -> int:
	var oi = objects.get(obj)
	if oi == null:
		return 0
	var idx = oi.vars.get(s, -1)
	return rw(obj + idx * 2) if idx >= 0 else 0

func set_prop(obj: int, s: int, v: int) -> void:
	var oi = objects.get(obj)
	if oi == null:
		return
	var idx = oi.vars.get(s, -1)
	if idx >= 0:
		ww(obj + idx * 2, v)

func has_prop(obj: int, s: int) -> bool:
	var oi = objects.get(obj)
	return oi != null and oi.vars.has(s)

## Clone an object (ScummVM kClone): a heap copy of its header and properties,
## marked as a clone, species itself, super the original when that's a class
func clone(src: int) -> int:
	var oi = objects.get(src)
	if oi == null:
		return 0
	var n = oi.nvars
	var a = alloc(8 + n * 2)
	if a == 0:
		return 0
	for i in 8 + n * 2:
		heap[a + i] = heap[src - 8 + i]
	var o = a + 8
	ww(o + 4, (rw(o + 4) & ~INFO_CLASS) | INFO_CLONE)
	ww(o, o)
	if oi.is_class:
		ww(o + 2, src)
	objects[o] = {"script": oi.script, "nvars": n, "vars": oi.vars, "methods": oi.methods, "is_class": false}
	return o

func dispose_clone(o: int) -> void:
	if objects.has(o) and rw(o + 4) & INFO_CLONE:
		objects.erase(o)
		release(o - 8)
		_free_orphans()

# --- running ----------------------------------------------------------------

## Start the game: script 0's export 0 is the game object; send it play:
func run_game() -> void:
	if not _boot():
		return
	var start = "play"
	while true:
		sp = STACK_BASE
		depth = 0
		invoke(game_object, sel.get(start, -1))
		if quit or abort == ABORT_NONE:
			return
		var kind = abort
		abort = ABORT_NONE
		halted = false
		if kind == ABORT_RESTART:
			print("[SCI] Restarting")
			reset_memory()
			if kernel:
				kernel.reset_for_restart()
			if not _boot():
				return
			start = "play"
		else:
			print("[SCI] Restoring")
			load_state(pending_state.vm)
			if kernel:
				kernel.load_state(pending_state.kernel)
			pending_state = null
			start = "replay"

func _boot() -> bool:
	var s0 = load_script(0)
	if s0.is_empty():
		return false
	globals = s0.locals
	game_object = s0.exports[0] if s0.exports.size() > 0 else 0
	print("[SCI] Game object %s, %d globals" % [obj_name(game_object), s0.nlocals])
	return true

## Unwind to run_game and restart or restore there
func request_abort(kind: int) -> void:
	abort = kind
	halted = true

## An empty heap with no scripts loaded (for a restart)
func reset_memory() -> void:
	heap.resize(HEAP_END)
	heap.fill(0)
	_free = [[HEAP_START, HEAP_END - HEAP_START]]
	_sizes = {}
	_cfree = [[CODE_START, CODE_MAX - CODE_START]]
	_csizes = {}
	scripts = {}
	objects = {}
	class_addr.fill(0)
	acc = 0
	prev = 0
	rest = 0

## Everything a saved game needs from the VM: the heap and what describes it
func save_state() -> Dictionary:
	return {"heap": heap.duplicate(), "free": _free.duplicate(true), "sizes": _sizes.duplicate(),
		"cfree": _cfree.duplicate(true), "csizes": _csizes.duplicate(),
		"scripts": scripts.duplicate(true), "objects": objects.duplicate(true),
		"class_addr": class_addr.duplicate(), "game_object": game_object, "globals": globals}

func load_state(d: Dictionary) -> void:
	heap = d.heap
	_free = d.free
	_sizes = d.sizes
	_cfree = d.get("cfree", [[CODE_START, CODE_MAX - CODE_START]])
	_csizes = d.get("csizes", {})
	scripts = d.scripts
	objects = d.objects
	class_addr = d.class_addr
	game_object = d.game_object
	globals = d.globals
	for s in scripts.values():
		s.running = 0
		s.dispose = false
	acc = 0
	prev = 0
	rest = 0

## Send selector s with args to obj from native code; returns acc
func invoke(obj: int, s: int, args: Array = []) -> int:
	var block = sp
	ww(sp, s); sp += 2
	ww(sp, args.size()); sp += 2
	for a in args:
		ww(sp, a); sp += 2
	_send(obj, obj, block, 2 + args.size())
	sp = block
	return acc

func _send(lookup_obj: int, self_obj: int, block: int, nwords: int) -> void:
	var p = block
	var end = block + nwords * 2
	while p < end and not halted:
		var s = rw(p)
		var n = rw(p + 2)
		if p + 4 + n * 2 > end:
			printerr("[SCI] Send frame overrun: %s %s" % [obj_name(lookup_obj), sel_name(s)])
			return
		var r = lookup(lookup_obj, s)
		match r[0]:
			SEL_VAR:
				if n == 0:
					acc = rw(r[1])
				else:
					if trace:
						print("%s  %s %s: %d" % [" ".repeat(depth), obj_name(self_obj), sel_name(s), s16(rw(p + 4))])
					ww(r[1], rw(p + 4))
			SEL_METHOD:
				if trace:
					print("%s> %s %s:" % [" ".repeat(depth), obj_name(self_obj), sel_name(s)])
				var save = sp
				_execute(r[1], self_obj, p + 2, n, r[2])
				sp = save
			_:
				printerr("[SCI] Send to %s: no selector %s (%d)" % [obj_name(lookup_obj), sel_name(s), s])
		p += 4 + n * 2

func _call_kernel(k: int, argp: int, argc: int) -> int:
	var args = []
	for i in argc:
		args.append(rw(argp + i * 2))
	var f = _kfuncs[k] if k < _kfuncs.size() else null
	if f == null:
		if not _kmissing.has(k):
			_kmissing[k] = true
			printerr("[SCI] Kernel function %s (%d) isn't implemented" % [kernel_names[k] if k < kernel_names.size() else "?", k])
		return 0
	if trace:
		print("%s  k%s %s" % [" ".repeat(depth), kernel_names[k], args])
	return f.call(args)

func _execute(pc: int, obj: int, argp: int, argc: int, snr: int) -> void:
	var scr = scripts.get(snr)
	var locals = scr.locals if scr else 0
	if scr:
		scr.running += 1
	ww(argp, argc)
	var fp = sp
	depth += 1
	if sp > STACK_END - 0x80 or depth > 400:
		printerr("[SCI] Stack overflow (depth %d)" % depth)
		halted = true
	var v: int
	var n: int
	while not halted:
		var b = heap[pc]
		var op = b >> 1
		var by = b & 1
		pc += 1
		instructions += 1
		if op >= 0x40:
			# variable access: bits 0-1 type, 2 stack, 3 indexed, 4-5 load/store/inc/dec
			if by:
				n = heap[pc]; pc += 1
			else:
				n = heap.decode_u16(pc); pc += 2
			if op & 0x08:
				n += ((acc & 0xFFFF) ^ 0x8000) - 0x8000
			var vt = op & 3
			var base: int
			if vt == 0:
				base = globals
			elif vt == 1:
				base = locals
			elif vt == 2:
				base = fp
			else:
				base = argp
				if n > argc or n < 0:
					# a missing parameter reads as 0 and isn't written
					if op & 0x30 == 0x10:
						if op & 0x0C: # stores that take their value from the stack
							sp -= 2
							if not (op & 0x04):
								acc = heap.decode_u16(sp)
					elif op & 0x04:
						heap.encode_u16(sp, 0); sp += 2
					else:
						acc = 0
					continue
			var addr = base + n * 2
			var g = op & 0x30
			if g == 0:
				v = heap.decode_u16(addr)
				if op & 0x04:
					heap.encode_u16(sp, v); sp += 2
				else:
					acc = v
			elif g == 0x10:
				if op & 0x04:
					sp -= 2
					heap.encode_u16(addr, heap.decode_u16(sp))
				else:
					if op & 0x08:
						sp -= 2
						acc = heap.decode_u16(sp)
					heap.encode_u16(addr, acc)
			else:
				v = (heap.decode_u16(addr) + (1 if g == 0x20 else -1)) & 0xFFFF
				heap.encode_u16(addr, v)
				if op & 0x04:
					heap.encode_u16(sp, v); sp += 2
				else:
					acc = v
			continue
		if op < 0x17:
			if op < 0x0B:
				sp -= 2
				v = heap.decode_u16(sp)
				match op:
					0x00:
						sp += 2 # bnot takes no operand
						acc ^= 0xFFFF
					0x01: acc = (v + acc) & 0xFFFF
					0x02: acc = (v - acc) & 0xFFFF
					0x03: acc = (s16(v) * s16(acc)) & 0xFFFF
					0x04:
						var d = s16(acc)
						acc = (s16(v) / d) & 0xFFFF if d != 0 else 0
					0x05:
						var d = absi(s16(acc))
						if d == 0:
							acc = 0
						else:
							var r = s16(v) % d
							if r < 0:
								r += d
							acc = r & 0xFFFF
					0x06: acc = (v >> (acc & 0x1F)) & 0xFFFF
					0x07: acc = (v << (acc & 0x1F)) & 0xFFFF
					0x08: acc = (v ^ acc) & 0xFFFF
					0x09: acc = v & acc
					0x0A: acc = (v | acc) & 0xFFFF
			elif op == 0x0B:
				acc = (-acc) & 0xFFFF
			elif op == 0x0C:
				acc = 1 if acc == 0 else 0
			else:
				sp -= 2
				v = heap.decode_u16(sp)
				prev = acc
				match op:
					0x0D: acc = 1 if v == acc else 0
					0x0E: acc = 1 if v != acc else 0
					0x0F: acc = 1 if s16(v) > s16(acc) else 0
					0x10: acc = 1 if s16(v) >= s16(acc) else 0
					0x11: acc = 1 if s16(v) < s16(acc) else 0
					0x12: acc = 1 if s16(v) <= s16(acc) else 0
					0x13: acc = 1 if v > acc else 0
					0x14: acc = 1 if v >= acc else 0
					0x15: acc = 1 if v < acc else 0
					0x16: acc = 1 if v <= acc else 0
			continue
		# operand helpers: signed variable-size operand
		if op <= 0x1A or op == 0x1C or op == 0x39 or op == 0x3A:
			if op != 0x1B:
				if by:
					n = heap[pc]; pc += 1
					n = (n ^ 0x80) - 0x80
				else:
					n = heap.decode_s16(pc); pc += 2
		match op:
			0x17: if acc != 0: pc += n
			0x18: if acc == 0: pc += n
			0x19: pc += n
			0x1A: acc = n & 0xFFFF
			0x1B: heap.encode_u16(sp, acc); sp += 2
			0x1C: heap.encode_u16(sp, n & 0xFFFF); sp += 2
			0x1D: sp -= 2
			0x1E: heap.encode_u16(sp, heap.decode_u16(sp - 2)); sp += 2
			0x1F: # link
				n = _uvar(pc, by); pc += 1 if by else 2
				for i in n:
					heap.encode_u16(sp + i * 2, 0)
				sp += n * 2
			0x20: # call
				if by:
					n = (heap[pc] ^ 0x80) - 0x80; pc += 1
				else:
					n = heap.decode_s16(pc); pc += 2
				var nb = heap[pc]; pc += 1
				var call_base = sp - ((nb >> 1) + 1 + rest) * 2
				var a = heap.decode_u16(call_base) + rest
				rest = 0
				_execute(pc + n, obj, call_base, a, snr)
				sp = call_base
			0x21: # callk
				var k = _uvar(pc, by); pc += 1 if by else 2
				var nb = heap[pc]; pc += 1
				sp -= (nb >> 1) * 2 + 2 + rest * 2
				var a = heap.decode_u16(sp) + rest
				rest = 0
				acc = _call_kernel(k, sp + 2, a) & 0xFFFF
			0x22, 0x23: # callb, calle
				var scr_nr = 0
				if op == 0x23:
					scr_nr = _uvar(pc, by); pc += 1 if by else 2
				var e = _uvar(pc, by); pc += 1 if by else 2
				var nb = heap[pc]; pc += 1
				var top = sp
				sp -= ((nb >> 1) + rest + 1) * 2
				var a = heap.decode_u16(sp) + rest
				rest = 0
				var argbase = sp
				var target = script_export(scr_nr, e)
				if target == 0:
					printerr("[SCI] call to missing export %d of script %d" % [e, scr_nr])
				else:
					sp = top
					_execute(target, obj, argbase, a, scr_nr)
				sp = argbase
			0x24: # ret
				break
			0x25, 0x2A, 0x2B: # send, self, super
				var cls = 0
				if op == 0x2B:
					cls = _uvar(pc, by); pc += 1 if by else 2
				var nb = heap[pc]; pc += 1
				var nw = (nb >> 1) + rest
				var block = sp - nw * 2
				if rest:
					heap.encode_u16(block + 2, heap.decode_u16(block + 2) + rest)
				rest = 0
				if op == 0x25:
					_send(acc, acc, block, nw)
				elif op == 0x2A:
					_send(obj, obj, block, nw)
				else:
					_send(class_address(cls), obj, block, nw)
				sp = block
			0x28: # class
				n = _uvar(pc, by); pc += 1 if by else 2
				acc = class_address(n)
			0x2C: # &rest
				n = _uvar(pc, by); pc += 1 if by else 2
				rest = maxi(argc - n + 1, 0)
				for i in range(n, argc + 1):
					heap.encode_u16(sp, heap.decode_u16(argp + i * 2)); sp += 2
			0x2D: # lea
				var t = _uvar(pc, by); pc += 1 if by else 2
				var idx = _uvar(pc, by); pc += 1 if by else 2
				t >>= 1
				var vt = t & 3
				var base = globals if vt == 0 else (locals if vt == 1 else (fp if vt == 2 else argp))
				if t & 0x08:
					idx += s16(acc)
				acc = (base + idx * 2) & 0xFFFF
			0x2E: acc = obj
			0x30: heap.encode_u16(sp, prev); sp += 2
			0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38: # property access
				n = _uvar(pc, by); pc += 1 if by else 2
				var a = obj + n
				match op:
					0x31: acc = heap.decode_u16(a)
					0x32: heap.encode_u16(a, acc)
					0x33: heap.encode_u16(sp, heap.decode_u16(a)); sp += 2
					0x34:
						sp -= 2
						heap.encode_u16(a, heap.decode_u16(sp))
					0x35, 0x36, 0x37, 0x38:
						v = (heap.decode_u16(a) + (1 if op == 0x35 or op == 0x37 else -1)) & 0xFFFF
						heap.encode_u16(a, v)
						if op <= 0x36:
							acc = v
						else:
							heap.encode_u16(sp, v); sp += 2
			0x39, 0x3A: # lofsa, lofss: in a split script, the heap copy
				v = pc + n
				if v >= HEAP_END and scr:
					v = _addr(scr, v - scr.cbase)
				if op == 0x39:
					acc = v & 0xFFFF
				else:
					heap.encode_u16(sp, v & 0xFFFF); sp += 2
			0x3B: heap.encode_u16(sp, 0); sp += 2
			0x3C: heap.encode_u16(sp, 1); sp += 2
			0x3D: heap.encode_u16(sp, 2); sp += 2
			0x3E: heap.encode_u16(sp, obj); sp += 2
			_:
				printerr("[SCI] Bad opcode %02X at %04X (script %d)" % [b, pc - 1, snr])
				halted = true
	depth -= 1
	if scr:
		scr.running -= 1
		if scr.dispose and scr.running == 0:
			scr.dispose = false
			unload_script(snr)

func _uvar(pc: int, by: int) -> int:
	return heap[pc] if by else heap.decode_u16(pc)
