class_name AGIResources
extends RefCounted
## Loads the resources of an AGI v2 game directory: LOGDIR/PICDIR/VIEWDIR/SNDDIR,
## VOL.n files, WORDS.TOK and OBJECT. Formats follow the AGI specs and ScummVM
## (engines/agi/loader_v2.cpp, logic.cpp, view.cpp, words.cpp, objects.cpp).

const XOR_KEY = "Avis Durgan"

var game_dir := ""
var logic_dir: Array = [] # index -> Vector2i(vol, offset) or null
var pic_dir: Array = []
var view_dir: Array = []
var sound_dir: Array = []

var object_names: PackedStringArray = []
var object_rooms: PackedByteArray = []
var max_animated_objects := 16

## First letter -> Array of [word: String, id: int], in file order
var dictionary := {}

var _volumes := {} # vol number -> PackedByteArray
var _logic_cache := {}
var _view_cache := {}

func open(dir: String) -> bool:
	game_dir = dir
	logic_dir = _read_dir("LOGDIR")
	pic_dir = _read_dir("PICDIR")
	view_dir = _read_dir("VIEWDIR")
	sound_dir = _read_dir("SNDDIR")
	if logic_dir.is_empty():
		printerr("[AGI] LOGDIR not found in ", dir)
		return false
	_load_objects()
	_load_words()
	return true

func _read_file(file_name: String) -> PackedByteArray:
	var path = game_dir.path_join(file_name)
	if not FileAccess.file_exists(path):
		return PackedByteArray()
	return FileAccess.get_file_as_bytes(path)

func _read_dir(file_name: String) -> Array:
	var data = _read_file(file_name)
	var entries = []
	for i in range(data.size() / 3):
		var b1 = data[i * 3]
		var b2 = data[i * 3 + 1]
		var b3 = data[i * 3 + 2]
		var vol = b1 >> 4
		var off = ((b1 & 0x0F) << 16) | (b2 << 8) | b3
		if vol == 15 and off == 0xFFFFF:
			entries.append(null)
		else:
			entries.append(Vector2i(vol, off))
	return entries

func _volume(vol: int) -> PackedByteArray:
	if not _volumes.has(vol):
		_volumes[vol] = _read_file("VOL.%d" % vol)
	return _volumes[vol]

func _read_resource(dir: Array, nr: int) -> PackedByteArray:
	if nr < 0 or nr >= dir.size() or dir[nr] == null:
		return PackedByteArray()
	var entry: Vector2i = dir[nr]
	var vol = _volume(entry.x)
	var off = entry.y
	if off + 5 > vol.size() or vol[off] != 0x12 or vol[off + 1] != 0x34:
		printerr("[AGI] Bad resource header at VOL.%d:%X" % [entry.x, off])
		return PackedByteArray()
	var size = vol[off + 3] | (vol[off + 4] << 8)
	return vol.slice(off + 5, off + 5 + size)

func has_logic(nr: int) -> bool:
	return nr >= 0 and nr < logic_dir.size() and logic_dir[nr] != null

func has_view(nr: int) -> bool:
	return nr >= 0 and nr < view_dir.size() and view_dir[nr] != null

func has_picture(nr: int) -> bool:
	return nr >= 0 and nr < pic_dir.size() and pic_dir[nr] != null

func get_picture(nr: int) -> PackedByteArray:
	return _read_resource(pic_dir, nr)

func has_sound(nr: int) -> bool:
	return nr >= 0 and nr < sound_dir.size() and sound_dir[nr] != null

## Raw SOUND resource: 4 u16 channel offsets, then 5-byte notes per channel
func get_sound(nr: int) -> PackedByteArray:
	return _read_resource(sound_dir, nr)

## Returns {code: PackedByteArray, size: int, texts: PackedStringArray} or {} if missing.
## Bytecode runs from offset 2 up to (not including) size, as in ScummVM.
func get_logic(nr: int) -> Dictionary:
	if _logic_cache.has(nr):
		return _logic_cache[nr]
	var data = _read_resource(logic_dir, nr)
	if data.size() < 2:
		return {}
	var bytecode_size = data.decode_u16(0)
	var msg_pos = 2 + bytecode_size
	var texts := PackedStringArray()
	if msg_pos + 3 <= data.size():
		var count = data[msg_pos]
		var offsets_pos = msg_pos + 3
		var strings_pos = offsets_pos + count * 2
		# Messages are XOR-encrypted with the key, starting from the first string
		var key = XOR_KEY.to_ascii_buffer()
		for i in range(strings_pos, data.size()):
			data[i] ^= key[(i - strings_pos) % key.size()]
		for i in range(count):
			var rel = data.decode_u16(offsets_pos + i * 2)
			if rel == 0:
				texts.append("")
				continue
			var p = msg_pos + 1 + rel
			var end = p
			while end < data.size() and data[end] != 0:
				end += 1
			texts.append(_bytes_to_string(data.slice(p, end)))
	var logic = {"code": data, "size": msg_pos, "texts": texts}
	_logic_cache[nr] = logic
	return logic

## Returns {loops: [[cel, ...], ...], description: String} where each cel is
## {w, h, key, pix: PackedByteArray (w*h color indices, already mirrored)}.
func get_view(nr: int) -> Dictionary:
	if _view_cache.has(nr):
		return _view_cache[nr]
	var data = _read_resource(view_dir, nr)
	if data.size() < 5:
		return {}
	var loop_count = data[2]
	var desc_off = data.decode_u16(3)
	var description = ""
	if desc_off > 0 and desc_off < data.size():
		var end = desc_off
		while end < data.size() and data[end] != 0:
			end += 1
		description = _bytes_to_string(data.slice(desc_off, end))
	var loops = []
	for loop_nr in range(loop_count):
		var cels = []
		var loop_off = data.decode_u16(5 + loop_nr * 2)
		if loop_off >= data.size():
			loops.append(cels)
			continue
		var cel_count = data[loop_off]
		for cel_nr in range(cel_count):
			var cel_off = loop_off + data.decode_u16(loop_off + 1 + cel_nr * 2)
			if cel_off + 3 > data.size():
				break
			cels.append(_decode_cel(data, cel_off, loop_nr))
		loops.append(cels)
	var view = {"loops": loops, "description": description}
	_view_cache[nr] = view
	return view

func _decode_cel(data: PackedByteArray, off: int, loop_nr: int) -> Dictionary:
	var w = data[off]
	var h = data[off + 1]
	var flags = data[off + 2]
	var key = flags & 0x0F
	var mirrored = (flags & 0x80) != 0 and ((flags >> 4) & 0x07) != loop_nr
	var pix := PackedByteArray()
	pix.resize(w * h)
	pix.fill(key)
	var p = off + 3
	var row = 0
	var x = 0
	while row < h and p < data.size():
		var b = data[p]
		p += 1
		if b == 0:
			row += 1
			x = 0
			continue
		var color = b >> 4
		var run = b & 0x0F
		for i in range(run):
			if x < w:
				pix[row * w + (w - 1 - x if mirrored else x)] = color
			x += 1
	return {"w": w, "h": h, "key": key, "pix": pix}

func _load_objects() -> void:
	object_names = PackedStringArray()
	object_rooms = PackedByteArray()
	var data = _read_file("OBJECT")
	if data.size() < 3:
		return
	if data.decode_u16(0) > data.size():
		var key = XOR_KEY.to_ascii_buffer()
		for i in range(data.size()):
			data[i] ^= key[i % key.size()]
	max_animated_objects = data[2]
	var count = data.decode_u16(0) / 3
	for i in range(count):
		var so = 3 + i * 3
		if so + 2 >= data.size():
			break
		var name_off = data.decode_u16(so) + 3
		var end = name_off
		while end < data.size() and data[end] != 0:
			end += 1
		var name = _bytes_to_string(data.slice(name_off, end)) if name_off < data.size() else ""
		var room = data[so + 2]
		if name == "?" and room == 0xFF:
			room = 0
		object_names.append(name)
		object_rooms.append(room)

func _load_words() -> void:
	dictionary = {}
	var data = _read_file("WORDS.TOK")
	if data.size() < 52:
		return
	for letter in range(26):
		var offset = (data[letter * 2] << 8) | data[letter * 2 + 1]
		if offset == 0 or offset >= data.size():
			continue
		# Each entry: byte = chars copied from the previous word, then chars
		# XOR 0x7F (last one has bit 7 set), then u16 BE word id. Within a
		# letter's section only the first word has a copy count of 0.
		var p = offset
		var word := PackedByteArray()
		var first_entry = true
		while p < data.size():
			var k = data[p]
			p += 1
			if k > word.size() or (k == 0 and not first_entry):
				break
			first_entry = false
			word.resize(k)
			while p < data.size():
				var c = data[p]
				p += 1
				word.append((c ^ 0x7F) & 0x7F)
				if c & 0x80:
					break
			if p + 1 >= data.size():
				break
			var id = (data[p] << 8) | data[p + 1]
			p += 2
			var s = word.get_string_from_ascii()
			var first = s.substr(0, 1)
			if not dictionary.has(first):
				dictionary[first] = []
			dictionary[first].append([s, id])

static func _bytes_to_string(bytes: PackedByteArray) -> String:
	var s = ""
	for b in bytes:
		s += char(b)
	return s
