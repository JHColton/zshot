const std = @import("std");
const wire = @import("../wl/wire.zig");
const csys = @import("../csys.zig");

/// In-memory fake Wayland transport. The client writes into `to_server`; tests
/// push server->client bytes into `to_client` (and optionally a scripted hook).
pub const MockTransport = struct {
    a: std.mem.Allocator,
    to_server: std.ArrayList(u8) = .empty,
    to_server_fds: std.ArrayList(csys.fd_t) = .empty,
    to_client: std.ArrayList(u8) = .empty,
    to_client_fds: std.ArrayList(csys.fd_t) = .empty,
    to_client_pos: usize = 0,
    on_write: ?*const fn (ctx: *MockTransport) void = null,
    eof: bool = false,

    pub fn init(a: std.mem.Allocator) MockTransport {
        return .{ .a = a };
    }

    pub fn deinit(self: *MockTransport) void {
        self.to_server.deinit(self.a);
        self.to_server_fds.deinit(self.a);
        self.to_client.deinit(self.a);
        self.to_client_fds.deinit(self.a);
    }

    pub fn transport(self: *MockTransport) wire.Transport {
        return .{
            .ctx = @ptrCast(self),
            .writeFn = writeImpl,
            .readFn = readImpl,
            .waitFn = waitImpl,
            .fdFn = fdImpl,
        };
    }

    /// Push already-encoded wire bytes (used for spec-golden tests).
    pub fn pushRaw(self: *MockTransport, bytes: []const u8) !void {
        try self.to_client.appendSlice(self.a, bytes);
    }

    pub fn pushRawWithFds(self: *MockTransport, bytes: []const u8, fds: []const csys.fd_t) !void {
        try self.to_client.appendSlice(self.a, bytes);
        try self.to_client_fds.appendSlice(self.a, fds);
    }

    pub fn pushEvent(
        self: *MockTransport,
        object_id: u32,
        opcode: u16,
        params: []const @import("protocol").Arg,
        args: []const wire.Value,
    ) !void {
        try wire.encodeMessage(self.a, &self.to_client, &self.to_client_fds, object_id, opcode, params, args);
    }

    fn writeImpl(ctx: *anyopaque, data: []const u8, fds: []const csys.fd_t) wire.Error!void {
        const self: *MockTransport = @ptrCast(@alignCast(ctx));
        try self.to_server.appendSlice(self.a, data);
        try self.to_server_fds.appendSlice(self.a, fds);
        if (self.on_write) |hook| hook(self);
    }

    fn readImpl(
        ctx: *anyopaque,
        buf: []u8,
        fds_out: *std.ArrayList(csys.fd_t),
        a: std.mem.Allocator,
    ) wire.Error!usize {
        const self: *MockTransport = @ptrCast(@alignCast(ctx));
        const avail = self.to_client.items[self.to_client_pos..];
        if (avail.len == 0) return 0;
        const n = @min(avail.len, buf.len);
        @memcpy(buf[0..n], avail[0..n]);
        self.to_client_pos += n;
        for (self.to_client_fds.items) |fd| try fds_out.append(a, fd);
        self.to_client_fds.clearRetainingCapacity();
        if (self.to_client_pos == self.to_client.items.len) {
            self.to_client.clearRetainingCapacity();
            self.to_client_pos = 0;
        }
        return n;
    }

    fn waitImpl(ctx: *anyopaque, timeout_ms: i32) wire.Error!bool {
        _ = timeout_ms;
        const self: *MockTransport = @ptrCast(@alignCast(ctx));
        return self.to_client.items.len > self.to_client_pos;
    }

    fn fdImpl(ctx: *anyopaque) ?csys.fd_t {
        _ = ctx;
        return null;
    }
};
