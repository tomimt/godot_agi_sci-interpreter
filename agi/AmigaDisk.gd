class_name AmigaDisk
extends RefCounted
## Reads files from Amiga .adf disk images (AmigaDOS OFS/FFS, 512-byte blocks,
## root block in the middle of the disk). Used to load Amiga AGI games
## straight from their disks.

const BLOCK = 512
const T_HEADER = 2
const ST_USERDIR = 2
const ST_FILE = -3

var data := PackedByteArray()
var ffs := false # Fast File System: data blocks hold 512 bytes, no header
var root := 880

func open(path: String) -> bool:
	data = FileAccess.get_file_as_bytes(path)
	if data.size() < BLOCK * 4 or data.size() % BLOCK != 0:
		printerr("[ADF] Not a disk image: ", path)
		return false
	if data[0] != 0x44 or data[1] != 0x4F or data[2] != 0x53: # "DOS"
		printerr("[ADF] Not an AmigaDOS disk: ", path)
		return false
	ffs = (data[3] & 1) == 1
	root = data.size() / BLOCK / 2
	if _u32(root, 0) != T_HEADER or _s32(root, BLOCK - 4) != 1:
		printerr("[ADF] Bad root block in ", path)
		return false
	return true

func _u32(block: int, off: int) -> int:
	var p = block * BLOCK + off
	if block < 0 or p + 4 > data.size():
		return 0
	return (data[p] << 24) | (data[p + 1] << 16) | (data[p + 2] << 8) | data[p + 3]

func _s32(block: int, off: int) -> int:
	var v = _u32(block, off)
	return v - 0x100000000 if v >= 0x80000000 else v

func _name(block: int) -> String:
	var p = block * BLOCK + 432
	var n = mini(data[p], 30)
	return data.slice(p + 1, p + 1 + n).get_string_from_ascii()

## All files on the disk: path ("Data/vol.0") -> header block
func list_files() -> Dictionary:
	var files := {}
	_walk(root, "", files, {})
	return files

func _walk(dir_block: int, path: String, files: Dictionary, seen: Dictionary) -> void:
	for i in range(72): # hash table
		var h = _u32(dir_block, 24 + i * 4)
		while h != 0 and not seen.has(h) and h * BLOCK < data.size():
			seen[h] = true
			var st = _s32(h, BLOCK - 4)
			if st == ST_USERDIR:
				_walk(h, path + _name(h) + "/", files, seen)
			elif st == ST_FILE:
				files[path + _name(h)] = h
			h = _u32(h, BLOCK - 16) # hash chain

## Contents of the file whose header is at block h
func read_file(h: int) -> PackedByteArray:
	var size = _u32(h, 324)
	var out := PackedByteArray()
	var hdr = h
	var guard = 0
	while hdr != 0 and out.size() < size and guard < 4096:
		guard += 1
		# Data block pointers run backwards from offset 308
		for i in range(mini(_u32(hdr, 8), 72)):
			var blk = _u32(hdr, 308 - i * 4)
			if blk <= 0 or (blk + 1) * BLOCK > data.size():
				break
			if ffs:
				out.append_array(data.slice(blk * BLOCK, (blk + 1) * BLOCK))
			else:
				var n = mini(_u32(blk, 12), BLOCK - 24)
				out.append_array(data.slice(blk * BLOCK + 24, blk * BLOCK + 24 + n))
		hdr = _u32(hdr, BLOCK - 8) # extension block
	if out.size() > size:
		out.resize(size)
	return out

## .adf images in dir, cleanest dumps first (fewest "[...]" tags), then by name
static func find_images(dir: String) -> PackedStringArray:
	var da = DirAccess.open(dir)
	if da == null:
		return PackedStringArray()
	var names = []
	for f in da.get_files():
		if f.to_lower().ends_with(".adf"):
			names.append(f)
	names.sort_custom(func(a, b):
		var ta = a.count("[")
		var tb = b.count("[")
		return ta < tb if ta != tb else a < b)
	var out := PackedStringArray()
	for f in names:
		out.append(dir.path_join(f))
	return out

## Every file on the .adf images in dir, by lowercase file name (folders
## dropped). When several disks hold the same name, the first image wins.
static func load_files(dir: String) -> Dictionary:
	var files := {}
	for path in find_images(dir):
		var disk = AmigaDisk.new()
		if not disk.open(path):
			continue
		var listing = disk.list_files()
		for p in listing:
			var key = p.get_file().to_lower()
			if not files.has(key):
				files[key] = disk.read_file(listing[p])
	return files
