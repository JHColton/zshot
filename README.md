# zshot

A fast, native Wayland screenshot utility for **KDE Plasma 6**, written in Zig.

Press your hotkey: every monitor freezes, a full-screen overlay appears, drag a
region, release — the crop lands on your clipboard (or is saved, or both).

```
hotkey → freeze all outputs → drag → release → copy / save / both
```

Status: v1.0.0 — fully working on Fedora 45 KDE Plasma 6 (Wayland), verified
end-to-end on a mixed-HiDPI setup (4K 10-bit at 1.75× plus 1080p at 1×) with
KWin 6.7.x. Capture, frozen overlay, single- and multi-monitor spanning
selection, copy, save and notifications are verified on real hardware. Logic
and wire protocol are unit-tested on macOS and Linux.

## Why KDE needs its own path

KWin supports neither `wlr-screencopy` nor `ext-image-copy-capture`, and it has
no `wlr-layer-shell`. Its supported screenshot API is the session D-Bus
interface `org.kde.KWin.ScreenShot2`, which writes a raw frame to a pipe. zshot
uses that (via `libsystemd`'s sd-bus loaded at runtime), then shows its own
frozen fullscreen `xdg_toplevel` overlay per output. No portals, no PipeWire, no
external screenshot tools.

The frozen frame is displayed once by the parent surface. A single ARGB canvas
above it dims everything outside the selection and leaves a transparent hole
inside, drawing the border and crosshair in the same surface. Each update
repaints only the bands that changed between the old and new selection, so
selection cost follows pointer movement rather than selection area. Frame
callbacks pace each output independently (60 Hz and 75 Hz monitors do not fight
over one timer).

## Requirements

- Fedora 45 KDE Plasma 6 on Wayland (KWin 6.7.x expected; the API is stable
  since Plasma 6.0).
- At runtime: glibc and `libsystemd.so.0` (always present on Fedora KDE).
  PNG compression uses the system `libz.so.1` when available (the usual case)
  and falls back to a built-in encoder otherwise.
- To build: Zig **0.16.0** or **0.17.1** (both tested). Older versions are not supported.

## Build

```sh
# On Fedora (Zig 0.16.0 or 0.17.1):
zig build -Doptimize=ReleaseSafe        # zig-out/bin/zshot

# Cross-compile from macOS for Fedora x86_64:
zig build -Dtarget=x86_64-linux-gnu.2.39 -Doptimize=ReleaseSafe

# aarch64:
zig build -Dtarget=aarch64-linux-gnu.2.39 -Doptimize=ReleaseSafe
```

The binary is a single dynamically linked executable (~0.55 MB stripped). It
needs no libwayland, GTK, Qt, or PipeWire.

## Memory

Memory is dominated by frozen-frame copies, not by the selection. Rough numbers
for the tested two-monitor setup (4K/10-bit at 1.75× + 1080p):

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

## Install and authorize KWin

KWin requires screenshot clients to be declared in a `.desktop` file:

```sh
install -Dm755 zig-out/bin/zshot ~/.local/bin/zshot
zshot --setup        # writes ~/.local/share/applications/zshot.desktop
zshot --selftest     # should report: selftest: OK
```

`--setup` writes the caller's canonical executable path as `Exec=`, adds
`X-KDE-DBUS-Restricted-Interfaces=org.kde.KWin.ScreenShot2`, and installs a
visible entry advertising `X-KDE-Shortcuts=Print` (both required for KDE to
register the application shortcut — see [docs/kde-setup.md](docs/kde-setup.md)).
It then refreshes KDE's service cache on a best-effort basis. Re-run it after
moving or rebuilding the binary to a different path. If KWin still refuses,
run `kbuildsycoca6` or log out and back in.

Bind a shortcut: **System Settings → Keyboard → Shortcuts → Applications →
zshot**, then set its trigger (e.g. `Print`). Bind it to the entry installed
by `--setup`; do not copy `zshot.desktop` and bind the key to the copy —
that copy's `Exec=` points at a `.desktop` file and silently does nothing.
Re-run `--setup` after moving or rebuilding the binary, since KWin authorizes
the `.desktop` Exec path, not the process name.

## Usage

```sh
zshot                      # freeze + drag-to-capture overlay (can span outputs)
zshot --copy               # this invocation copies instead of the default action
zshot --save               # this invocation saves instead of copying
zshot --both               # copy and save
zshot --dir PATH           # save directory (default: <Pictures>/Screenshots)
zshot --filename TEMPLATE  # save filename template (%Y %m %d %H %M %S %s)
zshot --no-dim             # do not dim outside the selection
zshot --dim-opacity N      # dim opacity, 0.0–1.0
zshot --no-crosshair       # hide the crosshair guides
zshot --no-size            # hide the selection size badge
zshot --include-cursor     # capture the pointer in stills too
zshot --full               # capture the active screen immediately (saves)
zshot --output DP-2        # capture a named monitor (with --full/--capture-file)
zshot --demo               # overlay + selection with synthetic frames (no capture)
zshot --capture-file out.png
zshot --selftest
zshot --setup
zshot --probe              # low-level Wayland/global diagnostics
zshot --print-config
zshot --no-notify          # suppress desktop notifications
zshot --verbose            # debug logging (probe/selftest/overlay timing)
```

During a drag: **Shift** = save, **Ctrl** = copy + save, **Esc** / right-click =
cancel. Releasing the mouse confirms (no extra click needed). The badge shows
the crop size in real pixels.

Exit codes: `0` ok, `1` cancelled, `2` usage/config, `3` environment
(Wayland/D-Bus/KWin permission), `4` capture, `5` save/clipboard.

## Configuration

`~/.config/zshot/config` (or `$XDG_CONFIG_HOME/zshot/config`):

```ini
[general]
# copy | save | both
default_action = copy
# empty = <XDG Pictures>/Screenshots
save_dir =
filename = Screenshot_%Y-%m-%d_%H-%M-%S.png
# never | save | always
notify = save
include_cursor = false

[ui]
dim = true
dim_opacity = 0.45
border_width = 2
crosshair = true
show_size = true
```

Supported filename substitutions: `%Y %m %d %H %M %S %s` (epoch) and `%%`.
CLI flags override the file; explicit `--copy/--save/--both` also override the
Shift/Ctrl modifiers.

## Known limitations

- **KDE-only fast path.** GNOME/Mutter does not expose these protocols; the
  portal fallback is not implemented yet.
- **Freeze is an overlay, not a compositor freeze.** Capture happens before any
  window is mapped, then the frozen frame is shown. KWin may animate the
  fullscreen window briefly depending on your Plasma settings.
- **Selections can span outputs.** Like Spectacle, the rectangle is tracked in
  global logical coordinates (real output offsets preserved): starting on the
  smaller monitor truncates the taller one to the dragged band, and dead space
  between outputs (where no monitor covers the rect) is transparent in the
  result. Spanning images are stitched at the highest scale factor present,
  so magnification is uniform across outputs.
- **Clipboard owner is a forked child** (like `wl-copy`). It stays alive until
  the selection is replaced or ~5 minutes pass.
- **10-bit/HDR outputs are converted to 8-bit sRGB for the PNG/clipboard.**
  KWin's `RGBX8888`/`RGBX64` frames are normalized; color-management metadata
  and HDR tone mapping are not preserved.
- **Panels set to always-visible can remain above fullscreen windows** on some
  Plasma configurations.
- No annotation/editor, upload, OCR, window capture, or Flatpak sandbox support.
- The `.desktop` authorization is KDE's documented third-party mechanism; a
  rebuilt/moved binary needs `zshot --setup` again.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `KWin refused the capture: not authorized` | `zshot --setup`, then `kbuildsycoca6` or re-login |
| `could not load libsystemd.so.0` | install `systemd-libs` (normally present) |
| `WAYLAND_DISPLAY / XDG_RUNTIME_DIR are not set` | run inside the Plasma session, not a bare SSH shell |
| `Wayland connect failed: SocketNotFound / ConnectionRefused / PermissionDenied` | wrong session socket; `zshot --selftest` prints `XDG_SESSION_TYPE`, the runtime dir and which `wayland-*` sockets exist. Use a Konsole in the Wayland session, not SSH/sudo/Flatpak/toolbox. A stale `WAYLAND_DISPLAY` can usually be ignored (zshot scans `wayland-0..9`) |
| Overlay appears but keys don't work | the window needs focus; click the overlay once. Dragging still works |
| Capture is black / stale | run `zshot --selftest` and report the output |
| `no field named 'debug' in enum 'builtin.optimizemode'` | old checkout/Zig ≥0.16 required; `git pull` and use Zig 0.16+ |
| Everything else | `zshot --verbose --selftest`, `zshot --demo` to isolate overlay vs capture |

## Development

```sh
zig build test          # unit tests (macOS or Linux)
zig build               # default cross target on non-Linux hosts
zig build -Doptimize=ReleaseSafe
```

Layout: `src/wl` (Wayland wire protocol + client), `src/ui` (overlay, selection,
badge), `src/kwin` (sd-bus + ScreenShot2), `src/img` (PNG, stitch, resample), `tools/protogen`
(protocol XML → Zig metadata). See [docs/architecture.md](docs/architecture.md).

License: MIT. Vendored protocol XML is MIT (wayland/wayland-protocols); bitmap
font data is public domain.
