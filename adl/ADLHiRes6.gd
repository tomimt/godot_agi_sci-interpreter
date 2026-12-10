class_name ADLHiRes6
extends RefCounted
## Reads Sierra's Hi-Res Adventure #6: The Dark Crystal (Apple II, 1982) from its
## disk images: title screens, rooms with descriptions, and pictures. Layout as
## in ScummVM engines/adl (hires6.cpp, adl_v2.cpp, adl_v4.cpp).
##
## Disks are told apart by volume number: 0 = the DOS boot disk (side 1A), and
## 3, 4, 5 = the data disks (1B, 2A, 2B), which have no catalog. The game is split
## into three regions, one per data disk. A region is a run of seven blocks
## (messages, pictures, verbs, nouns, rooms, room and global commands) found
## through tables on the boot disk. Data is addressed with 4-byte pointers:
## track, sector, offset, sector count; in a region, track/sector are relative to
## the region's start.
##
## The Atari 8-bit version (1984, six ATR disk sides) holds the same data. Side 1A
## boots the game and holds the title screens; sides 1B-3B are five regions, told
## apart by byte 127 of sector 1 (3-7). Each data side has one run of the same
## seven blocks, found by scanning for it. Its pointers use the Apple's
## 16-sectors-of-256-bytes geometry, counted from byte ATARI_DATA_BASE of the side.
## Pictures are drawn by A8Hires.

const REGIONS = 3
const ROOM_RECORD = 14
const CHUNK_PICTURES = 0x4a80
const CHUNK_ROOMS = 0x0e00
const CHUNKS = [0x9000, 0x4a80, 0x4000, 0x1800, 0x0e00, 0x7b00, 0x9500]

const ATARI_DATA_BASE = 21 * 128
const ATARI_SIDES = {3: "1B", 4: "2A", 5: "2B", 6: "3A", 7: "3B"}
## Title screens on side 1A: first sector and sector count of each packed screen
## (the boot loader's table at $051C)
const ATARI_TITLES = [Vector2i(10, 28), Vector2i(38, 14), Vector2i(73, 43)]

## "apple" or "atari"
var platform := "apple"
var disks := {} # volume -> A2Disk; for Atari: disk id (0 = boot side) -> A8Disk
var title_screens: Array[A2Hires] = []
## Everything to browse, in order: {kind: "title"/"room"/"picture", label,
## description, region, room, picture, data: PackedByteArray, screen: A2Hires}
var entries: Array[Dictionary] = []
var errors := PackedStringArray()

var _region_loc: Array[Vector2i] = [] # region start (track, sector)

static func find_disk_images(dir: String) -> PackedStringArray:
	var out := PackedStringArray()
	var d = DirAccess.open(dir)
	if d == null:
		return out
	for f in d.get_files():
		if A2Disk.is_disk_image(f) or A8Disk.is_disk_image(f):
			out.append(dir.path_join(f))
	out.sort()
	return out

func open(dir: String) -> bool:
	var images = find_disk_images(dir)
	for path in images:
		if A8Disk.is_disk_image(path.get_file()):
			return _open_atari(images)
	for path in images:
		var disk = A2Disk.new()
		if not disk.open(path):
			errors.append("Can't read " + path.get_file())
			continue
		var vol = disk.volume
		for name in disk.catalog():
			if name.contains("DARK CRYSTAL"):
				vol = 0 # the boot disk with the game program
		if vol >= 0:
			disks[vol] = disk
	if not disks.has(0):
		errors.append("The Dark Crystal boot disk (side 1A) was not found")
		return false
	_load_titles()
	_load_regions()
	return not entries.is_empty()

func _read(vol: int, track: int, sector: int, offset: int, nsect: int) -> PackedByteArray:
	if not disks.has(vol):
		return PackedByteArray()
	return disks[vol].read(track, sector, offset, nsect)

## Sectors from (track, sector) going down in sector order, skipping the DOS
## catalog track (hires6.cpp loadSectors)
func _load_sectors(vol: int, track: int, sector: int, count: int) -> PackedByteArray:
	var out := PackedByteArray()
	while count > 0:
		out.append_array(_read(vol, track, sector, 0, 0))
		count -= 1
		if sector > 0:
			sector -= 1
		else:
			track += 1
			if track == 17:
				track += 1
			sector = 15
	return out

func _load_titles() -> void:
	# Three full screens of hi-res memory, shown in turn by the intro
	var mem = _load_sectors(0, 11, 1, 96)
	for k in range(3):
		var screen = A2Hires.from_screen_memory(mem.slice(k * 0x2000, (k + 1) * 0x2000))
		title_screens.append(screen)
		entries.append({"kind": "title", "label": "Title screen %d" % (k + 1), "description": "",
			"region": 0, "room": 0, "picture": 0, "screen": screen})

func _fixup(region: int, ts: Vector2i) -> Vector2i:
	var loc = _region_loc[region - 1]
	var t = ts.x
	var s = ts.y + loc.y
	if s >= 16:
		s -= 16
		t += 1
	return Vector2i(t + loc.x, s)

func _load_regions() -> void:
	var loc = _read(0, 0x3, 0xf, 0x05, 0)
	var init = _read(0, 0x5, 0xa, 0x07, 0)
	if loc.size() < REGIONS * 2 or init.size() < REGIONS * 4:
		errors.append("Region tables not found on the boot disk")
		return
	for r in range(REGIONS):
		_region_loc.append(Vector2i(loc[r * 2], loc[r * 2 + 1]))
	for region in range(1, REGIONS + 1):
		var e = init.slice((region - 1) * 4, region * 4)
		var vol = e[3]
		if not disks.has(vol):
			errors.append("Disk for region %d (volume %d) is missing" % [region, vol])
			continue
		_load_region(region, vol, _fixup(region, Vector2i(e[0], e[1])), e[2])

func _load_region(region: int, vol: int, ts: Vector2i, offset: int) -> void:
	var blocks := {}
	var t = ts.x
	var s = ts.y
	for b in range(7):
		var hdr = _read(vol, t, s, offset, 0)
		if hdr.size() < 4:
			errors.append("Region %d: block %d is outside the disk" % [region, b])
			return
		var addr = hdr.decode_u16(0)
		var size = hdr.decode_u16(2)
		blocks[addr] = _read(vol, t, s, offset, size / 256 + 1).slice(4, 4 + size)
		offset += 4 + size
		while offset >= 256:
			offset -= 256
			s += 1
			if s >= 16:
				s = 0
				t += 1
	_add_region_entries(region, "Region %d" % region, blocks,
		func(buf: PackedByteArray, at: int) -> PackedByteArray: return _pointer(region, vol, buf, at))

## Rooms and pictures of one region. `deref(buf, at)` follows the 4-byte data
## pointer at buf[at].
func _add_region_entries(region: int, name: String, blocks: Dictionary, deref: Callable) -> void:
	if not blocks.has(CHUNK_ROOMS) or not blocks.has(CHUNK_PICTURES):
		errors.append("%s: room or picture table missing" % name)
		return

	# Rooms: 14-byte records (number, 6 exits, data pointer, picture, current
	# picture, first-time flag); record 0 is unused
	var rooms: PackedByteArray = blocks[CHUNK_ROOMS]
	var room_count = rooms.size() / ROOM_RECORD
	for r in range(1, room_count):
		var rec = rooms.slice(r * ROOM_RECORD, (r + 1) * ROOM_RECORD)
		var data: PackedByteArray = deref.call(rec, 7)
		if data.size() < 4:
			continue
		# Room data: description offset, command offset, then 5-byte picture entries
		var desc_off = data.decode_u16(0)
		var desc = _apple_text(data, desc_off)
		var pic_count = (desc_off - 4) / 5
		for p in range(pic_count):
			var at = 4 + p * 5
			if at + 5 > data.size():
				break
			var pic: PackedByteArray = deref.call(data, at + 1)
			if pic.is_empty():
				continue
			entries.append({"kind": "room", "label": "%s · Room %d · Picture %d" % [name, r, data[at]],
				"description": desc, "region": region, "room": r, "picture": data[at], "data": pic})

	# Region-wide pictures (scenes the rooms switch to, close-ups): number + pointer, FF ends
	var pics: PackedByteArray = blocks[CHUNK_PICTURES]
	var k = 0
	while k + 5 <= pics.size() and pics[k] != 0xff:
		var pic: PackedByteArray = deref.call(pics, k + 1)
		if not pic.is_empty():
			entries.append({"kind": "picture", "label": "%s · Shared picture %d" % [name, pics[k]],
				"description": "", "region": region, "room": 0, "picture": pics[k], "data": pic})
		k += 5

## Follow a 4-byte data pointer (track, sector, offset, sectors) at buf[at]
func _pointer(region: int, vol: int, buf: PackedByteArray, at: int) -> PackedByteArray:
	if at + 4 > buf.size():
		return PackedByteArray()
	var t = buf[at]
	var s = buf[at + 1]
	if t == 0 and s == 0 and buf[at + 2] == 0 and buf[at + 3] == 0:
		return PackedByteArray()
	var ts = _fixup(region, Vector2i(t, s))
	return _read(vol, ts.x, ts.y, buf[at + 2], buf[at + 3])

## Apple text (high bit set, CR = new line) up to an FF terminator
static func _apple_text(buf: PackedByteArray, from: int) -> String:
	var out = ""
	var i = from
	while i < buf.size() and buf[i] != 0xff:
		var c = buf[i] & 0x7f
		if c == 0x0d:
			out += "\n"
		elif c >= 0x20:
			out += char(c)
		i += 1
	return out.strip_edges()

## The screen for an entry (A2Hires or A8Hires): title screens as stored,
## pictures drawn on a cleared screen
func render(index: int) -> RefCounted:
	var e = entries[index]
	if e.kind == "title":
		return e.screen
	var screen
	if platform == "atari":
		screen = A8Hires.new()
		screen.clear()
	else:
		screen = A2Hires.new()
		screen.clear(0xff)
	screen.draw_picture(e.data)
	if not screen.warnings.is_empty():
		print("[ADL] %s: %s" % [e.label, ", ".join(screen.warnings)])
	return screen

# --- Atari 8-bit -------------------------------------------------------------------------

func _open_atari(images: PackedStringArray) -> bool:
	platform = "atari"
	for path in images:
		if not A8Disk.is_disk_image(path.get_file()):
			continue
		var disk = A8Disk.new()
		if not disk.open(path):
			errors.append("Can't read " + path.get_file())
			continue
		var s1 = disk.sector(1)
		var id = s1[127]
		if ATARI_SIDES.has(id):
			if not disks.has(id):
				disks[id] = disk
		elif s1[1] == 3 and s1[2] == 0x80 and s1[3] == 0x04:
			# Boot record: 3 sectors loaded at $0480 (side 1A; the first one found)
			if not disks.has(0):
				disks[0] = disk
	if disks.has(0):
		_load_atari_titles(disks[0])
	else:
		errors.append("The Dark Crystal boot disk (side 1A) was not found")
	for id in ATARI_SIDES:
		if not disks.has(id):
			errors.append("Side %s is missing" % ATARI_SIDES[id])
			continue
		_load_atari_side(id, disks[id])
	return not entries.is_empty()

func _load_atari_titles(disk: A8Disk) -> void:
	for k in range(ATARI_TITLES.size()):
		var t: Vector2i = ATARI_TITLES[k]
		var screen = A8Hires.from_packed(disk.read_sectors(t.x, t.y))
		if not screen.warnings.is_empty():
			errors.append("Title screen %d: %s" % [k + 1, ", ".join(screen.warnings)])
		entries.append({"kind": "title", "label": "Title screen %d" % (k + 1), "description": "",
			"region": 0, "room": 0, "picture": 0, "screen": screen})

func _load_atari_side(id: int, disk: A8Disk) -> void:
	var region = id - 2
	var name = "Side " + ATARI_SIDES[id]
	var data = disk.data
	var start = _find_atari_blocks(data)
	if start < 0:
		errors.append("%s: game data not found" % name)
		return
	var blocks := {}
	var p = start
	for b in range(CHUNKS.size()):
		var addr = data.decode_u16(p)
		var size = data.decode_u16(p + 2)
		blocks[addr] = data.slice(p + 4, p + 4 + size)
		p += 4 + size
	_add_region_entries(region, name, blocks,
		func(buf: PackedByteArray, at: int) -> PackedByteArray: return _atari_pointer(data, buf, at))

## Where a side's seven blocks start (each: load address, size, data): the first
## place where seven headers with the expected addresses follow each other
static func _find_atari_blocks(data: PackedByteArray) -> int:
	var n = data.size()
	for i in range(0, n - 4):
		if data[i] != 0x00 or data[i + 1] != 0x90:
			continue
		var p = i
		var ok = true
		for b in range(CHUNKS.size()):
			if p + 4 > n or data.decode_u16(p) != CHUNKS[b]:
				ok = false
				break
			p += 4 + data.decode_u16(p + 2)
		if ok and p <= n:
			return i
	return -1

## 4-byte pointer (track, sector, offset, sector count) in 256-byte sectors from
## ATARI_DATA_BASE; like the Apple reads, it runs on to the end of the last sector
static func _atari_pointer(data: PackedByteArray, buf: PackedByteArray, at: int) -> PackedByteArray:
	if at + 4 > buf.size():
		return PackedByteArray()
	var t = buf[at]
	var s = buf[at + 1]
	var o = buf[at + 2]
	var count = buf[at + 3]
	if t == 0 and s == 0 and o == 0 and count == 0:
		return PackedByteArray()
	var from = ATARI_DATA_BASE + (t * 16 + s) * 256 + o
	if from >= data.size():
		return PackedByteArray()
	return data.slice(from, mini(data.size(), from + count * 256 + 256 - o))
