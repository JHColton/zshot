//! Wayland wire protocol implementation (client side).
//!
//! Implements the framing/marshalling described by the Wayland protocol:
//! `[object_id u32][opcode u16][size u16][args...]`, with strings/arrays padded
//! to 4 bytes and file descriptors passed out-of-band via SCM_RIGHTS.
//!
//! The protocol interface metadata is generated from the vendored XML files
//! by tools/protogen and imported as the `protocol` module.

const std = @import("std");
const builtin = @import("builtin");
const csys = @import("../csys.zig");
const log = @import("../log.zig");
const protocol = @import("protocol");

comptime {
    // Wayland uses the host byte order; all supported targets are little endian.
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

pub const Value = union(enum) {
    int: i32,
    uint: u32,
    fixed: i32,
    string: ?[]const u8,
    object: ?u32,
    new_id: u32,
    array: []const u8,
    fd: csys.fd_t,

    /// Safe accessors: never panic on a mismatched tag (protocol errors should
    /// be handled, not crash the client).
    pub fn asUint(self: Value) ?u32 {
        return switch (self) {
            .uint => |v| v,
            .int => |v| std.math.cast(u32, v),
            else => null,
        };
    }

    pub fn asInt(self: Value) ?i32 {
        return switch (self) {
            .int => |v| v,
            .uint => |v| std.math.cast(i32, v),
            else => null,
        };
    }

    pub fn asFixed(self: Value) ?i32 {
        return switch (self) {
            .fixed => |v| v,
            .int => |v| v,
            else => null,
        };
    }

    pub fn asObject(self: Value) ?u32 {
        return switch (self) {
            .object => |v| v,
            else => null,
        };
    }

    pub fn asString(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |v| v,
            else => null,
        };
    }

    pub fn asFd(self: Value) ?csys.fd_t {
        return switch (self) {
            .fd => |v| v,
            else => null,
        };
    }
};

pub const Error = error{
    OutOfMemory,
    ConnClosed,
    Io,
    Protocol,
    UnknownObject,
    InvalidMessage,
    InvalidArgCount,
    InvalidArgKind,
    Unsupported,
    DuplicateObject,
};

pub const Proxy = struct {
    id: u32,
    iface: *const protocol.Interface,
    data: ?*anyopaque = null,
};

pub const EventFn = *const fn (
    ctx: ?*anyopaque,
    proxy: Proxy,
    opcode: u16,
    args: []const Value,
) void;

pub const Transport = struct {
    ctx: *anyopaque,
    writeFn: *const fn (ctx: *anyopaque, data: []const u8, fds: []const csys.fd_t) Error!void,
    readFn: *const fn (
        ctx: *anyopaque,
        buf: []u8,
        fds_out: *std.ArrayList(csys.fd_t),
        a: std.mem.Allocator,
    ) Error!usize,
    waitFn: *const fn (ctx: *anyopaque, timeout_ms: i32) Error!bool,
    fdFn: *const fn (ctx: *anyopaque) ?csys.fd_t,
};

/// Transport backed by a connected Unix stream socket (the Wayland socket).
pub const UnixTransport = struct {
    fd: csys.fd_t,

    /// Connect to the Wayland socket. Tries `display` first, then scans
    /// wayland-0..wayland-9 in the runtime directory (covers a missing or stale
    /// WAYLAND_DISPLAY, e.g. terminals started outside the session).
    pub fn init(display: ?[]const u8, runtime_dir: ?[]const u8) !UnixTransport {
        var last_err: anyerror = error.WaylandUnavailable;

        if (display) |name| {
            if (name.len > 0) {
                if (tryName(name, runtime_dir)) |t| {
                    return t;
                } else |e| {
                    last_err = e;
                }
            }
        }
        if (runtime_dir != null) {
            var i: u32 = 0;
            while (i < 10) : (i += 1) {
                var name_buf: [24]u8 = undefined;
                const name = std.fmt.bufPrint(&name_buf, "wayland-{d}", .{i}) catch continue;
                if (display) |d| {
                    if (std.mem.eql(u8, d, name)) continue;
                }
                if (tryName(name, runtime_dir)) |t| {
                    return t;
                } else |e| {
                    last_err = e;
                }
            }
        }
        return last_err;
    }

    fn tryName(name: []const u8, runtime_dir: ?[]const u8) !UnixTransport {
        var path_buf: [110]u8 = undefined;
        var abstract = false;
        var path: []const u8 = undefined;

        if (name[0] == '/') {
            path = name;
        } else if (name[0] == '@') {
            abstract = true;
            path = name[1..];
        } else {
            const dir = runtime_dir orelse return error.NoRuntimeDir;
            path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, name }) catch return error.PathTooLong;
        }

        const fd = try csys.connectUnix(path, abstract);
        return .{ .fd = fd };
    }

    pub fn close(self: *UnixTransport) void {
        csys.close(self.fd);
        self.fd = -1;
    }

    fn writeImpl(ctx: *anyopaque, data: []const u8, fds: []const csys.fd_t) Error!void {
        const self: *UnixTransport = @ptrCast(@alignCast(ctx));
        csys.sendAll(self.fd, data, fds) catch |e| return switch (e) {
            error.Closed => Error.ConnClosed,
            else => Error.Io,
        };
    }

    fn readImpl(
        ctx: *anyopaque,
        buf: []u8,
        fds_out: *std.ArrayList(csys.fd_t),
        a: std.mem.Allocator,
    ) Error!usize {
        const self: *UnixTransport = @ptrCast(@alignCast(ctx));
        const n = csys.recvSome(self.fd, buf, fds_out, a) catch |e| return switch (e) {
            error.Closed => 0,
            else => Error.Io,
        };
        return n;
    }

    fn waitImpl(ctx: *anyopaque, timeout_ms: i32) Error!bool {
        const self: *UnixTransport = @ptrCast(@alignCast(ctx));
        return csys.waitReadable(self.fd, timeout_ms) catch |e| switch (e) {
            error.Closed => Error.ConnClosed,
            else => Error.Io,
        };
    }

    fn fdImpl(ctx: *anyopaque) ?csys.fd_t {
        const self: *UnixTransport = @ptrCast(@alignCast(ctx));
        return self.fd;
    }

    pub fn transport(self: *UnixTransport) Transport {
        return .{
            .ctx = @ptrCast(self),
            .writeFn = writeImpl,
            .readFn = readImpl,
            .waitFn = waitImpl,
            .fdFn = fdImpl,
        };
    }
};

fn appendU16(list: *std.ArrayList(u8), a: std.mem.Allocator, v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try list.appendSlice(a, &b);
}

fn appendU32(list: *std.ArrayList(u8), a: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try list.appendSlice(a, &b);
}

fn readU16(s: []const u8) u16 {
    return std.mem.readInt(u16, s[0..2], .little);
}

fn readU32(s: []const u8) u32 {
    return std.mem.readInt(u32, s[0..4], .little);
}

fn pad4(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

fn kindMatches(kind: protocol.ArgKind, v: Value) bool {
    return switch (kind) {
        .int => v == .int,
        .uint => v == .uint,
        .fixed => v == .fixed,
        .string => v == .string,
        .object => v == .object,
        .new_id => v == .new_id,
        .array => v == .array,
        .fd => v == .fd,
    };
}

/// Encode one message (header + args) into `out`, appending any fd arguments
/// to `fds`. Used for requests and by the test suite to fabricate events.
pub fn encodeMessage(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    fds: *std.ArrayList(csys.fd_t),
    object_id: u32,
    opcode: u16,
    params: []const protocol.Arg,
    args: []const Value,
) !void {
    if (params.len != args.len) return Error.InvalidArgCount;

    const start = out.items.len;
    try appendU32(out, a, object_id);
    // The second header word is (size << 16) | opcode: the opcode comes first
    // in little-endian byte order, then the size.
    try appendU16(out, a, opcode);
    try appendU16(out, a, 0); // size placeholder

    for (params, args, 0..) |p, v, i| {
        if (!kindMatches(p.kind, v)) {
            log.err("wire: request {d} arg {d}: expected {s}, got {s}", .{
                opcode, i, @tagName(p.kind), @tagName(v),
            });
            return Error.InvalidArgKind;
        }
        switch (v) {
            .int => |x| try appendU32(out, a, @bitCast(x)),
            .uint => |x| try appendU32(out, a, x),
            .fixed => |x| try appendU32(out, a, @bitCast(x)),
            .object => |x| try appendU32(out, a, x orelse 0),
            .new_id => |x| {
                if (x == 0) return Error.InvalidArgKind;
                try appendU32(out, a, x);
            },
            .string => |x| {
                if (x == null) {
                    try appendU32(out, a, 0);
                } else {
                    // Wayland string length includes the terminating NUL.
                    try appendU32(out, a, @intCast(x.?.len + 1));
                    try out.appendSlice(a, x.?);
                    try out.append(a, 0);
                    while ((out.items.len - start) % 4 != 0) try out.append(a, 0);
                }
            },
            .array => |x| {
                try appendU32(out, a, @intCast(x.len));
                try out.appendSlice(a, x);
                while ((out.items.len - start) % 4 != 0) try out.append(a, 0);
            },
            .fd => |x| {
                // File descriptors are not part of the message payload; they
                // are passed out-of-band via SCM_RIGHTS and consumed in order.
                try fds.append(a, x);
            },
        }
    }

    const size = out.items.len - start;
    if (size > std.math.maxInt(u16)) return Error.InvalidMessage;
    std.mem.writeInt(u16, out.items[start + 6 ..][0..2], @intCast(size), .little);
}

pub const Connection = struct {
    a: std.mem.Allocator,
    transport: Transport,
    proxies: std.ArrayList(Proxy) = .empty,
    next_id: u32 = 2,
    out: std.ArrayList(u8) = .empty,
    out_fds: std.ArrayList(csys.fd_t) = .empty,
    in_buf: [65536]u8 = undefined,
    in_start: usize = 0,
    in_end: usize = 0,
    fds: std.ArrayList(csys.fd_t) = .empty,
    fd_pos: usize = 0,
    event_ctx: ?*anyopaque = null,
    event_fn: EventFn,
    rt_id: u32 = 0,
    rt_done: bool = false,
    protocol_code: u32 = 0,
    protocol_msg_buf: [256]u8 = undefined,
    protocol_msg_len: usize = 0,
    closed: bool = false,

    pub fn init(
        a: std.mem.Allocator,
        transport: Transport,
        event_ctx: ?*anyopaque,
        event_fn: EventFn,
    ) !Connection {
        var self = Connection{
            .a = a,
            .transport = transport,
            .event_ctx = event_ctx,
            .event_fn = event_fn,
        };
        // The display object always has id 1.
        try self.proxies.append(a, .{ .id = 1, .iface = &protocol.wl_display.iface });
        return self;
    }

    pub fn deinit(self: *Connection) void {
        for (self.fds.items[self.fd_pos..]) |fd| csys.close(fd);
        self.fds.deinit(self.a);
        self.out.deinit(self.a);
        self.out_fds.deinit(self.a);
        self.proxies.deinit(self.a);
    }

    pub fn allocateId(self: *Connection) !u32 {
        const id = self.next_id;
        if (id >= 0xff00_0000) return Error.Unsupported;
        self.next_id += 1;
        return id;
    }

    pub fn register(self: *Connection, id: u32, iface: *const protocol.Interface, data: ?*anyopaque) !void {
        for (self.proxies.items) |p| {
            if (p.id == id) return Error.DuplicateObject;
        }
        try self.proxies.append(self.a, .{ .id = id, .iface = iface, .data = data });
    }

    pub fn findProxy(self: *Connection, id: u32) ?*Proxy {
        for (self.proxies.items) |*p| {
            if (p.id == id) return p;
        }
        return null;
    }

    pub fn request(
        self: *Connection,
        proxy_id: u32,
        iface: *const protocol.Interface,
        opcode: u16,
        args: []const Value,
    ) !void {
        if (opcode >= iface.requests.len) return Error.InvalidMessage;
        if (self.findProxy(proxy_id) == null) return Error.UnknownObject;
        const msg = &iface.requests[opcode];
        try encodeMessage(self.a, &self.out, &self.out_fds, proxy_id, opcode, msg.args, args);
    }

    pub fn destroyProxy(self: *Connection, id: u32) void {
        for (self.proxies.items, 0..) |p, i| {
            if (p.id == id) {
                _ = self.proxies.swapRemove(i);
                return;
            }
        }
    }

    pub fn flush(self: *Connection) !void {
        if (self.out.items.len == 0) return;
        try self.transport.writeFn(self.transport.ctx, self.out.items, self.out_fds.items);
        self.out.clearRetainingCapacity();
        self.out_fds.clearRetainingCapacity();
    }

    pub fn displayRequest(self: *Connection, opcode: u16, args: []const Value) !void {
        try self.request(1, &protocol.wl_display.iface, opcode, args);
    }

    pub fn getRegistry(self: *Connection) !u32 {
        const id = try self.allocateId();
        try self.register(id, &protocol.wl_registry.iface, null);
        try self.displayRequest(protocol.wl_display.Request.get_registry, &.{.{ .new_id = id }});
        return id;
    }

    pub fn bind(
        self: *Connection,
        registry_id: u32,
        name: u32,
        iface: *const protocol.Interface,
        version: u32,
    ) !u32 {
        const id = try self.allocateId();
        try self.register(id, iface, null);
        try self.request(registry_id, &protocol.wl_registry.iface, protocol.wl_registry.Request.bind, &.{
            .{ .uint = name },
            .{ .string = iface.name },
            .{ .uint = version },
            .{ .new_id = id },
        });
        return id;
    }

    pub fn roundtrip(self: *Connection) !void {
        self.rt_done = false;
        const id = try self.allocateId();
        self.rt_id = id;
        try self.register(id, &protocol.wl_callback.iface, null);
        try self.displayRequest(protocol.wl_display.Request.sync, &.{.{ .new_id = id }});
        try self.flush();
        while (!self.rt_done) {
            _ = try self.pumpOnce(-1);
        }
        // wl_callback is single-use and destroyed by the server after done.
        self.destroyProxy(id);
    }

    fn readMore(self: *Connection) !void {
        if (self.in_start == self.in_end) {
            self.in_start = 0;
            self.in_end = 0;
        } else if (self.in_end == self.in_buf.len) {
            const len = self.in_end - self.in_start;
            std.mem.copyForwards(u8, self.in_buf[0..len], self.in_buf[self.in_start..self.in_end]);
            self.in_start = 0;
            self.in_end = len;
        }
        if (self.in_end == self.in_buf.len) return Error.InvalidMessage;

        const n = try self.transport.readFn(
            self.transport.ctx,
            self.in_buf[self.in_end..],
            &self.fds,
            self.a,
        );
        if (n == 0) {
            self.closed = true;
            return Error.ConnClosed;
        }
        self.in_end += n;
    }

    pub fn pumpOnce(self: *Connection, timeout_ms: i32) !bool {
        try self.flush();
        const readable = try self.transport.waitFn(self.transport.ctx, timeout_ms);
        if (!readable) return false;
        try self.readMore();
        try self.parseAvailable();
        return true;
    }

    fn nextFd(self: *Connection) !csys.fd_t {
        if (self.fd_pos >= self.fds.items.len) return Error.InvalidMessage;
        const fd = self.fds.items[self.fd_pos];
        self.fd_pos += 1;
        if (self.fd_pos == self.fds.items.len) {
            self.fds.clearRetainingCapacity();
            self.fd_pos = 0;
        }
        return fd;
    }

    fn decodeArgs(
        self: *Connection,
        payload: []const u8,
        msg: *const protocol.Message,
        values: *[16]Value,
    ) !usize {
        var off: usize = 0;
        for (msg.args, 0..) |arg, i| {
            if (i >= values.len) return Error.InvalidMessage;
            switch (arg.kind) {
                .int => {
                    if (off + 4 > payload.len) return Error.InvalidMessage;
                    values[i] = .{ .int = @bitCast(readU32(payload[off..])) };
                    off += 4;
                },
                .uint, .object => {
                    if (off + 4 > payload.len) return Error.InvalidMessage;
                    const raw = readU32(payload[off..]);
                    off += 4;
                    if (arg.kind == .uint) {
                        values[i] = .{ .uint = raw };
                    } else {
                        values[i] = .{ .object = if (raw == 0) null else raw };
                    }
                },
                .new_id => {
                    if (off + 4 > payload.len) return Error.InvalidMessage;
                    const raw = readU32(payload[off..]);
                    off += 4;
                    const iface_name = arg.iface orelse return Error.InvalidMessage;
                    const iface = protocol.find(iface_name) orelse return Error.InvalidMessage;
                    try self.register(raw, iface, null);
                    values[i] = .{ .new_id = raw };
                },
                .fixed => {
                    if (off + 4 > payload.len) return Error.InvalidMessage;
                    values[i] = .{ .fixed = @bitCast(readU32(payload[off..])) };
                    off += 4;
                },
                .string => {
                    if (off + 4 > payload.len) return Error.InvalidMessage;
                    const len: usize = readU32(payload[off..]);
                    off += 4;
                    if (len == 0) {
                        values[i] = .{ .string = null };
                    } else {
                        // `len` includes the terminating NUL byte; the padded
                        // size is round_up(len, 4) (libwayland div_roundup).
                        if (off + len > payload.len) return Error.InvalidMessage;
                        if (payload[off + len - 1] != 0) return Error.InvalidMessage;
                        values[i] = .{ .string = payload[off .. off + len - 1] };
                        off += pad4(len);
                    }
                },
                .array => {
                    if (off + 4 > payload.len) return Error.InvalidMessage;
                    const len: usize = readU32(payload[off..]);
                    off += 4;
                    if (off + len > payload.len) return Error.InvalidMessage;
                    values[i] = .{ .array = payload[off .. off + len] };
                    off += pad4(len);
                },
                .fd => {
                    // No payload word: the fd comes from the SCM_RIGHTS queue.
                    values[i] = .{ .fd = try self.nextFd() };
                },
            }
        }
        return msg.args.len;
    }

    fn handleMessage(self: *Connection, raw: []const u8) !void {
        if (raw.len < 8) return Error.InvalidMessage;
        const object_id = readU32(raw[0..]);
        const opcode = readU16(raw[4..]);
        const payload = raw[8..];

        const proxy = self.findProxy(object_id) orelse return Error.UnknownObject;

        // wl_display.error is fatal and must be surfaced.
        if (proxy.id == 1 and proxy.iface == &protocol.wl_display.iface and
            opcode == protocol.wl_display.Event.error_)
        {
            var values: [16]Value = undefined;
            const n = try self.decodeArgs(payload, &protocol.wl_display.events[opcode], &values);
            if (n >= 3 and values[1] == .uint and values[2] == .string) {
                self.protocol_code = values[1].uint;
                const s = values[2].string orelse "";
                const len = @min(s.len, self.protocol_msg_buf.len - 1);
                @memcpy(self.protocol_msg_buf[0..len], s[0..len]);
                self.protocol_msg_len = len;
            }
            self.closed = true;
            return Error.Protocol;
        }

        // Internal bookkeeping for wl_display.sync roundtrips.
        if (proxy.iface == &protocol.wl_callback.iface and
            opcode == protocol.wl_callback.Event.done and proxy.id == self.rt_id)
        {
            self.rt_done = true;
            return;
        }

        if (opcode >= proxy.iface.events.len) return Error.InvalidMessage;
        var values: [16]Value = undefined;
        const n = try self.decodeArgs(payload, &proxy.iface.events[opcode], &values);
        self.event_fn(self.event_ctx, proxy.*, opcode, values[0..n]);
    }

    fn parseAvailable(self: *Connection) !void {
        while (self.in_end - self.in_start >= 8) {
            const size: usize = readU16(self.in_buf[self.in_start + 6 ..]);
            if (size < 8) return Error.InvalidMessage;
            if (self.in_end - self.in_start < size) break;
            const raw = self.in_buf[self.in_start .. self.in_start + size];
            self.in_start += size;
            try self.handleMessage(raw);
        }
        if (self.in_start == self.in_end) {
            self.in_start = 0;
            self.in_end = 0;
        }
    }

    pub fn errorMessage(self: *Connection) []const u8 {
        return self.protocol_msg_buf[0..self.protocol_msg_len];
    }

    pub fn errorCode(self: *Connection) u32 {
        return self.protocol_code;
    }
};
