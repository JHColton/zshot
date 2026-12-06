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
Exec=/home/you/.local/bin/zshot
NoDisplay=true
X-KDE-DBUS-Restricted-Interfaces=org.kde.KWin.ScreenShot2;
```

It uses the canonical path of the running binary, so run it **after** installing
or moving zshot. KDE's service cache normally picks the file up immediately; if
not, run `kbuildsycoca6` or log out/in.

Without the desktop file, KWin returns
`org.kde.KWin.ScreenShot2.Error.NoAuthorized` and zshot prints instructions.

## Shortcut

System Settings → Keyboard → Shortcuts → Custom → **Edit… → New…**:

- Name: zshot
- Command: the absolute path printed by `zshot --setup`
  (e.g. `/home/you/.local/bin/zshot`)
- Trigger: e.g. `Meta+Shift+S`

This is a real global shortcut, so it works without keeping a terminal open.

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
