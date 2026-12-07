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
};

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
        \\Icon=accessories-screenshot
        \\Categories=Graphics;
        \\Terminal=false
        \\NoDisplay=false
        \\StartupNotify=false
        \\X-KDE-Shortcuts=Print
        \\X-KDE-DBUS-Restricted-Interfaces=org.kde.KWin.ScreenShot2;
        \\
    , .{ if (quoted) "\"" else "", exe, if (quoted) "\"" else "" });
    defer a.free(content);

    const tmp_path = try std.fmt.allocPrint(a, "{s}.tmp", .{desktop_path});
    defer a.free(tmp_path);
    const tmp_path_z = try a.dupeSentinel(u8, tmp_path, 0);
    defer a.free(tmp_path_z);

    const fd = csys.createFile(tmp_path_z.ptr, 0o644) catch return Error.OpenFailed;
    defer csys.close(fd);
    csys.writeFd(fd, content) catch {
        csys.unlinkQuiet(tmp_path_z.ptr);
        return Error.WriteFailed;
    };
    csys.rename(tmp_path_z.ptr, desktop_path_z.ptr) catch {
        csys.unlinkQuiet(tmp_path_z.ptr);
        return Error.RenameFailed;
    };

    // Best-effort: refresh KDE's service cache so KWin's shortcut registry
    // picks the entry up now (and creates an active _launch component when
    // a shortcut is assigned), instead of requiring a manual
    // `kbuildsycoca6` or re-login. Missing/failing binary is harmless:
    // kded rebuilds the cache on directory changes and at login.
    const rebuild_args = [_][*:0]const u8{"kbuildsycoca6"};
    csys.spawnAndWait(&rebuild_args);

    return .{ .desktop_path = desktop_path, .exe_path = exe };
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
