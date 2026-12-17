class_name AGIResources
extends RefCounted
## Loads the resources of an AGI v2 game directory: LOGDIR/PICDIR/VIEWDIR/SNDDIR,
## VOL.n files, WORDS.TOK and OBJECT. Formats follow the AGI specs and ScummVM
## (engines/agi/loader_v2.cpp, logic.cpp, view.cpp, words.cpp, objects.cpp).

const XOR_KEY = "Avis Durgan"

var game_dir := ""
## "agi", or "sci" for SCIResources
var engine := "agi"
## Size of a picture in game pixels, and how wide a pixel is shown (AGI: 2:1)
var pic_size := Vector2i(160, 168)
var pixel_aspect := 2.0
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

## AGI version: 2, or 3 for games with one combined directory file (DOS
## <prefix>DIR, Amiga "dirs") and <prefix>VOL.n volumes holding compressed
## resources (Manhunter, Gold Rush, ...)
var version := 2
## v3 file name prefix ("MH" for MHDIR / MHVOL.0), empty for v2 and Amiga
var v3_prefix := ""
## v3 directory file name ("MHDIR" or "dirs")
var v3_dir_file := ""
## Game files read from Amiga .adf images (lowercase name -> bytes); empty
## when the files are read from the folder itself
var _files := {}

func open(dir: String) -> bool:
	game_dir = dir
	_volumes = {}
	_hr_paths = null
	_hr_images = {}
	_hr_views = {}
	_logic_cache = {}
	_view_cache = {}
	_files = {}
	var names: PackedStringArray
	if not AmigaDisk.find_images(dir).is_empty():
		_files = AmigaDisk.load_files(dir)
		names = PackedStringArray(_files.keys())
	else:
		var da = DirAccess.open(dir)
		names = da.get_files() if da else PackedStringArray()
	v3_dir_file = find_v3_dir(names)
	v3_prefix = ""
	if v3_dir_file != "":
		version = 3
		if v3_dir_file.to_upper() != "DIRS":
			v3_prefix = v3_dir_file.substr(0, v3_dir_file.length() - 3)
		# Header: four u16 offsets to the logic, picture, view and sound directories
		var data = _read_file(v3_dir_file)
		if data.size() < 8:
			printerr("[AGI] %s is too short" % v3_dir_file)
			return false
		var offs = []
		for i in range(4):
			offs.append(data.decode_u16(i * 2))
		offs.append(data.size())
		var dirs = []
		for i in range(4):
			var start = mini(offs[i], data.size())
			# Sections are in file order, so a section ends where the next one starts
			var end = data.size()
			for o in offs:
				if o > start and o < end:
					end = o
			dirs.append(_parse_dir(data.slice(start, end)))
		logic_dir = dirs[0]
		pic_dir = dirs[1]
		view_dir = dirs[2]
		sound_dir = dirs[3]
	else:
		version = 2
		logic_dir = _read_dir("LOGDIR")
		pic_dir = _read_dir("PICDIR")
		view_dir = _read_dir("VIEWDIR")
		sound_dir = _read_dir("SNDDIR")
	if logic_dir.is_empty():
		printerr("[AGI] LOGDIR not found in ", dir)
		return false
	print("[AGI] v%d game%s: %d logics, %d pictures, %d views, %d sounds" % [version,
		" (" + v3_dir_file + (", from .adf images" if not _files.is_empty() else "") + ")" if version == 3 else "",
		logic_dir.size(), pic_dir.size(), view_dir.size(), sound_dir.size()])
	_load_objects()
	_load_words()
	return true

## The directory file of a v3 game among the file names: "MHDIR" (DOS, comes
## with MHVOL.0) or "dirs" (Amiga, with vol.0); "" if there is none.
static func find_v3_dir(names: PackedStringArray) -> String:
	var upper := {}
	for f in names:
		upper[f.to_upper()] = true
	for f in names:
		var up = f.to_upper()
		if up == "DIRS" and upper.has("VOL.0"):
			return f
		if up.ends_with("DIR") and up.length() > 3 and not up in ["LOGDIR", "PICDIR", "VIEWDIR", "SNDDIR"]:
			if upper.has(up.substr(0, up.length() - 3) + "VOL.0"):
				return f
	return ""

## True if dir holds an AGI game: v2 LOGDIR, a v3 directory file, or Amiga
## .adf disk images
static func is_game_dir(dir: String) -> bool:
	if FileAccess.file_exists(dir.path_join("LOGDIR")) or not AmigaDisk.find_images(dir).is_empty():
		return true
	var da = DirAccess.open(dir)
	return da != null and find_v3_dir(da.get_files()) != ""

func _read_file(file_name: String) -> PackedByteArray:
	if not _files.is_empty():
		return _files.get(file_name.to_lower(), PackedByteArray())
	var path = game_dir.path_join(file_name)
	if not FileAccess.file_exists(path):
		return PackedByteArray()
	return FileAccess.get_file_as_bytes(path)

func _read_dir(file_name: String) -> Array:
	return _parse_dir(_read_file(file_name))

func _parse_dir(data: PackedByteArray) -> Array:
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
		_volumes[vol] = _read_file("%sVOL.%d" % [v3_prefix, vol])
	return _volumes[vol]

## Set by _read_resource: the last resource was LZW-compressed (v3). Such
## logics keep their messages unencrypted.
var _last_lzw := false

func _read_resource(dir: Array, nr: int) -> PackedByteArray:
	_last_lzw = false
	if nr < 0 or nr >= dir.size() or dir[nr] == null:
		return PackedByteArray()
	var entry: Vector2i = dir[nr]
	var vol = _volume(entry.x)
	var off = entry.y
	var header = 7 if version == 3 else 5
	if off + header > vol.size() or vol[off] != 0x12 or vol[off + 1] != 0x34:
		printerr("[AGI] Bad resource header at %sVOL.%d:%X" % [v3_prefix, entry.x, off])
		return PackedByteArray()
	var size = vol[off + 3] | (vol[off + 4] << 8)
	if version == 2:
		return vol.slice(off + 5, off + 5 + size)
	# v3 header: 12 34, vol (bit 7 = picture packing), u16 size, u16 packed size
	var packed_size = vol[off + 5] | (vol[off + 6] << 8)
	var packed = vol.slice(off + 7, off + 7 + packed_size)
	if vol[off + 2] & 0x80:
		return unpack_v3_picture(packed)
	if size == packed_size:
		return packed
	_last_lzw = true
	return lzw_expand(packed, size)

## v3 picture packing (ScummVM PictureMgr::convertV3Pic): the color byte after
## F0/F2 is stored as one nibble, which shifts the stream after it by half a byte.
static func unpack_v3_picture(data: PackedByteArray) -> PackedByteArray:
	var out := PackedByteArray()
	var mode := false
	var old := 0
	var i := 0
	while i < data.size():
		var d = data[i]
		i += 1
		var x = (((d & 0xF0) >> 4) | ((old & 0x0F) << 4)) if mode else d
		out.append(x)
		if x == 0xFF:
			break
		if x == 0xF0 or x == 0xF2:
			if mode:
				out.append(d & 0x0F)
			else:
				if i >= data.size():
					break
				d = data[i]
				i += 1
				out.append((d & 0xF0) >> 4)
			mode = not mode
		old = d
	return out

## AGI v3 LZW (ScummVM engines/agi/lzw.cpp): codes are read LSB first, start at
## 9 bits and grow up to 11; 0x100 resets the table and 0x101 ends the data.
static func lzw_expand(input: PackedByteArray, out_len: int) -> PackedByteArray:
	var out := PackedByteArray()
	var prefix := PackedInt32Array()
	prefix.resize(4096)
	var append_char := PackedByteArray()
	append_char.resize(4096)
	var pos := 0
	var bit_buf := 0
	var bit_count := 0
	var bits := 9
	var max_code := (1 << bits) - 2
	var next := 257
	var stack := PackedByteArray()
	var old := 0
	var c := 0
	var new_code := 0
	# The code reader is written out inline at each use: GDScript lambdas
	# can't modify captured locals.
	while bit_count <= 24:
		bit_buf |= (input[pos] if pos < input.size() else 0) << bit_count
		pos += 1
		bit_count += 8
	old = bit_buf & ((1 << bits) - 1)
	bit_buf >>= bits
	bit_count -= bits
	c = old
	while bit_count <= 24:
		bit_buf |= (input[pos] if pos < input.size() else 0) << bit_count
		pos += 1
		bit_count += 8
	new_code = bit_buf & ((1 << bits) - 1)
	bit_buf >>= bits
	bit_count -= bits
	while out.size() < out_len and new_code != 0x101:
		if new_code == 0x100:
			next = 258
			bits = 9
			max_code = (1 << bits) - 2
			while bit_count <= 24:
				bit_buf |= (input[pos] if pos < input.size() else 0) << bit_count
				pos += 1
				bit_count += 8
			old = bit_buf & ((1 << bits) - 1)
			bit_buf >>= bits
			bit_count -= bits
			c = old
			out.append(c & 0xFF)
		else:
			stack.clear()
			var code = new_code
			if new_code >= next:
				# Code not in the table yet: it is old's string plus its first char
				stack.append(c)
				code = old
			var guard = 0
			while code > 255 and guard < 4096:
				stack.append(append_char[code])
				code = prefix[code]
				guard += 1
			stack.append(code)
			c = code
			for k in range(stack.size() - 1, -1, -1):
				out.append(stack[k])
			if next > max_code and bits < 11:
				bits += 1
				max_code = (1 << bits) - 2
			if next < 4096:
				prefix[next] = old
				append_char[next] = c
			next += 1
			old = new_code
		while bit_count <= 24:
			bit_buf |= (input[pos] if pos < input.size() else 0) << bit_count
			pos += 1
			bit_count += 8
		new_code = bit_buf & ((1 << bits) - 1)
		bit_buf >>= bits
		bit_count -= bits
	if out.size() > out_len:
		out.resize(out_len)
	return out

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

## Raw (decompressed) VIEW resource bytes
func get_view_data(nr: int) -> PackedByteArray:
	return _read_resource(view_dir, nr)

## Raw SOUND resource: 4 u16 channel offsets, then 5-byte notes per channel
func get_sound(nr: int) -> PackedByteArray:
	return _read_resource(sound_dir, nr)

## Returns {code: PackedByteArray, size: int, texts: PackedStringArray} or {} if missing.
## Bytecode runs from offset 2 up to (not including) size, as in ScummVM.
func get_logic(nr: int) -> Dictionary:
	if _logic_cache.has(nr):
		return _logic_cache[nr]
	var data = _read_resource(logic_dir, nr)
	var lzw = _last_lzw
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
		# (LZW-compressed v3 logics store them in plain text)
		var key = XOR_KEY.to_ascii_buffer()
		for i in range(strings_pos, strings_pos if lzw else data.size()):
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
	# Entries are 3 bytes (name offset, room), padded to 4 on the Amiga
	var pad = 4 if is_amiga() else 3
	var count = data.decode_u16(0) / pad
	for i in range(count):
		var so = pad + i * pad
		if so + 2 >= data.size():
			break
		var name_off = data.decode_u16(so) + pad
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

## True for the Amiga version of a game (read from .adf images, or a v3 game
## whose directory file is the Amiga "dirs")
func is_amiga() -> bool:
	return not _files.is_empty() or v3_dir_file.to_upper() == "DIRS"

# --- Replacement images -----------------------------------------------------------
## Folder (in the game directory) with replacement images:
## - picture_<nr>.<ext>: covers the 160x168 picture area; it should keep the
##   picture's aspect ratio (any resolution). The game still uses the original
##   picture's priority and control data, so the image must line up with it.
## - view_<nr>.<ext>: a sprite sheet laid out like AGIViewBrowser.sprite_sheet():
##   one row per loop, one column per cel, every cell the size of the view's
##   largest cel with the cel at its bottom-left corner, at any resolution (the
##   sheet is scaled to the original layout). Each cel's replacement is the part
##   of its cell that the original cel covers.
const HR_FOLDER = "hr_views"
const HR_EXTENSIONS = ["png", "jpg", "jpeg", "webp", "bmp", "tga"]

var _hr_paths = null # {"picture": {nr: path}, "view": {nr: path}}, scanned on first use
var _hr_images := {} # picture nr -> Image
var _hr_views := {} # view nr -> {loop: {cel: {img, cover}}} or {} if unusable

func _scan_hr_images() -> void:
	_hr_paths = {"picture": {}, "view": {}}
	var dir = game_dir.path_join(HR_FOLDER)
	var da = DirAccess.open(dir)
	if da == null:
		return
	var re = RegEx.create_from_string("(?i)^(picture|view)_(\\d+)\\.(\\w+)$")
	for f in da.get_files():
		var m = re.search(f)
		if m and m.get_string(3).to_lower() in HR_EXTENSIONS:
			_hr_paths[m.get_string(1).to_lower()][int(m.get_string(2))] = dir.path_join(f)
	if not _hr_paths.picture.is_empty() or not _hr_paths.view.is_empty():
		print("[AGI] Replacement images in %s: %d pictures, %d views" % [dir, _hr_paths.picture.size(), _hr_paths.view.size()])

func _hr_path(kind: String, nr: int) -> String:
	if _hr_paths == null:
		_scan_hr_images()
	return _hr_paths[kind].get(nr, "")

## True if hr_views has a replacement image for picture nr
func has_picture_image(nr: int) -> bool:
	return _hr_path("picture", nr) != ""

## The replacement image for picture nr, or null
func get_picture_image(nr: int) -> Image:
	if not has_picture_image(nr):
		return null
	if not _hr_images.has(nr):
		var path = _hr_path("picture", nr)
		var img = Image.load_from_file(path)
		if img == null or img.is_empty():
			printerr("[AGI] Can't load ", path)
			_hr_paths.picture.erase(nr)
			return null
		var aspect = float(img.get_width()) / img.get_height()
		var w = float(pic_size.x)
		if absf(aspect - w / pic_size.y) > 0.02 and absf(aspect - w * pixel_aspect / pic_size.y) > 0.02:
			push_warning("[AGI] %s is %dx%d; it is stretched over the %dx%d picture area" % [path.get_file(), img.get_width(), img.get_height(), pic_size.x, pic_size.y])
		img.convert(Image.FORMAT_RGBA8)
		_hr_images[nr] = img
	return _hr_images[nr]

## True if hr_views has a replacement sprite sheet for view nr
func has_view_image(nr: int) -> bool:
	return _hr_path("view", nr) != ""

## The replacement for one cel of view nr, or {} if there is none:
## {img: Image (the cel's area of the sheet, RGBA), cover: PackedByteArray
## (w*h, 1 where the image has visible pixels within that original pixel)}
func get_view_cel_image(nr: int, loop_nr: int, cel_nr: int) -> Dictionary:
	if not has_view_image(nr):
		return {}
	if not _hr_views.has(nr):
		_hr_views[nr] = _cut_view_sheet(nr)
	var loops: Dictionary = _hr_views[nr]
	if not loops.has(loop_nr):
		return {}
	return loops[loop_nr].get(cel_nr, {})

func _cut_view_sheet(nr: int) -> Dictionary:
	var path = _hr_path("view", nr)
	var view = get_view(nr)
	var sheet = Image.load_from_file(path)
	if view.is_empty() or sheet == null or sheet.is_empty():
		printerr("[AGI] Can't load ", path)
		return {}
	sheet.convert(Image.FORMAT_RGBA8)
	# The original sheet layout
	var cell = Vector2i(1, 1)
	var cols = 1
	for loop in view.loops:
		cols = maxi(cols, loop.size())
		for cel in loop:
			cell.x = maxi(cell.x, cel.w)
			cell.y = maxi(cell.y, cel.h)
	var rows = maxi(1, view.loops.size())
	var k = Vector2(sheet.get_width() / float(cell.x * cols), sheet.get_height() / float(cell.y * rows))
	if absf(k.x - k.y) > 0.05 * k.y and absf(k.x - 2.0 * k.y) > 0.05 * k.y:
		push_warning("[AGI] %s is %dx%d; the original sheet is %dx%d, so it is stretched" % [path.get_file(), sheet.get_width(), sheet.get_height(), cell.x * cols, cell.y * rows])
	var out := {}
	for li in range(view.loops.size()):
		var cels: Array = view.loops[li]
		var loop_out := {}
		for ci in range(cels.size()):
			var cel = cels[ci]
			if cel.w <= 0 or cel.h <= 0:
				continue
			var x0 = int(round(ci * cell.x * k.x))
			var y0 = int(round((li * cell.y + cell.y - cel.h) * k.y))
			var x1 = int(round((ci * cell.x + cel.w) * k.x))
			var y1 = int(round((li * cell.y + cell.y) * k.y))
			var rect = Rect2i(x0, y0, maxi(1, x1 - x0), maxi(1, y1 - y0)).intersection(Rect2i(Vector2i.ZERO, sheet.get_size()))
			if rect.size.x <= 0 or rect.size.y <= 0:
				continue
			var img = sheet.get_region(rect)
			# Which original pixels the replacement covers
			var cover := PackedByteArray()
			cover.resize(cel.w * cel.h)
			for py in range(cel.h):
				var hy0 = int(py * img.get_height() / float(cel.h))
				var hy1 = maxi(hy0 + 1, int((py + 1) * img.get_height() / float(cel.h)))
				for px in range(cel.w):
					var hx0 = int(px * img.get_width() / float(cel.w))
					var hx1 = maxi(hx0 + 1, int((px + 1) * img.get_width() / float(cel.w)))
					var hit = 0
					for hy in range(hy0, mini(hy1, img.get_height())):
						for hx in range(hx0, mini(hx1, img.get_width())):
							if img.get_pixel(hx, hy).a > 0.5:
								hit = 1
								break
						if hit:
							break
					cover[py * cel.w + px] = hit
			loop_out[ci] = {"img": img, "cover": cover}
		out[li] = loop_out
	return out
