# nanoview in Blood

The macOS app in [Blood](https://github.com/anomalyco/blood) 0.0.22, ported from `src/` to compare speed, size, use of
resources and testability. It reads the same `settings.conf` and recent files, and has the same commands, keys and menus.
The icon and `Info.plist` come from `macos/`. Linux and Windows are not ported.

## Build and test

```sh
nix build .#nanoview-blood    # runs the tests
result/Applications/nanoview.app/Contents/MacOS/nanoview macos/icon.png
```

To work on it:

```sh
nix develop .#blood
cd blood
blood test
blood lint
blood build mac.main -o .blood/nanoview && .blood/nanoview ../macos/icon.png
```

To compare builds, with a photo and a folder of at least 20:

```sh
python3 blood/bench/bench.py PHOTO FOLDER zig=PATH/TO/nanoview blood=PATH/TO/nanoview
```

## Results

Two release builds that both keep their overflow checks, on an Apple M3 Pro with macOS 27.2.1. Medians of 15 starts with
one photo, and of 3 runs through a folder of 40. Every photo has 24 megapixels.

| | Zig | Blood |
|---|---:|---:|
| App binary | 4.46 MB | 0.47 MB |
| **One photo:** first frame | 386 ms | 143 ms |
| CPU time | 297 ms | 185 ms |
| Energy | 404 mJ | 262 mJ |
| Memory after 2 s | 161 MB | 38 MB |
| Peak memory | 261 MB | 76 MB |
| **Folder, opened:** CPU time | 3,128 ms | 540 ms |
| Memory | 563 MB | 38 MB |
| **Folder, 14 steps:** key to frame | 13 ms | 1 ms |
| CPU time since the start | 4,567 ms | 2,264 ms |
| Energy since the start | 5,041 mJ | 3,412 mJ |
| Memory | 693 MB | 99 MB |
| Peak memory | 876 MB | 168 MB |
| **300 scroll events, zoomed in:** CPU time | 144 ms | 24 ms |
| GPU time | 339 ms | 0 ms |

- Other programs kept the machine at a load of 8, so the ratios say more than the times. The first frame came 2.8 times
  sooner at a load of 5, and 2.3 times at 24.
- A frame counts when the app hands it over: with Metal's `present` in Zig, when the layer is committed in Blood.
- The window server scales and moves the port's picture. That work is not in the table.
- After 14 steps, the port has also lent 319 MB of decoded neighbors to the system. It can take them back at any time, and
  does not count them as the app's memory.
- While macOS is short of memory, it takes them at once, so the port decodes nothing before the first step. That step then
  took 53 ms, against about 30 ms in the Zig app.

Most of the gain is design, which the Zig app could have as well:

- Decoding starts on another thread before AppKit does, in the size that the last window had room for.
- A JPEG is drawn straight into the surface that Core Animation shows. The app needs no Metal and no copies of its own.
- 3 neighbors are decoded at rest, instead of 20. The first step in a direction asks for 20.
- The menu bar is built once the first picture is there.
- ImageIO reads every format but QOI. Leaving out nanoui, Wuffs and libwebp is most of the difference in size.

What Blood itself brings is short builds. In seconds:

| | Zig | Blood |
|---|---:|---:|
| Tests, from nothing | 18.6 | 5.4 |
| Tests, after a change | 9.6 | 1.6 |
| Release build, from nothing | 82 | 7 |
| Release build, after a change | 19 to 36 | 5 |

Zig compiles nanoui along, and runs 170 tests against 60.

## Differences from the Zig app

- **Turning a mirrored picture right turns it right.** In the Zig app it goes left as the user sees it, since the turn is
  applied below the mirror.
- **Photos from 64 to 256 megapixels are shown**, reduced to the screen. The Zig app says that it cannot show them.
- **ImageIO plays the animations.** An APNG that ffmpeg wrote plays here and stops with "Corrupt" in the Zig app.
  `src/qoi.blood` turns QOI, which ImageIO does not know, into BMP.
- **Quick clicks of a mouse wheel all count.** Of four that came 80 ms apart, the Zig app took two.
- **Translucent pixels are blended by the window server**, in the color space of the display instead of sRGB. They were up to
  28 of 255 apart.
- **Reduced photos are 1 to 2 of 255 apart on average**, since another filter scales them.
- **The window has the system's background and text colors**, unless `settings.conf` names a background.
- **Copying does not block the window**, and the TIFF next to the PNG is made when another app asks for it.
- **`single_instance` goes through LaunchServices**, so it needs the app bundle. The Zig app uses a socket.
- **A file `screen` beside `settings.conf`** holds the room for windows on the screen, so that the next start decodes the
  first picture in the right size before AppKit is there to ask.

## Testing

A Blood function names the services it uses, such as files, the clock or the Trash, and a test puts others in their place.
So everything but the window is tested without one: `src/app_tests.blood` opens, steps, renames and trashes files that are
in memory, with a clock that only moves when told and surfaces that are only counted.

Two things find bugs that examples do not:

- **Random histories.** One test does 200 random things in a row, among them files that vanish, a decoder that answers late
  and a system that takes pictures back. Then the window must show what was asked for, and every surface must be freed. A
  failure names the seed that repeats it. This found two ways in which the window stayed loading for ever, the second one
  after 8,703 histories that passed. 100,000 pass.
- **Linear types.** A surface has to be handed on or freed exactly once, or the code does not compile.

All of this ends at AppKit. A test cannot replace Objective-C calls, so `src/mac/` has no tests, and the others also pass
when the picture moves the wrong way. The Zig app's tests reach further, since nanoui runs the real interface without a
window.

`bench/probe.m` covers this part from outside. Loaded into either app, it hides the window, sends keys, clicks, drags and
gestures, and takes screenshots to compare:

- Of 30 pictures in all formats, 23 are identical to the pixel. Two of the others are translucent, two are damaged or
  unknown to both apps, one is reduced to the window, one differs by 1 of 255, and one in a few pixels.
- 10 large pictures are identical at actual size after a drag. So are 22 turns and mirrors, and the frames of two GIFs and a
  WebP.
- 14,400 random actions did not crash the port.

Not tried: full screen, a real mouse or trackpad, VoiceOver, and any macOS but 27.2.1. `blood test` passes with
`--release`, `--guard` and `--ubsan`, and hung with `--asan`.
