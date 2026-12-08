//! One-time setup: install the KDE .desktop file that authorizes zshot to call
//! KWin's restricted ScreenShot2 D-Bus interface.
//!
//! KWin matches the caller's canonical executable path against the `.desktop`
//! file's Exec and requires `X-KDE-DBUS-Restricted-Interfaces` to include
//! org.kde.KWin.ScreenShot2. Without it KWin replies with
//! `org.kde.KWin.ScreenShot2.Error.NoAuthorized`.
//!
//! The entry must stay visible (`NoDisplay=false`) and advertise a default
//! shortcut (`X-KDE-Shortcuts`): KWin's global-shortcut daemon and the
//! Shortcuts KCM discover application `_launch` actions by scanning visible
//! services. A `NoDisplay=true` entry never becomes an active service
//! component, and users end up binding the shortcut to a hand-made copy of
//! the file (e.g. zshot.desktop.desktop) whose Exec points at the copy
//! itself — which silently does nothing when the key is pressed.
//!
//! The same command installs the application icon (`Icon=zshot`) from an
//! embedded 256×256 PNG, so the manual binary-only install flow documented
//! in the README produces a complete desktop integration without needing
//! the separate icon asset files (those are installed by `zig build
//! install` for prefix/system installs).

const std = @import("std");
const builtin = @import("builtin");
const csys = @import("../csys.zig");

pub const Error = error{
    Unsupported,
    NoHome,
    ReadlinkFailed,
    MkdirFailed,
    OpenFailed,
    WriteFailed,
    RenameFailed,
    OutOfMemory,
};

pub const Installed = struct {
    desktop_path: []u8,
    exe_path: []u8,
    icon_path: []u8,
};

/// 256×256 PNG installed to icons/hicolor/256x256/apps/zshot.png. Embedded
/// (64 KiB) rather than shipped as a sidecar so `--setup` stays
/// self-contained; KDE scales it for other sizes. This copy must stay
/// byte-identical to assets/icons/hicolor/256x256/apps/zshot.png (the
/// install set generated from assets/icons/zshot-master.webp); @embedFile
/// cannot reach outside the src/ package root, hence the duplicate.
const icon_png = @embedFile("zshot-icon-256.png");

pub fn install(a: std.mem.Allocator) Error!Installed {
    if (comptime builtin.os.tag != .linux) return Error.Unsupported;

    const exe = csys.readlinkAlloc(a, "/proc/self/exe") catch return Error.ReadlinkFailed;
    errdefer a.free(exe);

    const data_home = csys.getenvStr("XDG_DATA_HOME");
    const home = csys.getenvStr("HOME") orelse return Error.NoHome;

    const base = if (data_home) |d| d else try std.fmt.allocPrint(a, "{s}/.local/share", .{home});
    errdefer if (data_home == null) a.free(base);

    const apps_dir = try std.fmt.allocPrint(a, "{s}/applications", .{base});
    errdefer a.free(apps_dir);
    const apps_dir_z = try a.dupeSentinel(u8, apps_dir, 0);
    defer a.free(apps_dir_z);

    try mkdirsPath(a, apps_dir);

    const icons_dir = try std.fmt.allocPrint(a, "{s}/icons/hicolor/256x256/apps", .{base});
    errdefer a.free(icons_dir);
    try mkdirsPath(a, icons_dir);
    const icon_path = try std.fmt.allocPrint(a, "{s}/zshot.png", .{icons_dir});
    errdefer a.free(icon_path);

    try writeFileAtomic(a, icon_path, icon_png);

    const desktop_path = try std.fmt.allocPrint(a, "{s}/zshot.desktop", .{apps_dir});
    errdefer a.free(desktop_path);
    const desktop_path_z = try a.dupeSentinel(u8, desktop_path, 0);
    defer a.free(desktop_path_z);

    const quoted = std.mem.indexOfScalar(u8, exe, ' ') != null;
    const content = try std.fmt.allocPrint(a,
        \\[Desktop Entry]
        \\Type=Application
        \\Name=zshot
        \\GenericName=Screenshot Tool
        \\Comment=Fast Wayland region screenshot for KDE Plasma
        \\Exec={s}{s}{s}
        \\Icon=zshot
        \\Categories=Graphics;
        \\Terminal=false
        \\NoDisplay=false
        \\StartupNotify=false
        \\X-KDE-Shortcuts=Print
        \\X-KDE-DBUS-Restricted-Interfaces=org.kde.KWin.ScreenShot2;
        \\
    , .{ if (quoted) "\"" else "", exe, if (quoted) "\"" else "" });
    defer a.free(content);

    try writeFileAtomic(a, desktop_path, content);

    // Best-effort cache refreshes so the entry (and icon) are usable now
    // instead of requiring a manual rebuild or re-login: KDE's service
    // cache (for KWin's shortcut registry's active _launch component) and
    // the GTK icon cache. Missing/failing binaries are harmless: kded
    // rebuilds its cache on directory changes and at login, and the icon
    // cache rebuilds likewise.
    const theme_dir = try std.fmt.allocPrint(a, "{s}/icons/hicolor", .{base});
    defer a.free(theme_dir);
    const theme_dir_z = try a.dupeSentinel(u8, theme_dir, 0);
    defer a.free(theme_dir_z);
    const icon_cache_args = [_][*:0]const u8{ "gtk-update-icon-cache", "-f", "-t", theme_dir_z.ptr };
    csys.spawnAndWait(&icon_cache_args);

    const rebuild_args = [_][*:0]const u8{"kbuildsycoca6"};
    csys.spawnAndWait(&rebuild_args);

    return .{ .desktop_path = desktop_path, .exe_path = exe, .icon_path = icon_path };
}

/// Write `contents` to `path` via a sibling temp file + rename, so a
/// concurrent reader never sees a partial file.
fn writeFileAtomic(a: std.mem.Allocator, path: []const u8, contents: []const u8) Error!void {
    const tmp_path = try std.fmt.allocPrint(a, "{s}.tmp", .{path});
    defer a.free(tmp_path);
    const tmp_path_z = try a.dupeSentinel(u8, tmp_path, 0);
    defer a.free(tmp_path_z);
    const path_z = try a.dupeSentinel(u8, path, 0);
    defer a.free(path_z);

    const fd = csys.createFile(tmp_path_z.ptr, 0o644) catch return Error.OpenFailed;
    defer csys.close(fd);
    csys.writeFd(fd, contents) catch {
        csys.unlinkQuiet(tmp_path_z.ptr);
        return Error.WriteFailed;
    };
    csys.rename(tmp_path_z.ptr, path_z.ptr) catch {
        csys.unlinkQuiet(tmp_path_z.ptr);
        return Error.RenameFailed;
    };
}

fn mkdirsPath(a: std.mem.Allocator, path: []const u8) Error!void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try buf.appendSlice(a, path);

    var i: usize = 1;
    while (i <= buf.items.len) : (i += 1) {
        if (i == buf.items.len or buf.items[i] == '/') {
            const part = try a.dupeSentinel(u8, buf.items[0..i], 0);
            defer a.free(part);
            csys.mkdirOne(part.ptr) catch return Error.MkdirFailed;
        }
    }
}
