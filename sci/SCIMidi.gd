class_name SCIMidi
extends RefCounted
## General MIDI driver for SCI0 songs, played on a SoundFont (SoundFont.gd).
## The song side is ScummVM's engines/sci/sound/drivers/midi.cpp with no MIDI
## device: an SCI0 song's MT-32 parts are on channels 1-8 with rhythm on 9 (the
## channels an MT-32 listens to; the others hold AdLib and PCjr parts), and the
## driver maps them to General MIDI. With a GM patch (patch 4, Sierra's later
## GM driver data: patch map, key shift, volume adjust, percussion map, velocity
## maps) that is used; otherwise the MT-32 patch (patch 1) is mapped by timbre
## name or number through SCIMt32Gm (mapMt32ToGm).
##
## The synthesizer is a plain SoundFont sampler: per voice a sample with linear
## interpolation, its loop, tuning, attenuation and volume envelope (delay,
## attack, hold, decay, sustain, release, key scaling), and exclusive classes;
## velocity, channel volume and expression scale it as squares (the SF2 default
## curves). Each voice is panned (channel pan, controller 10, plus the zone's
## pan, equal power) and sends to a reverb (controller 91, GM's default of 40
## until a song sets it, as the MT-32 reverbs every part, plus the zone's
## reverb send): four damped comb filters, then two allpass filters per side of
## different lengths for a stereo spread (Freeverb's structure, at the mix
## rate, run at half the mix rate). Melodic voices are mixed per channel and
## the channel is panned and sent to the reverb once (they use the channel's
## pan and send); rhythm voices are panned one by one with their zone's pan, as
## drum kits place each drum. Filters, LFOs, the modulation envelope and chorus
## are not done.
## render_stereo() gives interleaved left/right samples (SCISound uses it);
## render() mixes them to mono for the driver interface. Samples are read from
## the file on worker threads when a song is prepared; a note whose sample isn't
## loaded yet is skipped.
##
## Interface (as SCIPCjr): init_track(header), send(status, p1, p2), tick(),
## render(n), all_off(), set_volume(master, on), voices(), prepare(song), plus
## render_stereo(n).

const RHYTHM = 9
const MAX_VOICES = 32 # MidiPlayer_Midi kVoices
const SUB = 32 # samples per envelope step
const OUT_GAIN = 0.6
const LIMIT = 0.8
const REVERB_DEFAULT = 40 # GM's default reverb depth (controller 91)
const REVERB_WET = 0.35
# Freeverb's delays (44.1 kHz), scaled to the mix rate
const COMB_DELAYS = [1116, 1188, 1277, 1356]
const ALLPASS_LEFT = [556, 341]
const ALLPASS_RIGHT = [579, 364]
const COMB_FEEDBACK = 0.87
const COMB_DAMP = 0.3
const UNMAPPED = 255

var sf: SoundFont
var rate := 22050
var master_volume := 15
var sound_on := true
var has_gm_patch := false

# Song-to-GM mapping (midi.cpp)
var _patch_map := PackedInt32Array()
var _key_shift := PackedInt32Array()
var _vol_adjust := PackedInt32Array()
var _perc_map := PackedInt32Array()
var _vel_map_idx := PackedInt32Array()
var _vel_map: Array = [] # 4 x PackedInt32Array(128)
var _bend_range := PackedInt32Array() # semitones, UNMAPPED = leave as is
var _perc_vel_scale := PackedInt32Array()
var _rhythm_vol_adjust := 0
var _init_midi := PackedByteArray() # MIDI data that follows a GM patch

var _channels: Array = []
var _voices: Array = []
var _age := 0
var _pending := {} # sample index -> true while a worker reads it
# Reverb state: comb and allpass delay lines, their positions, comb filters
var _combs: Array = []
var _comb_pos := PackedInt32Array()
var _comb_filt := PackedFloat32Array()
var _aps: Array = [] # left allpasses, then right
var _ap_pos := PackedInt32Array()

class Channel:
	var patch := -1 # the song's program
	var mapped := UNMAPPED # GM program, 128 + rhythm key, or UNMAPPED
	var key_shift := 0
	var vol_adjust := 0
	var vel_map := 0
	var volume := 127
	var expression := 127
	var hold := false
	var bend := 0 # -8192..8191
	var bend_range := 2
	var rpn := 0x3FFF
	var bank := 0 # GM bank of the rhythm channel's kit (drum kit number)
	var gain := 1.0 # volume and expression, with the master volume
	var pan := 64
	var reverb := REVERB_DEFAULT

class Voice:
	var ch := 0
	var key := 0 # the note as sent (for note off)
	var data := PackedFloat32Array()
	var pos := 0.0
	var ratio := 1.0 # sample step without pitch bend
	var zone_pan := 0.0 # the zone's pan, -1..1
	var zone_rev := 0.0 # the zone's reverb send, 0..1
	var gl := 0.707 # pan gains
	var gr := 0.707
	var send := 0.0 # reverb send
	var sub_left := 0 # samples to the next envelope step
	var inc := 1.0
	var loop_start := 0.0
	var loop_end := 0.0
	var end := 0.0
	var mode := 0 # 0 no loop, 1 loop, 3 loop until released
	var base := 1.0 # attenuation and velocity
	var excl := 0
	var age := 0
	var released := false
	var sustained := false # note off while the hold pedal is down
	var stage := 0 # 0 delay, 1 attack, 2 hold, 3 decay, 4 sustain, 5 release, 6 done
	var t := 0.0 # seconds into the stage
	var delay := 0.0
	var attack := 0.0
	var hold_time := 0.0
	var decay := 0.0 # seconds per 100 dB
	var sustain_db := 0.0
	var release := 0.0 # seconds per 100 dB
	var env := 0.0 # envelope amplitude
	var env_db := 0.0 # attenuation in decay, sustain and release
	var amp := 0.0 # what render() starts the step with
	var damp := 0.0

func _init(soundfont: SoundFont, patch1: PackedByteArray, patch4: PackedByteArray, mix_rate: int) -> void:
	sf = soundfont
	rate = mix_rate
	for a in ["_patch_map", "_key_shift", "_vol_adjust", "_perc_map", "_vel_map_idx", "_bend_range", "_perc_vel_scale"]:
		var p := PackedInt32Array()
		p.resize(128)
		set(a, p)
	for i in 128:
		_perc_map[i] = i
		_patch_map[i] = i
		_bend_range[i] = UNMAPPED
		_perc_vel_scale[i] = 127
	for m in 4:
		var v := PackedInt32Array()
		v.resize(128)
		for i in 128:
			v[i] = i
		_vel_map.append(v)
	for i in 16:
		_channels.append(Channel.new())
	for d in COMB_DELAYS:
		var b := PackedFloat32Array()
		b.resize(maxi(d * rate / 88200, 1))
		_combs.append(b)
	_comb_pos.resize(4)
	_comb_filt.resize(4)
	for d in ALLPASS_LEFT + ALLPASS_RIGHT:
		var b := PackedFloat32Array()
		b.resize(maxi(d * rate / 88200, 1))
		_aps.append(b)
	_ap_pos.resize(4)
	if is_gm_patch(patch4):
		has_gm_patch = true
		_read_gm_patch(patch4)
	else:
		# No GM patch: map the MT-32 instruments, with low velocities a bit louder
		for m in 4:
			for i in range(1, 0x40):
				_vel_map[m][i] = 0x20 + (i - 1) / 2
		if patch1.size() > 0 and not is_gm_patch(patch1):
			_map_mt32_to_gm(patch1)
		else:
			for i in 128:
				_patch_map[i] = _gm_instrument(SCIMt32Gm.PRESET_TIMBRES[i])
				_perc_map[i] = SCIMt32Gm.PRESET_RHYTHM_KEYMAP[i]

## True if data is a GM patch (MidiPlayer_Midi::isMt32GmPatch, the SCI0 cases):
## 1153 bytes of tables, then a u16 length and that much MIDI data
static func is_gm_patch(data: PackedByteArray) -> bool:
	var size = data.size()
	if size == 16890:
		size -= 1
	if size < 1155:
		return false
	if size > 16889:
		return true
	return data.decode_u16(1153) + 1155 == size

func _read_gm_patch(d: PackedByteArray) -> void:
	for i in 128:
		_patch_map[i] = d[i]
		_key_shift[i] = d.decode_s8(128 + i)
		_vol_adjust[i] = d.decode_s8(256 + i)
		_perc_map[i] = d[384 + i]
		_vel_map_idx[i] = d[513 + i] & 3
		for m in 4:
			_vel_map[m][i] = d[641 + m * 128 + i] & 0x7F
	_rhythm_vol_adjust = d.decode_s8(512)
	var n = d.decode_u16(1153)
	_init_midi = d.slice(1155, mini(1155 + n, d.size()))

static func _gm_instrument(m: Array) -> int:
	if m[1] == SCIMt32Gm.MAPPED_TO_RHYTHM:
		return m[2] + 0x80
	return m[1]

static func _lookup(timbre: String) -> Array:
	var n = timbre.substr(0, 10).to_lower()
	for m in SCIMt32Gm.MEMORY_TIMBRES:
		if m[0].substr(0, 10).to_lower() == n:
			return m
	return []

static func _string_at(d: PackedByteArray, at: int, n: int) -> String:
	var s = ""
	for i in n:
		if at + i >= d.size() or d[at + i] == 0:
			break
		s += char(d[at + i])
	return s

## MidiPlayer_Midi::mapMt32ToGm: patches by MT-32 timbre group and number (or a
## custom timbre's name), the rhythm keys from the patch's key map
func _map_mt32_to_gm(d: PackedByteArray) -> void:
	for i in 128:
		_patch_map[i] = _gm_instrument(SCIMt32Gm.PRESET_TIMBRES[i])
		_bend_range[i] = 12
		_perc_map[i] = SCIMt32Gm.PRESET_RHYTHM_KEYMAP[i]
	if d.size() < 0x1ec:
		return
	var memtimbres = d[0x1eb]
	var pos = 0x1ec + memtimbres * 0xf6
	var patches = 48
	if pos + 2 <= d.size() and d[pos] == 0xab and d[pos + 1] == 0xcd:
		patches = 96
		pos += 2 + 8 * 48
	for i in patches:
		var p = 0x6b + 8 * i if i < 48 else 0x1ec + 8 * (i - 48) + memtimbres * 0xf6 + 2
		if p + 5 > d.size():
			break
		var group = d[p]
		var number = d[p + 1]
		match group:
			0, 1:
				_patch_map[i] = _gm_instrument(SCIMt32Gm.PRESET_TIMBRES[(number + 64 * group) & 0x7F])
			2:
				if number < memtimbres:
					var m = _lookup(_string_at(d, 0x1ec + number * 0xf6, 10))
					_patch_map[i] = _gm_instrument(m) if not m.is_empty() else UNMAPPED
				else:
					_patch_map[i] = UNMAPPED
			3:
				if number < SCIMt32Gm.RHYTHM_TIMBRES.size():
					_patch_map[i] = _gm_instrument(SCIMt32Gm.RHYTHM_TIMBRES[number])
		_key_shift[i] = clampi(d[p + 2], 0, 48) - 24
		_bend_range[i] = clampi(d[p + 4], 0, 24)
	if pos + 2 + 256 <= d.size() and d[pos] == 0xdc and d[pos + 1] == 0xba:
		for i in 64:
			var number = d[pos + 4 * i + 2]
			var ins = i + 24
			if number < 64:
				var m = _lookup(_string_at(d, 0x1ec + number * 0xf6, 10))
				_perc_map[ins] = m[2] if not m.is_empty() else UNMAPPED
			elif number < 64 + SCIMt32Gm.RHYTHM_TIMBRES.size():
				_perc_map[ins] = SCIMt32Gm.RHYTHM_TIMBRES[number - 64][2]
			else:
				_perc_map[ins] = UNMAPPED
			_perc_vel_scale[ins] = d[pos + 4 * i + 3] * 127 / 100

# --- driver interface ---

func voices() -> int:
	return MAX_VOICES

func set_volume(master: int, on: bool) -> void:
	master_volume = master
	sound_on = on
	for c in 16:
		_update_gain(c)

func all_off() -> void:
	_voices.clear()
	for c in _channels:
		c.hold = false

## A new song: channels back to their defaults, then the GM patch's MIDI setup
func init_track(_h: PackedByteArray) -> void:
	all_off()
	for i in 16:
		var c: Channel = _channels[i]
		c.patch = -1
		c.mapped = UNMAPPED
		c.key_shift = 0
		c.vol_adjust = _rhythm_vol_adjust if i == RHYTHM else 0
		c.vel_map = 0
		c.volume = 127
		c.expression = 127
		c.bend = 0
		c.bend_range = 2
		c.rpn = 0x3FFF
		c.bank = 0
		c.pan = 64
		c.reverb = REVERB_DEFAULT
		_update_gain(i)
	var i = 0
	var cmd = 0
	var m = _init_midi
	while i < m.size():
		if m[i] & 0x80:
			cmd = m[i]
			i += 1
		if cmd == 0xF0:
			while i < m.size() and m[i] != 0xF7:
				i += 1
			i += 1
			continue
		var t = cmd & 0xF0
		if t == 0xC0 or t == 0xD0:
			if i < m.size():
				send(cmd, m[i], 0)
			i += 1
		elif t >= 0x80 and t <= 0xE0:
			if i + 1 < m.size():
				send(cmd, m[i], m[i + 1])
			i += 2
		else:
			break

## Read the samples the song can play, on worker threads
func prepare(song: Dictionary) -> void:
	var prog = []
	prog.resize(16)
	prog.fill(-1)
	var wanted = {} # sample index -> true
	var keys = {} # GM bank << 7 | program -> {key: true}
	for n in song.notes:
		var st = n[1]
		var c = st & 0x0F
		if c < 1 or c > RHYTHM:
			continue
		match st >> 4:
			0xC:
				if c != RHYTHM:
					prog[c] = n[2]
			0x9:
				if n[3] == 0:
					continue
				var key = -1
				var preset = -1
				if c == RHYTHM:
					key = _perc_map[n[2]]
					preset = 128 << 7
				elif prog[c] >= 0:
					var mp = _patch_map[prog[c]]
					if mp == UNMAPPED:
						continue
					if mp >= 128:
						key = mp - 128
						preset = 128 << 7
					else:
						key = n[2] + _key_shift[prog[c]]
						preset = mp
				if key < 0 or key > 127 or preset < 0:
					continue
				if not keys.has(preset):
					keys[preset] = {}
				keys[preset][key] = true
	for preset in keys:
		for r in sf.regions(preset >> 7, preset & 0x7F):
			for k in keys[preset]:
				if k >= r.klo and k <= r.khi:
					wanted[r.sample] = true
					break
	for s in wanted:
		if sf.is_loaded(s) or _pending.has(s):
			continue
		_pending[s] = true
		WorkerThreadPool.add_task(sf.load_sample.bind(s))

func send(st: int, p1: int, p2: int) -> void:
	var c = st & 0x0F
	if c < 1 or c > RHYTHM:
		return # the MT-32's channels only
	match st >> 4:
		0x8:
			_note_off(c, p1)
		0x9:
			if p2 == 0:
				_note_off(c, p1)
			else:
				_note_on(c, p1, p2)
		0xB:
			_control(c, p1, p2)
		0xC:
			_set_patch(c, p1)
		0xE:
			var ch: Channel = _channels[c]
			ch.bend = ((p1 & 0x7F) | ((p2 & 0x7F) << 7)) - 8192
			for v in _voices:
				if v.ch == c:
					_update_pitch(v)

func tick() -> void:
	pass

# --- MIDI handling (midi.cpp) ---

func _control(c: int, ctl: int, val: int) -> void:
	var ch: Channel = _channels[c]
	match ctl:
		0x07:
			ch.volume = val
			_update_gain(c)
		0x0B:
			ch.expression = val
			_update_gain(c)
		0x0A:
			ch.pan = val
			for v in _voices:
				if v.ch == c:
					_update_pan(v)
		0x5B:
			ch.reverb = val
			for v in _voices:
				if v.ch == c:
					_update_pan(v)
		0x40:
			ch.hold = val >= 64
			if not ch.hold:
				for v in _voices:
					if v.ch == c and v.sustained:
						v.sustained = false
						_release(v)
		0x65:
			ch.rpn = (ch.rpn & 0x7F) | (val << 7)
		0x64:
			ch.rpn = (ch.rpn & 0x3F80) | val
		0x06:
			if ch.rpn == 0:
				ch.bend_range = clampi(val, 0, 24)
				for v in _voices:
					if v.ch == c:
						_update_pitch(v)
		0x79:
			ch.expression = 127
			ch.hold = false
			ch.bend = 0
			_update_gain(c)
		0x78, 0x7B:
			for v in _voices:
				if v.ch == c:
					if ctl == 0x78:
						v.stage = 6
					else:
						_release(v)
			if ctl == 0x78:
				_voices = _voices.filter(func(v): return v.stage != 6)

func _set_patch(c: int, patch: int) -> void:
	var ch: Channel = _channels[c]
	if c == RHYTHM:
		# A drum kit (GS numbering), the standard kit if the SoundFont lacks it
		ch.bank = patch if sf.presets.has((128 << 7) | (patch & 0x7F)) else 0
		return
	if ch.patch == patch:
		return
	ch.patch = patch & 0x7F
	ch.vel_map = _vel_map_idx[ch.patch]
	ch.mapped = _patch_map[ch.patch]
	if ch.mapped == UNMAPPED:
		for v in _voices:
			if v.ch == c:
				_release(v)
		return
	if ch.mapped >= 128:
		return
	ch.key_shift = _key_shift[ch.patch]
	ch.vol_adjust = _vol_adjust[ch.patch]
	if _bend_range[ch.patch] != UNMAPPED:
		ch.bend_range = _bend_range[ch.patch]
	_update_gain(c)

## Channel volume (with the patch's volume adjustment and the master volume, as
## MidiPlayer_Midi::controlChange) and expression, as an amplitude
func _update_gain(c: int) -> void:
	var ch: Channel = _channels[c]
	var vol = clampi(ch.volume + ch.vol_adjust, 1, 127)
	var m = master_volume / 15.0 if sound_on else 0.0
	var v = vol / 127.0
	var e = ch.expression / 127.0
	ch.gain = v * v * e * e * m

func _note_on(c: int, note: int, velocity: int) -> void:
	var ch: Channel = _channels[c]
	var bank = 0
	var program = 0
	var key = note
	if c == RHYTHM:
		if _perc_map[note] == UNMAPPED:
			return
		key = _perc_map[note]
		velocity = velocity * _perc_vel_scale[key] / 127
		bank = 128
		program = ch.bank
	elif ch.mapped >= 128:
		if ch.mapped == UNMAPPED:
			return
		key = ch.mapped - 128
		velocity = velocity * _perc_vel_scale[key] / 127
		bank = 128
	else:
		key = note + ch.key_shift
		while key > 127:
			key -= 12
		while key < 0:
			key += 12
		velocity = _vel_map[ch.vel_map][velocity]
		program = ch.mapped
	if velocity <= 0:
		return
	# The same note again on the channel ends the old one
	for v in _voices:
		if v.ch == c and v.key == note and not v.released:
			_release(v)
	for r in SoundFont.find(sf.regions(bank, program), key, velocity):
		_start_voice(c, note, key, velocity, r)

func _start_voice(c: int, note: int, key: int, vel: int, r: Dictionary) -> void:
	var data := sf.sample_data(r.sample)
	if data.size() < 2:
		return
	var g: PackedInt32Array = r.g
	var s = sf.samples[r.sample]
	var excl = g[SoundFont.G_EXCLUSIVE]
	if excl != 0:
		for v in _voices:
			if v.ch == c and v.excl == excl:
				_cut(v)
	if _voices.size() >= MAX_VOICES:
		_steal()
	var v = Voice.new()
	v.ch = c
	v.key = note
	v.data = data
	v.excl = excl
	_age += 1
	v.age = _age
	# Positions relative to the loaded data (which starts at the sample's start)
	var start = g[SoundFont.G_START] + g[SoundFont.G_START_COARSE] * 32768
	var end = s.end - s.start + g[SoundFont.G_END] + g[SoundFont.G_END_COARSE] * 32768
	v.end = clampf(end, 1, data.size() - 2)
	v.pos = clampf(start, 0, v.end - 1)
	v.loop_start = clampf(s.loop_start - s.start + g[SoundFont.G_LOOP_START] + g[SoundFont.G_LOOP_START_COARSE] * 32768, 0, v.end)
	v.loop_end = clampf(s.loop_end - s.start + g[SoundFont.G_LOOP_END] + g[SoundFont.G_LOOP_END_COARSE] * 32768, 0, v.end)
	v.mode = g[SoundFont.G_SAMPLE_MODES] & 3
	if v.loop_end - v.loop_start < 2:
		v.mode = 0
	# Tuning
	var root = g[SoundFont.G_ROOT_KEY] if g[SoundFont.G_ROOT_KEY] >= 0 else s.pitch
	var k = g[SoundFont.G_KEYNUM] if g[SoundFont.G_KEYNUM] >= 0 else key
	var cents = (k - root) * g[SoundFont.G_SCALE_TUNING] + g[SoundFont.G_COARSE_TUNE] * 100 + g[SoundFont.G_FINE_TUNE] + s.correction
	v.ratio = pow(2.0, cents / 1200.0) * s.rate / rate
	_update_pitch(v)
	# Level: attenuation in cB (with the usual 0.4 factor of EMU SoundFonts) and
	# velocity
	var vv = (g[SoundFont.G_VELOCITY] if g[SoundFont.G_VELOCITY] >= 0 else vel) / 127.0
	v.base = pow(10.0, -g[SoundFont.G_ATTENUATION] * 0.4 / 200.0) * vv * vv
	v.zone_pan = clampf(g[SoundFont.G_PAN] / 500.0, -1.0, 1.0)
	v.zone_rev = clampf(g[SoundFont.G_REVERB] / 1000.0, 0.0, 1.0)
	_update_pan(v)
	# Volume envelope (timecents; hold and decay scale with the key)
	v.delay = _tc(g[SoundFont.G_DELAY_VOL])
	v.attack = _tc(g[SoundFont.G_ATTACK_VOL])
	v.hold_time = _tc(g[SoundFont.G_HOLD_VOL] + g[SoundFont.G_KEY_TO_HOLD] * (60 - k))
	v.decay = _tc(g[SoundFont.G_DECAY_VOL] + g[SoundFont.G_KEY_TO_DECAY] * (60 - k))
	v.sustain_db = clampf(g[SoundFont.G_SUSTAIN_VOL] / 10.0, 0.0, 100.0)
	v.release = _tc(g[SoundFont.G_RELEASE_VOL])
	_voices.append(v)

static func _tc(tc: int) -> float:
	return pow(2.0, clampi(tc, -12000, 8000) / 1200.0) if tc > -12000 else 0.0

## Pan gains (equal power) and reverb send from the channel and the zone
func _update_pan(v: Voice) -> void:
	var ch: Channel = _channels[v.ch]
	var p = clampf((ch.pan - 64) / 63.0 + v.zone_pan, -1.0, 1.0)
	var angle = (p + 1.0) * PI / 4.0
	v.gl = cos(angle)
	v.gr = sin(angle)
	v.send = clampf(ch.reverb / 127.0 + v.zone_rev, 0.0, 1.0)

func _update_pitch(v: Voice) -> void:
	var ch: Channel = _channels[v.ch]
	v.inc = v.ratio * pow(2.0, ch.bend * ch.bend_range / (8192.0 * 12.0))

func _note_off(c: int, note: int) -> void:
	var ch: Channel = _channels[c]
	for v in _voices:
		if v.ch == c and v.key == note and not v.released:
			if ch.hold:
				v.sustained = true
			else:
				_release(v)

func _release(v: Voice) -> void:
	if v.released:
		return
	v.released = true
	v.sustained = false
	if v.stage < 3:
		v.env_db = -20.0 * log(maxf(v.env, 1e-5)) / log(10.0)
	v.stage = 5
	v.t = 0.0

## End a voice quickly (exclusive class, stolen)
func _cut(v: Voice) -> void:
	_release(v)
	v.release = 0.01

func _steal() -> void:
	var best = null
	for v in _voices:
		if best == null or (v.released and not best.released) or (v.released == best.released and v.age < best.age):
			best = v
	if best:
		_voices.erase(best)

## One envelope step of dt seconds: the amplitude to reach by its end
func _step(v: Voice, dt: float) -> void:
	v.t += dt
	match v.stage:
		0:
			if v.t >= v.delay:
				v.stage = 1
				v.t -= v.delay
			v.env = 0.0
		1:
			if v.t >= v.attack:
				v.stage = 2
				v.t -= v.attack
				v.env = 1.0
			else:
				v.env = v.t / v.attack
		2:
			v.env = 1.0
			if v.t >= v.hold_time:
				v.stage = 3
				v.t -= v.hold_time
				v.env_db = 0.0
		3:
			v.env_db = 100.0 * v.t / v.decay if v.decay > 0 else v.sustain_db
			if v.env_db >= v.sustain_db:
				v.env_db = v.sustain_db
				v.stage = 4
			v.env = pow(10.0, -v.env_db / 20.0)
		4:
			v.env = pow(10.0, -v.sustain_db / 20.0)
			if v.sustain_db >= 100.0:
				v.stage = 6
		5:
			v.env_db += 100.0 * dt / v.release if v.release > 0 else 100.0
			v.env = pow(10.0, -v.env_db / 20.0)
			if v.env_db >= 80.0:
				v.stage = 6
				v.env = 0.0

## Mono mix of render_stereo()
func render(n: int) -> PackedFloat32Array:
	var st := render_stereo(n)
	var out := PackedFloat32Array()
	out.resize(n)
	for i in n:
		out[i] = (st[i * 2] + st[i * 2 + 1]) * 0.5
	return out

## n stereo samples, interleaved left/right
func render_stereo(n: int) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(n * 2)
	var rev := PackedFloat32Array()
	rev.resize(n)
	var groups := {} # melodic channel -> its voices
	for v in _voices:
		if v.ch == RHYTHM:
			var buf := PackedFloat32Array()
			buf.resize(n)
			buf = _render_voice(v, buf, n)
			_pan_add(buf, out, rev, v.gl, v.gr, v.send)
			out = _added
			rev = _added_rev
		elif groups.has(v.ch):
			groups[v.ch].append(v)
		else:
			groups[v.ch] = [v]
	for c in groups:
		var buf := PackedFloat32Array()
		buf.resize(n)
		for v in groups[c]:
			buf = _render_voice(v, buf, n)
		var ch: Channel = _channels[c]
		var p = clampf((ch.pan - 64) / 63.0, -1.0, 1.0)
		var angle = (p + 1.0) * PI / 4.0
		_pan_add(buf, out, rev, cos(angle), sin(angle), ch.reverb / 127.0)
		out = _added
		rev = _added_rev
	if _voices.any(func(x): return x.stage == 6):
		_voices = _voices.filter(func(x): return x.stage != 6)
	var wet := _reverb(rev)
	# Gain, with a soft limit above LIMIT so loud passages don't clip
	for i in n * 2:
		var x = (out[i] + wet[i]) * OUT_GAIN
		if x > LIMIT:
			x = LIMIT + (1.0 - LIMIT) * tanh((x - LIMIT) / (1.0 - LIMIT))
		elif x < -LIMIT:
			x = -LIMIT - (1.0 - LIMIT) * tanh((-x - LIMIT) / (1.0 - LIMIT))
		out[i] = x
	return out

var _added := PackedFloat32Array()
var _added_rev := PackedFloat32Array()

## Add mono buf to the stereo out with pan gains and to rev with send; the
## results are in _added and _added_rev (packed arrays are copied on write)
func _pan_add(buf: PackedFloat32Array, out: PackedFloat32Array, rev: PackedFloat32Array, gl: float, gr: float, gs: float) -> void:
	var o = 0
	for i in buf.size():
		var x = buf[i]
		out[o] += x * gl
		out[o + 1] += x * gr
		rev[i] += x * gs
		o += 2
	_added = out
	_added_rev = rev

## Add a voice's next n samples to buf (and return it), stepping its envelope
## every SUB samples; a voice that ends is marked stage 6
func _render_voice(v: Voice, buf: PackedFloat32Array, n: int) -> PackedFloat32Array:
	var d: PackedFloat32Array = v.data
	var p: float = v.pos
	var inc: float = v.inc
	var looping = v.mode == 1 or (v.mode == 3 and not v.released)
	var lim: float = v.loop_end if looping else v.end
	var wrap: float = v.loop_end - v.loop_start if looping else 0.0
	var dt = float(SUB) / rate
	var pos = 0
	while pos < n and v.stage != 6:
		if v.sub_left <= 0:
			v.sub_left = SUB
			var a0 = v.env
			_step(v, dt)
			var g = _channels[v.ch].gain * v.base
			v.amp = a0 * g
			v.damp = (v.env * g - v.amp) / SUB
			if v.released and v.env * g < 0.0003:
				v.stage = 6 # inaudible
			if v.stage == 6:
				break
			looping = v.mode == 1 or (v.mode == 3 and not v.released)
			lim = v.loop_end if looping else v.end
			wrap = v.loop_end - v.loop_start if looping else 0.0
		var m = mini(v.sub_left, n - pos)
		var a: float = v.amp
		var da: float = v.damp
		for i in range(pos, pos + m):
			var k = int(p)
			var s = d[k]
			buf[i] += (s + (d[k + 1] - s) * (p - k)) * a
			a += da
			p += inc
			if p >= lim:
				if wrap > 0.0:
					p -= wrap
					if p >= lim:
						p = v.loop_start
				else:
					v.stage = 6
					break
		v.amp = a
		v.sub_left -= m
		pos += m
	v.pos = p
	return buf

## The reverb of the mono send `inp`, as interleaved stereo: parallel damped
## combs, then two allpasses for each side. (Packed arrays are copied on write,
## so the delay lines are stored back at the end.)
func _reverb(inp: PackedFloat32Array) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(inp.size() * 2)
	var c0: PackedFloat32Array = _combs[0]
	var c1: PackedFloat32Array = _combs[1]
	var c2: PackedFloat32Array = _combs[2]
	var c3: PackedFloat32Array = _combs[3]
	var a0: PackedFloat32Array = _aps[0]
	var a1: PackedFloat32Array = _aps[1]
	var a2: PackedFloat32Array = _aps[2]
	var a3: PackedFloat32Array = _aps[3]
	var p0 = _comb_pos[0]
	var p1 = _comb_pos[1]
	var p2 = _comb_pos[2]
	var p3 = _comb_pos[3]
	var f0 = _comb_filt[0]
	var f1 = _comb_filt[1]
	var f2 = _comb_filt[2]
	var f3 = _comb_filt[3]
	var q0 = _ap_pos[0]
	var q1 = _ap_pos[1]
	var q2 = _ap_pos[2]
	var q3 = _ap_pos[3]
	var n0 = c0.size()
	var n1 = c1.size()
	var n2 = c2.size()
	var n3 = c3.size()
	var m0 = a0.size()
	var m1 = a1.size()
	var m2 = a2.size()
	var m3 = a3.size()
	var fb = COMB_FEEDBACK
	var dm = COMB_DAMP
	var dk = 1.0 - COMB_DAMP
	var wet = REVERB_WET * 0.25
	var o = 0
	var size = inp.size()
	for i in range(0, size, 2):
		var x = (inp[i] + inp[i + 1]) * 0.5 if i + 1 < size else inp[i]
		var y0 = c0[p0]
		f0 = y0 * dk + f0 * dm
		c0[p0] = x + f0 * fb
		p0 += 1
		if p0 >= n0:
			p0 = 0
		var y1 = c1[p1]
		f1 = y1 * dk + f1 * dm
		c1[p1] = x + f1 * fb
		p1 += 1
		if p1 >= n1:
			p1 = 0
		var y2 = c2[p2]
		f2 = y2 * dk + f2 * dm
		c2[p2] = x + f2 * fb
		p2 += 1
		if p2 >= n2:
			p2 = 0
		var y3 = c3[p3]
		f3 = y3 * dk + f3 * dm
		c3[p3] = x + f3 * fb
		p3 += 1
		if p3 >= n3:
			p3 = 0
		var acc = y0 + y1 + y2 + y3
		# left
		var b = a0[q0]
		var l = b - acc
		a0[q0] = acc + b * 0.5
		q0 += 1
		if q0 >= m0:
			q0 = 0
		b = a1[q1]
		var l2 = b - l
		a1[q1] = l + b * 0.5
		q1 += 1
		if q1 >= m1:
			q1 = 0
		# right
		b = a2[q2]
		var r = b - acc
		a2[q2] = acc + b * 0.5
		q2 += 1
		if q2 >= m2:
			q2 = 0
		b = a3[q3]
		var r2 = b - r
		a3[q3] = r + b * 0.5
		q3 += 1
		if q3 >= m3:
			q3 = 0
		out[o] = l2 * wet
		out[o + 1] = r2 * wet
		if i + 1 < size:
			out[o + 2] = l2 * wet
			out[o + 3] = r2 * wet
		o += 4
	_combs = [c0, c1, c2, c3]
	_aps = [a0, a1, a2, a3]
	_comb_pos = PackedInt32Array([p0, p1, p2, p3])
	_comb_filt = PackedFloat32Array([f0, f1, f2, f3])
	_ap_pos = PackedInt32Array([q0, q1, q2, q3])
	return out
