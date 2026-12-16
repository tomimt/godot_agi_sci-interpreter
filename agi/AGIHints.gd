class_name AGIHints
extends RefCounted
## Game-state hints for the interpreter's Hints menu item. A game's hints are
## read from res://hints/<game id>.json (see hints/KQ1.json):
##
## { "hints": [ { "id": "...", "question": "...", "when": {conditions},
##                "levels": [level1, level2, level3] } ] }
##
## A level is a text, or a list of {"when": {conditions}, "text": "..."}
## variants of which the first whose conditions hold is used. Conditions all
## have to hold; any of them may be left out:
##   "flags_set": [n, ...]    flags that are set
##   "flags_clear": [n, ...]  flags that are not set
##   "has": ["name", ...]     inventory objects carried (OBJECT names, any case)
##   "has_not": ["name", ...] inventory objects not carried
##   "rooms": [n, ...]        the current room is one of these
##   "vars": {"n": value}     variables with exactly these values

const HINT_DIR = "res://hints"

var hints: Array = []

## Hints for a game id, or null when there are none
static func load_for(game_id: String) -> AGIHints:
	if game_id.strip_edges() == "":
		return null
	var path = HINT_DIR.path_join(game_id.strip_edges().validate_filename() + ".json")
	if not FileAccess.file_exists(path):
		return null
	var data = JSON.parse_string(FileAccess.get_file_as_string(path))
	if typeof(data) != TYPE_DICTIONARY or typeof(data.get("hints")) != TYPE_ARRAY:
		printerr("[hints] Can't read ", path)
		return null
	var h = AGIHints.new()
	for e in data.hints:
		if typeof(e) == TYPE_DICTIONARY and e.has("question") and typeof(e.get("levels")) == TYPE_ARRAY and not e.levels.is_empty():
			h.hints.append(e)
	print("[hints] %d hints from %s" % [h.hints.size(), path])
	return h if not h.hints.is_empty() else null

## The hints whose conditions hold in the interpreter's current state
func available(it) -> Array:
	var out = []
	for e in hints:
		if test(e.get("when", {}), it):
			out.append(e)
	return out

## The text of a hint level (0-based) in the current state
func level_text(e: Dictionary, level: int, it) -> String:
	var l = e.levels[clampi(level, 0, e.levels.size() - 1)]
	if typeof(l) == TYPE_STRING:
		return l
	if typeof(l) == TYPE_ARRAY:
		for v in l:
			if typeof(v) == TYPE_DICTIONARY and test(v.get("when", {}), it):
				return str(v.get("text", ""))
	return ""

static func test(cond: Dictionary, it) -> bool:
	for n in cond.get("flags_set", []):
		if it.flags[int(n) & 0xFF] == 0:
			return false
	for n in cond.get("flags_clear", []):
		if it.flags[int(n) & 0xFF] != 0:
			return false
	for name in cond.get("has", []):
		if not _carried(it, str(name)):
			return false
	for name in cond.get("has_not", []):
		if _carried(it, str(name)):
			return false
	var rooms: Array = cond.get("rooms", [])
	if not rooms.is_empty() and not rooms.has(float(it.vars[0])) and not rooms.has(it.vars[0]):
		return false
	var vs: Dictionary = cond.get("vars", {})
	for k in vs:
		if it.vars[int(k) & 0xFF] != int(vs[k]):
			return false
	return true

static func _carried(it, name: String) -> bool:
	var names = it.res.object_names
	for i in names.size():
		if names[i].to_lower() == name.to_lower():
			return i < it.object_locations.size() and it.object_locations[i] == 255
	return false
