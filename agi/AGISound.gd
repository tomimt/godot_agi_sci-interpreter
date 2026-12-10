class_name AGISound
extends RefCounted
## Plays AGI v2 SOUND resources. The resource holds four channels (three tone
## voices and a noise voice) written for the PCjr/Tandy SN76496 sound chip:
## an 8-byte header of u16 channel offsets, then 5-byte notes per channel:
##   [0-1] duration in 1/60 s (0xFFFF ends the channel)
##   [2]   tone divisor, high 6 bits
##   [3]   latch byte: tone divisor low 4 bits; on the noise voice, bits 0-1 =
##         shift rate (3 = follow voice 2) and bit 2 = white (1) / periodic noise
##   [4]   attenuation in the low 4 bits (0 = loudest, 15 = off), 2 dB steps
## Modes:
##   TANDY:      all four voices, square waves and an LFSR noise generator
##   PC_SPEAKER: first voice only, full volume or silent, like the PC version
##
## The host pulls audio with mix(). Without audio output, advance() moves the
## song on in silence, so the game still gets its "sound done" flags on time.

enum Mode { PC_SPEAKER, TANDY }

const CLOCK = 3579545.0 # SN76496 input clock (Hz)
const TICKS_PER_SECOND = 60.0
const TANDY_LEVEL = 0.18 # per voice at attenuation 0; four voices stay below 1.0
const SPEAKER_LEVEL = 0.22

var mode := Mode.TANDY
var mix_rate := 22050.0
var muted := false
var playing := false
## Set when a sound ends by itself. The owner clears it after reacting.
var finished := false

var _data := PackedByteArray()
var _pos := PackedInt32Array([-1, -1, -1, -1]) # next note offset; -1 = voice done
var _left := PackedFloat64Array([0, 0, 0, 0]) # samples left in the current note
var _freq := PackedFloat64Array([0, 0, 0, 0]) # tone Hz (voice 3: noise shift rate)
var _amp := PackedFloat64Array([0, 0, 0, 0])
var _phase := PackedFloat64Array([0, 0, 0, 0])
var _div := PackedInt32Array([0, 0, 0, 0])
var _noise_ctrl := 0
var _lfsr := 0x4000
var _levels := PackedFloat64Array()

func _init() -> void:
	_levels.resize(16)
	for a in range(16):
		_levels[a] = 0.0 if a == 15 else pow(10.0, -2.0 * a / 20.0)

func play(data: PackedByteArray) -> void:
	stop()
	finished = false
	if data.size() < 8:
		finished = true
		return
	_data = data
	var voices = 1 if mode == Mode.PC_SPEAKER else 4
	for c in range(4):
		_pos[c] = data.decode_u16(c * 2) if c < voices else -1
		_left[c] = 0.0
		_amp[c] = 0.0
		_phase[c] = 0.0
		_freq[c] = 0.0
		_div[c] = 0
		if _pos[c] >= 0:
			_next_note(c)
	_lfsr = 0x4000
	playing = _any_voice()
	if not playing:
		finished = true

func stop() -> void:
	playing = false
	for c in range(4):
		_pos[c] = -1

## Render frames of stereo audio, advancing the song
func mix(frames: int) -> PackedVector2Array:
	var mono := PackedFloat32Array()
	mono.resize(frames)
	_run(frames, mono)
	var out := PackedVector2Array()
	out.resize(frames)
	for i in range(frames):
		var v = mono[i]
		out[i] = Vector2(v, v)
	return out

## Advance the song by seconds without producing audio
func advance(seconds: float) -> void:
	_run(int(seconds * mix_rate), null)

func _any_voice() -> bool:
	for c in range(4):
		if _pos[c] >= 0:
			return true
	return false

func _run(frames: int, out) -> void:
	var i = 0
	while i < frames and playing:
		# Render up to the next note change on any voice
		var n = frames - i
		for c in range(4):
			if _pos[c] >= 0:
				n = mini(n, maxi(1, ceili(_left[c])))
		if out != null and not muted:
			for c in range(4):
				if _pos[c] >= 0 and _amp[c] > 0.0:
					if c == 3:
						_render_noise(out, i, n)
					else:
						_render_tone(c, out, i, n)
		else:
			_skip_noise(n)
		i += n
		for c in range(4):
			if _pos[c] >= 0:
				_left[c] -= n
				while _pos[c] >= 0 and _left[c] <= 0.0:
					_next_note(c)
		if not _any_voice():
			playing = false
			finished = true

func _next_note(c: int) -> void:
	var p = _pos[c]
	if p < 0 or p + 5 > _data.size():
		_pos[c] = -1
		return
	var dur = _data.decode_u16(p)
	if dur == 0xFFFF:
		_pos[c] = -1
		return
	_pos[c] = p + 5
	_left[c] += dur * mix_rate / TICKS_PER_SECOND
	var att = _data[p + 4] & 0x0F
	if c == 3:
		var ctrl = _data[p + 3] & 0x07
		if ctrl != _noise_ctrl:
			_lfsr = 0x4000 # writing the noise register resets the shift register
		_noise_ctrl = ctrl
		_amp[3] = _levels[att] * TANDY_LEVEL
		return
	var div = ((_data[p + 2] & 0x3F) << 4) | (_data[p + 3] & 0x0F)
	if div == 0:
		div = 1024
	_div[c] = div
	_freq[c] = CLOCK / (32.0 * div)
	if mode == Mode.PC_SPEAKER:
		_amp[c] = 0.0 if att == 15 else SPEAKER_LEVEL
	else:
		_amp[c] = _levels[att] * TANDY_LEVEL

func _render_tone(c: int, out: PackedFloat32Array, start: int, n: int) -> void:
	var step = _freq[c] / mix_rate
	var amp = _amp[c]
	var ph = _phase[c]
	if step >= 0.5:
		# Above the Nyquist limit: inaudible, and it would only alias
		_phase[c] = fmod(ph + step * n, 1.0)
		return
	for k in range(start, start + n):
		# Band-limit the edges a little: a sample that straddles an edge gets the
		# average of both levels
		var nxt = ph + step
		var v: float
		if ph < 0.5 and nxt > 0.5:
			v = amp * ((0.5 - ph) - (nxt - 0.5)) / step
		elif nxt > 1.0:
			v = amp * ((nxt - 1.0) - (1.0 - ph)) / step
		else:
			v = amp if ph < 0.5 else -amp
		out[k] += v
		ph = nxt - 1.0 if nxt >= 1.0 else nxt
	_phase[c] = ph

func _noise_rate() -> float:
	var r = _noise_ctrl & 0x03
	var div = (32 << r) if r < 3 else _div[2] * 2
	return CLOCK / (16.0 * maxi(1, div))

func _shift_lfsr() -> void:
	var fb: int
	if _noise_ctrl & 0x04: # white noise: taps 0 and 1
		fb = (_lfsr ^ (_lfsr >> 1)) & 1
	else: # periodic noise
		fb = _lfsr & 1
	_lfsr = (_lfsr >> 1) | (fb << 14)

func _render_noise(out: PackedFloat32Array, start: int, n: int) -> void:
	var step = _noise_rate() / mix_rate
	var amp = _amp[3]
	var ph = _phase[3]
	for k in range(start, start + n):
		ph += step
		var shifts = 0
		while ph >= 1.0 and shifts < 64:
			ph -= 1.0
			_shift_lfsr()
			shifts += 1
		ph = fmod(ph, 1.0)
		out[k] += amp if (_lfsr & 1) else -amp
	_phase[3] = ph

func _skip_noise(n: int) -> void:
	# Keep the noise phase moving while silent, cheaply
	if _pos[3] >= 0:
		_phase[3] = fmod(_phase[3] + _noise_rate() / mix_rate * n, 1.0)
