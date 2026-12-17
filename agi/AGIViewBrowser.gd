class_name AGIViewBrowser
extends Control
## Shows one VIEW resource: every loop side by side, each animating through
## its cels in place. Cels are anchored at their bottom-left corner, as the
## interpreter places them, and drawn with AGI's 2:1 wide pixels.

const RendererScript = preload("res://AGIPictureRenderer.gd")
const TOP_MARGIN = 90.0 # room for the browser's buttons and label
const MARGIN = 16.0
const LABEL_H = 22.0

var fps := 6.0 # cels per second
var description := ""
var loop_count := 0
var replaced := false # some cels are drawn from a replacement sheet (hr_views)

var _loops: Array = [] # per loop: Array of {tex: ImageTexture, w, h}
var _boxes: Array = [] # per loop: Rect2 where the loop is drawn
var _scale := 1.0 # screen pixels per AGI pixel row
var _px_w := 2.0 # width of a game pixel per unit of height (res.pixel_aspect)
var _time := 0.0

func _init() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	set_anchors_preset(Control.PRESET_FULL_RECT)
	resized.connect(_layout)

## Load view nr from res. Returns false if it can't be read. With replacements,
## cels that have one in hr_views/view_<nr>.* are drawn from it (sprite_sheet()
## still gives the original cels).
func show_view(res: AGIResources, nr: int, enhanced_palette: bool, replacements := false) -> bool:
	_loops = []
	replaced = false
	description = ""
	loop_count = 0
	_px_w = res.pixel_aspect
	var view = res.get_view(nr)
	if view.is_empty():
		queue_redraw()
		return false
	description = view.get("description", "")
	var palette = RendererScript.AMIGA_PALETTE if enhanced_palette else RendererScript.AGI_PALETTE
	for li in range(view.loops.size()):
		var cels = []
		for ci in range(view.loops[li].size()):
			var cel = view.loops[li][ci]
			var img = _cel_image(cel, palette)
			var shown = img
			if replacements:
				var rep = res.get_view_cel_image(nr, li, ci)
				if not rep.is_empty():
					shown = rep.img
					replaced = true
			cels.append({"tex": ImageTexture.create_from_image(shown), "img": img, "w": cel.w, "h": cel.h})
		_loops.append(cels)
	loop_count = _loops.size()
	_time = 0.0
	_layout()
	return true

## The cel at its own size; the transparent color becomes alpha 0
static func _cel_image(cel: Dictionary, palette: Array) -> Image:
	var w = maxi(1, cel.w)
	var h = maxi(1, cel.h)
	var img = Image.create(w, h, false, Image.FORMAT_RGBA8)
	var pix: PackedByteArray = cel.pix
	for y in range(cel.h):
		for x in range(cel.w):
			var i = y * cel.w + x
			if i >= pix.size():
				break
			var c = pix[i]
			if c != cel.key:
				img.set_pixel(x, y, palette[c & 15])
	return img

## Size of the largest cel of each loop, in AGI pixels
func _loop_size(cels: Array) -> Vector2:
	var s = Vector2(1, 1)
	for c in cels:
		s.x = maxf(s.x, c.w)
		s.y = maxf(s.y, c.h)
	return s

## Pick the largest scale at which all loops fit, laid out in rows
func _layout() -> void:
	_boxes = []
	if _loops.is_empty():
		queue_redraw()
		return
	var area = Vector2(size.x - 2 * MARGIN, size.y - TOP_MARGIN - MARGIN)
	_scale = 1.0
	for s in range(16, 0, -1):
		if _flow(float(s), area):
			_scale = s
			break
	_flow(_scale, area)
	queue_redraw()

## Lay the loops out left to right at scale s; true if they fit in area
func _flow(s: float, area: Vector2) -> bool:
	_boxes = []
	var x = 0.0
	var y = 0.0
	var row_h = 0.0
	for cels in _loops:
		var box = _loop_size(cels) * Vector2(_px_w * s, s) # AGI pixels are 2:1 wide, SCI 1:1
		var w = maxf(box.x, 70.0)
		if x > 0.0 and x + w > area.x:
			x = 0.0
			y += row_h + LABEL_H + MARGIN
			row_h = 0.0
		_boxes.append(Rect2(Vector2(MARGIN + x, TOP_MARGIN + y), Vector2(w, box.y)))
		x += w + MARGIN
		row_h = maxf(row_h, box.y)
	return y + row_h + LABEL_H <= area.y

func _process(delta: float) -> void:
	if _loops.is_empty() or not is_visible_in_tree():
		return
	var before = int(_time * fps)
	_time += delta
	if int(_time * fps) != before:
		queue_redraw()

func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), Color(0.16, 0.16, 0.18))
	var font = get_theme_default_font()
	var frame = int(_time * fps)
	for i in range(mini(_loops.size(), _boxes.size())):
		var cels: Array = _loops[i]
		var box: Rect2 = _boxes[i]
		draw_rect(box, Color(0.22, 0.22, 0.25))
		var label = "Loop %d" % i
		if not cels.is_empty():
			var n = frame % cels.size()
			var cel = cels[n]
			var cel_size = Vector2(cel.w * _px_w * _scale, cel.h * _scale)
			# Bottom-left anchor, like the interpreter places cels
			var pos = Vector2(box.position.x, box.end.y - cel_size.y)
			draw_texture_rect(cel.tex, Rect2(pos, cel_size), false)
			label += "  cel %d / %d" % [n + 1, cels.size()]
		draw_string(font, Vector2(box.position.x, box.end.y + LABEL_H - 6), label,
			HORIZONTAL_ALIGNMENT_LEFT, -1, 14, Color(0.85, 0.85, 0.85))

## All cels of the view as one image at the original pixel size: one row per
## loop, one column per cel. Every cell is the size of the view's largest cel,
## with the cel at its bottom-left corner (how the interpreter places it).
## The transparent color is alpha 0. Returns null when no view is shown.
func sprite_sheet() -> Image:
	if _loops.is_empty():
		return null
	var cell = Vector2i(1, 1)
	var cols = 1
	for cels in _loops:
		cols = maxi(cols, cels.size())
		for c in cels:
			cell.x = maxi(cell.x, c.w)
			cell.y = maxi(cell.y, c.h)
	var sheet = Image.create(cell.x * cols, cell.y * _loops.size(), false, Image.FORMAT_RGBA8)
	sheet.fill(Color(0, 0, 0, 0))
	for row in range(_loops.size()):
		var cels: Array = _loops[row]
		for col in range(cels.size()):
			var img: Image = cels[col].img
			var pos = Vector2i(col * cell.x, row * cell.y + cell.y - img.get_height())
			sheet.blit_rect(img, Rect2i(Vector2i.ZERO, img.get_size()), pos)
	return sheet
