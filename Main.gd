extends Node2D

var image_list = []
var view_list = []
var object_list = [] # Stores {id, room} from OBJECT file
var image_index = 0
var current_game_dir = "res://agi_data"
var file_dialog: FileDialog
var objects_container: Node2D
var ui_layer: CanvasLayer
var game_layer: CanvasLayer # holds the running AGIGame, if any
var sound_mode := AGISound.Mode.TANDY # sound for the game: PC speaker or Tandy
var hires_text := false # game text drawn with a scalable font
const AGIView = preload("res://AGIView.gd")

func _ready():
	print("=== AGI Viewer Starting ===")
	setup_ui()
	print("_ready() called")
	call_deferred("delayed_init")

func setup_ui():
	var canvas = CanvasLayer.new()
	add_child(canvas)
	ui_layer = canvas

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
				# Re-render objects with new scaler
				if image_list.size() > 0:
					show_room_objects(image_list[image_index].id)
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
		# Apple II disk images (Sierra Hi-Res Adventure): open the picture viewer
		if not ADLHiRes6.find_disk_images(path).is_empty():
			open_disk_viewer(path)
			return
		current_game_dir = path
		image_list.clear()
		view_list.clear()
		image_index = 0
		try_load_images()
	)
	canvas.add_child(file_dialog)

	var sound_opt = OptionButton.new()
	sound_opt.position = Vector2(480, 10)
	sound_opt.add_item("PC Speaker")
	sound_opt.add_item("Tandy 3-voice")
	sound_opt.selected = 1 if sound_mode == AGISound.Mode.TANDY else 0
	sound_opt.item_selected.connect(func(idx):
		sound_mode = AGISound.Mode.TANDY if idx == 1 else AGISound.Mode.PC_SPEAKER
	)
	canvas.add_child(sound_opt)

	var start_btn = Button.new()
	start_btn.text = "Start Game"
	start_btn.position = Vector2(640, 10)
	start_btn.pressed.connect(start_game)
	canvas.add_child(start_btn)

	var text_check = CheckBox.new()
	text_check.text = "Hi-res text"
	text_check.position = Vector2(750, 10)
	text_check.button_pressed = hires_text
	text_check.toggled.connect(func(on): hires_text = on)
	canvas.add_child(text_check)

## Run the game in current_game_dir with the selected palette. The viewer is
## hidden until the game quits.
func start_game():
	if game_layer:
		return
	game_layer = CanvasLayer.new()
	game_layer.layer = 10
	add_child(game_layer)
	var game = AGIGame.new()
	game.game_dir = current_game_dir
	game.sound_mode = sound_mode
	game.hires_text = hires_text
	if has_node("Renderer"):
		game.use_enhanced_palette = $Renderer.use_enhanced_palette
		# The renderer's current resolution (also when auto scaling picked it)
		game.hires_scale = $Renderer.scaler if $Renderer.smooth_curves else 1
		$Renderer.hide()
		$Renderer.set_process_input(false)
	game.game_exited.connect(_on_game_exited)
	game_layer.add_child(game)
	ui_layer.hide()

## Browse the pictures of an Apple II Sierra game from its disk images (adl/).
## Shown in place of the AGI viewer until it is closed.
func open_disk_viewer(dir: String):
	if game_layer:
		return
	game_layer = CanvasLayer.new()
	game_layer.layer = 10
	add_child(game_layer)
	var viewer = ADLViewer.new()
	viewer.game_dir = dir
	# Same picture scaling as the AGI game: smoothed lines at 2x / 4x
	ADLViewer.picture_scale = $Renderer.scaler if $Renderer.smooth_curves else 1
	viewer.closed.connect(_on_game_exited)
	game_layer.add_child(viewer)
	ui_layer.hide()
	if has_node("Renderer"):
		$Renderer.hide()
		$Renderer.set_process_input(false)

func _on_game_exited():
	if game_layer:
		game_layer.queue_free()
		game_layer = null
	ui_layer.show()
	if has_node("Renderer"):
		$Renderer.show()
		$Renderer.set_process_input(true)

func _process(_delta):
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
	
	# Load VIEWDIR
	load_view_dir()
	
	# Load OBJECT file
	load_objects()
	
	# Setup Objects Container
	if has_node("Renderer"):
		if objects_container: objects_container.queue_free()
		objects_container = Node2D.new()
		$Renderer.add_child(objects_container)
	
	if image_list.size() > 0:
		print("Showing first image")
		show_image_by_index(0)
	else:
		printerr("No images found!")

func load_view_dir():
	var viewdir_path = current_game_dir + "/VIEWDIR"
	if not FileAccess.file_exists(viewdir_path): return
	
	var file = FileAccess.open(viewdir_path, FileAccess.READ)
	if file == null: return
	
	var id = 0
	while id < 256:
		var b1 = file.get_8()
		if file.eof_reached(): break
		var b2 = file.get_8()
		var b3 = file.get_8()
		
		var vol_num = (b1 & 0xF0) >> 4
		var offset = ((b1 & 0x0F) << 16) | (b2 << 8) | b3
		
		if not (vol_num == 15 and offset == 0xFFFFF):
			view_list.append({"vol": vol_num, "off": offset, "id": id})
		id += 1
	file.close()
	print("Loaded %d view definitions" % view_list.size())

func load_objects():
	object_list.clear()
	var obj_path = current_game_dir + "/OBJECT"
	if not FileAccess.file_exists(obj_path): return
	
	var file = FileAccess.open(obj_path, FileAccess.READ)
	var data = file.get_buffer(file.get_length())
	file.close()
	
	# Decrypt "Avis Durgan"
	var key = "Avis Durgan".to_ascii_buffer()
	for i in range(data.size()):
		data[i] ^= key[i % key.size()]
		
	# Parse
	# Byte 0-1: Offset of start of object names
	# Byte 2: Max animated objects
	# Entries start at byte 3. Each entry is 3 bytes (standard AGI v2)
	# Entry: [NameOffset_Lo, NameOffset_Hi, RoomNum]
	
	if data.size() < 3: return
	var entry_start = 3
	var _max_anim = data[2] # Unused here
	
	# Heuristic: Read until we hit the name section or end
	var name_section_offset = (data[1] << 8) | data[0]
	var num_objects = (name_section_offset - entry_start) / 3
	
	for i in range(num_objects):
		var idx = entry_start + i * 3
		if idx + 2 >= data.size(): break
		var room = data[idx + 2]
		object_list.append({"id": i, "room": room})
	
	print("Loaded %d objects from OBJECT file" % object_list.size())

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
		show_room_objects(img_info.id) # Show objects for this room
		print("  Done")
	else:
		printerr("  Renderer node not found!")

func show_room_objects(room_idx: int):
	if not objects_container: return
	
	# Clear existing objects
	for child in objects_container.get_children():
		child.queue_free()
		
	var scaler = 1
	if has_node("Renderer"):
		scaler = $Renderer.scaler
		
	# 1. Always try to show Ego (View 0) as a test character
	# We place him at a default position (e.g., center-ish)
	var ego_view = load_view_resource(0)
	if ego_view:
		var view_node = AGIView.new()
		objects_container.add_child(view_node)
		view_node.set_data(ego_view, 0, 0) # Loop 0, Cell 0
		view_node.scale = Vector2(scaler, scaler)
		view_node.position = Vector2(80 * scaler, 140 * scaler) # Approx center-bottom
		
	# 2. Show inventory items/objects that start in this room
	# Note: Without Logic scripts, we don't know X/Y. We will tile them at the top.
	var x_pos = 10
	var y_pos = 30
	
	for obj in object_list:
		if obj.room == room_idx:
			# Heuristic: Often Object ID matches View ID for inventory items
			var view_data = load_view_resource(obj.id)
			if view_data:
				var obj_node = AGIView.new()
				objects_container.add_child(obj_node)
				obj_node.set_data(view_data, 0, 0)
				obj_node.scale = Vector2(scaler, scaler)
				obj_node.position = Vector2(x_pos * scaler, y_pos * scaler)
				
				x_pos += 20
				if x_pos > 140:
					x_pos = 10
					y_pos += 20

func load_view_resource(view_id: int) -> PackedByteArray:
	# Find view in list
	var view_entry = null
	for v in view_list:
		if v.id == view_id:
			view_entry = v
			break
	
	if view_entry == null: return PackedByteArray()
	
	var vol_path = current_game_dir + "/VOL.%d" % view_entry.vol
	if not FileAccess.file_exists(vol_path): return PackedByteArray()
	
	var file = FileAccess.open(vol_path, FileAccess.READ)
	if file == null: return PackedByteArray()
	
	file.seek(view_entry.off)
	var sig = file.get_16() # 0x1234 signature usually
	var vol_res_id = file.get_8()
	var size = file.get_16()
	
	# Handle size endianness if needed (same logic as pics)
	if size > 10000: size = ((size & 0xFF) << 8) | (size >> 8)
	
	var data = file.get_buffer(size)
	file.close()
	return data

func _input(event: InputEvent):
	if game_layer:
		return # the game handles its own keys
	if event is InputEventKey and event.pressed:
		if event.keycode == KEY_RIGHT:
			show_image_by_index((image_index + 1) % image_list.size())
			get_tree().root.set_input_as_handled()
		elif event.keycode == KEY_LEFT:
			show_image_by_index((image_index - 1) % image_list.size())
			get_tree().root.set_input_as_handled()
