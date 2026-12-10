# AGENTS.md

Guidance for AI coding agents working in this repository.

## What this is

A Godot 4 (GDScript) viewer/emulator for Sierra **AGI** (Adventure Game Interpreter, v2) game resources. Right now it:

- reads `PICDIR` / `VIEWDIR` / `OBJECT` and pulls resources out of `VOL.n` files
- renders AGI **PICTURE** resources (vector drawing commands) to an `Image`, with optional high-res "smooth" upscaling
- decodes AGI **VIEW** cels (RLE) and draws them as sprites over the picture
- lets you browse pictures with ←/→ and switch scaler (1x/2x/4x) and palette (original EGA / "enhanced")
- **Start Game** runs the game itself through a LOGIC interpreter (`agi/`): rooms, ego movement, animated objects, the text parser, menus, inventory and message windows

In the picture browser, room objects are placed by heuristics, not by game logic. Game sound is either PC speaker (first voice only) or Tandy (three voices plus noise), chosen in the browser before Start Game. Save/restore uses 12 slots per game in `user://saves/<game id>/slotN.sav`. Each file is a Godot `store_var` header plus the state; the picture is stored as a replay log (`_pic_log`), not as pixels, so restore rebuilds it, hi-res version included. If you add interpreter state that must survive a restore, add it to `_save_state()`/`_load_state()` and bump `SAVE_VERSION`. The game uses the browser's scaler setting for pictures only: with 2x/4x the picture is drawn smoothed at that resolution, while sprites and text stay at the original resolution.

## Environment

- Engine: **Godot 4.7**, renderer **GL Compatibility** (`project.godot`). Use Godot 4 APIs only (`FileAccess`, `Image.create`, `PackedByteArray.decode_u16`, typed arrays, and so on).
- Main scene: `main.tscn`, a `Node2D` with `Main.gd` and a child `Renderer` (`Sprite2D` with `AGIPictureRenderer.gd`).
- No build step, test suite, linter or CI. You check a change by running the project in the Godot editor (F5) and watching the Output panel; the code logs heavily with `print`/`printerr`.
- Headless checks: `Godot_v4.7.2-stable_win64_console.exe --headless --path . -s some_script.gd` with a `SceneTree` script that creates `AGIResources` + `AGIInterpreter`, calls `tick()`/`push_key()` and saves `render_screen()` as an image. After adding a new `class_name`, run `--headless --editor --quit --path .` once to refresh the class cache, or the script may hang. Wrap runs in a timeout. To screenshot the real window, drop `--headless`, and `await RenderingServer.frame_post_draw` before `get_viewport().get_texture().get_image()`.
- Platform is Windows. Keep line endings and UTF-8 as set by `.gitattributes` / `.editorconfig`.

## Game data

- `agi_data/` holds a real AGI game's files (`PICDIR`, `VIEWDIR`, `LOGDIR`, `SNDDIR`, `OBJECT`, `WORDS.TOK`, `VOL.0`–`VOL.2`, …). It is the default load path (`res://agi_data`).
- It is **gitignored on purpose** (copyrighted game data). Never commit it, and don't copy its bytes into source or docs.
- The "Select Game Folder" button loads any other AGI v2 game directory from disk at runtime.

## Files

| File | Role |
|---|---|
| `Main.gd` | Entry point. Builds the UI in code (no UI scenes), parses `PICDIR`/`VIEWDIR`, decrypts and parses `OBJECT`, reads resources from `VOL.n`, hands picture bytes to `$Renderer.set_data()`, spawns `AGIView` nodes for ego (view 0) and room objects, and handles ←/→ navigation. |
| `AGIPictureRenderer.gd` | Picture browser's renderer (`Sprite2D`). Runs `AGIPictureDecoder` (1x) or `AGIHiresPicture` (2x/4x), turns the index buffers into `image` (visual) and `priority_image` with the chosen palette, plus click-to-inspect debug tooling. |
| `AGIView.gd` | `Node2D` that decodes one VIEW loop/cel into a `Sprite2D` texture. Has its own copy of the EGA palette. |
| `AGIReader.gd` | Small little-endian `FileAccess` wrapper (`class_name AGIReader`). **Unused at the moment**: `Main.gd` reads files directly. |
| `agi/AGIResources.gd` | `class_name AGIResources`. Opens a game dir: directory files, cached `VOL.n` reads, `get_logic` (code + decrypted messages), `get_view` (decoded, pre-mirrored cels), `get_picture`, OBJECT names/rooms, WORDS.TOK dictionary. |
| `agi/AGIOpcodes.gd` | Tables of v2 action commands (`COMMANDS`) and test commands (`TESTS`) as `[name, argtypes]`, from ScummVM `opcodes.cpp`. |
| `agi/AGIInterpreter.gd` | `class_name AGIInterpreter` (~2300 lines). The game VM, following ScummVM's `interpretCycle`: logic execution with an explicit call stack (`_stack_logic`/`_stack_ip`) so blocking commands (print, menus, get.string, …) suspend and resume on a later `tick()`. Also motion, collision, priority/control lines, sprite compositing, text windows, status line, parser, menus, inventory. Output: `render_screen()` returns a 320×200 palette-index buffer. Input: `push_key(code)` with PC BIOS key codes (`AGI_KEY_*`). |
| `agi/AGIPictureDecoder.gd` | `class_name AGIPictureDecoder`. Pixel-exact picture decoder into 160×168 index buffers (the `_c_*` functions). Used by the interpreter and by the classic renderer path. |
| `agi/AGIHiresPicture.gd` | `class_name AGIHiresPicture`, extends `AGIPictureDecoder`. Runs the exact decode and, through hooks on `_c_put`/`_c_line`/`_c_fill`/line and plot commands, also draws a `scale`× visual index buffer `hi_buf` with smoothed lines. Used by the browser at 2x/4x and by the game when `hires_scale > 1`. |
| `agi/AGISound.gd` | `class_name AGISound`. Synthesizer for AGI v2 SOUND resources (SN76496 layout: 4 voices, 5-byte notes, durations in 1/60 s). `Mode.PC_SPEAKER` plays voice 0 at fixed volume and `Mode.TANDY` plays all voices with attenuation and an LFSR noise channel. `mix(frames)` renders audio and `advance(seconds)` steps silently. `finished` is raised when a sound ends. The interpreter sets var 22 to 1 (PC) or 3 (Tandy). `AGIGame` feeds an `AudioStreamGenerator` from `mix()`; with the dummy audio driver, the interpreter advances the sound itself. |
| `agi/AGIFont.gd` | 8×8 bitmap font (public domain `font8x8_basic`; bit 0 = leftmost pixel). |
| `agi/AGIGame.gd` | `class_name AGIGame` (`Control`). Hosts a running game: ticks the interpreter, uploads the index buffer as an R8 texture colored by a palette shader, keeps 4:3, maps Godot key events to AGI codes. Emits `game_exited` on quit. `Main.start_game()` puts it on a `CanvasLayer` and hides the browser UI. |
| `main.tscn*.tmp` | Godot editor temp files. Ignore them and don't edit them. |

## AGI format notes (as implemented)

- **Directory entries** (`PICDIR`, `VIEWDIR`, …): 3 bytes each. `vol = b1 >> 4`, `offset = ((b1 & 0x0F) << 16) | (b2 << 8) | b3`. `vol == 15 && offset == 0xFFFFF` means the slot is empty. The entry index is the resource id.
- **VOL resource header**: 5 bytes: signature `0x1234` (u16), vol number (u8), length (u16 LE). `Main.gd` byte-swaps the length if it's > 10000. This is a heuristic workaround, so keep it in mind when debugging bad reads.
- **OBJECT**: XOR-encrypted with `"Avis Durgan"`. Header: u16 offset of the names section, then u8 max animated objects. Then 3-byte entries `[name_lo, name_hi, room]`.
- **PICTURE opcodes** (`AGIPictureDecoder.decode`): `F0` visual color, `F1` visual off, `F2` priority color, `F3` priority off, `F4` Y-corner, `F5` X-corner, `F6` absolute lines, `F7` relative lines, `F8` flood fill, `F9` pen size/style, `FA` plot, `FF` end. Bytes ≥ `0xF0` are always opcodes. Argument parsers stop as soon as they meet one.
- Picture is **160×168** logical pixels (`WIDTH`, `AGI_HEIGHT`). The image buffer is 160×200 (`HEIGHT`). Fills are clamped to row 168.
- **VIEW**: header is `[0-1]` unknown, `[2]` loop count, `[3-4]` description offset, then u16 loop offsets **from byte 5**. Each loop has a cel count plus u16 cel offsets relative to the loop. A cel is `w, h, flags` (low nibble = transparent color; bit 7 = mirrored, with bits 4-6 naming the loop that owns the cel, so draw it flipped when used from another loop), then RLE bytes `(color << 4) | run`, with `0x00` ending a row.

## Renderer architecture (AGIPictureRenderer.gd)

- `set_data(bytes)` bumps `current_render_id` and awaits `render_image()`. Long loops check `render_id != current_render_id` so they can abort when new data arrives. Keep that check in any new long-running loop.
- There are two render paths in `render_image()`:
  - **Classic** (`_render_classic`, the `_c_*` functions): a pixel-exact port of the original interpreter (ScummVM `engines/agi/picture.cpp`). It works on index buffers `vis_buf`/`pri_buf` (160×168) and also tags `pixel_mask` for the debug tools. It is the reference for correct output. Keep it faithful and don't add heuristics here. Result goes through `_buffer_to_image`, then a nearest-neighbour upscale.
  - **High-res** (`smooth_curves && scaler > 1`): `AGIHiresPicture`. It works on index buffers, not `Image`s, which keeps it fast (about 0.3 s at 2x, 0.8 s at 4x for a KQ1 picture). How it works:
    - Lines are the command's polyline plus Catmull-Rom curves, drawn with a square pen `LINE_WIDTH[scale]` wide and centered on the low-res pixel.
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
