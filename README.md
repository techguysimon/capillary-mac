# Capillary

Capture for humans. Context for agents.

Capillary is a macOS menu bar app for screenshots and screen recordings, with an editor for marking
them up. It is written in [Blood](https://github.com/anomalyco/blood), with Objective-C and C where
it talks to macOS.

The agent half of the tagline starts with [capture packets](#capture-packets). See the [roadmap](#roadmap)
for the rest.

> **Capillary is a fork of [Coagulate](https://github.com/adityadaniel/coagulate) by Daniel Aditya
> Istyana ([adityadaniel](https://github.com/adityadaniel)).** The app you see here is Daniel's work
> under a new name. The original copyright stays in [LICENSE](LICENSE), and fixes made here will be
> offered upstream.

![The editor with an arrow, text, a highlight, step numbers and a blur on a sample picture](docs/editor.png)

## Features

**Capture**

- An area, a window, the full screen, or a freehand shape.
- The full screen after a countdown (5 seconds by default).
- A scrolling page, joined into one picture.
- One chosen display, from the menu, when more than one is connected.
- Text on the screen, copied to the clipboard.

**Record**

- An area or the main display, to MP4, with pause.
- Optional microphone, Mac sound, webcam picture, pointer highlight, click rings and key shortcuts.
  By default only the pointer and clicks are shown.
- From the history, save a trimmed copy or make a GIF.

**Edit**

- Arrow, line, box, rounded box, oval, pen, text, highlighter, loupe, step numbers, emoji and crop.
- Blur and pixelate. "Hide sensitive info" looks for things like emails, card numbers, keys and
  passwords, and hides what it finds with a blur, or with a solid black box if you turn on "Use a
  solid box".
- A check of the finished picture. After hiding, and again when you copy, save, pin, drag, share or
  upload an edited picture with hidden parts, Capillary reads the finished picture and tells you if a
  hidden or sensitive part is still readable. It marks the place, and "Cover" puts a solid box on it.
  The check warns you. It does not stop you.
- Undo and redo.

**After a capture**

- By default a picture goes to the clipboard, and a small panel offers copy, save, edit, pin, upload
  and copy text. Saving every capture to a folder is off until you turn it on.
- Pin a picture above other windows, drag it into another app, or use the share sheet.
- Save as PNG or JPG, with your own file name pattern.
- A history window with a basic search.

| Launcher | Recording settings (webcam turned on) |
|---|---|
| ![The launcher with nine capture and recording modes](docs/launcher.png) | ![The recording settings with webcam and pointer options](docs/settings.png) |

![The history with three sample captures and the actions for one of them](docs/history.png)

## Capture packets

A packet is a folder that explains a capture, so that a person or an AI agent can act on it without
asking what they see. Press **Packet** in the editor (Shift + Command + P), type a note if you want,
and press Return. Capillary copies the path of the folder, ready to paste to an agent on this Mac. You
can also drag the folder out, or share it as a zip.

| File | What is in it |
|---|---|
| `capture.png` | The finished picture, with your marks and hidden parts |
| `packet.md` | Your note, the app, the window title, the time, each step number with the text next to it, and the text in the picture |
| `packet.json` | The same facts for scripts, with positions in pixels |

The original picture is never in a packet, and nothing is uploaded. Capillary reads the finished picture
before it writes the folder. If something private may still be readable, in the picture or in your note,
it asks first: you can cover it, or make the packet anyway. Text below a cover, and text it takes for
private, is replaced with `[left out]` in both text files, also in the window title. You can leave the
title out. Your note is checked in the same way, but a plain word or name from below a cover stays in it
if you type it.

## Requirements

- macOS 15 or later
- Blood 0.0.23
- Xcode Command Line Tools

## Build and run

There is no download yet, so you build it yourself:

```sh
blood pkg fetch          # once, to download the packages
sh packaging/bundle.sh
open build/Capillary.app
```

If Capillary is already running, quit it from the menu bar first.

The script signs with the first "Apple Development" certificate it finds, so macOS can keep the
app's permissions between builds. Without one it signs ad hoc, and macOS asks again after each build.
To choose:

```sh
SIGN_ID="certificate name" sh packaging/bundle.sh
SIGN_ID=- sh packaging/bundle.sh   # ad hoc
```

The bundle id, `com.techguysimon.capillary`, is a placeholder and may change. If it does, macOS will
ask for permissions again.

## Permissions

| Permission | Needed for |
|---|---|
| Screen Recording | Every capture and recording. Restart the app after you turn it on. |
| Accessibility | Automatic scrolling in a scrolling capture (you can scroll by hand without it), and showing key shortcuts in a recording. |
| Microphone, Camera | Recordings, only if you turn them on in Settings. |

## Shortcuts

These are the defaults. All of them use Control + Shift, and you can change or clear them in Settings.

| Key | Action | Key | Action |
|---|---|---|---|
| 1 | Full screen | 6 | Scrolling page |
| 2 | Area | 7 | Copy text from the screen |
| 3 | Window | 8 | Record an area, or stop recording |
| 4 | Freehand shape | 9 | History |
| 5 | Full screen after a delay | 0 | Launcher |

## Uploads

Uploads are off until you turn them on in Settings, Sharing. Then nothing is sent until you press
Upload on a capture. It can go to:

- **This Mac:** a local server. Links open only on this Mac, and only while the app runs with this
  option selected and uploads on.
- **Web address:** your own server. It gets a form POST with the file in a field named `file`, and must
  answer with JSON that has a `url`. A saved secret is sent as a bearer token.
- **S3 storage:** a bucket with an S3 interface. If you set a public address, put `{key}` where the
  file's path in the bucket goes. It includes the folder, if you set one.

Web and S3 addresses must use https, unless they are on this Mac. The secret is kept in the macOS
Keychain, not in the settings file.

## Files

| Location | What is there |
|---|---|
| `~/Library/Application Support/Capillary` | Settings, history, and the original of each capture |
| `~/Library/Application Support/Capillary/shared` | Copies uploaded to "This Mac" |
| `~/Pictures/Capillary` | Pictures and recordings you save, unless you choose another folder |
| `~/Pictures/Capillary/Packets` | Capture packets, in the same save folder. They stay until you delete them. |

Three things to know:

- The history keeps the newest 200 captures by default. When one drops off, its original in
  Application Support is deleted. Saved copies are not touched. You can change the number in Settings.
- Blurring a picture does not change the original in Application Support.
- The app has no button to delete the copies in `shared`. Delete them in Finder.

**Coming from Coagulate?** Capillary does not read an existing Coagulate folder, settings, history or
Keychain item. It uses its own and starts empty. Your Coagulate files stay where they are.

## Development

```sh
sh checks/all.sh         # the pollution check, then blood check, lint and test
sh checks/pollution.sh   # only the check for new .md files, and new code comments without a URL
blood test app           # the tests of one package
```

Run `blood pkg lock` after you change a `package.blood` file.

Some tests open small windows. The live capture tests need Screen Recording permission, and pass
without checking anything when it is off. Two more need to be turned on: `CAPILLARY_LIVE=1` for
recording and `CAPILLARY_LIVE_OVERLAY=1` for the selection overlay.

| Folder | Job |
|---|---|
| `app` | Windows, menu commands and the main loop |
| `editor`, `annotate` | The editor window, and its document model |
| `capture`, `record` | Screenshots, and video |
| `raster` | Picture files, effects and scroll joining |
| `share`, `shell` | Sharing and text recognition; menu bar, shortcuts, settings and history |
| `native` | Events and permissions from macOS |
| `packaging` | Icon, `Info.plist` and the build script |
| `checks` | The scripts above |

See [ARCHITECTURE.md](ARCHITECTURE.md) for the package rules, events and commands.

## Known limits

- Not tested yet: more than one display, a real camera or microphone, automatic scrolling in other
  apps, and uploads to a real web server or S3 service.
- "Hide sensitive info" can miss things. It depends on text recognition, so check the picture before
  you share it.
- The check of a finished picture has the same limit: "none readable" means that text recognition could
  not read it, not that nobody can. It runs after the action, so a warning can come just after a copy or
  an upload. A picture without a blur, a pixelate mark or a solid box is not checked.
- A packet has the same limit: a name or an address that Capillary does not take for private stays in the
  text, unless you cover it. It holds one picture, and no web address.
- If accurate text recognition takes more than 8 seconds, the app switches to a faster, less exact
  method. A tall picture is read in parts, and the limit is for each part.
- A scrolling capture stops at 120 frames. The windows freeze while a very long one is joined.
- "Record screen" always records the main display.
- The upload secret is visible while you type it, because Blood's `ui` package has no password field.

## Roadmap

These are planned. None of them is built.

- **Capture packets with more than one picture**, and with the web address of the page.
- **Capture recipes.**
- **Searchable local archive.** The history already has a basic search by name, app, type, date, link,
  and any text you have copied out of a picture. It covers only the captures still in the history, and
  it is not the archive planned here.
- **Notarized distribution, with auto-update and Homebrew.**

## License

MIT. See [LICENSE](LICENSE).
