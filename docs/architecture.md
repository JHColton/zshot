# Architecture

```
hotkey
  │
  ├─ config + CLI
  ├─ Wayland connect, registry, outputs (xdg-output names/logical sizes), seat
  ├─ select a capture backend from the registry or KWin D-Bus service
  ├─ capture all outputs into upright BGRA8 frames backed by wl_shm
  ├─ one overlay per output (layer-shell or fullscreen xdg_toplevel)
  │     parent surface = frozen frame (wp_viewport: full buffer → logical size)
  │     canvas subsurface (full logical ARGB):
  │        dim outside the selection
  │        transparent hole inside the selection (reveals the parent)
  │        border + crosshair drawn in the same surface
  │     badge subsurface (8×8 bitmap font, ARGB)
  ├─ pointer drag → global logical rect, clamped to the union of outputs
  │     update only the changed selection/chrome bands (per-output intersection)
  ├─ release → clipboard selection taken (while focused)
  ├─ unmap overlay → destroy → wl_display roundtrip (desktop goes live again)
  ├─ crop (device pixels) → PNG, or stitch (spanning outputs) → RGBA PNG
  ├─ save: atomic rename to <Pictures>/Screenshots; notify
  └─ fork clipboard owner; child serves image/png after parent exits
```

## Capture backend selection

`--list-backends` inspects the registry and queries D-Bus name ownership
without requesting pixels. Normal capture handles `--backend auto` as follows.

1. Prefer `ext_image_copy_capture_manager_v1` together with
   `ext_output_image_capture_source_manager_v1`. A toplevel source alone
   cannot capture an output.
2. Use `zwlr_screencopy_manager_v1` if ext is absent or offers no supported
   shared-memory format. Explicit overrides disable this fallback. Failed
   or stopped sessions never trigger a retry through another protocol.
3. When neither native protocol is advertised, check the session bus for
   `org.kde.KWin.ScreenShot2` or `org.kde.KWin`. The existing KWin transport
   handles authorization, the pipe and Qt pixel formats. Forcing `kwin`
   skips the name check and exposes the original D-Bus diagnostics.

The ext backend waits for a complete batch of buffer constraints, attaches a
fresh buffer, damages its entire extent and requests one frame. Screencopy
uses the advertised stride and waits for `buffer_done` on v3. Versions 1
and 2 proceed on the first shared-memory buffer event. Both paths wait
for `ready` with a ten-second deadline per output. They accept ARGB, XRGB,
ABGR and XBGR in 8888 and 2101010 layouts. The frame transform comes from
ext's frame event or the wl_output transform for wlr. Rotated, padded or
bottom-up buffers use a second pool while normalizing. Tightly packed,
upright buffers convert in place.

The capture hook temporarily owns the Wayland event stream. All captures
finish before any overlay surface is created. This prevents a screenshot
from showing the overlay and keeps configure events in the UI handler.
The layer surfaces anchor to all four edges of each output and ignore
exclusive zones so panels do not shrink the selection area. KDE keeps
its existing xdg-shell window roles.

## Overlay composition and damage

The frozen frame is uploaded **once**. The parent surface shows it at the
output's logical size; it never moves or changes during the drag.

A single ARGB canvas sits above the parent:

- outside the selection it paints the dim color,
- inside the selection it is fully transparent, so the frozen parent shows
  through unchanged,
- the selection border and crosshair are painted into the same canvas.

There is no separate selection surface and no large `wp_viewport` crop to
resample. When the selection changes, the client computes the **symmetric
difference** between the old and new rectangles and repaints only those bands,
plus the old/new border and crosshair bands. A frame that grows a large
rectangle by one pixel touches one thin strip; cost follows pointer movement,
not selection area. The badge is a separate small surface and is only
repainted when its text/scale changes.

### Frame pacing

The drag-start output's `wl_surface.frame` callback paces refreshes. Motion
events set a dirty flag and keep only the latest pointer position; the next
callback performs at most one refresh, so a 60 Hz and a 75 Hz output do not
fight over one timer. The parent gets a 1×1 damage anchor so its commit is
presented and the callback fires; all meaningful damage comes from the
canvas/badge children. Other affected outputs (spanning drags) are committed
with their damage on each refresh.

### Memory

Dominated by frozen-frame copies, not by the selection. Rough numbers for
the tested two-monitor setup (4K/10-bit at 1.75× + 1080p):

| Phase | Approx. memory |
| --- | --- |
| 1080p only, overlay up | ~20–25 MiB RSS |
| 4K only, overlay up | ~48–55 MiB RSS |
| Both monitors, overlay up | ~62 MiB RSS measured (frames live only in the ~58 MiB of shm buffers) |
| Peak while freezing/copying frames | ≈ overlay steady state (capture drains straight into the shm pool — no transient second frame copy) |
| Full-screen 4K PNG encode (brief) | +20–40 MiB (filtered-scanline + compressed buffers, freed right after encoding) |
| Clipboard owner after release | ~10–20 MiB (overlay pools are released before fork) |

The 4K frame is ~32 MiB at 4 B/px (`RGBX8888`); its logical-size canvas is
~10 MiB. A 1080p frame and canvas are ~8 MiB each; the badge pool is 128 KiB.
Selection size does not change overlay memory — only the final PNG size does.
If KWin reports a 64-bit format (`RGBX64`, 8 B/px), the frame buffer doubles;
zshot converts it to 8-bit BGRA once before creating the overlay.

### Teardown

On release the clipboard selection is taken while the overlay still has focus,
then the parent buffer is detached and committed to unmap the overlay first
(so the frozen frame/dim never flashes while children disappear), child
subsurfaces and `wl_buffer`s are destroyed, and the connection is flushed and
roundtripped. Encoding/stitching, saving, and notifications all happen after
the desktop is live again; pools are freed after encoding and before the
clipboard fork.

## Modules

| Path | Responsibility |
| --- | --- |
| `src/csys.zig` | libc/POSIX layer: sockets + SCM_RIGHTS, poll, memfd/mmap, pipes, fork/exec, files, time |
| `src/wl/wire.zig` | Wayland wire protocol: framing, marshalling, fd passing, proxy registry, dispatch |
| `src/wl/client.zig` | registry discovery, outputs + xdg-output, seat/pointer/keyboard, wm-base ping |
| `src/wl/shm.zig` | memfd-backed wl_shm pools and buffers |
| `src/wl/clipboard.zig` | wl_data_source setup and the forked owner event loop |
| `src/capture/backend.zig` | Capability detection, backend selection and single-output or overlay capture |
| `src/capture/frame.zig` | BGRA8 frame and storage lifetime |
| `src/capture/native.zig` | ext and wlr request and event handling |
| `src/capture/pixels.zig` | Shared-memory negotiation, transform and channel conversion |
| `src/kwin/bus.zig` | backend interface for ScreenShot2 (mockable) |
| `src/kwin/sd_bus.zig` | minimal sd-bus wrapper loaded with dlopen; message building/parsing |
| `src/kwin/screenshooter.zig` | pipe capture, stride/format validation, conversion to BGRA8 |
| `src/kwin/setup.zig` | `.desktop` authorization + embedded-icon installer |
| `src/ui/overlay.zig` | overlay windows, dim/hole canvas, chrome, selection state machine |
| `src/ui/selection.zig` | drag normalization, clamping, logical→pixel mapping |
| `src/ui/badge.zig`, `font.zig` | size readout with the public-domain 8×8 font |
| `src/img/png.zig` | PNG encoder (adaptive Sub/Up/None row filters; system zlib via dlopen with std-flate fallback, level 4; RGB or RGBA) |
| `src/img/stitch.zig` | Combine a cross-output selection into one BGRA canvas at the highest scale (Spectacle-style combined image; transparent pockets) |
| `src/img/resample.zig` | BGRA region resampling (area-average down, bilinear up) for stitch segments |
| `src/actions.zig` | save directory/filename/collision/atomic write, notify-send |
| `src/config.zig` | INI config, action resolution |
| `tools/protogen` | protocol XML → Zig metadata (build-time host tool) |

## Key decisions

**No libwayland.** The wire format and protocol metadata are generated from
vendored XML by a build-time Zig tool; the client implements framing, fd
passing and dispatch itself. That keeps the binary free of Wayland/GTK/Qt
dependencies and lets the marshalling be unit-tested on macOS.

**sd-bus via dlopen.** Fedora KDE guarantees `libsystemd.so.0`. Loading it at
runtime avoids a link-time Fedora sysroot when cross-compiling and avoids
reimplementing D-Bus. The D-Bus backend is behind a small vtable, so capture
logic is testable with a mock. The `a{sv}` reply is walked with explicit
container enters (`a` → `e` → `v`) and values are read by the type reported for
the variant contents.

**Pipe drain without a thread.** KWin sends the method reply before its writer
thread starts, so after `sd_bus_call` returns we simply read until
`stride × height` bytes (or EOF/timeout). The writer unblocks as we drain.

**Frame formats.** KWin reports Qt image formats. Formats 4/5/6 (32-bit
RGB32/ARGB32) are used directly; 16/17/18 (RGBX8888/RGBA8888), 25/26/27
(RGBX64/RGBA64), 13/29 (RGB888/BGR888) and 28 (Grayscale16) are converted to
8-bit BGRA once after capture. Stride is validated against the real
bytes-per-pixel, which matters on 10-bit outputs. Conversion happens in
place in the destination buffer (the overlay's wl_shm pool, or a heap
buffer for non-overlay captures): forward for same/shrink formats,
backward for expanding ones, with per-format specialized loops and a
comptime LUT for the 16→8-bit rounding.

**Hole-canvas overlay.** A static parent plus one dim/hole canvas keeps the
selection visual identical while making drag updates proportional to movement,
not area. This was the difference between a janky and a smooth 4K/60 Hz
selection.

**Clipboard ownership.** Wayland selections die with their client, so zshot
takes the selection (`set_selection`) while the overlay is still focused,
unmaps, encodes, assigns the payload to the clipboard state, drops the pools,
then forks. The parent exits without touching the Wayland connection again;
the child pumps the fd and answers `send` requests (requests received during unmap wait in a descriptor queue and later requests wait in the socket buffer) until the selection is
replaced or a timeout fires.

## Coordinate spaces

- Pointer events are surface-local logical coordinates (the parent viewport
  makes the surface logical size); enter/motion are translated through the
  output's logical origin into global logical coordinates for drags.
- Selections are logical `Rect`s in global coordinates, clamped to the union
  of all outputs. Each overlay displays its intersection with the rect,
  shifted into surface-local coordinates.
- `mapToPixels` scales by `frame.width / logical_width` (and Y) and clamps to
  the frame: single-output saves are native device pixels. Spanning saves
  stitch per-output segments resampled to the highest scale present
  (uniform magnification, edge-based rounding so tiles share edges), with
  transparent pockets where no output covers the rect.
- The canvas and badge are logical-sized surfaces, 1:1 with surface
  coordinates; the parent viewport maps the captured buffer to the logical
  surface size.

## Testing strategy

Unit tests: wire-format golden tests (including spec-encoded message bytes), protocol
metadata checks, selection/crop math, multi-output stitching and resampling,
RGBX64/RGBX8888 conversion, PNG encode + in-process decode/unfilter,
config/filename parsing, capture pipeline with a mock ScreenShot2 backend.

Fedora: `--selftest` (environment, protocols, D-Bus, real capture), `--demo`
(overlay without capture), `--capture-file` (raw capture), then interactive
copy/save. See [fedora-testing.md](fedora-testing.md).
