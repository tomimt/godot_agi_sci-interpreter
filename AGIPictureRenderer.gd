extends Sprite2D

var drawing_commands = PackedByteArray()
var image: Image
var current_color = Color.BLACK
var visual_enabled = true
var scaler: int = 1

const WIDTH = 160
const HEIGHT = 200
var current_render_id = 0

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
	# Initialize image
	print("[render] Starting render_image()")
	var start_time = Time.get_ticks_msec()
	
	print("[render] Creating image...")
	image = Image.create(WIDTH * scaler, HEIGHT * scaler, false, Image.FORMAT_RGBA8)
	print("[render] Filling with white...")
	image.fill(Color.WHITE)
	print("[render] Image initialized successfully")
	
	# DEBUG: Sample the first few pixels to verify they're white
	var sample_pixel = image.get_pixel(0, 0)
	print("[render] Canvas ready")
	
	var i = 0
	visual_enabled = true 
	current_color = Color.BLACK
	
	# Emergency stop: if data is empty
	if drawing_commands.size() == 0:
		print("[render] No commands, returning")
		return

	var cmd_count = 0
	var fill_count = 0
	var max_commands = 1000  # Safeguard against infinite loops

	print("[render] Processing %d bytes of commands..." % drawing_commands.size())
	var last_print_time = Time.get_ticks_msec()
	while i < drawing_commands.size() and cmd_count < max_commands:
		if render_id != current_render_id:
			print("[render] Aborted (new data arrived)")
			return

		var byte_val = drawing_commands[i]
		i += 1
		
		# Progress update
		if Time.get_ticks_msec() - last_print_time > 100:
			print("[render] Progress: %d/%d bytes, %d commands" % [i, drawing_commands.size(), cmd_count])
			last_print_time = Time.get_ticks_msec()
		
		if byte_val == 0xFF: 
			break
		if byte_val < 0xF0: continue

		cmd_count += 1
		
		match byte_val:
			0xF0: # Set Visual Color
				if i < drawing_commands.size():
					current_color = get_agi_color(drawing_commands[i])
					visual_enabled = true
					i += 1

			0xF1: # Disable Visual
				visual_enabled = false

			0xF2: # Priority Color
				if i < drawing_commands.size():
					i += 1 

			0xF3: # Disable Priority
				pass 

			0xF4: # Y-lines
				i = draw_lines(i, "vertical")
			0xF5: # X-lines
				i = draw_lines(i, "horizontal")
				
			0xF6: # Absolute Lines
				i = draw_lines(i, "absolute")
				
			0xF7: # Relative Lines
				i = draw_lines(i, "relative")
				
			0xF8: # Flood Fill
				fill_count += 1
				if i + 1 < drawing_commands.size():
					var x = drawing_commands[i] * scaler
					var y = drawing_commands[i+1] * scaler
					i += 2
					await agi_flood_fill(x, y, current_color, image, render_id)
	
	print("[render] Completed: %d cmds, %d fills" % [cmd_count, fill_count])
	
	if cmd_count >= max_commands:
		print("[render] WARNING: Hit command limit!")
	
	print("[render] Creating texture...")
	texture = ImageTexture.create_from_image(image)
	print("[render] Setting scale...")
	scale = Vector2(8.0 / scaler, 4.0 / scaler)
	centered = false
	
	var elapsed = Time.get_ticks_msec() - start_time
	print("[render] Done in %dms" % elapsed)

func draw_lines(index: int, line_type: String) -> int:
	var i = index
	if i + 1 >= drawing_commands.size(): return i
	
	# Read START POINT (and scale it)
	var x = drawing_commands[i] * scaler
	var y = drawing_commands[i+1] * scaler
	var start_x = x
	var start_y = y
	i += 2
	
	var line_count = 0
	var coords_log = []

	# Loop continues as long as we get data (less than 0xF0)
	while i < drawing_commands.size() and drawing_commands[i] < 0xF0:
		# Skip 0x00 terminators between line groups
		if drawing_commands[i] == 0x00:
			i += 1
			continue
		
		var nx = x
		var ny = y
		
		match line_type:
			"absolute":
				# CRITICAL FIX: Prevents reading command as Y coordinate
				if i + 1 >= drawing_commands.size() or drawing_commands[i+1] >= 0xF0:
					break
				
				nx = drawing_commands[i] * scaler
				ny = drawing_commands[i+1] * scaler
				i += 2
				
			"vertical":
				ny = drawing_commands[i] * scaler
				i += 1
			"horizontal":
				nx = drawing_commands[i] * scaler
				i += 1
			"relative":
				var d = drawing_commands[i]
				i += 1
				# KQ1 standard bit mask
				var dx = (d >> 4) & 0x07 
				var dy = d & 0x07 
				if (d & 0x80): dx = -dx
				if (d & 0x08): dy = -dy
				nx += dx * scaler
				ny += dy * scaler
		
		draw_pixel_line(x, y, nx, ny, current_color)
		x = nx
		y = ny
		line_count += 1
	
	return i
	
func handle_points(index: int) -> int:
	var i = index
	while i + 1 < drawing_commands.size() and drawing_commands[i] < 0xF0:
		var x = drawing_commands[i] * scaler; var y = drawing_commands[i+1] * scaler
		i += 2
		if visual_enabled and x < (WIDTH * scaler) and y < (HEIGHT * scaler):
			image.set_pixel(x, y, current_color)
	return i

func draw_pixel_line(x0: int, y0: int, x1: int, y1: int, col: Color):
	if not visual_enabled: return
	
	# Clamping keeps coordinates on scaled screen
	x0 = clampi(x0, 0, (WIDTH * scaler) - 1)
	y0 = clampi(y0, 0, (HEIGHT * scaler) - 1)
	x1 = clampi(x1, 0, (WIDTH * scaler) - 1)
	y1 = clampi(y1, 0, (HEIGHT * scaler) - 1)
	
	var dx = abs(x1 - x0)
	var dy = abs(y1 - y0)
	var sx = 1 if x0 < x1 else -1
	var sy = 1 if y0 < y1 else -1
	var err = dx - dy
	
	while true:
		image.set_pixel(x0, y0, col)
		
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
	# AGI white (color 15) is (1.0, 1.0, 1.0)
	# Check RGB values with tolerance for floating point precision
	# With IMAGE_FORMAT_RGBA8, values should be exact after quantization
	var threshold = 0.98  # Slightly stricter
	var is_white = pixel.r > threshold and pixel.g > threshold and pixel.b > threshold
	return is_white

func _colors_match(color1: Color, color2: Color) -> bool:
	# Check if two colors match with tolerance for floating point precision
	# Tolerance of 0.01 accounts for color quantization
	var tolerance = 0.01
	return abs(color1.r - color2.r) < tolerance and \
		   abs(color1.g - color2.g) < tolerance and \
		   abs(color1.b - color2.b) < tolerance

func agi_flood_fill(x: int, y: int, fill_color: Color, target_image: Image, render_id: int):
	# AGI flood fill - only fills WHITE pixels (color 15) with non-white colors
	
	# Abort if this render process has been superseded
	if render_id != current_render_id:
		return

	if not visual_enabled: 
		return
	if x < 0 or x >= (WIDTH * scaler) or y < 0 or y >= (HEIGHT * scaler):
		return
	
	# Check if start pixel is white
	var start_pixel = target_image.get_pixel(x, y)
	if not _is_white_pixel(start_pixel):
		return
	
	# If fill color is also white, nothing to do
	if _is_white_pixel(fill_color):
		return
	
	# Scanline flood fill with stack (from ScummVM)
	var stack = [Vector2i(x, y)]
	var pixels_filled = 0
	var batch_size = 10000
	
	while stack.size() > 0:
		var p = stack.pop_back()
		
		# Bounds check
		if p.x < 0 or p.x >= (WIDTH * scaler) or p.y < 0 or p.y >= (HEIGHT * scaler):
			continue
		
		# Only fill white pixels
		if not _is_white_pixel(target_image.get_pixel(p.x, p.y)):
			continue
		
		# Scan left to find border
		var c = p.x - 1
		while c >= 0 and _is_white_pixel(target_image.get_pixel(c, p.y)):
			c -= 1
		
		# Scan right from found position, filling pixels and checking spans above/below
		var new_span_up = true
		var new_span_down = true
		c += 1  # Move back to start of white region
		
		while c < (WIDTH * scaler) and _is_white_pixel(target_image.get_pixel(c, p.y)):
			# Fill current pixel
			target_image.set_pixel(c, p.y, fill_color)
			pixels_filled += 1
			
			# Check pixel above
			if p.y > 0 and _is_white_pixel(target_image.get_pixel(c, p.y - 1)):
				if new_span_up:
					stack.push_back(Vector2i(c, p.y - 1))
					new_span_up = false
			else:
				new_span_up = true
			
			# Check pixel below
			if p.y < (HEIGHT * scaler) - 1 and _is_white_pixel(target_image.get_pixel(c, p.y + 1)):
				if new_span_down:
					stack.push_back(Vector2i(c, p.y + 1))
					new_span_down = false
			else:
				new_span_down = true
			
			c += 1
			
			# Yield periodically to prevent UI freeze
			if pixels_filled % batch_size == 0:
				await get_tree().process_frame
				# Check again after yield
				if render_id != current_render_id: return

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
	var clamped_index = clampi(index, 0, 15)
	var color = paletti[clamped_index]
	return color
