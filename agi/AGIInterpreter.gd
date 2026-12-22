class_name AGIInterpreter
extends RefCounted
## AGI v2 interpreter: runs a game's LOGIC scripts and maintains the screen
## state (picture, animated objects, text) as palette-index buffers.
##
## Behaviour follows the original interpreter as documented by ScummVM
## (engines/agi: cycle.cpp, op_cmd.cpp, op_test.cpp, checks.cpp, motion.cpp,
## view.cpp, sprite.cpp, text.cpp). The host node calls tick() every frame,
## feeds keys with push_key() and draws render_screen().
##
## Commands that wait for the player (print, get.string, status, ...) suspend
## the script: the logic call stack is kept explicitly, so execution resumes on
## a later frame exactly where it stopped.

signal quit_requested
signal shake_requested(count: int)

# --- Constants ----------------------------------------------------------------

const SCRIPT_WIDTH = 160
const SCRIPT_HEIGHT = 168
const SCREEN_W = 320
const SCREEN_H = 200
const MAX_OBJECTS = 256
const TEXT_COLS = 40
const TEXT_ROWS = 25
const WINDOW_HEIGHT_MAX = 20
const EGO_OWNED = 0xFF

# Variables
const V_ROOM = 0
const V_PREV_ROOM = 1
const V_BORDER_EGO = 2
const V_SCORE = 3
const V_BORDER_OBJ_NR = 4
const V_BORDER_OBJ = 5
const V_EGO_DIR = 6
const V_MAX_SCORE = 7
const V_FREE_PAGES = 8
const V_WORD_NOT_FOUND = 9
const V_TIME_DELAY = 10
const V_SECONDS = 11
const V_MINUTES = 12
const V_HOURS = 13
const V_DAYS = 14
const V_EGO_VIEW = 16
const V_KEY = 19
const V_COMPUTER = 20
const V_WINDOW_TIMER = 21
const V_SOUNDGEN = 22
const V_MAX_INPUT = 24
const V_SEL_ITEM = 25
const V_MONITOR = 26

# Flags
const FL_EGO_WATER = 0
const FL_EGO_INVISIBLE = 1
const FL_ENTERED_CLI = 2
const FL_EGO_TOUCHED_P2 = 3
const FL_SAID_ACCEPTED = 4
const FL_NEW_ROOM_EXEC = 5
const FL_RESTART_GAME = 6
const FL_SOUND_ON = 9
const FL_LOGIC_ZERO_FIRST = 11
const FL_RESTORE_JUST_RAN = 12
const FL_STATUS_SELECTS = 13
const FL_MENUS_ACCESSIBLE = 14
const FL_OUTPUT_MODE = 15
const FL_AUTO_RESTART = 16

# Screen object flags
const F_DRAWN = 0x0001
const F_IGNORE_BLOCKS = 0x0002
const F_FIXED_PRIORITY = 0x0004
const F_IGNORE_HORIZON = 0x0008
const F_UPDATE = 0x0010
const F_CYCLING = 0x0020
const F_ANIMATED = 0x0040
const F_MOTION = 0x0080
const F_ON_WATER = 0x0100
const F_IGNORE_OBJECTS = 0x0200
const F_UPDATE_POS = 0x0400
const F_ON_LAND = 0x0800
const F_DONT_UPDATE = 0x1000
const F_FIX_LOOP = 0x2000
const F_DIDNT_MOVE = 0x4000

enum Motion { NORMAL, WANDER, FOLLOW_EGO, MOVE_OBJ, EGO }
enum Cycle { NORMAL, END_OF_LOOP, REV_LOOP, REVERSE }

# AGI key codes (PC BIOS style)
const AGI_KEY_BACKSPACE = 0x08
const AGI_KEY_ENTER = 0x0D
const AGI_KEY_ESCAPE = 0x1B
const AGI_KEY_UP = 0x4800
const AGI_KEY_DOWN = 0x5000
const AGI_KEY_LEFT = 0x4B00
const AGI_KEY_RIGHT = 0x4D00
const AGI_KEY_STATIONARY = 0x4C00
const AGI_KEY_UP_LEFT = 0x4700
const AGI_KEY_UP_RIGHT = 0x4900
const AGI_KEY_DOWN_LEFT = 0x4F00
const AGI_KEY_DOWN_RIGHT = 0x5100

const DIR_DX = [0, 0, 1, 1, 1, 0, -1, -1, -1]
const DIR_DY = [0, -1, -1, 0, 1, 1, 1, 0, -1]
const LOOP_TABLE_2 = [4, 4, 0, 0, 0, 4, 1, 1, 1]
const LOOP_TABLE_4 = [4, 3, 0, 0, 0, 2, 1, 1, 1]

# Waiting states ("inner loops" of the original interpreter)
enum Wait { NONE, MESSAGE, ANY_KEY, STRING, NUMBER, INVENTORY, MENU, CONFIRM, SAVE_DIALOG, HINTS }

# --- Screen objects -----------------------------------------------------------

class ScreenObj:
	var nr := 0
	var x := 0
	var y := 0
	var x_prev := 0
	var y_prev := 0
	var x_size := 0
	var y_size := 0
	var view_nr := 0
	var view: Dictionary = {}
	var loop_nr := 0
	var loop_count := 0
	var cel_nr := 0
	var cel_count := 0
	var cel: Dictionary = {}
	var priority := 0
	var flags := 0
	var step_size := 1
	var step_time := 1
	var step_time_count := 1
	var cycle_time := 1
	var cycle_time_count := 1
	var direction := 0
	var motion := Motion.NORMAL
	var cycle := Cycle.NORMAL
	var loop_flag := 0
	## The end.of.loop / reverse.loop flag won't be set (see _motion_activated)
	var ignore_loop_flag := false
	var wander_count := 0
	var follow_step_size := 0
	var follow_flag := 0
	var follow_count := 0
	var move_x := 0
	var move_y := 0
	var move_step_size := 0
	var move_flag := 0

	func has_view() -> bool:
		return not view.is_empty()

# --- State --------------------------------------------------------------------

var res: AGIResources
var rng := RandomNumberGenerator.new()
var game_id := ""

var vars := PackedByteArray()
var flags := PackedByteArray()
var strings: PackedStringArray = []
var object_locations := PackedByteArray()
var objs: Array[ScreenObj] = []

var controller_keys: Array = [] # [keycode, slot]
var controller_occurred := PackedByteArray()
var _pending_controllers := PackedInt32Array() # pressed during a wait, for the next cycle

var horizon := 36
var player_control := false
var block_active := false
var block_x1 := 0
var block_y1 := 0
var block_x2 := 0
var block_y2 := 0

# Picture (with add.to.pic) and the composite with sprites
var pic_vis := PackedByteArray()
var pic_pri := PackedByteArray()
var comp_vis := PackedByteArray()
var comp_pri := PackedByteArray()
var shown_vis := PackedByteArray() # what the player currently sees in the game area
var picture_shown := false
var show_priority_screen := false
var _decoder := AGIPictureDecoder.new()

# High-resolution picture (hires_scale > 1, set before start()). The game logic
# keeps using the exact 160x168 buffers; the hi-res picture is only for display:
# render_screen() marks game-area pixels that still show the bare picture with
# HIRES_MARK, and the front end draws shown_hi there.
const HIRES_MARK = 16
# OVERLAY_MARK + color: bare-picture pixel that an overlay.pic changed, while a
# replacement image is shown. The front end draws the overlay's own image there,
# if it has one, otherwise the original art (hi-res if there is a hi-res picture).
const OVERLAY_MARK = 32
var hires_scale := 1
var pic_hi := PackedByteArray() # (160*s)x(168*s) visual indices
var pic_raw := PackedByteArray() # pic_vis as decoded, without add.to.pic (unless a later overlay drew over it)
var pic_over := PackedByteArray() # 1 where an overlay.pic changed the picture since draw.pic
var shown_over := PackedByteArray()
var shown_hi := PackedByteArray()
var shown_raw := PackedByteArray()
var hires_version := 0 # bumped when shown_hi changes
# Replacement pictures (hr_views/picture_<nr>.*, see AGIResources): when on and
# the shown picture has one, shown_pic_image is its number and render_screen()
# marks the bare-picture pixels with HIRES_MARK as for the hi-res picture. The
# image stands for the picture of draw.pic; pixels later overlays (overlay.pic)
# change are marked OVERLAY_MARK + color. shown_over_image is the last overlay
# picture that has an image (drawn over them, or blended by its alpha), or -1.
var replace_pictures := false
var shown_pic_image := -1
var shown_over_image := -1
# Replacement views (hr_views/view_<nr>.*, see AGIResources): sprites whose cel
# has a replacement are not drawn into comp_vis. comp_mask (160x168) holds
# object nr + 1 where such a sprite is visible (same priority and control line
# tests as the original cel) and comp_sprites lists them as {id, img, x, y, w, h}
# (y = top row). render_screen() copies the shown ones to sprite_mask, cleared
# under text and windows, for the front end to draw the images through.
var replace_views := false
var comp_mask := PackedByteArray()
var comp_sprites: Array = []
var shown_mask := PackedByteArray()
var shown_sprites: Array = []
var sprite_mask := PackedByteArray()
# High-resolution text: render_screen() draws only the cell backgrounds of
# printable ASCII characters and lists the characters in text_glyphs
# (fb index of the cell's top-left pixel -> Vector2i(char, fg color)), for the
# front end to draw with a scalable font. Other characters stay bitmaps.
var hires_text := false
var text_glyphs := {}
# How the current picture was built, replayed on restore:
# ["draw", nr], ["overlay", nr], ["add", [view, loop, cel, x, y, pri, border]]
var _pic_log: Array = []

# Logic execution
var _stack_logic := PackedInt32Array()
var _stack_ip := PackedInt32Array()
var _scan_start := {} # logic nr -> start ip
var _exit_all_logics := false
var _cycle_active := false # logic 0 is running (possibly suspended)

# Parser
var ego_words: Array = [] # [word, id]
var last_input := ""

# Text screen: one cell per character; -1 = transparent (graphics show through)
var t_char := PackedInt32Array()
var t_fg := PackedByteArray()
var t_bg := PackedByteArray()
# Game-area pixels (160x168) where a sprite was shown after the text cell there
# was written. Text goes straight to the screen in AGI, and showing a sprite
# copies its rectangle from the game screen, so the sprite covers that text
# until the cell is written again (Police Quest's newspaper: its pictures are
# objects drawn over a clear.text.rect page).
var text_hidden := PackedByteArray()
var _any_text_hidden := false
var text_fg := 15
var text_bg := 0
var cur_row := 0
var cur_col := 0
var _reset_col := 0
var gfx_mode := true
var game_row := 1
var prompt_row := 22
var status_row := 0
var status_enabled := false
var prompt_enabled := false
var prompt_text := ""
var cursor_char := "_"

# Message window overlay: {x, y, w, h, cells: [[row, col, ch]]}
var window := {}
var _window_timer := 0.0
var _window_cancelled := false

# Menu
var menus: Array = [] # {name, col, items: [{text, slot, enabled}]}
var menu_submitted := false
## Hints menu item (AGIHints, res://hints/<game id>.json): its menu slot, the
## loaded hints and, per hint id, the highest level the player has seen (0-based)
const HINT_SLOT = -2
var _hints: AGIHints = null
var _hints_for = null # game id the hints were loaded for
var hint_levels := {}
var _menu_cur := 0
var _menu_item := 0
var _menu_pending := false
var menu_overlay: Array = [] # [row, col, text, fg, bg]
var menu_box := {}

# Waiting
var wait_state := Wait.NONE
var _wait_resume_logic := false
var _wait_data := {}
var _input_string := ""
var _input_max := 0
var _inv_items: Array = []
var _inv_active := 0
var show_obj := {} # temporary view shown by show.obj

# Sound. sound_mode is set before start(). The host either pulls audio from
# `sound` (and sets audio_driven) or tick() advances it silently.
var sound := AGISound.new()
var sound_mode := AGISound.Mode.TANDY
var audio_driven := false
var _sound_flag := -1 # flag to set when the playing sound ends

# Timing
var _cycle_timer := 0.0
var _clock_timer := 0.0
var _key_queue: Array = []
var _restart_pending := false
var _initialized := false

# --- Setup --------------------------------------------------------------------

func start(resources: AGIResources) -> void:
	res = resources
	rng.randomize()
	_init_game(false)

func _init_game(restart: bool) -> void:
	vars.resize(256)
	vars.fill(0)
	flags.resize(256)
	flags.fill(0)
	strings = PackedStringArray()
	strings.resize(25)
	object_locations = res.object_rooms.duplicate()
	hint_levels = {}
	# Games skip their setup (set.key, set.menu) when restart.game sets the restart
	# flag, so key mappings and the menu survive a restart, as in ScummVM
	if not restart:
		controller_keys = []
	controller_occurred.resize(256)
	controller_occurred.fill(0)
	objs.clear()
	for i in range(MAX_OBJECTS):
		var o = ScreenObj.new()
		o.nr = i
		objs.append(o)
	_scan_start = {}
	if restart:
		# restart.game enables every menu item again (ScummVM itemEnableAll)
		for m in menus:
			for item in m.items:
				item.enabled = true
	else:
		menus = []
		menu_submitted = false

	pic_vis.resize(SCRIPT_WIDTH * SCRIPT_HEIGHT)
	pic_vis.fill(0)
	pic_pri.resize(SCRIPT_WIDTH * SCRIPT_HEIGHT)
	pic_pri.fill(4)
	comp_vis = pic_vis.duplicate()
	comp_pri = pic_pri.duplicate()
	shown_vis = pic_vis.duplicate()
	picture_shown = false
	if hires_scale > 1:
		var hi = AGIHiresPicture.new()
		hi.scale = hires_scale
		_decoder = hi
	pic_hi = PackedByteArray()
	shown_hi = PackedByteArray()
	shown_raw = PackedByteArray()
	pic_over = PackedByteArray()
	shown_over = PackedByteArray()
	shown_pic_image = -1
	shown_over_image = -1
	hires_version += 1
	_pic_log = []

	t_char.resize(TEXT_COLS * TEXT_ROWS)
	t_char.fill(-1)
	_clear_text_hidden()
	t_fg.resize(TEXT_COLS * TEXT_ROWS)
	t_bg.resize(TEXT_COLS * TEXT_ROWS)
	text_fg = 15
	text_bg = 0
	window = {}
	wait_state = Wait.NONE

	# runGame / playGame initialisation
	_set_var(V_COMPUTER, 0) # PC
	_set_var(V_SOUNDGEN, 3 if sound_mode == AGISound.Mode.TANDY else 1) # kAgiSoundTandy / kAgiSoundPC
	sound.mode = sound_mode
	sound.stop()
	sound.finished = false
	_sound_flag = -1
	_set_var(V_MONITOR, 3) # EGA
	_set_var(V_FREE_PAGES, 180)
	_set_var(V_MAX_INPUT, 38)
	prompt_enabled = false
	horizon = 36
	player_control = false
	_set_flag(FL_LOGIC_ZERO_FIRST, true)
	_set_flag(FL_NEW_ROOM_EXEC, true)
	_set_flag(FL_SOUND_ON, true)
	if restart:
		_set_flag(FL_RESTART_GAME, true)
	gfx_mode = true
	game_row = 1
	prompt_row = 22
	status_row = 0
	status_enabled = false
	_stack_logic.clear()
	_stack_ip.clear()
	_cycle_active = false
	_initialized = true

# --- Host interface -------------------------------------------------------------

## Advance the game by delta seconds. Returns true if the screen may have changed.
func tick(delta: float) -> bool:
	if not _initialized:
		return false
	_update_clock(delta)
	sound.muted = not _get_flag(FL_SOUND_ON)
	if not audio_driven and sound.playing:
		sound.advance(delta)
	_check_sound_end()

	if _restart_pending:
		_restart_pending = false
		_init_game(true)

	if wait_state != Wait.NONE:
		var changed = not _key_queue.is_empty()
		_process_wait_keys()
		if wait_state == Wait.MESSAGE and _window_timer > 0.0:
			_window_timer -= delta
			if _window_timer <= 0.0:
				_finish_wait()
				changed = true
		if wait_state != Wait.NONE:
			return changed

	if _cycle_active:
		# Logic was suspended by a waiting command and can now continue
		_continue_cycle()
		return true

	if _menu_pending:
		_menu_pending = false
		_open_menu()
		return true

	_process_keys()
	var delay = vars[V_TIME_DELAY] * 0.05
	if delay <= 0.0:
		delay = 0.025
	_cycle_timer += delta
	if _cycle_timer < delay:
		return false
	_cycle_timer = 0.0 if _cycle_timer > delay * 4 else _cycle_timer - delay
	_begin_cycle()
	return true

func push_key(key: int) -> void:
	if key != 0:
		_key_queue.append(key)

func _update_clock(delta: float) -> void:
	_clock_timer += delta
	while _clock_timer >= 1.0:
		_clock_timer -= 1.0
		var s = vars[V_SECONDS] + 1
		if s >= 60:
			s = 0
			var m = vars[V_MINUTES] + 1
			if m >= 60:
				m = 0
				var h = vars[V_HOURS] + 1
				if h >= 24:
					h = 0
					vars[V_DAYS] = (vars[V_DAYS] + 1) & 0xFF
				vars[V_HOURS] = h
			vars[V_MINUTES] = m
		vars[V_SECONDS] = s

# --- Variables, flags ---------------------------------------------------------

func _set_var(n: int, v: int) -> void:
	vars[n & 0xFF] = v & 0xFF

func _get_var(n: int) -> int:
	return vars[n & 0xFF]

func _set_flag(n: int, v: bool) -> void:
	flags[n & 0xFF] = 1 if v else 0

func _get_flag(n: int) -> bool:
	return flags[n & 0xFF] != 0

# --- Cycle ----------------------------------------------------------------------

func _process_keys() -> void:
	# processAGIEvents(): controllers / ego direction / var 19 / prompt
	while not _key_queue.is_empty():
		var key = _key_queue.pop_front()
		if not _handle_controller(key):
			_set_var(V_KEY, key & 0xFF)
			if prompt_enabled:
				_prompt_key_press(key)

func _handle_controller(key: int) -> bool:
	for m in controller_keys:
		if m[0] == key:
			controller_occurred[m[1]] = 1
			return true
	var new_dir = 0
	match key:
		AGI_KEY_UP: new_dir = 1
		AGI_KEY_UP_RIGHT: new_dir = 2
		AGI_KEY_RIGHT: new_dir = 3
		AGI_KEY_DOWN_RIGHT: new_dir = 4
		AGI_KEY_DOWN: new_dir = 5
		AGI_KEY_DOWN_LEFT: new_dir = 6
		AGI_KEY_LEFT: new_dir = 7
		AGI_KEY_UP_LEFT: new_dir = 8
	if new_dir != 0 or key == AGI_KEY_STATIONARY:
		var ego = objs[0]
		if ego.direction == new_dir:
			_set_var(V_EGO_DIR, 0)
		else:
			_set_var(V_EGO_DIR, new_dir)
		if player_control:
			ego.motion = Motion.NORMAL
		return true
	return false

func _begin_cycle() -> void:
	var ego = objs[0]
	if not player_control:
		_set_var(V_EGO_DIR, ego.direction)
	else:
		ego.direction = _get_var(V_EGO_DIR)
	_check_all_motions()
	_cycle_score = _get_var(V_SCORE)
	_cycle_sound = _get_flag(FL_SOUND_ON)
	_exit_all_logics = false
	_cycle_active = true
	_push_logic(0)
	_continue_cycle()

var _cycle_score := 0
var _cycle_sound := false

func _continue_cycle() -> void:
	while true:
		var r = _run()
		if r == RUN_SUSPENDED:
			return
		if _restart_pending:
			_stack_logic.clear()
			_stack_ip.clear()
			_cycle_active = false
			return
		if r == RUN_NEW_ROOM:
			_set_var(V_WORD_NOT_FOUND, 0)
			_set_var(V_BORDER_OBJ, 0)
			_set_var(V_BORDER_OBJ_NR, 0)
			_cycle_score = _get_var(V_SCORE)
			_set_flag(FL_ENTERED_CLI, false)
			_exit_all_logics = false
			controller_occurred.fill(0)
			_push_logic(0)
			continue
		break
	_cycle_active = false
	controller_occurred.fill(0)
	for c in _pending_controllers:
		controller_occurred[c] = 1
	_pending_controllers.clear()
	var ego = objs[0]
	ego.direction = _get_var(V_EGO_DIR)
	if _get_var(V_SCORE) != _cycle_score or _get_flag(FL_SOUND_ON) != _cycle_sound:
		_status_draw()
	_set_var(V_BORDER_OBJ, 0)
	_set_var(V_BORDER_OBJ_NR, 0)
	_set_flag(FL_NEW_ROOM_EXEC, false)
	_set_flag(FL_RESTART_GAME, false)
	_set_flag(FL_RESTORE_JUST_RAN, false)
	if gfx_mode:
		_update_screen_obj_table()
	_compose()
	_set_flag(FL_ENTERED_CLI, false)
	_set_flag(FL_SAID_ACCEPTED, false)
	_set_var(V_WORD_NOT_FOUND, 0)
	_set_var(V_KEY, 0)

func _new_room(room: int) -> void:
	# new.room stops the sound (ScummVM newRoom: _sound->stopSound()), so intro
	# music ends when the game moves on, even if the logic doesn't stop it
	_stop_sound()
	for o in objs:
		o.flags &= ~(F_ANIMATED | F_DRAWN)
		o.flags |= F_UPDATE
		o.step_time = 1
		o.step_time_count = 1
		o.cycle_time = 1
		o.cycle_time_count = 1
		o.step_size = 1
	player_control = true
	block_active = false
	horizon = 36
	_set_var(V_PREV_ROOM, _get_var(V_ROOM))
	_set_var(V_ROOM, room)
	_set_var(V_BORDER_OBJ, 0)
	_set_var(V_BORDER_OBJ_NR, 0)
	var ego = objs[0]
	_set_var(V_EGO_VIEW, ego.view_nr)
	match _get_var(V_BORDER_EGO):
		1: ego.y = SCRIPT_HEIGHT - 1
		2: ego.x = 0
		3: ego.y = horizon + 1
		4: ego.x = SCRIPT_WIDTH - ego.x_size
	_set_var(V_BORDER_EGO, 0)
	_set_flag(FL_NEW_ROOM_EXEC, true)
	_exit_all_logics = true
	_status_draw()
	_prompt_redraw()

# --- Logic execution --------------------------------------------------------------

const RUN_DONE = 0
const RUN_NEW_ROOM = 1
const RUN_SUSPENDED = 2
const CMD_CONTINUE = 0
const CMD_CALL = 1
const CMD_SUSPEND = 2

func _push_logic(nr: int) -> void:
	_stack_logic.append(nr)
	_stack_ip.append(_scan_start.get(nr, 2))

func _cur_logic_nr() -> int:
	return _stack_logic[_stack_logic.size() - 1] if not _stack_logic.is_empty() else 0

func _logic_texts(nr: int) -> PackedStringArray:
	var lg = res.get_logic(nr)
	return lg.texts if not lg.is_empty() else PackedStringArray()

func _message(nr: int) -> String:
	var texts = _logic_texts(_cur_logic_nr())
	if nr >= 1 and nr <= texts.size():
		return texts[nr - 1]
	return ""

# Busy-wait detection. Logic can poll in a loop, e.g. "1140: if (!have.key) goto
# 1140" (KQ1 throne room). The original interpreter read the keyboard inside
# have.key; here keys only arrive between ticks, so such a loop would hang. When a
# backward goto closes a loop around a have.key that found nothing (or after very
# many backward jumps), the logic is suspended and resumes there on the next tick.
const MAX_BACK_JUMPS = 20000
var _cur_if_ip := -1
var _key_poll_logic := -1
var _key_poll_ip := -1
var _back_jumps := 0

func _run() -> int:
	_key_poll_logic = -1
	_back_jumps = 0
	while not _stack_logic.is_empty():
		var top = _stack_logic.size() - 1
		var nr = _stack_logic[top]
		var lg = res.get_logic(nr)
		if lg.is_empty():
			printerr("[AGI] Logic %d not found" % nr)
			_stack_logic.remove_at(top)
			_stack_ip.remove_at(top)
			continue
		var code: PackedByteArray = lg.code
		var size: int = lg.size
		var ip = _stack_ip[top]
		var switch_frame = false
		while ip < size:
			var op = code[ip]
			ip += 1
			if op == 0x00: # return
				ip = size
				break
			elif op == 0xFF: # if
				_cur_if_ip = ip - 1
				ip = _test_if(code, ip)
				if _key_poll_ip == _cur_if_ip and _key_poll_logic == -2:
					_key_poll_logic = nr
			elif op == 0xFE: # goto
				var off = code.decode_s16(ip)
				ip += 2 + off
				if off < 0:
					_back_jumps += 1
					if (_key_poll_logic == nr and ip <= _key_poll_ip) or _back_jumps > MAX_BACK_JUMPS:
						_stack_ip[top] = ip
						return RUN_SUSPENDED
			else:
				if op >= AGIOpcodes.COMMANDS.size():
					printerr("[AGI] Illegal opcode %X in logic %d at %d" % [op, nr, ip - 1])
					ip = size
					break
				var argc = AGIOpcodes.COMMANDS[op][1].length()
				var p = code.slice(ip, ip + argc)
				ip += argc
				_stack_ip[top] = ip # saved first: call and suspend resume from here
				var r = _command(op, p)
				if _exit_all_logics:
					_stack_logic.clear()
					_stack_ip.clear()
					return RUN_NEW_ROOM
				if r == CMD_CALL:
					switch_frame = true
					break
				if r == CMD_SUSPEND:
					return RUN_SUSPENDED
		if switch_frame:
			continue
		# Logic finished (return or end of code)
		_stack_logic.remove_at(top)
		_stack_ip.remove_at(top)
	return RUN_DONE

func _test_if(code: PackedByteArray, ip: int) -> int:
	var not_mode = false
	var or_mode = false
	var result = true
	while true:
		var op = code[ip]
		ip += 1
		if op == 0xFC:
			if or_mode:
				ip = _skip_tests_until(code, ip, 0xFF)
				result = false
				break
			or_mode = true
			continue
		elif op == 0xFD:
			not_mode = true
			continue
		elif op == 0x00 or op == 0xFF:
			break
		var tr = _test(op, code, ip)
		ip = _skip_test(code, ip, op)
		if not_mode:
			tr = not tr
		not_mode = false
		if or_mode:
			if tr:
				ip = _skip_tests_until(code, ip, 0xFC)
				or_mode = false
		else:
			result = result and tr
			if not result:
				ip = _skip_tests_until(code, ip, 0xFF)
				break
	if result:
		return ip + 2
	return ip + code.decode_u16(ip) + 2

func _skip_test(code: PackedByteArray, ip: int, op: int) -> int:
	if op >= 0xFC:
		return ip
	if op == 0x0E: # said
		return ip + code[ip] * 2 + 1
	if op < AGIOpcodes.TESTS.size():
		return ip + AGIOpcodes.TESTS[op][1].length()
	return ip

func _skip_tests_until(code: PackedByteArray, ip: int, v: int) -> int:
	while ip < code.size():
		var op = code[ip]
		ip += 1
		if op == v:
			return ip
		ip = _skip_test(code, ip, op)
	return ip

func _test(op: int, c: PackedByteArray, ip: int) -> bool:
	match op:
		0x01: return _get_var(c[ip]) == c[ip + 1]
		0x02: return _get_var(c[ip]) == _get_var(c[ip + 1])
		0x03: return _get_var(c[ip]) < c[ip + 1]
		0x04: return _get_var(c[ip]) < _get_var(c[ip + 1])
		0x05: return _get_var(c[ip]) > c[ip + 1]
		0x06: return _get_var(c[ip]) > _get_var(c[ip + 1])
		0x07: return _get_flag(c[ip])
		0x08: return _get_flag(_get_var(c[ip]))
		0x09: return _obj_location(c[ip]) == EGO_OWNED
		0x0A: return _obj_location(c[ip]) == _get_var(c[ip + 1])
		0x0B: return _test_box(c, ip, 0)
		0x0C: return controller_occurred[c[ip]] != 0
		0x0D: return _test_have_key()
		0x0E: return _test_said(c, ip)
		0x0F: return _compare_strings(c[ip], c[ip + 1])
		0x10: return _test_box(c, ip, 1)
		0x11: return _test_box(c, ip, 2)
		0x12: return _test_box(c, ip, 3)
	return false

func _test_box(c: PackedByteArray, ip: int, mode: int) -> bool:
	var o = objs[c[ip]]
	var x1 = c[ip + 1]
	var y1 = c[ip + 2]
	var x2 = c[ip + 3]
	var y2 = c[ip + 4]
	match mode:
		0: return o.x >= x1 and o.y >= y1 and o.x <= x2 and o.y <= y2 # posn
		1: return o.x >= x1 and o.y >= y1 and o.x + o.x_size - 1 <= x2 and o.y <= y2 # obj.in.box
		2: # center.posn
			var cx = o.x + o.x_size / 2
			return cx >= x1 and cx <= x2 and o.y >= y1 and o.y <= y2
		_: # right.posn
			var rx = o.x + o.x_size - 1
			return rx >= x1 and rx <= x2 and o.y >= y1 and o.y <= y2

func _test_have_key() -> bool:
	if _get_var(V_KEY) != 0:
		_key_poll_logic = -1
		return true
	while not _key_queue.is_empty():
		var key = _key_queue.pop_front()
		if key != 0:
			_set_var(V_KEY, key) # stored as a byte, like the original
			_key_poll_logic = -1
			return true
	# Remember the polling if-statement; _run() marks it with the logic number
	_key_poll_ip = _cur_if_ip
	_key_poll_logic = -2
	return false

func _test_said(c: PackedByteArray, ip: int) -> bool:
	var nwords = c[ip]
	var p = ip + 1
	if _get_flag(FL_SAID_ACCEPTED) or not _get_flag(FL_ENTERED_CLI):
		return false
	var n = ego_words.size()
	var z = 0
	var ci = 0
	while nwords > 0 and n > 0:
		z = c.decode_u16(p)
		p += 2
		if z == 9999:
			nwords = 1
		elif z == 1:
			pass
		elif ego_words[ci][1] != z:
			return false
		ci += 1
		nwords -= 1
		n -= 1
	if n > 0 and z != 9999:
		return false
	if nwords != 0 and c.decode_u16(p) != 9999:
		return false
	_set_flag(FL_SAID_ACCEPTED, true)
	return true

func _compare_strings(a: int, b: int) -> bool:
	return _normalize(strings[a]) == _normalize(strings[b])

static func _normalize(s: String) -> String:
	var out = ""
	for ch in s:
		if ch in " \t-.,:;!'":
			continue
		out += ch.to_lower()
	return out

func _obj_location(n: int) -> int:
	return object_locations[n] if n < object_locations.size() else 0

func _set_obj_location(n: int, room: int) -> void:
	if n < object_locations.size():
		object_locations[n] = room

# --- Commands -----------------------------------------------------------------------

func _command(op: int, p: PackedByteArray) -> int:
	match op:
		0x01: # increment
			var v = _get_var(p[0])
			if v < 0xFF: _set_var(p[0], v + 1)
		0x02: # decrement
			var v = _get_var(p[0])
			if v != 0: _set_var(p[0], v - 1)
		0x03: _set_var(p[0], p[1])
		0x04: _set_var(p[0], _get_var(p[1]))
		0x05: _set_var(p[0], _get_var(p[0]) + p[1])
		0x06: _set_var(p[0], _get_var(p[0]) + _get_var(p[1]))
		0x07: _set_var(p[0], _get_var(p[0]) - p[1])
		0x08: _set_var(p[0], _get_var(p[0]) - _get_var(p[1]))
		0x09: _set_var(_get_var(p[0]), _get_var(p[1])) # lindirectv
		0x0A: _set_var(p[0], _get_var(_get_var(p[1]))) # rindirect
		0x0B: _set_var(_get_var(p[0]), p[1]) # lindirectn
		0x0C: _set_flag(p[0], true)
		0x0D: _set_flag(p[0], false)
		0x0E: _set_flag(p[0], not _get_flag(p[0]))
		0x0F: _set_flag(_get_var(p[0]), true)
		0x10: _set_flag(_get_var(p[0]), false)
		0x11: _set_flag(_get_var(p[0]), not _get_flag(_get_var(p[0])))
		0x12: _new_room(p[0])
		0x13: _new_room(_get_var(p[0]))
		0x14, 0x15: pass # load.logics(.v): loaded on demand
		0x16: # call
			_push_logic(p[0])
			return CMD_CALL
		0x17: # call.v
			_push_logic(_get_var(p[0]))
			return CMD_CALL
		0x18: pass # load.pic
		0x19: _draw_pic(_get_var(p[0]), true)
		0x1A: _show_pic()
		0x1B: pass # discard.pic
		0x1C: _draw_pic(_get_var(p[0]), false)
		0x1D: # show.pri.screen
			show_priority_screen = true
			return _begin_wait(Wait.ANY_KEY, {"pri": true})
		0x1E, 0x1F, 0x20: pass # load.view(.v), discard.view
		0x21: # animate.obj
			var o = objs[p[0]]
			if not (o.flags & F_ANIMATED):
				o.flags = F_ANIMATED | F_UPDATE | F_CYCLING
				o.motion = Motion.NORMAL
				o.cycle = Cycle.NORMAL
				o.direction = 0
		0x22: # unanimate.all
			for o in objs:
				o.flags &= ~(F_ANIMATED | F_DRAWN)
		0x23: _cmd_draw(objs[p[0]])
		0x24: # erase
			if objs[p[0]].flags & F_DRAWN:
				_hide_text_under(objs[p[0]])
			objs[p[0]].flags &= ~F_DRAWN
		0x25: # position
			var o = objs[p[0]]
			o.x = p[1]; o.x_prev = p[1]
			o.y = p[2]; o.y_prev = p[2]
		0x26: # position.v
			var o = objs[p[0]]
			o.x = _get_var(p[1]); o.x_prev = o.x
			o.y = _get_var(p[2]); o.y_prev = o.y
		0x27: # get.posn
			var o = objs[p[0]]
			_set_var(p[1], o.x)
			_set_var(p[2], o.y)
		0x28: # reposition
			var o = objs[p[0]]
			var dx = _signed8(_get_var(p[1]))
			var dy = _signed8(_get_var(p[2]))
			o.flags |= F_UPDATE_POS
			o.x = 0 if (dx < 0 and o.x < -dx) else o.x + dx
			o.y = 0 if (dy < 0 and o.y < -dy) else o.y + dy
			_fix_position(o)
		0x29: _set_view(objs[p[0]], p[1])
		0x2A: _set_view(objs[p[0]], _get_var(p[1]))
		0x2B: _set_loop(objs[p[0]], p[1])
		0x2C: _set_loop(objs[p[0]], _get_var(p[1]))
		0x2D: objs[p[0]].flags |= F_FIX_LOOP
		0x2E: objs[p[0]].flags &= ~F_FIX_LOOP
		0x2F: # set.cel
			_set_cel(objs[p[0]], p[1])
			objs[p[0]].flags &= ~F_DONT_UPDATE
		0x30: # set.cel.v
			_set_cel(objs[p[0]], _get_var(p[1]))
			objs[p[0]].flags &= ~F_DONT_UPDATE
		0x31: _set_var(p[1], objs[p[0]].cel_count - 1) # last.cel
		0x32: _set_var(p[1], objs[p[0]].cel_nr)
		0x33: _set_var(p[1], objs[p[0]].loop_nr)
		0x34: _set_var(p[1], objs[p[0]].view_nr)
		0x35: _set_var(p[1], objs[p[0]].loop_count)
		0x36: # set.priority
			objs[p[0]].flags |= F_FIXED_PRIORITY
			objs[p[0]].priority = p[1]
		0x37: # set.priority.v
			objs[p[0]].flags |= F_FIXED_PRIORITY
			objs[p[0]].priority = _get_var(p[1])
		0x38: objs[p[0]].flags &= ~F_FIXED_PRIORITY
		0x39: _set_var(p[1], objs[p[0]].priority)
		0x3A: objs[p[0]].flags &= ~F_UPDATE # stop.update
		0x3B: objs[p[0]].flags |= F_UPDATE # start.update
		0x3C: pass # force.update: the screen is recomposed every cycle
		0x3D: objs[p[0]].flags |= F_IGNORE_HORIZON
		0x3E: objs[p[0]].flags &= ~F_IGNORE_HORIZON
		0x3F: horizon = p[0]
		0x40: objs[p[0]].flags |= F_ON_WATER
		0x41: objs[p[0]].flags |= F_ON_LAND
		0x42: objs[p[0]].flags &= ~(F_ON_WATER | F_ON_LAND)
		0x43: objs[p[0]].flags |= F_IGNORE_OBJECTS
		0x44: objs[p[0]].flags &= ~F_IGNORE_OBJECTS
		0x45: _cmd_distance(p)
		0x46: objs[p[0]].flags &= ~F_CYCLING
		0x47: objs[p[0]].flags |= F_CYCLING
		0x48: # normal.cycle
			objs[p[0]].cycle = Cycle.NORMAL
			objs[p[0]].flags |= F_CYCLING
		0x49, 0x4B: # end.of.loop / reverse.loop
			var o = objs[p[0]]
			o.cycle = Cycle.END_OF_LOOP if op == 0x49 else Cycle.REV_LOOP
			o.flags |= F_DONT_UPDATE | F_UPDATE | F_CYCLING
			o.loop_flag = p[1]
			o.ignore_loop_flag = false
			_set_flag(p[1], false)
			_cycler_activated(o)
		0x4A: # reverse.cycle
			objs[p[0]].cycle = Cycle.REVERSE
			objs[p[0]].flags |= F_CYCLING
		0x4C: # cycle.time
			objs[p[0]].cycle_time = _get_var(p[1])
			objs[p[0]].cycle_time_count = objs[p[0]].cycle_time
		0x4D: # stop.motion
			var o = objs[p[0]]
			o.direction = 0
			o.motion = Motion.NORMAL
			if p[0] == 0:
				_set_var(V_EGO_DIR, 0)
				player_control = false
		0x4E: # start.motion
			var o = objs[p[0]]
			o.motion = Motion.NORMAL
			if p[0] == 0:
				_set_var(V_EGO_DIR, 0)
				player_control = true
		0x4F: objs[p[0]].step_size = _get_var(p[1])
		0x50: # step.time
			objs[p[0]].step_time = _get_var(p[1])
			objs[p[0]].step_time_count = objs[p[0]].step_time
		0x51: _cmd_move_obj(p[0], p[1], p[2], p[3], p[4])
		0x52: _cmd_move_obj(p[0], _get_var(p[1]), _get_var(p[2]), _get_var(p[3]), p[4])
		0x53: # follow.ego
			var o = objs[p[0]]
			o.motion = Motion.FOLLOW_EGO
			o.follow_step_size = o.step_size if p[1] <= o.step_size else p[1]
			o.follow_flag = p[2]
			o.follow_count = 255
			_set_flag(p[2], false)
			o.flags |= F_UPDATE
			_motion_activated(o)
		0x54: # wander
			var o = objs[p[0]]
			if p[0] == 0:
				player_control = false
			o.motion = Motion.WANDER
			o.flags |= F_UPDATE
			_motion_activated(o)
		0x55: objs[p[0]].motion = Motion.NORMAL
		0x56: objs[p[0]].direction = _get_var(p[1])
		0x57: _set_var(p[1], objs[p[0]].direction)
		0x58: objs[p[0]].flags |= F_IGNORE_BLOCKS
		0x59: objs[p[0]].flags &= ~F_IGNORE_BLOCKS
		0x5A: # block
			block_active = true
			block_x1 = p[0]; block_y1 = p[1]; block_x2 = p[2]; block_y2 = p[3]
		0x5B: block_active = false
		0x5C: _set_obj_location(p[0], EGO_OWNED)
		0x5D: _set_obj_location(_get_var(p[0]), EGO_OWNED)
		0x5E: _set_obj_location(p[0], 0)
		0x5F: _set_obj_location(p[0], _get_var(p[1]))
		0x60: _set_obj_location(_get_var(p[0]), _get_var(p[1]))
		0x61: _set_var(p[1], _obj_location(_get_var(p[0])))
		0x62: pass # load.sound
		0x63: _start_sound(p[0], p[1])
		0x64: _stop_sound()
		0x65: return _print(_message(p[0]))
		0x66: return _print(_message(_get_var(p[0])))
		0x67: _display(p[0], p[1], _message(p[2]))
		0x68: _display(_get_var(p[0]), _get_var(p[1]), _message(_get_var(p[2])))
		0x69: _clear_lines(p[0], maxi(p[0], p[1]), _text_background(p[2]))
		0x6A: _text_screen()
		0x6B: _graphics()
		0x6C: # set.cursor.char
			var m = _message(p[0])
			cursor_char = m.substr(0, 1) if m != "" else "_"
		0x6D: # set.text.attribute
			text_fg = p[0]
			text_bg = _text_background(p[1])
		0x6E: shake_requested.emit(p[0])
		0x6F: # configure.screen
			game_row = p[0]
			prompt_row = p[1]
			status_row = p[2]
		0x70:
			status_enabled = true
			_status_draw()
		0x71:
			status_enabled = false
			_clear_lines(status_row, status_row, 0)
		0x72: strings[p[0]] = _message(p[1]) # set.string
		0x73: return _cmd_get_string(p)
		0x74: strings[p[0]] = ego_words[p[1]][0] if p[1] < ego_words.size() else "" # word.to.string
		0x75: _parse(_printf(strings[p[0]])) # parse
		0x76: return _cmd_get_num(p)
		0x77: # prevent.input
			prompt_enabled = false
			_clear_lines(prompt_row, prompt_row, 0)
		0x78: # accept.input
			prompt_enabled = true
			_prompt_redraw()
		0x79: # set.key
			var key = p[0] + (p[1] << 8)
			for m in controller_keys:
				if m[0] == key and m[1] == p[2]:
					return CMD_CONTINUE
			controller_keys.append([key, p[2]])
			controller_occurred[p[2]] = 0
		0x7A: _add_to_pic(p[0], p[1], p[2], p[3], p[4], p[5], p[6])
		0x7B: _add_to_pic(_get_var(p[0]), _get_var(p[1]), _get_var(p[2]), _get_var(p[3]), _get_var(p[4]), _get_var(p[5]), _get_var(p[6]))
		0x7C: return _cmd_status()
		0x7D: return _open_save_dialog(true)
		0x7E: return _open_save_dialog(false)
		0x7F: pass # init.disk
		0x80: # restart.game
			if _get_flag(FL_AUTO_RESTART):
				_restart_pending = true
				_exit_all_logics = true
			else:
				return _confirm("Press ENTER to restart\nthe game.\n\nPress ESC to continue\nthis game.", "restart")
		0x81: return _cmd_show_obj(p[0])
		0x82: # random
			var lo = p[0]
			var hi = p[1]
			_set_var(p[2], lo + rng.randi_range(0, maxi(0, hi - lo)))
		0x83: player_control = false
		0x84: # player.control
			player_control = true
			if objs[0].motion != Motion.EGO:
				objs[0].motion = Motion.NORMAL
		0x85: return _cmd_obj_status(_get_var(p[0]))
		0x86: # quit
			if p[0] != 0:
				quit_requested.emit()
				return CMD_SUSPEND
			return _confirm("Press ENTER to quit.\nPress ESC to keep playing.", "quit")
		0x87: return _system_message("Enough memory")
		0x88: return _system_message("      Game paused.\nPress ENTER to continue.")
		0x89: # echo.line
			if prompt_enabled and last_input.begins_with(prompt_text):
				prompt_text = last_input
				_prompt_redraw()
		0x8A: # cancel.line
			prompt_text = ""
			_prompt_redraw()
		0x8B, 0x8C: pass # init.joy, toggle.monitor
		0x8D: return _system_message("AGI interpreter for Godot\n(Sierra AGI 2.917 compatible)")
		0x8E: pass # script.size
		0x8F: game_id = _message(p[0])
		0x90: pass # log
		0x91: _scan_start[_cur_logic_nr()] = _stack_ip[_stack_ip.size() - 1]
		0x92: _scan_start[_cur_logic_nr()] = 2
		0x93: # reposition.to
			var o = objs[p[0]]
			o.x = p[1]; o.y = p[2]
			o.flags |= F_UPDATE_POS
			_fix_position(o)
		0x94: # reposition.to.v
			var o = objs[p[0]]
			o.x = _get_var(p[1]); o.y = _get_var(p[2])
			o.flags |= F_UPDATE_POS
			_fix_position(o)
		0x95, 0x96: pass # trace
		0x97: return _print(_message(p[0]), p[1], p[2], p[3])
		0x98: return _print(_message(_get_var(p[0])), p[1], p[2], p[3])
		0x99: pass # discard.view.v
		0x9A: _clear_rect(p[0], p[1], p[2], p[3], _text_background(p[4]))
		0x9B: pass # set.upper.left
		0x9C: # set.menu
			if not menu_submitted:
				menus.append({"name": _message(p[0]), "items": []})
		0x9D: # set.menu.item
			if not menu_submitted and not menus.is_empty():
				menus[-1].items.append({"text": _message(p[0]), "slot": p[1], "enabled": true})
		0x9E: # submit.menu
			menu_submitted = true
			_add_hint_menu()
		0x9F, 0xA0: # enable.item / disable.item
			for m in menus:
				for it in m.items:
					if it.slot == p[0]:
						it.enabled = op == 0x9F
		0xA1: # menu.input
			if _get_flag(FL_MENUS_ACCESSIBLE) and not menus.is_empty():
				_menu_pending = true
		0xA2: return _cmd_show_obj(_get_var(p[0]))
		0xA3, 0xA4: pass # open/close.dialogue
		0xA5: _set_var(p[0], _get_var(p[0]) * p[1])
		0xA6: _set_var(p[0], _get_var(p[0]) * _get_var(p[1]))
		0xA7: # div.n
			if p[1] != 0:
				_set_var(p[0], _get_var(p[0]) / p[1])
		0xA8: # div.v
			if _get_var(p[1]) != 0:
				_set_var(p[0], _get_var(p[0]) / _get_var(p[1]))
		0xA9: _close_window()
		_:
			pass # remaining AGI3 / platform specific commands are not used by v2 games
	return CMD_CONTINUE

static func _signed8(v: int) -> int:
	return v - 256 if v >= 128 else v

func _cmd_draw(o: ScreenObj) -> void:
	if o.flags & F_DRAWN:
		return
	if not o.has_view():
		return
	o.flags |= F_UPDATE
	_fix_position(o)
	o.x_prev = o.x
	o.y_prev = o.y
	o.flags |= F_DRAWN
	o.flags &= ~F_DONT_UPDATE
	_hide_text_under(o)

func _cmd_distance(p: PackedByteArray) -> void:
	var a = objs[p[0]]
	var b = objs[p[1]]
	var d = 0xFF
	if (a.flags & F_DRAWN) and (b.flags & F_DRAWN):
		d = absi(a.x + a.x_size / 2 - (b.x + b.x_size / 2)) + absi(a.y - b.y)
		d = mini(d, 0xFE)
	_set_var(p[2], d)

func _cmd_move_obj(n: int, mx: int, my: int, step: int, flag: int) -> void:
	var o = objs[n]
	o.motion = Motion.MOVE_OBJ
	o.move_x = mx
	o.move_y = my
	o.move_step_size = o.step_size
	o.move_flag = flag
	if step != 0:
		o.step_size = step
	_set_flag(flag, false)
	o.flags |= F_UPDATE
	if n == 0:
		player_control = false
	_motion_activated(o)
	_motion_move_obj(o) # AGI > 2.272 starts moving immediately

# In the original interpreter an object's cycler flag and its motion parameters
# share memory, and games depend on that (ScummVM motionActivated /
# cyclerActivated):
# - starting a motion while end.of.loop / reverse.loop runs overwrites the
#   cycler's flag, so it is never set. KQ1 room 22: when the condor catches
#   Graham mid-jump, the jump animation's flag must not fire, or logic 0 ends
#   the jump and drops him (ScummVM bug #7046).
# - starting such a cycler while a motion runs overwrites a motion parameter
#   with the flag number (Black Cauldron room 12 relies on this).
func _motion_activated(o: ScreenObj) -> void:
	if (o.flags & F_CYCLING) and (o.cycle == Cycle.END_OF_LOOP or o.cycle == Cycle.REV_LOOP):
		o.ignore_loop_flag = true

func _cycler_activated(o: ScreenObj) -> void:
	match o.motion:
		Motion.WANDER: o.wander_count = o.loop_flag
		Motion.FOLLOW_EGO: o.follow_step_size = o.loop_flag
		Motion.MOVE_OBJ: o.move_x = o.loop_flag

# --- Views and objects -----------------------------------------------------------

func _set_view(o: ScreenObj, view_nr: int) -> void:
	var v = res.get_view(view_nr)
	if v.is_empty():
		printerr("[AGI] View %d not found" % view_nr)
		return
	o.view = v
	o.view_nr = view_nr
	o.loop_count = v.loops.size()
	_set_loop(o, 0 if o.loop_nr >= o.loop_count else o.loop_nr)

func _set_loop(o: ScreenObj, loop_nr: int) -> void:
	if not o.has_view() or o.loop_count == 0:
		return
	if loop_nr >= o.loop_count:
		loop_nr = o.loop_count - 1
	o.loop_nr = loop_nr
	o.cel_count = o.view.loops[loop_nr].size()
	_set_cel(o, 0 if o.cel_nr >= o.cel_count else o.cel_nr)

func _set_cel(o: ScreenObj, cel_nr: int) -> void:
	if not o.has_view() or o.loop_count == 0:
		return
	var cels = o.view.loops[o.loop_nr]
	if cels.is_empty():
		return
	if cel_nr >= cels.size():
		cel_nr = cels.size() - 1
	o.cel_nr = cel_nr
	o.cel = cels[cel_nr]
	o.x_size = o.cel.w
	o.y_size = o.cel.h
	# clipViewCoordinates
	if o.x + o.x_size > SCRIPT_WIDTH:
		o.flags |= F_UPDATE_POS
		o.x = SCRIPT_WIDTH - o.x_size
	if o.y - o.y_size + 1 < 0:
		o.flags |= F_UPDATE_POS
		o.y = o.y_size - 1
	if o.y <= horizon and not (o.flags & F_IGNORE_HORIZON):
		o.flags |= F_UPDATE_POS
		o.y = horizon + 1

func _update_view(o: ScreenObj) -> void:
	if o.flags & F_DONT_UPDATE:
		o.flags &= ~F_DONT_UPDATE
		return
	var cel = o.cel_nr
	var last = o.cel_count - 1
	match o.cycle:
		Cycle.NORMAL:
			cel += 1
			if cel > last:
				cel = 0
		Cycle.END_OF_LOOP:
			if cel < last:
				cel += 1
				if cel != last:
					_set_cel(o, cel)
					return
			if not o.ignore_loop_flag:
				_set_flag(o.loop_flag, true)
			o.flags &= ~F_CYCLING
			o.direction = 0
			o.cycle = Cycle.NORMAL
		Cycle.REV_LOOP:
			if cel > 0:
				cel -= 1
				if cel != 0:
					_set_cel(o, cel)
					return
			if not o.ignore_loop_flag:
				_set_flag(o.loop_flag, true)
			o.flags &= ~F_CYCLING
			o.direction = 0
			o.cycle = Cycle.NORMAL
		Cycle.REVERSE:
			cel = last if cel == 0 else cel - 1
	_set_cel(o, cel)

func _priority_from_y(y: int) -> int:
	return maxi(4, mini(14, y / 12 + 1))

func _priority_to_y(pri: int) -> int:
	return (pri - 5) * 12 + 48

func _check_position(o: ScreenObj) -> bool:
	if o.x < 0 or o.x + o.x_size > SCRIPT_WIDTH:
		return false
	if o.y - o.y_size < -1 or o.y >= SCRIPT_HEIGHT:
		return false
	if not (o.flags & F_IGNORE_HORIZON) and o.y <= horizon:
		return false
	return true

func _check_collision(o: ScreenObj) -> bool:
	if o.flags & F_IGNORE_OBJECTS:
		return false
	for c in objs:
		if (c.flags & (F_ANIMATED | F_DRAWN)) != (F_ANIMATED | F_DRAWN):
			continue
		if c.flags & F_IGNORE_OBJECTS:
			continue
		if c.nr == o.nr:
			continue
		if o.x + o.x_size < c.x or o.x > c.x + c.x_size:
			continue
		if o.y == c.y:
			return true
		if (o.y > c.y and o.y_prev < c.y_prev) or (o.y < c.y and o.y_prev > c.y_prev):
			return true
	return false

func _check_priority(o: ScreenObj) -> bool:
	var touched_water = false
	var touched_trigger = false
	var touched_control = true
	if not (o.flags & F_FIXED_PRIORITY):
		o.priority = _priority_from_y(o.y)
	if o.priority != 0x0F:
		touched_water = true
		if o.y < 0 or o.y >= SCRIPT_HEIGHT:
			touched_water = false
		else:
			var base = o.y * SCRIPT_WIDTH
			for cx in range(o.x, o.x + o.x_size):
				var sp = pic_pri[base + cx] if cx >= 0 and cx < SCRIPT_WIDTH else 4
				if sp == 0:
					touched_control = false
					break
				if sp != 3:
					touched_water = false
					if sp == 1:
						if not (o.flags & F_IGNORE_BLOCKS):
							touched_control = false
							break
					elif sp == 2:
						touched_trigger = true
		if touched_control:
			if not touched_water:
				if o.flags & F_ON_WATER:
					touched_control = false
			elif o.flags & F_ON_LAND:
				touched_control = false
	if o.nr == 0:
		_set_flag(3, touched_trigger)
		_set_flag(FL_EGO_WATER, touched_water)
	return touched_control

func _fix_position(o: ScreenObj) -> void:
	if not (o.flags & F_IGNORE_HORIZON) and o.y <= horizon:
		o.y = horizon + 1
	var dir = 0
	var count = 1
	var size = 1
	var guard = 0
	while not _check_position(o) or _check_collision(o) or not _check_priority(o):
		guard += 1
		if guard > 100000:
			break
		match dir:
			0:
				o.x -= 1
				count -= 1
				if count: continue
				dir = 1
			1:
				o.y += 1
				count -= 1
				if count: continue
				dir = 2
				size += 1
			2:
				o.x += 1
				count -= 1
				if count: continue
				dir = 3
			3:
				o.y -= 1
				count -= 1
				if count: continue
				dir = 0
				size += 1
		count = size

func _check_block(x: int, y: int) -> bool:
	if x <= block_x1 or x >= block_x2:
		return false
	if y <= block_y1 or y >= block_y2:
		return false
	return true

func _change_pos(o: ScreenObj) -> void:
	var inside = _check_block(o.x, o.y)
	var x = o.x + o.step_size * DIR_DX[o.direction]
	var y = o.y + o.step_size * DIR_DY[o.direction]
	if _check_block(x, y) == inside:
		o.flags &= ~F_MOTION
	else:
		o.flags |= F_MOTION
		o.direction = 0
		if o.nr == 0:
			_set_var(V_EGO_DIR, 0)

func _check_all_motions() -> void:
	for o in objs:
		if (o.flags & (F_ANIMATED | F_UPDATE | F_DRAWN)) == (F_ANIMATED | F_UPDATE | F_DRAWN) and o.step_time_count == 1:
			match o.motion:
				Motion.WANDER: _motion_wander(o)
				Motion.FOLLOW_EGO: _motion_follow_ego(o)
				Motion.EGO, Motion.MOVE_OBJ: _motion_move_obj(o)
			if block_active and not (o.flags & F_IGNORE_BLOCKS) and o.direction:
				_change_pos(o)

func _motion_wander(o: ScreenObj) -> void:
	var original = o.wander_count
	o.wander_count = (o.wander_count - 1) & 0xFF
	if original == 0 or (o.flags & F_DIDNT_MOVE):
		o.direction = rng.randi_range(0, 8)
		if o.nr == 0:
			_set_var(V_EGO_DIR, o.direction)
		while o.wander_count < 6:
			o.wander_count = rng.randi_range(0, 50)

func _motion_follow_ego(o: ScreenObj) -> void:
	var ego = objs[0]
	var ego_x = ego.x + ego.x_size / 2
	var ego_y = ego.y
	var obj_x = o.x + o.x_size / 2
	var obj_y = o.y
	var dir = _get_direction(obj_x, obj_y, ego_x, ego_y, o.follow_step_size)
	if dir == 0:
		o.direction = 0
		o.motion = Motion.NORMAL
		_set_flag(o.follow_flag, true)
		return
	if o.follow_count == 0xFF:
		o.follow_count = 0
	elif o.flags & F_DIDNT_MOVE:
		o.direction = rng.randi_range(1, 8)
		var d = (absi(ego_y - obj_y) + absi(ego_x - obj_x)) / 2
		if d < o.step_size:
			o.follow_count = o.step_size
			return
		o.follow_count = rng.randi_range(o.step_size, maxi(o.step_size, d))
		return
	if o.follow_count != 0:
		o.follow_count = maxi(0, o.follow_count - o.step_size)
	else:
		o.direction = dir

func _motion_move_obj(o: ScreenObj) -> void:
	o.direction = _get_direction(o.x, o.y, o.move_x, o.move_y, o.step_size)
	if o.nr == 0:
		_set_var(V_EGO_DIR, o.direction)
	if o.direction == 0:
		_motion_move_obj_stop(o)

func _motion_move_obj_stop(o: ScreenObj) -> void:
	o.step_size = o.move_step_size
	if o.motion != Motion.EGO:
		_set_flag(o.move_flag, true)
	o.motion = Motion.NORMAL
	if o.nr == 0:
		player_control = true
		_set_var(V_EGO_DIR, 0)

static func _check_step(delta: int, step: int) -> int:
	if -step >= delta:
		return 0
	if step <= delta:
		return 2
	return 1

func _get_direction(ox: int, oy: int, dx: int, dy: int, step: int) -> int:
	const TABLE = [8, 1, 2, 7, 0, 3, 6, 5, 4]
	return TABLE[_check_step(dx - ox, step) + 3 * _check_step(dy - oy, step)]

func _update_position() -> void:
	_set_var(V_BORDER_OBJ_NR, 0)
	_set_var(V_BORDER_EGO, 0)
	_set_var(V_BORDER_OBJ, 0)
	for o in objs:
		if (o.flags & (F_ANIMATED | F_UPDATE | F_DRAWN)) != (F_ANIMATED | F_UPDATE | F_DRAWN):
			continue
		if o.step_time_count > 1:
			o.step_time_count -= 1
			continue
		o.step_time_count = o.step_time
		var x = o.x
		var old_x = x
		var y = o.y
		var old_y = y
		if not (o.flags & F_UPDATE_POS):
			x += o.step_size * DIR_DX[o.direction]
			y += o.step_size * DIR_DY[o.direction]
		var border = 0
		if x < 0:
			x = 0
			border = 4
		elif x + o.x_size > SCRIPT_WIDTH:
			x = SCRIPT_WIDTH - o.x_size
			border = 2
		if y - o.y_size < -1:
			y = o.y_size - 1
			border = 1
		elif y > SCRIPT_HEIGHT - 1:
			y = SCRIPT_HEIGHT - 1
			border = 3
		elif not (o.flags & F_IGNORE_HORIZON) and y <= horizon:
			y = horizon + 1
			border = 1
		o.x = x
		o.y = y
		if _check_collision(o) or not _check_priority(o):
			o.x = old_x
			o.y = old_y
			border = 0
			_fix_position(o)
		if border:
			if o.nr == 0:
				_set_var(V_BORDER_EGO, border)
			else:
				_set_var(V_BORDER_OBJ_NR, o.nr)
				_set_var(V_BORDER_OBJ, border)
			if o.motion == Motion.MOVE_OBJ:
				_motion_move_obj_stop(o)
		o.flags &= ~F_UPDATE_POS

func _update_screen_obj_table() -> void:
	var changed = 0
	for o in objs:
		if (o.flags & (F_ANIMATED | F_UPDATE | F_DRAWN)) != (F_ANIMATED | F_UPDATE | F_DRAWN):
			continue
		changed += 1
		var loop_nr = 4
		if not (o.flags & F_FIX_LOOP):
			match o.loop_count:
				2, 3: loop_nr = LOOP_TABLE_2[o.direction]
				4: loop_nr = LOOP_TABLE_4[o.direction]
		if loop_nr != 4 and loop_nr != o.loop_nr and o.step_time_count == 1:
			_set_loop(o, loop_nr)
		if (o.flags & F_CYCLING) and o.cycle_time_count:
			o.cycle_time_count -= 1
			if o.cycle_time_count == 0:
				_update_view(o)
				o.cycle_time_count = o.cycle_time
	if changed:
		_update_position()
		# showSprites(): remember whether each updating object moved
		for o in objs:
			if (o.flags & (F_ANIMATED | F_UPDATE | F_DRAWN)) != (F_ANIMATED | F_UPDATE | F_DRAWN):
				continue
			if o.step_time_count == o.step_time:
				if o.x == o.x_prev and o.y == o.y_prev:
					o.flags |= F_DIDNT_MOVE
				else:
					o.x_prev = o.x
					o.y_prev = o.y
					o.flags &= ~F_DIDNT_MOVE
		objs[0].flags &= ~(F_ON_WATER | F_ON_LAND)

# --- Pictures and sprites --------------------------------------------------------

func _draw_pic(nr: int, clear: bool) -> void:
	var data = res.get_picture(nr)
	if data.is_empty():
		printerr("[AGI] Picture %d not found" % nr)
		return
	if clear:
		_pic_log = [["draw", nr]]
	else:
		_pic_log.append(["overlay", nr])
	var track = hires_scale > 1 or replace_pictures
	var before = pic_vis.duplicate() if track and not clear else PackedByteArray()
	if _decoder is AGIHiresPicture:
		_decoder.render(data, pic_vis, pic_pri, pic_hi, clear)
		pic_hi = _decoder.hi_buf
	else:
		_decoder.decode(data, pic_vis, pic_pri, clear)
	pic_vis = _decoder.vis_buf
	pic_pri = _decoder.pri_buf
	if track:
		if clear or pic_raw.size() != pic_vis.size() or before.size() != pic_vis.size():
			pic_raw = pic_vis.duplicate()
			pic_over = PackedByteArray()
			pic_over.resize(pic_vis.size())
		else:
			# Only what the overlay changed counts as picture: add.to.pic
			# pixels it left alone stay out of pic_raw
			for i in pic_vis.size():
				if pic_vis[i] != before[i]:
					pic_raw[i] = pic_vis[i]
					pic_over[i] = 1
	picture_shown = false

func _show_pic() -> void:
	_set_flag(FL_OUTPUT_MODE, false)
	_close_window()
	picture_shown = true
	if (hires_scale > 1 and not pic_hi.is_empty()) or replace_pictures:
		if hires_scale > 1:
			shown_hi = pic_hi.duplicate()
		shown_raw = pic_raw.duplicate()
		shown_over = pic_over.duplicate()
		shown_pic_image = _replacement_picture()
		shown_over_image = _overlay_picture_image()
		hires_version += 1
	# The picture is rendered over the whole game area, erasing text there
	for row in range(game_row, mini(TEXT_ROWS, game_row + 21)):
		for col in range(TEXT_COLS):
			t_char[row * TEXT_COLS + col] = -1
	_clear_text_hidden()
	_compose()

## The picture number whose replacement image can be shown now, or -1
func _replacement_picture() -> int:
	if not replace_pictures or _pic_log.is_empty() or _pic_log[0][0] != "draw":
		return -1
	return _pic_log[0][1] if res.has_picture_image(_pic_log[0][1]) else -1

## The last overlay picture with a replacement image, or -1
func _overlay_picture_image() -> int:
	if not replace_pictures or _pic_log.is_empty() or _pic_log[0][0] != "draw":
		return -1
	for i in range(_pic_log.size() - 1, 0, -1):
		if _pic_log[i][0] == "overlay" and res.has_picture_image(_pic_log[i][1]):
			return _pic_log[i][1]
	return -1

func _add_to_pic(view_nr: int, loop_nr: int, cel_nr: int, x: int, y: int, pri: int, border: int) -> void:
	_pic_log.append(["add", [view_nr, loop_nr, cel_nr, x, y, pri, border]])
	var o = ScreenObj.new()
	o.nr = -1
	_set_view(o, view_nr)
	if not o.has_view():
		return
	_set_loop(o, loop_nr)
	_set_cel(o, cel_nr)
	o.x = x; o.x_prev = x
	o.y = y; o.y_prev = y
	o.flags = F_IGNORE_OBJECTS | F_IGNORE_HORIZON | F_FIXED_PRIORITY
	o.priority = 15
	_fix_position(o)
	if pri == 0:
		o.flags = F_IGNORE_HORIZON
	o.priority = pri
	if o.priority == 0:
		o.priority = _priority_from_y(o.y)
	_draw_cel(o, pic_vis, pic_pri)
	if border <= 3:
		_add_to_pic_box(o, border)
	_compose()

func _add_to_pic_box(o: ScreenObj, border: int) -> void:
	var pri_y = _priority_from_y(o.y)
	var height = 0
	var cy = o.y
	while true:
		height += 1
		if cy <= 0:
			break
		cy -= 1
		if _priority_from_y(cy) != pri_y:
			break
	height = mini(height, o.y_size)
	for cx in range(o.x, o.x + o.x_size):
		_put_pri(cx, o.y, border)
	if height > 1:
		for h in range(1, height):
			_put_pri(o.x, o.y - h, border)
			_put_pri(o.x + o.x_size - 1, o.y - h, border)
		for cx in range(o.x + 1, o.x + o.x_size - 1):
			_put_pri(cx, o.y - height + 1, border)

func _put_pri(x: int, y: int, v: int) -> void:
	if x >= 0 and x < SCRIPT_WIDTH and y >= 0 and y < SCRIPT_HEIGHT:
		pic_pri[y * SCRIPT_WIDTH + x] = v

## Draw an object's cel into the given buffers, honouring priority and control
## lines (SpritesMgr::drawCel).
## Draw a sprite's cel into vis/pri. With mask (replacement views), a cel that
## has a replacement image is entered in mask and comp_sprites instead of vis.
func _draw_cel(o: ScreenObj, vis: PackedByteArray, pri: PackedByteArray, mask := PackedByteArray()) -> void:
	if o.cel.is_empty():
		return
	var w: int = o.cel.w
	var h: int = o.cel.h
	var key: int = o.cel.key
	var pix: PackedByteArray = o.cel.pix
	var view_pri = o.priority
	var top = o.y - h + 1
	var hidden = true
	var rep: Dictionary = res.get_view_cel_image(o.view_nr, o.loop_nr, o.cel_nr) if not mask.is_empty() else {}
	var cover: PackedByteArray = rep.cover if not rep.is_empty() else PackedByteArray()
	var id = (o.nr % 255) + 1
	var shown = false
	for row in range(h):
		var sy = top + row
		if sy < 0 or sy >= SCRIPT_HEIGHT:
			continue
		for col in range(w):
			var color = pix[row * w + col]
			var opaque = color != key
			var covered = not cover.is_empty() and cover[row * w + col] == 1
			if not opaque and not covered:
				continue
			var sx = o.x + col
			if sx < 0 or sx >= SCRIPT_WIDTH:
				continue
			var idx = sy * SCRIPT_WIDTH + sx
			var sp = pri[idx]
			if sp <= 2:
				if not _control_pixel_ok(pri, sx, sy, view_pri):
					continue
			elif sp > view_pri:
				continue
			# Visible here: the original pixel sets priority and the ego flag
			# as always, whether or not it is replaced
			if opaque:
				hidden = false
				if sp > 2:
					pri[idx] = view_pri
			if not cover.is_empty():
				mask[idx] = id if covered else 0
				shown = shown or covered
			elif opaque:
				vis[idx] = color
				if not mask.is_empty():
					mask[idx] = 0
	if shown:
		comp_sprites.append({"id": id, "img": rep.img, "x": o.x, "y": top, "w": w, "h": h})
	if o.nr == 0:
		_set_flag(FL_EGO_INVISIBLE, hidden)

func _control_pixel_ok(pri: PackedByteArray, x: int, y: int, view_pri: int) -> bool:
	var yy = y + 1
	while yy < SCRIPT_HEIGHT:
		var p = pri[yy * SCRIPT_WIDTH + x]
		if p > 2:
			return p <= view_pri
		yy += 1
	return true

func _sprite_list(want_update: bool) -> Array:
	var list = []
	for o in objs:
		var f = o.flags & (F_ANIMATED | F_UPDATE | F_DRAWN)
		var ok = f == (F_ANIMATED | F_UPDATE | F_DRAWN) if want_update else f == (F_ANIMATED | F_DRAWN)
		if not ok or not o.has_view():
			continue
		if o.x < 0 or o.y - o.y_size + 1 < 0 or o.x + o.x_size > SCRIPT_WIDTH or o.y + 1 > SCRIPT_HEIGHT:
			continue
		if not (o.flags & F_FIXED_PRIORITY):
			o.priority = _priority_from_y(o.y)
		var sort_key = _priority_to_y(o.priority) if (o.flags & F_FIXED_PRIORITY) else o.y
		list.append([sort_key, o.nr, o])
	list.sort_custom(func(a, b): return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]))
	return list

## Rebuild the game-area image: picture, then static and moving objects.
func _compose() -> void:
	comp_vis = pic_vis.duplicate()
	comp_pri = pic_pri.duplicate()
	comp_sprites = []
	if replace_views:
		comp_mask.resize(SCRIPT_WIDTH * SCRIPT_HEIGHT)
		comp_mask.fill(0)
	var mask = comp_mask if replace_views else PackedByteArray()
	for e in _sprite_list(false):
		_draw_cel(e[2], comp_vis, comp_pri, mask)
	for e in _sprite_list(true):
		_draw_cel(e[2], comp_vis, comp_pri, mask)
		if picture_shown:
			_hide_text_under(e[2])
	if picture_shown:
		shown_vis = comp_vis
		if replace_views:
			shown_mask = comp_mask.duplicate()
			shown_sprites = comp_sprites

# --- Text ---------------------------------------------------------------------------

func _text_background(bg: int) -> int:
	return 15 if (gfx_mode and bg != 0) else 0

## Colors a character cell really gets, given the text attribute (charAttrib_Set)
func _cell_colors(fg: int, bg: int) -> Vector2i:
	if not gfx_mode:
		return Vector2i(fg, bg)
	if bg != 0:
		return Vector2i(0, 15) # inverted: black on white
	return Vector2i(fg, 0)

func _put_char(row: int, col: int, ch: int, fg: int, bg: int) -> void:
	if row < 0 or row >= TEXT_ROWS or col < 0 or col >= TEXT_COLS:
		return
	var i = row * TEXT_COLS + col
	var c = _cell_colors(fg, bg)
	_show_text_cell(row, col)
	t_char[i] = ch
	t_fg[i] = c.x
	t_bg[i] = c.y

func _display_text(text: String) -> void:
	for ch in text:
		var code = ch.unicode_at(0)
		if code == 0x0A or code == 0x0D:
			if cur_row < TEXT_ROWS - 1:
				cur_row += 1
			cur_col = _reset_col
			continue
		_put_char(cur_row, cur_col, code, text_fg, text_bg)
		cur_col += 1
		if cur_col > TEXT_COLS - 1:
			if cur_row < TEXT_ROWS - 1:
				cur_row += 1
			cur_col = _reset_col

func _display(row: int, col: int, msg: String) -> void:
	var saved = Vector2i(cur_row, cur_col)
	cur_row = row
	cur_col = col
	_display_text(_word_wrap(_printf(msg), 40)[0])
	cur_row = saved.x
	cur_col = saved.y

func _clear_lines(top: int, bottom: int, color: int) -> void:
	_clear_rect(top, 0, bottom, TEXT_COLS - 1, color)

func _clear_rect(r1: int, c1: int, r2: int, c2: int, color: int) -> void:
	for row in range(maxi(0, r1), mini(TEXT_ROWS - 1, r2) + 1):
		for col in range(maxi(0, c1), mini(TEXT_COLS - 1, c2) + 1):
			var i = row * TEXT_COLS + col
			_show_text_cell(row, col)
			t_char[i] = 32
			t_fg[i] = color
			t_bg[i] = color

func _clear_text_hidden() -> void:
	if _any_text_hidden or text_hidden.size() != SCRIPT_WIDTH * SCRIPT_HEIGHT:
		text_hidden.resize(SCRIPT_WIDTH * SCRIPT_HEIGHT)
		text_hidden.fill(0)
	_any_text_hidden = false

## A sprite is shown: text in its rectangle, old and new position, is covered
func _hide_text_under(o: ScreenObj) -> void:
	if not gfx_mode or o.cel.is_empty():
		return
	_hide_text_rect(o.x, o.y - o.y_size + 1, o.x_size, o.y_size)
	if o.x_prev != o.x or o.y_prev != o.y:
		_hide_text_rect(o.x_prev, o.y_prev - o.y_size + 1, o.x_size, o.y_size)

func _hide_text_rect(x: int, y: int, w: int, h: int) -> void:
	# Only where a character cell is on screen; others have nothing to hide
	var y0 = game_row * 8
	for gy in range(maxi(0, y), mini(SCRIPT_HEIGHT, y + h)):
		var row = (gy + y0) / 8
		if row >= TEXT_ROWS:
			break
		var r = gy * SCRIPT_WIDTH
		for gx in range(maxi(0, x), mini(SCRIPT_WIDTH, x + w)):
			if t_char[row * TEXT_COLS + gx / 4] >= 0:
				text_hidden[r + gx] = 1
				_any_text_hidden = true

## A character cell is written: what is in it shows again
func _show_text_cell(row: int, col: int) -> void:
	if not _any_text_hidden:
		return
	var y0 = game_row * 8
	for gy in range(maxi(0, row * 8 - y0), mini(SCRIPT_HEIGHT, row * 8 + 8 - y0)):
		var r = gy * SCRIPT_WIDTH
		for gx in range(col * 4, col * 4 + 4):
			text_hidden[r + gx] = 0

## How much of a text cell sprites cover: 0 none, 1 part, 2 all
func _cell_hidden(row: int, col: int) -> int:
	var y0 = game_row * 8
	var n = 0
	var total = 0
	for gy in range(row * 8 - y0, row * 8 + 8 - y0):
		if gy < 0 or gy >= SCRIPT_HEIGHT:
			continue
		var r = gy * SCRIPT_WIDTH
		for gx in range(col * 4, col * 4 + 4):
			total += 1
			n += text_hidden[r + gx]
	return 0 if n == 0 else (2 if n == total else 1)

func _status_draw() -> void:
	if not status_enabled:
		return
	var saved_fg = text_fg
	var saved_bg = text_bg
	_clear_lines(status_row, status_row, 15)
	text_fg = 0
	text_bg = 15
	cur_row = status_row
	cur_col = 1
	_display_text(_printf("Score:%v3 of %v7"))
	cur_col = 30
	_display_text("Sound:on" if _get_flag(FL_SOUND_ON) else "Sound:off")
	text_fg = saved_fg
	text_bg = saved_bg

func _prompt_redraw() -> void:
	if not prompt_enabled:
		return
	_clear_lines(prompt_row, prompt_row, _text_background(text_bg))
	cur_row = prompt_row
	cur_col = 0
	_display_text(_word_wrap(_printf(strings[0]), 40)[0])
	_display_text(prompt_text)
	_display_text(cursor_char)

func _prompt_key_press(key: int) -> void:
	var max_chars = mini(_get_var(V_MAX_INPUT), 40 - strings[0].length() - 1)
	match key:
		AGI_KEY_BACKSPACE:
			if prompt_text.length() > 0:
				prompt_text = prompt_text.substr(0, prompt_text.length() - 1)
		AGI_KEY_ENTER:
			if prompt_text.length() > 0:
				last_input = prompt_text
				_parse(prompt_text)
				prompt_text = ""
		_:
			if key >= 0x20 and key <= 0x7F and prompt_text.length() < max_chars:
				prompt_text += char(key)
	_prompt_redraw()

## stringPrintf: %v, %m, %o, %w, %s, %g substitutions and backslash escapes
func _printf(text: String) -> String:
	var out = ""
	var i = 0
	var n = text.length()
	while i < n:
		var ch = text[i]
		if ch == "%" and i + 1 < n:
			var kind = text[i + 1]
			i += 2
			var num_start = i
			while i < n and text[i] >= "0" and text[i] <= "9":
				i += 1
			var num = int(text.substr(num_start, i - num_start)) if i > num_start else 0
			match kind:
				"v":
					var s = str(_get_var(num))
					if i < n and text[i] == "|":
						i += 1
						var w_start = i
						while i < n and text[i] >= "0" and text[i] <= "9":
							i += 1
						var width = int(text.substr(w_start, i - w_start))
						s = s.lpad(width, "0")
					out += s
				"0":
					var obj = num - 1
					out += res.object_names[obj] if obj >= 0 and obj < res.object_names.size() else ""
				"g":
					var t = _logic_texts(0)
					out += t[num - 1] if num >= 1 and num <= t.size() else ""
				"w":
					out += ego_words[num - 1][0] if num >= 1 and num <= ego_words.size() else ""
				"s":
					out += _printf(strings[num]) if num < strings.size() else ""
				"m":
					out += _printf(_message(num))
			continue
		if ch == "\\" and i + 1 < n:
			i += 1
			ch = text[i]
		out += ch
		i += 1
	return out

## stringWordWrap: returns [wrapped_text, width, height]
func _word_wrap(text: String, max_width: int) -> Array:
	var out = ""
	var box_w = 0
	var box_h = 0
	var line_w = 0
	var left = max_width
	var word_start = 0
	var pos = 0
	var n = text.length()
	while pos < n:
		if text[pos] == " ":
			pos += 1
		while pos < n:
			if text[pos] == " " or text[pos] == "\n":
				break
			pos += 1
		var end_char = text[pos] if pos < n else ""
		var word_len = pos - word_start
		if word_len >= left:
			if word_len > 0 and text[word_start] == " ":
				word_start += 1
				word_len -= 1
			if word_len > max_width:
				pos -= word_len - max_width
				word_len = max_width
			out += "\n"
			box_w = maxi(box_w, line_w)
			box_h += 1
			line_w = 0
			left = max_width
			if box_h >= WINDOW_HEIGHT_MAX:
				break
		out += text.substr(word_start, word_len)
		line_w += word_len
		left -= word_len
		if end_char == "\n":
			pos += 1
			out += "\n"
			box_w = maxi(box_w, line_w)
			box_h += 1
			line_w = 0
			left = max_width
			if box_h >= WINDOW_HEIGHT_MAX:
				break
		word_start = pos
	if pos > 0:
		box_w = maxi(box_w, line_w)
		box_h += 1
	return [out, box_w, box_h]

# --- Message windows ----------------------------------------------------------------

## print / print.at: show a message window. Waits for ENTER/ESC (or the window
## timer in var 21) unless flag 15 asks for a non-blocking window.
func _print(msg: String, row: int = -1, col: int = -1, width: int = -1) -> int:
	_draw_message_box(msg, row, col, width)
	if _get_flag(FL_OUTPUT_MODE):
		_set_flag(FL_OUTPUT_MODE, false)
		return CMD_CONTINUE
	_window_timer = _get_var(V_WINDOW_TIMER) * 0.5
	return _begin_wait(Wait.MESSAGE, {})

func _system_message(msg: String) -> int:
	_draw_message_box(msg, -1, -1, -1)
	_window_timer = 0.0
	return _begin_wait(Wait.MESSAGE, {"system": true})

func _draw_message_box(msg: String, row: int, col: int, width: int) -> void:
	_close_window()
	var max_width = 30
	if width > 0:
		max_width = width
	var wrapped = _word_wrap(_printf(msg), max_width)
	var text: String = wrapped[0]
	var w: int = wrapped[1]
	var h: int = wrapped[2]
	var start_row = ((WINDOW_HEIGHT_MAX - h - 1) / 2) + 1 if row < 0 else row
	var text_row = start_row + game_row
	var text_col = (TEXT_COLS - w) / 2 if col < 0 else col
	var cells = []
	var r = 0
	var c = 0
	for ch in text:
		if ch == "\n":
			r += 1
			c = 0
			continue
		cells.append([text_row + r, text_col + c, ch.unicode_at(0)])
		c += 1
	window = {
		"x": text_col * 8 - 5, "y": (start_row + game_row) * 8 - 5,
		"w": w * 8 + 10, "h": h * 8 + 10, "cells": cells,
	}

func _close_window() -> void:
	window = {}

# --- Waiting (inner loops) ----------------------------------------------------------

func _begin_wait(state: int, data: Dictionary) -> int:
	wait_state = state
	_wait_data = data
	_wait_resume_logic = _cycle_active
	_window_cancelled = false
	return CMD_SUSPEND

func _process_wait_keys() -> void:
	while wait_state != Wait.NONE and not _key_queue.is_empty():
		var key = _key_queue.pop_front()
		if _wait_controller(key):
			continue
		match wait_state:
			Wait.MESSAGE:
				if key == AGI_KEY_ENTER:
					_finish_wait()
				elif key == AGI_KEY_ESCAPE:
					_window_cancelled = true
					_finish_wait()
			Wait.ANY_KEY:
				_finish_wait()
			Wait.CONFIRM:
				if key == AGI_KEY_ENTER:
					_wait_data["ok"] = true
					_finish_wait()
				elif key == AGI_KEY_ESCAPE:
					_finish_wait()
			Wait.STRING, Wait.NUMBER:
				_string_key(key)
			Wait.INVENTORY:
				_inventory_key(key)
			Wait.MENU:
				_menu_key(key)
			Wait.SAVE_DIALOG:
				_save_dialog_key(key)
			Wait.HINTS:
				_hints_key(key)

## Keys mapped by set.key still count while a message window or text input waits
## (ScummVM runs handleController before the inner loop sees the key). Enter and
## Esc keep their meaning for the wait. The controller becomes active for the next
## cycle, so logic 0 sees it: LSL1's Alt-X skips the age quiz that way even when
## pressed while a message is shown.
func _wait_controller(key: int) -> bool:
	if key == AGI_KEY_ENTER or key == AGI_KEY_ESCAPE:
		return false
	if wait_state != Wait.MESSAGE and wait_state != Wait.STRING and wait_state != Wait.NUMBER:
		return false
	for m in controller_keys:
		if m[0] == key:
			if not _pending_controllers.has(m[1]):
				_pending_controllers.append(m[1])
			return true
	return false

func _finish_wait() -> void:
	var state = wait_state
	var data = _wait_data
	wait_state = Wait.NONE
	_wait_data = {}
	match state:
		Wait.MESSAGE:
			_set_var(V_WINDOW_TIMER, 0)
			_close_window()
			show_obj = {}
		Wait.ANY_KEY:
			if data.get("pri", false):
				show_priority_screen = false
			if data.get("inventory", false):
				_graphics()
		Wait.CONFIRM:
			_close_window()
			if data.get("ok", false):
				if data.what == "quit":
					quit_requested.emit()
				elif data.what == "restart":
					_restart_pending = true
					_stack_logic.clear()
					_stack_ip.clear()
					_cycle_active = false
					return
		Wait.STRING:
			strings[data.dest] = _input_string
		Wait.NUMBER:
			_set_var(data.dest, int(_input_string) & 0xFF)
			_prompt_redraw()
		Wait.INVENTORY:
			if _inv_active >= 0 and _inv_active < _inv_items.size():
				_set_var(V_SEL_ITEM, _inv_items[_inv_active].nr)
			else:
				_set_var(V_SEL_ITEM, 0xFF)
			_graphics()
		Wait.MENU:
			menu_overlay = []
			menu_box = {}
			_status_draw()
		Wait.SAVE_DIALOG:
			menu_overlay = []
			menu_box = {}
			_finish_save_dialog(data)
		Wait.HINTS:
			_close_window()

func _confirm(msg: String, what: String) -> int:
	_draw_message_box(msg, -1, -1, -1)
	return _begin_wait(Wait.CONFIRM, {"what": what})

func _cmd_get_string(p: PackedByteArray) -> int:
	var dest = p[0]
	var row = p[2]
	var col = p[3]
	var maxlen = mini(p[4], 40)
	if row < 25:
		cur_row = row
		cur_col = col
	var lead = _message(p[1])
	if lead != "":
		_display_text(_word_wrap(_printf(lead), 40)[0])
	_input_string = ""
	_input_max = maxlen
	_wait_data = {}
	var r = _begin_wait(Wait.STRING, {"dest": dest, "row": cur_row, "col": cur_col})
	_draw_input()
	return r

func _cmd_get_num(p: PackedByteArray) -> int:
	_clear_lines(prompt_row, prompt_row, 0)
	cur_row = prompt_row
	cur_col = 0
	var lead = _message(p[0])
	if lead != "":
		_display_text(_word_wrap(_printf(lead), 40)[0])
	_input_string = ""
	_input_max = 3
	var r = _begin_wait(Wait.NUMBER, {"dest": p[1], "row": cur_row, "col": cur_col})
	_draw_input()
	return r

func _string_key(key: int) -> void:
	match key:
		AGI_KEY_ENTER:
			_finish_wait()
			return
		AGI_KEY_ESCAPE:
			_input_string = ""
			_finish_wait()
			return
		AGI_KEY_BACKSPACE:
			if _input_string.length() > 0:
				_input_string = _input_string.substr(0, _input_string.length() - 1)
		_:
			if key >= 0x20 and key <= 0x7F and _input_string.length() < _input_max:
				var ch = char(key)
				if wait_state == Wait.STRING or (ch >= "0" and ch <= "9"):
					_input_string += ch
	_draw_input()

func _draw_input() -> void:
	var row = _wait_data.get("row", prompt_row)
	var col = _wait_data.get("col", 0)
	for c in range(col, mini(TEXT_COLS, col + _input_max + 1)):
		_put_char(row, c, 32, text_fg, text_bg)
	cur_row = row
	cur_col = col
	_display_text(_input_string + cursor_char)

func _cmd_status() -> int:
	# Inventory screen (InventoryMgr::show)
	var saved = Vector2i(text_fg, text_bg)
	_text_screen_with(0, 15)
	_inv_items = []
	var row = 2
	var col = 1
	for i in range(object_locations.size()):
		if object_locations[i] == EGO_OWNED:
			var name = res.object_names[i] if i < res.object_names.size() else ""
			var c = col if col == 1 else col - name.length()
			_inv_items.append({"nr": i, "name": name, "row": row, "col": c})
			if col == 1:
				col = 39
			else:
				col = 1
				row += 1
	var select = _get_flag(FL_STATUS_SELECTS)
	_inv_active = 0
	if not select:
		_inv_active = -1
	else:
		for k in range(_inv_items.size()):
			if _inv_items[k].nr == _get_var(V_SEL_ITEM):
				_inv_active = k
	if _inv_items.is_empty():
		_inv_items.append({"nr": 0, "name": "nothing", "row": 2, "col": 19 - 3})
	_draw_inventory()
	cur_row = 24
	if select:
		cur_col = 2
		_display_text("Press ENTER to select, ESC to cancel")
	else:
		cur_col = 4
		_display_text("Press a key to return to the game")
	text_fg = saved.x
	text_bg = saved.y
	if select:
		return _begin_wait(Wait.INVENTORY, {})
	return _begin_wait(Wait.ANY_KEY, {"inventory": true})

## Draws the inventory list. The text attribute is restored afterwards: it is
## also redrawn while the player moves the selection, and leaving it black on
## white turned the input line white once the game resumed.
func _draw_inventory() -> void:
	var saved = Vector2i(text_fg, text_bg)
	cur_row = 0
	cur_col = 11
	text_fg = 0
	text_bg = 15
	_display_text("You are carrying:")
	for k in range(_inv_items.size()):
		var it = _inv_items[k]
		if k == _inv_active:
			text_fg = 15
			text_bg = 0
		else:
			text_fg = 0
			text_bg = 15
		cur_row = it.row
		cur_col = it.col
		_display_text(it.name)
	text_fg = saved.x
	text_bg = saved.y

func _inventory_key(key: int) -> void:
	var delta = 0
	match key:
		AGI_KEY_ENTER:
			_finish_wait()
			return
		AGI_KEY_ESCAPE:
			_inv_active = -1
			_finish_wait()
			return
		AGI_KEY_UP: delta = -2
		AGI_KEY_DOWN: delta = 2
		AGI_KEY_LEFT: delta = -1
		AGI_KEY_RIGHT: delta = 1
	var n = _inv_active + delta
	if delta != 0 and n >= 0 and n < _inv_items.size():
		_inv_active = n
		_draw_inventory()

func _text_screen() -> void:
	gfx_mode = false
	_clear_lines(0, TEXT_ROWS - 1, text_bg)

func _text_screen_with(fg: int, bg: int) -> void:
	gfx_mode = false
	text_fg = fg
	text_bg = bg
	_clear_lines(0, TEXT_ROWS - 1, bg)

func _graphics() -> void:
	# redrawScreen(): back to the game picture, status line and prompt
	gfx_mode = true
	t_char.fill(-1)
	_clear_text_hidden()
	_status_draw()
	_prompt_redraw()
	_compose()

func _cmd_show_obj(view_nr: int) -> int:
	var v = res.get_view(view_nr)
	if v.is_empty() or v.loops.is_empty() or v.loops[0].is_empty():
		return CMD_CONTINUE
	var cel = v.loops[0][0]
	show_obj = {"cel": cel, "x": ((SCRIPT_WIDTH - 1) - cel.w) / 2, "y": SCRIPT_HEIGHT - 1}
	_draw_message_box(v.description, -1, -1, -1)
	_window_timer = 0.0
	return _begin_wait(Wait.MESSAGE, {"system": true})

func _cmd_obj_status(n: int) -> int:
	var o = objs[n]
	var cycles = ["normal cycle", "end of loop", "reverse loop", "reverse cycle"]
	var motions = ["normal motion", "wandering", "following ego", "moving to a point", "normal motion"]
	return _system_message("Object %d:\nx: %d  xsize: %d\ny: %d  ysize: %d\npri: %d\nstepsize: %d\n%s\n%s" % [
		n, o.x, o.x_size, o.y, o.y_size, o.priority, o.step_size, cycles[o.cycle], motions[o.motion]])

# --- Parser -----------------------------------------------------------------------

## Accept any Rumplestiltskin spelling as the gnome's name in King's Quest 1
var easy_gnome_name := true
var _gnome_word_id := -1 # -1 = not looked up yet, 0 = not in this game

const _SEPARATORS = " ,.?!();:[]{}"
const _INVALID = "'`-\\\""

func _parse(input: String) -> void:
	ego_words = []
	# cleanUpInput
	var clean = ""
	var i = 0
	var n = input.length()
	while i < n:
		var ch = input[i]
		if _SEPARATORS.contains(ch) or _INVALID.contains(ch):
			i += 1
			continue
		while i < n:
			ch = input[i]
			if not _INVALID.contains(ch):
				clean += ch
			i += 1
			if i < n and _SEPARATORS.contains(input[i]):
				clean += " "
				break
	clean = clean.strip_edges(false, true)
	var lower = clean.to_lower()
	if easy_gnome_name:
		var gnome = _gnome_name_word(lower)
		if gnome > 0:
			ego_words = [[clean, gnome]]
			_set_flag(FL_ENTERED_CLI, true)
			_set_flag(FL_SAID_ACCEPTED, false)
			return
	var pos = 0
	var len = lower.length()
	while pos < len:
		if lower[pos] == " ":
			pos += 1
		var found = _find_word(lower, pos)
		var id: int = found[0]
		var flen: int = found[1]
		if id != 0: # 0 = ignored word ("a", "the", ...)
			ego_words.append([clean.substr(pos, flen), id if id > 0 else 0])
			if id < 0:
				_set_var(V_WORD_NOT_FOUND, ego_words.size())
				break
		pos += flen
	_set_flag(FL_ENTERED_CLI, ego_words.size() > 0)
	_set_flag(FL_SAID_ACCEPTED, false)

## King's Quest 1's gnome only takes his name spelled with an upside-down
## alphabet, "ifnkovhgroghprm". With easy_gnome_name, any spelling of
## Rumplestiltskin (one or more words, up to two letters off) is read as that
## word. Works on every version whose dictionary has the word; returns its id,
## or 0 when the input isn't a Rumplestiltskin or the game has no such word.
func _gnome_name_word(lower: String) -> int:
	if _gnome_word_id < 0:
		_gnome_word_id = 0
		for entry in res.dictionary.get("i", []):
			if entry[0] == "ifnkovhgroghprm":
				_gnome_word_id = entry[1]
	if _gnome_word_id == 0:
		return 0
	var letters = ""
	for ch in lower:
		if ch >= "a" and ch <= "z":
			letters += ch
	if letters.length() < 12 or letters.length() > 18:
		return 0
	for name in ["rumpelstiltskin", "rumplestiltskin", "rumpelstilzchen"]:
		if _edit_distance(letters, name) <= 2:
			return _gnome_word_id
	return 0

static func _edit_distance(a: String, b: String) -> int:
	var prev = PackedInt32Array()
	for j in b.length() + 1:
		prev.append(j)
	for i in a.length():
		var cur = PackedInt32Array([i + 1])
		for j in b.length():
			var cost = 0 if a[i] == b[j] else 1
			cur.append(mini(mini(prev[j + 1] + 1, cur[j] + 1), prev[j] + cost))
		prev = cur
	return prev[b.length()]

## Returns [word id (-1 unknown, 0 ignore), length consumed]
func _find_word(s: String, start: int) -> Array:
	var left = s.length() - start
	var first = s[start]
	var id = -1
	var found_len = 0
	if (first >= "a" and first <= "z") or (first >= "0" and first <= "9" and res.dictionary.has(first)):
		if start + 1 < s.length() and s[start + 1] == " " and (first == "a" or first == "i"):
			id = 0
		for entry in res.dictionary.get(first, []):
			var word: String = entry[0]
			var wl = word.length()
			if wl <= left and s.substr(start, wl) == word:
				if start + wl >= s.length() or s[start + wl] == " ":
					id = entry[1]
					found_len = wl
					if left == wl:
						break
	if found_len == 0:
		var p = start
		while p < s.length() and s[p] != " ":
			p += 1
		found_len = p - start
	return [id, found_len]

# --- Menu -------------------------------------------------------------------------

func _open_menu() -> void:
	if menus.is_empty():
		return
	_menu_cur = clampi(_menu_cur, 0, menus.size() - 1)
	_menu_item = _first_enabled(_menu_cur)
	_build_menu_overlay()
	_begin_wait(Wait.MENU, {})

func _first_enabled(m: int) -> int:
	var items = menus[m].items
	for k in range(items.size()):
		if items[k].enabled:
			return k
	return 0

func _build_menu_overlay() -> void:
	menu_overlay = []
	# Menu bar on the status row, white background
	menu_overlay.append([status_row, 0, " ".repeat(TEXT_COLS), 0, 15])
	var col = 1
	for k in range(menus.size()):
		var name: String = menus[k].name
		menus[k]["col"] = col
		if k == _menu_cur:
			menu_overlay.append([status_row, col, name, 15, 0])
		else:
			menu_overlay.append([status_row, col, name, 0, 15])
		col += name.length() + 1
	var items = menus[_menu_cur].items
	var width = 0
	for it in items:
		width = maxi(width, it.text.length())
	var mcol = mini(menus[_menu_cur].col, TEXT_COLS - width - 1)
	var row = status_row + 2
	# The box starts right under the menu bar
	menu_box = {"x": (mcol - 1) * 8, "y": (row - 1) * 8, "w": (width + 2) * 8, "h": (items.size() + 1) * 8 + 4}
	for k in range(items.size()):
		var it = items[k]
		var fg = 0 if it.enabled else 8
		if k == _menu_item:
			menu_overlay.append([row + k, mcol, it.text, 15, 0])
		else:
			menu_overlay.append([row + k, mcol, it.text, fg, 15])

func _menu_key(key: int) -> void:
	var items = menus[_menu_cur].items
	match key:
		AGI_KEY_ESCAPE:
			_finish_wait()
			return
		AGI_KEY_ENTER:
			if _menu_item < items.size() and items[_menu_item].enabled:
				if items[_menu_item].slot == HINT_SLOT:
					_finish_wait()
					_open_hints()
					return
				controller_occurred[items[_menu_item].slot] = 1
				_finish_wait()
			return
		AGI_KEY_LEFT:
			_menu_cur = (_menu_cur - 1 + menus.size()) % menus.size()
			_menu_item = _first_enabled(_menu_cur)
		AGI_KEY_RIGHT:
			_menu_cur = (_menu_cur + 1) % menus.size()
			_menu_item = _first_enabled(_menu_cur)
		AGI_KEY_UP:
			if items.size() > 0:
				_menu_item = (_menu_item - 1 + items.size()) % items.size()
		AGI_KEY_DOWN:
			if items.size() > 0:
				_menu_item = (_menu_item + 1) % items.size()
	_build_menu_overlay()

# --- Hints ------------------------------------------------------------------------

func _get_hints() -> AGIHints:
	if _hints_for != game_id:
		_hints_for = game_id
		_hints = AGIHints.load_for(game_id)
	return _hints

## Called when the game submits its menu: if there are hints for this game, add
## a Hints item to the Special menu, or a Hints menu when there is none
func _add_hint_menu() -> void:
	if _get_hints() == null:
		return
	for m in menus:
		for item in m.items:
			if item.slot == HINT_SLOT:
				return # already there (the menu is submitted again after a restart)
	var target = null
	for m in menus:
		if m.name.strip_edges().to_lower() == "special":
			target = m
	if target == null:
		target = {"name": "Hints", "items": []}
		menus.append(target)
	var width = 5
	for item in target.items:
		width = maxi(width, item.text.length())
	target.items.append({"text": "Hints".rpad(width), "slot": HINT_SLOT, "enabled": true})

func _open_hints() -> void:
	var h = _get_hints()
	var list = h.available(self) if h else []
	if list.is_empty():
		_system_message("There are no hints for this situation.")
	elif list.size() == 1:
		_show_hint(list, 0)
	else:
		var text = "Hints\n"
		for i in mini(list.size(), 9):
			text += "\n%d. %s" % [i + 1, list[i].question]
		text += "\n\nPress the number of a question, or ESC to close."
		_draw_message_box(text, -1, -1, 34)
		_begin_wait(Wait.HINTS, {"list": list, "sel": -1})

## Show a hint with every level up to the highest one seen so far
func _show_hint(list: Array, sel: int) -> void:
	var e: Dictionary = list[sel]
	var id = str(e.get("id", e.question))
	var last = e.levels.size() - 1
	var level = clampi(int(hint_levels.get(id, 0)), 0, last)
	hint_levels[id] = level
	var text = str(e.question) + "\n"
	for l in level + 1:
		text += "\n%d. %s" % [l + 1, _hints.level_text(e, l, self)]
	text += "\n\nENTER for a stronger hint, ESC to close." if level < last else "\n\nPress ESC to close."
	_draw_message_box(text, -1, -1, 34)
	_begin_wait(Wait.HINTS, {"list": list, "sel": sel})

func _hints_key(key: int) -> void:
	var list: Array = _wait_data.list
	var sel: int = _wait_data.sel
	if key == AGI_KEY_ESCAPE:
		_finish_wait()
	elif sel < 0:
		var n = key - 0x31 # "1"
		if n >= 0 and n < mini(list.size(), 9):
			_show_hint(list, n)
	elif key == AGI_KEY_ENTER:
		var e: Dictionary = list[sel]
		var id = str(e.get("id", e.question))
		if int(hint_levels.get(id, 0)) < e.levels.size() - 1:
			hint_levels[id] = int(hint_levels.get(id, 0)) + 1
			_show_hint(list, sel)
		else:
			_finish_wait()

# --- Sound ------------------------------------------------------------------------
# Like ScummVM's SoundMgr: starting a sound stops the previous one (which sets
# that one's flag), the new sound's flag is cleared and set again when it ends.
# With the Sound flag (9) off the sound still runs, silently, so timing holds.

func _start_sound(nr: int, flag: int) -> void:
	_stop_sound()
	_sound_flag = flag
	_set_flag(flag, false)
	sound.play(res.get_sound(nr))
	_check_sound_end()

func _stop_sound() -> void:
	sound.stop()
	sound.finished = false
	if _sound_flag >= 0:
		_set_flag(_sound_flag, true)
	_sound_flag = -1

func _check_sound_end() -> void:
	if not sound.finished:
		return
	sound.finished = false
	if _sound_flag >= 0:
		_set_flag(_sound_flag, true)
	_sound_flag = -1

# --- Save / restore -------------------------------------------------------------------
# Saves go to user://saves/<game id>/slotN.sav: a header {version, game, desc}
# followed by the state from _save_state(). The picture is stored as _pic_log and
# replayed. After a restore, logic 0 starts over with flag 12 set (like the
# original interpreter, which exits all logics after restoring).

const SAVE_SLOTS = 12
const SAVE_VERSION = 1
const SAVE_DESC_MAX = 30
const _OBJ_FIELDS = ["x", "y", "x_prev", "y_prev", "x_size", "y_size", "view_nr", "loop_nr",
	"cel_nr", "priority", "flags", "step_size", "step_time", "step_time_count", "cycle_time",
	"cycle_time_count", "direction", "motion", "cycle", "loop_flag", "ignore_loop_flag", "wander_count",
	"follow_step_size", "follow_flag", "follow_count", "move_x", "move_y", "move_step_size", "move_flag"]

func _save_dir() -> String:
	var id = game_id if game_id != "" else res.game_dir.trim_suffix("/").get_file()
	id = id.validate_filename()
	if id == "":
		id = "game"
	return "user://saves".path_join(id)

func _slot_path(slot: int) -> String:
	return _save_dir().path_join("slot%d.sav" % (slot + 1))

## Descriptions of all slots ("" = empty)
func list_saves() -> PackedStringArray:
	var out := PackedStringArray()
	for i in range(SAVE_SLOTS):
		var desc = ""
		var f = FileAccess.open(_slot_path(i), FileAccess.READ)
		if f != null:
			var header = f.get_var()
			if header is Dictionary:
				desc = str(header.get("desc", "?"))
		out.append(desc)
	return out

func save_game(slot: int, desc: String) -> bool:
	DirAccess.make_dir_recursive_absolute(_save_dir())
	var f = FileAccess.open(_slot_path(slot), FileAccess.WRITE)
	if f == null:
		printerr("[AGI] Can't write save ", _slot_path(slot), ": ", FileAccess.get_open_error())
		return false
	f.store_var({"version": SAVE_VERSION, "game": game_id, "desc": desc})
	f.store_var(_save_state())
	return true

func restore_game(slot: int) -> bool:
	var f = FileAccess.open(_slot_path(slot), FileAccess.READ)
	if f == null:
		return false
	var header = f.get_var()
	var state = f.get_var()
	if not (header is Dictionary) or not (state is Dictionary) or header.get("version", 0) != SAVE_VERSION:
		printerr("[AGI] Save ", _slot_path(slot), " is unreadable")
		return false
	_load_state(state)
	return true

func _save_state() -> Dictionary:
	var objects = []
	for o in objs:
		if o.flags == 0 and not o.has_view():
			continue
		var d = {"nr": o.nr, "has_view": o.has_view()}
		for k in _OBJ_FIELDS:
			d[k] = o.get(k)
		objects.append(d)
	var menu_enabled = []
	for m in menus:
		var en = []
		for it in m.items:
			en.append(it.enabled)
		menu_enabled.append(en)
	return {
		"vars": vars, "flags": flags, "strings": strings,
		"object_locations": object_locations, "objects": objects,
		"controller_keys": controller_keys, "scan_start": _scan_start,
		"menu_enabled": menu_enabled, "game_id": game_id,
		"horizon": horizon, "player_control": player_control,
		"block": [block_active, block_x1, block_y1, block_x2, block_y2],
		"pic_log": _pic_log,
		"text": [text_fg, text_bg, game_row, prompt_row, status_row, status_enabled, prompt_enabled, cursor_char],
		"last_input": last_input,
		"hint_levels": hint_levels,
	}

func _load_state(st: Dictionary) -> void:
	vars = st.vars
	flags = st.flags
	strings = st.strings
	object_locations = st.object_locations
	controller_keys = st.controller_keys
	_scan_start = st.scan_start
	game_id = st.game_id
	horizon = st.horizon
	player_control = st.player_control
	var b = st.block
	block_active = b[0]; block_x1 = b[1]; block_y1 = b[2]; block_x2 = b[3]; block_y2 = b[4]
	var t = st.text
	text_fg = t[0]; text_bg = t[1]; game_row = t[2]; prompt_row = t[3]; status_row = t[4]
	status_enabled = t[5]; prompt_enabled = t[6]; cursor_char = t[7]
	last_input = st.get("last_input", "")
	hint_levels = st.get("hint_levels", {})
	var me: Array = st.menu_enabled
	for m in range(mini(me.size(), menus.size())):
		for k in range(mini(me[m].size(), menus[m].items.size())):
			menus[m].items[k].enabled = me[m][k]

	# Screen objects: reset, then restore fields and look up their cels again
	for i in range(objs.size()):
		var o = ScreenObj.new()
		o.nr = i
		objs[i] = o
	for d in st.objects:
		var o: ScreenObj = objs[d.nr]
		for k in _OBJ_FIELDS:
			if d.has(k): # saves from older versions may lack newer fields
				o.set(k, d[k])
		if d.has_view:
			var v = res.get_view(o.view_nr)
			if v.is_empty() or v.loops.is_empty():
				continue
			o.view = v
			o.loop_count = v.loops.size()
			o.loop_nr = mini(o.loop_nr, o.loop_count - 1)
			var cels = v.loops[o.loop_nr]
			o.cel_count = cels.size()
			if cels.is_empty():
				continue
			o.cel_nr = mini(o.cel_nr, cels.size() - 1)
			o.cel = cels[o.cel_nr]

	_stop_sound()

	# Rebuild the picture
	pic_vis.fill(15)
	pic_pri.fill(4)
	pic_hi = PackedByteArray()
	var entries: Array = st.pic_log
	_pic_log = []
	for e in entries:
		match e[0]:
			"draw": _draw_pic(e[1], true)
			"overlay": _draw_pic(e[1], false)
			"add":
				var a = e[1]
				_add_to_pic(a[0], a[1], a[2], a[3], a[4], a[5], a[6])

	# Screen
	window = {}
	show_obj = {}
	menu_overlay = []
	menu_box = {}
	show_priority_screen = false
	prompt_text = ""
	_show_pic()
	_graphics()

func _open_save_dialog(saving: bool) -> int:
	_stop_sound()
	var slots = list_saves()
	if not saving:
		var any = false
		for d in slots:
			if d != "":
				any = true
		if not any:
			return _system_message("There are no games to restore.")
	var sel = 0
	if not saving:
		while slots[sel] == "":
			sel += 1
	var r = _begin_wait(Wait.SAVE_DIALOG, {"saving": saving, "slots": slots, "sel": sel, "editing": false, "text": "", "done": false})
	_build_save_dialog()
	return r

func _build_save_dialog() -> void:
	var d = _wait_data
	var lines: PackedStringArray
	if d.saving:
		if d.editing:
			lines = ["How would you like to describe this", "saved game? Press ENTER to save,", "ESC to choose another slot.", ""]
		else:
			lines = ["Use the arrow keys to select the", "slot in which you wish to save the", "game. Press ENTER to save in the", "slot, ESC to not save a game."]
	else:
		lines = ["Use the arrow keys to select the", "game you wish to restore. Press", "ENTER to restore the game, ESC to", "not restore a game."]
	# 36 text columns inside a frame one column wider on each side
	var col = 2
	var row = 3
	var width = 36
	menu_overlay = []
	menu_box = {"x": (col - 1) * 8, "y": (row - 1) * 8 + 4, "w": (width + 2) * 8, "h": (lines.size() + SAVE_SLOTS + 2) * 8}
	for k in range(lines.size()):
		menu_overlay.append([row + k, col, lines[k].rpad(width), 0, 15])
	var top = row + lines.size() + 1
	for i in range(SAVE_SLOTS):
		var desc: String = d.slots[i]
		if d.editing and i == d.sel:
			desc = d.text + cursor_char
		var text = (" %2d. %s" % [i + 1, desc]).rpad(width)
		if i == d.sel:
			menu_overlay.append([top + i, col, text, 15, 0])
		else:
			var fg = 0 if (d.saving or desc != "") else 8
			menu_overlay.append([top + i, col, text, fg, 15])

func _save_dialog_key(key: int) -> void:
	var d = _wait_data
	if d.editing:
		match key:
			AGI_KEY_ENTER:
				if d.text.strip_edges() != "":
					d.done = true
					_finish_wait()
					return
			AGI_KEY_ESCAPE:
				d.editing = false
			AGI_KEY_BACKSPACE:
				d.text = d.text.substr(0, maxi(0, d.text.length() - 1))
			_:
				if key >= 0x20 and key < 0x7F and d.text.length() < SAVE_DESC_MAX:
					d.text += char(key)
		_build_save_dialog()
		return
	match key:
		AGI_KEY_ESCAPE:
			_finish_wait()
			return
		AGI_KEY_ENTER:
			if d.saving:
				d.editing = true
				d.text = d.slots[d.sel]
			elif d.slots[d.sel] != "":
				d.done = true
				_finish_wait()
				return
		AGI_KEY_UP, AGI_KEY_DOWN:
			var step = -1 if key == AGI_KEY_UP else 1
			var n = d.sel
			for _i in range(SAVE_SLOTS):
				n = (n + step + SAVE_SLOTS) % SAVE_SLOTS
				if d.saving or d.slots[n] != "":
					break
			d.sel = n
	_build_save_dialog()

func _finish_save_dialog(d: Dictionary) -> void:
	if not d.get("done", false):
		return
	if d.saving:
		if not save_game(d.sel, d.text.strip_edges()):
			_system_message("The game could not be saved.")
		return
	if not restore_game(d.sel):
		_system_message("The game could not be restored.")
		return
	# Start the cycle over from logic 0, as after new.room
	_set_flag(FL_RESTORE_JUST_RAN, true)
	_stack_logic.clear()
	_stack_ip.clear()
	_set_var(V_WORD_NOT_FOUND, 0)
	_set_var(V_BORDER_OBJ, 0)
	_set_var(V_BORDER_OBJ_NR, 0)
	_cycle_score = _get_var(V_SCORE)
	controller_occurred.fill(0)
	_pending_controllers.clear()
	_key_queue.clear()
	if _cycle_active:
		_push_logic(0)

# --- Output -------------------------------------------------------------------------

## Render the 320x200 screen as palette indices (0-15). With a hi-res picture,
## game-area pixels that show the bare picture are HIRES_MARK instead.
func render_screen() -> PackedByteArray:
	var fb := PackedByteArray()
	fb.resize(SCREEN_W * SCREEN_H)
	fb.fill(0)
	text_glyphs = {}
	if gfx_mode:
		var src: PackedByteArray = comp_pri if show_priority_screen else shown_vis
		if show_obj.size() > 0:
			src = src.duplicate()
			_blit_cel(src, show_obj.cel, show_obj.x, show_obj.y)
		var rep_on = shown_pic_image >= 0 or shown_over_image >= 0
		var raw: PackedByteArray = shown_raw if (not show_priority_screen and (not shown_hi.is_empty() or rep_on)) else PackedByteArray()
		var y0 = game_row * 8
		# Per-pixel tests decided once (calls in the loop cost more than the copy)
		var use_raw = not raw.is_empty()
		var use_over = rep_on and not shown_over.is_empty()
		var mark_hi = shown_pic_image >= 0 or not shown_hi.is_empty()
		for y in range(SCRIPT_HEIGHT):
			var sy = y0 + y
			if sy >= SCREEN_H:
				break
			var srow = y * SCRIPT_WIDTH
			var d = sy * SCREEN_W
			if not use_raw:
				for x in range(srow, srow + SCRIPT_WIDTH):
					var c = src[x]
					fb[d] = c
					fb[d + 1] = c
					d += 2
				continue
			for x in range(srow, srow + SCRIPT_WIDTH):
				var c = src[x]
				if raw[x] == c:
					if use_over and shown_over[x] != 0:
						c += OVERLAY_MARK # drawn by an overlay
					elif mark_hi:
						c = HIRES_MARK
				fb[d] = c
				fb[d + 1] = c
				d += 2
	_update_sprite_mask()
	# Text cells; sprites shown after the text cover it (text_hidden)
	var under = fb.duplicate() if _any_text_hidden and gfx_mode else PackedByteArray()
	for row in range(TEXT_ROWS):
		for col in range(TEXT_COLS):
			var i = row * TEXT_COLS + col
			if t_char[i] < 0:
				continue
			var hidden = _cell_hidden(row, col) if not under.is_empty() else 0
			if hidden == 0:
				_draw_glyph(fb, row * 8, col * 8, t_char[i], t_fg[i], t_bg[i])
			elif hidden == 1:
				# Partly covered: the bitmap glyph, then the covered pixels back
				var hr = hires_text
				hires_text = false
				_draw_glyph(fb, row * 8, col * 8, t_char[i], t_fg[i], t_bg[i])
				hires_text = hr
				var y0 = game_row * 8
				for gy in range(maxi(0, row * 8 - y0), mini(SCRIPT_HEIGHT, row * 8 + 8 - y0)):
					for gx in range(col * 4, col * 4 + 4):
						if text_hidden[gy * SCRIPT_WIDTH + gx]:
							var f = (gy + y0) * SCREEN_W + gx * 2
							fb[f] = under[f]
							fb[f + 1] = under[f + 1]
	# Message window
	if not window.is_empty():
		_draw_box(fb, window.x, window.y + 0, window.w, window.h, 15, 4)
		for cell in window.cells:
			_draw_glyph(fb, cell[0] * 8, cell[1] * 8, cell[2], 0, 15)
	# Menu
	if not menu_overlay.is_empty():
		if not menu_box.is_empty():
			_draw_box(fb, menu_box.x, menu_box.y, menu_box.w, menu_box.h, 15, 0)
		for e in menu_overlay:
			var s: String = e[2]
			for k in range(s.length()):
				_draw_glyph(fb, e[0] * 8, (e[1] + k) * 8, s.unicode_at(k), e[3], e[4])
	return fb

## sprite_mask for the front end: shown_mask, minus whatever text, the message
## window and menus cover (they are drawn over the sprites)
func _update_sprite_mask() -> void:
	if not replace_views or not gfx_mode or show_priority_screen or shown_sprites.is_empty():
		sprite_mask = PackedByteArray()
		return
	sprite_mask = shown_mask.duplicate()
	var y0 = game_row * 8
	for row in range(TEXT_ROWS):
		for col in range(TEXT_COLS):
			if t_char[row * TEXT_COLS + col] >= 0:
				_clear_mask_rect(col * 8, row * 8, 8, 8, y0)
	if not window.is_empty():
		_clear_mask_rect(window.x, window.y, window.w, window.h, y0)
	if not menu_box.is_empty():
		_clear_mask_rect(menu_box.x, menu_box.y, menu_box.w, menu_box.h, y0)
	for e in menu_overlay:
		_clear_mask_rect(e[1] * 8, e[0] * 8, String(e[2]).length() * 8, 8, y0)
	if _any_text_hidden and window.is_empty() and menu_overlay.is_empty():
		# Sprites shown over text cover it
		for i in range(sprite_mask.size()):
			if text_hidden[i]:
				sprite_mask[i] = shown_mask[i]

## Clear sprite_mask under a rectangle given in 320x200 screen pixels
func _clear_mask_rect(px: int, py: int, w: int, h: int, y0: int) -> void:
	var x_from = maxi(0, px / 2)
	var x_to = mini(SCRIPT_WIDTH, (px + w + 1) / 2)
	for y in range(maxi(0, py - y0), mini(SCRIPT_HEIGHT, py + h - y0)):
		var r = y * SCRIPT_WIDTH
		for x in range(x_from, x_to):
			sprite_mask[r + x] = 0

func _blit_cel(buf: PackedByteArray, cel: Dictionary, x: int, y: int) -> void:
	var top = y - cel.h + 1
	for row in range(cel.h):
		for col in range(cel.w):
			var c = cel.pix[row * cel.w + col]
			if c == cel.key:
				continue
			var sx = x + col
			var sy = top + row
			if sx >= 0 and sx < SCRIPT_WIDTH and sy >= 0 and sy < SCRIPT_HEIGHT:
				buf[sy * SCRIPT_WIDTH + sx] = c

func _draw_glyph(fb: PackedByteArray, py: int, px: int, ch: int, fg: int, bg: int) -> void:
	if hires_text:
		var key = py * SCREEN_W + px
		var code = ch & 0x7F
		if code > 32 and code < 127:
			_fill_rect(fb, px, py, 8, 8, bg)
			text_glyphs[key] = Vector2i(code, fg)
			return
		text_glyphs.erase(key)
	var base = (ch & 0x7F) * 8
	for r in range(8):
		var y = py + r
		if y < 0 or y >= SCREEN_H:
			continue
		var bits: int = AGIFont.GLYPHS[base + r]
		var row = y * SCREEN_W
		for c in range(8):
			var x = px + c
			if x >= 0 and x < SCREEN_W:
				fb[row + x] = fg if (bits >> c) & 1 else bg

func _draw_box(fb: PackedByteArray, x: int, y: int, w: int, h: int, bg: int, line: int) -> void:
	_fill_rect(fb, x, y, w, h, bg)
	if hires_text and not text_glyphs.is_empty():
		# Characters (all on the 8x8 grid) that the box covers are gone
		for cy in range(maxi(0, y - y % 8 - 8), y + h, 8):
			for cx in range(maxi(0, x - x % 8 - 8), x + w, 8):
				if cx + 8 > x and cy + 8 > y:
					text_glyphs.erase(cy * SCREEN_W + cx)
	if line == bg:
		return
	# EGA frame (GfxMgr::drawBox): lines inset 2px horizontally, 1px vertically
	_fill_rect(fb, x + 2, y + 1, w - 4, 1, line)
	_fill_rect(fb, x + w - 4, y + 2, 2, h - 4, line)
	_fill_rect(fb, x + 2, y + h - 2, w - 4, 1, line)
	_fill_rect(fb, x + 2, y + 2, 2, h - 4, line)

func _fill_rect(fb: PackedByteArray, x: int, y: int, w: int, h: int, color: int) -> void:
	for yy in range(maxi(0, y), mini(SCREEN_H, y + h)):
		var row = yy * SCREEN_W
		for xx in range(maxi(0, x), mini(SCREEN_W, x + w)):
			fb[row + xx] = color
