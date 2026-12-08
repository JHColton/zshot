# zshot

A fast, native Wayland screenshot utility for **KDE Plasma 6**, written in Zig.
Press your hotkey: every monitor freezes, drag a region, release — the crop
lands on your clipboard (or is saved, or both). Drags can span outputs.

Status: v1.0.0, verified end-to-end on Fedora 45/KWin 6.7.x with a mixed-HiDPI
setup (4K 10-bit at 1.75× plus 1080p at 1×). See [docs/architecture.md](docs/architecture.md)
for design details.

## Install

Requires Fedora 45 KDE Plasma 6 on Wayland. At runtime: glibc and
`libsystemd.so.0`; PNG compression uses the system `libz.so.1` when available
(built-in fallback otherwise). To build: Zig **0.16.0** or **0.17.1**.

```sh
zig build -Doptimize=ReleaseSafe   # add -Dtarget=aarch64-linux-gnu.2.39 to cross-compile
install -Dm755 zig-out/bin/zshot ~/.local/bin/zshot
zshot --setup        # installs the .desktop entry + app icon
zshot --selftest     # should report: selftest: OK
```

The binary is a single ~0.63 MB stripped executable (including the embedded
app icon); no libwayland/GTK/Qt/PipeWire.

KWin only accepts captures from executables declared in a `.desktop` file.
`--setup` writes that file (canonical `Exec=` path for the running binary,
`X-KDE-DBUS-Restricted-Interfaces=org.kde.KWin.ScreenShot2`, visible entry
advertising `X-KDE-Shortcuts=Print`), installs the app icon, and refreshes
KDE's caches.
Re-run it after moving/rebuilding the binary. Details:
[docs/kde-setup.md](docs/kde-setup.md).

Bind a shortcut: **System Settings → Keyboard → Shortcuts → Applications →
zshot**, then set its trigger (e.g. `Print`). Bind it to the entry installed
by `--setup` — do not copy `zshot.desktop` and bind the key to the copy; its
`Exec=` points at a `.desktop` file and silently does nothing.

## Usage

```sh
zshot                      # freeze + drag-to-capture (can span outputs)
zshot --copy | --save | --both
zshot --dir PATH           # save directory (default: <Pictures>/Screenshots)
zshot --filename TEMPLATE  # %Y %m %d %H %M %S %s (epoch) %%
zshot --include-cursor     # capture the pointer in stills too
zshot --full               # capture the active screen without the overlay (saves)
zshot --output NAME        # with --full/--capture-file: choose an output
zshot --capture-file PATH  # capture the active screen to a file
zshot --no-dim | --dim-opacity N | --no-crosshair | --no-size
zshot --no-notify
zshot --demo               # overlay with synthetic frames (no capture)
zshot --probe | --selftest | --print-config | --verbose
```

During a drag: **Shift** = save, **Ctrl** = copy + save, **Esc** / right-click =
cancel; releasing the mouse confirms. Exit codes: `0` ok, `1` cancelled,
`2` usage/config, `3` environment, `4` capture, `5` save/clipboard.

## Configuration

`~/.config/zshot/config` (or `$XDG_CONFIG_HOME/zshot/config`); see
`config.example` for annotated defaults.

```ini
[general]
default_action = copy      # copy | save | both
save_dir =                 # empty = <XDG Pictures>/Screenshots
filename = Screenshot_%Y-%m-%d_%H-%M-%S.png
notify = save              # never | save | always
include_cursor = false

[ui]
dim = true
dim_opacity = 0.45
border_width = 2
crosshair = true
show_size = true
```

CLI flags override the file and the Shift/Ctrl modifiers.

## How it works

KWin has no `wlr-screencopy`/`ext-image-copy-capture`, so zshot uses its
supported `org.kde.KWin.ScreenShot2` D-Bus API (via sd-bus loaded at runtime),
captures every output *before* mapping any window, and shows the frozen frames
in fullscreen toplevels with a dim/hole canvas above them. Repaints touch only
changed bands, so selection cost follows pointer movement, not area. Frames
are drained straight into wl_shm pools and converted to BGRA in place;
PNG uses adaptive row filters with zlib compression. Spanning selections are
stitched at the highest scale present with transparent dead-space pockets.
No portals, no PipeWire, no external tools.

## Known limitations

- **KDE-only.** GNOME/Mutter is not supported (no portal fallback yet).
- **Freeze is an overlay, not a compositor freeze** — KWin may briefly animate
  the fullscreen window depending on Plasma settings; always-visible panels
  can stay above it.
- **10-bit/HDR outputs are saved as 8-bit sRGB** (no color-management metadata).
- **Clipboard owner is a forked child** (like `wl-copy`), alive until the
  selection is replaced or ~5 minutes pass.
- No annotation/editor, upload, OCR, window capture, or FlatPak support.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `KWin refused the capture: not authorized` | `zshot --setup`, then `kbuildsycoca6` or re-login |
| `could not load libsystemd.so.0` | install `systemd-libs` (normally present) |
| Environment/connect errors | Run in a Konsole inside the Plasma session, not SSH/sudo/Flatpak; `--selftest`/`--probe` print the session environment and sockets (a stale `WAYLAND_DISPLAY` is okay — zshot scans `wayland-0..9`) |
| Overlay appears but keys don't work | The window needs focus; click the overlay once. Dragging still works |
| Capture is black/stale, or anything else | `zshot --verbose --selftest`; `--demo` isolates overlay vs capture. Please include the output when reporting |

## Development

```sh
zig build test                       # unit tests (macOS or Linux)
zig build -Doptimize=ReleaseSafe     # the binary
```

Layout: `src/wl` (Wayland wire + client), `src/ui` (overlay/selection/badge),
`src/kwin` (sd-bus + ScreenShot2), `src/img` (PNG/stitch/resample),
`tools/protogen` (protocol XML → Zig metadata). See
[docs/architecture.md](docs/architecture.md).

License: MIT. Vendored protocol XML is MIT (wayland/wayland-protocols);
bitmap font data is public domain.
