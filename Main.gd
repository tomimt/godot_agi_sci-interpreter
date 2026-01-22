extends Node2D

var image_list = []
var image_index = 0
var current_game_dir = "res://agi_data"
var file_dialog: FileDialog

func _ready():
	print("=== AGI Viewer Starting ===")
	setup_ui()
	print("_ready() called")
	call_deferred("delayed_init")

func setup_ui():
	var canvas = CanvasLayer.new()
	add_child(canvas)
	
	var btn = Button.new()
	btn.text = "Select Game Folder"
	btn.position = Vector2(10, 10)
	btn.pressed.connect(func(): file_dialog.popup_centered())
	canvas.add_child(btn)
	
	var scale_opt = OptionButton.new()
	scale_opt.position = Vector2(200, 10)
	scale_opt.add_item("Original")
	scale_opt.add_item("2x Scaler")
	scale_opt.add_item("4x Scaler")
	scale_opt.selected = 0
	
	if has_node("Renderer"):
		$Renderer.auto_scaling = false
		$Renderer.scaler = 1
	
	scale_opt.item_selected.connect(func(idx):
		if has_node("Renderer"):
			$Renderer.auto_scaling = false
			$Renderer.scaler = [1, 2, 4][idx]
			
			if not $Renderer.drawing_commands.is_empty():
				$Renderer.set_data($Renderer.drawing_commands)
	)
	canvas.add_child(scale_opt)
	
	var color_opt = OptionButton.new()
	color_opt.position = Vector2(350, 10) # Position next to scale_opt
	color_opt.add_item("Original")
	color_opt.add_item("Enhanced")
	color_opt.selected = 0 # Default to original
	
	if has_node("Renderer"):
		$Renderer.use_enhanced_palette = false # Ensure default is original
	
	color_opt.item_selected.connect(func(idx):
		if has_node("Renderer"):
			# idx 0 for Original, 1 for Enhanced
			$Renderer.use_enhanced_palette = (idx == 1) 
			
			if not $Renderer.drawing_commands.is_empty():
				$Renderer.set_data($Renderer.drawing_commands)
	)
	canvas.add_child(color_opt)
	
	file_dialog = FileDialog.new()
	file_dialog.file_mode = FileDialog.FILE_MODE_OPEN_DIR
	file_dialog.access = FileDialog.ACCESS_FILESYSTEM
	file_dialog.size = Vector2(600, 500)
	file_dialog.dir_selected.connect(func(path):
		current_game_dir = path
		image_list.clear()
		image_index = 0
		try_load_images()
	)
	canvas.add_child(file_dialog)

func _process(delta):
	# Keep the engine responsive
	pass

func delayed_init():
	print("delayed_init() called - starting load")
	try_load_images()
	print("delayed_init() completed")

func try_load_images():
	print("try_load_images() starting")
	
	var picdir_path = current_game_dir + "/PICDIR"
	print("Checking for: %s" % picdir_path)
	if not FileAccess.file_exists(picdir_path):
		printerr("PICDIR not found at: %s" % picdir_path)
		return
	
	print("PICDIR exists, opening...")
	var file = FileAccess.open(picdir_path, FileAccess.READ)
	if file == null:
		printerr("Failed to open PICDIR")
		return
	
	print("PICDIR opened, reading entries...")
	
	var id = 0
	var read_count = 0
	while id < 256:
		var b1 = file.get_8()
		if file.eof_reached():
			break
			
		var b2 = file.get_8()
		if file.eof_reached(): break
		
		var b3 = file.get_8()
		if file.eof_reached(): break
		
		read_count += 1
		
		var vol_num = (b1 & 0xF0) >> 4
		var offset = ((b1 & 0x0F) << 16) | (b2 << 8) | b3
		
		if not (vol_num == 15 and offset == 0xFFFFF):
			image_list.append({"vol": vol_num, "off": offset, "id": id})
		
		id += 1
	
	file.close()
	print("Read %d entries, loaded %d images" % [read_count, image_list.size()])
	
	if image_list.size() > 0:
		print("Showing first image")
		show_image_by_index(0)
	else:
		printerr("No images found!")

func show_image_by_index(idx: int):
	print("show_image_by_index(%d)" % idx)
	if idx < 0 or idx >= image_list.size():
		printerr("Invalid index: %d" % idx)
		return
	
	image_index = idx
	var img_info = image_list[idx]
	print("  Loading image %d from VOL.%d at 0x%X" % [img_info.id, img_info.vol, img_info.off])
	
	var vol_path = current_game_dir + "/VOL.%d" % img_info.vol
	if not FileAccess.file_exists(vol_path):
		printerr("  Volume not found: %s" % vol_path)
		return
	
	print("  Opening volume...")
	var file = FileAccess.open(vol_path, FileAccess.READ)
	if file == null:
		printerr("  Failed to open: %s" % vol_path)
		return
	
	print("  Seeking to 0x%X..." % img_info.off)
	file.seek(img_info.off)
	
	# Read header
	var sig = file.get_16()
	var res_id = file.get_8()
	var size = file.get_16()
	
	print("  Sig: 0x%04X | ResID: %d | Size: %d" % [sig, res_id, size])
	
	if size > 10000:
		size = ((size & 0xFF) << 8) | (size >> 8)
		print("  Size reversed to: %d" % size)
	
	if size == 0 or size > 100000:
		printerr("  Invalid size: %d" % size)
		file.close()
		return
	
	print("  Reading %d bytes..." % size)
	var img_data = file.get_buffer(size)
	file.close()
	
	if img_data.size() != size:
		printerr("  Read mismatch: got %d, expected %d" % [img_data.size(), size])
		return
	
	print("  Got %d bytes, first: 0x%02X" % [img_data.size(), img_data[0] if img_data.size() > 0 else 0])
	
	if has_node("Renderer"):
		print("  Sending to Renderer...")
		$Renderer.set_data(img_data)
		print("  Done")
	else:
		printerr("  Renderer node not found!")

func _input(event: InputEvent):
	if event is InputEventKey and event.pressed:
		if event.keycode == KEY_RIGHT:
			show_image_by_index((image_index + 1) % image_list.size())
			get_tree().root.set_input_as_handled()
		elif event.keycode == KEY_LEFT:
			show_image_by_index((image_index - 1) % image_list.size())
			get_tree().root.set_input_as_handled()
