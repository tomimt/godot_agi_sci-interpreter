class_name SCIResources
extends AGIResources
## Resources of an SCI0 game (Sierra's later engine: Space Quest 3, King's Quest 4,
## ...), for the browser. A port of ScummVM engines/sci/resource: RESOURCE.MAP
## lists every resource as 6 bytes, u16 (type << 11 | number) and u32
## (volume << 26 | offset), ending with FF FF FF FF FF FF. Each RESOURCE.00n
## entry starts with u16 id, u16 packed size + 4, u16 unpacked size and u16
## compression (0 none, 1 LZW, 2 Huffman), then the data. Late SCI0 games such
## as Quest for Glory 2 number them as SCI01 does (1 Huffman, 2 LZW1, 3 and 4
## LZW1 with view/picture reordering, not supported); `_detect_sci01()` decides.
##
## It extends AGIResources for the parts the browser shares with AGI games: the
## replacement images (hr_views) and the decoded view format {loops: [[{w, h, key,
## pix}]]}. pic_dir and view_dir hold the map entries, so the browser can list
## them the same way.

const TYPE_VIEW = 0
const TYPE_PIC = 1
const TYPE_SCRIPT = 2
const TYPE_TEXT = 3
const TYPE_SOUND = 4
const TYPE_VOCAB = 6
const TYPE_FONT = 7
const TYPE_CURSOR = 8
const TYPE_PATCH = 9

var _text_cache := {} # text resource number -> Array of PackedByteArray

var _map := {} # type -> {number: Vector2i(volume, offset)}
var _vol_names := {} # volume number -> file name
var _vol_shift := 26
var _sci01 := false # compression numbered as SCI01: 1 Huffman, 2 LZW1

func open(dir: String) -> bool:
	game_dir = dir
	engine = "sci"
	pic_size = Vector2i(320, 190)
	pixel_aspect = 1.0
	_volumes = {}
	_hr_paths = null
	_hr_images = {}
	_hr_views = {}
	_view_cache = {}
	_text_cache = {}
	_map = {}
	_vol_names = {}
	var da = DirAccess.open(dir)
	if da == null:
		return false
	var map_name = ""
	var re = RegEx.create_from_string("(?i)^resource\\.(\\d{3})$")
	for f in da.get_files():
		if f.to_lower() == "resource.map":
			map_name = f
		var m = re.search(f)
		if m:
			_vol_names[int(m.get_string(1))] = f
	if map_name == "":
		return false
	var data = FileAccess.get_file_as_bytes(dir.path_join(map_name))
	# SCI0 maps keep the volume in the top 6 bits of the offset; some later ones
	# in the top 4. Take the layout whose first entries match their volumes.
	for shift in [26, 28]:
		_vol_shift = shift
		_map = _parse_map(data, shift)
		if _check_map():
			break
	_sci01 = _detect_sci01()
	pic_dir = _dir_array(TYPE_PIC)
	view_dir = _dir_array(TYPE_VIEW)
	logic_dir = [null]
	sound_dir = []
	object_names = PackedStringArray()
	object_rooms = PackedByteArray()
	print("[SCI] %s: %d pictures, %d views (%d volumes)" % [dir, _map.get(TYPE_PIC, {}).size(), _map.get(TYPE_VIEW, {}).size(), _vol_names.size()])
	return not _map.is_empty()

## True if dir holds an SCI game (RESOURCE.MAP and a volume)
static func is_sci_dir(dir: String) -> bool:
	var da = DirAccess.open(dir)
	if da == null:
		return false
	var has_map = false
	var has_vol = false
	for f in da.get_files():
		var l = f.to_lower()
		if l == "resource.map":
			has_map = true
		elif l.begins_with("resource.0"):
			has_vol = true
	return has_map and has_vol

func _parse_map(data: PackedByteArray, shift: int) -> Dictionary:
	var out := {}
	var mask = (1 << shift) - 1
	var p = 0
	while p + 6 <= data.size():
		var id = data.decode_u16(p)
		var off = data.decode_u32(p + 2)
		p += 6
		if off == 0xFFFFFFFF:
			break
		var type = (id >> 11) & 0x1F
		var nr = id & 0x7FF
		if not out.has(type):
			out[type] = {}
		if not out[type].has(nr): # the first entry wins, as in ScummVM
			out[type][nr] = Vector2i(off >> shift, off & mask)
	return out

## Do the headers at the first few map entries carry their own ids?
func _check_map() -> bool:
	var checked = 0
	for type in _map:
		for nr in _map[type]:
			var e: Vector2i = _map[type][nr]
			var vol = _volume_bytes(e.x)
			if vol.size() < e.y + 8 or vol.decode_u16(e.y) != ((type << 11) | nr):
				return false
			checked += 1
			if checked >= 8:
				return true
	return checked > 0

## Does the game number compression methods as SCI01 (1 Huffman, 2 LZW1)?
## Methods 3 and 4 exist only there; otherwise the first resource packed with
## method 2 tells: LZW1 data has its end code right after the last byte.
## (Huffman can't be tested by size, it fills the output from any bytes.)
func _detect_sci01() -> bool:
	var probe = null
	for type in _map:
		for nr in _map[type]:
			var e: Vector2i = _map[type][nr]
			var vol = _volume_bytes(e.x)
			if vol.size() < e.y + 8:
				continue
			var m = vol.decode_u16(e.y + 6)
			if m == 3 or m == 4:
				return true
			if m == 2 and probe == null:
				probe = e
	if probe == null:
		return false
	var vol = _volume_bytes(probe.x)
	var p: int = probe.y
	var unpacked = vol.decode_u16(p + 4)
	var src = vol.slice(p + 8, mini(vol.size(), p + 8 + maxi(0, vol.decode_u16(p + 2) - 4)))
	return lzw1(src, unpacked, true).size() == unpacked

func _dir_array(type: int) -> Array:
	var entries: Dictionary = _map.get(type, {})
	var arr = []
	if entries.is_empty():
		return arr
	var top = 0
	for nr in entries:
		top = maxi(top, nr)
	arr.resize(top + 1)
	for nr in entries:
		arr[nr] = entries[nr]
	return arr

func _volume_bytes(vol: int) -> PackedByteArray:
	if not _volumes.has(vol):
		var name = _vol_names.get(vol, "")
		_volumes[vol] = FileAccess.get_file_as_bytes(game_dir.path_join(name)) if name != "" else PackedByteArray()
	return _volumes[vol]

## A resource's data, decompressed, or empty
func read_sci(type: int, nr: int) -> PackedByteArray:
	var e = _map.get(type, {}).get(nr)
	if e == null:
		return PackedByteArray()
	var vol = _volume_bytes(e.x)
	var p: int = e.y
	if vol.size() < p + 8:
		printerr("[SCI] Resource %d.%d is past the end of volume %d" % [type, nr, e.x])
		return PackedByteArray()
	var packed = vol.decode_u16(p + 2) - 4
	var unpacked = vol.decode_u16(p + 4)
	var method = vol.decode_u16(p + 6)
	var src = vol.slice(p + 8, mini(vol.size(), p + 8 + maxi(0, packed)))
	if method == 0:
		return src
	if _sci01:
		match method:
			1:
				return huffman(src, unpacked)
			2:
				return lzw1(src, unpacked)
	else:
		match method:
			1:
				return lzw_sci0(src, unpacked)
			2:
				return huffman(src, unpacked)
	printerr("[SCI] Resource %d.%d uses compression %d, which isn't supported" % [type, nr, method])
	return PackedByteArray()

## SCI0 LZW (ScummVM DecompressorLZW::unpackLZW with kCompLZW): codes LSB
## first, 9 to 12 bits, 256 resets, 257 ends; a table entry is an offset and
## length into the output so far.
static func lzw_sci0(src: PackedByteArray, out_len: int) -> PackedByteArray:
	var out := PackedByteArray()
	out.resize(out_len)
	var wrote = 0
	var bits = 0
	var nbits = 0
	var pos = 0
	var code_len = 9
	var table_size = 258
	var code_limit = 512
	var offs := PackedInt32Array()
	offs.resize(4096)
	var lens := PackedInt32Array()
	lens.resize(4096)
	while wrote < out_len:
		while nbits < code_len:
			bits |= (src[pos] if pos < src.size() else 0) << nbits
			pos += 1
			nbits += 8
		var code = bits & ((1 << code_len) - 1)
		bits >>= code_len
		nbits -= code_len
		if code >= table_size or code == 257:
			break
		if code == 256:
			code_len = 9
			table_size = 258
			code_limit = 512
			continue
		var start = wrote
		if code <= 255:
			out[wrote] = code
			wrote += 1
		else:
			var o = offs[code]
			for i in lens[code]:
				if wrote >= out_len:
					break
				out[wrote] = out[o + i]
				wrote += 1
		if table_size >= 4096:
			continue
		if table_size == code_limit and code_len < 12:
			code_len += 1
			code_limit = 1 << code_len
		offs[table_size] = start
		lens[table_size] = wrote - start + 1
		table_size += 1
	if wrote < out_len:
		out.resize(wrote)
	return out

## SCI01 LZW1 (ScummVM DecompressorLZW::unpackLZW1, Carl Muckenhoupt's
## COMP3): codes MSB first, 9 to 12 bits, 256 resets, 257 ends; each new token
## is the previous code plus the first byte of this one, unwound through a stack.
## With check_end, returns nothing unless the end code follows the output.
static func lzw1(src: PackedByteArray, out_len: int, check_end := false) -> PackedByteArray:
	var out := PackedByteArray()
	out.resize(out_len)
	var wrote = 0
	var pos = 0
	var bits = 0
	var nbits = 0
	var numbits = 9
	var curtoken = 0x102
	var endtoken = 0x1FF
	var t_data := PackedByteArray()
	t_data.resize(0x1004)
	var t_next := PackedInt32Array()
	t_next.resize(0x1004)
	var stak := PackedByteArray()
	stak.resize(0x1014)
	var sp = 0
	var lastbits = 0
	var lastchar = 0
	var started = false
	while wrote < out_len or check_end:
		while nbits < numbits:
			bits = (bits << 8) | (src[pos] if pos < src.size() else 0)
			pos += 1
			nbits += 8
		if pos > src.size() + 2:
			break
		nbits -= numbits
		var code = (bits >> nbits) & ((1 << numbits) - 1)
		bits &= (1 << nbits) - 1
		if wrote >= out_len:
			return out if code == 0x101 else PackedByteArray()
		if code == 0x101:
			break
		if not started:
			out[wrote] = code & 0xFF
			wrote += 1
			lastbits = code
			lastchar = code & 0xFF
			started = true
			continue
		if code == 0x100:
			numbits = 9
			curtoken = 0x102
			endtoken = 0x1FF
			started = false
			continue
		var token = code
		if token >= curtoken:
			token = lastbits
			stak[sp] = lastchar
			sp += 1
		while token > 0xFF and token < 0x1004 and sp < 0x1013:
			stak[sp] = t_data[token]
			sp += 1
			token = t_next[token]
		lastchar = token & 0xFF
		stak[sp] = lastchar
		sp += 1
		while sp > 0 and wrote < out_len:
			sp -= 1
			out[wrote] = stak[sp]
			wrote += 1
		sp = 0
		if curtoken <= endtoken:
			t_data[curtoken] = lastchar
			t_next[curtoken] = lastbits
			curtoken += 1
			if curtoken == endtoken and numbits < 12:
				numbits += 1
				endtoken = (endtoken << 1) + 1
		lastbits = code
	if check_end:
		return PackedByteArray()
	if wrote < out_len:
		out.resize(wrote)
	return out

## SCI0 Huffman (ScummVM DecompressorHuffman): a node table, bits MSB first
static func huffman(src: PackedByteArray, out_len: int) -> PackedByteArray:
	var out := PackedByteArray()
	if src.size() < 2:
		return out
	var numnodes = src[0]
	var terminator = src[1] | 0x100
	var nodes = src.slice(2, 2 + numnodes * 2)
	var pos = 2 + numnodes * 2
	var bits = 0
	var nbits = 0
	while out.size() < out_len:
		# getc2
		var n = 0
		var c = -1
		while true:
			if n + 1 >= nodes.size():
				return out
			if nodes[n + 1] == 0:
				c = nodes[n] | (0 << 8)
				break
			if nbits == 0:
				bits = src[pos] if pos < src.size() else 0
				pos += 1
				nbits = 8
			nbits -= 1
			var bit = (bits >> nbits) & 1
			var next
			if bit:
				next = nodes[n + 1] & 0x0F
				if next == 0:
					# a literal byte follows, MSB first
					var b = 0
					for k in 8:
						if nbits == 0:
							bits = src[pos] if pos < src.size() else 0
							pos += 1
							nbits = 8
						nbits -= 1
						b = (b << 1) | ((bits >> nbits) & 1)
					c = b | 0x100
					break
			else:
				next = nodes[n + 1] >> 4
			if next == 0:
				return out # a node pointing at itself: not Huffman data
			n += next * 2
		if c == terminator:
			break
		out.append(c & 0xFF)
	return out

func has_resource(type: int, nr: int) -> bool:
	return _map.get(type, {}).has(nr)

## The numbers of every resource of a type, in ascending order
func resource_ids(type: int) -> Array:
	var ids = _map.get(type, {}).keys()
	ids.sort()
	return ids

## Names from a vocab resource in the selector/kernel name layout (997, 999): u16
## count, u16 offsets, each string a u16 length and its characters. 997's count
## is one short (ScummVM Kernel::loadSelectorNames), so one more entry is read
## when it's valid.
func vocab_names(nr: int) -> PackedStringArray:
	var out := PackedStringArray()
	var d = read_sci(TYPE_VOCAB, nr)
	if d.size() < 2:
		return out
	var count = d.decode_u16(0) + 1
	for i in count:
		var op = 2 + i * 2
		if op + 2 > d.size():
			break
		var off = d.decode_u16(op)
		if off + 2 > d.size():
			break
		var n = d.decode_u16(off)
		if off + 2 + n > d.size() or n > 64:
			break
		out.append(d.slice(off + 2, off + 2 + n).get_string_from_ascii())
	if out.is_empty() or out.size() < count / 2:
		return _zero_terminated_names(d)
	return out

## Late SCI0 games (Quest for Glory 2) keep kernel names in vocab 999 as plain
## zero-terminated strings, with no count or offsets.
func _zero_terminated_names(d: PackedByteArray) -> PackedStringArray:
	var out := PackedStringArray()
	var start = 0
	for i in d.size():
		if d[i] == 0:
			out.append(d.slice(start, i).get_string_from_ascii())
			start = i + 1
	return out

## A text resource's strings (raw bytes, without the terminating zero)
func text_strings(nr: int) -> Array:
	if _text_cache.has(nr):
		return _text_cache[nr]
	var out = []
	var d = read_sci(TYPE_TEXT, nr)
	var start = 0
	for i in d.size():
		if d[i] == 0:
			out.append(d.slice(start, i))
			start = i + 1
	if start < d.size():
		out.append(d.slice(start))
	_text_cache[nr] = out
	return out

func has_picture(nr: int) -> bool:
	return _map.get(TYPE_PIC, {}).has(nr)

func get_picture(nr: int) -> PackedByteArray:
	return read_sci(TYPE_PIC, nr)

func has_view(nr: int) -> bool:
	return _map.get(TYPE_VIEW, {}).has(nr)

func get_view_data(nr: int) -> PackedByteArray:
	return read_sci(TYPE_VIEW, nr)

## SCI0 view (ScummVM GfxView::initData, kViewEga): u8 loop count, u8 flags,
## u16 mirror bits (one per loop: show the loop flipped), u16 version, u16
## palette offset, then u16 loop offsets. A loop is u16 cel count, u16, u16 cel
## offsets; a cel is u16 width, u16 height, s8 x shift, u8 y shift, u8
## transparent color, then RLE bytes (count << 4 | color) over the whole cel.
## A palette offset other than 0 and 100h points at eight 16-byte EGA color
## maps (`ega_maps`, left out when all are straight), which SCI01 games pick
## with an object's palette property (Quest for Glory 2 fades the blinds of its
## hero selection with them).
func get_view(nr: int) -> Dictionary:
	if _view_cache.has(nr):
		return _view_cache[nr]
	var data = get_view_data(nr)
	if data.size() < 8:
		return {}
	var loop_count = data[0]
	var mirror_bits = data.decode_u16(2)
	var loops = []
	for li in loop_count:
		var cels = []
		var lp = 8 + li * 2
		var loop_off = data.decode_u16(lp) if lp + 2 <= data.size() else data.size()
		var mirrored = (mirror_bits >> li) & 1 == 1
		if loop_off + 2 > data.size():
			loops.append(cels)
			continue
		var cel_count = data.decode_u16(loop_off)
		for ci in cel_count:
			var cp = loop_off + 4 + ci * 2
			if cp + 2 > data.size():
				break
			var cel_off = data.decode_u16(cp)
			if cel_off + 7 > data.size():
				break
			cels.append(_decode_sci_cel(data, cel_off, mirrored))
		loops.append(cels)
	var view = {"loops": loops, "description": ""}
	var po = data.decode_u16(6)
	if po != 0 and po != 0x100 and po + 128 <= data.size():
		var maps = data.slice(po, po + 128)
		for i in 128:
			if maps[i] != i & 15:
				view["ega_maps"] = maps
				break
	_view_cache[nr] = view
	return view

func _decode_sci_cel(data: PackedByteArray, off: int, mirrored: bool) -> Dictionary:
	var w = data.decode_u16(off)
	var h = data.decode_u16(off + 2)
	var key = data[off + 6] & 0x0F
	var count = w * h
	var pix := PackedByteArray()
	pix.resize(count)
	pix.fill(key)
	var p = off + 7
	var n = 0
	while n < count and p < data.size():
		var b = data[p]
		p += 1
		var run = b >> 4
		var color = b & 0x0F
		for i in mini(run, count - n):
			pix[n + i] = color
		n += run
	if mirrored:
		for y in h:
			var row = y * w
			for x in w / 2:
				var a = pix[row + x]
				pix[row + x] = pix[row + w - 1 - x]
				pix[row + w - 1 - x] = a
	# A mirrored cel's x shift is mirrored too (ScummVM GfxView::initData)
	var dx = (data[off + 4] ^ 0x80) - 0x80
	if mirrored:
		dx = -dx
	return {"w": w, "h": h, "key": key, "pix": pix, "dx": dx, "dy": data[off + 5]}
