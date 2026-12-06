//! Post-selection actions: save PNG files and desktop notifications.

const std = @import("std");
const csys = @import("csys.zig");
const log = @import("log.zig");

pub const Error = error{
    NoHome,
    OutOfMemory,
    MkdirFailed,
    OpenFailed,
    WriteFailed,
    RenameFailed,
    NameTooLong,
};

pub fn mkdirs(a: std.mem.Allocator, path: []const u8) Error!void {
    if (path.len == 0) return Error.MkdirFailed;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    buf.appendSlice(a, path) catch return Error.OutOfMemory;

    var i: usize = if (path[0] == '/') 1 else 0;
    while (i <= buf.items.len) : (i += 1) {
        if (i != buf.items.len and buf.items[i] != '/') continue;
        if (i == 0) continue;
        const part = a.dupeSentinel(u8, buf.items[0..i], 0) catch return Error.OutOfMemory;
        defer a.free(part);
        csys.mkdirOne(part.ptr) catch return Error.MkdirFailed;
    }
}

fn expandHome(a: std.mem.Allocator, path: []const u8) Error![]u8 {
    if (std.mem.startsWith(u8, path, "~/")) {
        const home = csys.getenvStr("HOME") orelse return Error.NoHome;
        return std.fmt.allocPrint(a, "{s}/{s}", .{ home, path[2..] }) catch return Error.OutOfMemory;
    }
    return a.dupe(u8, path) catch return Error.OutOfMemory;
}

fn xdgPicturesDir(a: std.mem.Allocator) ?[]u8 {
    const home = csys.getenvStr("HOME") orelse return null;
    const cfg_dir = csys.getenvStr("XDG_CONFIG_HOME");
    const config_path = if (cfg_dir) |d|
        std.fmt.allocPrint(a, "{s}/user-dirs.dirs", .{d}) catch return null
    else
        std.fmt.allocPrint(a, "{s}/.config/user-dirs.dirs", .{home}) catch return null;
    defer a.free(config_path);

    const text = csys.readFileAlloc(a, config_path) catch return null;
    defer a.free(text);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "XDG_PICTURES_DIR=")) continue;
        var value = trimmed["XDG_PICTURES_DIR=".len..];
        value = std.mem.trim(u8, value, "\"");
        if (std.mem.startsWith(u8, value, "$HOME")) {
            return std.fmt.allocPrint(a, "{s}{s}", .{ home, value["$HOME".len..] }) catch null;
        }
        if (value.len > 0 and value[0] == '/') {
            return a.dupe(u8, value) catch null;
        }
        return null;
    }
    return null;
}

/// Default save directory: <Pictures>/Screenshots or ~/Pictures/Screenshots.
pub fn defaultSaveDir(a: std.mem.Allocator) []u8 {
    if (xdgPicturesDir(a)) |pics| {
        defer a.free(pics);
        return std.fmt.allocPrint(a, "{s}/Screenshots", .{pics}) catch fallbackSaveDir(a);
    }
    return fallbackSaveDir(a);
}

fn fallbackSaveDir(a: std.mem.Allocator) []u8 {
    if (csys.getenvStr("HOME")) |home| {
        return std.fmt.allocPrint(a, "{s}/Pictures/Screenshots", .{home}) catch
            a.dupe(u8, "Screenshots") catch "";
    }
    return a.dupe(u8, "Screenshots") catch "";
}

pub fn resolveSaveDir(a: std.mem.Allocator, configured: []const u8) []u8 {
    if (configured.len == 0) return defaultSaveDir(a);
    return expandHome(a, configured) catch defaultSaveDir(a);
}

fn appendNum(a: std.mem.Allocator, out: *std.ArrayList(u8), v: u32, width: usize) !void {
    var buf: [16]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{d}", .{v});
    var pad = if (width > s.len) width - s.len else 0;
    while (pad > 0) : (pad -= 1) try out.append(a, '0');
    try out.appendSlice(a, s);
}

/// Expand the strftime subset we support: %Y %m %d %H %M %S %s %%.
pub fn formatFilename(a: std.mem.Allocator, template: []const u8, now: i64) Error![]u8 {
    const tm = csys.localTime(now);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    var i: usize = 0;
    while (i < template.len) : (i += 1) {
        const c = template[i];
        if (c != '%' or i + 1 >= template.len) {
            out.append(a, c) catch return Error.OutOfMemory;
            continue;
        }
        i += 1;
        const code = template[i];
        switch (code) {
            'Y' => appendNum(a, &out, @intCast(tm.year + 1900), 0) catch return Error.OutOfMemory,
            'm' => appendNum(a, &out, @intCast(tm.mon + 1), 2) catch return Error.OutOfMemory,
            'd' => appendNum(a, &out, @intCast(tm.mday), 2) catch return Error.OutOfMemory,
            'H' => appendNum(a, &out, @intCast(tm.hour), 2) catch return Error.OutOfMemory,
            'M' => appendNum(a, &out, @intCast(tm.min), 2) catch return Error.OutOfMemory,
            'S' => appendNum(a, &out, @intCast(tm.sec), 2) catch return Error.OutOfMemory,
            's' => appendNum(a, &out, @intCast(now), 0) catch return Error.OutOfMemory,
            '%' => out.append(a, '%') catch return Error.OutOfMemory,
            else => {
                out.append(a, '%') catch return Error.OutOfMemory;
                out.append(a, code) catch return Error.OutOfMemory;
            },
        }
    }
    return out.toOwnedSlice(a) catch return Error.OutOfMemory;
}

fn makePathZ(a: std.mem.Allocator, path: []const u8) ![:0]u8 {
    return a.dupeSentinel(u8, path, 0);
}

fn collisionCandidate(a: std.mem.Allocator, dir: []const u8, filename: []const u8, n: usize) ![]u8 {
    if (n == 0) return std.fmt.allocPrint(a, "{s}/{s}", .{ dir, filename });
    // Insert "-N" before the extension.
    const dot = std.mem.lastIndexOfScalar(u8, filename, '.');
    if (dot) |d| {
        return std.fmt.allocPrint(a, "{s}/{s}-{d}{s}", .{ dir, filename[0..d], n, filename[d..] });
    }
    return std.fmt.allocPrint(a, "{s}/{s}-{d}", .{ dir, filename, n });
}

/// Write `png` to `save_dir/filename`, avoiding collisions, atomically.
/// Returns the final path (arena-owned).
pub fn save(
    a: std.mem.Allocator,
    save_dir: []const u8,
    filename: []const u8,
    png: []const u8,
) Error![]u8 {
    try mkdirs(a, save_dir);

    var attempt: usize = 0;
    var final_path: []u8 = undefined;
    while (true) : (attempt += 1) {
        if (attempt > 100) return Error.RenameFailed;
        final_path = collisionCandidate(a, save_dir, filename, attempt) catch return Error.OutOfMemory;
        const z = makePathZ(a, final_path) catch return Error.OutOfMemory;
        defer a.free(z);
        if (!csys.pathExists(z.ptr)) break;
        a.free(final_path);
    }

    const tmp_path = std.fmt.allocPrint(a, "{s}.tmp.{d}", .{ final_path, csys.pid() }) catch return Error.OutOfMemory;
    defer a.free(tmp_path);
    const tmp_z = makePathZ(a, tmp_path) catch return Error.OutOfMemory;
    defer a.free(tmp_z);

    const fd = csys.createFile(tmp_z.ptr, 0o644) catch return Error.OpenFailed;
    defer csys.close(fd);
    csys.writeFd(fd, png) catch {
        csys.unlinkQuiet(tmp_z.ptr);
        return Error.WriteFailed;
    };

    const final_z = makePathZ(a, final_path) catch return Error.OutOfMemory;
    defer a.free(final_z);
    csys.rename(tmp_z.ptr, final_z.ptr) catch {
        csys.unlinkQuiet(tmp_z.ptr);
        return Error.RenameFailed;
    };
    return final_path;
}

pub fn notify(title: []const u8, body: []const u8) void {
    if (title.len >= 500 or body.len >= 1000) return;
    var tbuf: [512]u8 = undefined;
    var bbuf: [1024]u8 = undefined;
    @memcpy(tbuf[0..title.len], title);
    tbuf[title.len] = 0;
    @memcpy(bbuf[0..body.len], body);
    bbuf[body.len] = 0;
    const tz: [*:0]const u8 = @ptrCast(&tbuf);
    const bz: [*:0]const u8 = @ptrCast(&bbuf);
    const args = [_][*:0]const u8{
        "notify-send",
        "-a",
        "zshot",
        "-i",
        "dialog-information",
        tz,
        bz,
    };
    csys.spawnAndWait(&args);
}

test "filename expansion" {
    const a = std.testing.allocator;
    const f = try formatFilename(a, "shot_%s.png", 1700000000);
    defer a.free(f);
    try std.testing.expectEqualStrings("shot_1700000000.png", f);

    const f2 = try formatFilename(a, "100%%_%Y.png", 1700000000);
    defer a.free(f2);
    try std.testing.expect(std.mem.startsWith(u8, f2, "100%_20"));
}

test "home expansion" {
    // Cannot touch the environment portably here; resolveSaveDir falls back.
    const a = std.testing.allocator;
    const d = resolveSaveDir(a, "");
    defer a.free(d);
    try std.testing.expect(d.len > 0);
}
