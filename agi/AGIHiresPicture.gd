class_name AGIHiresPicture
extends AGIPictureDecoder
## High-resolution AGI picture renderer. It runs the exact decoder, so vis_buf
## and pri_buf stay pixel-exact for game logic, and at the same time draws the
## visual screen `scale` times larger into hi_buf (palette indices, cleared to
## white 15) with smoothed lines:
## - lines: the polyline through the command's points, with Catmull-Rom curves
##   added between them, stamped with a square pen of LINE_WIDTH pixels
## - plots/brushes: the exact low-res brush, each pixel as a scale x scale block
## - fills: a flood fill over hi-res white, run only when the exact fill really
##   happens, and only into pixels whose low-res pixel got the same color (or is
##   a line pixel, where the smoothed line may have moved). This keeps a gap in a
##   smoothed line from leaking into a region it doesn't belong to.
## Hi-res pixels left white whose low-res pixel isn't white take the low-res
## color at the end (_patch_gaps).

## Pen width in hi-res pixels, per scale. Thicker seals fill regions more reliably
## but looks heavier.
const LINE_WIDTH = {2: 2, 3: 3, 4: 3}

var scale := 2
var hi_buf: PackedByteArray
var hi_w := 0
var hi_h := 0

var _line_w := 2
var _hi_blocks := false # _c_put also paints the hi-res block (brush plots)
var _collecting := false # a line command is running: record its points
var _pending_first := false # the next _c_put is the line command's start point
var _poly: Array[Vector2i] = []
var _col_of := PackedInt32Array() # hi-res x -> low-res x
var _row_of := PackedInt32Array() # hi-res y -> low-res row offset (y * WIDTH)

## Render picture data. vis/pri/hi are drawn into in place; with clear they are
## reset first (draw.pic), without it the picture is drawn over them (overlay.pic).
## hi must be (WIDTH * scale) x (HEIGHT * scale); it's resized (and cleared) if not.
func render(data: PackedByteArray, vis: PackedByteArray, pri: PackedByteArray, hi: PackedByteArray, clear: bool = true) -> void:
	hi_w = WIDTH * scale
	hi_h = HEIGHT * scale
	hi_buf = hi
	if hi_buf.size() != hi_w * hi_h:
		hi_buf.resize(hi_w * hi_h)
		hi_buf.fill(15)
	elif clear:
		hi_buf.fill(15)
	# The fill gate needs to know which low-res pixels are lines
	if pixel_mask.size() < WIDTH * HEIGHT:
		pixel_mask.resize(WIDTH * HEIGHT)
		pixel_mask.fill(MASK_BG)
	_line_w = LINE_WIDTH.get(scale, scale + 1)
	_col_of.resize(hi_w)
	for x in range(hi_w):
		_col_of[x] = x / scale
	_row_of.resize(hi_h)
	for y in range(hi_h):
		_row_of[y] = (y / scale) * WIDTH
	var before = PackedByteArray() if clear else vis.duplicate()
	decode(data, vis, pri, clear)
	_patch_gaps()
	if not clear:
		_patch_overlay(before)

# --- Hooks into the exact decoder ----------------------------------------------------

func _c_put(x: int, y: int):
	super._c_put(x, y)
	if _pending_first:
		_pending_first = false
		_poly.append(Vector2i(clampi(x, 0, WIDTH - 1), clampi(y, 0, HEIGHT - 1)))
	elif _hi_blocks and _c_scr_on and x >= 0 and x < WIDTH and y >= 0 and y < HEIGHT:
		var base = y * scale * hi_w + x * scale
		for dy in range(scale):
			var row = base + dy * hi_w
			for dx in range(scale):
				hi_buf[row + dx] = _c_scr_color

func _c_line(x1: int, y1: int, x2: int, y2: int):
	super._c_line(x1, y1, x2, y2)
	if _collecting:
		_poly.append(Vector2i(clampi(x2, 0, WIDTH - 1), clampi(y2, 0, HEIGHT - 1)))

func _c_corner(y_first: bool):
	_begin_poly()
	super._c_corner(y_first)
	_end_poly()

func _c_line_absolute():
	_begin_poly()
	super._c_line_absolute()
	_end_poly()

func _c_line_short():
	_begin_poly()
	super._c_line_short()
	_end_poly()

func _c_plot_brush():
	_hi_blocks = true
	super._c_plot_brush()
	_hi_blocks = false

func _c_fill(x: int, y: int):
	# Decide before the exact fill colors the seed pixel
	var hires = _c_scr_on and _c_scr_color != 15 and _c_fill_check(x, y)
	super._c_fill(x, y)
	if hires:
		_hi_fill(x, y, _c_scr_color)

# --- Lines ----------------------------------------------------------------------------

func _begin_poly():
	_poly.clear()
	_collecting = true
	_pending_first = true

func _end_poly():
	_collecting = false
	_pending_first = false
	if _c_scr_on and not _poly.is_empty():
		_hi_polyline(_poly, _c_scr_color)

## A vertex turning more than this is a corner (cosine of the angle)
const CORNER_COS = 0.766 # 40 degrees
## Next to a long straight segment, a smaller turn already makes a corner
const LONG_SEGMENT = 8.0 # low-res pixels
const LONG_CORNER_COS = 0.94 # 20 degrees

func _hi_polyline(points: Array[Vector2i], color: int) -> void:
	if points.size() == 1:
		_hi_segment(_to_pen(Vector2(points[0])), _to_pen(Vector2(points[0])), color)
		return
	# Split at corners so curves only round off runs of short, gently turning
	# segments (drawn curves) and keep straight edges and their corners sharp
	var segment: Array[Vector2i] = [points[0]]
	for i in range(1, points.size() - 1):
		segment.append(points[i])
		var v1 = Vector2(points[i] - points[i - 1])
		var v2 = Vector2(points[i + 1] - points[i])
		if v1.length_squared() == 0 or v2.length_squared() == 0:
			continue
		var c = v1.normalized().dot(v2.normalized())
		var long_edge = maxf(v1.length(), v2.length()) >= LONG_SEGMENT
		if c < CORNER_COS or (long_edge and c < LONG_CORNER_COS):
			_hi_smooth(segment, color)
			segment = [points[i]]
	segment.append(points.back())
	_hi_smooth(segment, color)

func _hi_smooth(points: Array[Vector2i], color: int) -> void:
	# Drop repeated points; the curve needs distinct neighbours
	var pts: Array[Vector2] = []
	for p in points:
		var v = Vector2(p)
		if pts.is_empty() or pts.back() != v:
			pts.append(v)
	if pts.size() == 1:
		_hi_segment(_to_pen(pts[0]), _to_pen(pts[0]), color)
		return
	# Straight lines between the points keep the outline closed...
	for i in range(pts.size() - 1):
		_hi_segment(_to_pen(pts[i]), _to_pen(pts[i + 1]), color)
	if pts.size() < 3:
		return
	# ...and a centripetal Catmull-Rom curve through them rounds it off (it
	# doesn't overshoot or loop where long and short segments meet). The ends get
	# mirrored phantom points, so the first and last segments stay nearly straight.
	var ext: Array[Vector2] = [2.0 * pts[0] - pts[1]]
	ext.append_array(pts)
	ext.append(2.0 * pts.back() - pts[pts.size() - 2])
	for i in range(1, ext.size() - 2):
		var p0 = ext[i - 1]
		var p1 = ext[i]
		var p2 = ext[i + 1]
		var p3 = ext[i + 2]
		var t1 = sqrt(maxf(p0.distance_to(p1), 0.001))
		var t2 = t1 + sqrt(maxf(p1.distance_to(p2), 0.001))
		var t3 = t2 + sqrt(maxf(p2.distance_to(p3), 0.001))
		var steps = maxi(4, int((p2 - p1).length() * scale * 2))
		var last = _to_pen(p1)
		for j in range(1, steps + 1):
			var t = lerpf(t1, t2, float(j) / steps)
			var a1 = p0.lerp(p1, t / t1)
			var a2 = p1.lerp(p2, (t - t1) / (t2 - t1))
			var a3 = p2.lerp(p3, (t - t2) / (t3 - t2))
			var b1 = a1.lerp(a2, t / t2)
			var b2 = a2.lerp(a3, (t - t1) / (t3 - t1))
			var cur = _to_pen(b1.lerp(b2, (t - t1) / (t2 - t1)))
			if cur != last:
				_hi_segment(last, cur, color)
				last = cur

## Top-left corner of the pen square that is centered on low-res point p
func _to_pen(p: Vector2) -> Vector2i:
	var off = (scale - _line_w) / 2.0
	return Vector2i(floori(p.x * scale + off + 0.5), floori(p.y * scale + off + 0.5))

func _hi_segment(a: Vector2i, b: Vector2i, color: int) -> void:
	var x0 = a.x
	var y0 = a.y
	var dx = absi(b.x - x0)
	var dy = absi(b.y - y0)
	var sx = 1 if x0 < b.x else -1
	var sy = 1 if y0 < b.y else -1
	var err = dx - dy
	var w = _line_w
	while true:
		# Stamp the pen square, clipped to the picture
		for yy in range(maxi(y0, 0), mini(y0 + w, hi_h)):
			var row = yy * hi_w
			for xx in range(maxi(x0, 0), mini(x0 + w, hi_w)):
				hi_buf[row + xx] = color
		if x0 == b.x and y0 == b.y:
			break
		var e2 = 2 * err
		if e2 > -dy:
			err -= dy
			x0 += sx
		if e2 < dx:
			err += dx
			y0 += sy

# --- Fill -----------------------------------------------------------------------------

## Can the hi-res fill of `color` spread into hi-res pixel (x, y)?
func _hi_ok(x: int, y: int, color: int) -> bool:
	if hi_buf[y * hi_w + x] != 15:
		return false
	var ci = _row_of[y] + _col_of[x]
	var v = vis_buf[ci]
	return v == color or (v != 15 and pixel_mask[ci] == MASK_LINE)

func _hi_fill(x: int, y: int, color: int) -> void:
	var w = hi_w
	var h = hi_h
	# Seed: the free pixel nearest the low-res pixel's center, first inside its
	# block, then in a 1px ring around it (when a hi-res line covers the block)
	var seed = -1
	var best = 1 << 30
	var cx2 = x * scale * 2 + scale
	var cy2 = y * scale * 2 + scale
	for r in range(2):
		for hy in range(maxi(0, y * scale - r), mini(h, y * scale + scale + r)):
			for hx in range(maxi(0, x * scale - r), mini(w, x * scale + scale + r)):
				if not _hi_ok(hx, hy, color):
					continue
				var ddx = hx * 2 + 1 - cx2
				var ddy = hy * 2 + 1 - cy2
				var d = ddx * ddx + ddy * ddy
				if d < best:
					best = d
					seed = hy * w + hx
		if seed >= 0:
			break
	if seed < 0:
		return

	# _hi_ok() inlined: hi-res white, and its low-res pixel got the fill's color
	# or is a line pixel that isn't white
	var stack := PackedInt32Array([seed])
	while not stack.is_empty():
		var p = stack[stack.size() - 1]
		stack.resize(stack.size() - 1)
		var py = p / w
		var px = p - py * w
		var row = py * w
		var lrow = _row_of[py]
		var ci: int
		var v: int
		if hi_buf[p] != 15:
			continue
		ci = lrow + _col_of[px]
		v = vis_buf[ci]
		if v != color and (v == 15 or pixel_mask[ci] != MASK_LINE):
			continue
		var lx = px
		while lx > 0 and hi_buf[row + lx - 1] == 15:
			ci = lrow + _col_of[lx - 1]
			v = vis_buf[ci]
			if v != color and (v == 15 or pixel_mask[ci] != MASK_LINE):
				break
			lx -= 1
		var rx = px
		while rx < w - 1 and hi_buf[row + rx + 1] == 15:
			ci = lrow + _col_of[rx + 1]
			v = vis_buf[ci]
			if v != color and (v == 15 or pixel_mask[ci] != MASK_LINE):
				break
			rx += 1
		for i in range(lx, rx + 1):
			hi_buf[row + i] = color
		for k in 2:
			var ny = py - 1 + k * 2
			if ny < 0 or ny >= h:
				continue
			var nrow = ny * w
			var nl = _row_of[ny]
			var in_span = false
			for i in range(lx, rx + 1):
				var ok = hi_buf[nrow + i] == 15
				if ok:
					ci = nl + _col_of[i]
					v = vis_buf[ci]
					ok = v == color or (v != 15 and pixel_mask[ci] == MASK_LINE)
				if ok:
					if not in_span:
						stack.push_back(nrow + i)
						in_span = true
				else:
					in_span = false

## After an overlay: where it changed a low-res pixel, hi-res pixels still showing
## the old color take the new one. Hi-res fills only spread over white, so an
## overlay drawn over a finished picture (KQ1's beanstalk) would otherwise keep
## only its lines.
func _patch_overlay(before: PackedByteArray) -> void:
	if before.size() != vis_buf.size():
		return
	for y in range(HEIGHT):
		for x in range(WIDTH):
			var i = y * WIDTH + x
			var old = before[i]
			var v = vis_buf[i]
			if v == old:
				continue
			var base = y * scale * hi_w + x * scale
			for dy in range(scale):
				var row = base + dy * hi_w
				for dx in range(scale):
					if hi_buf[row + dx] == old:
						hi_buf[row + dx] = v

## Any hi-res pixel still white whose low-res pixel isn't white takes the low-res
## color: regions the hi-res fill couldn't reach, or smoothed lines missed.
func _patch_gaps() -> void:
	for y in range(HEIGHT):
		for x in range(WIDTH):
			var v = vis_buf[y * WIDTH + x]
			if v == 15:
				continue
			var base = y * scale * hi_w + x * scale
			for dy in range(scale):
				var row = base + dy * hi_w
				for dx in range(scale):
					if hi_buf[row + dx] == 15:
						hi_buf[row + dx] = v
