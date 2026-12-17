class_name SCIFile
extends RefCounted
## SCI0 file kernel functions: FOpen/FPuts/FGets/FClose for the games' own
## files, and SaveGame/RestoreGame/GetSaveFiles/CheckSaveGame/RestartGame
## (ScummVM engines/sci/engine/kfile.cpp, file.cpp).
##
## Files and saved games live in user://saves/sci_<game>/. A file the game
## opens for reading is looked for there first, then in the game folder.
## A saved game (slotN.sav, compressed) holds a header {version, desc, game,
## time} and the state: SCIVM.save_state() (the heap and its bookkeeping) plus
## SCIKernel.save_state() (picture, priority bands, sounds, menus, synonyms).
## Restoring unwinds the VM (SCIVM.request_abort) and the game's replay method
## redraws the room, as in Sierra's interpreter.

const SAVE_VERSION = 1
const MAX_SAVES = 20
const NAME_LEN = 36
const SIGNAL = 0xFFFF
const MODE_OPEN_OR_FAIL = 1

var vm: SCIVM
var kernel
var _files := {} # handle -> {data: PackedByteArray, pos, out: FileAccess}
var _next_handle := 1

func _init(machine: SCIVM, k) -> void:
	vm = machine
	kernel = k

func save_dir() -> String:
	var game = vm.obj_name(vm.game_object).to_lower().validate_filename()
	var d = "user://saves/sci_%s" % game
	DirAccess.make_dir_recursive_absolute(d)
	return d

## A file name from the game, without any DOS drive or folder
static func _plain_name(s: String) -> String:
	s = s.replace("\\", "/")
	if s.contains(":"):
		s = s.substr(s.rfind(":") + 1)
	return s.get_file().to_lower().validate_filename()

# --- the games' own files ---------------------------------------------------------

## FOpen(name, mode): a handle, or FFFFh. Mode 1 reads, 0 and 2 (re)create.
func kFOpen(a: Array) -> int:
	var name = _plain_name(vm.read_str(a[0]))
	var mode = a[1] if a.size() > 1 else MODE_OPEN_OR_FAIL
	if name == "":
		return SIGNAL
	var f = {"data": PackedByteArray(), "pos": 0, "out": null}
	if mode == MODE_OPEN_OR_FAIL:
		var path = save_dir().path_join(name)
		if not FileAccess.file_exists(path):
			path = _game_file(name)
		if path == "":
			return SIGNAL
		f.data = FileAccess.get_file_as_bytes(path)
	else:
		f.out = FileAccess.open(save_dir().path_join(name), FileAccess.WRITE)
		if f.out == null:
			return SIGNAL
	var h = _next_handle
	_next_handle += 1
	_files[h] = f
	return h

## The game folder's file with this name, any case, or ""
func _game_file(name: String) -> String:
	var dir = vm.res.game_dir
	var d = DirAccess.open(dir)
	if d == null:
		return ""
	for f in d.get_files():
		if f.to_lower() == name:
			return dir.path_join(f)
	return ""

func kFClose(a: Array) -> int:
	var f = _files.get(a[0])
	if f != null:
		if f.out:
			f.out.close()
		_files.erase(a[0])
	return vm.acc

## FPuts(handle, string)
func kFPuts(a: Array) -> int:
	var f = _files.get(a[0])
	if f != null and f.out:
		f.out.store_buffer(vm.read_bytes(a[1]))
	return vm.acc

## FGets(buffer, max size, handle): a line without its line feed; the buffer, or 0 at the end
func kFGets(a: Array) -> int:
	var buf = a[0]
	var maxsize = a[1]
	var f = _files.get(a[2])
	if f == null or maxsize < 1:
		return 0
	var line = PackedByteArray()
	while f.pos < f.data.size() and line.size() < maxsize - 1:
		var c = f.data[f.pos]
		f.pos += 1
		if c == 0x0D:
			continue
		line.append(c)
		if c == 0x0A:
			break
	var n = line.size()
	if n > 0 and line[n - 1] == 0x0A:
		line.resize(n - 1)
	vm.write_bytes(buf, line)
	return buf if n > 0 else 0

# --- saved games ----------------------------------------------------------------------

func _slot_path(slot: int) -> String:
	return save_dir().path_join("slot%d.sav" % slot)

## The header of a saved game, or {} if it can't be used
func _read_header(path: String) -> Dictionary:
	var f = FileAccess.open_compressed(path, FileAccess.READ, FileAccess.COMPRESSION_ZSTD)
	if f == null:
		return {}
	var h = f.get_var()
	if not (h is Dictionary) or h.get("version", 0) != SAVE_VERSION:
		return {}
	return h

## SaveGame(game name, slot, description [, version])
func kSaveGame(a: Array) -> int:
	var slot = SCIVM.s16(a[1])
	if slot < 0:
		return 0
	var desc = vm.read_str(a[2]) if a.size() > 2 and a[2] else ""
	var game_version = vm.read_str(a[3]) if a.size() > 3 and a[3] else ""
	var f = FileAccess.open_compressed(_slot_path(slot), FileAccess.WRITE, FileAccess.COMPRESSION_ZSTD)
	if f == null:
		printerr("[SCI] Can't write %s" % _slot_path(slot))
		return 0
	f.store_var({"version": SAVE_VERSION, "desc": desc, "game_version": game_version,
		"time": Time.get_unix_time_from_system()})
	f.store_var({"vm": vm.save_state(), "kernel": kernel.save_state()})
	f.close()
	print("[SCI] Saved slot %d: %s" % [slot, desc])
	return 1

## RestoreGame(game name, slot [, version]): returns only on failure (nonzero)
func kRestoreGame(a: Array) -> int:
	var slot = SCIVM.s16(a[1])
	var path = _slot_path(slot)
	if _read_header(path).is_empty():
		printerr("[SCI] No saved game in slot %d" % slot)
		return 1
	var f = FileAccess.open_compressed(path, FileAccess.READ, FileAccess.COMPRESSION_ZSTD)
	f.get_var()
	var state = f.get_var()
	if not (state is Dictionary) or not state.has("vm"):
		return 1
	vm.pending_state = state
	vm.request_abort(SCIVM.ABORT_RESTORE)
	return 0

## The saved games, newest first: [[slot, header], ...]
func list_saves() -> Array:
	var out = []
	var d = DirAccess.open(save_dir())
	if d == null:
		return out
	for name in d.get_files():
		if name.begins_with("slot") and name.ends_with(".sav"):
			var slot = name.trim_prefix("slot").trim_suffix(".sav")
			if slot.is_valid_int():
				var h = _read_header(save_dir().path_join(name))
				if not h.is_empty():
					out.append([int(slot), h])
	out.sort_custom(func(x, y): return x[1].time > y[1].time)
	return out.slice(0, MAX_SAVES)

## GetSaveFiles(game name, names buffer, slots buffer): the number of saved games
func kGetSaveFiles(a: Array) -> int:
	var saves = list_saves()
	var names = a[1]
	var slots = a[2]
	for i in saves.size():
		var b = (saves[i][1].desc as String).to_ascii_buffer().slice(0, NAME_LEN - 1)
		var buf = PackedByteArray()
		buf.resize(NAME_LEN)
		buf.fill(0)
		for k in b.size():
			buf[k] = b[k]
		vm.write_bytes(names + i * NAME_LEN, buf, false)
		vm.ww(slots + i * 2, saves[i][0])
	vm.heap[names + saves.size() * NAME_LEN] = 0
	return saves.size()

## CheckSaveGame(game name, slot [, version]): 1 if the slot holds a usable save
func kCheckSaveGame(a: Array) -> int:
	return 0 if _read_header(_slot_path(SCIVM.s16(a[1]))).is_empty() else 1

func kRestartGame(_a: Array) -> int:
	vm.request_abort(SCIVM.ABORT_RESTART)
	return 0
