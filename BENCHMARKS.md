# Benchmarks

Measured on 26 December 2026 on an Apple M4 with 24 GB, with Blood 0.0.23.

## Capture latency

From pressing `⌥⇧4` to the first frame on the display that shows the frozen screen, ready to pick an
area. Three launches with 21 presses each, on the built-in 60 Hz display at 2560×1664.

| | |
|---|---|
| Median, presses 2 to 21 | 33 to 37 ms |
| One press | 24 to 59 ms |
| First press after launch | 48 to 62 ms |
| Memory after launch, before any capture | 12.0 MiB |

A frame lasts 16.7 ms at 60 Hz, and that is most of the spread. The method is the one that
[enquadre](https://github.com/Microck/enquadre) describes, and [the program](benchmarks/capture_latency.m)
is here. enquadre publishes 40.8 ms, 57.4 ms for the first press and 15.9 MiB for macOS, measured on its
own machine. We did not run it on ours, so this is no head-to-head.

From letting go of the mouse to the review window, with the text read and the secrets covered: about
0.15 s for an area of 1720×1000 pixels, and 0.2 s the first time.

## App size

Size of the `.app` as shipped, from `du -skA`, in decimal MB. The other apps were not opened.
Size says nothing about features.

| App | Version | Size |
|---|---|---|
| Anothershot, with the video editor | 0.2.0 | 2.4 MB |
| Shottr | 1.10.0b | 7.3 MB |
| Xnapper | 1.18.5 | 15.0 MB |
| ksnip | 1.10.1 | 30.9 MB |
| CleanShot X | 5.0.5 | 69.9 MB |
| Flameshot | 15.0.0, arm64 | 92.3 MB |
| Snagit | 2027.0.1 | 470.9 MB |

The disk image is 1.4 MB. The app is built for size, with `--opt z --lto full`.

## PNG encoding

Blood's `image` package against Apple's ImageIO with default options and the same RGBA pixels.
Median of 12 runs in memory, in a normal release build. The app is built for size, and there Blood takes 8% longer.

| Image | Blood | ImageIO | Blood file | ImageIO file | Smaller by |
|---|---|---|---|---|---|
| Code, 2560×10000 | 180 ms | 176 ms | 3.23 MB | 4.17 MB | 23% |
| Dark terminal on a backdrop, 2826×1586 | 39 ms | 32 ms | 392 KB | 687 KB | 43% |
| Dark terminal, 2480×1240 | 16 ms | 17 ms | 158 KB | 242 KB | 35% |
| Dark window, 3180×2100 | 50 ms | 40 ms | 332 KB | 617 KB | 46% |
| Light window, 2880×1800 | 24 ms | 27 ms | 141 KB | 238 KB | 41% |

The files are smaller. The speed is about the same: from 10% faster to 24% slower.

## Scrolling capture

43 views of 2560×1600, each 200 rows further, joined into one image of 2560×10000: 0.13 s, median of
12 runs. This is the joining alone, without the time to scroll, read the text or save the file.

## Memory

12 MiB of physical footprint after launch, 30 MiB after opening the overlay and about 95 MB after
reviewing captures, all from `footprint`. Most of the last one is macOS's text recognition model, which
stays loaded to make the next capture fast.

## GIF

The GIF encoder is written in Blood too. 960×600 pictures, against ffmpeg with `palettegen` and
`paletteuse` as they come. A higher PSNR is closer to the original.

| Video | Blood | ffmpeg |
|---|---|---|
| Code that scrolls, 130 pictures | 8.07 MB, 44.1 dB | 9.81 MB |
| Windows, test pattern and gradient | 1.93 MB, 46.4 dB | 2.30 MB, 37.5 dB |
| Wallpaper that moves | 7.75 MB | 10.77 MB |

It takes about 4 ms per picture. ffmpeg without dithering and with rectangle differences makes the first
one smaller, 7.69 MB, at 40.1 dB. Soft gradients can show faint bands, because the encoder does not dither.
