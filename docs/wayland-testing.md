# Wayland capture checks

Run from a terminal in the Wayland session. On Plasma, run `zshot --setup`
from the final install location before the first capture. See the
[Fedora KDE checklist](fedora-testing.md) for authorization and shortcuts.

## Select a backend

```sh
zshot --list-backends
zshot --probe
zshot --verbose --selftest
```

The list reports advertised interfaces and KWin service ownership. Only
the self-test requests pixels. Look for the selected backend, output names,
native dimensions and a successful PNG encode. For additional coverage,
repeat the test with each available backend.

```sh
zshot --backend ext --selftest
zshot --backend wlr --selftest
zshot --backend kwin --selftest
```

| Session | Expected automatic choice |
| --- | --- |
| KDE Plasma 6 with ScreenShot2 | kwin |
| Hyprland or Sway with both capture protocols | ext, with wlr available for unsupported shared-memory formats |
| COSMIC with ext output capture | ext |
| Niri with screencopy | wlr |

Capabilities vary by version, configuration and session permissions.
An unavailable forced native backend exits with code 3. Unknown backend
names exit with code 2. A missing output exits with code 4.

## Verify pixels and input

1. Use different backgrounds on each monitor. Substitute the name from
   `--selftest` in `zshot --output DP-1 --capture-file /tmp/zshot-dp1.png`.
   Check native dimensions, channel order and orientation. Repeat with
   `--include-cursor` while the pointer is on that output.
2. Run `zshot --demo` to check overlay placement without requesting pixels.
   Press Escape or right-click. Expect cancellation with exit code 1.
3. Run `zshot --both --verbose`. Drag across two outputs, including any
   fractional scale or rotated display. Check that the overlay covers panels,
   the crop is upright and there is no seam. Paste the result into an editor.
   With wl-clipboard installed, compare `wl-paste -t image/png | sha256sum`
   with the checksum of the saved PNG.
4. Repeat with each supported override. Confirm that Shift saves, Ctrl
   copies and saves, and that a later clipboard selection replaces zshot.

For the native paths, `--full` and `--capture-file` use the first connected
output in registry order when no name is given. Use `--output` for a stable
choice across logins. KWin retains its active-screen behavior.

## Test coverage for this change

Tests used Zig 0.17.1 and an offline Alpine Linux AArch64 VM with simulated
input. Both GNU release targets (x86-64 and AArch64) were cross-compiled.
The VM ran an AArch64 musl build.

- **Headless Sway 1.11, pixman** — ext and wlr returned identical PNGs for
  a static output. A 700 × 100 selection across two 640 × 480 outputs
  contained exactly 540 red and 160 green columns. After rotating the second
  output 90 degrees at 125% scale, both backends reported 480 × 640 native
  pixels. A second spanning drag used wlr. Clipboard and saved PNG hashes
  matched for both drags. Escape cancelled the demo.
- **Nested Niri 25.11** — automatic selection chose wlr. The self-test and a
  160 × 100 drag-to-save completed successfully.
- **KDE Plasma** — the KWin mock tests cover the capture calls, reply parsing
  at the frame boundary and format conversion. The new build still needs a
  Plasma session check.
- **Hyprland and COSMIC** — live verification is outstanding. Hyprland could
  not initialize a graphics allocator under the virtual display. COSMIC was
  unavailable in the test environment.
