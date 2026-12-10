extends Node2D

var sprite: Sprite2D

# Standard AGI Palette (Index 0 is Black, but we handle transparency separately)
const AGI_PALETTE = [
	Color.BLACK,           # 0
	Color(0, 0, 0.66),     # 1
	Color(0, 0.66, 0),     # 2
	Color(0, 0.66, 0.66),  # 3
	Color(0.66, 0, 0),     # 4
	Color(0.66, 0, 0.66),  # 5
	Color(0.66, 0.33, 0),  # 6
	Color(0.66, 0.66, 0.66), # 7
	Color(0.33, 0.33, 0.33), # 8
	Color(0.33, 0.33, 1),  # 9
	Color(0.33, 1, 0.33),  # 10
	Color(0.33, 1, 1),     # 11
	Color(1, 0.33, 0.33),  # 12
	Color(1, 0.33, 1),     # 13
	Color(1, 1, 0.33),     # 14
	Color(1, 1, 1)         # 15
]

func _ready():
	if not sprite:
		_setup_sprite()

func _setup_sprite():
	sprite = Sprite2D.new()
	sprite.centered = false # AGI views are drawn from top-left of the cell
	sprite.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	add_child(sprite)

func set_data(view_data: PackedByteArray, loop_idx: int, cell_idx: int):
	if not sprite:
		_setup_sprite()
		
	# View header: [0-1] unknown, [2] loop count, [3-4] description offset,
	# [5..] u16 loop offsets
	if view_data.size() < 5: return

	var num_loops = view_data[2]
	if loop_idx >= num_loops: return
	if 5 + loop_idx * 2 + 1 >= view_data.size(): return

	# Get Loop Offset
	var loop_offset = view_data.decode_u16(5 + loop_idx * 2)
	if loop_offset >= view_data.size(): return
	
	# Get Cell Count and Offset
	var num_cells = view_data[loop_offset]
	if cell_idx >= num_cells: return
	
	if loop_offset + 2 + cell_idx * 2 >= view_data.size(): return
	var cell_offset = view_data.decode_u16(loop_offset + 1 + cell_idx * 2)
	var abs_cell_offset = loop_offset + cell_offset
	
	if abs_cell_offset + 3 >= view_data.size(): return
	
	# Cell Header
	var w = view_data[abs_cell_offset]
	var h = view_data[abs_cell_offset + 1]
	var flags = view_data[abs_cell_offset + 2]
	var trans_color_idx = flags & 0x0F # Low nibble is transparency color
	# Bit 7 set: cel is shared with loop ((flags >> 4) & 7) and must be drawn
	# mirrored when used from any other loop
	var mirrored = (flags & 0x80) != 0 and ((flags >> 4) & 0x07) != loop_idx
	
	# Validate dimensions before creating image
	if w <= 0 or h <= 0:
		printerr("Invalid cell dimensions: %dx%d" % [w, h])
		return
	
	var img = Image.create(w, h, false, Image.FORMAT_RGBA8)
	
	# RLE Decoding
	var ptr = abs_cell_offset + 3
	var x = 0
	var y = 0
	
	while y < h and ptr < view_data.size():
		var b = view_data[ptr]
		ptr += 1
		
		if b == 0: # End of row (0x00)
			x = 0
			y += 1
			continue
			
		var color_idx = (b >> 4) & 0x0F
		var count = b & 0x0F
		
		var color = AGI_PALETTE[color_idx]
		if color_idx == trans_color_idx:
			color = Color(0, 0, 0, 0) # Transparent
		
		for i in range(count):
			if x < w:
				img.set_pixel(x, y, color)
			x += 1

	if mirrored:
		img.flip_x()

	sprite.texture = ImageTexture.create_from_image(img)