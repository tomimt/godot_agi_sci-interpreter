# AGENTS.md

Guidance for AI coding agents working in this repository.

## What this is

A Godot 4 (GDScript) viewer/emulator for Sierra **AGI** (Adventure Game Interpreter, v2 and v3) game resources. Right now it:

- reads `PICDIR` / `VIEWDIR` / `OBJECT` and pulls resources out of `VOL.n` files
- renders AGI **PICTURE** resources (vector drawing commands) to an `Image`, with optional high-res "smooth" upscaling
- decodes AGI **VIEW** cels (RLE) and draws them as sprites over the picture
- lets you browse pictures with ←/→ and switch scaler (1x/2x/4x) and palette (original EGA / "enhanced")
- if "Select Game Folder" points at Apple II disk images (`.dsk`/`.do`/`.nib`) or Atari 8-bit images (`.atr`), opens a picture viewer for Sierra's **Hi-Res Adventure #6: The Dark Crystal** (Apple or Atari) or **Hi-Res Adventure #4: Ulysses and the Golden Fleece** (Apple) instead (`adl/`). It shows the title screens and all room pictures, with each room's description (Ulysses also has shared and item pictures).
- **Start Game** runs the game itself through a LOGIC interpreter (`agi/`): rooms, ego movement, animated objects, the text parser, menus, inventory and message windows

In the picture browser, room objects are placed by heuristics, not by game logic. Game sound is either PC speaker (first voice only) or Tandy (three voices plus noise), chosen in the browser before Start Game. Save/restore uses 12 slots per game in `user://saves/<game id>/slotN.sav`. Each file is a Godot `store_var` header plus the state; the picture is stored as a replay log (`_pic_log`), not as pixels, so restore rebuilds it, hi-res version included. If you add interpreter state that must survive a restore, add it to `_save_state()`/`_load_state()` and bump `SAVE_VERSION`. The game uses the browser's scaler setting for pictures only: with 2x/4x the picture is drawn smoothed at that resolution, while sprites stay at the original resolution. Text stays as the 8×8 bitmap font unless the browser's "Hi-res text" checkbox is on (see `AGIGame`).

## Environment

- Engine: **Godot 4.7**, renderer **GL Compatibility** (`project.godot`). Use Godot 4 APIs only (`FileAccess`, `Image.create`, `PackedByteArray.decode_u16`, typed arrays, and so on).
- Main scene: `main.tscn`, a `Node2D` with `Main.gd` and a child `Renderer` (`Sprite2D` with `AGIPictureRenderer.gd`).
- No build step, test suite, linter or CI. You check a change by running the project in the Godot editor (F5) and watching the Output panel; the code logs heavily with `print`/`printerr`.
- Headless checks: `Godot_v4.7.2-stable_win64_console.exe --headless --path . -s some_script.gd` with a `SceneTree` script that creates `AGIResources` + `AGIInterpreter`, calls `tick()`/`push_key()` and saves `render_screen()` as an image. After adding a new `class_name`, run `--headless --editor --quit --path .` once to refresh the class cache, or the script may hang. Wrap runs in a timeout. To screenshot the real window, drop `--headless`, and `await RenderingServer.frame_post_draw` before `get_viewport().get_texture().get_image()`.
- Platform is Windows. Keep line endings and UTF-8 as set by `.gitattributes` / `.editorconfig`.

## Game data

- `agi_data/` holds a real AGI game's files (`PICDIR`, `VIEWDIR`, `LOGDIR`, `SNDDIR`, `OBJECT`, `WORDS.TOK`, `VOL.0`–`VOL.2`, …). It is the default load path (`res://agi_data`).
- It is **gitignored on purpose** (copyrighted game data). Never commit it, and don't copy its bytes into source or docs.
- The "Select Game Folder" button loads any other AGI v2 or v3 game directory from disk at runtime, including a folder of Amiga `.adf` disk images (files are read straight from the images).

## Files

| File | Role |
|---|---|
| `Main.gd` | Entry point. Builds the UI in code (no UI scenes), opens the game folder with `AGIResources` (`resources`), hands picture bytes to `$Renderer.set_data()`, spawns `AGIView` nodes for ego (view 0) and room objects, and handles ←/→ navigation. |
| `AGIPictureRenderer.gd` | Picture browser's renderer (`Sprite2D`). Runs `AGIPictureDecoder` (1x) or `AGIHiresPicture` (2x/4x), turns the index buffers into `image` (visual) and `priority_image` with the chosen palette, plus click-to-inspect debug tooling. |
| `AGIView.gd` | `Node2D` that decodes one VIEW loop/cel into a `Sprite2D` texture. Has its own copy of the EGA palette. |
| `AGIReader.gd` | Small little-endian `FileAccess` wrapper (`class_name AGIReader`). **Unused at the moment**: `Main.gd` reads files directly. |
| `agi/AGIResources.gd` | `class_name AGIResources`. Opens a game dir: directory files, cached `VOL.n` reads (v2), or for v3 (`version = 3`, found by `find_v3_dir()`) one `<prefix>DIR` (Amiga: `dirs`, no prefix) with four u16 offsets to the logic/picture/view/sound sections and `<prefix>VOL.n` volumes with 7-byte headers and compressed resources (`lzw_expand()`, `unpack_v3_picture()`; LZW-compressed logics keep plain-text messages), files from `.adf` images through `AmigaDisk` (`is_amiga()`: OBJECT entries are padded to 4 bytes), `get_logic` (code + decrypted messages), `get_view` (decoded, pre-mirrored cels), `get_picture`, OBJECT names/rooms, WORDS.TOK dictionary. |
| `agi/AGIOpcodes.gd` | Tables of v2 action commands (`COMMANDS`) and test commands (`TESTS`) as `[name, argtypes]`, from ScummVM `opcodes.cpp`. |
| `agi/AGIInterpreter.gd` | `class_name AGIInterpreter` (~2300 lines). The game VM, following ScummVM's `interpretCycle`: logic execution with an explicit call stack (`_stack_logic`/`_stack_ip`) so blocking commands (print, menus, get.string, …) suspend and resume on a later `tick()`. Also motion, collision, priority/control lines, sprite compositing, text windows, status line, parser, menus, inventory. Output: `render_screen()` returns a 320×200 palette-index buffer. Input: `push_key(code)` with PC BIOS key codes (`AGI_KEY_*`). |
| `agi/AGIPictureDecoder.gd` | `class_name AGIPictureDecoder`. Pixel-exact picture decoder into 160×168 index buffers (the `_c_*` functions). Used by the interpreter and by the classic renderer path. |
| `agi/AGIHiresPicture.gd` | `class_name AGIHiresPicture`, extends `AGIPictureDecoder`. Runs the exact decode and, through hooks on `_c_put`/`_c_line`/`_c_fill`/line and plot commands, also draws a `scale`× visual index buffer `hi_buf` with smoothed lines. Used by the browser at 2x/4x and by the game when `hires_scale > 1`. |
| `agi/AGISound.gd` | `class_name AGISound`. Synthesizer for AGI v2 SOUND resources (SN76496 layout: 4 voices, 5-byte notes, durations in 1/60 s). `Mode.PC_SPEAKER` plays voice 0 at fixed volume and `Mode.TANDY` plays all voices with attenuation and an LFSR noise channel. `mix(frames)` renders audio and `advance(seconds)` steps silently. `finished` is raised when a sound ends. The interpreter sets var 22 to 1 (PC) or 3 (Tandy). `AGIGame` feeds an `AudioStreamGenerator` from `mix()`; with the dummy audio driver, the interpreter advances the sound itself. |
| `agi/AmigaDisk.gd` | `class_name AmigaDisk`. Reads files from Amiga `.adf` images (AmigaDOS OFS/FFS, 512-byte blocks, root block at the middle of the disk). `load_files(dir)` returns every file on the folder's images by lowercase name; when disks share a name, the image with the fewest `[...]` dump tags wins. |
| `agi/AGIFont.gd` | 8×8 bitmap font (public domain `font8x8_basic`; bit 0 = leftmost pixel). |
| `agi/AGIGame.gd` | `class_name AGIGame` (`Control`). Hosts a running game: ticks the interpreter, uploads the index buffer as an R8 texture colored by a palette shader, keeps 4:3, maps Godot key events to AGI codes. Emits `game_exited` on quit. With `hires_text`, the interpreter (`hires_text`) draws only the cell backgrounds of printable ASCII characters and lists them in `text_glyphs` (top-left fb index → `Vector2i(char, fg)`); boxes drawn later erase the characters they cover. The inner `TextOverlay` control draws them with a monospace `SystemFont` (Consolas and similar), sized to the cell and stretched up to 1.5× wide. `Main.start_game()` puts it on a `CanvasLayer` and hides the browser UI. |
| `adl/A2Disk.gd` | `class_name A2Disk`. Apple II 140 KB disk image as a linear DOS-ordered buffer. Reads `.dsk`/`.do` directly and decodes `.nib` (6-and-2 GCR, physical → DOS sector order). `read(track, sector, offset, nsect)` behaves like ScummVM's `DiskImage::createReadStream`. `read_limited(..., limit)` uses only sectors 0..limit-1 of each track (13-sector games on 16-sector images, ScummVM's `sectorLimit`). Also provides `volume` (from the address fields) and `catalog()`. |
| `adl/A2Hires.gd` | `class_name A2Hires`. Apple II hi-res screen (280×192, linear 40 bytes/row, bit 7 = color group) plus the Hi-Res Adventure vector picture interpreter: a port of ScummVM `engines/adl/graphics.h` `GraphicsMan_v2/v3` and `Display_A2`. Opcodes `E0`–`E5`, `F0`–`F7`, `FF`; x coordinates are stored halved. `to_image(rows, mixed)` approximates NTSC colors. Fill pixels are tagged in `fill_mask` (pattern + 1, cleared by `put_pixel`), so with `mixed = true` a dithered fill is drawn as one solid color. That color, `pattern_mix_color()`, is the average NTSC color of the pattern, computed with `NTSC_BASIS` (4 phase weights fitted to the 16-color palette). Lone line dots keep their pure artifact color. `fill_version` picks the fill: 3 (default, `GraphicsMan_v3`, Dark Crystal) or 2 (`GraphicsMan_v2`, Ulysses: the seed pixel's bit decides whether lit or unlit pixels are filled). |
| `adl/A8Disk.gd` | `class_name A8Disk`. Atari 8-bit ATR image (16-byte header, 1-based sectors, 128 bytes; on double density the first three are still 128). `data` is everything after the header; `sector(n)`, `read_sectors(first, count)`. |
| `adl/A8Hires.gd` | `class_name A8Hires`. The Atari version's screen (ANTIC mode F, 320×192, 1 bpp, bit 7 = leftmost; in pictures a set bit is dark) and its picture drawing. This is a transliteration of the game's 6502 code (`$6BD0`–`$71FC` once loaded). Lines are Applesoft's HGLIN, and fills are a byte-wise scanline fill. It was checked to match the original pixel for pixel on all 196 pictures, by running the game in a 6502 emulator. Same byte codes as the Apple, but x = 2·x + 20 + `phase`; pens/fills are 4×2 bit patterns (`PEN_PATTERNS`, `FILL_PATTERNS`; pens `00`/`FF` are solid). A pen byte inside a command only sets the color for the next command, and the following bytes keep feeding the open one. `from_packed()` decodes the run-length title screens. `to_image(_, mixed)` crops to the framed picture: lone light pixels at odd x are blue and at even x orange. `tags` drives mixed colors (fills and patterned pens) through `A2Hires.ntsc_color`. |
| `adl/ADLHiRes6.gd` | `class_name ADLHiRes6`. Reads The Dark Crystal (ScummVM `hires6.cpp`, `adl_v2/v4.cpp`). Disks are identified by volume: 0 = boot disk (found by its catalog), 3/4/5 = data disks with no catalog. It loads the 3 intro screens and three regions (7 blocks each, located through tables on the boot disk; data pointers are track/sector/offset/count, relative to the region start). `entries` lists everything to browse. With `.atr` files it reads the Atari version (`platform = "atari"`). Side 1A (boot record loading at `$0480`) holds 3 packed titles (`ATARI_TITLES`). Sides 1B–3B are five regions, identified by byte 127 of sector 1 (3–7). Each side's 7 blocks are found by scanning for the header chain, and pointers are offsets in 256-byte sectors from `ATARI_DATA_BASE` (byte 2688). `render()` returns an `A2Hires` or an `A8Hires`. |
| `adl/ADLHiRes4.gd` | `class_name ADLHiRes4`. Reads Ulysses and the Golden Fleece (ScummVM `hires4.cpp`, `HiRes4Engine_v1_0` layout; the tested dump is a DOS 3.3 conversion whose hashes differ from ScummVM's). `detect(dir)` looks for the "ULYSSES" intro text on side A. Side A tables are read with `read_limited(..., 13)`; their 4-byte pointers (track, sector, offset, sectors) point into side B. Entries: room pictures (164 rooms, 14-byte records, numbered from 1; room 121 doesn't exist), shared pictures, and 41 item pictures (first byte skipped, drawn at (60, 70)). `render()` returns an `A2Hires` with `fill_version = 2`. Room 93 picture 76 runs into text after about 100 bytes on this dump, so it draws only partly. |
| `adl/ADLUpscale.gd` | `class_name ADLUpscale`. The 2x/4x picture upscaler, the Dark Crystal counterpart of `AGIHiresPicture`. `A2Hires`/`A8Hires` record every line command as a polyline (`polylines`), and `line_id` stores, per pixel, which polyline drew it last; fills reset it to 0. `render()` builds the result in four steps. First, it nearest-resizes the exact picture: `to_image(..., plain = true)` gives untagged pixels no artifact fringes. Second, it redraws the polylines with a one-pixel pen, as Catmull-Rom curves for strokes and straight for corners. Third, a curve may only paint next to low-res pixels its polyline still owns. Last, it fills what remains of the old line blocks by a breadth-first spread from the neighbouring areas. It takes about 0.1 s at 2x and 0.2 s at 4x per picture. |
| `adl/ADLViewer.gd` | `class_name ADLViewer` (`Control`). The picture browser: ←/→, PgUp/PgDn, Home/End, C (or the dropdown) toggles "Dots" / "Mixed colors" (`static var mixed_colors`), S (or the dropdown) cycles 1x/2x/4x (`static var picture_scale`, which `Main.open_disk_viewer()` sets from the browser's scaler the same way the AGI game does). At 2x/4x pictures go through `to_hires_image()`, while title screens stay as they are. Esc/Back emits `closed`. The game reader is `ADLHiRes4` if `ADLHiRes4.detect()` finds Ulysses, otherwise `ADLHiRes6`; both provide `entries`, `errors`, `platform`, `open()` and `render()`. `Main.open_disk_viewer()` shows it on the game layer. |
| `main.tscn*.tmp` | Godot editor temp files. Ignore them and don't edit them. |

## AGI format notes (as implemented)

- **Directory entries** (`PICDIR`, `VIEWDIR`, …): 3 bytes each. `vol = b1 >> 4`, `offset = ((b1 & 0x0F) << 16) | (b2 << 8) | b3`. `vol == 15 && offset == 0xFFFFF` means the slot is empty. The entry index is the resource id.
- **VOL resource header**: 5 bytes: signature `0x1234` (u16), vol number (u8), length (u16 LE). v3 adds a u16 packed length (7 bytes). If bit 7 of the vol byte is set, it's a picture whose color byte after `F0`/`F2` is stored as one nibble. Otherwise, if the lengths differ, it's LZW (9 to 11 bit codes, LSB first, `0x100` reset, `0x101` end).
- **OBJECT**: XOR-encrypted with `"Avis Durgan"`. Header: u16 offset of the names section, then u8 max animated objects. Then 3-byte entries `[name_lo, name_hi, room]`.
- **PICTURE opcodes** (`AGIPictureDecoder.decode`): `F0` visual color, `F1` visual off, `F2` priority color, `F3` priority off, `F4` Y-corner, `F5` X-corner, `F6` absolute lines, `F7` relative lines, `F8` flood fill, `F9` pen size/style, `FA` plot, `FF` end. Bytes ≥ `0xF0` are always opcodes. Argument parsers stop as soon as they meet one.
- Picture is **160×168** logical pixels (`WIDTH`, `AGI_HEIGHT`). The image buffer is 160×200 (`HEIGHT`). Fills are clamped to row 168.
- **VIEW**: header is `[0-1]` unknown, `[2]` loop count, `[3-4]` description offset, then u16 loop offsets **from byte 5**. Each loop has a cel count plus u16 cel offsets relative to the loop. A cel is `w, h, flags` (low nibble = transparent color; bit 7 = mirrored, with bits 4-6 naming the loop that owns the cel, so draw it flipped when used from another loop), then RLE bytes `(color << 4) | run`, with `0x00` ending a row.

## Renderer architecture (AGIPictureRenderer.gd)

- `set_data(bytes)` bumps `current_render_id` and awaits `render_image()`. Long loops check `render_id != current_render_id` so they can abort when new data arrives. Keep that check in any new long-running loop.
- There are two render paths in `render_image()`:
  - **Classic** (`_render_classic`, the `_c_*` functions): a pixel-exact port of the original interpreter (ScummVM `engines/agi/picture.cpp`). It works on index buffers `vis_buf`/`pri_buf` (160×168) and also tags `pixel_mask` for the debug tools. It is the reference for correct output. Keep it faithful and don't add heuristics here. Result goes through `_buffer_to_image`, then a nearest-neighbour upscale.
  - **High-res** (`smooth_curves && scaler > 1`): `AGIHiresPicture`. It works on index buffers, not `Image`s, which keeps it fast (about 0.3 s at 2x, 0.8 s at 4x for a KQ1 picture). How it works:
    - Lines are the command's polyline plus centripetal Catmull-Rom curves, split at corners (turns over 40°, or over 20° next to a segment of 8+ low-res pixels) so straight edges stay straight, drawn with a square pen `LINE_WIDTH[scale]` wide and centered on the low-res pixel.
    - Brush plots are the exact low-res brush drawn as blocks.
    - A hi-res fill runs only when the exact fill does. It may only spread into hi-res pixels whose low-res pixel got the same color or is a line pixel (`pixel_mask`), which stops leaks through gaps in smoothed lines.
    - At the end, any hi-res white pixel whose low-res pixel isn't white is patched from `vis_buf`.
    - The priority screen is the upscaled `pri_buf`.
- **Game mode**:
  - `AGIInterpreter` keeps the exact buffers for logic, and the hi-res picture only for display (`pic_hi` → `shown_hi` on show.pic).
  - `render_screen()` writes `HIRES_MARK` (16) where the game area still shows the bare picture: the composite pixel equals `shown_raw`, the picture before add.to.pic.
  - `AGIGame`'s shader takes those pixels from the hi-res texture.
- AGI semantics: visual starts **white (15)** and priority starts **red (4)**. A visual fill only spreads over white, fills with white do nothing, and black is a normal color (both fill and boundary). The `F9` byte: `0x20` = splatter (adds a pattern byte before each `FA` point), `0x10` = square brush, `& 7` = size. Lines use AGI's own stepping (`_c_line`), not Bresenham, with endpoints clamped to 159×167.
- Verify fills against a screenshot of the original game. KQ1 picture 1 (first room) matches pixel-exact in classic mode except for animated objects (flags, alligators, ego). Test at every scaler setting.
- `get_agi_color(i)` chooses `AGI_PALETTE` or `AMIGA_PALETTE` based on `use_enhanced_palette`. Always go through it rather than indexing a palette directly.
- `Main.gd` drives the renderer through public fields (`scaler`, `auto_scaling`, `use_enhanced_palette`, `drawing_commands`) and re-calls `set_data()` to re-render. Keep those names stable or update both files.
- Debug helpers: left-click logs pixel/mask info (`enable_click_logging`), plus `highlight_invisible_lines`, `count_invisible_lines()`, `analyze_pixel_region()`.

## Conventions

- GDScript with tabs, `snake_case` functions and vars, `UPPER_SNAKE` constants, and a leading `_` for internal helpers. Typed signatures are used where practical (`-> int`, `Array[Vector2i]`).
- Opcode handlers have the form `func draw_xxx(index: int) -> int` and return the index of the next unread byte.
- Bounds-check every `PackedByteArray` access. Game data is often slightly malformed, and an out-of-range read should log and bail, not crash.
- Some older comments are in Finnish. That's fine, and new comments go in English.
- UI is built in code inside `Main.setup_ui()`. Don't add `.tscn` UI unless asked.
- Commit messages are short, lowercase, imperative-ish summaries (for example `lr flood fills`, `scale fill fix`).

## Useful references

- AGI Specs (Peter Kelly et al.), the canonical description of PICTURE, VIEW, LOGIC, OBJECT and WORDS.TOK formats.
- ScummVM's AGI engine (`engines/agi/picture.cpp`, `view.cpp`) is the reference for exact original drawing and fill behaviour.
