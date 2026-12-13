extends Node2D

var image_list = []
var resources: AGIResources # the loaded game's resources (v2 or v3)
var object_list = [] # Stores {id, room} from OBJECT file
var image_index = 0
var current_game_dir = "res://agi_data"
var file_dialog: FileDialog
var objects_container: Node2D
var ui_layer: CanvasLayer
var game_layer: CanvasLayer # holds the running AGIGame, if any
var sound_mode := AGISound.Mode.TANDY # sound for the game: PC speaker or Tandy
var hires_text := false # game text drawn with a scalable font
var replace_images := false # pictures and views from hr_views/picture_<nr>.*, view_<nr>.* when present
var picture_label: Label # shows which picture the browser is on
var browse_views := false # browse VIEW resources (animated loops) instead of pictures
var view_ids: Array = [] # view numbers present in the game
var view_index := 0
var view_browser: AGIViewBrowser
var mode_opt: OptionButton
var mask_opt: OptionButton
const SCREENSHOT_DIR = "user://screenshots"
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

	# View browser, under the buttons (hidden while browsing pictures)
	view_browser = AGIViewBrowser.new()
	view_browser.hide()
	canvas.add_child(view_browser)

	# Toolbar and the picture label under it. The toolbar wraps on narrow windows.
	var top = VBoxContainer.new()
	top.set_anchors_and_offsets_preset(Control.PRESET_TOP_WIDE)
	top.offset_left = 10
	top.offset_top = 10
	top.offset_right = -10
	top.mouse_filter = Control.MOUSE_FILTER_IGNORE
	top.add_theme_constant_override("separation", 6)
	canvas.add_child(top)
	var bar = HFlowContainer.new()
	bar.add_theme_constant_override("h_separation", 6)
	bar.add_theme_constant_override("v_separation", 4)
	bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	top.add_child(bar)

	var btn = Button.new()
	btn.text = "Select Game Folder"
	btn.tooltip_text = "Open an AGI game folder (or Amiga .adf images, or Apple II / Atari disk images of a Hi-Res Adventure)"
	btn.pressed.connect(func(): file_dialog.popup_centered())
	bar.add_child(btn)

	mode_opt = OptionButton.new()
	mode_opt.add_item("Pictures")
	mode_opt.add_item("Views")
	mode_opt.tooltip_text = "Browse room pictures or view sprites (V). F12 saves a screenshot."
	mode_opt.item_selected.connect(func(idx): set_browse_views(idx == 1))
	_add_labeled(bar, "Browse:", mode_opt)

	mask_opt = OptionButton.new()
	mask_opt.add_item("Picture")
	mask_opt.add_item("Priority mask")
	mask_opt.tooltip_text = "Show the picture, or its priority screen: bands 4-15 say what is in front, colors 0-3 are control lines (black blocks, blue water, green and cyan triggers). P toggles."
	mask_opt.item_selected.connect(func(idx): set_show_mask(idx == 1))
	_add_labeled(bar, "Show:", mask_opt)

	var scale_opt = OptionButton.new()
	scale_opt.add_item("1x (original)")
	scale_opt.add_item("2x smoothed")
	scale_opt.add_item("4x smoothed")
	scale_opt.selected = 0
	scale_opt.tooltip_text = "Picture resolution: original pixels, or redrawn at 2x/4x with smoothed lines. Also used by the game."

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
	_add_labeled(bar, "Scaling:", scale_opt)

	var color_opt = OptionButton.new()
	color_opt.add_item("Original (EGA)")
	color_opt.add_item("Enhanced")
	color_opt.selected = 0 # Default to original
	color_opt.tooltip_text = "Color palette for pictures, views and the game"

	if has_node("Renderer"):
		$Renderer.use_enhanced_palette = false # Ensure default is original

	color_opt.item_selected.connect(func(idx):
		if has_node("Renderer"):
			# idx 0 for Original, 1 for Enhanced
			$Renderer.use_enhanced_palette = (idx == 1)

			if not $Renderer.drawing_commands.is_empty():
				$Renderer.set_data($Renderer.drawing_commands)
		if browse_views:
			show_view_by_index(view_index)
	)
	_add_labeled(bar, "Palette:", color_opt)

	var rep_check = CheckBox.new()
	rep_check.text = "Replacement images"
	rep_check.tooltip_text = "Use hr_views/picture_<nr>.* and view_<nr>.* images from the game folder in place of pictures and views"
	rep_check.button_pressed = replace_images
	rep_check.toggled.connect(func(on):
		replace_images = on
		if browse_views:
			show_view_by_index(view_index)
		elif not image_list.is_empty():
			show_image_by_index(image_index)
	)
	_dark_backdrop(rep_check)
	bar.add_child(rep_check)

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
		image_index = 0
		view_index = 0
		try_load_images()
	)
	canvas.add_child(file_dialog)

	# Settings that only apply when the game runs
	var sound_opt = OptionButton.new()
	sound_opt.add_item("PC speaker")
	sound_opt.add_item("Tandy 3-voice")
	sound_opt.selected = 1 if sound_mode == AGISound.Mode.TANDY else 0
	sound_opt.tooltip_text = "Game sound: PC speaker (one voice) or Tandy (three voices and noise)"
	sound_opt.item_selected.connect(func(idx):
		sound_mode = AGISound.Mode.TANDY if idx == 1 else AGISound.Mode.PC_SPEAKER
	)
	_add_labeled(bar, "Game sound:", sound_opt)

	var text_check = CheckBox.new()
	text_check.text = "Hi-res text"
	text_check.tooltip_text = "Draw the game's text with a smooth font instead of the 8x8 bitmap font"
	text_check.button_pressed = hires_text
	text_check.toggled.connect(func(on): hires_text = on)
	_dark_backdrop(text_check)
	bar.add_child(text_check)

	var start_btn = Button.new()
	start_btn.text = "Start Game"
	start_btn.tooltip_text = "Run the game with these settings"
	start_btn.pressed.connect(start_game)
	bar.add_child(start_btn)

	var quit_btn = Button.new()
	quit_btn.text = "Quit"
	quit_btn.tooltip_text = "Close the program"
	quit_btn.pressed.connect(func(): get_tree().quit())
	bar.add_child(quit_btn)

	# Name of the picture being shown, under the buttons
	picture_label = Label.new()
	picture_label.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	_dark_backdrop(picture_label)
	picture_label.hide()
	top.add_child(picture_label)

## Give a label or check box a translucent dark background, so it reads over the picture
func _dark_backdrop(c: Control) -> void:
	var bg = StyleBoxFlat.new()
	bg.bg_color = Color(0, 0, 0, 0.6)
	bg.set_content_margin_all(4)
	for state in ["normal", "hover", "pressed", "hover_pressed", "focus"]:
		c.add_theme_stylebox_override(state, bg if state != "focus" else StyleBoxEmpty.new())

## Add control to the toolbar with a caption in front of it
func _add_labeled(bar: Container, caption: String, control: Control) -> void:
	var group = HBoxContainer.new()
	group.add_theme_constant_override("separation", 4)
	var label = Label.new()
	label.text = caption
	label.tooltip_text = control.tooltip_text
	label.mouse_filter = Control.MOUSE_FILTER_PASS
	_dark_backdrop(label)
	group.add_child(label)
	group.add_child(control)
	bar.add_child(group)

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
	game.replace_pictures = replace_images
	game.replace_views = replace_images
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
		$Renderer.visible = not browse_views
		$Renderer.set_process_input(true)

func _process(_delta):
	# Keep the engine responsive
	pass

func delayed_init():
	print("delayed_init() called - starting load")
	try_load_images()
	print("delayed_init() completed")

func try_load_images():
	# Resources come from AGIResources, which reads both v2 (PICDIR, VOL.n) and
	# v3 (<prefix>DIR, <prefix>VOL.n, compressed) games
	resources = AGIResources.new()
	if not AGIResources.is_game_dir(current_game_dir) or not resources.open(current_game_dir):
		printerr("No AGI game found in: %s" % current_game_dir)
		picture_label.hide()
		resources = null
		return
	for i in resources.pic_dir.size():
		if resources.has_picture(i):
			image_list.append({"id": i})
	view_ids = []
	for i in resources.view_dir.size():
		if resources.has_view(i):
			view_ids.append(i)
	object_list.clear()
	for i in resources.object_rooms.size():
		object_list.append({"id": i, "room": resources.object_rooms[i]})
	print("Loaded %d pictures, %d objects" % [image_list.size(), object_list.size()])

	# Setup Objects Container
	if has_node("Renderer"):
		if objects_container: objects_container.queue_free()
		objects_container = Node2D.new()
		$Renderer.add_child(objects_container)

	if image_list.size() > 0:
		show_image_by_index(0)
	else:
		printerr("No images found!")
	if browse_views:
		show_view_by_index(0)

func show_image_by_index(idx: int):
	if idx < 0 or idx >= image_list.size():
		printerr("Invalid index: %d" % idx)
		return
	image_index = idx
	var img_info = image_list[idx]
	var img_data = resources.get_picture(img_info.id)
	print("Picture %d: %d bytes" % [img_info.id, img_data.size()])
	picture_label.text = "%s  —  Picture %d  (%d / %d)" % [current_game_dir.trim_suffix("/").get_file(),
		img_info.id, idx + 1, image_list.size()]
	picture_label.show()
	if img_data.is_empty():
		return
	var rep = resources.get_picture_image(img_info.id) if replace_images else null
	if rep:
		picture_label.text += "  —  replacement image"
	if mask_opt and mask_opt.selected == 1:
		picture_label.text += "  —  priority mask"
	if has_node("Renderer"):
		$Renderer.replacement_image = rep
		$Renderer.set_data(img_data)
		show_room_objects(img_info.id) # Show objects for this room
	else:
		printerr("  Renderer node not found!")

func show_room_objects(room_idx: int):
	if not objects_container: return
	objects_container.visible = not (has_node("Renderer") and $Renderer.show_priority)

	# Clear existing objects
	for child in objects_container.get_children():
		child.queue_free()
		
	var scaler = 1
	if has_node("Renderer"):
		scaler = $Renderer.display_scaler
		
	# Show inventory items/objects that start in this room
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
	if resources == null or not resources.has_view(view_id):
		return PackedByteArray()
	return resources.get_view_data(view_id)

## Show the picture's priority mask (priority bands and control lines) instead
## of the picture. Room objects are hidden meanwhile, they aren't part of it.
func set_show_mask(on: bool):
	if mask_opt:
		mask_opt.selected = 1 if on else 0
	if has_node("Renderer"):
		$Renderer.set_show_priority(on)
	if objects_container:
		objects_container.visible = not on
	if not browse_views:
		picture_label.text = picture_label.text.replace("  —  priority mask", "")
		if on:
			picture_label.text += "  —  priority mask"

## Switch the browser between pictures and view sprites
func set_browse_views(on: bool):
	browse_views = on
	if mode_opt:
		mode_opt.selected = 1 if on else 0
	view_browser.visible = on
	if mask_opt:
		mask_opt.disabled = on
	if has_node("Renderer"):
		$Renderer.visible = not on
	if on:
		show_view_by_index(view_index)
	elif not image_list.is_empty():
		show_image_by_index(image_index)

func show_view_by_index(idx: int):
	if resources == null or view_ids.is_empty():
		picture_label.text = "No views"
		return
	view_index = posmod(idx, view_ids.size())
	var nr = view_ids[view_index]
	var enhanced = has_node("Renderer") and $Renderer.use_enhanced_palette
	view_browser.show_view(resources, nr, enhanced, replace_images)
	picture_label.text = "%s  —  View %d  (%d / %d)  —  %d loops" % [current_game_dir.trim_suffix("/").get_file(),
		nr, view_index + 1, view_ids.size(), view_browser.loop_count]
	if view_browser.replaced:
		picture_label.text += "  —  replacement image"
	if view_browser.description != "":
		picture_label.text += "\n" + view_browser.description
	picture_label.show()

## Save what is on screen (browser, game or disk viewer) as a PNG under
## user://screenshots, named after the game and what is shown. While browsing
## views it saves the view's sprite sheet (AGIViewBrowser.sprite_sheet()) instead,
## and while browsing pictures only the picture area, without the UI.
func save_screenshot():
	var picture_only = not game_layer and not browse_views and not image_list.is_empty()
	if picture_only:
		# Hide the UI for one frame and crop the screen to the 160x168 picture area
		ui_layer.hide()
		await RenderingServer.frame_post_draw
	var img = get_viewport().get_texture().get_image()
	if picture_only:
		ui_layer.show()
		var r = $Renderer
		var size = Vector2(160, 168) * r.scale * r.display_scaler
		var rect = Rect2i(Vector2i(r.global_position.round()), Vector2i(size.round()))
		rect = rect.intersection(Rect2i(Vector2i.ZERO, img.get_size()))
		if rect.has_area():
			img = img.get_region(rect)
	DirAccess.make_dir_recursive_absolute(SCREENSHOT_DIR)
	var what = "screen"
	if game_layer:
		what = "game"
	elif browse_views and not view_ids.is_empty():
		# A sprite sheet of all the cels instead of the screen
		var sheet = view_browser.sprite_sheet()
		if sheet:
			img = sheet
			what = "view_%d_sheet" % view_ids[view_index]
	elif not image_list.is_empty():
		what = "picture_%d" % image_list[image_index].id
	var stamp = Time.get_datetime_string_from_system().replace(":", "-").replace("T", "_")
	var name = "%s_%s_%s.png" % [current_game_dir.trim_suffix("/").get_file().validate_filename(), what, stamp]
	var path = SCREENSHOT_DIR.path_join(name)
	var err = img.save_png(path)
	if err != OK:
		printerr("Screenshot failed (%d): %s" % [err, path])
		return
	print("Screenshot saved: ", ProjectSettings.globalize_path(path))
	if not game_layer:
		var keep = picture_label.text
		picture_label.text = "Screenshot saved: " + ProjectSettings.globalize_path(path)
		picture_label.show()
		get_tree().create_timer(2.5).timeout.connect(func():
			if picture_label.text.begins_with("Screenshot saved"):
				picture_label.text = keep)

func _input(event: InputEvent):
	if event is InputEventKey and event.pressed and not event.echo and event.keycode == KEY_F12:
		get_viewport().set_input_as_handled()
		# After this frame is drawn, so the label isn't in the picture
		await RenderingServer.frame_post_draw
		save_screenshot()
		return
	if game_layer:
		return # the game handles its own keys
	if file_dialog.visible:
		return
	if event is InputEventKey and event.pressed:
		if event.keycode == KEY_V and not event.echo:
			set_browse_views(not browse_views)
			get_tree().root.set_input_as_handled()
		elif event.keycode == KEY_P and not event.echo and not browse_views:
			set_show_mask(mask_opt.selected == 0)
			get_tree().root.set_input_as_handled()
		elif browse_views and event.keycode in [KEY_RIGHT, KEY_LEFT]:
			show_view_by_index(view_index + (1 if event.keycode == KEY_RIGHT else -1))
			get_tree().root.set_input_as_handled()
		elif image_list.is_empty():
			return
		elif event.keycode == KEY_RIGHT:
			show_image_by_index((image_index + 1) % image_list.size())
			get_tree().root.set_input_as_handled()
		elif event.keycode == KEY_LEFT:
			show_image_by_index(posmod(image_index - 1, image_list.size()))
			get_tree().root.set_input_as_handled()
