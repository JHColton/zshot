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

test "RGBA8888 (Qt format 17) keeps alpha while swapping R/B" {
    const a = std.testing.allocator;
    const payload = [8]u8{ 10, 20, 30, 40, 200, 150, 100, 50 };
    var mock = Mock{ .payload = &payload, .width = 2, .height = 1, .stride = 8, .format = 17 };
    var frame = try screenshooter.captureActive(a, mock.backend(), .{});
    defer frame.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 30, 20, 10, 40, 100, 150, 200, 50 }, frame.pixels);
}

test "RGBA8888 premultiplied (Qt format 18) is un-premultiplied" {
    const a = std.testing.allocator;
    // Premultiplied r=25,g=50,b=12 at a=100 -> r=64,g=128,b=31.
    const payload = [4]u8{ 25, 50, 12, 100 };
    var mock = Mock{ .payload = &payload, .width = 1, .height = 1, .stride = 4, .format = 18 };
    var frame = try screenshooter.captureActive(a, mock.backend(), .{});
    defer frame.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 31, 128, 64, 100 }, frame.pixels);
}

test "RGB888 (Qt format 13) expands to BGRA with opaque alpha" {
    const a = std.testing.allocator;
    const payload = [6]u8{ 255, 0, 0, 0, 255, 0 };
    var mock = Mock{ .payload = &payload, .width = 2, .height = 1, .stride = 6, .format = 13 };
    var frame = try screenshooter.captureActive(a, mock.backend(), .{});
    defer frame.deinit();
    try std.testing.expectEqual(@as(u32, 8), frame.stride);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 255, 0, 255 }, frame.pixels);
}

test "BGR888 (Qt format 29) expands to BGRA with opaque alpha" {
    const a = std.testing.allocator;
    const payload = [6]u8{ 0, 0, 255, 0, 255, 0 };
    var mock = Mock{ .payload = &payload, .width = 2, .height = 1, .stride = 6, .format = 29 };
    var frame = try screenshooter.captureActive(a, mock.backend(), .{});
    defer frame.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 255, 0, 255 }, frame.pixels);
}

test "Grayscale16 (Qt format 28) is opaque (alpha regression)" {
    const a = std.testing.allocator;
    const payload = [4]u8{ 0xff, 0xff, 0x00, 0x80 }; // 65535, 32768
    var mock = Mock{ .payload = &payload, .width = 2, .height = 1, .stride = 4, .format = 28 };
    var frame = try screenshooter.captureActive(a, mock.backend(), .{});
    defer frame.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 128, 128, 128, 255 }, frame.pixels);
}

test "RGBA64 (Qt format 26) scales alpha to 8-bit" {
    const a = std.testing.allocator;
    const payload = [8]u8{ 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80 };
    var mock = Mock{ .payload = &payload, .width = 1, .height = 1, .stride = 8, .format = 26 };
    var frame = try screenshooter.captureActive(a, mock.backend(), .{});
    defer frame.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 128 }, frame.pixels);
}

test "beginCapture + finish drains into a caller buffer" {
    const a = std.testing.allocator;
    const payload = [8]u8{ 255, 0, 0, 255, 0, 255, 0, 255 }; // format 16
    var mock = Mock{ .payload = &payload, .width = 2, .height = 1, .stride = 8, .format = 16 };
    var cap = try screenshooter.beginCapture(mock.backend(), null, .{});
    try std.testing.expectEqual(@as(usize, 8), cap.capacity());
    var buf: [8]u8 = undefined;
    var frame = try cap.finish(a, &buf);
    defer frame.deinit();
    try std.testing.expect(!frame.pixels_owned);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 255, 0, 255 }, frame.pixels);
}
