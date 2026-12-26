# Benchmarks

Measured on 26 December 2026 on an Apple M4 with 24 GB, with Blood 0.0.23.

## App size

Size of the `.app` as shipped, from `du -skA`, in decimal MB. The other apps were not opened.
Size says nothing about features: some of these apps do more, such as video recording.

| App | Version | Size |
|---|---|---|
| Bloodshot | 0.1.0 | 4.0 MB |
| Shottr | 1.10.0b | 7.3 MB |
| Xnapper | 1.18.5 | 15.0 MB |
| ksnip | 1.10.1 | 30.9 MB |
| CleanShot X | 5.0.5 | 69.9 MB |
| Flameshot | 15.0.0, arm64 | 92.3 MB |
| Snagit | 2027.0.1 | 470.9 MB |

## PNG encoding

Blood's `image` package against Apple's ImageIO with default options and the same RGBA pixels.
Median of 12 runs in memory.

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

11 MB of physical footprint, from `footprint`, just after launch and before any capture.
