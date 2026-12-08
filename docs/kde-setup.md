# KDE setup notes

## Why this exists

KWin deliberately does not implement the generic Wayland screenshot protocols:

- `wlr-screencopy-unstable-v1` — wlroots-only.
- `ext-image-copy-capture-v1` — [KDE rejected it](https://bugs.kde.org/show_bug.cgi?id=513785)
  in favour of portals.
- `wlr-layer-shell-unstable-v1` — no KWin support.

KDE's supported client API is the session D-Bus interface
`org.kde.KWin.ScreenShot2`, used by Spectacle and the KDE portal. It returns raw
pixels through a pipe (no temporary PNG, no portal prompt) and captures a named
output at native resolution:

```
CaptureScreen(name: s, options: a{sv}, pipe: h) -> results: a{sv}
```

zshot calls it once per output before mapping any window, so the result is the
desktop exactly as it looked when the hotkey fired. The freeze UI is then a
fullscreen `xdg_toplevel` per output (KWin has no layer-shell).

## The authorization rule

KWin only accepts ScreenShot2 calls from executables whose `.desktop` file
declares the restricted interface. On KWin 6.7.x the check is:

1. resolve the caller's pid (`/proc/<pid>/exe`),
2. find the `.desktop` whose `Exec` canonicalizes to that executable,
3. require `X-KDE-DBUS-Restricted-Interfaces` to contain
   `org.kde.KWin.ScreenShot2`.

`zshot --setup` writes exactly that:

```ini
[Desktop Entry]
Type=Application
Name=zshot
GenericName=Screenshot Tool
Comment=Fast Wayland region screenshot for KDE Plasma
Exec=/home/you/.local/bin/zshot
Icon=zshot
Categories=Graphics;
Terminal=false
NoDisplay=false
StartupNotify=false
X-KDE-Shortcuts=Print
X-KDE-DBUS-Restricted-Interfaces=org.kde.KWin.ScreenShot2;
```

`NoDisplay=false` and `X-KDE-Shortcuts` are load-bearing, not cosmetic:
KWin's global-shortcut daemon and the Shortcuts KCM discover application
launch actions by scanning *visible* services that advertise a shortcut.
With `NoDisplay=true` the entry never becomes an active `_launch`
component, and the workaround people reach for — copying the file
(e.g. `zshot.desktop.desktop`) and binding the key to the copy — fails
silently, because the copy's `Exec=` points at the `.desktop` file itself.

It uses the canonical path of the running binary, so run it **after** installing
or moving zshot. `--setup` also installs the application icon (an embedded
256×256 PNG) to `icons/hicolor/256x256/apps/zshot.png` under the same data
home, and runs `kbuildsycoca6` / `gtk-update-icon-cache` on a best-effort
basis so the service cache (and KWin's shortcut registry) and icon cache pick
the files up immediately; if not, run `kbuildsycoca6` or log out/in. Prefix
installs (`zig build install --prefix ...`) additionally install the full
16–512px icon set from `assets/icons/`.

Without the desktop file, KWin returns
`org.kde.KWin.ScreenShot2.Error.NoAuthorized` and zshot prints instructions.

## Shortcut

System Settings → Keyboard → Shortcuts → **Applications → zshot**, then set
its trigger (e.g. `Print`, the default advertised in the `.desktop` file,
or `Meta+Shift+S`). Bind it to the `zshot.desktop` entry installed by
`--setup` — do not copy that file and bind the key to the copy.

This is a real global shortcut, so it works without keeping a terminal open.
(A Custom shortcut running the absolute path printed by `zshot --setup`
also works, but the Applications binding reuses the one installed entry.)

Variants (each gets its own shortcut if you like):

- `zshot --save` — always save.
- `zshot --both` — always copy and save.
- `zshot --output DP-2 --full` — capture one monitor without the overlay.

## Notes

- Plasma's fullscreen animation settings can add a short transition when the
  overlay maps. If that bothers you, tune the Scale effect in System Settings or
  add a window rule for `zshot`.
- Panels configured "always visible" may stay above a fullscreen window; that is
  a compositor choice, not something a client can override without layer-shell.
- `--selftest` reports the KWin interface version and a real capture; include its
  output when reporting problems.
