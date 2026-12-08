# zshot on Fedora KDE — setup & verification

This is the verification checklist used on Fedora 45 KDE (Plasma 6, Wayland).
It is kept as a reference for re-testing after changes. The build has been
verified end-to-end on real hardware, including a 4K/60 Hz 10-bit output at
1.75× fractional scale and a 1080p/75 Hz output.

## 0. Get the binary

Build on Fedora with Zig 0.16.0 or 0.17.1 (both tested):

```sh
git clone <this repo> zshot && cd zshot
zig build -Doptimize=ReleaseSafe
```

(Or copy a release binary to the machine.) Then, in a **Konsole window
inside the Plasma session** (not a plain SSH shell without the Wayland
environment):

```sh
chmod +x ~/zshot
./zshot --version   # expect: zshot 1.0.0 ...
```

## 1. Environment + protocol self-test

```sh
./zshot --selftest
```

Expected: environment values, one `output:` line per monitor, `capture ok`,
`png ok`, and `selftest: OK`.

If it reports `NoAuthorized`, continue to step 2 and re-run.

## 2. KWin authorization

```sh
./zshot --setup
./zshot --selftest
```

`--setup` prints the installed desktop file and its `Exec=` path. Notes:

- Run `--setup` from the final location of the binary; re-run it after moving it.
- If KWin still refuses: `kbuildsycoca6` (or log out/in) and retry.
- Check the file: `cat ~/.local/share/applications/zshot.desktop`.

## 3. Raw capture

```sh
./zshot --capture-file /tmp/zshot-test.png
file /tmp/zshot-test.png
```

Open the PNG and confirm it is your desktop at native resolution (no cursor).
Then check a specific monitor:

```sh
./zshot --selftest        # note the output names, e.g. eDP-1 / DP-2
./zshot --capture-file /tmp/zshot-dp2.png --output DP-2
```

## 4. Overlay without capture (isolates UI from KWin D-Bus)

```sh
./zshot --demo
```

Expected: every monitor shows a synthetic gradient/checker "frozen" image,
darkened outside your selection, crosshair, live `W x H` badge, and a selection
hole that reveals the undimmed frame. Large and small selections should track
equally smoothly. Drag around, then press Esc. Try on each monitor.

## 5. Real overlay + copy

Bind the shortcut (step 7) or run `./zshot` from Konsole. Drag a region and
release. Paste into any app (e.g. Konsole's image paste, Telegram, Krita).

Check the clipboard contains an image (if `wl-clipboard` is installed):

```sh
wl-paste --list-types
```

## 6. Save, modifiers, config

```sh
./zshot --save            # should write to ~/Pictures/Screenshots (or XDG Pictures)
ls -l ~/Pictures/Screenshots/
./zshot --both            # copy + save
# The "Saved …" notification should appear only after the overlay is gone.
```

- Hold **Shift** while releasing the mouse: save.
- Hold **Ctrl** while releasing: copy + save.
- Edit `~/.config/zshot/config` (see README) and verify `./zshot --print-config`.

Verify the saved PNG opens and has the exact dimensions shown in the badge.
The overlay should disappear almost immediately on mouse release (encoding
continues after unmapping; `./zshot --verbose` logs `unmap in X ms`).

## 7. Bind a global shortcut

System Settings → Keyboard → Shortcuts → **Applications → zshot**:

- Trigger: whatever you like (e.g. Print, or Meta+Shift+S)
- Bind it to the `zshot.desktop` entry installed by `./zshot --setup`;
  do not copy that file and bind the key to the copy

Press it. The overlay should appear without a permission dialog.

## 8. Multi-monitor / HiDPI

- `zshot` with two monitors: all should freeze; select on each.
- Fractional or 2× scaling: the saved PNG must be device-pixel sized (badge
  shows pixels), not logical pixels.
- Spanning selection: start on one monitor, drag across the bezel into the
  other (save with Shift). The saved image should contain both segments at
  uniform magnification (highest scale factor present); real output offsets
  are preserved, so starting on the shorter monitor truncates the taller
  one to the dragged band, and dead space between outputs (where no monitor
  covers the rect) is transparent. Check with `file <saved.png>` (dimensions
  should be logical span × max scale) and an image viewer.
- The size badge during a span (on the drag-start monitor) shows the
  stitched pixel dimensions.

## 9. Report back

Please paste:

1. `./zshot --selftest` output (after `--setup`).
2. Whether `--demo` shows the overlay correctly (and on which monitors).
3. Real overlay behaviour: freeze, drag, Esc, release-to-copy.
4. Whether paste works, and where the saved file goes.
5. KWin/Plasma version: `kwin_wayland --version; plasmashell --version`.
6. Any `./zshot --verbose --selftest` errors (with full text).

Anything broken here gets fixed next; the code is structured so capture,
overlay, and clipboard can be debugged independently (`--capture-file`,
`--demo`, `--save`).
