# Capillary architecture and package contract

Capillary is a macOS capture, annotation and recording app in Blood. It has the features in
`README.md`. Its name, icon, colours, layout and text are original: do not copy the art, text or
screen design of another product.

## Packages

Each package is a folder at the root. One owner writes each folder.

| Package | Job | Plan tasks |
|---|---|---|
| `native` | Event queue, display and permission queries | 1 |
| `annotate` | Pure Blood document model, tools, undo, hit-test, controls, draw ops | 9-13 |
| `raster` | Image load, save, crop, mask, blur, pixelate, stitch, draw-op rendering | 3, 5, 10-12, 15 |
| `capture` | Screen capture, selection overlay, lasso, countdown, scroll capture | 2-5, 19 |
| `record` | Video, microphone, webcam, cursor and click effects, GIF, trim | 6-8 |
| `share` | Pin panels, clipboard, drag, share sheet, OCR, sensitive text, upload | 13-17 |
| `shell` | Status item, global hotkeys, settings, naming, history store | 18-20 |
| `editor` | `pkg/ui` editor window: state, draw, update | 9-13, 15 |
| `app` | `main`, the window runner, launcher, history and settings windows | 1, 18-20 |

Dependencies: `annotate` has none. `raster` uses `annotate`. `capture`, `record`, `share` and
`shell` use `native`. `editor` uses `annotate`, `raster` and `ui`. `app` uses all of them.

## Rules for all packages

- Put logic in Blood. Use Objective-C (`<package>/csrc/*.m`, ARC) only for macOS frameworks.
- C symbols start with `bs_<package>_`. List them as `bs_<package>_*` in `ffi.symbols`.
- Images move between packages as **file paths** (PNG). Pixel buffers are RGBA8, straight alpha,
  top-left origin, `w * 4` bytes in each row.
- Coordinates in documents are `f64` image pixels, top-left origin. Screen rectangles are global
  points, top-left origin (the Quartz convention).
- A native call that waits for the user or for the system returns immediately, then posts an
  event. Native code declares `extern void bs_post(const char *kind, const char *payload);`.
  Payload fields are tab-separated. Blood reads events with `native.next_event()`.
- AppKit work must be on the main thread. The `ui` runner pumps `NSApp` events. Do not call
  `[NSApp run]` in library code.
- Public functions return an error; they do not hide it. No stubs and no false success.
- A real limit gets a `// TODO` comment that says what is missing.

## Events

| Kind | Payload | From |
|---|---|---|
| `capture.done` | mode, path, x, y, w, h, polygon points (`x,y;x,y`, lasso only) | `capture` |
| `capture.frames` | frame folder, frame count | `capture` |
| `capture.cancel` | mode | `capture` |
| `capture.error` | mode, message | `capture` |
| `capture.tick` | seconds left | `capture` |
| `area.picked` | purpose, x, y, w, h, display id | `capture` (for the recorder) |
| `record.started` | path | `record` |
| `record.tick` | elapsed ms | `record` |
| `record.done` | path, duration ms | `record` |
| `record.error` | message | `record` |
| `gif.progress` | percent | `record` |
| `gif.done` | path | `record` |
| `gif.error` | message | `record` |
| `trim.done` | path | `record` |
| `trim.error` | message | `record` |
| `record.webcam` | new corner of the camera picture | `record` |
| `ocr.done` | path, text (`\n`, `\t` and `\\` escaped) | `share` |
| `ocr.error` | path, message | `share` |
| `ocr.boxes` | path, then `x,y,w,h,text` fields (text escaped) | `share` |
| `ocr.detail` | as `ocr.boxes`, with the parts of each line; a first field `quick` marks the less exact reader | `share` |
| `ocr.codes` | path, then code fields | `share` |
| `upload.progress` | path, percent | `share` |
| `upload.done` | path, link | `share` |
| `upload.error` | path, message | `share` |
| `pin.closed` | pin id | `share` |
| `pin.edit` | pin id, path | `share` |
| `quick` | action, path, panel id | `share` |
| `share.done`, `share.cancel`, `drag.done` | result of a share or a drag | `share` |
| `folder.picked` | path | `shell` |
| `shortcut.recorded` | shortcut | `shell` |
| `shortcut.cleared` | none | `shell` |
| `menu` | command id | `shell` |
| `hotkey` | command id | `shell` |

## Command ids

`capture.fullscreen`, `capture.area`, `capture.window`, `capture.display:<id>`, `capture.lasso`,
`capture.timed`, `capture.scroll`, `capture.ocr`, `record.toggle`, `record.screen`, `open.launcher`,
`open.history`, `open.settings`, `open.recent:<n>`, `access.screen`, `app.restart`, `pins.unlock`,
`pins.close`, `quit`.

## The app loop

- `app/main.blood` runs `ui.app.Runner`. Each pass calls `turn`: native events, then the work in
  `State.todo`, then editor requests, pictures and settings.
- Window callbacks (`on`, `draw`) are pure. They put system work in `State.todo`.
- `Win.Anchor` is a hidden window. Do not remove it: without an open window, the runner polls all
  the time.
- The app deletes only its own files: frames after a successful join, pictures in `Core.scratch`,
  and history files that the user deletes. Editor exports go to `$TMPDIR/Capillary`.

## Minimum public API

Owners can add to this. They must not rename or remove what is here.

```blood
// annotate (pure)
pub enum Tool { Select, Arrow, Line, Rect, RoundRect, Ellipse, Pen, Text, Blur, Pixelate,
                Highlight, Magnifier, Step, Emoji, Crop }
pub struct Style { pub color: u32 /* 0xRRGGBB */, pub width: f64, pub opacity: f64, pub font_size: f64, pub text_bg: bool }
pub struct Document   // layers, selection, undo and redo; image w and h
Document.new(w: f64, h: f64) -> Document
// begin / drag / end pointer gestures, select, move, resize, delete, restyle, set_hidden,
// undo, redo, hit_test, set_text, add_blurs(rects), to_json, from_json
pub enum DrawOp       // flat, renderer-neutral primitives in paint order
Document.draw_ops(d: Document) -> Vec<DrawOp>

// raster
raster.size(path) ; raster.load(path) -> Image { w, h, rgba } ; raster.save_png / save_jpg(quality)
raster.render(source: Image, ops: [annotate.DrawOp]) -> Image    // exact export picture
raster.crop, mask_polygon, blur_rect, pixelate_rect, stitch_vertical, detect_rects

// capture
capture.start(mode, options)      // posts capture.done / cancel / error
capture.pick_area(purpose)        // posts area.picked
capture.windows() ; capture.displays()

// record
record.start(options) ; record.stop() ; record.pause(on) ; record.export_gif(path, out, options) ; record.trim(...)

// share
share.copy_image, copy_text, share_sheet, begin_drag, pin, unpin, ocr, ocr_boxes, find_sensitive,
upload(path, config)

// shell
shell.install_menu, set_menu, register_hotkeys, Settings (load, save), file_name(template, ...),
History (load, add, remove, search)

// editor
pub enum Msg ; pub struct State
editor.open(path) -> State ; editor.draw(s, mut v) ; editor.update(mut s, move msg, mut cmds)
```
