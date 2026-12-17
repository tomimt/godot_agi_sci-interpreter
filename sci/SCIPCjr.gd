class_name SCIPCjr
extends RefCounted
## SCI0 PC speaker (one voice) and PCjr/Tandy (three voices) sound driver, a
## port of the SCI0 parts of ScummVM sound/drivers/pcjr.cpp. A song channel
## plays on a voice when the channel's play mask (second header byte per
## channel) has 0x20 (speaker) or 0x10 (PCjr). Square waves with antialiased
## edges; PCjr notes have SCI0's attack/sustain/release volume steps.
##
## Driver interface (shared with SCIAdlib): init_track(header), send(status,
## p1, p2), tick() at 60 Hz, render(n) -> n mono samples, all_off(),
## set_volume(master, on), voices(), prepare(song) (called when a song loads).

var pcs := false
var rate := 22050
var master_volume := 15
var sound_on := true
var _channels: Array = [] # HWChannel
var _vol_table := PackedInt32Array()
var _freq_table := PackedInt32Array()

class HWChannel:
	var pcs := false
	var part := 0xFF
	var note := 0xFF
	var ctrl_volume := 96
	var velocity := 0
	var env_volume := 0
	var env_attn := 0
	var env_state := 0
	var env_count := 0
	var env_count2 := 0
	var amp := 0
	var pitch_bend := 0
	var freq := 0
	var freq_count := 0
	var owner # SCIPCjr

	func reset() -> void:
		part = 0xFF
		note = 0xFF
		ctrl_volume = 96
		velocity = 0
		env_volume = 0
		env_attn = 0
		env_state = 0
		env_count = 0
		env_count2 = 0
		freq_count = 0
		pitch_bend = 0
		freq = 0
		update_volume()

	func chan_off() -> void:
		note = 0xFF
		env_state = 0
		env_attn = 0
		env_volume = 0
		env_count = 0
		freq = 0

	func update_freq() -> void:
		if note == 0xFF:
			freq = 0
			return
		var hd = (note - 129) * 4 + pitch_bend
		var oct = int((hd + 480) / 48) - 10
		var idx = (hd + 4800) % 48
		freq = owner._freq_table[idx] >> (-oct) if oct <= 0 else owner._freq_table[idx] << oct

	func update_volume() -> void:
		var mv = owner.master_volume if owner.sound_on else 0
		if pcs:
			amp = owner._vol_table[15 - mv]
			return
		var velo_attn = 3 - (velocity >> 5)
		var vol_attn = 15 - (ctrl_volume >> 3)
		var attn = vol_attn + velo_attn + env_volume
		if attn >= 15:
			attn = 15
			if env_state >= 2:
				chan_off()
		elif attn < 0:
			attn = 0
		attn = clampi(attn + (15 - mv), vol_attn, 15)
		amp = owner._vol_table[attn]

	func note_on(n: int, v: int) -> void:
		note = n
		velocity = v
		update_freq()
		if pcs:
			return
		env_state = 1
		env_count = 0
		_env_at()

	func note_off() -> void:
		if pcs:
			chan_off()
			return
		env_state = 3
		env_count = 0
		_env_rl()

	func process_envelope() -> void:
		if pcs:
			return
		match env_state:
			1: _env_at()
			2: _env_st()
			3: _env_rl()

	func _env_at() -> void:
		const T = [0, -2, -3, -2, -1, 0, 127]
		var c = env_count
		env_count += 1
		if T[mini(c, 6)] == 127:
			env_state += 1
			env_count = 0
			env_count2 = 20
			_env_st()
		else:
			# The original always ends up with zero here (see pcjr.cpp)
			env_volume = 0
			env_attn = 0
			update_volume()

	func _env_st() -> void:
		if env_count2 == 0:
			return
		env_count2 -= 1
		if env_count2 != 0:
			return
		env_attn += 1
		env_volume = env_attn
		env_count2 = 20
		update_volume()

	func _env_rl() -> void:
		const T = [1, 1, 1, 2, 2, 3, 3, 4, 4, 6, 6, 7, 8, 9, 10, 11, 12, 127]
		var c = mini(env_count, 17)
		env_count += 1
		env_volume = 15 if T[c] == 127 else env_attn + T[c]
		update_volume()

	## One sample of the square wave, with the edges antialiased as in pcjr.cpp
	func sample(r: int) -> int:
		if freq == 0:
			return 0
		freq_count += freq
		var r2 = r << 1
		while freq_count >= r2:
			freq_count -= r2
		if freq_count - freq < 0:
			return -amp - 1 + ((amp << 1) * freq_count) / freq
		if freq_count >= r and freq_count - freq < r:
			return amp - ((amp << 1) * (freq_count - r)) / freq
		return amp if freq_count < r else -amp - 1

func _init(speaker: bool, mix_rate: int) -> void:
	pcs = speaker
	rate = mix_rate
	var n = 1 if speaker else 3
	_vol_table.resize(16)
	for i in 15:
		_vol_table[i] = int(float((32767 & ~n) / n) / pow(10.0, i / 10.0))
	_freq_table.resize(48)
	for i in 48:
		_freq_table[i] = int(pow(2.0, (288 + i) / 48.0) * 440.0)
	for i in n:
		var c = HWChannel.new()
		c.owner = self
		c.pcs = speaker
		c.reset()
		_channels.append(c)

func voices() -> int:
	return _channels.size()

## Nothing to prepare for square waves (SCIAdlib builds its instrument tables here)
func prepare(_song: Dictionary) -> void:
	pass

func set_volume(master: int, on: bool) -> void:
	master_volume = master
	sound_on = on
	for c in _channels:
		c.update_volume()

func all_off() -> void:
	for c in _channels:
		c.chan_off()

## Map song channels to voices from the header (pcjr.cpp initTrack)
func init_track(h: PackedByteArray) -> void:
	for c in _channels:
		c.reset()
	if h.size() < 33:
		return
	var flag = 0x20 if pcs else 0x10
	var n = 0
	for i in 16:
		if n >= _channels.size():
			break
		if h[2 + i * 2] & flag:
			_channels[n].part = i
			_channels[n].ctrl_volume = 127 # the parser resets volumes at the start
			n += 1

func send(ev: int, p1: int, p2: int) -> void:
	var part = ev & 0x0F
	match ev >> 4:
		0x8:
			_note_off(part, p1)
		0x9:
			if p2 == 0:
				_note_off(part, p1)
			else:
				_note_on(part, p1, p2)
		0xB:
			for c in _channels:
				if c.part == part:
					if p1 == 7:
						c.ctrl_volume = p2
					elif p1 == 0x7B or p1 == 0x78:
						c.chan_off()
		0xE:
			var pb = (p1 & 0x7F) | ((p2 & 0x7F) << 7)
			for c in _channels:
				if c.part == part:
					c.pitch_bend = int((pb - 0x2000) / 171)
					c.update_freq()

func _note_on(part: int, note: int, velocity: int) -> void:
	if pcs:
		var c = _channels[0]
		if c.part != part:
			return
		c.chan_off()
		if note >= 24 and note <= 119:
			c.note_on(note, velocity)
		return
	if note == 0 or note == 1:
		return
	var found = null
	for c in _channels:
		if c.part == part:
			found = c
	if found:
		found.note_on(note, velocity)

func _note_off(part: int, note: int) -> void:
	for c in _channels:
		if c.part == part and c.note == note:
			c.note_off()

func tick() -> void:
	for c in _channels:
		if c.note != 0xFF:
			c.process_envelope()

func render(n: int) -> PackedFloat32Array:
	var out = PackedFloat32Array()
	out.resize(n)
	for c in _channels:
		if c.note == 0xFF:
			continue
		for i in n:
			out[i] += c.sample(rate)
	for i in n:
		out[i] /= 65536.0 # half scale: full-scale squares are harsh
	return out
