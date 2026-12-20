extends Node2D

var image_list = []
var resources: AGIResources # the loaded game's resources (v2 or v3)
var image_index = 0
var current_game_dir = "res://agi_data"
var file_dialog: FileDialog
var ui_layer: CanvasLayer
var game_layer: CanvasLayer # holds the running AGIGame, if any
var sound_mode := AGISound.Mode.TANDY # sound for the game: PC speaker or Tandy
var sound_choice := 1 # Game sound dropdown: 0 PC speaker, 1 Tandy, 2 AdLib, 3 Sound Blaster, 4 General MIDI (SCI only)
var sound_opt: OptionButton
var soundfont_path := "" # SoundFont (.sf2) for General MIDI, kept in SETTINGS_FILE
var soundfont_btn: Button
var soundfont_dialog: FileDialog
const SETTINGS_FILE = "user://settings.cfg"
var hires_text := false # game text drawn with a scalable font
var replace_images := false # pictures and views from hr_views/picture_<nr>.*, view_<nr>.* when present
var picture_label: Label # shows which picture the browser is on
var browse_views := false # browse VIEW resources (animated loops) instead of pictures
var view_ids: Array = [] # view numbers present in the game
var view_index := 0
var view_browser: AGIViewBrowser
var mode_opt: OptionButton
var mask_opt: OptionButton
var start_btn: Button
var dither_opt: OptionButton # SCI: "Dithered" / "Mixed colors"
var video_opt: OptionButton # SCI: display mode in the game (SCIVideo.Mode), offered per the game's drivers
var video_choice := SCIVideo.Mode.EGA
const SCREENSHOT_DIR = "user://screenshots"
const RECENT_FILE = "user://recent_games.cfg"
const RECENT_MAX = 10
const RECENT_CLEAR_ID = 1000 # menu ids past the list entries
const RECENT_EMPTY_ID = 1001
var recent_games: Array = [] # most recently opened game folders first
var recent_btn: MenuButton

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

	# Quick list of the game folders opened before
	recent_btn = MenuButton.new()
	recent_btn.text = "Recent ▾"
	recent_btn.flat = false
	recent_btn.tooltip_text = "Open a game folder you have opened before"
	recent_btn.get_popup().id_pressed.connect(_on_recent_pressed)
	bar.add_child(recent_btn)
	_load_recent()

	mode_opt = OptionButton.new()
	mode_opt.add_item("Pictures")
	mode_opt.add_item("Views")
	mode_opt.tooltip_text = "Browse room pictures or view sprites (V). F12 saves a screenshot."
	mode_opt.item_selected.connect(func(idx): set_browse_views(idx == 1))
	_add_labeled(bar, "Browse:", mode_opt)

	mask_opt = OptionButton.new()
	mask_opt.add_item("Picture")
	mask_opt.add_item("Priority mask")
	mask_opt.add_item("Control mask")
	mask_opt.tooltip_text = "Show the picture or one of its masks. Priority: what is in front of what (AGI: colors 0-3 are control lines). Control: where the game reacts (AGI: black blocks, blue water, green and cyan triggers). P cycles."
	mask_opt.item_selected.connect(func(idx): set_mask(idx))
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

	# SCI only: dithered two-color pixels as a checkerboard or as one mixed color
	dither_opt = OptionButton.new()
	dither_opt.add_item("Dithered")
	dither_opt.add_item("Mixed colors")
	dither_opt.tooltip_text = "SCI pictures: show dithered colors as the original checkerboard, or blend each pair into one color (C)"
	dither_opt.item_selected.connect(func(idx): set_mixed_colors(idx == 1))
	_add_labeled(bar, "Colors:", dither_opt)
	dither_opt.get_parent().hide()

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
	file_dialog.dir_selected.connect(open_game_folder)
	canvas.add_child(file_dialog)

	# Settings that only apply when the game runs
	sound_opt = OptionButton.new()
	sound_opt.tooltip_text = "Game sound: PC speaker (one voice), Tandy (three voices), and for SCI games with AdLib music AdLib (nine FM voices) or Sound Blaster (AdLib plus digitized sound effects), or General MIDI played on a SoundFont (.sf2) you choose"
	sound_opt.item_selected.connect(func(idx):
		sound_choice = sound_opt.get_item_id(idx)
		sound_mode = AGISound.Mode.PC_SPEAKER if sound_choice == 0 else AGISound.Mode.TANDY
		soundfont_btn.visible = sound_choice == 4
		if sound_choice == 4 and not FileAccess.file_exists(soundfont_path):
			soundfont_dialog.popup_centered()
	)
	_add_labeled(bar, "Game sound:", sound_opt)
	# SCI only: the game's display, EGA or a mode the game folder has a driver for
	video_opt = OptionButton.new()
	video_opt.tooltip_text = "SCI game graphics: EGA, or CGA (4 colors), CGA black & white or Hercules (amber or green) through the game's own driver files (CGA320C.DRV, CGA320BW.DRV or CGA320M.DRV, HERCMONO.DRV). SCI0's MCGA looks the same as EGA."
	video_opt.item_selected.connect(func(idx): video_choice = video_opt.get_item_id(idx))
	_add_labeled(bar, "Graphics:", video_opt)
	video_opt.get_parent().hide()
	# General MIDI plays on a SoundFont the user picks once
	soundfont_btn = Button.new()
	soundfont_btn.text = "SoundFont..."
	soundfont_btn.hide()
	soundfont_btn.pressed.connect(func(): soundfont_dialog.popup_centered())
	bar.add_child(soundfont_btn)
	soundfont_dialog = FileDialog.new()
	soundfont_dialog.file_mode = FileDialog.FILE_MODE_OPEN_FILE
	soundfont_dialog.access = FileDialog.ACCESS_FILESYSTEM
	soundfont_dialog.filters = PackedStringArray(["*.sf2 ; SoundFont"])
	soundfont_dialog.title = "Select a General MIDI SoundFont"
	soundfont_dialog.size = Vector2(600, 500)
	soundfont_dialog.file_selected.connect(func(path):
		soundfont_path = path
		_save_settings()
		_update_soundfont_button()
	)
	soundfont_dialog.canceled.connect(func():
		# No SoundFont: back to Tandy
		if sound_choice == 4 and not FileAccess.file_exists(soundfont_path):
			sound_choice = 1
			soundfont_btn.hide()
			sound_opt.select(sound_opt.get_item_index(1))
	)
	canvas.add_child(soundfont_dialog)
	_load_settings()
	_update_sound_options(false)

	var text_check = CheckBox.new()
	text_check.text = "Hi-res text"
	text_check.tooltip_text = "Draw the game's text with a smooth font instead of the 8x8 bitmap font"
	text_check.button_pressed = hires_text
	text_check.toggled.connect(func(on): hires_text = on)
	_dark_backdrop(text_check)
	bar.add_child(text_check)

	start_btn = Button.new()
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

## Open a game folder: an AGI or SCI game in the browser, or Apple II / Atari
## disk images of a Hi-Res Adventure in the disk viewer. Opened games go to the
## Recent list.
func open_game_folder(path: String) -> void:
	# Apple II disk images (Sierra Hi-Res Adventure): open the picture viewer
	if not ADLHiRes6.find_disk_images(path).is_empty():
		_add_recent(path)
		open_disk_viewer(path)
		return
	current_game_dir = path
	image_list.clear()
	image_index = 0
	view_index = 0
	try_load_images()
	if resources != null:
		_add_recent(path)

## Read the Recent list from RECENT_FILE
func _load_recent() -> void:
	var cfg = ConfigFile.new()
	recent_games = []
	if cfg.load(RECENT_FILE) == OK:
		for p in cfg.get_value("recent", "folders", []):
			if p is String and not p in recent_games:
				recent_games.append(p)
	_update_recent_menu()

func _save_recent() -> void:
	var cfg = ConfigFile.new()
	cfg.set_value("recent", "folders", recent_games)
	if cfg.save(RECENT_FILE) != OK:
		printerr("Could not save the recent games list to %s" % RECENT_FILE)

## Put path first in the Recent list
func _add_recent(path: String) -> void:
	if path.begins_with("res://"):
		return
	path = path.trim_suffix("/").trim_suffix("\\")
	recent_games.erase(path)
	recent_games.push_front(path)
	recent_games.resize(mini(recent_games.size(), RECENT_MAX))
	_save_recent()
	_update_recent_menu()

## Rebuild the Recent menu: entry i is recent_games[i], then "Clear list"
func _update_recent_menu() -> void:
	if recent_btn == null:
		return
	var popup = recent_btn.get_popup()
	popup.clear()
	for i in recent_games.size():
		var p: String = recent_games[i]
		popup.add_item("%s   (%s)" % [p.get_file(), p.get_base_dir()], i)
		popup.set_item_tooltip(popup.get_item_index(i), p)
	if recent_games.is_empty():
		popup.add_item("(no games opened yet)", RECENT_EMPTY_ID)
		popup.set_item_disabled(popup.get_item_index(RECENT_EMPTY_ID), true)
	else:
		popup.add_separator()
		popup.add_item("Clear list", RECENT_CLEAR_ID)

func _on_recent_pressed(id: int) -> void:
	if id == RECENT_CLEAR_ID:
		recent_games.clear()
		_save_recent()
		_update_recent_menu()
		return
	if id < 0 or id >= recent_games.size():
		return
	var path: String = recent_games[id]
	if not DirAccess.dir_exists_absolute(path):
		printerr("Game folder not found, removed from the Recent list: %s" % path)
		recent_games.remove_at(id)
		_save_recent()
		_update_recent_menu()
		return
	open_game_folder(path)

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
	if game_layer or resources == null:
		return
	if resources.engine == "sci":
		start_sci_game()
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

## Run an SCI0 game (sci/SCIGame.gd); Shift+Esc returns to the browser
func start_sci_game():
	game_layer = CanvasLayer.new()
	game_layer.layer = 10
	add_child(game_layer)
	var game = SCIGame.new()
	game.game_dir = current_game_dir
	game.sound_device = sci_sound_device()
	SCISound.soundfont_path = soundfont_path
	game.hires_text = hires_text
	game.replace_pictures = replace_images
	game.replace_views = replace_images
	game.video_mode = sci_video_mode()
	if has_node("Renderer"):
		game.use_enhanced_palette = $Renderer.use_enhanced_palette
		game.mixed_colors = $Renderer.sci_mixed_colors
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
	var sci = SCIResources.is_sci_dir(current_game_dir)
	resources = SCIResources.new() if sci else AGIResources.new()
	if has_node("Renderer"):
		$Renderer.engine = "sci" if sci else "agi"
	if dither_opt:
		dither_opt.get_parent().visible = sci
	_update_video_options(sci)
	if start_btn:
		start_btn.disabled = false
		start_btn.tooltip_text = "Run the game (SCI support is in progress; Shift+Esc returns here)" if sci else "Run the game with these settings"
	if not (sci or AGIResources.is_game_dir(current_game_dir)) or not resources.open(current_game_dir):
		printerr("No AGI or SCI game found in: %s" % current_game_dir)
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
	print("Loaded %d pictures, %d views" % [image_list.size(), view_ids.size()])
	_update_sound_options(sci and SCISound.has_adlib(resources), sci and SCISound.has_midi(resources))

	if image_list.size() > 0:
		show_image_by_index(0)
	else:
		printerr("No images found!")
	if browse_views:
		show_view_by_index(0)

## The Graphics choices of an SCI game: EGA and the modes its folder has drivers
## for. The choice is kept; where it isn't offered, EGA is shown.
func _update_video_options(sci: bool) -> void:
	if video_opt == null:
		return
	video_opt.get_parent().visible = sci
	video_opt.clear()
	var modes = SCIVideo.available(current_game_dir) if sci else [SCIVideo.Mode.EGA]
	for m in modes:
		video_opt.add_item(SCIVideo.NAMES[m], m)
	video_opt.select(video_opt.get_item_index(video_choice if video_choice in modes else SCIVideo.Mode.EGA))

## The Graphics mode to run the shown SCI game in
func sci_video_mode() -> SCIVideo.Mode:
	if video_opt == null or video_opt.selected < 0:
		return SCIVideo.Mode.EGA
	return video_opt.get_item_id(video_opt.selected) as SCIVideo.Mode

## The Game sound choices: AdLib and Sound Blaster only for SCI games that have
## AdLib instruments, General MIDI for SCI games with MT-32 or GM instrument
## data. The choice is kept; where it isn't offered, Tandy is shown.
func _update_sound_options(adlib: bool, midi := false) -> void:
	if sound_opt == null:
		return
	sound_opt.clear()
	sound_opt.add_item("PC speaker", 0)
	sound_opt.add_item("Tandy 3-voice", 1)
	if adlib:
		sound_opt.add_item("AdLib", 2)
		sound_opt.add_item("Sound Blaster", 3)
	if midi:
		sound_opt.add_item("General MIDI", 4)
	var offered = sound_choice < 2 or (adlib and sound_choice < 4) or (midi and sound_choice == 4)
	var shown = sound_choice if offered else 1
	sound_opt.select(sound_opt.get_item_index(shown))
	soundfont_btn.visible = shown == 4

func _load_settings() -> void:
	var cfg = ConfigFile.new()
	if cfg.load(SETTINGS_FILE) == OK:
		soundfont_path = cfg.get_value("sound", "soundfont", "")
	_update_soundfont_button()

func _save_settings() -> void:
	var cfg = ConfigFile.new()
	cfg.load(SETTINGS_FILE)
	cfg.set_value("sound", "soundfont", soundfont_path)
	if cfg.save(SETTINGS_FILE) != OK:
		printerr("Could not save settings to %s" % SETTINGS_FILE)

func _update_soundfont_button() -> void:
	if soundfont_btn:
		soundfont_btn.tooltip_text = "SoundFont for General MIDI: %s" % (soundfont_path if soundfont_path != "" else "none chosen")

## The SCI sound device for the current choice
func sci_sound_device() -> SCISound.Mode:
	var adlib = resources != null and resources.engine == "sci" and SCISound.has_adlib(resources)
	match sound_choice:
		0: return SCISound.Mode.PC_SPEAKER
		2: return SCISound.Mode.ADLIB if adlib else SCISound.Mode.PCJR
		3: return SCISound.Mode.SOUND_BLASTER if adlib else SCISound.Mode.PCJR
		4:
			var midi = resources != null and resources.engine == "sci" and SCISound.has_midi(resources)
			if midi and FileAccess.file_exists(soundfont_path):
				return SCISound.Mode.MIDI
	return SCISound.Mode.PCJR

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
	if mask_opt and mask_opt.selected > 0:
		picture_label.text += MASK_LABELS[mask_opt.selected]
	if has_node("Renderer"):
		$Renderer.replacement_image = rep
		$Renderer.set_data(img_data)
	else:
		printerr("  Renderer node not found!")

const MASK_LABELS = ["", "  —  priority mask", "  —  control mask"]

## Show the picture (0), its priority mask (1) or its control mask (2)
func set_mask(mode: int):
	if mask_opt:
		mask_opt.selected = mode
	if has_node("Renderer"):
		$Renderer.set_mask(mode)
	if not browse_views:
		for l in MASK_LABELS:
			if l != "":
				picture_label.text = picture_label.text.replace(l, "")
		picture_label.text += MASK_LABELS[mode]

## Switch the browser between pictures and view sprites
## SCI pictures: dithered colors as a checkerboard (false) or mixed (true)
func set_mixed_colors(on: bool):
	dither_opt.selected = 1 if on else 0
	if not has_node("Renderer") or $Renderer.sci_mixed_colors == on:
		return
	$Renderer.sci_mixed_colors = on
	if not $Renderer.drawing_commands.is_empty():
		$Renderer.set_data($Renderer.drawing_commands)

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
		var size = Vector2(r.pic_size()) * r.scale * r.display_scaler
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
			set_mask((mask_opt.selected + 1) % 3)
			get_tree().root.set_input_as_handled()
		elif event.keycode == KEY_C and not event.echo and not browse_views and resources and resources.engine == "sci":
			set_mixed_colors(dither_opt.selected == 0)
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
