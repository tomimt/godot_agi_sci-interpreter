# AGI/SCI Interpreter

A viewer and interpreter for Sierra's classic adventure games, written in GDScript for Godot 4. It runs and browses:

- **AGI** games (v2 and v3, PC and Amiga `.adf` images): King's Quest 1–3, Space Quest 1–2, Police Quest 1, Leisure Suit Larry 1 and others.
- **SCI0** games: Space Quest 3, King's Quest 4, Leisure Suit Larry 2–3, Police Quest 2, Conquests of Camelot and others (in progress, but most things work).
- The pictures of two **Hi-Res Adventures**: *The Dark Crystal* (Apple II or Atari 8-bit disk images) and *Ulysses and the Golden Fleece* (Apple II).

Besides playing the games as they were, it can redraw pictures at 2x/4x with smooth lines, draw text in a smooth font, blend SCI's dithered colors, and show your own high-resolution images in place of the original pictures and sprites.

**No game data is included.** You need your own copy of the games (for example from GOG or the original disks).

## Running it

1. Install [Godot 4.8](https://godotengine.org/download) or later (the standard build, not .NET).
2. Clone the repository and open its folder in Godot (**Import** → select `project.godot`):
   ```
   git clone https://github.com/tomimt/godot_agi_sci-interpreter.git
   ```
3. Press **F5** to run.
4. Click **Select Game Folder** and choose the folder that holds the game's files.

To make a standalone program, use **Project → Export** in Godot. If you use the hints feature, include `*.json` in the export's resource filter.

## What to point it at

| Game type | The folder should contain |
|---|---|
| AGI v2 | `LOGDIR`, `PICDIR`, `VIEWDIR`, `SNDDIR`, `VOL.0`, … `WORDS.TOK`, `OBJECT` |
| AGI v3 | `<prefix>DIR` and `<prefix>VOL.n` (for example `KQ4DIR`, `KQ4VOL.0`) |
| AGI on Amiga | The game's `.adf` disk images |
| SCI0 | `RESOURCE.MAP` and `RESOURCE.000`, `RESOURCE.001`, … |
| Hi-Res Adventure | Apple II images (`.dsk`, `.do`, `.nib`) or Atari images (`.atr`) |

The **Recent** menu reopens the last 10 game folders.

## The browser

After a game folder is opened you see its pictures. The toolbar sets how pictures are shown and how the game will run:

| Control | What it does |
|---|---|
| ← / → | Previous / next picture or view |
| **Pictures / Views** (V) | Browse room pictures or sprites (each view's loops animate side by side) |
| **Show** (P) | The picture, its priority mask or its control mask |
| Scaler | 1x (original pixels), or 2x/4x redrawn with smoothed lines. The game uses this too. |
| Palette | Original EGA colors or an "enhanced" palette |
| **Colors** (C, SCI only) | Dithered, as the original, or dithers blended into mixed colors |
| **Graphics** (SCI only) | EGA, or CGA / black & white / Hercules if the game folder has those drivers |
| Sound | PC speaker or Tandy; for SCI games also AdLib, Sound Blaster or General MIDI, depending on the game |
| **SoundFont...** | The `.sf2` file used for General MIDI |
| **Hi-res text** | Draw the game's text with a smooth system font instead of the bitmap font |
| **Replacement images** | Use your own images for pictures and sprites (see below) |
| **Start Game** | Run the game with these settings |
| F12 | Save a screenshot to `user://screenshots/` (in Views mode, the view's sprite sheet) |
| **Quit** | Close the program |

## Playing

Press **Start Game**. Games play as on the original interpreter: type commands, use the arrow keys or the mouse (SCI) to walk, Esc for the menu, and the function keys as the game's manual describes.

- **Saving:** use the game's own save and restore. Saves go to `user://saves/`, Godot's user data folder (on Windows under `%APPDATA%\Godot\app_userdata\`; **Project → Open User Data Folder** in the editor shows it).
- **Leaving an SCI game:** Shift+Esc returns to the browser. AGI games return when you quit from the game.
- **Hints:** for games with a hint file in `hints/` (currently King's Quest 1), a Hints item appears in the game's Special menu.
- **General MIDI** needs a SoundFont: choose one with **SoundFont...** before starting.
- In King's Quest 1, any reasonable spelling of Rumplestiltskin is accepted as the gnome's name.

## Replacement graphics

You can replace pictures and sprites with your own images at any resolution, while the game keeps using the original graphics for walls, depth and collisions. Put files named `picture_<nr>.png` and `view_<nr>.png` in an `hr_views` folder inside the game folder and tick **Replacement images**.

See [REPLACEMENT_GRAPHICS.md](REPLACEMENT_GRAPHICS.md) for the details: sizes, how to line images up with the original, sprite sheet layout and overlays.

## Status

- AGI: complete enough to play the games through: rooms, animation, parser, menus, inventory, sound, save/restore.
- SCI0: pictures, animation, parser, menus, windows, save/restore and sound (PC speaker, PCjr/Tandy, AdLib, Sound Blaster samples, General MIDI) work. Expect occasional problems in individual rooms.
- Hi-Res Adventures: picture viewer only.

## Contributing

There is no build step or test suite. Check changes by running the project and watching Godot's Output panel. [AGENTS.md](AGENTS.md) describes the code layout and file formats in detail.

Never commit game data. The `agi_data/` folder (the default game folder at startup) is ignored by git for that reason.

## License

GPL-3.0-or-later, see [LICENSE](LICENSE). Much of the code is ported from [ScummVM](https://www.scummvm.org/)'s AGI, ADL and SCI engines (GPL-2.0-or-later). See [NOTICE](NOTICE) for credits.

This project is not affiliated with Sierra or its successors. The game names are used only to say which games it runs.
