class_name SCIVideo
extends RefCounted
## The SCI0 display modes other than EGA, after ScummVM's SCI0 drivers
## (engines/sci/graphics/drivers/cga.cpp, cgabw.cpp, hercules.cpp, common.cpp).
## Each reads its pattern table from the game's own driver file (CGA320C.DRV,
## CGA320BW.DRV or CGA320M.DRV, HERCMONO.DRV), so a mode is offered only when
## the game folder has that file. SCI0's MCGA driver shows the same 16 colors
## as EGA, so it is no mode of its own here.
##
## The 16-color screen is converted in SHADER, which SCIGame uses in place of its
## palette shader:
## - CGA: each pair of pixels (two 4-bit colors) picks a 16-bit pattern, rotated
##   by the row; every pixel takes a 2-bit field of it, one of 4 CGA colors
##   read from the driver's mode and palette setup.
## - CGA black & white: 640 pixels a row; each pixel's color and row (mod 8)
##   pick a pattern byte, which gives two monochrome pixels (rows doubled).
##   Early drivers have the pair table of the CGA driver instead.
## - Hercules: the same patterns at 640x300, every second row shown twice
##   (the original 720x350 screen without its border), amber or green.

enum Mode { EGA, CGA, CGA_BW, HERCULES_AMBER, HERCULES_GREEN }

const NAMES = ["EGA (16 colors)", "CGA (4 colors)", "CGA black & white", "Hercules amber", "Hercules green"]

## The IBM 5153 colors (int10h.org), as ScummVM's CGA driver
const CGA_COLORS = [0x000000, 0x0000C4, 0x00C400, 0x00C4C4, 0xC40000, 0xC400C4, 0xC47E00, 0xC4C4C4,
	0x4E4E4E, 0x4E4EDC, 0x4EDC4E, 0x4EF3F3, 0xDC4E4E, 0xF34EF3, 0xF3F34E, 0xFFFFFF]
const MODE_COLOR_MAP = [[0, 2, 4, 6], [0, 3, 5, 7], [0, 3, 4, 7]]
const AMBER = 0xFFBF66
const GREEN = 0x66FF66
const WHITE = 0xFFFFFF

## Shader kinds (uniform kind)
const KIND_CGA = 1
const KIND_PAIRS_MONO = 2 # early B&W driver: CGA-style pair table, 1 bit a pixel
const KIND_MONO = 3 # B&W: 128-byte table, 640x200 (rows doubled)
const KIND_HERCULES = 4 # same table, 640x300

const SHADER = """
shader_type canvas_item;
uniform int kind = 1;
uniform sampler2D pat_tex : filter_nearest;
uniform sampler2D screen_tex : filter_nearest; // the R8 screen (TEXTURE is not visible in functions)
uniform vec4 colors[4];

int src(int x, int y) {
	return int(texelFetch(screen_tex, ivec2(x, y), 0).r * 255.0 + 0.5) & 15;
}
int pat(int i) {
	return int(texelFetch(pat_tex, ivec2(i, 0), 0).r * 255.0 + 0.5);
}
int rotr8(int v, int s) {
	return ((v >> s) | (v << (8 - s))) & 255;
}
// The 2-bit field of the pair pattern for pixel x of row y, rotated by row ty
// (cgaRenderLine: lo byte for even pixels, hi byte for odd ones)
int pair_field(int x, int y, int ty) {
	int xe = x & ~1;
	int i = (src(xe, y) << 4) | src(xe + 1, y);
	int b = pat(i * 2 + (x & 1));
	return (rotr8(b, (ty & 3) << 1) >> (6 - 2 * (x & 3))) & 3;
}
void fragment() {
	vec2 size = kind == 1 ? vec2(320.0, 200.0) : (kind == 4 ? vec2(640.0, 300.0) : vec2(640.0, 200.0));
	ivec2 p = ivec2(min(floor(UV * size), size - 1.0));
	int c;
	if (kind == 1) {
		c = pair_field(p.x, p.y, p.y + 1);
	} else if (kind == 2) {
		int f = pair_field(p.x >> 1, p.y, p.y + 1);
		c = (p.x & 1) == 0 ? (f >> 1) & 1 : f & 1;
	} else {
		// Hercules: rows 0, 1, 1 of every pair of source rows
		int sy = kind == 4 ? (p.y / 3) * 2 + (p.y % 3 == 0 ? 0 : 1) : p.y;
		int sx = p.x >> 1;
		int pt = pat((src(sx, sy) << 3) + (p.y & 7)) >> (6 - 2 * (sx & 3));
		c = (p.x & 1) == 0 ? (pt >> 1) & 1 : pt & 1;
	}
	COLOR = colors[c];
}
"""

## Driver file names of a mode, in the order tried
static func driver_files(mode: int) -> Array:
	match mode:
		Mode.CGA:
			return ["CGA320C.DRV"]
		Mode.CGA_BW:
			return ["CGA320BW.DRV", "CGA320M.DRV"]
		Mode.HERCULES_AMBER, Mode.HERCULES_GREEN:
			return ["HERCMONO.DRV"]
	return []

## The modes a game folder has drivers for (EGA always)
static func available(dir: String) -> Array:
	var out = [Mode.EGA]
	for m in [Mode.CGA, Mode.CGA_BW, Mode.HERCULES_AMBER, Mode.HERCULES_GREEN]:
		if not load_mode(dir, m).is_empty():
			out.append(m)
	return out

## {kind, patterns: PackedByteArray, colors: PackedColorArray (4)} for a mode,
## or {} if the game has no usable driver for it
static func load_mode(dir: String, mode: int) -> Dictionary:
	for name in driver_files(mode):
		var data = _read_file(dir, name)
		if data.is_empty():
			continue
		var r = _parse(data, mode)
		if not r.is_empty():
			return r
	return {}

static func _read_file(dir: String, name: String) -> PackedByteArray:
	var d = DirAccess.open(dir)
	if d == null:
		return PackedByteArray()
	for f in d.get_files():
		if f.to_upper() == name:
			return FileAccess.get_file_as_bytes(dir.path_join(f))
	return PackedByteArray()

## The entry point offset after the header checks (0 if not an SCI0 driver),
## as ScummVM's driver init: E9 jump, magic 87654321, then two skipped strings
static func _entry(d: PackedByteArray) -> Array:
	if d.size() < 16 or d[0] != 0xE9 or d.decode_u32(4) != 0x87654321:
		return [0, 0]
	var eprc = d.decode_u16(1) + 3
	var pos = 9
	pos += 1 + d[pos]
	if pos >= d.size():
		return [0, 0]
	pos += 1 + d[pos]
	if pos >= d.size() or eprc >= d.size():
		return [0, 0]
	return [eprc, pos]

static func _parse(d: PackedByteArray, mode: int) -> Dictionary:
	var e = _entry(d)
	var eprc: int = e[0]
	var pos: int = e[1]
	if eprc == 0:
		return {}
	var colors := PackedColorArray()
	if mode == Mode.CGA:
		if eprc < 512:
			return {}
		# The driver's mode set and palette calls (int 10h) give its 4 colors
		pos += 2 if d[pos] == 0x90 else 1
		pos += 1
		if pos + 4 > d.size():
			return {}
		var op1st = d.decode_u16(pos)
		var op1len = d.decode_u16(pos + 2) - op1st
		if op1len <= 0 or op1len >= 0x100 or op1st + op1len > d.size():
			return {}
		var pal_index = 1
		var intensity = 1
		var vmode = 4
		var col_map = [0, 0, 0, 0]
		for i in range(op1len - 7):
			var cfg = _be32(d, op1st + i)
			var cmd = _be32(d, op1st + i + 4)
			if (cmd >> 16) == 0xCD10 and (cfg & 0xFF00FF) == 0xB80000:
				vmode = (cfg >> 8) & 0xFF
			elif cmd == 0xB40BCD10:
				if cfg >> 8 == 0x00B701B3:
					pal_index = cfg & 1
					intensity = (cfg >> 4) & 1
				elif cfg >> 8 == 0x00B700B3:
					col_map[0] = (cfg & 0x0F) + ((cfg & 0x10) >> 1)
		for i in range(1, 4):
			col_map[i] = MODE_COLOR_MAP[2 if vmode == 5 else pal_index][i] + (intensity << 3)
		for i in 4:
			colors.append(Color.hex((CGA_COLORS[col_map[i]] << 8) | 0xFF))
		return {"kind": KIND_CGA, "patterns": d.slice(eprc - 512, eprc), "colors": colors}
	# Monochrome: drivers whose entry point is past 0x500 have the 512-byte
	# pair table, later ones 128 bytes (color << 3 | row); trailing zero bytes
	# mean the table ends that much earlier (common.cpp monochrInit)
	var early = eprc > 0x500
	var size = 512 if early else 128
	if eprc < size:
		return {}
	var extra = 0
	while extra < eprc - size and d[eprc - 1 - extra] == 0:
		extra += 1
	var table = d.slice(eprc - size - extra, eprc - extra)
	var mono = WHITE if mode == Mode.CGA_BW else (AMBER if mode == Mode.HERCULES_AMBER else GREEN)
	var on = Color.hex((mono << 8) | 0xFF)
	colors = PackedColorArray([Color.BLACK, on, Color.BLACK, on])
	var kind = KIND_HERCULES if mode != Mode.CGA_BW else (KIND_PAIRS_MONO if early else KIND_MONO)
	if kind == KIND_HERCULES and early:
		return {} # ScummVM's Hercules driver reads only the late table
	return {"kind": kind, "patterns": table, "colors": colors}

static func _be32(d: PackedByteArray, p: int) -> int:
	return (d[p] << 24) | (d[p + 1] << 16) | (d[p + 2] << 8) | d[p + 3]
