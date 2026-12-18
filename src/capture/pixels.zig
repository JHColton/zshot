//! Convert negotiated wl_shm pixels to opaque, upright BGRA8.
const std = @import("std");
const fmt = @import("protocol").wl_shm.Enum.format;

pub fn preference(f: u32) u8 {
    return switch (f) {
        fmt.xrgb8888, fmt.argb8888 => 3,
        fmt.xbgr8888, fmt.abgr8888 => 2,
        fmt.xrgb2101010, fmt.argb2101010, fmt.xbgr2101010, fmt.abgr2101010 => 1,
        else => 0,
    };
}

pub const Layout = struct {
    width: u32 = 0,
    height: u32 = 0,
    stride: u32 = 0,
    format: ?u32 = null,

    pub fn offer(self: *Layout, f: u32) void {
        if (preference(f) > (if (self.format) |old| preference(old) else 0)) self.format = f;
    }

    pub fn validate(self: *Layout, tight: bool) !usize {
        if (preference(self.format orelse return error.UnsupportedShmFormat) == 0) return error.UnsupportedShmFormat;
        if (self.width == 0 or self.height == 0 or self.width > 65535 or self.height > 65535) return error.InvalidFrame;
        if (tight) self.stride = self.width * 4;
        if (self.stride < self.width * 4) return error.InvalidFrame;
        const size = @as(u64, self.stride) * self.height;
        if (size > 512 * 1024 * 1024) return error.InvalidFrame;
        return @intCast(size);
    }

    pub fn upright(self: Layout, transform: u32) Layout {
        const swap = transform & 1 != 0;
        const w = if (swap) self.height else self.width;
        return .{ .width = w, .height = if (swap) self.width else self.height, .stride = w * 4, .format = fmt.argb8888 };
    }

    /// Source and destination can alias only for identity, with no padding.
    /// Undo the buffer transform (clockwise then mirror), accounting for
    /// screencopy's optional bottom-up row order in source coordinates.
    pub fn convert(self: Layout, src: []const u8, dst: []u8, transform: u32, invert: bool) void {
        const w = self.width;
        const h = self.height;
        const f = self.format.?;
        if (transform == 0 and !invert and src.ptr == dst.ptr and preference(f) == 3) {
            // Typical XRGB/ARGB capture already has the desired channel order.
            for (0..@as(usize, w) * h) |i| dst[i * 4 + 3] = 255;
            return;
        }
        const bgr = f == fmt.xbgr8888 or f == fmt.abgr8888 or f == fmt.xbgr2101010 or f == fmt.abgr2101010;
        const ten = preference(f) == 1;
        const out = self.upright(transform);
        for (0..h) |y| {
            const row = (if (invert) h - 1 - y else y) * self.stride;
            for (0..w) |x| {
                const rx = switch (transform & 3) {
                    0 => x,
                    1 => h - 1 - y,
                    2 => w - 1 - x,
                    else => y,
                };
                const ry = switch (transform & 3) {
                    0 => y,
                    1 => x,
                    2 => h - 1 - y,
                    else => w - 1 - x,
                };
                const dx = if (transform & 4 != 0) out.width - 1 - rx else rx;
                const i = ry * out.stride + dx * 4;
                const v = std.mem.readInt(u32, src[row + x * 4 ..][0..4], .little);
                const lo: u8 = @truncate(if (ten) v >> 2 else v);
                const mid: u8 = @truncate(if (ten) v >> 12 else v >> 8);
                const hi: u8 = @truncate(if (ten) v >> 22 else v >> 16);
                dst[i..][0..4].* = .{ if (bgr) hi else lo, mid, if (bgr) lo else hi, 255 };
            }
        }
    }
};

test "negotiate supported shm formats and bound allocations" {
    var l = Layout{ .width = 10, .height = 2 };
    l.offer(0xffff);
    try std.testing.expectError(error.UnsupportedShmFormat, l.validate(true));
    l.offer(fmt.xbgr8888);
    l.offer(fmt.xrgb8888);
    l.offer(fmt.xbgr2101010);
    try std.testing.expectEqual(fmt.xrgb8888, l.format.?);
    try std.testing.expectError(error.InvalidFrame, l.validate(false));
    try std.testing.expectEqual(80, try l.validate(true));
    l.stride = 0xffffffff;
    try std.testing.expectError(error.InvalidFrame, l.validate(false));
    l.width = 0;
    try std.testing.expectError(error.InvalidFrame, l.validate(true));
}

test "convert all output transforms from padded rows with vertical inversion" {
    const l = Layout{ .width = 3, .height = 2, .stride = 16, .format = fmt.xbgr8888 };
    const src = [_]u8{ 4, 0, 9, 0, 5, 0, 9, 0, 6, 0, 9, 0, 0, 0, 0, 0, 1, 0, 9, 0, 2, 0, 9, 0, 3, 0, 9, 0, 0, 0, 0, 0 };
    const expect = [_][6]u8{
        .{ 1, 2, 3, 4, 5, 6 }, .{ 4, 1, 5, 2, 6, 3 }, .{ 6, 5, 4, 3, 2, 1 }, .{ 3, 6, 2, 5, 1, 4 },
        .{ 3, 2, 1, 6, 5, 4 }, .{ 1, 4, 2, 5, 3, 6 }, .{ 4, 5, 6, 1, 2, 3 }, .{ 6, 3, 5, 2, 4, 1 },
    };
    for (expect, 0..) |pixels, t| {
        var dst: [24]u8 = undefined;
        l.convert(&src, &dst, @intCast(t), true);
        for (pixels, 0..) |r, i| try std.testing.expectEqualSlices(u8, &.{ 9, 0, r, 255 }, dst[i * 4 ..][0..4]);
    }
}

test "in-place opaque 8 and 10 bit conversions" {
    var l = Layout{ .width = 1, .height = 1, .stride = 4, .format = fmt.xrgb2101010 };
    var data: [4]u8 = undefined;
    std.mem.writeInt(u32, &data, (1023 << 20) | (512 << 10) | 4, .little);
    l.convert(&data, &data, 0, false);
    try std.testing.expectEqualSlices(u8, &.{ 1, 128, 255, 255 }, &data);
    l.format = fmt.abgr8888;
    l.convert(&data, &data, 0, false);
    try std.testing.expectEqualSlices(u8, &.{ 255, 128, 1, 255 }, &data);
}
