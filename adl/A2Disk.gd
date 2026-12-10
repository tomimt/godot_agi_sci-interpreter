class_name A2Disk
extends RefCounted
## Apple II 5.25" disk image, 35 tracks of 16 sectors (DOS 3.3). Reads .dsk/.do
## (sectors already in DOS order) and .nib (raw disk nibbles, 6656 bytes per
## track, 6-and-2 encoded sectors). Either way `data` ends up as a linear,
## DOS-ordered image: sector (t, s) lives at (t * 16 + s) * 256.
## Formats follow Beneath Apple DOS and ScummVM common/formats/disk_image.cpp.

const TRACKS = 35
const SECTORS = 16
const SECTOR_SIZE = 256
const NIB_TRACK_SIZE = 6656
const IMAGE_SIZE = TRACKS * SECTORS * SECTOR_SIZE

# Physical sector number (from the address field) -> DOS 3.3 logical sector
const RAW_TO_DOS = [0, 7, 14, 6, 13, 5, 12, 4, 11, 3, 10, 2, 9, 1, 8, 15]
const WRITE_62 = [
	0x96, 0x97, 0x9a, 0x9b, 0x9d, 0x9e, 0x9f, 0xa6, 0xa7, 0xab, 0xac, 0xad, 0xae, 0xaf, 0xb2, 0xb3,
	0xb4, 0xb5, 0xb6, 0xb7, 0xb9, 0xba, 0xbb, 0xbc, 0xbd, 0xbe, 0xbf, 0xcb, 0xcd, 0xce, 0xcf, 0xd3,
	0xd6, 0xd7, 0xd9, 0xda, 0xdb, 0xdc, 0xdd, 0xde, 0xdf, 0xe5, 0xe6, 0xe7, 0xe9, 0xea, 0xeb, 0xec,
	0xed, 0xee, 0xef, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf9, 0xfa, 0xfb, 0xfc, 0xfd, 0xfe, 0xff]

var path := ""
var data := PackedByteArray()
## Volume number from the sector address fields (.nib only), -1 if unknown
var volume := -1
var sectors_found := 0
var checksum_errors := 0

static var _read_62 := PackedInt32Array()

static func is_disk_image(file_name: String) -> bool:
	var ext = file_name.get_extension().to_lower()
	return ext == "dsk" or ext == "do" or ext == "nib"

func open(file_path: String) -> bool:
	path = file_path
	var raw = FileAccess.get_file_as_bytes(file_path)
	if raw.is_empty():
		printerr("[A2Disk] Can't read ", file_path)
		return false
	var ext = file_path.get_extension().to_lower()
	if ext == "nib":
		return _decode_nib(raw)
	if raw.size() != IMAGE_SIZE:
		printerr("[A2Disk] %s: unexpected size %d (expected %d)" % [file_path, raw.size(), IMAGE_SIZE])
		return false
	data = raw
	sectors_found = TRACKS * SECTORS
	return true

## Bytes from (track, sector) + offset onwards, continuing into the following
## sectors: nsect * 256 + 256 - offset bytes (ScummVM DiskImage::createReadStream).
func read(track: int, sector: int, offset: int, nsect: int) -> PackedByteArray:
	var start = (track * SECTORS + sector) * SECTOR_SIZE + offset
	var length = nsect * SECTOR_SIZE + SECTOR_SIZE - offset
	if start < 0 or start >= data.size():
		return PackedByteArray()
	return data.slice(start, mini(start + length, data.size()))

## Like read, but only the first `limit` sectors of each track hold data (games
## from 13-sector DOS 3.2 disks copied onto 16-sector images): the read goes on
## at sector 0 of the next track (ScummVM's sectorLimit)
func read_limited(track: int, sector: int, offset: int, nsect: int, limit: int) -> PackedByteArray:
	var length = nsect * SECTOR_SIZE + SECTOR_SIZE - offset
	var out := PackedByteArray()
	while out.size() < length and track < TRACKS:
		var start = (track * SECTORS + sector) * SECTOR_SIZE + offset
		var n = mini((limit - sector) * SECTOR_SIZE - offset, length - out.size())
		if n <= 0 or start + n > data.size():
			break
		out.append_array(data.slice(start, start + n))
		track += 1
		sector = 0
		offset = 0
	return out

func sector(track: int, sec: int) -> PackedByteArray:
	return read(track, sec, 0, 0)

## File names in the DOS 3.3 catalog (empty if the disk has none)
func catalog() -> PackedStringArray:
	var names := PackedStringArray()
	var vtoc = sector(17, 0)
	if vtoc.size() < SECTOR_SIZE:
		return names
	var t = vtoc[1]
	var s = vtoc[2]
	var seen = {}
	while (t != 0 or s != 0) and t < TRACKS and s < SECTORS and not seen.has(t * SECTORS + s):
		seen[t * SECTORS + s] = true
		var c = sector(t, s)
		for e in range(7):
			var o = 0x0B + e * 35
			if c[o] == 0 or c[o] == 0xFF:
				continue
			var name = ""
			for k in range(30):
				name += char(c[o + 3 + k] & 0x7F)
			names.append(name.strip_edges())
		t = c[1]
		s = c[2]
	return names

func _decode_nib(raw: PackedByteArray) -> bool:
	if _read_62.is_empty():
		_read_62.resize(256)
		_read_62.fill(-1)
		for i in range(WRITE_62.size()):
			_read_62[WRITE_62[i]] = i
	data.resize(IMAGE_SIZE)
	data.fill(0)
	var tracks = mini(TRACKS, raw.size() / NIB_TRACK_SIZE)
	for t in range(tracks):
		var base = t * NIB_TRACK_SIZE
		# Tracks are circular: append the start so fields crossing the end decode
		var tr = raw.slice(base, base + NIB_TRACK_SIZE)
		tr.append_array(raw.slice(base, base + 1024))
		var i = 0
		while i < NIB_TRACK_SIZE:
			if tr[i] != 0xD5 or tr[i + 1] != 0xAA or tr[i + 2] != 0x96:
				i += 1
				continue
			# Address field: volume, track, sector, checksum in 4-and-4 encoding
			var vol = ((tr[i + 3] << 1) | 1) & tr[i + 4]
			var phys = ((tr[i + 7] << 1) | 1) & tr[i + 8]
			# Data field follows within a few dozen nibbles
			var j = i + 11
			while j < i + 71 and not (tr[j] == 0xD5 and tr[j + 1] == 0xAA and tr[j + 2] == 0xAD):
				j += 1
			if j < i + 71 and phys < SECTORS:
				var sec = _decode_62(tr, j + 3)
				if not sec.is_empty():
					var at = (t * SECTORS + RAW_TO_DOS[phys]) * SECTOR_SIZE
					for k in range(SECTOR_SIZE):
						data[at + k] = sec[k]
					sectors_found += 1
					volume = vol
			i = j + 1
	if sectors_found == 0:
		printerr("[A2Disk] %s: no 16-sector data found" % path)
		return false
	return true

## 343 disk nibbles (342 data + checksum) -> 256 bytes, empty on a bad nibble
func _decode_62(tr: PackedByteArray, start: int) -> PackedByteArray:
	if start + 343 > tr.size():
		return PackedByteArray()
	var vals := PackedInt32Array()
	vals.resize(343)
	var last = 0
	for k in range(343):
		var v = _read_62[tr[start + k]]
		if v < 0:
			return PackedByteArray()
		last ^= v
		vals[k] = last
	if vals[342] != 0:
		checksum_errors += 1
	var out := PackedByteArray()
	out.resize(SECTOR_SIZE)
	for k in range(SECTOR_SIZE):
		# The low two bits of each byte are packed, bit-swapped, into the first 86 values
		var two = (vals[k % 86] >> ((k / 86) * 2)) & 3
		out[k] = ((vals[86 + k] << 2) | ((two & 1) << 1) | (two >> 1)) & 0xFF
	return out
