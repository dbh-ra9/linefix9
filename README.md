# LineFix

Hides faint, evenly spaced horizontal lines on a Mac's built-in display.

Some MacBook panels have very faint darker rows repeating every few physical pixel rows. You
can't see them from across the room, but up close your eyes keep picking them out. LineFix
puts a click-through overlay on top of everything that evens the rows out: it slightly
dims the good rows to match the dark ones, and optionally lifts the dark rows on darker
content. Calibrated right, the lines disappear.

- **No kernel extensions, no special permissions.** It's a regular menu bar app. Quit it and the overlay is gone.
- **Works in scaled display modes**, including the default "looks like 1440×900". Not just pixel-exact ones.
- **Doesn't show up in screenshots or screen recordings.**
- Costs a couple of percent of brightness, which you won't notice.

> **Tested on:** MacBook Air (M1, 2020), 2560×1600 panel, lines every 8 rows.
> It should work on other Macs with a built-in display and a *regular* line pattern, but
> that hasn't been tested yet. Reports welcome.

## Is this for my screen?

LineFix helps if your lines are:

- **horizontal, very faint and thin** (about 1 pixel),
- **evenly spaced** across the whole screen,
- **the same everywhere** along each row.

It won't help with dead or stuck pixels, thick bands, flickering, colour blotches, backlight
bleed, or lines that come and go. If your lines are getting worse or spreading, get the
display checked. That may be a failing panel or cable, and it may be covered by warranty or
an Apple repair program.

## Install

You need Xcode or the Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/dbh-ra9/linefix9.git
cd linefix9
./build.sh
open LineFix.app
```

A monitor icon appears in the menu bar. To start it at login, add `LineFix.app` in
**System Settings → General → Login Items** (move it to Applications first if you like).

## Calibrate

### 1. Find your line spacing

The default is a line every **8 rows**. If yours is different:

- **By eye:** pick a value under **Line every N rows** in the menu, open the test screen,
  and see whether the overlay's pattern lines up with yours.
- **From photos (more reliable):** photograph the screen showing a solid mid grey (or green),
  then run the included analysis script:

  ```sh
  pip install numpy pillow
  python3 tools/find_spacing.py --panel-rows 1600 photo1.jpg photo2.jpg photo3.jpg
  ```

  `--panel-rows` is your panel's physical vertical resolution (shown at the top of the
  LineFix menu, e.g. `panel 2560×1600`). For good photos, fill the frame with the screen,
  hold the camera level, use a slow shutter (1/30 s or slower) and low ISO, and take a few
  from slightly different distances. A real defect gives the same spacing in every photo,
  while camera artefacts don't.

### 2. Line it up and tune it

Open **Show test screen** from the menu (Space cycles white → grey → dark grey, Esc closes):

| Step | Screen | Keys | What you're doing |
|---|---|---|---|
| 1 | grey | `⌃⌥⌘ ← / →` | Move **position** until the pattern looks most even. The wrong positions show an obvious grid. |
| 2 | white | `⌃⌥⌘ ↑ / ↓` | Set **dim** until the lines vanish on white. |
| 3 | grey | `⌃⌥⌘ = / −` | Add **lift** until they vanish on grey too. |
| 4 | dark grey | — | Check. Go back and forth if needed. |
| — | any | `⌃⌥⌘ [ / ]` | **Gap width**, if you see a faint line on each side of the defect or a soft glow. |
| — | any | `⌃⌥⌘ 0` | Toggle the overlay on/off to compare. |

Settings are saved automatically.

**Tip:** keep lift as low as you can. Too much can show as faint *light* lines on very dark
content and in dark mode.

## How it works

LineFix draws one full-screen image at your framebuffer's resolution: almost transparent
black over the good rows ("dim") and almost transparent white over the defective rows
("lift"). It sits in a borderless, click-through window above everything, including the
menu bar and full-screen apps.

Dim takes the same *percentage* off at every brightness. Lift adds an amount that's large
on dark content and zero on white. Together they can follow a defect that's relatively
deeper on darker content, which is common.

**Scaled modes:** in a mode like "looks like 1440×900", macOS renders the whole screen,
overlay included, at 2880×1800, and the display hardware then shrinks it to the 2560×1600
panel. Apps can't get past that shrink, and neither can a kernel extension, because it
happens in the display coprocessor. Instead, LineFix reads the panel's native resolution,
works out which part of each rendered row lands on which physical row, and shapes the image
so it comes out right *after* the shrink. At 1440×900 the ratio is exactly 9:8, so every 9
rendered rows map onto the same 8 physical rows and the pattern stays lined up.

In a 1:1 mode (e.g. 1280×800 on a 2560×1600 panel) the overlay is pixel-exact.

## Limitations

- It's an approximation with two settings (dim and lift). It should be very close on most
  content, but it won't be perfect at every brightness level.
- It hides the defect. It doesn't repair it. If the lines change over time, re-calibrate or
  get the display checked.
- Built-in display only. External displays are left alone.
- Only regular, evenly spaced lines. Lines in random places aren't supported (yet).

## License

[WTFPL](LICENSE). Do what you want with it.
