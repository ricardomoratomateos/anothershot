# Bloodshot

A tiny macOS screenshot tool that hides your API keys before you share them. Written in [Blood](https://github.com/anomalyco/blood).

![A terminal with its secrets covered by frosted glass, on a purple and orange backdrop](docs/hero.png)

- **Hides secrets for you.** API keys, tokens, passwords, URL credentials and emails are found with on-device text recognition and covered before you copy.
- **Looks good.** Put the capture on your blurred wallpaper or a built-in gradient, with rounded corners and a shadow.
- **Fast and small.** About 0.3 s for a 2880×1800 image, including text recognition, on an Apple Silicon Mac. The binary is 2.2 MB.
- **Private.** It has no network code. Captures never leave your Mac.

## The glass is fake, on purpose

Blurred text can sometimes be recovered. Bloodshot never blurs your secret: the glass is computed only from the pixels around it, and the "text" behind it is made up. A test checks that two different secrets give exactly the same pixels.

Detection is an aid, not a guarantee. It can miss a key that wraps over two lines, that text recognition misreads, or that has no recognisable prefix or name. **Look at the capture before you share it.**

## Use it

| Shortcut | Captures |
|---|---|
| `⌥⇧4` | An area |
| `⌥⇧5` | A window |
| `⌥⇧3` | The whole screen |

In the review window, `←` and `→` change the backdrop, `↩` copies, `⌘S` saves to the Desktop and `esc` discards.

You can also clean an existing image:

```sh
./bloodshot redact in.png out.png        # hide secrets
./bloodshot redact in.png out.png dusk   # and add a backdrop: dusk, lagoon, iris, graphite
```

## Build it

You need an Apple Silicon Mac with macOS 15.2 or newer, the Xcode Command Line Tools and [Blood](https://github.com/anomalyco/blood) 0.0.23.

```sh
blood build bloodshot.main -o ./bloodshot
./bloodshot
```

macOS asks for Screen Recording permission the first time. Until there is a packaged app, the permission belongs to the terminal you start it from. Allow it, then start Bloodshot again.

## How it is built

- `domain/`: secret detection, the glass and the backdrops. Pure Blood.
- `application/`: the redaction use case.
- `infrastructure/`: the bridge to macOS.
- `native/`: a thin Objective-C layer for ScreenCaptureKit, Vision and AppKit.

```sh
blood check && blood lint && blood test
```

Blood is pre-alpha and so is this. Expect rough edges.

## License

[MIT](LICENSE)
