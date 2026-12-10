class_name ADLHiRes4
extends RefCounted
## Reads Sierra's (On-Line Systems') Hi-Res Adventure #4: Ulysses and the Golden
## Fleece (Apple II, 1981), original release, from its two disk sides: rooms with
## descriptions, room and shared pictures, and item pictures. Layout as in
## ScummVM engines/adl (hires4.cpp HiRes4Engine_v1_0, adl_v2.cpp).
##
## The game came on 13-sector DOS 3.2 disks. On 16-sector images of side A (the
## boot side) only sectors 0-12 of each track hold game data, so its tables are
## read with a 13-sector limit (A2Disk.read_limited). The data pointers in them
## (track, sector, offset, sector count) point into side B, which uses all 16
## sectors. Pictures are drawn with GraphicsMan_v2 fills (A2Hires.fill_version 2).

const ROOMS = 164
const ROOM_RECORD = 14
const ITEM_PICTURES = 41
const LIMIT = 13
## Where the intro text (title and credits) starts on side A
const INTRO = [0x06, 0x3, 0xb9]

var platform := "apple"
var disks := {} # 0 = side A (boot), 1 = side B (data) -> A2Disk
var intro := ""
var entries: Array[Dictionary] = []
var errors := PackedStringArray()

## Is there a Ulysses boot side among the disk images in dir?
static func detect(dir: String) -> bool:
	for path in ADLHiRes6.find_disk_images(dir):
		if not A2Disk.is_disk_image(path.get_file()):
			continue
		var disk = A2Disk.new()
		if disk.open(path) and _intro_text(disk).contains("ULYSSES"):
			return true
	return false

static func _intro_text(disk: A2Disk) -> String:
	return ADLHiRes6._apple_text(disk.read_limited(INTRO[0], INTRO[1], INTRO[2], 1, LIMIT), 0)

func open(dir: String) -> bool:
	var others: Array[A2Disk] = []
	for path in ADLHiRes6.find_disk_images(dir):
		if not A2Disk.is_disk_image(path.get_file()):
			continue
		var disk = A2Disk.new()
		if not disk.open(path):
			errors.append("Can't read " + path.get_file())
			continue
		if not disks.has(0) and _intro_text(disk).contains("ULYSSES"):
			disks[0] = disk
		else:
			others.append(disk)
	if not disks.has(0):
		errors.append("The Ulysses boot disk (side A) was not found")
		return false
	if others.is_empty():
		errors.append("The Ulysses data disk (side B) was not found")
		return false
	disks[1] = others[0]
	intro = _intro_text(disks[0])
	_load()
	return not entries.is_empty()

func _boot(track: int, sector: int, offset: int, nsect: int) -> PackedByteArray:
	return disks[0].read_limited(track, sector, offset, nsect, LIMIT)

## Follow a 4-byte data pointer (track, sector, offset, sectors) into side B
func _pointer(buf: PackedByteArray, at: int) -> PackedByteArray:
	if at + 4 > buf.size():
		return PackedByteArray()
	var t = buf[at]
	var s = buf[at + 1]
	var o = buf[at + 2]
	var n = buf[at + 3]
	if t == 0 and s == 0 and o == 0 and n == 0:
		return PackedByteArray()
	return disks[1].read(t, s, o, n)

func _load() -> void:
	# Rooms: 14-byte records from the second one on (number, 6 exits, data
	# pointer, picture, current picture, first-time flag); rooms count from 1
	var rooms = _boot(0x04, 0xa, 0x0e, 9)
	for r in range(ROOMS):
		if (r + 1) * ROOM_RECORD > rooms.size():
			break
		var rec = rooms.slice(r * ROOM_RECORD, (r + 1) * ROOM_RECORD)
		var data = _pointer(rec, 7)
		if data.size() < 4:
			continue
		var desc_off = data.decode_u16(0)
		if desc_off < 4 or desc_off >= data.size():
			continue # room 121 does not exist (ScummVM's _brokenRooms)
		var desc = ADLHiRes6._apple_text(data, desc_off)
		for p in range((desc_off - 4) / 5):
			var at = 4 + p * 5
			var pic = _pointer(data, at + 1)
			if pic.is_empty():
				continue
			entries.append({"kind": "room", "label": "Room %d · Picture %d" % [r + 1, data[at]],
				"description": desc, "region": 0, "room": r + 1, "picture": data[at], "data": pic})

	# Shared pictures: number + pointer, FF ends
	var pics = _boot(0x09, 0x0, 0x80, 0)
	var k = 0
	while k + 5 <= pics.size() and pics[k] != 0xff:
		var pic = _pointer(pics, k + 1)
		if not pic.is_empty():
			entries.append({"kind": "picture", "label": "Shared picture %d" % pics[k],
				"description": "", "region": 0, "room": 0, "picture": pics[k], "data": pic})
		k += 5

	# Item pictures: number + pointer each; drawn over the room at the item's
	# position, here on their own. The first byte (a clear opcode) is skipped,
	# like AdlEngine_v2::drawItem does.
	var items = _boot(0x0d, 0xc, 0x05, 1)
	for i in range(ITEM_PICTURES):
		var pic = _pointer(items, i * 5 + 1)
		if pic.size() < 2:
			continue
		entries.append({"kind": "item", "label": "Item picture %d" % (i + 1),
			"description": "", "region": 0, "room": 0, "picture": i + 1, "data": pic.slice(1)})

## The screen for an entry, drawn on a white screen. Item pictures are moved
## to the middle of the screen (their coordinates are relative to the item).
func render(index: int) -> RefCounted:
	var e = entries[index]
	var screen = A2Hires.new()
	screen.fill_version = 2
	screen.clear(0xff)
	if e.kind == "item":
		screen.draw_picture(e.data, Vector2i(60, 70))
	else:
		screen.draw_picture(e.data)
	if not screen.warnings.is_empty():
		print("[ADL] %s: %s" % [e.label, ", ".join(screen.warnings)])
	return screen
