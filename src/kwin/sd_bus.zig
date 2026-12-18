//! sd-bus (`libsystemd.so.0`) backend, loaded at runtime with dlopen.
//!
//! Fedora KDE always ships libsystemd, and loading it dynamically means zshot
//! can be cross-compiled from macOS without a Fedora sysroot and keeps its only
//! link-time dependency at libc.

const std = @import("std");
const csys = @import("../csys.zig");
const bus = @import("bus.zig");
const log = @import("../log.zig");

const BusError = extern struct {
    name: ?[*:0]const u8 = null,
    message: ?[*:0]const u8 = null,
    need_free: c_int = 0,
    _pad: c_int = 0,
};

const FnOpenUser = *const fn (ret: *?*anyopaque) callconv(.c) c_int;
const FnUnref = *const fn (b: ?*anyopaque) callconv(.c) *anyopaque;
const FnCloseUnref = *const fn (b: ?*anyopaque) callconv(.c) *anyopaque;
const FnNewMethodCall = *const fn (
    b: *anyopaque,
    ret: *?*anyopaque,
    dest: [*:0]const u8,
    path: [*:0]const u8,
    iface: [*:0]const u8,
    member: [*:0]const u8,
) callconv(.c) c_int;
const FnMessageUnref = *const fn (m: ?*anyopaque) callconv(.c) *anyopaque;
const FnOpenContainer = *const fn (m: *anyopaque, t: c_char, contents: [*:0]const u8) callconv(.c) c_int;
const FnCloseContainer = *const fn (m: *anyopaque) callconv(.c) c_int;
const FnAppendBasic = *const fn (m: *anyopaque, t: c_char, p: ?*const anyopaque) callconv(.c) c_int;
const FnCall = *const fn (
    b: *anyopaque,
    m: *anyopaque,
    usec: u64,
    err: ?*BusError,
    reply: *?*anyopaque,
) callconv(.c) c_int;
const FnEnterContainer = *const fn (m: *anyopaque, t: c_char, contents: ?[*:0]const u8) callconv(.c) c_int;
const FnExitContainer = *const fn (m: *anyopaque) callconv(.c) c_int;
const FnAtEnd = *const fn (m: *anyopaque, complete: c_int) callconv(.c) c_int;
const FnPeekType = *const fn (m: *anyopaque, t: *c_char, contents: *?[*:0]const u8) callconv(.c) c_int;
const FnReadBasic = *const fn (m: *anyopaque, t: c_char, p: ?*anyopaque) callconv(.c) c_int;
const FnErrorFree = *const fn (err: *BusError) callconv(.c) void;
const FnGetSignature = *const fn (m: *anyopaque, complete: c_int) callconv(.c) ?[*:0]const u8;

pub const SdBus = struct {
    lib: std.DynLib,
    connection: *anyopaque,

    open_user: FnOpenUser,
    unref: FnUnref,
    close_unref: FnCloseUnref,
    new_method_call: FnNewMethodCall,
    message_unref: FnMessageUnref,
    open_container: FnOpenContainer,
    close_container: FnCloseContainer,
    append_basic: FnAppendBasic,
    call: FnCall,
    enter_container: FnEnterContainer,
    exit_container: FnExitContainer,
    at_end: FnAtEnd,
    peek_type: FnPeekType,
    read_basic: FnReadBasic,
    error_free: FnErrorFree,
    get_signature: FnGetSignature,

    pub fn open() bus.Error!SdBus {
        var lib = std.DynLib.open("libsystemd.so.0") catch return bus.Error.LibraryMissing;
        errdefer lib.close();

        var self = SdBus{
            .lib = lib,
            .connection = undefined,
            .open_user = try lookup(FnOpenUser, &lib, "sd_bus_open_user"),
            .unref = try lookup(FnUnref, &lib, "sd_bus_unref"),
            .close_unref = try lookup(FnCloseUnref, &lib, "sd_bus_flush_close_unref"),
            .new_method_call = try lookup(FnNewMethodCall, &lib, "sd_bus_message_new_method_call"),
            .message_unref = try lookup(FnMessageUnref, &lib, "sd_bus_message_unref"),
            .open_container = try lookup(FnOpenContainer, &lib, "sd_bus_message_open_container"),
            .close_container = try lookup(FnCloseContainer, &lib, "sd_bus_message_close_container"),
            .append_basic = try lookup(FnAppendBasic, &lib, "sd_bus_message_append_basic"),
            .call = try lookup(FnCall, &lib, "sd_bus_call"),
            .enter_container = try lookup(FnEnterContainer, &lib, "sd_bus_message_enter_container"),
            .exit_container = try lookup(FnExitContainer, &lib, "sd_bus_message_exit_container"),
            .at_end = try lookup(FnAtEnd, &lib, "sd_bus_message_at_end"),
            .peek_type = try lookup(FnPeekType, &lib, "sd_bus_message_peek_type"),
            .read_basic = try lookup(FnReadBasic, &lib, "sd_bus_message_read_basic"),
            .error_free = try lookup(FnErrorFree, &lib, "sd_bus_error_free"),
            .get_signature = try lookup(FnGetSignature, &lib, "sd_bus_message_get_signature"),
        };

        var conn: ?*anyopaque = null;
        if (self.open_user(&conn) < 0 or conn == null) return bus.Error.ConnectFailed;
        self.connection = conn.?;
        return self;
    }

    pub fn close(self: *SdBus) void {
        _ = self.close_unref(self.connection);
        self.lib.close();
    }

    /// Probe ownership without activating services or requesting a screenshot.
    pub fn hasKWin(self: *SdBus) bool {
        return self.hasOwner("org.kde.KWin.ScreenShot2") or self.hasOwner("org.kde.KWin");
    }

    fn hasOwner(self: *SdBus, name: [*:0]const u8) bool {
        var message: ?*anyopaque = null;
        if (self.new_method_call(self.connection, &message, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner") < 0) return false;
        defer _ = self.message_unref(message);
        if (self.append_basic(message.?, 's', @ptrCast(name)) < 0) return false;
        var reply: ?*anyopaque = null;
        if (self.call(self.connection, message.?, 1_000_000, null, &reply) < 0) return false;
        defer _ = self.message_unref(reply);
        var present: c_int = 0;
        return self.read_basic(reply.?, 'b', &present) > 0 and present != 0;
    }

    pub fn backend(self: *SdBus) bus.Backend {
        return .{
            .ctx = @ptrCast(self),
            .vtable = &.{
                .captureScreen = captureScreenImpl,
                .captureActiveScreen = captureActiveScreenImpl,
                .deinit = deinitImpl,
            },
        };
    }

    fn lookup(comptime T: type, lib: *std.DynLib, name: [:0]const u8) bus.Error!T {
        return lib.lookup(T, name) orelse bus.Error.LibraryMissing;
    }

    fn deinitImpl(ctx: *anyopaque) void {
        const self: *SdBus = @ptrCast(@alignCast(ctx));
        self.close();
    }

    fn captureScreenImpl(
        ctx: *anyopaque,
        name: []const u8,
        write_fd: csys.fd_t,
        opts: bus.Options,
    ) bus.Error!bus.Reply {
        const self: *SdBus = @ptrCast(@alignCast(ctx));
        return self.doCapture(name, write_fd, opts);
    }

    fn captureActiveScreenImpl(
        ctx: *anyopaque,
        write_fd: csys.fd_t,
        opts: bus.Options,
    ) bus.Error!bus.Reply {
        const self: *SdBus = @ptrCast(@alignCast(ctx));
        return self.doCapture(null, write_fd, opts);
    }

    fn check(rc: c_int, comptime what: []const u8) bus.Error!void {
        if (rc >= 0) return;
        log.err("sd-bus: {s} failed (rc={d}, errno={d})", .{ what, rc, -rc });
        return bus.Error.CallFailed;
    }

    fn doCapture(
        self: *SdBus,
        name: ?[]const u8,
        write_fd: csys.fd_t,
        opts: bus.Options,
    ) bus.Error!bus.Reply {
        const member: [:0]const u8 = if (name != null) "CaptureScreen" else "CaptureActiveScreen";

        // KWin's screenshot plugin registers its own bus name, but the object
        // lives on KWin's connection, so org.kde.KWin also reaches it.
        const destinations = [_][:0]const u8{ "org.kde.KWin.ScreenShot2", "org.kde.KWin" };
        var last: bus.Error = bus.Error.CallFailed;
        for (destinations, 0..) |destination, i| {
            if (log.verbose) log.debug("ScreenShot2: {s} -> {s}", .{ destination, member });
            const reply = self.callOnce(destination, member, name, write_fd, opts) catch |e| {
                last = e;
                const retry = e == bus.Error.CallFailed or e == bus.Error.UnexpectedReply;
                if (retry and i + 1 < destinations.len) {
                    log.warn("D-Bus call to {s} failed ({s}); retrying via {s}", .{
                        destination, @errorName(e), destinations[i + 1],
                    });
                    continue;
                }
                return e;
            };
            return reply;
        }
        return last;
    }

    fn callOnce(
        self: *SdBus,
        destination: [:0]const u8,
        member: [:0]const u8,
        name: ?[]const u8,
        write_fd: csys.fd_t,
        opts: bus.Options,
    ) bus.Error!bus.Reply {
        var message: ?*anyopaque = null;
        try check(self.new_method_call(
            self.connection,
            &message,
            destination,
            "/org/kde/KWin/ScreenShot2",
            "org.kde.KWin.ScreenShot2",
            member,
        ), "new_method_call");
        defer _ = self.message_unref(message);
        const m = message.?;

        if (name) |screen_name| {
            if (screen_name.len == 0 or screen_name.len > 127) return bus.Error.InvalidScreen;
            var buf: [128:0]u8 = undefined;
            @memcpy(buf[0..screen_name.len], screen_name);
            buf[screen_name.len] = 0;
            const p: [*:0]const u8 = @ptrCast(&buf);
            // For 's', sd-bus expects the char* itself (not a pointer to it).
            try check(self.append_basic(m, 's', @ptrCast(p)), "append screen name");
        }

        // a{sv} options
        try check(self.open_container(m, 'a', "{sv}"), "open options array");
        try self.appendBoolOption(m, "native-resolution", opts.native_resolution);
        try self.appendBoolOption(m, "include-cursor", opts.include_cursor);
        try check(self.close_container(m), "close options array");

        // h: pipe write end (out-of-band via SCM_RIGHTS)
        var fd: c_int = write_fd;
        try check(self.append_basic(m, 'h', @ptrCast(&fd)), "append pipe fd");

        var err: BusError = .{};
        var reply: ?*anyopaque = null;
        const rc = self.call(self.connection, m, 5_000_000, &err, &reply);
        defer self.error_free(&err);
        if (rc < 0) {
            const err_name = if (err.name) |n| std.mem.span(n) else "(no name)";
            const err_msg = if (err.message) |n| std.mem.span(n) else "(no message)";
            log.err("ScreenShot2 {s} call failed: rc={d} errno={d} name={s} message={s}", .{
                member, rc, -rc, err_name, err_msg,
            });
            return mapError(&err);
        }
        defer _ = self.message_unref(reply);

        var result: bus.Reply = .{};
        try self.parseReply(reply.?, &result);
        if (result.width == 0 or result.height == 0 or result.stride == 0) {
            log.err("ScreenShot2 returned empty metadata (width={d} height={d} stride={d})", .{
                result.width, result.height, result.stride,
            });
            return bus.Error.UnexpectedReply;
        }
        if (result.scale <= 0) result.scale = 1.0;
        return result;
    }

    fn appendBoolOption(self: *SdBus, m: *anyopaque, comptime key: [:0]const u8, value: bool) !void {
        const k: [*:0]const u8 = key;
        var v: c_int = if (value) 1 else 0;
        try check(self.open_container(m, 'e', "sv"), "open dict entry");
        // For 's', sd-bus expects the char* itself (not a pointer to it).
        try check(self.append_basic(m, 's', @ptrCast(k)), "append option key");
        try check(self.open_container(m, 'v', "b"), "open variant");
        try check(self.append_basic(m, 'b', @ptrCast(&v)), "append option bool");
        try check(self.close_container(m), "close variant");
        try check(self.close_container(m), "close dict entry");
    }

    fn parseReply(self: *SdBus, m: *anyopaque, out: *bus.Reply) bus.Error!void {
        const full_sig = if (self.get_signature(m, 1)) |p| std.mem.span(p) else "";
        log.debug("ScreenShot2 reply signature: '{s}'", .{full_sig});

        const array_rc = self.enter_container(m, 'a', "{sv}");
        if (array_rc < 0) {
            log.err("enter reply array failed (rc={d}, signature='{s}')", .{ array_rc, full_sig });
            return bus.Error.UnexpectedReply;
        }
        if (array_rc == 0) {
            log.err("reply contains an empty array (signature='{s}')", .{full_sig});
            return bus.Error.UnexpectedReply;
        }
        defer _ = self.exit_container(m);
        if (log.verbose) {
            const cur = if (self.get_signature(m, 0)) |p| std.mem.span(p) else "";
            log.debug("reply array entered; current signature '{s}'", .{cur});
        }

        var entries: usize = 0;
        while (true) {
            const at_end = self.at_end(m, 0);
            if (at_end < 0) return bus.Error.UnexpectedReply;
            if (at_end > 0) break;

            if (log.verbose) {
                var pt: c_char = 0;
                var pc: ?[*:0]const u8 = null;
                const peek_rc = self.peek_type(m, &pt, &pc);
                const cur = if (self.get_signature(m, 0)) |p| std.mem.span(p) else "";
                log.debug("before dict entry: peek_rc={d} type='{c}' contents='{s}' sig='{s}' at_end={d}", .{
                    peek_rc,
                    if (peek_rc > 0) @as(u8, @bitCast(pt)) else '?',
                    if (pc) |p| std.mem.span(p) else "",
                    cur,
                    at_end,
                });
            }
            const entry_rc = self.enter_container(m, 'e', "sv");
            if (entry_rc < 0) {
                const cur_sig = if (self.get_signature(m, 0)) |p| std.mem.span(p) else "";
                log.err("enter reply dict entry failed (rc={d}, entries={d}, current signature='{s}')", .{
                    entry_rc, entries, cur_sig,
                });
                return bus.Error.UnexpectedReply;
            }
            if (entry_rc == 0) break;

            var key: ?[*:0]const u8 = null;
            try check(self.read_basic(m, 's', @ptrCast(&key)), "read reply key");
            const key_name = if (key) |k| std.mem.span(k) else "";
            if (log.verbose) log.debug("reply entry '{s}'", .{key_name});

            // For the dict entry's value, peek_type reports type 'v'
            // (variant); the contained signature is in `contents`.
            var vtype: c_char = 0;
            var contents: ?[*:0]const u8 = null;
            const peek = self.peek_type(m, &vtype, &contents);
            if (peek <= 0 or vtype != 'v') {
                log.err("reply entry '{s}': expected variant, got type '{c}'", .{
                    key_name, if (peek > 0) @as(u8, @bitCast(vtype)) else '?',
                });
                return bus.Error.UnexpectedReply;
            }
            const contents_sig = if (contents) |p| std.mem.span(p) else "";
            if (contents_sig.len == 0) return bus.Error.UnexpectedReply;
            const value_type = contents_sig[0];

            try check(self.enter_container(m, 'v', contents), "enter reply variant");

            if (value_type == 'u') {
                var v: u32 = 0;
                try check(self.read_basic(m, 'u', @ptrCast(&v)), "read reply uint");
                if (std.mem.eql(u8, key_name, "width")) out.width = v;
                if (std.mem.eql(u8, key_name, "height")) out.height = v;
                if (std.mem.eql(u8, key_name, "stride")) out.stride = v;
                if (std.mem.eql(u8, key_name, "format")) out.format = v;
            } else if (value_type == 'd') {
                var v: f64 = 0;
                try check(self.read_basic(m, 'd', @ptrCast(&v)), "read reply double");
                if (std.mem.eql(u8, key_name, "scale")) out.scale = v;
            } else if (value_type == 's') {
                var v: ?[*:0]const u8 = null;
                try check(self.read_basic(m, 's', @ptrCast(&v)), "read reply string");
                if (std.mem.eql(u8, key_name, "screen")) {
                    if (v) |sv| out.setScreen(std.mem.span(sv));
                }
            } else if (value_type == 'b') {
                var v: c_int = 0;
                try check(self.read_basic(m, 'b', @ptrCast(&v)), "read reply bool");
            } else if (log.verbose) {
                log.debug("ignoring reply entry '{s}' of type '{s}'", .{ key_name, contents_sig });
            }

            const ex_variant = self.exit_container(m);
            const ex_entry = self.exit_container(m);
            if (ex_variant < 0 or ex_entry < 0) {
                log.err("reply entry '{s}': exit variant={d} entry={d} (type '{s}')", .{
                    key_name, ex_variant, ex_entry, contents_sig,
                });
                return bus.Error.UnexpectedReply;
            }
            entries += 1;
        }
        if (entries == 0) log.err("reply dict had no entries", .{});
    }

    fn mapError(err: *const BusError) bus.Error {
        const name = if (err.name) |n| std.mem.span(n) else "";
        if (std.mem.endsWith(u8, name, ".NoAuthorized") or
            std.mem.indexOf(u8, name, "NoAuthorized") != null)
        {
            return bus.Error.NotAuthorized;
        }
        if (std.mem.indexOf(u8, name, "InvalidScreen") != null) return bus.Error.InvalidScreen;
        if (std.mem.indexOf(u8, name, "Cancelled") != null) return bus.Error.Cancelled;
        return bus.Error.CallFailed;
    }
};
