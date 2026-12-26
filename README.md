# Bloodshot

A tiny macOS screenshot tool that hides your API keys before you share them. Written in [Blood](https://github.com/anomalyco/blood).

![A terminal with its secrets covered by frosted glass, on a purple and orange backdrop](docs/hero.png)

- **Hides secrets for you.** API keys, tokens, passwords, URL credentials and emails are found with on-device text recognition and covered before you copy.
- **Works with AI agents.** An MCP server lets them see your windows with the secrets already covered.
- **Looks good.** Put the capture on your blurred wallpaper or a built-in gradient, with rounded corners and a shadow.
- **Fast and small.** About 0.3 s for a 2880×1800 image, including text recognition, on an Apple Silicon Mac. The binary is 2.8 MB. See the [benchmarks](BENCHMARKS.md).
- **Private.** It has no network code. A capture only leaves the app when you copy or save it, or when an agent you connected asks for one.

## The glass is fake, on purpose

Blurred text can sometimes be recovered. Bloodshot never blurs your secret: the glass is computed only from the pixels around it, and the "text" behind it is made up. A test checks that two different secrets give exactly the same pixels.

Detection is an aid, not a guarantee. It can miss a key that wraps over two lines, that text recognition misreads, or that has no recognisable prefix or name. **Look at the capture before you share it.**

## Use it

| Shortcut | Captures |
|---|---|
| `⌥⇧4` | An area |
| `⌥⇧5` | A window |
| `⌥⇧3` | The whole screen |
| `⌥⇧6` | A scrolling area, as one tall image |

For a scrolling area, select only the part that moves, scroll down slowly and press `↩`. Fixed headers and footers appear once.

In the review window:

- Click a glass pane to remove it. Drag to hide anything else (`H`).
- Mark it up with arrows (`A`), rectangles (`R`), numbered steps (`N`) and text (`T`). `⌘Z` undoes any change.
- Pick a colour and a size. Text can sit on a label or straight on the capture.
- Click an annotation to select it, then drag it, restyle it or press `⌫` to delete it. Double-click a text to rewrite it.
- `←` and `→` change the backdrop.
- `↩` copies, `⌘S` saves to the Desktop and `esc` discards.
- `⌘T` copies the text of the capture, without the hidden parts.
- `⌘P` pins the capture above your other windows. Double-click it to close it.

You can also clean an existing image, with the command inside `Bloodshot.app/Contents/MacOS`:

```sh
./bloodshot redact in.png out.png        # hide secrets
./bloodshot redact in.png out.png dusk   # and add a backdrop: dusk, lagoon, iris, graphite
```

## Let your agent see your screen, not your secrets

```sh
claude mcp add bloodshot -- /Applications/Bloodshot.app/Contents/MacOS/bloodshot mcp
```

| Tool | What the agent gets |
|---|---|
| `list_windows` | Open windows, with secrets in their titles masked |
| `capture_window` | One window |
| `capture_screen` | The display under the pointer |
| `redact_image` | A local image |

Secrets are covered before the image reaches the agent. If text recognition fails, the agent gets an error and no image. A notice appears when an agent captures.

**Nobody reviews these images first**, so a secret that detection misses does reach the agent and its provider. macOS cannot capture windows that Stage Manager has set aside.

## Build it

You need an Apple Silicon Mac with macOS 15.2 or newer, the Xcode Command Line Tools and [Blood](https://github.com/anomalyco/blood) 0.0.23.

```sh
./packaging/build_app.sh
cp -R dist/Bloodshot.app /Applications/
open /Applications/Bloodshot.app
```

macOS asks for Screen Recording permission the first time. Allow it, then open Bloodshot again. It lives in the menu bar, where you can also turn on **Open at login**.

The app is signed ad hoc, so macOS asks for the permission again after every build. Set `SIGN_IDENTITY` to a certificate of yours to avoid that. There is no notarized download yet.

## How it is built

- `domain/`: secret detection, the glass and the backdrops. Pure Blood.
- `application/`: the use cases: hide secrets and read text.
- `infrastructure/`: the bridge to macOS and the MCP server.
- `native/`: a thin Objective-C layer for ScreenCaptureKit, Vision and AppKit.
- `packaging/`: the app bundle and its icon.

```sh
blood check && blood lint && blood test
```

Blood is pre-alpha and so is this. Expect rough edges.

## License

[MIT](LICENSE)
