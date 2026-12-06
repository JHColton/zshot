# Architecture

```
hotkey
  │
  ├─ config + CLI
  ├─ Wayland connect, registry, outputs (xdg-output names/logical sizes), seat
  ├─ capture every output via KWin ScreenShot2 (org.kde.KWin.ScreenShot2)
  │     D-Bus call returns { width, height, stride, format, scale, screen }
  │     pixels are drained from a pipe into a memfd (wl_shm)
  ├─ one fullscreen xdg_toplevel per output (set_fullscreen(output))
  │     parent surface  = frozen frame (wp_viewport: full buffer → logical size)
  │     child subsurfaces:
  │        dim (1×1 scaled)                 outside the selection
  │        selection (same memfd, cropped)  undimmed selection
  │        borders / crosshair (1×1 scaled)
  │        badge (8×8 bitmap font, ARGB)
  ├─ pointer drag → logical rect, clamped to the output
  │     moving the selection only changes viewport source/dest + positions
  ├─ release → crop (device pixels) → PNG
  ├─ clipboard: wl_data_source (image/png) + fork; child serves after parent exit
  └─ save: atomic rename to <Pictures>/Screenshots
```

## Modules

| Path | Responsibility |
| --- | --- |
| `src/csys.zig` | libc/POSIX layer: sockets + SCM_RIGHTS, poll, memfd/mmap, pipes, fork/exec, files, time |
| `src/wl/wire.zig` | Wayland wire protocol: framing, marshalling, fd passing, proxy registry, dispatch |
| `src/wl/client.zig` | registry discovery, outputs + xdg-output, seat/pointer/keyboard, wm-base ping |
| `src/wl/shm.zig` | memfd-backed wl_shm pools, buffers, solid-color pool |
| `src/wl/clipboard.zig` | wl_data_source setup and the forked owner event loop |
| `src/kwin/bus.zig` | backend interface for ScreenShot2 (mockable) |
| `src/kwin/sd_bus.zig` | minimal sd-bus wrapper loaded with dlopen; message building/parsing |
| `src/kwin/screenshooter.zig` | pipe capture, validation, frame ownership |
| `src/kwin/setup.zig` | `.desktop` authorization installer |
| `src/ui/overlay.zig` | overlay windows, chrome composition, selection state machine |
| `src/ui/selection.zig` | drag normalization, clamping, logical→pixel mapping |
| `src/ui/badge.zig`, `font.zig` | size readout with the public-domain 8×8 font |
| `src/img/png.zig` | PNG encoder (std.compress.flate zlib) |
| `src/actions.zig` | save directory/filename/collision/atomic write, notify-send |
| `src/config.zig` | INI config, action resolution |
| `tools/protogen` | protocol XML → Zig metadata (build-time host tool) |

## Key decisions

**No libwayland.** The wire format and protocol metadata are generated from
vendored XML by a build-time Zig tool; the client implements framing, fd
passing and dispatch itself. That keeps the binary free of Wayland/GTK/Qt
dependencies and lets the marshalling be unit tested on macOS.

**sd-bus via dlopen.** Fedora KDE guarantees `libsystemd.so.0`. Loading it at
runtime avoids a link-time Fedora sysroot when cross-compiling and avoids
reimplementing D-Bus. The D-Bus backend is behind a small vtable, so capture
logic is testable with a mock.

**Pipe drain without a thread.** KWin sends the method reply before its writer
thread starts, so after `sd_bus_call` returns we simply read until
`stride × height` bytes (or EOF/timeout). The writer unblocks as we drain.

**Overlay composition.** The frozen frame lives once in a memfd. The parent
surface displays it; the selection is a second wl_buffer over the same memory
with a `wp_viewport` crop. Dim/borders/crosshair are 1×1 buffers stretched by
the compositor. Dragging therefore performs no pixel copies or uploads.

**Clipboard ownership.** Wayland selections die with their client, so after
`set_selection` zshot forks. The parent exits immediately (skipping cleanup so
it never writes to the shared socket again); the child pumps the Wayland fd and
answers `send` requests until the selection is replaced or a timeout fires.

## Coordinate spaces

- Pointer events are surface-local logical coordinates (the parent viewport
  makes the surface logical size).
- Selections are logical `Rect`s clamped to the output.
- `mapToPixels` scales by `frame.width / logical_width` (and Y) and clamps to
  the frame, so saved images are always native device pixels.
- Subsurface positions are logical; viewport sources are buffer pixels
  (`buffer_scale = 1` everywhere).

## Testing strategy

macOS: wire-format golden tests, protocol metadata checks, selection/crop math,
PNG encode + in-process decode (plus a Pillow check during development), config
and filename parsing, capture pipeline with a mock ScreenShot2 backend.

Fedora: `--selftest` (environment, protocols, D-Bus, real capture), `--demo`
(overlay without capture), `--capture-file` (raw capture), then interactive
copy/save. See [fedora-testing.md](fedora-testing.md).
