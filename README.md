# zshot

A fast, native Wayland screenshot utility written in Zig.
Press your hotkey: every monitor freezes, drag a region, release — the crop
lands on your clipboard (or is saved, or both). Drags can span outputs.

## Wayland support

| Compositor | Capture path | Verification |
| --- | --- | --- |
| KDE Plasma 6 | KWin ScreenShot2 | Existing Fedora 45 / KWin 6.7.x workflow. Mock capture tests pass. |
| Sway | ext or wlr | Both tested under headless Sway 1.11 with two outputs. |
| Niri | wlr | Tested capture and drag-to-save under nested Niri 25.11. |
| Hyprland | ext or wlr | Implemented through the shared protocols. Needs a live desktop check. |
| COSMIC | ext | Implemented through the shared protocols. Needs a live desktop check. |

Run `zshot --list-backends` to see what the session advertises without
taking a screenshot. Run `zshot --selftest` to verify actual capture.
See [Wayland testing](docs/wayland-testing.md) for details and limitations.

## Install

Build on Linux with Zig 0.16.0 or 0.17.1. The GNU build uses glibc.
Only KWin capture requires `libsystemd.so.0`. PNG compression uses
`libz.so.1` when available, with a built-in fallback.

```sh
zig build -Doptimize=ReleaseSafe
install -Dm755 zig-out/bin/zshot ~/.local/bin/zshot
zshot --list-backends
zshot --setup        # required on KDE, optional elsewhere for the icon and launcher
zshot --selftest
```

The single executable includes the icon and the Wayland client. Capture
requires no external screenshot tools, libwayland, GTK, Qt or PipeWire.

On Sway, Hyprland, COSMIC and Niri, bind your preferred shortcut to the
installed executable in your compositor settings. For example, add
`bindsym Print exec ~/.local/bin/zshot` to your Sway configuration.

### KDE authorization and shortcuts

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
zshot --list-backends      # report interfaces and automatic selection
zshot --backend NAME       # auto, kwin, ext, wlr
zshot --full               # save one output (active on KWin, first elsewhere)
zshot --output NAME        # choose an output for --full, --capture-file or --selftest
zshot --capture-file PATH  # capture one output to a file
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

zshot checks the Wayland registry for output capture protocols and uses
KWin's D-Bus service on Plasma. It captures all outputs before mapping the
overlay. Native Wayland capture uses layer-shell when available, with
fullscreen toplevels as a fallback. KWin keeps its fullscreen toplevels.
Repaints touch only changed bands. Spanning selections are stitched at
the highest scale present with transparent gaps between outputs. See
[architecture](docs/architecture.md) for the capture and rendering details.

## Known limitations

- GNOME/Mutter and X11 are unsupported. There is no portal backend.
- Native Wayland capture needs a compatible shared-memory format. DMA-BUF-only capture is unsupported.
- For unattended capture on multiple monitors, set `--output NAME`. The
  native protocols do not identify the active output.
- The frozen image is an overlay. KWin may briefly animate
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
| Environment/connect errors | Run from a terminal inside the Wayland session; `--selftest`/`--probe` print the session environment and sockets (a stale `WAYLAND_DISPLAY` is okay — zshot scans `wayland-0..9`) |
| Overlay appears but keys don't work | The window needs focus; click the overlay once. Dragging still works |
| Capture is black/stale, or anything else | `zshot --verbose --selftest`; `--demo` isolates overlay vs capture. Please include the output when reporting |

## Development

```sh
zig build test                       # unit tests (macOS or Linux)
zig build -Doptimize=ReleaseSafe     # the binary
```

Layout: `src/capture` (backend detection, native capture and pixel conversion),
`src/wl` (Wayland wire + client), `src/ui` (overlay/selection/badge),
`src/kwin` (sd-bus + ScreenShot2), `src/img` (PNG/stitch/resample),
`tools/protogen` (protocol XML → Zig metadata). See
[docs/architecture.md](docs/architecture.md).

License: MIT. Vendored protocol XML is MIT (wayland/wayland-protocols and swaywm/wlr-protocols);
bitmap font data is public domain.
