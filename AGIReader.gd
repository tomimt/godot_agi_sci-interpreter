extends RefCounted
class_name AGIReader

var file: FileAccess

func open_file(path: String) -> bool:
	if not FileAccess.file_exists(path):
		return false
	file = FileAccess.open(path, FileAccess.READ)
	return file != null

func read_u8() -> int:
	return file.get_8() if file else 0

func read_u16() -> int:
	if file:
		# AGI on aina Little-Endian. get_16() on yleensä ok, 
		# mutta get_8 yhdistelmä on pomminvarma:
		var low = file.get_8()
		var high = file.get_8()
		return (high << 8) | low
	return 0
	
# TÄMÄ PUUTTUI:
func read_bytes(count: int) -> PackedByteArray:
	if file:
		return file.get_buffer(count)
	return PackedByteArray()

func seek(pos: int):
	if file:
		file.seek(pos)

func is_eof() -> bool:
	return file.get_position() >= file.get_length() if file else true

func close():
	if file: file.close()
