class_name ADLUpscale
extends RefCounted
## High-resolution version of a Hi-Res Adventure picture (Apple II or Atari), in
## the spirit of AGIHiresPicture: the exact low-res picture stays the reference,
## and only its lines are redrawn smoothly at `scale` times the size.
## - Pixels that no line owns (fills, background) become scale x scale blocks of
##   their exact color (a nearest-neighbour resize).
## - Each line command was recorded as a polyline. Strokes (relative and absolute
##   lines) are drawn as Catmull-Rom curves through their points, split at sharp
##   corners. Corner commands stay straight. The pen is one low-res pixel wide.
##   A smoothed line paints only near low-res pixels its own command still owns,
##   so a line that a later fill or line covered doesn't come back.
## - What is left of the old blocky line pixels takes the color of the nearest
##   area pixel (a breadth-first spread from the areas), or keeps the exact color
##   if no area reaches it.

var _scale := 2
var _w := 0 # low-res size
var _h := 0
var _hw := 0 # hi-res size
var _hh := 0
var _rgb := PackedByteArray()
## Per hi-res pixel: 0 = as blown up, 2 = smoothed line, 3 = filled from an area
var _state := PackedByteArray()
var _line_id := PackedInt32Array()
var _pitch := 0
var _x0 := 0
var _id := 0
var _r := 0
var _g := 0
var _b := 0
## Per low-res pixel: the line the cached answer is for, and the answer
## (does that line own a pixel here or right next to it?)
var _allow_for := PackedInt32Array()
var _allow := PackedByteArray()

## polylines: Array of {points: PackedVector2Array (screen pixels), color: Color,
## smooth: bool}; polyline k (from 0) owns the screen pixels where
## line_id == k + 1. line_id has `pitch` entries per row; the picture `low`
## starts at screen column x0.
static func render(low: Image, line_id: PackedInt32Array, pitch: int, x0: int,
		polylines: Array, scale: int) -> Image:
	if scale <= 1:
		return low
	var u = ADLUpscale.new()
	return u._render(low, line_id, pitch, x0, polylines, scale)

func _render(low: Image, line_id: PackedInt32Array, pitch: int, x0: int,
		polylines: Array, scale: int) -> Image:
	_scale = scale
	_w = low.get_width()
	_h = low.get_height()
	_hw = _w * scale
	_hh = _h * scale
	_line_id = line_id
	_pitch = pitch
	_x0 = x0
	# Start from the exact picture, blown up: areas are done, and line blocks keep
	# their exact color where nothing else ends up covering them
	var big = low.duplicate()
	big.convert(Image.FORMAT_RGB8)
	big.resize(_hw, _hh, Image.INTERPOLATE_NEAREST)
	_rgb = big.get_data()
	var on_line := PackedByteArray()
	on_line.resize(_w * _h)
	var line_count = 0
	for y in range(_h):
		for x in range(_w):
			if line_id[y * pitch + x + x0] != 0:
				on_line[y * _w + x] = 1
				line_count += 1
	if line_count == 0:
		return big
	_state.resize(_hw * _hh)
	_allow_for.resize(_w * _h)
	_allow.resize(_w * _h)

	# Lines, in drawing order
	for k in range(polylines.size()):
		var pl = polylines[k]
		var pts: PackedVector2Array = pl.points
		if pts.is_empty():
			continue
		_id = k + 1
		var c: Color = pl.color
		_r = c.r8
		_g = c.g8
		_b = c.b8
		var shifted := PackedVector2Array()
		for p in pts:
			var q = Vector2(p.x - x0, p.y)
			if shifted.is_empty() or shifted[shifted.size() - 1] != q:
				shifted.append(q)
		if shifted.size() == 1 or not pl.smooth:
			var last = _pen(shifted[0])
			_stamp(last.x, last.y)
			for i in range(1, shifted.size()):
				var cur = _pen(shifted[i])
				_segment(last, cur)
				last = cur
		else:
			_smooth(shifted)

	# Leftovers of the blocky lines (line blocks not painted): spread the areas'
	# colors into them, starting from the area pixels that touch them
	var hw = _hw
	var queue := PackedInt32Array()
	for ly in range(_h):
		for lx in range(_w):
			if on_line[ly * _w + lx] == 0:
				continue
			for hy in range(ly * scale, ly * scale + scale):
				for hx in range(lx * scale, lx * scale + scale):
					if _state[hy * hw + hx] != 0:
						continue
					if hx > 0 and on_line[ly * _w + (hx - 1) / scale] == 0:
						queue.append(hy * hw + hx - 1)
					if hx < hw - 1 and on_line[ly * _w + (hx + 1) / scale] == 0:
						queue.append(hy * hw + hx + 1)
					if hy > 0 and on_line[(hy - 1) / scale * _w + lx] == 0:
						queue.append((hy - 1) * hw + hx)
					if hy < _hh - 1 and on_line[(hy + 1) / scale * _w + lx] == 0:
						queue.append((hy + 1) * hw + hx)
	var head = 0
	while head < queue.size():
		var i = queue[head]
		head += 1
		var x = i % hw
		var y = i / hw
		for d in 4:
			var nx = x
			var ny = y
			if d == 0:
				nx -= 1
			elif d == 1:
				nx += 1
			elif d == 2:
				ny -= 1
			else:
				ny += 1
			if nx < 0 or nx >= hw or ny < 0 or ny >= _hh:
				continue
			var n = ny * hw + nx
			if _state[n] != 0 or on_line[ny / scale * _w + nx / scale] == 0:
				continue
			_state[n] = 3
			_rgb[n * 3] = _rgb[i * 3]
			_rgb[n * 3 + 1] = _rgb[i * 3 + 1]
			_rgb[n * 3 + 2] = _rgb[i * 3 + 2]
			queue.append(n)
	return Image.create_from_data(_hw, _hh, false, Image.FORMAT_RGB8, _rgb)

## Top-left hi-res pixel of the pen square centered on low-res pixel p
func _pen(p: Vector2) -> Vector2i:
	return Vector2i(floori(p.x * _scale + 0.5), floori(p.y * _scale + 0.5))

func _smooth(points: PackedVector2Array) -> void:
	# Split at sharp corners (more than 60 degrees) so curves don't overshoot them
	var part := PackedVector2Array([points[0]])
	for i in range(1, points.size() - 1):
		part.append(points[i])
		var v1 = points[i] - points[i - 1]
		var v2 = points[i + 1] - points[i]
		if v1.normalized().dot(v2.normalized()) < 0.5:
			_curve(part)
			part = PackedVector2Array([points[i]])
	part.append(points[points.size() - 1])
	_curve(part)

func _curve(points: PackedVector2Array) -> void:
	var pts := PackedVector2Array([points[0]])
	pts.append_array(points)
	pts.append(points[points.size() - 1])
	var last = _pen(pts[1])
	_stamp(last.x, last.y)
	for i in range(1, pts.size() - 2):
		var p0 = pts[i - 1]
		var p1 = pts[i]
		var p2 = pts[i + 1]
		var p3 = pts[i + 2]
		var steps = maxi(2, int((p2 - p1).length() * _scale))
		for j in range(1, steps + 1):
			var t = float(j) / steps
			var t2 = t * t
			var t3 = t2 * t
			var p = 0.5 * ((2.0 * p1) + (-p0 + p2) * t + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2 \
				+ (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3)
			var cur = _pen(p)
			if cur != last:
				_segment(last, cur)
				last = cur

## Move the pen along a straight hi-res segment from a (already stamped) to b,
## painting only the edge of the pen square each step uncovers
func _segment(a: Vector2i, b: Vector2i) -> void:
	var x0 = a.x
	var y0 = a.y
	var dx = absi(b.x - x0)
	var dy = absi(b.y - y0)
	var sx = 1 if x0 < b.x else -1
	var sy = 1 if y0 < b.y else -1
	var err = dx - dy
	var pen = _scale
	while x0 != b.x or y0 != b.y:
		var e2 = 2 * err
		var moved_x = false
		var moved_y = false
		if e2 > -dy:
			err -= dy
			x0 += sx
			moved_x = true
		if e2 < dx:
			err += dx
			y0 += sy
			moved_y = true
		if moved_x:
			var col = x0 + pen - 1 if sx > 0 else x0
			for yy in range(y0, y0 + pen):
				_paint(col, yy)
		if moved_y:
			var row = y0 + pen - 1 if sy > 0 else y0
			for xx in range(x0, x0 + pen):
				_paint(xx, row)

func _stamp(x: int, y: int) -> void:
	for yy in range(y, y + _scale):
		for xx in range(x, x + _scale):
			_paint(xx, yy)

func _paint(x: int, y: int) -> void:
	if x < 0 or y < 0 or x >= _hw or y >= _hh:
		return
	var lx = x / _scale
	var ly = y / _scale
	var key = ly * _w + lx
	if _allow_for[key] != _id:
		_allow_for[key] = _id
		var ok = 0
		for ny in range(maxi(ly - 1, 0), mini(ly + 2, _h)):
			var row = ny * _pitch + _x0
			for nx in range(maxi(lx - 1, 0), mini(lx + 2, _w)):
				if _line_id[row + nx] == _id:
					ok = 1
		_allow[key] = ok
	if _allow[key] == 0:
		return
	var o = y * _hw + x
	_state[o] = 2
	_rgb[o * 3] = _r
	_rgb[o * 3 + 1] = _g
	_rgb[o * 3 + 2] = _b
