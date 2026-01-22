extends Sprite2D

var drawing_commands = PackedByteArray()
var image: Image
var current_color = Color.BLACK
var visual_enabled = true
var scaler: int = 1
var force_low_resolution: bool = false
var auto_scaling: bool = false

const WIDTH = 160
const HEIGHT = 200 # Actually 168 in AGI, but many resources use more. 200 is safer.
const AGI_HEIGHT = 168
var current_render_id = 0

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
	
	# PASS 1: Render to Low Resolution (160x200)
	# This ensures flood fills are topologically correct according to AGI specs.
	var low_res_image = Image.create(WIDTH, HEIGHT, false, Image.FORMAT_RGBA8)
	low_res_image.fill(Color.WHITE)
	
	# Set context for low-res render
	image = low_res_image
	scaler = 1
	
	_process_commands(render_id, true)

	# PASS 2: Create High Resolution Image
	# Upscale the low-res result to get the filled backgrounds
	if target_scaler > 1:
		image = low_res_image.duplicate()
		image.resize(WIDTH * target_scaler, HEIGHT * target_scaler, Image.INTERPOLATE_NEAREST)
		scaler = target_scaler
		# Draw lines again on top for sharpness (skip flood fills)
		_process_commands(render_id, false)
	
	# The image is complete.
	texture = ImageTexture.create_from_image(image)

	# Set texture filtering to nearest to keep pixels sharp when scaled up.
	self.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST

	# To scale correctly, we calculate the scale relative to the BASE resolution.
	var base_size = Vector2(WIDTH, HEIGHT)
	
	var scale_x = window_size.x / base_size.x
	var scale_y = window_size.y / base_size.y

	# Fill the window by scaling independently on X and Y axes.
	scale = Vector2(scale_x / scaler, scale_y / scaler)
	
	position = Vector2.ZERO
	centered = false # Position is relative to top-left.
	
	var elapsed = Time.get_ticks_msec() - start_time
	print("[render] Done in %dms" % elapsed)

func _process_commands(render_id: int, do_flood_fill: bool):
	var i = 0
	visual_enabled = true 
	current_color = Color.BLACK
	
	if drawing_commands.size() == 0:
		return

	while i < drawing_commands.size():
		if render_id != current_render_id:
			print("[render] Aborted (new data arrived)")
			return

		var byte_val = drawing_commands[i]
		i += 1
		
		if byte_val == 0xFF: # End of picture data
			break
		if byte_val < 0xF0: continue

		match byte_val:
			0xF0: # Set Visual Color
				if i < drawing_commands.size():
					current_color = get_agi_color(drawing_commands[i])
					visual_enabled = true
					i += 1
			0xF1: # Disable Visual
				visual_enabled = false
			0xF2: # Priority Color - TODO
				if i < drawing_commands.size():
					# prio_color = get_agi_color(drawing_commands[i])
					i += 1 
			0xF3: # Disable Priority - TODO
				pass 
			0xF4: # Y-Corner lines
				i = draw_y_corner(i)
			0xF5: # X-Corner lines
				i = draw_x_corner(i)
			0xF6: # Absolute Lines
				i = draw_absolute_lines(i)
			0xF7: # Relative Lines
				i = draw_relative_lines(i)
			0xF8: # Flood Fill
				i = draw_flood_fill(i, do_flood_fill, render_id)
			0xF9: # Change Pen Style
				if i < drawing_commands.size():
					# var style = drawing_commands[i]
					i += 1
			0xFA: # Plot
				i = draw_plot(i)

func draw_y_corner(index: int) -> int:
	var i = index
	if i + 1 >= drawing_commands.size() or drawing_commands[i+1] >= 0xF0: return i
	
	var x = drawing_commands[i]
	var y = drawing_commands[i+1]
	i += 2
	
	draw_pixel(x,y,current_color)
	
	while i < drawing_commands.size() and drawing_commands[i] < 0xF0:
		var ny = drawing_commands[i]
		i += 1
		draw_pixel_line(x, y, x, ny, current_color)
		y = ny
		
		if i >= drawing_commands.size() or drawing_commands[i] >= 0xF0: break
		
		var nx = drawing_commands[i]
		i += 1
		draw_pixel_line(x, y, nx, y, current_color)
		x = nx
	return i

func draw_x_corner(index: int) -> int:
	var i = index
	if i + 1 >= drawing_commands.size() or drawing_commands[i+1] >= 0xF0: return i
	
	var x = drawing_commands[i]
	var y = drawing_commands[i+1]
	i += 2

	draw_pixel(x,y,current_color)

	while i < drawing_commands.size() and drawing_commands[i] < 0xF0:
		var nx = drawing_commands[i]
		i += 1
		draw_pixel_line(x, y, nx, y, current_color)
		x = nx

		if i >= drawing_commands.size() or drawing_commands[i] >= 0xF0: break

		var ny = drawing_commands[i]
		i += 1
		draw_pixel_line(x, y, x, ny, current_color)
		y = ny
	return i

func draw_absolute_lines(index: int) -> int:
	var i = index
	if i + 1 >= drawing_commands.size() or drawing_commands[i+1] >= 0xF0: return i
	
	var x = drawing_commands[i]
	var y = drawing_commands[i+1]
	i += 2

	draw_pixel(x,y,current_color)

	while i + 1 < drawing_commands.size() and drawing_commands[i] < 0xF0 and drawing_commands[i+1] < 0xF0:
		var nx = drawing_commands[i]
		var ny = drawing_commands[i+1]
		i += 2
		draw_pixel_line(x, y, nx, ny, current_color)
		x = nx
		y = ny
	return i

func draw_relative_lines(index: int) -> int:
	var i = index
	if i + 1 >= drawing_commands.size() or drawing_commands[i+1] >= 0xF0: return i

	var x = drawing_commands[i]
	var y = drawing_commands[i+1]
	i += 2

	draw_pixel(x,y,current_color)

	while i < drawing_commands.size() and drawing_commands[i] < 0xF0:
		var d = drawing_commands[i]
		i += 1
		var dx = (d >> 4) & 0x07 
		var dy = d & 0x07 
		if (d & 0x80): dx = -dx
		if (d & 0x08): dy = -dy
		
		var nx = x + dx
		var ny = y + dy
		draw_pixel_line(x, y, nx, ny, current_color)
		x = nx
		y = ny
	return i

func draw_flood_fill(index: int, do_fill: bool, render_id: int) -> int:
	var i = index
	while i + 1 < drawing_commands.size() and drawing_commands[i] < 0xF0 and drawing_commands[i+1] < 0xF0:
		var x = drawing_commands[i]
		var y = drawing_commands[i+1]
		i += 2
		if do_fill:
			agi_flood_fill(x, y, current_color, image, render_id)
	return i

func draw_plot(index: int) -> int:
	var i = index
	while i + 1 < drawing_commands.size() and drawing_commands[i] < 0xF0 and drawing_commands[i+1] < 0xF0:
		var x = drawing_commands[i]
		var y = drawing_commands[i+1]
		i += 2
		draw_pixel(x, y, current_color)
	return i

func draw_pixel(x: int, y: int, col: Color):
	if visual_enabled:
		_fill_rect_safe(x * scaler, y * scaler, scaler, scaler, col)

func _fill_rect_safe(x: int, y: int, w: int, h: int, col: Color):
	var img_w = image.get_width()
	var img_h = image.get_height()
	
	if x >= img_w or y >= img_h: return
	if x + w <= 0 or y + h <= 0: return
	
	var rx = x
	var ry = y
	var rw = w
	var rh = h
	
	if rx < 0:
		rw += rx
		rx = 0
	if ry < 0:
		rh += ry
		ry = 0
	
	if rx + rw > img_w:
		rw = img_w - rx
	if ry + rh > img_h:
		rh = img_h - ry
		
	if rw > 0 and rh > 0:
		image.fill_rect(Rect2i(rx, ry, rw, rh), col)

func draw_pixel_line(x0: int, y0: int, x1: int, y1: int, col: Color):
	if not visual_enabled: return
	
	x0 *= scaler
	y0 *= scaler
	x1 *= scaler
	y1 *= scaler
	
	var w = image.get_width()
	var h = image.get_height()
	
	# Do not clamp coordinates here, as it changes the line slope and causes gaps.
	# _fill_rect_safe handles clipping against image bounds.
	
	# Handle straight lines separately for performance
	if x0 == x1: # Vertical line
		var y_start = min(y0, y1)
		var y_end = max(y0, y1)
		_fill_rect_safe(x0, y_start, scaler, y_end - y_start + scaler, col)
		return
	if y0 == y1: # Horizontal line
		var x_start = min(x0, x1)
		var x_end = max(x0, x1)
		_fill_rect_safe(x_start, y0, x_end - x_start + scaler, scaler, col)
		return

	var dx = abs(x1 - x0)
	var dy = abs(y1 - y0)
	var sx = 1 if x0 < x1 else -1
	var sy = 1 if y0 < y1 else -1
	var err = dx - dy
	
	while true:
		_fill_rect_safe(x0, y0, scaler, scaler, col)
		
		if x0 == x1 and y0 == y1:
			break
		var e2 = 2 * err
		if e2 > -dy:
			err -= dy
			x0 += sx
		if e2 < dx:
			err += dx
			y0 += sy

func _is_white_pixel(pixel: Color) -> bool:
	return pixel.r > 0.95 and pixel.g > 0.95 and pixel.b > 0.95

func agi_flood_fill(x: int, y: int, fill_color: Color, target_image: Image, render_id: int):
	if render_id != current_render_id: return
	if not visual_enabled: return
	
	var sx = x * scaler
	var sy = y * scaler
	
	var w = target_image.get_width()
	var h = target_image.get_height()
	
	# AGI picture height is 168. Fills should not go below this, as the bottom edge
	# acts as a container for open shapes.
	var limit_h = min(h, AGI_HEIGHT * scaler)
	
	if sx < 0 or sx >= w or sy < 0 or sy >= limit_h:
		return
	
	if _is_white_pixel(fill_color):
		return
	
	print("[FloodFill] Request at %d,%d (scaled %d,%d) Color: %s" % [x, y, sx, sy, fill_color.to_html()])

	# Find a valid starting pixel within the scaled block.
	# High-res line drawing might partially cover the seed block.
	var start_x = -1
	var start_y = -1
	var found = false
	
	# 1. Check the intended block (defined by scaler)
	for dy in range(scaler):
		for dx in range(scaler):
			var check_x = sx + dx
			var check_y = sy + dy
			if check_x >= 0 and check_x < w and check_y >= 0 and check_y < h:
				if _is_white_pixel(target_image.get_pixel(check_x, check_y)):
					start_x = check_x
					start_y = check_y
					found = true
					break
		if found: break
	
	# 2. If not found, and we are in low-res (Pass 1), try neighbors to handle off-by-one line drawing
	if not found and scaler == 1:
		var neighbors = [
			Vector2i(0, -1), Vector2i(0, 1), Vector2i(-1, 0), Vector2i(1, 0),
			Vector2i(-1, -1), Vector2i(1, -1), Vector2i(-1, 1), Vector2i(1, 1)
		]
		
		var best_candidate = Vector2i(-1, -1)
		var max_score = -1
		
		for n in neighbors:
			var check_x = sx + n.x
			var check_y = sy + n.y
			
			if check_x >= 0 and check_x < w and check_y >= 0 and check_y < limit_h:
				if _is_white_pixel(target_image.get_pixel(check_x, check_y)):
					# Found a white neighbor. Calculate its score based on openness.
					var score = 0
					for nn in neighbors:
						var nx = check_x + nn.x
						var ny = check_y + nn.y
						if nx >= 0 and nx < w and ny >= 0 and ny < limit_h:
							if _is_white_pixel(target_image.get_pixel(nx, ny)):
								score += 1
					
					if score > max_score:
						max_score = score
						best_candidate = Vector2i(check_x, check_y)
		
		if best_candidate.x != -1:
			start_x = best_candidate.x
			start_y = best_candidate.y
			found = true
	
	if not found:
		var existing = target_image.get_pixel(sx, sy)
		print("[FloodFill] BLOCKED at %d,%d. Existing color: %s" % [sx, sy, existing.to_html()])
		return
	
	print("[FloodFill] Executing at %d,%d" % [start_x, start_y])
	var stack = [Vector2i(start_x, start_y)]
	
	while stack.size() > 0:
		var p = stack.pop_back()
		var px = p.x
		var py = p.y
		
		if py < 0 or py >= limit_h or px < 0 or px >= w: continue
		if not _is_white_pixel(target_image.get_pixel(px, py)): continue
		
		# Scan left
		var lx = px
		while lx > 0 and _is_white_pixel(target_image.get_pixel(lx - 1, py)):
			lx -= 1
		
		# Scan right
		var rx = px
		while rx < w - 1 and _is_white_pixel(target_image.get_pixel(rx + 1, py)):
			rx += 1
		
		# Fill the span
		var span_w = rx - lx + 1
		target_image.fill_rect(Rect2i(lx, py, span_w, 1), fill_color)
		
		# Add spans above and below to stack
		if py > 0:
			scan_and_add_spans_to_stack(py - 1, lx, rx, stack, target_image)
		if py < limit_h - 1:
			scan_and_add_spans_to_stack(py + 1, lx, rx, stack, target_image)

func scan_and_add_spans_to_stack(y: int, lx: int, rx: int, stack: Array, target_image: Image):
	var added = false
	for x in range(lx, rx + 1):
		if _is_white_pixel(target_image.get_pixel(x, y)):
			if not added:
				stack.push_back(Vector2i(x, y))
				added = true
		else:
			added = false

func get_agi_color(index: int) -> Color:
	var paletti = [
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
	if index >= 0 and index < paletti.size():
		return paletti[index]
	return Color.BLACK
