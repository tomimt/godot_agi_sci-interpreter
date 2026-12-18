class_name SCISound
extends RefCounted
## SCI0 DoSound (ScummVM sound/soundcmd.cpp, music.cpp, midiparser_sci.cpp): the
## song player. The sound itself comes from a driver: SCIPCjr (PC speaker or
## PCjr/Tandy), SCIAdlib (AdLib, also the music of Sound Blaster) or SCIMidi
## (General MIDI on the SoundFont at `soundfont_path`), all with
## the same interface (init_track, send, tick, render, all_off, set_volume,
## voices). With Sound Blaster, sounds that carry a digital sample play that
## sample instead of their notes.
##
## An SCI0 sound resource: 1 byte (2 = a digital sample follows the song), 16
## channels x 2 bytes (voice count, then the play mask that says which devices
## play the channel: 0x01 MT-32, 0x04 AdLib, 0x10 PCjr, 0x20 PC speaker), then
## one event stream: delta times in 1/60 s ticks (each F8 adds 240), MIDI events
## with running status, FC ends the song. On channel 15 a program change sets the
## signal (7F marks the loop point) and controller 60h adds to a cue counter
## (signal 7Fh + counter). At the end the song loops while `loop` (-1 for ever,
## decremented each time) allows, otherwise it stops with signal FFFFh. Signals
## are written to the sound object by update_cues(), which GetEvent calls. A
## digital sample (after the FC bytes) has a 44-byte header (rate at 14, size at
## 32) and unsigned 8-bit data.
##
## As in SCI0, one song plays at a time: a song started while another plays
## pauses the old one if its priority is higher, otherwise it waits (paused) and
## starts when the playing one stops. Digital samples play beside the song, one
## at a time. Song time is wall-clock ticks, the same for cues and audio. The VM
## thread changes the slots and the main thread mixes audio from them, so both
## go through `mutex`.

const STATE_STOPPED = 0
const STATE_INITIALIZED = 1
const STATE_PAUSED = 2
const STATE_PLAYING = 3
const SIGNAL_END = 0xFFFF
const SAMPLE_GAIN = 0.5

enum Mode { PC_SPEAKER, PCJR, ADLIB, SOUND_BLASTER, MIDI }

## The SoundFont for Mode.MIDI (set by the host)
static var soundfont_path := ""

var vm: SCIVM
var slots := {} # sound object -> slot dict
var _songs := {} # resource number -> parsed song
var _time_counter := 0
var master_volume := 15
var sound_on := true
var mutex := Mutex.new()
var trace := false # log plays, stops and queue decisions

var mode := Mode.PCJR
var mix_rate := 22050
var driver # SCIPCjr, SCIAdlib or SCIMidi
var _tick_left := 0 # samples until the next 60 Hz tick
# Handed from the VM thread to mix() (see the audio section)
var _timeline := [] # [wall ms, slot or null, gen, song tick, loop]
var _mark_slot = null
var _mark_gen := -1
var _sample_queue := [] # [slot, gen] of digital samples started
# mix() state
var _seg = null # the song being played: {s: slot, ms, tick, wrap}
var _sample = null # [slot, gen] of the sample playing
var _sample_pos := 0.0
var _mix_ms := -1

func _init(machine: SCIVM) -> void:
	vm = machine
	set_mode(Mode.PCJR)

## Pick the sound device. Call before the game runs.
func set_mode(m: Mode) -> void:
	mutex.lock()
	mode = m
	var sf: SoundFont = SoundFont.get_cached(soundfont_path) if m == Mode.MIDI and soundfont_path != "" else null
	if m == Mode.MIDI and sf == null:
		printerr("[SCI] No SoundFont for General MIDI (%s), using Tandy" % soundfont_path)
		m = Mode.PCJR
		mode = m
	if m == Mode.ADLIB or m == Mode.SOUND_BLASTER:
		driver = SCIAdlib.new(vm.res.read_sci(SCIResources.TYPE_PATCH, 3), mix_rate)
	elif m == Mode.MIDI:
		driver = SCIMidi.new(sf, vm.res.read_sci(SCIResources.TYPE_PATCH, 1), vm.res.read_sci(SCIResources.TYPE_PATCH, 4), mix_rate)
	else:
		driver = SCIPCjr.new(m == Mode.PC_SPEAKER, mix_rate)
	driver.set_volume(master_volume, sound_on)
	_songs = {}
	_seg = null
	mutex.unlock()

## True if the game has AdLib instruments (patch 3)
static func has_adlib(res: SCIResources) -> bool:
	return res.has_resource(SCIResources.TYPE_PATCH, 3)

## True if the game has MT-32 or GM instrument data (patch 1 or 4) for SCIMidi
static func has_midi(res: SCIResources) -> bool:
	return res.has_resource(SCIResources.TYPE_PATCH, 1) or res.has_resource(SCIResources.TYPE_PATCH, 4)

func voices() -> int:
	return driver.voices()

func _now() -> int:
	return Time.get_ticks_msec() * 60 / 1000

## Parse a song: timing events [tick, kind, value] (kind 0 signal, 1 cue add,
## 2 loop point), note events [tick, status, p1, p2] for the synth, the header
## and the length in ticks.
func _song(nr: int) -> Dictionary:
	if _songs.has(nr):
		return _songs[nr]
	var d = vm.res.read_sci(SCIResources.TYPE_SOUND, nr)
	var events = []
	var notes = []
	var tick = 0
	var p = 33
	var running = 0
	while p < d.size():
		while p < d.size() and d[p] == 0xF8:
			tick += 240
			p += 1
		if p >= d.size():
			break
		tick += d[p]
		p += 1
		if p >= d.size():
			break
		var ev = running
		if d[p] >= 0x80:
			ev = d[p]
			p += 1
		if ev < 0x80:
			break
		running = ev
		var cmd = ev >> 4
		var ch = ev & 0x0F
		if ev == 0xFC:
			p -= 1 if d[p - 1] == 0xFC else 0
			break
		match cmd:
			0xC, 0xD:
				var v = d[p] if p < d.size() else 0
				p += 1
				if cmd == 0xC and ch == 15:
					events.append([tick, 2 if v == 0x7F else 0, v])
				elif cmd == 0xC:
					notes.append([tick, ev, v, 0])
			0x8, 0x9, 0xA, 0xB, 0xE:
				var c1 = d[p] if p < d.size() else 0
				var c2 = d[p + 1] if p + 1 < d.size() else 0
				p += 2
				if cmd == 0xB and ch == 15 and c1 == 0x60:
					events.append([tick, 1, c2])
				elif ch != 15 and cmd != 0xA:
					notes.append([tick, ev, c1, c2])
			0xF:
				match ev & 0x0F:
					0x2:
						p += 2
					0x3:
						p += 1
					0x0:
						while p < d.size() and d[p] != 0xF7:
							p += 1
						p += 1
					0xF:
						p += 1
						var n = 0
						while p < d.size():
							var b = d[p]
							p += 1
							n = (n << 7) | (b & 0x7F)
							if b < 0x80:
								break
						p += n
	var loop_tick = 0
	for e in events:
		if e[1] == 2:
			loop_tick = e[0]
	var loop_note = 0
	while loop_note < notes.size() and notes[loop_note][0] < loop_tick:
		loop_note += 1
	var header = d.slice(0, 33) if d.size() >= 33 else PackedByteArray()
	var s = {"events": events, "notes": notes, "header": header, "loop_tick": loop_tick,
		"loop_note": loop_note, "length": tick}
	# Sound Blaster: a sound with a digital sample plays only the sample
	if mode == Mode.SOUND_BLASTER and d.size() > 0 and d[0] == 2:
		while p < d.size() and d[p] == 0xFC:
			p += 1
		if p + 44 <= d.size():
			var rate = d.decode_u16(p + 14)
			var size = mini(d.decode_u16(p + 32), d.size() - p - 44)
			if rate > 0 and size > 0:
				s = {"events": [], "notes": [], "header": PackedByteArray(), "loop_tick": 0,
					"loop_note": 0, "length": int(ceil(size * 60.0 / rate)),
					"sample": d.slice(p + 44, p + 44 + size), "sample_rate": rate}
	if not s.has("sample"):
		driver.prepare(s)
	_songs[nr] = s
	return s

func _sel(n: String) -> int:
	return vm.sel.get(n, -1)

func _gp(obj: int, n: String) -> int:
	return vm.get_prop(obj, _sel(n))

func _sp(obj: int, n: String, v: int) -> void:
	vm.set_prop(obj, _sel(n), v)

func _new_slot(nr: int) -> Dictionary:
	return {"nr": nr, "song": _song(nr), "loop": 0, "status": STATE_STOPPED, "priority": 0,
		"time": 0, "pause_count": 0, "start": 0, "elapsed": 0, "next": 0, "signal": 0,
		"data_inc": 0, "ended": false, "cut": false, "gen": 0, "loops": 0,
		"a_gen": -1, "a_next": 0, "a_loop": 0, "a_done": false}

func _init_sound(obj: int) -> void:
	if slots.has(obj):
		_stop(obj)
		slots.erase(obj)
	slots[obj] = _new_slot(_gp(obj, "number"))
	_sp(obj, "handle", obj)
	_sp(obj, "state", STATE_INITIALIZED)

## The slots in play order: priority, then the most recently started first
func _playlist() -> Array:
	var objs = slots.keys()
	objs.sort_custom(func(a, b):
		var sa = slots[a]
		var sb = slots[b]
		return sa.priority > sb.priority or (sa.priority == sb.priority and sa.time > sb.time))
	return objs

## The first song (digital samples left out) in play order with this status
func _first_with(status: int) -> int:
	for o in _playlist():
		if slots[o].status == status and not slots[o].song.has("sample"):
			return o
	return 0

func _elapsed(s: Dictionary) -> int:
	return _now() - s.start if s.status == STATE_PLAYING else s.elapsed

func _set_status(s: Dictionary, status: int) -> void:
	if status == s.status:
		return
	if s.status == STATE_PLAYING:
		s.elapsed = _now() - s.start
	if status == STATE_PLAYING:
		s.start = _now() - s.elapsed
	s.status = status

func _rewind(s: Dictionary) -> void:
	s.elapsed = 0
	s.start = _now()
	s.next = 0
	s.data_inc = 0
	s.signal = 0
	s.ended = false
	s.cut = false
	s.gen += 1

## ScummVM processPlaySound + SciMusic::soundPlay for SCI0
func _play(obj: int) -> void:
	var s = slots.get(obj)
	if s == null or s.nr != _gp(obj, "number"):
		_init_sound(obj)
		s = slots[obj]
	_sp(obj, "handle", obj)
	_sp(obj, "state", STATE_PLAYING)
	s.loop = _gp(obj, "loop")
	s.priority = _gp(obj, "priority")
	_time_counter += 1
	s.time = _time_counter
	var playing = 0
	for o in slots:
		if o != obj and slots[o].status == STATE_PLAYING and not slots[o].song.has("sample"):
			playing = o
	_set_status(s, STATE_STOPPED)
	_rewind(s)
	if playing and not s.song.has("sample"):
		var old = slots[playing]
		if s.priority > old.priority:
			if trace:
				print("[SCI] sound %d (pri %d) pauses %d (pri %d)" % [s.nr, s.priority, old.nr, old.priority])
			_pause_slot(old)
		else:
			if trace:
				print("[SCI] sound %d (pri %d) waits for %d (pri %d)" % [s.nr, s.priority, old.nr, old.priority])
			s.status = STATE_PAUSED # queued: starts when the playing song stops
			return
	elif trace:
		print("[SCI] sound %d plays (pri %d, loop %d%s)" % [s.nr, s.priority, s.loop, ", sample" if s.song.has("sample") else ""])
	_set_status(s, STATE_PLAYING)
	if s.song.has("sample"):
		_sample_queue.append([s, s.gen])

func _pause_slot(s: Dictionary) -> void:
	s.pause_count += 1
	if s.status == STATE_PLAYING:
		_set_status(s, STATE_PAUSED)

func _resume_slot(s: Dictionary) -> void:
	if s.pause_count > 0:
		s.pause_count -= 1
	if s.pause_count == 0 and s.status == STATE_PAUSED:
		_set_status(s, STATE_PLAYING)

## ScummVM processStopSound + soundStop for SCI0: the next queued song starts
func _stop(obj: int) -> void:
	_sp(obj, "state", STATE_STOPPED)
	var s = slots.get(obj)
	if s == null:
		return
	if trace and s.status != STATE_STOPPED:
		print("[SCI] sound %d stops (%s)" % [s.nr, "ended" if s.ended else "status %d" % s.status])
	var was = s.status
	if was == STATE_PLAYING and not s.ended:
		s.cut = true # stopped by the script: a sample stops too
	_set_status(s, STATE_STOPPED)
	s.data_inc = 0
	s.signal = SIGNAL_END
	if was == STATE_PLAYING and not s.song.has("sample"):
		var nxt = _first_with(STATE_PAUSED)
		if nxt:
			_resume_slot(slots[nxt])
	var cur = _first_with(STATE_PLAYING)
	if cur:
		_sp(cur, "state", STATE_PLAYING)

## Advance a playing song to now: signals and cues it passed, loops, the end
func _advance(s: Dictionary) -> void:
	var song = s.song
	var target = _now() - s.start
	var guard = 0
	while not s.ended and guard < 10000:
		guard += 1
		if s.next < song.events.size() and song.events[s.next][0] <= target:
			var e = song.events[s.next]
			s.next += 1
			match e[1]:
				0:
					s.signal = e[2]
				1:
					s.data_inc += e[2]
					s.signal = 0x7F + s.data_inc
			continue
		if target < song.length:
			break
		# the end of the song: loop back or stop
		if s.loop:
			s.loop = (s.loop - 1) & 0xFFFF
		if s.loop and song.length > song.loop_tick:
			s.start += song.length - song.loop_tick
			s.loops += 1
			target = _now() - s.start
			s.next = 0
			while s.next < song.events.size() and song.events[s.next][0] < song.loop_tick:
				s.next += 1
		else:
			# stays "playing" until update_cues stops it, which starts a queued song
			s.ended = true
			s.signal = SIGNAL_END

## ScummVM updateSci0Cues / processUpdateCues: hand new signals to the objects
func update_cues() -> void:
	mutex.lock()
	for obj in _playlist():
		var s = slots.get(obj)
		if s == null:
			continue
		if s.status == STATE_PLAYING and not s.ended:
			_advance(s)
		if s.signal:
			var sig = s.signal
			s.signal = 0
			_sp(obj, "signal", sig)
			if sig == SIGNAL_END:
				_stop(obj)
				s.signal = 0
	_mark()
	mutex.unlock()

## Log a change of the song being heard for mix() (`mutex` held)
func _mark() -> void:
	var obj = _first_with(STATE_PLAYING)
	var s = slots[obj] if obj else null
	var gen = s.gen if s else -1
	if s == _mark_slot and gen == _mark_gen:
		return
	_mark_slot = s
	_mark_gen = gen
	_timeline.append([Time.get_ticks_msec(), s, gen, _elapsed(s) if s else 0, s.loop if s else 0])
	if _timeline.size() > 256: # nobody mixes (no audio device)
		_timeline.pop_front()

func reset() -> void:
	mutex.lock()
	slots = {}
	_mark()
	mutex.unlock()

## Songs keep their position: time is stored as ticks since the start
func save_state() -> Dictionary:
	mutex.lock()
	var out = {}
	for obj in slots:
		var s = slots[obj]
		out[obj] = {"nr": s.nr, "loop": s.loop, "status": s.status, "elapsed": _elapsed(s),
			"next": s.next, "data_inc": s.data_inc, "ended": s.ended, "priority": s.priority, "time": s.time,
			"pause_count": s.pause_count}
	mutex.unlock()
	return {"slots": out, "volume": master_volume, "on": sound_on, "counter": _time_counter}

func load_state(d: Dictionary) -> void:
	mutex.lock()
	slots = {}
	_sample_queue = []
	master_volume = d.volume
	sound_on = d.get("on", true)
	_time_counter = d.get("counter", 0)
	for obj in d.slots:
		var o = d.slots[obj]
		var s = _new_slot(o.nr)
		s.loop = o.loop
		s.elapsed = o.elapsed
		s.next = o.next
		s.data_inc = o.data_inc
		s.ended = o.get("ended", false)
		s.priority = o.get("priority", 0)
		s.time = o.get("time", 0)
		s.pause_count = o.get("pause_count", 0)
		var st = o.get("status", STATE_PLAYING if o.get("playing", false) else STATE_STOPPED)
		s.status = STATE_STOPPED
		_set_status(s, st)
		# the synth goes on from the saved position (see _switch())
		s.a_gen = s.gen
		s.a_loop = s.loop
		slots[obj] = s
	driver.set_volume(master_volume, sound_on)
	_mark_slot = null
	_mark()
	mutex.unlock()

func kDoSound(a: Array) -> int:
	var obj = a[1] if a.size() > 1 else 0
	var ret = vm.acc
	mutex.lock()
	match a[0]:
		0: _init_sound(obj)
		1: _play(obj)
		3:
			if slots.has(obj):
				_stop(obj)
				slots.erase(obj)
			_sp(obj, "handle", 0)
			_mark()
		4:
			ret = 1 if sound_on else 0
			if a.size() > 1:
				sound_on = a[1] != 0
				_update_volumes()
		5: _stop(obj)
		6:
			# SCI0 pause: 1 pauses the playing song, 0 resumes a paused one
			var cur = _first_with(STATE_PLAYING)
			ret = 0
			if a.size() > 1 and a[1] != 0:
				if cur:
					_pause_slot(slots[cur])
					_sp(cur, "state", STATE_PAUSED)
			elif cur == 0:
				cur = _first_with(STATE_PAUSED)
				if cur:
					_resume_slot(slots[cur])
					_sp(cur, "state", STATE_PLAYING)
					ret = 1
		8:
			ret = master_volume
			if a.size() > 1:
				master_volume = a[1] & 0x0F
				_update_volumes()
		9:
			var s = slots.get(obj)
			if s:
				s.loop = _gp(obj, "loop")
				s.a_loop = s.loop
				var pri = _gp(obj, "priority")
				if pri != s.priority:
					s.priority = pri
					_time_counter += 1
					s.time = _time_counter
		10:
			# fade out: the song stops about half a second later
			var s = slots.get(obj)
			if s and s.status == STATE_PLAYING:
				var len = mini(_elapsed(s) + 30, s.song.length)
				var faded = s.song.duplicate()
				faded.events = []
				faded.notes = s.song.notes.filter(func(n): return n[0] < len)
				faded.loop_tick = 0
				faded.loop_note = 0
				faded.length = len
				s.song = faded
				s.loop = 0
		11: ret = voices()
		# 12 (stop all) does nothing, as in ScummVM: SCI0 games call it during
		# play (SQ3 every cycle) where stopping the sounds is clearly wrong
	_mark()
	mutex.unlock()
	return ret

func _update_volumes() -> void:
	driver.set_volume(master_volume, sound_on)

# --- Audio (main thread) ---
# The VM thread logs every change of the song being heard in `_timeline` (wall
# time, slot, generation, song tick, loop count). mix() maps the frames it makes
# onto the wall time since its last call and plays the timeline in order, so a
# sound that starts and ends between two calls is still heard. Digital samples
# start from `_sample_queue` and play to their end unless a script stops them.

## Send the segment's notes up to song time T (ticks from the segment's song
## position, loops unwrapped), looping as _advance() does
func _dispatch(T: float) -> void:
	var s = _seg.s
	var song = s.song
	var notes = song.notes
	for guard in 100:
		var pos = T - _seg.wrap
		while s.a_next < notes.size() and notes[s.a_next][0] <= pos:
			var n = notes[s.a_next]
			s.a_next += 1
			driver.send(n[1], n[2], n[3])
		if s.a_done or pos < song.length:
			return
		# the end of the song: loop back or stop
		if s.a_loop:
			s.a_loop = (s.a_loop - 1) & 0xFFFF
		if s.a_loop and song.length > song.loop_tick:
			_seg.wrap += song.length - song.loop_tick
			s.a_next = song.loop_note
			driver.all_off()
		else:
			s.a_done = true
			return

## A song that continues mid-way (resumed after a pause or a song of higher
## priority, or restored) gets a fresh driver setup from init_track(), so send it
## the channel state again: every instrument, controller and pitch bend event up
## to where it is, without the notes (as ScummVM's jumpToTick)
func _replay_state(s: Dictionary) -> void:
	var notes = s.song.notes
	for i in mini(s.a_next, notes.size()):
		var n = notes[i]
		var cmd = n[1] >> 4
		if cmd == 0xC or cmd == 0xE or (cmd == 0xB and n[2] != 0x7B and n[2] != 0x78):
			driver.send(n[1], n[2], n[3])

## Switch the driver to a timeline entry's song
func _switch(e: Array) -> void:
	driver.all_off()
	_seg = null
	var s = e[1]
	if s == null:
		return
	driver.init_track(s.song.header)
	if s.a_gen == e[2]:
		# continuing: from the entry's position, with the channel state replayed
		var notes = s.song.notes
		var pos = e[3] % s.song.length if s.song.length > 0 else 0
		s.a_next = 0
		while s.a_next < notes.size() and notes[s.a_next][0] < pos:
			s.a_next += 1
		_replay_state(s)
		_seg = {"s": s, "ms": e[0], "tick": pos, "wrap": 0}
	else:
		s.a_gen = e[2]
		s.a_next = 0
		s.a_loop = e[4]
		s.a_done = false
		_seg = {"s": s, "ms": e[0], "tick": e[3], "wrap": 0}

## `frames` stereo frames for an AudioStreamGenerator (mono drivers on both sides)
func mix(frames: int) -> PackedVector2Array:
	var out = PackedVector2Array()
	out.resize(frames)
	mutex.lock()
	var now = Time.get_ticks_msec()
	if _mix_ms < 0 or now - _mix_ms > 1000:
		_mix_ms = now - frames * 1000 / mix_rate
	var span = maxf(now - _mix_ms, 1.0)
	# digital sample: the newest one started, played to its end
	if not _sample_queue.is_empty():
		_sample = _sample_queue.back()
		_sample_queue.clear()
		_sample_pos = 0.0
	var sample := PackedByteArray()
	var step := 0.0
	if _sample:
		var ss = _sample[0]
		if ss.gen != _sample[1] or ss.cut:
			_sample = null
		else:
			sample = ss.song.sample
			step = float(ss.song.sample_rate) / mix_rate
	var gain = SAMPLE_GAIN * (master_volume / 15.0 if sound_on else 0.0) / 128.0
	var per_tick = maxi(mix_rate / 60, 1)
	var pos = 0
	while pos < frames:
		# up to the next change of song in this span
		var end = frames
		var e = null
		if not _timeline.is_empty() and _timeline[0][0] <= now:
			e = _timeline[0]
			end = clampi(int((e[0] - _mix_ms) * frames / span), pos, frames)
		while pos < end:
			if _tick_left <= 0:
				_tick_left = per_tick
				if _seg:
					var ms = _mix_ms + span * pos / frames
					_dispatch(_seg.tick + (ms - _seg.ms) * 0.06)
				driver.tick()
			var n = mini(_tick_left, end - pos)
			# Stereo drivers (SCIMidi) give interleaved left/right samples
			var stereo = driver.has_method("render_stereo")
			var buf: PackedFloat32Array = driver.render_stereo(n) if stereo else driver.render(n)
			var ssize = sample.size()
			for i in n:
				var l: float
				var r: float
				if stereo:
					l = buf[i * 2]
					r = buf[i * 2 + 1]
				else:
					l = buf[i]
					r = l
				if ssize:
					var si = int(_sample_pos)
					if si < ssize:
						var f = (sample[si] - 128) * gain
						l += f
						r += f
						_sample_pos += step
				out[pos + i] = Vector2(l, r)
			pos += n
			_tick_left -= n
		if e != null:
			_timeline.pop_front()
			_switch(e)
	if _seg:
		_dispatch(_seg.tick + (now - _seg.ms) * 0.06)
	if _sample and _sample_pos >= sample.size():
		_sample = null
	_mix_ms = now
	mutex.unlock()
	return out
