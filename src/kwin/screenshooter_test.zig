const std = @import("std");
const bus = @import("bus.zig");
const screenshooter = @import("screenshooter.zig");
const csys = @import("../csys.zig");

const Mock = struct {
    payload: []const u8,
    width: u32,
    height: u32,
    stride: u32,
    format: u32 = 6,
    scale: f64 = 1.0,
    screen: []const u8 = "DP-1",
    fail: ?bus.Error = null,
    seen_name: [64]u8 = undefined,
    seen_name_len: usize = 0,
    seen_opts: bus.Options = .{},
    active_calls: usize = 0,
    screen_calls: usize = 0,

    fn backend(self: *Mock) bus.Backend {
        return .{
            .ctx = @ptrCast(self),
            .vtable = &.{
                .captureScreen = captureScreenImpl,
                .captureActiveScreen = captureActiveImpl,
                .deinit = deinitImpl,
            },
        };
    }

    fn reply(self: *Mock) bus.Reply {
        var r = bus.Reply{
            .width = self.width,
            .height = self.height,
            .stride = self.stride,
            .format = self.format,
            .scale = self.scale,
        };
        r.setScreen(self.screen);
        return r;
    }

    fn captureScreenImpl(
        ctx: *anyopaque,
        name: []const u8,
        write_fd: csys.fd_t,
        opts: bus.Options,
    ) bus.Error!bus.Reply {
        const self: *Mock = @ptrCast(@alignCast(ctx));
        self.screen_calls += 1;
        const n = @min(name.len, self.seen_name.len);
        @memcpy(self.seen_name[0..n], name[0..n]);
        self.seen_name_len = n;
        self.seen_opts = opts;
        if (self.fail) |e| return e;
        csys.writeFd(write_fd, self.payload) catch return bus.Error.CallFailed;
        return self.reply();
    }

    fn captureActiveImpl(ctx: *anyopaque, write_fd: csys.fd_t, opts: bus.Options) bus.Error!bus.Reply {
        const self: *Mock = @ptrCast(@alignCast(ctx));
        self.active_calls += 1;
        self.seen_opts = opts;
        if (self.fail) |e| return e;
        csys.writeFd(write_fd, self.payload) catch return bus.Error.CallFailed;
        return self.reply();
    }

    fn deinitImpl(ctx: *anyopaque) void {
        _ = ctx;
    }
};

test "captureActive reads pixels and metadata" {
    const a = std.testing.allocator;
    var payload: [16]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @intCast(i);
    var mock = Mock{
        .payload = &payload,
        .width = 2,
        .height = 2,
        .stride = 8,
        .format = 6,
        .scale = 2.0,
        .screen = "eDP-1",
    };
    var frame = try screenshooter.captureActive(a, mock.backend(), .{});
    defer frame.deinit();

    try std.testing.expectEqual(@as(usize, 1), mock.active_calls);
    try std.testing.expectEqual(@as(usize, 0), mock.screen_calls);
    try std.testing.expectEqual(@as(u32, 2), frame.width);
    try std.testing.expectEqual(@as(u32, 8), frame.stride);
    try std.testing.expectEqualStrings("eDP-1", frame.screen);
    try std.testing.expectEqual(@as(f64, 2.0), frame.scale);
    try std.testing.expectEqualSlices(u8, &payload, frame.pixels);
}

test "captureScreen forwards the output name and options" {
    const a = std.testing.allocator;
    const payload = std.mem.zeroes([16]u8);
    var mock = Mock{
        .payload = &payload,
        .width = 2,
        .height = 2,
        .stride = 8,
        .screen = "HDMI-A-1",
    };
    var frame = try screenshooter.captureScreen(a, mock.backend(), "HDMI-A-1", .{ .include_cursor = true });
    defer frame.deinit();

    try std.testing.expectEqual(@as(usize, 1), mock.screen_calls);
    try std.testing.expectEqualStrings("HDMI-A-1", mock.seen_name[0..mock.seen_name_len]);
    try std.testing.expect(mock.seen_opts.include_cursor);
    try std.testing.expect(mock.seen_opts.native_resolution);
}

test "capture propagates NotAuthorized" {
    const a = std.testing.allocator;
    var mock = Mock{
        .payload = &.{},
        .width = 2,
        .height = 2,
        .stride = 8,
        .fail = bus.Error.NotAuthorized,
    };
    try std.testing.expectError(
        bus.Error.NotAuthorized,
        screenshooter.captureActive(a, mock.backend(), .{}),
    );
}

test "short frame is rejected" {
    const a = std.testing.allocator;
    const payload = std.mem.zeroes([8]u8); // expects 16
    var mock = Mock{
        .payload = &payload,
        .width = 2,
        .height = 2,
        .stride = 8,
    };
    try std.testing.expectError(
        screenshooter.Error.CaptureFailed,
        screenshooter.captureActive(a, mock.backend(), .{}),
    );
}

test "unsupported image format is rejected" {
    const a = std.testing.allocator;
    const payload = std.mem.zeroes([16]u8);
    var mock = Mock{
        .payload = &payload,
        .width = 2,
        .height = 2,
        .stride = 8,
        .format = 99,
    };
    try std.testing.expectError(
        screenshooter.Error.CaptureFailed,
        screenshooter.captureActive(a, mock.backend(), .{}),
    );
}

test "RGBX8888 (Qt format 16) frame is converted to 8-bit BGRA" {
    const a = std.testing.allocator;
    // 2x1 RGBX8888: opaque red, then opaque green. Byte order R,G,B,X.
    const payload = [8]u8{
        255, 0,   0, 255,
        0,   255, 0, 255,
    };
    var mock = Mock{
        .payload = &payload,
        .width = 2,
        .height = 1,
        .stride = 8,
        .format = 16,
    };
    var frame = try screenshooter.captureActive(a, mock.backend(), .{});
    defer frame.deinit();

    try std.testing.expectEqual(@as(u32, 8), frame.stride);
    try std.testing.expectEqual(@as(u32, 5), frame.format);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 255, 0, 255 }, frame.pixels);
}

test "RGBX64 (Qt format 25) frame is converted to 8-bit BGRA" {
    const a = std.testing.allocator;
    // 2x1 RGBX64: opaque red, then opaque green. 16-bit halfwords, LE.
    const payload = [16]u8{
        0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff,
        0x00, 0x00, 0xff, 0xff, 0x00, 0x00, 0xff, 0xff,
    };
    var mock = Mock{
        .payload = &payload,
        .width = 2,
        .height = 1,
        .stride = 16,
        .format = 25,
    };
    var frame = try screenshooter.captureActive(a, mock.backend(), .{});
    defer frame.deinit();

    try std.testing.expectEqual(@as(u32, 8), frame.stride);
    try std.testing.expectEqual(@as(u32, 5), frame.format);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 255, 0, 255 }, frame.pixels);
}
