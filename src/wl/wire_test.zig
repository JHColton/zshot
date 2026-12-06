const std = @import("std");
const wire = @import("wire.zig");
const protocol = @import("protocol");
const csys = @import("../csys.zig");
const MockTransport = @import("../test/mock_transport.zig").MockTransport;

const Recorder = struct {
    a: std.mem.Allocator,
    count: usize = 0,
    opcode: u16 = 0,
    strings: std.ArrayList([]u8) = .empty,
    uints: std.ArrayList(u32) = .empty,
    fds: std.ArrayList(csys.fd_t) = .empty,

    fn deinit(self: *Recorder) void {
        for (self.strings.items) |s| self.a.free(s);
        self.strings.deinit(self.a);
        self.uints.deinit(self.a);
        self.fds.deinit(self.a);
    }

    fn event(ctx: ?*anyopaque, proxy: wire.Proxy, opcode: u16, args: []const wire.Value) void {
        _ = proxy;
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
        self.opcode = opcode;
        for (args) |v| switch (v) {
            .string => |s| if (s) |str| {
                const copy = self.a.dupe(u8, str) catch return;
                self.strings.append(self.a, copy) catch return;
            },
            .uint => |u| self.uints.append(self.a, u) catch return,
            .int => |i| self.uints.append(self.a, @as(u32, @bitCast(i))) catch return,
            .new_id => |id| self.uints.append(self.a, id) catch return,
            .fd => |fd| self.fds.append(self.a, fd) catch return,
            else => {},
        };
    }
};

fn rd16(s: []const u8) u16 {
    return std.mem.readInt(u16, s[0..2], .little);
}

fn rd32(s: []const u8) u32 {
    return std.mem.readInt(u32, s[0..4], .little);
}

fn syncResponder(ctx: *MockTransport) void {
    const data = ctx.to_server.items;
    if (data.len != 12) return;
    if (rd32(data[0..]) != 1) return;
    const opcode = rd16(data[4..]);
    if (opcode != protocol.wl_display.Request.sync) return;
    const cb = rd32(data[8..]);
    ctx.pushEvent(cb, protocol.wl_callback.Event.done, &.{}, &.{}) catch unreachable;
}

test "getRegistry encodes wl_display.get_registry" {
    const a = std.testing.allocator;
    var mock = MockTransport.init(a);
    defer mock.deinit();
    var rec = Recorder{ .a = a };
    defer rec.deinit();

    var conn = try wire.Connection.init(a, mock.transport(), &rec, Recorder.event);
    defer conn.deinit();

    const reg = try conn.getRegistry();
    try std.testing.expectEqual(@as(u32, 2), reg);
    try conn.flush();

    const b = mock.to_server.items;
    try std.testing.expectEqual(@as(usize, 12), b.len);
    try std.testing.expectEqual(@as(u32, 1), rd32(b[0..]));
    try std.testing.expectEqual(@as(u16, 1), rd16(b[4..])); // opcode
    try std.testing.expectEqual(@as(u16, 12), rd16(b[6..])); // size
    try std.testing.expectEqual(@as(u32, 2), rd32(b[8..]));
}

test "roundtrip completes via wl_callback.done" {
    const a = std.testing.allocator;
    var mock = MockTransport.init(a);
    defer mock.deinit();
    var rec = Recorder{ .a = a };
    defer rec.deinit();
    mock.on_write = syncResponder;

    var conn = try wire.Connection.init(a, mock.transport(), &rec, Recorder.event);
    defer conn.deinit();

    try conn.roundtrip();
    try std.testing.expectEqual(@as(usize, 0), rec.count);
}

test "registry global event is decoded" {
    const a = std.testing.allocator;
    var mock = MockTransport.init(a);
    defer mock.deinit();
    var rec = Recorder{ .a = a };
    defer rec.deinit();

    var conn = try wire.Connection.init(a, mock.transport(), &rec, Recorder.event);
    defer conn.deinit();

    const reg = try conn.getRegistry();
    try mock.pushEvent(reg, protocol.wl_registry.Event.global, protocol.wl_registry.events[0].args, &.{
        .{ .uint = 5 },
        .{ .string = "wl_compositor" },
        .{ .uint = 6 },
    });

    _ = try conn.pumpOnce(0);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expectEqualStrings("wl_compositor", rec.strings.items[0]);
    try std.testing.expectEqual(@as(u32, 5), rec.uints.items[0]);
    try std.testing.expectEqual(@as(u32, 6), rec.uints.items[1]);
}

test "fd arguments are decoded" {
    const a = std.testing.allocator;
    var mock = MockTransport.init(a);
    defer mock.deinit();
    var rec = Recorder{ .a = a };
    defer rec.deinit();

    var conn = try wire.Connection.init(a, mock.transport(), &rec, Recorder.event);
    defer conn.deinit();

    try conn.register(3, &protocol.wl_keyboard.iface, null);
    try mock.pushEvent(3, protocol.wl_keyboard.Event.keymap, protocol.wl_keyboard.events[0].args, &.{
        .{ .uint = 1 },
        .{ .fd = 42 },
        .{ .uint = 1234 },
    });

    _ = try conn.pumpOnce(0);
    try std.testing.expectEqual(@as(usize, 1), rec.fds.items.len);
    try std.testing.expectEqual(@as(csys.fd_t, 42), rec.fds.items[0]);
    try std.testing.expectEqual(@as(u32, 1), rec.uints.items[0]);
    try std.testing.expectEqual(@as(u32, 1234), rec.uints.items[1]);
}

test "request argument validation" {
    const a = std.testing.allocator;
    var mock = MockTransport.init(a);
    defer mock.deinit();
    var rec = Recorder{ .a = a };
    defer rec.deinit();

    var conn = try wire.Connection.init(a, mock.transport(), &rec, Recorder.event);
    defer conn.deinit();

    try std.testing.expectError(
        wire.Error.InvalidArgCount,
        conn.request(1, &protocol.wl_display.iface, protocol.wl_display.Request.sync, &.{}),
    );
    try std.testing.expectError(
        wire.Error.InvalidArgKind,
        conn.request(1, &protocol.wl_display.iface, protocol.wl_display.Request.sync, &.{.{ .uint = 7 }}),
    );
    try std.testing.expectError(
        wire.Error.UnknownObject,
        conn.request(99, &protocol.wl_display.iface, protocol.wl_display.Request.sync, &.{.{ .new_id = 3 }}),
    );
}

test "wl_display.error is fatal and surfaced" {
    const a = std.testing.allocator;
    var mock = MockTransport.init(a);
    defer mock.deinit();
    var rec = Recorder{ .a = a };
    defer rec.deinit();

    var conn = try wire.Connection.init(a, mock.transport(), &rec, Recorder.event);
    defer conn.deinit();

    try mock.pushEvent(1, protocol.wl_display.Event.error_, protocol.wl_display.events[0].args, &.{
        .{ .object = 9 },
        .{ .uint = 3 },
        .{ .string = "bad object" },
    });

    try std.testing.expectError(wire.Error.Protocol, conn.pumpOnce(0));
    try std.testing.expectEqual(@as(u32, 3), conn.errorCode());
    try std.testing.expectEqualStrings("bad object", conn.errorMessage());
}

test "string arguments are padded and NUL terminated" {
    const a = std.testing.allocator;
    var mock = MockTransport.init(a);
    defer mock.deinit();
    var rec = Recorder{ .a = a };
    defer rec.deinit();

    var conn = try wire.Connection.init(a, mock.transport(), &rec, Recorder.event);
    defer conn.deinit();

    const reg = try conn.getRegistry();
    _ = try conn.bind(reg, 7, &protocol.wl_shm.iface, 1);
    const b = conn.out.items;
    // Skip the get_registry message written by getRegistry().
    try std.testing.expectEqual(@as(usize, 12 + 32), b.len);
    const m = b[12..];

    // header: 8, name: 4, string len (incl NUL) + data: 4 + 8, version: 4, new_id: 4
    try std.testing.expectEqual(@as(usize, 32), m.len);
    try std.testing.expectEqual(@as(u16, 0), rd16(m[4..])); // opcode
    try std.testing.expectEqual(@as(usize, 32), rd16(m[6..])); // size
    try std.testing.expectEqual(@as(u32, 7), rd32(m[8..]));
    try std.testing.expectEqual(@as(u32, 7), rd32(m[12..])); // "wl_shm" + NUL
    try std.testing.expectEqualStrings("wl_shm", m[16..22]);
    try std.testing.expectEqual(@as(u8, 0), m[22]);
    try std.testing.expectEqual(@as(u8, 0), m[23]);
    try std.testing.expectEqual(@as(u32, 1), rd32(m[24..]));
    try std.testing.expectEqual(@as(u32, 3), rd32(m[28..]));
}

test "string length includes the NUL (4-byte boundary case)" {
    const a = std.testing.allocator;
    var mock = MockTransport.init(a);
    defer mock.deinit();
    var rec = Recorder{ .a = a };
    defer rec.deinit();

    var conn = try wire.Connection.init(a, mock.transport(), &rec, Recorder.event);
    defer conn.deinit();

    const reg = try conn.getRegistry();
    _ = try conn.bind(reg, 7, &protocol.wl_seat.iface, 5);
    const b = conn.out.items;
    const m = b[12..];

    // "wl_seat" is 7 chars; the length field must be 8 (including NUL),
    // and the 8-byte data block needs no extra padding.
    try std.testing.expectEqual(@as(usize, 32), m.len);
    try std.testing.expectEqual(@as(u32, 8), rd32(m[12..]));
    try std.testing.expectEqualStrings("wl_seat", m[16..23]);
    try std.testing.expectEqual(@as(u8, 0), m[23]);
    try std.testing.expectEqual(@as(u32, 5), rd32(m[24..]));
}

test "decode spec-golden registry global (length incl NUL)" {
    const a = std.testing.allocator;
    var mock = MockTransport.init(a);
    defer mock.deinit();
    var rec = Recorder{ .a = a };
    defer rec.deinit();

    var conn = try wire.Connection.init(a, mock.transport(), &rec, Recorder.event);
    defer conn.deinit();
    try conn.register(2, &protocol.wl_registry.iface, null);

    // Hand-encoded per the Wayland spec:
    // object 2, size 28, opcode 0 (global), name 5,
    // string length 8 (incl NUL), "wl_seat\0", version 6.
    var msg: [28]u8 = undefined;
    std.mem.writeInt(u32, msg[0..4], 2, .little);
    std.mem.writeInt(u16, msg[4..6], 0, .little); // opcode: global
    std.mem.writeInt(u16, msg[6..8], 28, .little); // size
    std.mem.writeInt(u32, msg[8..12], 5, .little);
    std.mem.writeInt(u32, msg[12..16], 8, .little);
    @memcpy(msg[16..23], "wl_seat");
    msg[23] = 0;
    std.mem.writeInt(u32, msg[24..28], 6, .little);

    try mock.pushRaw(&msg);
    _ = try conn.pumpOnce(0);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expectEqualStrings("wl_seat", rec.strings.items[0]);
    try std.testing.expectEqual(@as(u32, 5), rec.uints.items[0]);
    try std.testing.expectEqual(@as(u32, 6), rec.uints.items[1]);
}

test "fd arguments consume no payload word on encode" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var fds: std.ArrayList(csys.fd_t) = .empty;
    defer fds.deinit(a);

    const iface = &protocol.wl_shm.iface;
    const opcode = protocol.wl_shm.Request.create_pool;
    try wire.encodeMessage(a, &out, &fds, 5, opcode, iface.requests[opcode].args, &.{
        .{ .new_id = 6 },
        .{ .fd = 42 },
        .{ .int = 4096 },
    });

    // header 8 + new_id 4 + size 4; the fd itself is only in the fd queue.
    try std.testing.expectEqual(@as(usize, 16), out.items.len);
    try std.testing.expectEqual(@as(u16, 16), rd16(out.items[6..]));
    try std.testing.expectEqual(@as(u32, 6), rd32(out.items[8..]));
    try std.testing.expectEqual(@as(u32, 4096), rd32(out.items[12..]));
    try std.testing.expectEqual(@as(usize, 1), fds.items.len);
    try std.testing.expectEqual(@as(csys.fd_t, 42), fds.items[0]);
}

test "spec-golden keyboard keymap carries its fd out-of-band" {
    const a = std.testing.allocator;
    var mock = MockTransport.init(a);
    defer mock.deinit();
    var rec = Recorder{ .a = a };
    defer rec.deinit();

    var conn = try wire.Connection.init(a, mock.transport(), &rec, Recorder.event);
    defer conn.deinit();
    try conn.register(7, &protocol.wl_keyboard.iface, null);

    // object 7, opcode 0 (keymap), size 16, payload: format=1, size=1234.
    var msg: [16]u8 = undefined;
    std.mem.writeInt(u32, msg[0..4], 7, .little);
    std.mem.writeInt(u16, msg[4..6], 0, .little);
    std.mem.writeInt(u16, msg[6..8], 16, .little);
    std.mem.writeInt(u32, msg[8..12], 1, .little);
    std.mem.writeInt(u32, msg[12..16], 1234, .little);

    try mock.pushRawWithFds(&msg, &.{42});
    _ = try conn.pumpOnce(0);
    try std.testing.expectEqual(@as(usize, 1), rec.fds.items.len);
    try std.testing.expectEqual(@as(csys.fd_t, 42), rec.fds.items[0]);
    try std.testing.expectEqual(@as(u32, 1), rec.uints.items[0]);
    try std.testing.expectEqual(@as(u32, 1234), rec.uints.items[1]);
}

test "socketpair fd passing" {
    const a = std.testing.allocator;
    const pair = try csys.socketPair();
    defer csys.close(pair[0]);
    defer csys.close(pair[1]);

    const p = try csys.pipe();
    defer csys.close(p[0]);
    defer csys.close(p[1]);

    try csys.sendAll(pair[0], "hi", &.{p[0]});
    var fds: std.ArrayList(csys.fd_t) = .empty;
    defer {
        for (fds.items) |fd| csys.close(fd);
        fds.deinit(a);
    }
    var buf: [16]u8 = undefined;
    const n = try csys.recvSome(pair[1], &buf, &fds, a);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("hi", buf[0..n]);
    try std.testing.expectEqual(@as(usize, 1), fds.items.len);
}

test "value accessors tolerate mismatched tags" {
    try std.testing.expectEqual(@as(?u32, 5), (wire.Value{ .int = 5 }).asUint());
    try std.testing.expectEqual(@as(?i32, 5), (wire.Value{ .uint = 5 }).asInt());
    try std.testing.expectEqual(@as(?u32, null), (wire.Value{ .fixed = 1 }).asUint());
    try std.testing.expectEqual(@as(?i32, 7), (wire.Value{ .fixed = 7 }).asFixed());
    try std.testing.expectEqual(@as(?[]const u8, null), (wire.Value{ .uint = 1 }).asString());
}
