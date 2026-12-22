# Replacement graphics

You can replace an AGI or SCI0 game's room pictures and sprites with your own images, at any resolution. The game still plays exactly as before. It keeps using the original graphics for everything the game logic sees: where characters can walk, what they stand behind, and when they count as hidden. Your images only change what is drawn on screen.

## Quick start

1. In the game's folder, make a folder called `hr_views`. For an Amiga game that runs from `.adf` disk images, put it next to the `.adf` files.
2. Put your images in it, named by resource number:
   - `picture_12.png` replaces picture 12, a room background.
   - `view_0.png` replaces view 0, a sprite with all its animations.
3. In the browser, tick **Replacement images**. The setting applies to the picture browser, the view browser, and the game when you press **Start Game**.

PNG, JPG, WebP, BMP and TGA all work. Use PNG for sprites, because they need transparency.

## Finding the right numbers

- **Pictures:** browse with ← and →. The label under the toolbar shows the picture number, for example "Picture 12 (10 / 82)". The first number is the one to use in the file name. The number in brackets is only the position in the list.
- **Views:** switch the dropdown at the right of the toolbar to **Views**, or press **V**. The label shows the view number in the same way.

Room pictures are often numbered like the rooms, but not always, so check in the browser.

## Pictures

A replacement picture covers the whole game area, the original 160×168 picture, stretched to fit. For an SCI game (Space Quest 3 and others) the picture is 320×190 with square pixels, so an image at a multiple of that size (for example 1280×760) fits it exactly. The proportions in the table below are for AGI games.

**Size.** Any resolution works, but keep one of these proportions:

| Proportion | Example sizes | Notes |
|---|---|---|
| 320 : 168 | 1280×672, 1920×1008 | The original as it appears on screen: each AGI pixel is twice as wide as tall. Usually the easiest to trace over. |
| 160 : 168 | 640×672, 1280×1344 | The original's own pixel grid. |

Any other proportion is stretched to fit and gives a warning in Godot's Output panel.

**Line it up with the original.** The game still uses the original picture for walls, walkable areas and depth. If a tree in your picture is somewhere else than the tree in the original, characters will walk "behind" empty air and in front of your tree. Trace over the original, and keep every object, edge and walkable area where it was. Small details and new decoration are fine.

**What shows through.** Characters and other moving objects are drawn on top of your picture as usual. So are scenery objects that the game stamps onto the background with its own sprites (`add.to.pic`), at their original resolution.

**Rooms built from two pictures.** Some rooms draw a second picture over the first (`overlay.pic`), for example King's Quest 1's meadow (picture 38) once the beanstalk (picture 84) has grown. Each picture can have its own image:

- The first picture's image (`picture_38`) is the background. Make it opaque and leave out what the second picture adds: it is also shown before the beanstalk grows.
- The second picture's image (`picture_84`) is drawn on top, in one of two ways:
  - **With a transparent background** (PNG or WebP with alpha): it is blended over the room by its alpha, so you decide the exact outline. This is the better choice.
  - **Opaque, on a white background:** white counts as transparent, as it does in AGI pictures (nearly white fades out, so anti-aliased edges don't leave a halo). Anything else in the image, including other colors around the object, is drawn over the room. White highlights inside the object also turn transparent, so use a slightly off-white for them, or save the image with a transparent background.
- Without an image for the second picture, its pixels keep the original art (smoothed at 2x/4x).

If a room has several overlays, only the image of the last one that has an image is used. In the browser, each picture shows its own image on its own.

In an SCI game, the parts a second picture adds always keep their original art; its own image isn't used. Scenery an SCI game stamps onto the background (`AddToPic`) is a view, so a replacement for that view is used there too.

**Getting a template.** In picture mode, F12 saves only the picture area, without the toolbar or labels, at the size it has in the window. For a sharper template, first pick "4x Scaler" and make the window large.

## Views (sprites)

A view holds a character or object with all its animations. A view has one or more **loops**, usually one per direction (walking right, left, toward, away), and each loop has several **cels**, the animation frames. A replacement view is a single **sprite sheet** image with all of them.

### 1. Export the template

1. Switch to **Views** (dropdown or **V**) and go to the view with ← and →.
2. Untick **Replacement images**, so the export shows the original frames.
3. Press **F12**.

This saves the view's sprite sheet. The file goes to `%APPDATA%\Godot\app_userdata\AGI-Sci Interpreter\screenshots\`, named like `<game>_view_0_sheet_<time>.png`. The path also appears in the browser for a few seconds.

The template:

- has **one row per loop** and **one column per cel**, in order;
- gives every cell the same size, the size of the view's largest frame;
- puts each frame at the **bottom-left corner** of its cell, which is how the game places sprites;
- is at the original pixel size, so a character might be only 6×32 pixels per frame;
- is transparent wherever the sprite is.

### 2. Draw over it

Scale the template up and paint over it. Keep the layout: the same number of rows and columns in the same places. The emulator scales your sheet back to the template's size to find each frame, so the scale itself is free. These work:

- **The same scale in both directions.** For example 8× the template: 288×1024 for a 36×128 template.
- **Twice that scale horizontally.** This matches how sprites look on screen, where AGI pixels are twice as wide as tall. For example 16× wide and 8× tall. (AGI only: SCI pixels are square, so use the same scale both ways.)

Anything else is stretched and gives a warning in the Output panel.

Rules for each frame:

- **Only the part of the cell the original frame used is shown:** a box the size of that frame at the cell's bottom-left corner. In the template that's the area around the original pixels. Anything you draw outside that box is cut off.
- **Use transparency.** Fully transparent areas show what's behind the sprite. Anything you paint opaque is drawn, even where the original frame was transparent, as long as it's inside the frame's box.
- **Keep the feet where they were.** The game moves sprites by their bottom edge and checks walls and depth with the original frame. A frame that's taller, shorter or shifted won't line up with where the game thinks the character is.
- **Mirrored loops** need to be drawn too. Many views have a loop that is another loop flipped, for example walking left is walking right mirrored. The template already shows those rows flipped, and your sheet needs the flipped version in those rows as well.

### 3. Check it

1. Tick **Replacement images** in the view browser. The label says "replacement image", and every loop plays its frames in place, so you can see each animation as the game will.
2. Start the game and watch the sprite move around. Walk it behind scenery to check that it disappears at the right places.

### How sprites are drawn in the game

For every frame, the game runs its usual tests, against the original frame, to decide where the sprite is visible. These are the depth (priority) tests, the control lines, and other sprites in front of it. Your image is then drawn only where the sprite is visible. So scenery in front of the character, other characters in front of it, and text, menus and message windows still cover it, exactly as in the original.

Your sprites are drawn smoothly at their own resolution, independent of the **Original / 2x / 4x** scaler setting.

## Troubleshooting

| Problem | What to check |
|---|---|
| Nothing changes | Is **Replacement images** ticked? Is the folder called exactly `hr_views`, in the game's own folder? Are the files named `picture_<number>` or `view_<number>`, with no other text, and a supported extension? Once replacement images are in use, Godot's Output panel shows a line "Replacement images in ...: N pictures, M views"; if it doesn't appear, the folder wasn't found or holds no matching files. |
| A room still shows the original picture | The room is probably drawn from two pictures (see the limit under Pictures), or the number belongs to a different picture than you expected: check it in the browser. |
| A sprite frame is cut off | The frame is drawn only inside the original frame's box. Move the drawing into that box. |
| A sprite floats, sinks into the ground, or goes behind things at the wrong time | The frame isn't lined up with the original. Keep the bottom edge and the outline close to the original frame. |
| Frames are mixed up or jump | The sheet's layout doesn't match the template: check the rows (loops), the columns (frames) and the proportions. |
| A warning says the image is stretched | The image's proportions don't match the template or the picture area. See the tables and lists above. |
