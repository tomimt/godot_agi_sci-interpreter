class_name SCIAdlib
extends RefCounted
## SCI0 AdLib sound driver: the voice handling of ScummVM's SCI0 AdLib driver
## (sound/drivers/adlib.cpp) over a table-driven model of the OPL2 FM chip.
##
## Instruments come from patch resource 3: 48 or 96 instruments of 28 bytes (13
## per operator: key scale level, multiplier, feedback, attack, sustain level,
## envelope type, decay, release, total level, tremolo, vibrato, key scale rate,
## connection; then the two waveforms). Song channels flagged 0x04 in the header
## get the number of the 9 voices the header asks for; notes take a free voice of
## their channel, or the oldest one.
##
## The chip model: each voice runs the OPL envelopes of both operators (rates,
## key scaling, sustain level, envelope type, levels in dB) every SUB samples.
## The sound of an FM voice depends on the modulator's level, so the waveform
## comes from a table of two note cycles built for the modulator level in 1.5 dB
## steps (with feedback), band-limited for the note's pitch (see the waveform
## tables section); the carrier's envelope scales it. Additive
## instruments (connection bit) sum a modulator table and a plain carrier wave.
## Driver interface as in SCIPCjr.

const VOICES = 9
const TABLE = 512 # table entries for two cycles of the note
const LEVEL_STEP = 1.5 # dB between modulator levels
const LEVELS = 41 # 0..60 dB
const SUB = 64 # samples per envelope step
const SRC = 1024 # points the waveform is computed at before band-limiting
const CAR_LEVEL = 41 # "level" of the plain carrier wave of additive instruments
## Partials kept per pitch class (half-octave steps), in table bins (bin k = k/2 x note)
const MIP_KMAX = [255, 181, 128, 90, 64, 45, 32, 22, 16, 11, 8, 6, 4, 3, 2, 1]
const OUT_GAIN = 0.2
const OPL_RATE = 49716.0
const ATTACK_MS = 2826.0 # attack time at rate 1 (datasheet)
const DECAY_MS = 39280.0 # decay / release time over 96 dB at rate 1
const ATTACK_K = 6.867 # ln(960): attack ends at 0.1 dB
const MULT = [0.5, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0, 10.0, 12.0, 12.0, 15.0, 15.0]
const KSL_ROM = [0, 32, 40, 45, 48, 51, 53, 55, 56, 58, 59, 60, 61, 62, 63, 64]
const KSL_SHIFT = [8, 1, 2, 0]
## One octave of F-numbers with three pitch wheel steps after each note (adlib.cpp)
const FREQ = [
	0x157, 0x15c, 0x161, 0x166, 0x16b, 0x171, 0x176, 0x17b,
	0x181, 0x186, 0x18c, 0x192, 0x198, 0x19e, 0x1a4, 0x1aa,
	0x1b0, 0x1b6, 0x1bd, 0x1c3, 0x1ca, 0x1d0, 0x1d7, 0x1de,
	0x1e5, 0x1ec, 0x1f3, 0x1fa, 0x202, 0x209, 0x211, 0x218,
	0x220, 0x228, 0x230, 0x238, 0x241, 0x249, 0x252, 0x25a,
	0x263, 0x26c, 0x275, 0x27e, 0x287, 0x290, 0x29a, 0x2a4]

var rate := 22050
var master_volume := 15
var sound_on := true
var patches: Array = [] # {op: [modulator, carrier], fb, additive}
var _channels: Array = [] # MIDI channel state
var _voices: Array = [] # Voice
var _mips := {} # _key(instrument, level, pitch class) -> band-limited table
var _spec := {} # instrument * 64 + level -> [re, im] spectrum of the SRC-point waveform
var _raw := {} # instrument * 64 + level -> unfiltered table (stand-in)
var _pending := {} # keys being built
var _tw := {} # FFT size -> [cos, sin]
var _tables_mutex := Mutex.new()
var bandlimit := true # false: plain tables (aliasing), for comparisons
var _sub_left := 0
var _time := 0.0

class Voice:
	var channel := -1
	var mapped := -1
	var note := -1
	var patch := 13
	var velocity := 0
	var sustained := false
	var age := 0
	# chip state
	var keyed := false
	var fnum := 0
	var block := 0
	var base_inc := 0.0
	var inc := 0.0
	var phase := 0.0
	var env_state := [0, 0] # 0 off, 1 attack, 2 decay, 3 sustain, 4 release
	var env_db := [96.0, 96.0]
	var tl_db := [0.0, 0.0]
	var ksl_db := [0.0, 0.0]
	var rof := [0, 0]
	var amp := 0.0
	var damp := 0.0
	var mip := 0
	var tbl := PackedFloat32Array()
	var mtbl := PackedFloat32Array()
	var active := false

func _init(patch_data: PackedByteArray, mix_rate: int) -> void:
	rate = mix_rate
	_load_patches(patch_data)
	for i in 16:
		_channels.append({"patch": 0, "volume": 63, "hold": 0, "extra": 0, "pitch": 8192,
			"last": 0, "velo": false, "voices": 0, "mapped": 0})
	for i in VOICES:
		_voices.append(Voice.new())

func _load_patches(d: PackedByteArray) -> void:
	if d.size() != 1344 and d.size() != 2690:
		printerr("[SCI] AdLib: unsupported patch 3 (%d bytes)" % d.size())
		d = PackedByteArray()
		d.resize(1344)
	for i in 48:
		patches.append(_instrument(d, 28 * i))
	for i in range(48, 96):
		if d.size() == 2690:
			patches.append(_instrument(d, 2 + 28 * i))
		else:
			patches.append(_instrument(PackedByteArray([0]).duplicate(), -1))

func _instrument(d: PackedByteArray, at: int) -> Dictionary:
	var ops = []
	for k in 2:
		var o = {}
		if at < 0 or at + 28 > d.size():
			o = {"ksl": 0, "mult": 0, "ar": 0, "sl": 0, "eg": false, "dr": 0, "rr": 0, "tl": 63,
				"am": false, "vib": false, "ksr": false, "wf": 0}
		else:
			var b = at + k * 13
			o = {"ksl": d[b] & 3, "mult": d[b + 1] & 15, "ar": d[b + 3] & 15, "sl": d[b + 4] & 15,
				"eg": d[b + 5] != 0, "dr": d[b + 6] & 15, "rr": d[b + 7] & 15, "tl": d[b + 8] & 63,
				"am": d[b + 9] != 0, "vib": d[b + 10] != 0, "ksr": d[b + 11] != 0, "wf": d[at + 26 + k] & 3}
		ops.append(o)
	var ok = at >= 0 and at + 28 <= d.size()
	return {"op": ops, "fb": (d[at + 2] & 7) if ok else 0, "additive": ok and d[at + 12] == 0}

func voices() -> int:
	return VOICES

# --- Waveform tables ---
# A table holds two cycles of the note (TABLE entries). It is built band-limited
# for the note's pitch: the waveform is computed at SRC points, transformed, and
# only the partials below 0.45 x the mix rate are kept (`MIP_KMAX` bins, in
# half-octave steps), so bright FM sounds don't alias into off-key "birdies".
# Building takes a few ms, so it runs on a worker thread; until a table is ready
# a duller one of the same level, or the plain unfiltered table, stands in.

static func _wave(w: int, ph: float) -> float:
	var x = ph - floor(ph)
	var s = sin(TAU * x)
	match w:
		1: return s if x < 0.5 else 0.0
		2: return absf(s)
		3: return absf(s) if fmod(x, 0.5) < 0.25 else 0.0
	return s

## The waveform at `n` points over two note cycles: modulator level `li` (FM:
## the carrier's output, additive: the modulator's), or the plain carrier wave
## for li == CAR_LEVEL
func _source(pi: int, li: int, n: int) -> PackedFloat64Array:
	var p = patches[pi]
	var c = p.op[1]
	var m = p.op[0]
	var out = PackedFloat64Array()
	out.resize(n)
	var cstep = MULT[c.mult] * 2.0 / n
	if li == CAR_LEVEL:
		for i in n:
			out[i] = _wave(c.wf, i * cstep)
		return out
	var a = pow(10.0, -li * LEVEL_STEP / 20.0)
	var step = MULT[m.mult] * 2.0 / n
	var fbk = pow(2.0, p.fb - 7) if p.fb > 0 else 0.0
	var mo = PackedFloat64Array()
	mo.resize(n)
	var o1 = 0.0
	var o2 = 0.0
	# run in from before the start so feedback has settled at entry 0
	var run_in = n / 16
	for j in n + run_in:
		var i = (j - run_in + n) % n
		var o = _wave(m.wf, i * step + (o1 + o2) * fbk) * a
		o2 = o1
		o1 = o
		if j >= run_in:
			mo[i] = o
	if p.additive:
		return mo
	for i in n:
		out[i] = _wave(c.wf, i * cstep + 4.0 * mo[i]) # full modulator output = 4 cycles
	return out

## Radix-2 FFT (inverse with the + sign, unscaled). Returns [re, im].
func _fft(re: PackedFloat64Array, im: PackedFloat64Array, inverse: bool) -> Array:
	var n = re.size()
	var j = 0
	for i in range(1, n):
		var bit = n >> 1
		while j & bit:
			j ^= bit
			bit >>= 1
		j |= bit
		if i < j:
			var t = re[i]
			re[i] = re[j]
			re[j] = t
			t = im[i]
			im[i] = im[j]
			im[j] = t
	var tw = _twiddles(n)
	var tc: PackedFloat64Array = tw[0]
	var ts: PackedFloat64Array = tw[1]
	var sign = 1.0 if inverse else -1.0
	var size = 2
	while size <= n:
		var half = size >> 1
		var stride = n / size
		for s in range(0, n, size):
			for k in half:
				var wr = tc[k * stride]
				var wi = sign * ts[k * stride]
				var a = s + k
				var b = a + half
				var xr = re[b] * wr - im[b] * wi
				var xi = re[b] * wi + im[b] * wr
				re[b] = re[a] - xr
				im[b] = im[a] - xi
				re[a] += xr
				im[a] += xi
		size <<= 1
	return [re, im]

func _twiddles(n: int) -> Array:
	_tables_mutex.lock()
	if not _tw.has(n):
		var c = PackedFloat64Array()
		var s = PackedFloat64Array()
		c.resize(n / 2)
		s.resize(n / 2)
		for k in n / 2:
			c[k] = cos(TAU * k / n)
			s[k] = sin(TAU * k / n)
		_tw[n] = [c, s]
	var r = _tw[n]
	_tables_mutex.unlock()
	return r

static func _key(pi: int, li: int, m: int) -> int:
	return (pi * 64 + li) * 32 + m

## Band-limited table (instrument, level, pitch class)
func _build(pi: int, li: int, m: int) -> PackedFloat32Array:
	var sk = pi * 64 + li
	_tables_mutex.lock()
	var spec = _spec.get(sk)
	_tables_mutex.unlock()
	if spec == null:
		var im = PackedFloat64Array()
		im.resize(SRC)
		spec = _fft(_source(pi, li, SRC), im, false)
		_tables_mutex.lock()
		_spec[sk] = spec
		_tables_mutex.unlock()
	var xr: PackedFloat64Array = spec[0]
	var xi: PackedFloat64Array = spec[1]
	var kmax = MIP_KMAX[m]
	var yr = PackedFloat64Array()
	var yi = PackedFloat64Array()
	yr.resize(TABLE)
	yi.resize(TABLE)
	yr[0] = xr[0]
	for k in range(1, kmax + 1):
		yr[k] = xr[k]
		yi[k] = xi[k]
		yr[TABLE - k] = xr[SRC - k]
		yi[TABLE - k] = xi[SRC - k]
	var y = _fft(yr, yi, true)
	var re: PackedFloat64Array = y[0]
	var out = PackedFloat32Array()
	out.resize(TABLE)
	for i in TABLE:
		out[i] = re[i] / SRC
	return out

## Unfiltered table, built at once (the stand-in while the real one builds)
func _plain(pi: int, li: int) -> PackedFloat32Array:
	var src = _source(pi, li, TABLE)
	var out = PackedFloat32Array()
	out.resize(TABLE)
	for i in TABLE:
		out[i] = src[i]
	return out

func _build_task(keys: Array) -> void:
	for k in keys:
		var m = k % 32
		var li = (k / 32) % 64
		var pi = k / 2048
		var t = _build(pi, li, m)
		_tables_mutex.lock()
		_mips[k] = t
		_pending.erase(k)
		_tables_mutex.unlock()

## Queue tables to build on a worker thread (`_tables_mutex` held)
func _queue(keys: Array) -> void:
	var todo = []
	for k in keys:
		if not _mips.has(k) and not _pending.has(k):
			_pending[k] = true
			todo.append(k)
	# split over a few workers, each taking every n-th key so all keep the order
	var n = clampi(OS.get_processor_count() - 2, 1, 4) if todo.size() > 8 else 1
	for w in n:
		var part = []
		for i in range(w, todo.size(), n):
			part.append(todo[i])
		if not part.is_empty():
			WorkerThreadPool.add_task(_build_task.bind(part))

## The table for instrument `pi`, level `li`, pitch class `m`
func _table(pi: int, li: int, m: int) -> PackedFloat32Array:
	var k = _key(pi, li, m)
	_tables_mutex.lock()
	var t = _mips.get(k) if bandlimit else null
	if t == null and bandlimit:
		_queue([k])
		# stand-in: the nearest level built for this pitch class, a duller table
		# of this level, or (last) the plain one
		for d in range(1, LEVELS):
			for l2 in [li + d, li - d]:
				if l2 >= 0 and l2 < LEVELS and li != CAR_LEVEL:
					t = _mips.get(_key(pi, l2, m))
					if t != null:
						break
			if t != null:
				break
		if t == null:
			for m2 in range(m + 1, MIP_KMAX.size()):
				t = _mips.get(_key(pi, li, m2))
				if t != null:
					break
	if t == null:
		var pk = pi * 64 + li
		t = _raw.get(pk)
		if t == null:
			t = _plain(pi, li)
			_raw[pk] = t
	_tables_mutex.unlock()
	return t

## Tables still being built (for tests)
func tables_pending() -> int:
	_tables_mutex.lock()
	var n = _pending.size()
	_tables_mutex.unlock()
	return n

## Pitch class of a note frequency: the most partials that stay below 0.45 x
## the mix rate (with room for vibrato)
func _mip_for(hz: float) -> int:
	var allowed = 0.9 * rate / (hz * 1.005)
	for m in MIP_KMAX.size():
		if MIP_KMAX[m] <= allowed:
			return m
	return MIP_KMAX.size() - 1

## Queue the tables a song needs on its AdLib channels: the instruments, the
## pitch classes of their notes and the modulator levels near the start of a
## note (called on the VM thread when a song loads)
func prepare(song: Dictionary) -> void:
	var h: PackedByteArray = song.header
	if h.size() < 33:
		return
	var prog = []
	prog.resize(16)
	prog.fill(13)
	var used = {} # instrument * 32 + pitch class
	for n in song.notes:
		var c = n[1] & 15
		if not (h[2 + c * 2] & 4):
			continue
		match n[1] >> 4:
			0xC:
				if n[2] < patches.size():
					prog[c] = n[2]
			0x9:
				if n[3] > 0 and n[2] >= 12 and n[2] <= 107:
					var idx = n[2] << 2
					var hz = FREQ[idx % 48] * OPL_RATE / pow(2.0, 20 - mini(maxi(idx / 48 - 1, 0), 7))
					used[prog[c] * 32 + _mip_for(hz)] = true
	# per instrument and pitch class: the note's starting level first, then
	# quieter ones (decay), then louder; all instruments take turns
	var lists = []
	for u in used:
		var pi = u / 32
		var m = u % 32
		var li0 = clampi(int(patches[pi].op[0].tl * 0.75 / LEVEL_STEP + 0.5), 0, LEVELS - 1)
		var l = []
		if patches[pi].additive:
			l.append(_key(pi, CAR_LEVEL, m))
		for li in range(li0, LEVELS):
			l.append(_key(pi, li, m))
		for li in range(li0 - 1, -1, -1):
			l.append(_key(pi, li, m))
		lists.append(l)
	var keys = []
	for r in LEVELS + 1:
		for l in lists:
			if r < l.size():
				keys.append(l[r])
	_tables_mutex.lock()
	_queue(keys)
	_tables_mutex.unlock()

# --- Driver interface ---

func set_volume(master: int, on: bool) -> void:
	master_volume = master
	sound_on = on
	_renew(-1)

func all_off() -> void:
	for v in _voices:
		v.keyed = false
		v.note = -1
		v.env_state = [0, 0]
		v.env_db = [96.0, 96.0]
		v.amp = 0.0
		v.damp = 0.0
		v.active = false

func init_track(h: PackedByteArray) -> void:
	if h.size() < 33 or (h[0] != 0 and h[0] != 2):
		return
	for v in _voices:
		v.channel = -1
		v.mapped = -1
		v.note = -1
		v.sustained = false
		v.patch = 13
		v.velocity = 0
		v.age = 0
	for i in 16:
		var ch = _channels[i]
		ch.patch = 13
		ch.extra = 0
		ch.mapped = 0
		var num = h[1 + i * 2] & 0x7F
		if h[2 + i * 2] & 0x04 and num:
			_assign_voices(i, num)

func send(ev: int, p1: int, p2: int) -> void:
	var c = ev & 0x0F
	var ch = _channels[c]
	match ev >> 4:
		0x8:
			_note_off(c, p1)
		0x9:
			_note_on(c, p1, p2)
		0xB:
			match p1:
				0x07:
					ch.volume = p2 >> 1
					_renew(c)
				0x40:
					ch.hold = p2
					if p2 == 0:
						for i in VOICES:
							if _voices[i].channel == c and _voices[i].sustained:
								_voice_off(i)
				0x4B:
					_voice_mapping(c, p2)
				0x4E:
					ch.velo = p2 != 0
				0x7B:
					for i in VOICES:
						if _voices[i].channel == c and _voices[i].note != -1:
							_voice_off(i)
		0xC:
			ch.patch = p1
		0xE:
			ch.pitch = (p1 & 0x7F) | ((p2 & 0x7F) << 7)
			_renew(c)

func tick() -> void:
	for v in _voices:
		if v.note != -1:
			v.age += 1

# --- Voices (adlib.cpp) ---

func _assign_voices(c: int, n: int) -> void:
	for i in VOICES:
		var v = _voices[i]
		if v.mapped == -1:
			if v.note != -1:
				_voice_off(i)
			v.mapped = c
			_channels[c].mapped += 1
			n -= 1
			if n == 0:
				return

func _release_voices(c: int, n: int) -> void:
	var ch = _channels[c]
	if ch.extra >= n:
		ch.extra -= n
		return
	n -= ch.extra
	ch.extra = 0
	for i in VOICES:
		var v = _voices[i]
		if v.mapped == c and v.note == -1:
			v.mapped = -1
			ch.mapped -= 1
			n -= 1
			if n == 0:
				return
	for i in VOICES:
		var v = _voices[i]
		if v.mapped == c:
			_voice_off(i)
			v.mapped = -1
			ch.mapped -= 1
			n -= 1
			if n == 0:
				return

func _voice_mapping(c: int, n: int) -> void:
	var cur = _channels[c].extra
	for v in _voices:
		if v.mapped == c:
			cur += 1
	if cur < n:
		_assign_voices(c, n - cur)
	elif cur > n:
		_release_voices(c, cur - n)

func _note_on(c: int, note: int, velocity: int) -> void:
	if velocity == 0:
		_note_off(c, note)
		return
	velocity >>= 1
	if note < 12 or note > 107:
		return
	for i in VOICES:
		if _voices[i].channel == c and _voices[i].note == note:
			_voice_off(i)
			_voice_on(i, note, velocity)
			return
	var i = _find_voice(c)
	if i != -1:
		_voice_on(i, note, velocity)

func _find_voice(c: int) -> int:
	var found = -1
	var oldest = -1
	var oldest_age = 0
	var ch = _channels[c]
	for k in VOICES:
		var i = (ch.last + k + 1) % VOICES
		var v = _voices[i]
		if v.mapped == c:
			if v.note == -1:
				found = i
				v.channel = c
				break
			if v.age >= oldest_age:
				oldest_age = v.age
				oldest = i
	if found == -1:
		if oldest_age == 0:
			return -1
		_voice_off(oldest)
		found = oldest
		_voices[found].channel = c
	ch.last = found
	return found

func _note_off(c: int, note: int) -> void:
	for i in VOICES:
		var v = _voices[i]
		if v.channel == c and v.note == note:
			if _channels[c].hold:
				v.sustained = true
			else:
				_voice_off(i)
			return

func _voice_on(i: int, note: int, velocity: int) -> void:
	var v = _voices[i]
	var ch = _channels[v.channel]
	v.age = 0
	ch.voices += 1
	v.patch = ch.patch if ch.patch < patches.size() else 0
	v.velocity = velocity
	_set_note(i, note, true)

func _voice_off(i: int) -> void:
	var v = _voices[i]
	v.sustained = false
	_set_note(i, v.note, false)
	v.note = -1
	v.age = 0
	if v.channel >= 0:
		_channels[v.channel].voices -= 1

func _renew(c: int) -> void:
	for i in VOICES:
		var v = _voices[i]
		if (c == -1 or v.channel == c) and v.note != -1:
			_set_note(i, v.note, true)

## SCI0 level: the master volume and either the note velocity or the patch level
func _velocity(v: Voice, op: int) -> int:
	var vel = master_volume if sound_on else 0
	if vel > 0:
		vel = mini(vel + 3, 15)
	var ins = v.velocity if _channels[v.channel].velo else 63 - patches[v.patch].op[op].tl
	return vel * ins / 15

func _set_note(i: int, note: int, key: bool) -> void:
	var v = _voices[i]
	var p = patches[v.patch]
	if note >= 0 and v.channel >= 0:
		v.note = note
		var index = note << 2
		var pw = _channels[v.channel].pitch
		if pw > 0x2000:
			index += (pw - 0x2000) / 171
		elif pw < 0x2000:
			index -= (0x2000 - pw) / 171
		index = clampi(index, 0, 0x1FC)
		var oct = index / 48
		if oct > 0:
			oct -= 1
		v.fnum = FREQ[index % 48]
		v.block = mini(oct, 7)
		var hz = v.fnum * OPL_RATE / pow(2.0, 20 - v.block)
		v.base_inc = (TABLE / 2.0) * hz / rate
		v.mip = _mip_for(hz)
		v.inc = v.base_inc
		var rof = (v.block << 1) | (v.fnum >> 9)
		var k = maxi((KSL_ROM[v.fnum >> 6] << 2) - ((8 - v.block) << 5), 0)
		for o in 2:
			var op = p.op[o]
			v.rof[o] = rof if op.ksr else rof >> 2
			v.ksl_db[o] = (k >> KSL_SHIFT[op.ksl]) * 0.1875
		v.tl_db[0] = (63 - _velocity(v, 0)) * 0.75 if p.additive else p.op[0].tl * 0.75
		v.tl_db[1] = (63 - _velocity(v, 1)) * 0.75
	if key and not v.keyed:
		v.keyed = true
		v.env_state = [1, 1] # attack from the current level
		v.active = true
		v.mtbl = PackedFloat32Array()
		if p.additive:
			v.tbl = _table(v.patch, CAR_LEVEL, v.mip)
	elif not key and v.keyed:
		v.keyed = false
		for o in 2:
			if v.env_state[o] != 0:
				v.env_state[o] = 4

# --- Envelopes and output ---

## Seconds for a rate (attack: the whole attack; decay/release: 96 dB)
static func _rate_time(base_ms: float, r: int, rof: int) -> float:
	if r == 0:
		return INF
	var rr = mini(r * 4 + rof, 63)
	return base_ms * pow(2.0, 1 - (rr >> 2)) * 4.0 / (4 + (rr & 3)) / 1000.0

func _envelope(v: Voice, o: int, op: Dictionary, dt: float) -> void:
	match v.env_state[o]:
		1:
			if op.ar == 15 or mini(op.ar * 4 + v.rof[o], 63) >= 60:
				v.env_db[o] = 0.0
			else:
				v.env_db[o] *= exp(-dt * ATTACK_K / _rate_time(ATTACK_MS, op.ar, v.rof[o]))
			if v.env_db[o] < 0.1:
				v.env_db[o] = 0.0
				v.env_state[o] = 2
		2:
			var sl = op.sl * 3.0
			v.env_db[o] += 96.0 * dt / _rate_time(DECAY_MS, op.dr, v.rof[o])
			if v.env_db[o] >= sl:
				v.env_db[o] = sl
				v.env_state[o] = 3 if op.eg else 4
		4:
			v.env_db[o] += 96.0 * dt / _rate_time(DECAY_MS, op.rr, v.rof[o])
			if v.env_db[o] >= 96.0:
				v.env_db[o] = 96.0
				v.env_state[o] = 0

func _step(v: Voice, dt: float) -> void:
	var p = patches[v.patch]
	var m = p.op[0]
	var c = p.op[1]
	_envelope(v, 0, m, dt)
	_envelope(v, 1, c, dt)
	var am = 0.5 + 0.5 * sin(TAU * 3.7 * _time) # 1 dB tremolo
	var car = v.env_db[1] + v.tl_db[1] + v.ksl_db[1] + (am if c.am else 0.0)
	var mod = v.env_db[0] + v.tl_db[0] + v.ksl_db[0] + (am if m.am else 0.0)
	var target = 0.0
	if v.env_state[1] != 0 and car < 96.0:
		target = pow(10.0, -car / 20.0)
	var li = clampi(int(mod / LEVEL_STEP + 0.5), 0, LEVELS - 1)
	if p.additive:
		v.tbl = _table(v.patch, CAR_LEVEL, v.mip)
		v.mtbl = _table(v.patch, li, v.mip) if v.env_state[0] != 0 and mod < 60.0 else PackedFloat32Array()
	else:
		v.tbl = _table(v.patch, li, v.mip)
	v.damp = (target - v.amp) / SUB
	if c.vib or m.vib:
		v.inc = v.base_inc * (1.0 + 0.00405 * sin(TAU * 6.1 * _time)) # 7 cents
	v.active = v.env_state[1] != 0 or v.amp > 0.00001 or v.mtbl.size() > 0

func render(n: int) -> PackedFloat32Array:
	var out = PackedFloat32Array()
	out.resize(n)
	var pos = 0
	while pos < n:
		if _sub_left <= 0:
			_sub_left = SUB
			var dt = float(SUB) / rate
			_time += dt
			for v in _voices:
				if v.active:
					_step(v, dt)
		var m = mini(_sub_left, n - pos)
		for v in _voices:
			if not v.active or v.tbl.is_empty():
				continue
			var tbl: PackedFloat32Array = v.tbl
			var mt: PackedFloat32Array = v.mtbl
			var ph: float = v.phase
			var inc: float = v.inc
			var a: float = v.amp
			var da: float = v.damp
			if mt.is_empty():
				for i in m:
					out[pos + i] += tbl[int(ph)] * a
					a += da
					ph += inc
					if ph >= TABLE:
						ph -= TABLE
			else:
				for i in m:
					var k = int(ph)
					out[pos + i] += tbl[k] * a + mt[k]
					a += da
					ph += inc
					if ph >= TABLE:
						ph -= TABLE
			v.phase = ph
			v.amp = a
		pos += m
		_sub_left -= m
	for i in n:
		out[i] *= OUT_GAIN
	return out
