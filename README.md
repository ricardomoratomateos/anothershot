# Anothershot

Another screenshot tool. The best one in history. It also records your screen and edits the video for you. Tiny, native macOS, open source and written in [Blood](https://github.com/anomalyco/blood).

![A terminal with its secrets covered by frosted glass, on a purple and orange backdrop](docs/hero.png)

- **Records and edits.** The camera zooms in where you click and follows the mouse, the cursor is large and smooth, and a timeline lets you cut, speed up and move the zooms. Add your camera, subtitles, texts and arrows, and save an MP4 or a GIF.
- **Hides secrets for you.** API keys, tokens, passwords, URL credentials and emails are found with on-device text recognition and covered before you copy.
- **Works with AI agents.** An MCP server lets them see your windows with the secrets already covered.
- **Looks good.** Put the capture on your blurred wallpaper or a built-in gradient, with rounded corners and a shadow.
- **Fast and small.** The screen freezes about 35 ms after you press the shortcut. The whole app is 2.4 MB, video editor included, and waits in 12 MB of memory. See the [benchmarks](BENCHMARKS.md).
- **Private.** It has no network code. A capture only leaves the app when you copy or save it, or when an agent you connected asks for one.

## The glass is fake, on purpose

Blurred text can sometimes be recovered. Anothershot never blurs your secret: the glass is computed only from the pixels around it, and the "text" behind it is made up. A test checks that two different secrets give exactly the same pixels.

Detection is an aid, not a guarantee. It can miss a key that wraps over two lines, that text recognition misreads, or that has no recognisable prefix or name. **Look at the capture before you share it.**

## Install

1. Download [Anothershot.dmg](https://github.com/ricardomoratomateos/anothershot/releases/latest/download/Anothershot.dmg) (1.4 MB) and drag the app to Applications. It needs an Apple Silicon Mac with macOS 15.2 or newer.
2. Open it. macOS blocks it, because it is not notarized by Apple yet. Go to System Settings, **Privacy & Security**, and click **Open Anyway**. If you would rather not, [build it yourself](#build-it).
3. Allow Screen Recording when macOS asks, and open Anothershot again. It lives in the menu bar.

## Use it

The numbers are the ones macOS uses, with `⌥` instead of `⌘`.

| Shortcut | What it does |
|---|---|
| `⌥⇧3` | Captures the whole screen |
| `⌥⇧4` | Captures an area, or a window if you press `space` |
| `⌥⇧5` | Records the screen, and stops |
| `⌥⇧6` | Captures a scrolling area, as one tall image |

While you pick an area the screen is frozen, so menus and videos stay put, and a loupe shows the exact pixel. The arrows move the pointer by one point (`⇧` for ten), `R` takes the last area again, `↩` the whole screen and `C` copies the color as hex. The bar at the bottom has a button for each way to capture.

For a scrolling area, select only the part that moves, scroll down slowly and press `↩`. Fixed headers and footers appear once.

The capture is on the clipboard as soon as the review window opens, with its secrets already hidden: just paste it. Drag the **Drag** button to drop it into another app as a file. Both follow whatever you change in the window, and that automatic copy stays on this Mac.

In the review window:

- Click a glass pane to remove it. Drag to hide anything else (`H`).
- Mark it up with arrows (`A`), rectangles (`R`), numbered steps (`N`), text (`T`) and a spotlight that darkens the rest (`S`). `⌘Z` undoes any change.
- Pick a colour and a size. Text can sit on a label or straight on the capture.
- Click an annotation to select it, then drag it, restyle it or press `⌫` to delete it. Double-click a text to rewrite it.
- `←` and `→` change the backdrop.
- `↩` copies and closes, `⌘S` saves to the Desktop and `esc` discards, which also clears the automatic copy.
- `⌘T` copies the text of the capture, without the hidden parts.
- `⌘P` pins the capture above your other windows. Double-click it to close it.

### Keep captures in the corner

Turn on **Keep captures in the corner** in the menu bar. What you copy, save or drag out then waits at the bottom right of the screen, with its secrets covered, and so do your videos. Drag a card into any app, as many times as you want, double-click it to open it, and click its cross to remove it. When there is no room for more, the oldest card leaves. Quitting Anothershot empties the corner; what you saved stays on the Desktop.

### Dragged captures clean up after themselves

Dragging a capture into an app leaves a copy in a temporary folder. Anothershot deletes those copies after a day. Change it, or delete them all at once, in **Delete dragged captures** in the menu bar. What you save on the Desktop is never touched.

### Record the screen

Press `⌥⇧5`, then drag an area, press `space` to pick a window or `↩` for the whole screen. Turn on what you want in the video and press `↩`:

- **Mic** and **Mac sound**.
- **Camera**, in a circle. You see it while you record, and it is a track of its own, so you can move it or take it out later.
- **Shortcuts**, such as `⌘S`. Only combinations with `⌘` or `⌃` are written down, never what you type.

You can pause, and `⌥⇧5` stops. The editor opens with the video already edited:

- The camera zooms in on your clicks and follows the pointer. Drag a red block to move or resize a zoom, `Z` adds one and `⌫` removes the selected one.
- `S` splits the video at the playhead, `⌫` removes the selected part and **Speed** plays it faster or slower.
- `T` adds a text and `A` an arrow: point at the video where it goes. Drag it to move it, double-click a text to rewrite it, and use its blue block for when it shows.
- **Subtitles** (beta, and only if you recorded with the mic) are written from your voice by macOS, on your Mac. Read them before you share: a secret said aloud is only hidden if it looks like one in writing.
- **Cut out the silences** removes every pause at once.
- The camera goes to the next corner each time you press its button, and then away.
- Pick a backdrop and a format: original, 16:9, 1:1 or 9:16.
- `space` plays, `⌘Z` undoes, `⌘S` saves an MP4 on the Desktop and **GIF** saves a GIF, without sound.

It looks for secrets while you edit, and covers them with the same fake glass. The glass follows the text when it scrolls. A secret that is on screen for less than a sixth of a second can be missed, so **watch the video before you share it**.

`./anothershot edit movie.mov video.mp4` opens the editor on any movie.

If Anothershot or the Mac stops in the middle, you lose about the last two seconds. The rest appears on the Desktop the next time you open Anothershot.

### Clean an image you already have

You can also clean an existing image, with the command inside `Anothershot.app/Contents/MacOS`:

```sh
./anothershot redact in.png out.png        # hide secrets
./anothershot redact in.png out.png dusk   # and add a backdrop: dusk, lagoon, iris, graphite
```

## Let your agent see your screen, not your secrets

```sh
claude mcp add anothershot -- /Applications/Anothershot.app/Contents/MacOS/anothershot mcp
```

| Tool | What the agent gets |
|---|---|
| `list_windows` | Open windows, with secrets in their titles masked |
| `capture_window` | One window |
| `capture_screen` | The display under the pointer |
| `redact_image` | A local image |
| `start_recording` | A silent video of one window or of the display |
| `pause_recording` | Pauses or resumes it, so that its thinking time is not in the video |
| `stop_recording` | The path of the MP4, on your Desktop |
| `recording_frame` | One moment of a video |

So you can ask your agent to record a demo. While it records, a bar says so and lets you pause or stop. It cannot turn on the microphone, the Mac's sound, the camera or the shortcuts. The video is edited and its secrets are covered when it is saved.

Secrets are covered before the image reaches the agent. If text recognition fails, the agent gets an error and no image. A notice appears when an agent captures.

**Nobody reviews these images first**, so a secret that detection misses does reach the agent and its provider. macOS cannot capture windows that Stage Manager has set aside.

## Build it

You need an Apple Silicon Mac with macOS 15.2 or newer, the Xcode Command Line Tools and [Blood](https://github.com/anomalyco/blood) 0.0.23.

```sh
./packaging/build_app.sh
cp -R dist/Anothershot.app /Applications/
open /Applications/Anothershot.app
```

macOS asks for Screen Recording permission the first time. Allow it, then open Anothershot again. It asks for the microphone, the camera, the shortcuts (Input Monitoring) and the subtitles (Speech Recognition) only when you turn them on. It lives in the menu bar, where you can also turn on **Open at login**.

The app is signed ad hoc, so macOS asks for the permission again after every build. Set `SIGN_IDENTITY` to a certificate of yours to avoid that.

## How it is built

- `domain/`: secret detection, the glass, the backdrops, the camera moves, the edit, the subtitles and the GIF encoder. Pure Blood.
- `application/`: the use cases: hide secrets and read text.
- `infrastructure/`: the bridge to macOS and the MCP server.
- `native/`: a thin Objective-C layer for ScreenCaptureKit, Vision and AppKit.
- `packaging/`: the app bundle, its icon and the disk image.

```sh
blood check && blood lint && blood test
```

Blood is pre-alpha and so is this. Expect rough edges.

## License

[MIT](LICENSE)
