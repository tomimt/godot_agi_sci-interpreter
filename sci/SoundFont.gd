class_name SoundFont
extends RefCounted
## A SoundFont 2 (.sf2) file for SCIMidi. open() reads the instrument data
## (RIFF "sfbk": the pdta chunks phdr/pbag/pgen/inst/ibag/igen/shdr) and turns
## every preset into a flat list of regions: a key and velocity range, a sample
## and the generator values of the instrument zone with the preset zone's added
## (SF2 2.04 section 9.4). Sample data stays in the file until load_sample()
## reads one (16-bit, as floats), so a large SoundFont opens quickly; loaded
## samples are kept. Loaded SoundFonts are shared through get_cached().

## Generators used by SCIMidi (SF2 section 8.1.2)
const G_START = 0
const G_END = 1
const G_LOOP_START = 2
const G_LOOP_END = 3
const G_START_COARSE = 4
const G_END_COARSE = 12
const G_REVERB = 16
const G_PAN = 17
const G_DELAY_VOL = 33
const G_ATTACK_VOL = 34
const G_HOLD_VOL = 35
const G_DECAY_VOL = 36
const G_SUSTAIN_VOL = 37
const G_RELEASE_VOL = 38
const G_KEY_TO_HOLD = 39
const G_KEY_TO_DECAY = 40
const G_INSTRUMENT = 41
const G_KEY_RANGE = 43
const G_VEL_RANGE = 44
const G_LOOP_START_COARSE = 45
const G_KEYNUM = 46
const G_VELOCITY = 47
const G_ATTENUATION = 48
const G_LOOP_END_COARSE = 50
const G_COARSE_TUNE = 51
const G_FINE_TUNE = 52
const G_SAMPLE = 53
const G_SAMPLE_MODES = 54
const G_SCALE_TUNING = 56
const G_EXCLUSIVE = 57
const G_ROOT_KEY = 58
const GEN_COUNT = 61

## Generators a preset zone may not set, or sets absolutely (not added)
const _NOT_ADDITIVE = [0, 1, 2, 3, 4, 12, 41, 43, 44, 45, 46, 47, 50, 53, 54, 57, 58]

static var _cache := {} # path -> SoundFont

var path := ""
var name := ""
## bank << 7 | program -> Array of regions {klo, khi, vlo, vhi, sample, g}
var presets := {}
## Per sample header: {start, end, loop_start, loop_end, rate, pitch, correction}
var samples: Array = []
var _smpl_offset := 0 # byte offset of the sample data in the file
var _smpl_size := 0
var _loaded := {} # sample index -> PackedFloat32Array
var _mutex := Mutex.new()

## The SoundFont at path, opened once and then shared, or null
static func get_cached(p: String) -> SoundFont:
	if _cache.has(p):
		return _cache[p]
	var sf = SoundFont.new()
	if not sf.open(p):
		return null
	_cache[p] = sf
	return sf

func open(p: String) -> bool:
	path = p
	var f = FileAccess.open(p, FileAccess.READ)
	if f == null:
		printerr("[SF2] Cannot open %s" % p)
		return false
	if f.get_length() < 12 or f.get_buffer(4).get_string_from_ascii() != "RIFF":
		printerr("[SF2] Not a RIFF file: %s" % p)
		return false
	f.get_32()
	if f.get_buffer(4).get_string_from_ascii() != "sfbk":
		printerr("[SF2] Not a SoundFont: %s" % p)
		return false
	var pdta := {}
	while f.get_position() + 8 <= f.get_length():
		var id = f.get_buffer(4).get_string_from_ascii()
		var size = f.get_32()
		var start = f.get_position()
		if id == "LIST":
			var kind = f.get_buffer(4).get_string_from_ascii()
			var end = mini(start + size, f.get_length())
			while f.get_position() + 8 <= end:
				var sid = f.get_buffer(4).get_string_from_ascii()
				var ssize = f.get_32()
				var spos = f.get_position()
				if kind == "sdta" and sid == "smpl":
					_smpl_offset = spos
					_smpl_size = ssize
				elif kind == "pdta":
					pdta[sid] = f.get_buffer(ssize)
				elif kind == "INFO" and sid == "INAM":
					name = f.get_buffer(ssize).get_string_from_ascii()
				f.seek(spos + ssize + (ssize & 1))
		f.seek(start + size + (size & 1))
	for k in ["phdr", "pbag", "pgen", "inst", "ibag", "igen", "shdr"]:
		if not pdta.has(k):
			printerr("[SF2] Missing %s chunk in %s" % [k, p])
			return false
	if _smpl_size == 0:
		printerr("[SF2] No sample data in %s" % p)
		return false
	_read_samples(pdta.shdr)
	_build(pdta)
	print("[SF2] %s: %d presets, %d samples" % [name if name != "" else p.get_file(), presets.size(), samples.size()])
	return true

func _read_samples(shdr: PackedByteArray) -> void:
	samples = []
	var n = shdr.size() / 46
	for i in maxi(n - 1, 0): # the last record is the terminal "EOS"
		var o = i * 46
		samples.append({"start": shdr.decode_u32(o + 20), "end": shdr.decode_u32(o + 24),
			"loop_start": shdr.decode_u32(o + 28), "loop_end": shdr.decode_u32(o + 32),
			"rate": maxi(shdr.decode_u32(o + 36), 1), "pitch": shdr[o + 40],
			"correction": shdr.decode_s8(o + 41)})

## Zones of a bag list as [generator dict per zone]; a first zone without its
## terminal generator (instrument or sampleID) is the global zone
func _zones(bags: PackedByteArray, gens: PackedByteArray, first: int, last: int, terminal: int) -> Array:
	var zones = []
	var nbag = bags.size() / 4
	var ngen = gens.size() / 4
	for b in range(first, mini(last, nbag - 1)):
		var g0 = bags.decode_u16(b * 4)
		var g1 = mini(bags.decode_u16(b * 4 + 4), ngen)
		var z := {}
		for gi in range(g0, g1):
			z[gens.decode_u16(gi * 4)] = gi * 4 + 2 # where the amount is
		zones.append(z)
	var out = []
	var global := {}
	for i in zones.size():
		if not zones[i].has(terminal):
			if i == 0:
				global = zones[i]
			continue
		out.append([zones[i], global])
	return out

func _build(pd: Dictionary) -> void:
	var phdr: PackedByteArray = pd.phdr
	var inst: PackedByteArray = pd.inst
	var pgen: PackedByteArray = pd.pgen
	var igen: PackedByteArray = pd.igen
	# Instruments as region templates: [ranges, absolute generators]
	var instruments = []
	var ninst = inst.size() / 22
	for i in maxi(ninst - 1, 0):
		var regions = []
		for zg in _zones(pd.ibag, igen, inst.decode_u16(i * 22 + 20), inst.decode_u16(i * 22 + 42), G_SAMPLE):
			var g := _defaults()
			var kr = Vector2i(0, 127)
			var vr = Vector2i(0, 127)
			for z in [zg[1], zg[0]]:
				for op in z:
					var at = z[op]
					if op == G_KEY_RANGE:
						kr = Vector2i(igen[at], igen[at + 1])
					elif op == G_VEL_RANGE:
						vr = Vector2i(igen[at], igen[at + 1])
					elif op < GEN_COUNT:
						g[op] = igen.decode_s16(at)
			var s = igen.decode_u16(zg[0][G_SAMPLE])
			if s >= samples.size():
				continue
			regions.append({"kr": kr, "vr": vr, "g": g, "sample": s})
		instruments.append(regions)
	var npre = phdr.size() / 38
	for p in maxi(npre - 1, 0):
		var o = p * 38
		var key = (phdr.decode_u16(o + 22) << 7) | (phdr.decode_u16(o + 20) & 0x7F)
		var out = []
		for zg in _zones(pd.pbag, pgen, phdr.decode_u16(o + 24), phdr.decode_u16(o + 62), G_INSTRUMENT):
			var add := {}
			var kr = Vector2i(0, 127)
			var vr = Vector2i(0, 127)
			for z in [zg[1], zg[0]]:
				for op in z:
					var at = z[op]
					if op == G_KEY_RANGE:
						kr = Vector2i(pgen[at], pgen[at + 1])
					elif op == G_VEL_RANGE:
						vr = Vector2i(pgen[at], pgen[at + 1])
					elif op < GEN_COUNT and not op in _NOT_ADDITIVE:
						add[op] = pgen.decode_s16(at)
			var ii = pgen.decode_u16(zg[0][G_INSTRUMENT])
			if ii >= instruments.size():
				continue
			for r in instruments[ii]:
				var klo = maxi(kr.x, r.kr.x)
				var khi = mini(kr.y, r.kr.y)
				var vlo = maxi(vr.x, r.vr.x)
				var vhi = mini(vr.y, r.vr.y)
				if klo > khi or vlo > vhi:
					continue
				var g: PackedInt32Array = r.g.duplicate()
				for op in add:
					g[op] += add[op]
				out.append({"klo": klo, "khi": khi, "vlo": vlo, "vhi": vhi, "sample": r.sample, "g": g})
		if not presets.has(key) or presets[key].is_empty():
			presets[key] = out

static func _defaults() -> PackedInt32Array:
	var g := PackedInt32Array()
	g.resize(GEN_COUNT)
	for i in [G_DELAY_VOL, G_ATTACK_VOL, G_HOLD_VOL, G_DECAY_VOL, G_RELEASE_VOL, 21, 23, 25, 26, 27, 28, 30]:
		g[i] = -12000
	g[8] = 13500 # initialFilterFc
	g[G_SCALE_TUNING] = 100
	g[G_ROOT_KEY] = -1
	g[G_KEYNUM] = -1
	g[G_VELOCITY] = -1
	return g

## The regions of a preset, falling back to bank 0 (melodic) or the first drum
## kit as GM players do; empty if there is none
func regions(bank: int, program: int) -> Array:
	var k = (bank << 7) | (program & 0x7F)
	if presets.has(k):
		return presets[k]
	k = (128 << 7) if bank >= 128 else (program & 0x7F)
	return presets.get(k, [])

## The regions of a preset that play key at velocity
static func find(regs: Array, key: int, vel: int) -> Array:
	var out = []
	for r in regs:
		if key >= r.klo and key <= r.khi and vel >= r.vlo and vel <= r.vhi:
			out.append(r)
	return out

## A loaded sample, or an empty array if load_sample() hasn't read it yet
func sample_data(i: int) -> PackedFloat32Array:
	_mutex.lock()
	var d: PackedFloat32Array = _loaded.get(i, PackedFloat32Array())
	_mutex.unlock()
	return d

func is_loaded(i: int) -> bool:
	_mutex.lock()
	var ok = _loaded.has(i)
	_mutex.unlock()
	return ok

## Read sample i from the file, as floats from its start to 8 points past its
## end (SF2 samples are followed by at least 46 zero points). Safe to call from
## worker threads.
func load_sample(i: int) -> void:
	if i < 0 or i >= samples.size() or is_loaded(i):
		return
	var s = samples[i]
	var count = clampi(s.end + 8, s.start, _smpl_size / 2) - s.start
	var d := PackedFloat32Array()
	if count > 0:
		var f = FileAccess.open(path, FileAccess.READ)
		if f:
			f.seek(_smpl_offset + s.start * 2)
			var b = f.get_buffer(count * 2)
			d.resize(b.size() / 2)
			for k in d.size():
				d[k] = b.decode_s16(k * 2) / 32768.0
	_mutex.lock()
	_loaded[i] = d
	_mutex.unlock()
