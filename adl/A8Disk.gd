class_name A8Disk
extends RefCounted
## Atari 8-bit disk image in ATR format: a 16-byte header (magic 0x0296, size in
## 16-byte paragraphs, sector size) followed by the sectors. Sectors are numbered
## from 1. On double density disks the first three sectors are still 128 bytes.

var path := ""
var sector_size := 128
## Everything after the header
var data := PackedByteArray()

static func is_disk_image(file_name: String) -> bool:
	return file_name.get_extension().to_lower() == "atr"

func open(file_path: String) -> bool:
	path = file_path
	var bytes = FileAccess.get_file_as_bytes(file_path)
	if bytes.size() < 16 + 128 or bytes.decode_u16(0) != 0x0296:
		return false
	sector_size = bytes.decode_u16(4)
	if sector_size != 128 and sector_size != 256:
		return false
	data = bytes.slice(16)
	return true

func sector_count() -> int:
	if sector_size == 128:
		return data.size() / 128
	return 3 + maxi(0, data.size() - 384) / 256

## One sector (1-based); empty if it is not on the disk
func sector(n: int) -> PackedByteArray:
	if n < 1 or n > sector_count():
		return PackedByteArray()
	if sector_size == 128 or n <= 3:
		return data.slice((n - 1) * 128, n * 128)
	return data.slice(384 + (n - 4) * 256, 384 + (n - 3) * 256)

## `count` sectors from `first`, back to back
func read_sectors(first: int, count: int) -> PackedByteArray:
	var out := PackedByteArray()
	for k in range(count):
		out.append_array(sector(first + k))
	return out
