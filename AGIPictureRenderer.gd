extends Sprite2D

var drawing_commands = PackedByteArray()
var image: Image
var scaler: int = 1
var force_low_resolution: bool = false
var auto_scaling: bool = false
var smooth_curves: bool = true

var use_enhanced_palette: bool = false # New variable for enhanced colors
## Replacement image for the picture (hr_views, set by Main) or null. It is
## drawn over the 160x168 picture area; priority stays from the picture data.
var replacement_image: Image = null
## Image pixels per AGI pixel as shown: scaler, or more for a replacement image
var display_scaler := 1
## What to show: MASK_PICTURE, MASK_PRIORITY (AGI: with control lines 0-3) or
## MASK_CONTROL (SCI's control screen; AGI: only the control lines)
enum { MASK_PICTURE, MASK_PRIORITY, MASK_CONTROL }
var mask_mode := MASK_PICTURE
## "agi", or "sci" for SCI0 pictures (sci/SCIPicture.gd), set by Main
var engine := "agi"
## SCI: show dithered two-color pixels as one mixed color (set by Main)
var sci_mixed_colors := false

# AGI original palette
const AGI_PALETTE = [
	Color.BLACK,           # 0
	Color(0, 0, 0.66),     # 1 - blue
	Color(0, 0.66, 0),     # 2 - green
	Color(0, 0.66, 0.66),  # 3 - cyan
	Color(0.66, 0, 0),     # 4 - red
	Color(0.66, 0, 0.66),  # 5 - magenta
	Color(0.66, 0.33, 0),  # 6 - brown/orange
	Color(0.66, 0.66, 0.66), # 7 - light gray
	Color(0.33, 0.33, 0.33), # 8 - dark gray
	Color(0.33, 0.33, 1),  # 9 - light blue
	Color(0.33, 1, 0.33),  # 10 - light green
	Color(0.33, 1, 1),     # 11 - light cyan
	Color(1, 0.33, 0.33),  # 12 - light red
	Color(1, 0.33, 1),     # 13 - light magenta
	Color(1, 1, 0.33),     # 14 - yellow
	Color.WHITE            # 15
]

# Enhanced Amiga-like palette (more vibrant)
const AMIGA_PALETTE = [
	Color.BLACK, Color(0.0, 0.0, 0.8), Color(0.0, 0.8, 0.0), Color(0.0, 0.8, 0.8),
	Color(0.8, 0.0, 0.0), Color(0.8, 0.0, 0.8), Color(0.8, 0.4, 0.0), Color(0.8, 0.8, 0.8),
	Color(0.4, 0.4, 0.4), Color(0.4, 0.4, 1.0), Color(0.4, 1.0, 0.4), Color(0.4, 1.0, 1.0),
	Color(1.0, 0.4, 0.4), Color(1.0, 0.4, 1.0), Color(1.0, 1.0, 0.4), Color.WHITE
]

# --- Refactored Code ---

const WIDTH = 160
const HEIGHT = 200 # Actually 168 in AGI, but many resources use more. 200 is safer.
const AGI_HEIGHT = 168
var current_render_id = 0
var pixel_mask = PackedByteArray()
const MASK_BG = 0
const MASK_LINE = 1
const MASK_FILL = 2

# Priority screen as an image (debug view)
var priority_image: Image
# Control screen as an image (SCI's control screen, or AGI's control lines)
var control_image: Image

# Mouse selection for fill/edge debugging
var click_log: Array[Dictionary] = []
var enable_click_logging: bool = false
var max_log_entries: int = 100
var highlight_invisible_lines: bool = false  # Debug mode to show invisible lines
var invisible_line_highlight_color: Color = Color.RED  # Mark invisible lines as red
# --- Refactored Code ---

func set_data(data: PackedByteArray):
	print("[Renderer] set_data() called with %d bytes" % data.size())
	if data.size() == 0:
		printerr("[Renderer] ERROR: Empty data!")
		return
	drawing_commands = data
	current_render_id += 1
	print("[Renderer] Calling render_image()...")
	await render_image(current_render_id)
	print("[Renderer] render_image() completed successfully")

func render_image(render_id: int):
	var start_time = Time.get_ticks_msec()
	
	# Calculate scaler based on the viewport size to render at higher resolution
	var window_size = get_viewport().get_visible_rect().size
	var target_scaler = 1
	
	if force_low_resolution:
		target_scaler = 1
	elif auto_scaling:
		target_scaler = max(1, int(max(window_size.x / WIDTH, window_size.y / HEIGHT)))
	else:
		target_scaler = scaler
	
	# Decision: Do we need a native high-res render?
	# If smoothing is enabled and we are upscaling, render natively in high-res.
	# This ensures fills match the smooth curves.
	if engine == "sci":
		# SCI0: exact decode, nearest-neighbour upscale (no smoothing yet)
		if not _render_sci(render_id, target_scaler):
			return
	elif smooth_curves and target_scaler > 1:
		# High-resolution render with smoothed lines (agi/AGIHiresPicture.gd). It
		# also produces the exact low-res buffers, used for priority and debugging.
		scaler = target_scaler
		pixel_mask.resize(WIDTH * HEIGHT)
		var hires = AGIHiresPicture.new()
		hires.scale = scaler
		hires.pixel_mask = pixel_mask
		hires.render(drawing_commands, AGIPictureDecoder.new_visual_buffer(), AGIPictureDecoder.new_priority_buffer(), PackedByteArray())
		vis_buf = hires.vis_buf
		pri_buf = hires.pri_buf
		pixel_mask = hires.pixel_mask
		image = _buffer_to_image(hires.hi_buf, get_agi_color(0), false, scaler)
		priority_image = _buffer_to_image(pri_buf, AGI_PALETTE[0], true)
		priority_image.resize(WIDTH * scaler, HEIGHT * scaler, Image.INTERPOLATE_NEAREST)
	else:
		# Low Resolution / Classic Render: pixel-exact AGI interpreter behaviour
		scaler = 1
		if not _render_classic(render_id):
			return # Aborted, a newer render is on its way
		var low_res_image = _buffer_to_image(vis_buf, get_agi_color(0))
		priority_image = _buffer_to_image(pri_buf, AGI_PALETTE[0], true)
		image = low_res_image

		# Upscale if needed (Classic Mode)
		if target_scaler > 1:
			image = low_res_image.duplicate()
			priority_image = priority_image.duplicate()
			image.resize(WIDTH * target_scaler, HEIGHT * target_scaler, Image.INTERPOLATE_NEAREST)
			priority_image.resize(WIDTH * target_scaler, HEIGHT * target_scaler, Image.INTERPOLATE_NEAREST)
			scaler = target_scaler
	if engine != "sci":
		control_image = _agi_control_image(scaler)
	
	display_scaler = scaler
	if replacement_image != null:
		var pw = pic_size().x
		display_scaler = clampi(ceili(replacement_image.get_width() / float(pw)), scaler, 8)
		if display_scaler != scaler:
			image = image.duplicate()
			image.resize(base_size().x * display_scaler, base_size().y * display_scaler, Image.INTERPOLATE_NEAREST)
		var rep = replacement_image.duplicate()
		rep.resize(pw * display_scaler, pic_size().y * display_scaler, Image.INTERPOLATE_LANCZOS)
		if image.get_format() != rep.get_format():
			rep.convert(image.get_format())
		image.blit_rect(rep, Rect2i(Vector2i.ZERO, rep.get_size()), Vector2i.ZERO)

	# The image is complete. Create texture from it (or from the priority screen).
	texture = ImageTexture.create_from_image(_shown_image())

	# Set texture filtering to nearest to keep pixels sharp when scaled up.
	self.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST

	# To scale correctly, we calculate the scale relative to the BASE resolution.
	# This is for the Sprite2D node itself, not the internal image scaling.
	var base = Vector2(base_size())
	var scale_x = window_size.x / base.x
	var scale_y = window_size.y / base.y

	# Fill the window by scaling independently on X and Y axes.
	scale = Vector2(scale_x / display_scaler, scale_y / display_scaler)
	
	position = Vector2.ZERO
	centered = false # Position is relative to top-left.
	
	var elapsed = Time.get_ticks_msec() - start_time
	print("[render] Done in %dms" % elapsed)

## The image to show, by mask_mode: the picture, the priority screen or the
## control screen, at the picture's size
func _shown_image() -> Image:
	var pri = priority_image if mask_mode == MASK_PRIORITY else control_image
	if mask_mode == MASK_PICTURE or pri == null:
		return image
	if pri.get_size() != image.get_size():
		pri = pri.duplicate()
		pri.resize(image.get_width(), image.get_height(), Image.INTERPOLATE_NEAREST)
	return pri

## Switch between the picture and its masks without decoding again
func set_mask(mode: int) -> void:
	mask_mode = mode
	if image != null:
		texture = ImageTexture.create_from_image(_shown_image())

## Picture size in game pixels, and the area it is shown in (the window is
## filled with the base area; the picture is at its top)
func pic_size() -> Vector2i:
	return Vector2i(SCIPicture.SCREEN_W, SCIPicture.PIC_H) if engine == "sci" else Vector2i(WIDTH, AGI_HEIGHT)

func base_size() -> Vector2i:
	return Vector2i(SCIPicture.SCREEN_W, SCIPicture.SCREEN_H) if engine == "sci" else Vector2i(WIDTH, HEIGHT)

## SCI0 picture: visual, priority and control screens as images at s times the
## 320x200 base area (the picture in the top 190 rows)
func _render_sci(render_id: int, s: int) -> bool:
	var pic = SCIPicture.new()
	pic.decode(drawing_commands)
	if render_id != current_render_id:
		return false
	var w = SCIPicture.SCREEN_W
	var rows = SCIPicture.PIC_H
	var total = SCIPicture.SCREEN_H
	var buf: PackedByteArray = pic.raw
	scaler = s
	if s > 1 and smooth_curves:
		# Smooth the lines on the undithered color bytes (stored in the red channel),
		# so dithering or mixing comes last and keeps its low-res pattern
		var rgb := PackedByteArray()
		rgb.resize(w * rows * 3)
		for i in buf.size():
			rgb[i * 3] = buf[i]
		var low = Image.create_from_data(w, rows, false, Image.FORMAT_RGB8, rgb)
		var hi = ADLUpscale.render(low, pic.line_id, w, 0, pic.polylines, s)
		if render_id != current_render_id:
			return false
		var hrgb = hi.get_data()
		buf = PackedByteArray()
		buf.resize(hrgb.size() / 3)
		for i in buf.size():
			buf[i] = hrgb[i * 3]
		image = _sci_image(buf, w * s, rows * s, total * s, s)
	else:
		image = _sci_image(buf, w, rows, total, 1)
		if s > 1:
			image.resize(w * s, total * s, Image.INTERPOLATE_NEAREST)
	priority_image = _indices_to_image(pic.pri, w, rows, total, true)
	control_image = _indices_to_image(pic.ctl, w, rows, total, true)
	if s > 1:
		for img in [priority_image, control_image]:
			img.resize(w * s, total * s, Image.INTERPOLATE_NEAREST)
	return true

## SCI visual screen from undithered color bytes (w x rows, `block` image pixels
## per picture pixel), as a w x total RGBA image with black rows below. Two-color
## pixels are dithered in a checkerboard of picture pixels, or with
## sci_mixed_colors shown as the average of their two colors.
func _sci_image(buf: PackedByteArray, w: int, rows: int, total: int, block: int) -> Image:
	var pal := []
	for i in 16:
		pal.append(get_agi_color(i))
	# lut[0]: the even checkerboard color, lut[1]: the odd one, per color byte
	var luts = [PackedByteArray(), PackedByteArray()]
	for c in 256:
		var c1: Color = pal[SCIPicture.color1(c)]
		var c2: Color = pal[SCIPicture.color2(c)]
		if sci_mixed_colors:
			# Mix in linear light, so the average looks as bright as the dither
			var m = (c1.srgb_to_linear() + c2.srgb_to_linear()) / 2.0
			c1 = m.linear_to_srgb()
			c2 = c1
		luts[0].append_array(PackedByteArray([c1.r8, c1.g8, c1.b8, 255]))
		luts[1].append_array(PackedByteArray([c2.r8, c2.g8, c2.b8, 255]))
	var rgba := PackedByteArray()
	rgba.resize(w * total * 4)
	var even: PackedByteArray = luts[0]
	var odd: PackedByteArray = luts[1]
	for y in rows:
		var py = y / block
		var row = y * w
		for x in w:
			var o = buf[row + x] * 4
			var lut = odd if ((x / block) ^ py) & 1 else even
			var p = (row + x) * 4
			rgba[p] = lut[o]
			rgba[p + 1] = lut[o + 1]
			rgba[p + 2] = lut[o + 2]
			rgba[p + 3] = 255
	for p in range(w * rows * 4 + 3, rgba.size(), 4):
		rgba[p] = 255
	return Image.create_from_data(w, total, false, Image.FORMAT_RGBA8, rgba)

## An index buffer (w x rows) as a w x total RGBA image, rows below in black
func _indices_to_image(buf: PackedByteArray, w: int, rows: int, total: int, original_palette: bool) -> Image:
	var lut := PackedByteArray()
	for i in range(16):
		var col: Color = AGI_PALETTE[i] if original_palette else get_agi_color(i)
		lut.append_array(PackedByteArray([col.r8, col.g8, col.b8, 255]))
	var rgba := PackedByteArray()
	rgba.resize(w * total * 4)
	for y in range(total):
		for x in range(w):
			var p = (y * w + x) * 4
			if y < rows:
				var o = (buf[y * w + x] & 15) * 4
				rgba[p] = lut[o]; rgba[p + 1] = lut[o + 1]; rgba[p + 2] = lut[o + 2]
			rgba[p + 3] = 255
	return Image.create_from_data(w, total, false, Image.FORMAT_RGBA8, rgba)

## AGI's control lines (priority 0-3) alone, the rest black, at s times 160x200
func _agi_control_image(s: int) -> Image:
	var buf := PackedByteArray()
	buf.resize(pri_buf.size())
	for i in pri_buf.size():
		buf[i] = pri_buf[i] if pri_buf[i] < 4 else 0
	var img = _indices_to_image(buf, WIDTH, AGI_HEIGHT, HEIGHT, true)
	if s > 1:
		img.resize(WIDTH * s, HEIGHT * s, Image.INTERPOLATE_NEAREST)
	return img

func get_agi_color(index: int) -> Color:
	var palette_to_use = AGI_PALETTE
	if use_enhanced_palette:
		palette_to_use = AMIGA_PALETTE

	if index >= 0 and index < palette_to_use.size():
		return palette_to_use[index]
	return Color.BLACK

# --- Classic (pixel-exact) AGI picture rendering ---
# The interpreter itself lives in agi/AGIPictureDecoder.gd (shared with the game).

var vis_buf := PackedByteArray() # 160x168 visual color indices
var pri_buf := PackedByteArray() # 160x168 priority color indices
var _decoder := AGIPictureDecoder.new()

func _render_classic(render_id: int) -> bool:
	if render_id != current_render_id:
		return false
	pixel_mask.resize(WIDTH * HEIGHT)
	_decoder.pixel_mask = pixel_mask
	_decoder.decode(drawing_commands, AGIPictureDecoder.new_visual_buffer(), AGIPictureDecoder.new_priority_buffer())
	vis_buf = _decoder.vis_buf
	pri_buf = _decoder.pri_buf
	pixel_mask = _decoder.pixel_mask
	return true

func _buffer_to_image(buf: PackedByteArray, below_color: Color, original_palette: bool = false, s: int = 1) -> Image:
	# Convert a (160*s)x(168*s) index buffer to a (160*s)x(200*s) RGBA image
	# (rows below the picture = below_color)
	var lut := PackedByteArray()
	for i in range(256):
		var col: Color
		if original_palette:
			col = AGI_PALETTE[i] if i < AGI_PALETTE.size() else Color.BLACK
		else:
			col = get_agi_color(i)
		lut.append(col.r8)
		lut.append(col.g8)
		lut.append(col.b8)
		lut.append(255)
	var rgba := PackedByteArray()
	var w = WIDTH * s
	var h = HEIGHT * s
	rgba.resize(w * h * 4)
	for i in range(buf.size()):
		var o = buf[i] * 4
		var p = i * 4
		rgba[p] = lut[o]
		rgba[p + 1] = lut[o + 1]
		rgba[p + 2] = lut[o + 2]
		rgba[p + 3] = 255
	for i in range(buf.size(), w * h):
		var p = i * 4
		rgba[p] = below_color.r8
		rgba[p + 1] = below_color.g8
		rgba[p + 2] = below_color.b8
		rgba[p + 3] = 255
	return Image.create_from_data(w, h, false, Image.FORMAT_RGBA8, rgba)

# --- Mouse Selection and Logging ---

func _input(event: InputEvent):
	if event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
		if enable_click_logging and image != null:
			handle_click(get_local_mouse_position())

func handle_click(local_pos: Vector2):
	"""Convert screen coordinates to image coordinates and log the clicked area"""
	if not image:
		return
	
	# Convert local position to image coordinates
	var img_x = int(local_pos.x / scale.x)
	var img_y = int(local_pos.y / scale.y)
	
	# Clamp to image bounds
	var img_w = image.get_width()
	var img_h = image.get_height()
	
	if img_x < 0 or img_x >= img_w or img_y < 0 or img_y >= img_h:
		return
	
	# Get pixel color at this location
	var pixel_color = image.get_pixel(img_x, img_y)
	
	# Get priority color if available
	var priority_color = Color.BLACK
	if priority_image:
		priority_color = priority_image.get_pixel(img_x, img_y)
	
	# Determine pixel type
	var pixel_type = "UNKNOWN"
	if engine == "agi" and scaler == 1 and img_x < WIDTH and img_y < HEIGHT:
		var mask_val = pixel_mask[img_y * WIDTH + img_x] if img_y * WIDTH + img_x < pixel_mask.size() else MASK_BG
		match mask_val:
			MASK_BG: pixel_type = "BACKGROUND"
			MASK_LINE: pixel_type = "LINE"
			MASK_FILL: pixel_type = "FILL"
	elif pixel_color.r < 0.05 and pixel_color.g < 0.05 and pixel_color.b < 0.05:
		pixel_type = "BACKGROUND"
	else:
		pixel_type = "FILLED"
	
	# Create log entry
	var entry = {
		"screen_pos": get_global_mouse_position(),
		"image_pos": Vector2i(img_x, img_y),
		"visual_color": pixel_color.to_html(),
		"priority_color": priority_color.to_html(),
		"pixel_type": pixel_type,
		"scaler": scaler,
		"timestamp": Time.get_ticks_msec()
	}
	
	# Add to log
	click_log.append(entry)
	if click_log.size() > max_log_entries:
		click_log.pop_front()
	
	# Print to console for debugging
	print_click_info(entry)

func print_click_info(entry: Dictionary):
	"""Print click information to console"""
	var separator = "============================================================"
	print(separator)
	print("[CLICK LOG] Position: (%d, %d) | Type: %s | Scaler: %d" % [
		entry["image_pos"].x, entry["image_pos"].y, entry["pixel_type"], entry["scaler"]
	])
	print("  Visual Color: %s" % entry["visual_color"])
	if entry["priority_color"] != "000000":
		print("  Priority Color: %s" % entry["priority_color"])
	print("  Screen Pos: (%.1f, %.1f)" % [entry["screen_pos"].x, entry["screen_pos"].y])
	print(separator)
	
	# Detailed analysis for low resolution
	if entry["scaler"] == 1:
		analyze_pixel_region(entry["image_pos"].x, entry["image_pos"].y)

func get_click_log() -> Array[Dictionary]:
	"""Return the click log for analysis"""
	return click_log

func clear_click_log():
	"""Clear the click log"""
	click_log.clear()
	print("[Click Log] Cleared")

func export_click_log() -> String:
	"""Export click log as JSON-like string"""
	var output = "[\n"
	for i in range(click_log.size()):
		var entry = click_log[i]
		output += "  {\n"
		output += "    \"pos\": [%d, %d],\n" % [entry["image_pos"].x, entry["image_pos"].y]
		output += "    \"type\": \"%s\",\n" % entry["pixel_type"]
		output += "    \"visual\": \"%s\",\n" % entry["visual_color"]
		output += "    \"priority\": \"%s\",\n" % entry["priority_color"]
		output += "    \"scaler\": %d\n" % entry["scaler"]
		output += "  }" + ("," if i < click_log.size() - 1 else "")
		output += "\n"
	output += "]"
	return output

func highlight_invisible_lines_in_image():
	"""Debug function: Replace black lines with red to visualize invisible barriers"""
	if not image or scaler != 1:
		print("[Debug] Cannot highlight - invalid state or not low-res")
		return
	
	var invisible_count = 0
	var affected_pixels: Dictionary = {}
	
	for y in range(HEIGHT):
		for x in range(WIDTH):
			var idx = y * WIDTH + x
			if idx >= pixel_mask.size():
				continue
			
			if pixel_mask[idx] == MASK_LINE:
				var pixel_color = image.get_pixel(x, y)
				# Check if line is invisible (same as background or very dark)
				if pixel_color.r < 0.05 and pixel_color.g < 0.05 and pixel_color.b < 0.05:
					image.set_pixel(x, y, invisible_line_highlight_color)
					invisible_count += 1
					var row_key = y
					affected_pixels[row_key] = affected_pixels.get(row_key, 0) + 1
	
	print("[Debug] Highlighted %d invisible line pixels" % invisible_count)
	print("  Affected rows:")
	for row in affected_pixels:
		print("    Y=%d: %d pixels" % [row, affected_pixels[row]])
	
	# Update texture
	texture = ImageTexture.create_from_image(image)
	print("[Debug] Image updated - invisible lines now shown in RED")

func count_invisible_lines() -> Dictionary:
	"""Count black/invisible lines without modifying image"""
	var result = {
		"total_invisible": 0,
		"by_row": {},
		"by_column": {}
	}
	
	if not image or scaler != 1 or pixel_mask.is_empty():
		return result
	
	for y in range(HEIGHT):
		for x in range(WIDTH):
			var idx = y * WIDTH + x
			if idx >= pixel_mask.size():
				continue
			
			if pixel_mask[idx] == MASK_LINE:
				var pixel_color = image.get_pixel(x, y)
				if pixel_color.r < 0.05 and pixel_color.g < 0.05 and pixel_color.b < 0.05:
					result["total_invisible"] += 1
					result["by_row"][y] = result["by_row"].get(y, 0) + 1
					result["by_column"][x] = result["by_column"].get(x, 0) + 1
	
	return result

func analyze_pixel_region(x: int, y: int):
	"""Analyze the pixel region to debug fill issues"""
	if not image or pixel_mask.is_empty():
		return
	
	print("\n[PIXEL ANALYSIS] Region around (%d, %d):" % [x, y])
	
	# Check 5x5 region around clicked pixel
	var radius = 2
	var min_x = max(0, x - radius)
	var max_x = min(WIDTH - 1, x + radius)
	var min_y = max(0, y - radius)
	var max_y = min(HEIGHT - 1, y + radius)
	
	print("  Mask types (5x5 region):")
	for py in range(min_y, max_y + 1):
		var row = "    Y=%d: " % py
		for px in range(min_x, max_x + 1):
			var idx = py * WIDTH + px
			if idx >= pixel_mask.size():
				row += "X "
				continue
			
			var mask_type = pixel_mask[idx]
			match mask_type:
				MASK_BG: row += "B "
				MASK_LINE: row += "L "
				MASK_FILL: row += "F "
				_: row += "? "
		print(row)
	
	print("\n  Color values (5x5 region):")
	for py in range(min_y, max_y + 1):
		var row = "    Y=%d: " % py
		for px in range(min_x, max_x + 1):
			var color = image.get_pixel(px, py)
			var hex = color.to_html()
			row += hex.substr(0, 6) + " "
		print(row)
	
	# Check if this is a fill or line that should have been filled differently
	var center_idx = y * WIDTH + x
	if center_idx < pixel_mask.size():
		var center_mask = pixel_mask[center_idx]
		var center_color = image.get_pixel(x, y)
		
		print("\n  Center pixel analysis:")
		print("    Mask type: %s" % ["BG", "LINE", "FILL"][center_mask])
		print("    Color: %s" % center_color.to_html())
		
		# Check if surrounded by lines but not filled
		var neighbor_masks = []
		var neighbors = [Vector2i(0, -1), Vector2i(0, 1), Vector2i(-1, 0), Vector2i(1, 0)]
		for n in neighbors:
			var nx = x + n.x
			var ny = y + n.y
			if nx >= 0 and nx < WIDTH and ny >= 0 and ny < HEIGHT:
				neighbor_masks.append(pixel_mask[ny * WIDTH + nx])
		
		var line_count = 0
		for mask in neighbor_masks:
			if mask == MASK_LINE:
				line_count += 1
		
		if center_mask == MASK_LINE and line_count > 0:
			print("    WARNING: This is a LINE pixel surrounded by %d line neighbors" % line_count)
		elif center_mask != MASK_FILL and line_count > 0:
			print("    WARNING: Not FILL but surrounded by %d line neighbors - fill might have failed" % line_count)
		
		# Suggest what color this line should be based on surrounding fills
		if center_mask == MASK_LINE:
			var surrounding_fills: Array[Color] = []
			for n in neighbors:
				var nx = x + n.x
				var ny = y + n.y
				if nx >= 0 and nx < WIDTH and ny >= 0 and ny < HEIGHT:
					var neighbor_mask = pixel_mask[ny * WIDTH + nx]
					if neighbor_mask == MASK_FILL:
						surrounding_fills.append(image.get_pixel(nx, ny))
			
			if surrounding_fills.size() > 0:
				print("\n    LINE surrounded by %d FILL pixels:" % surrounding_fills.size())
				var color_map: Dictionary = {}
				for fill_color in surrounding_fills:
					var hex = fill_color.to_html()
					color_map[hex] = color_map.get(hex, 0) + 1
				
				for hex in color_map:
					print("      Color %s: %d neighbors" % [hex, color_map[hex]])
				
				# Most common fill color
				var most_common_hex = ""
				var max_count = 0
				for hex in color_map:
					if color_map[hex] > max_count:
						max_count = color_map[hex]
						most_common_hex = hex
				
				print("    SUGGESTION: This LINE might be miscolored. Should it be: %s ?" % most_common_hex)
		
		# If BACKGROUND (unfilled), check for nearby barriers
		if center_mask == MASK_BG:
			print("\n    Unfilled region analysis:")
			var nearby_lines = 0
			var nearby_fills: Dictionary = {}
			var max_search = 5
			var blocking_lines: Array[Vector2i] = []
			var all_lines: Array[Vector2i] = []
			
			for dy in range(-max_search, max_search + 1):
				for dx in range(-max_search, max_search + 1):
					if dx == 0 and dy == 0:
						continue
					var nx = x + dx
					var ny = y + dy
					if nx >= 0 and nx < WIDTH and ny >= 0 and ny < HEIGHT:
						var neighbor_mask = pixel_mask[ny * WIDTH + nx]
						if neighbor_mask == MASK_LINE:
							nearby_lines += 1
							all_lines.append(Vector2i(nx, ny))
							# Track lines that are closer (more likely to be blocking)
							if abs(dy) <= 2:
								blocking_lines.append(Vector2i(nx, ny))
						elif neighbor_mask == MASK_FILL:
							var fill_hex = image.get_pixel(nx, ny).to_html()
							nearby_fills[fill_hex] = nearby_fills.get(fill_hex, 0) + 1
			
			print("      Total nearby lines: %d within radius %d" % [nearby_lines, max_search])
			if blocking_lines.size() > 0:
				print("      Close lines (within Y±2): %d" % blocking_lines.size())
				for line_pos in blocking_lines:
					var line_color = image.get_pixel(line_pos.x, line_pos.y).to_html()
					print("        At (%d,%d): color %s" % [line_pos.x, line_pos.y, line_color.substr(0,6)])
			
			# Show all lines for reference
			if all_lines.size() > blocking_lines.size() and nearby_lines <= 30:
				print("      All nearby lines:")
				for line_pos in all_lines:
					var line_color = image.get_pixel(line_pos.x, line_pos.y).to_html()
					var dx_from_click = line_pos.x - x
					var dy_from_click = line_pos.y - y
					print("        At (%d,%d) [offset %+d,%+d]: color %s" % [line_pos.x, line_pos.y, dx_from_click, dy_from_click, line_color.substr(0,6)])
			
			if nearby_fills.size() > 0:
				print("      Nearby fills:")
				for hex in nearby_fills:
					print("        Color %s: %d pixels" % [hex, nearby_fills[hex]])
			
			if nearby_lines == 0 and nearby_fills.size() == 0:
				print("      WARNING: Completely isolated BACKGROUND - no lines or fills nearby!")
			elif nearby_lines > 0 and nearby_fills.size() == 0:
				print("      WARNING: BACKGROUND is trapped behind LINE barrier with no fills beyond it!")
			elif nearby_lines == 0 and nearby_fills.size() > 0:
				print("      WARNING: BACKGROUND surrounded by fills but NOT by lines - possible gap in barrier!")
			elif blocking_lines.size() > 0 and nearby_fills.size() > 0:
				print("      WARNING: LINE barrier between BACKGROUND and nearby fills - flood fill cannot reach this area!")
				print("      TIP: Check if there's a vertical line between X=%d and the fills" % x)