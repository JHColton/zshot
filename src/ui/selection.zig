const std = @import("std");

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn isEmpty(self: Rect) bool {
        return self.w <= 0 or self.h <= 0;
    }
};

pub fn normalize(x0: i32, y0: i32, x1: i32, y1: i32) Rect {
    const x = @min(x0, x1);
    const y = @min(y0, y1);
    return .{
        .x = x,
        .y = y,
        .w = @max(x0, x1) - x,
        .h = @max(y0, y1) - y,
    };
}

pub fn clampRect(r: Rect, width: i32, height: i32) Rect {
    if (width <= 0 or height <= 0) return .{};
    var out = r;
    out.x = std.math.clamp(out.x, 0, width);
    out.y = std.math.clamp(out.y, 0, height);
    out.w = std.math.clamp(out.w, 0, width - out.x);
    out.h = std.math.clamp(out.h, 0, height - out.y);
    return out;
}

pub fn clampPoint(x: i32, y: i32, width: i32, height: i32) struct { x: i32, y: i32 } {
    return .{
        .x = std.math.clamp(x, 0, @max(width - 1, 0)),
        .y = std.math.clamp(y, 0, @max(height - 1, 0)),
    };
}

/// Square constraint around the drag origin (Shift while dragging).
pub fn squareFrom(start_x: i32, start_y: i32, cur_x: i32, cur_y: i32) Rect {
    const dx = cur_x - start_x;
    const dy = cur_y - start_y;
    const adx: i32 = if (dx < 0) -dx else dx;
    const ady: i32 = if (dy < 0) -dy else dy;
    const side: i32 = @max(adx, ady);
    const x1 = start_x + (if (dx < 0) -side else side);
    const y1 = start_y + (if (dy < 0) -side else side);
    return normalize(start_x, start_y, x1, y1);
}

pub const PixelRect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

/// Map a logical selection rectangle to pixels of a captured frame.
/// The frame is `frame_w` x `frame_h` device pixels while the overlay surface
/// is `logical_w` x `logical_h` surface units (fractional scales included).
pub fn mapToPixels(
    r: Rect,
    logical_w: i32,
    logical_h: i32,
    frame_w: u32,
    frame_h: u32,
) ?PixelRect {
    if (r.isEmpty() or logical_w <= 0 or logical_h <= 0 or frame_w == 0 or frame_h == 0) return null;
    const sx: f64 = @as(f64, @floatFromInt(frame_w)) / @as(f64, @floatFromInt(logical_w));
    const sy: f64 = @as(f64, @floatFromInt(frame_h)) / @as(f64, @floatFromInt(logical_h));

    const fx = @round(@as(f64, @floatFromInt(r.x)) * sx);
    const fy = @round(@as(f64, @floatFromInt(r.y)) * sy);
    const fw = @round(@as(f64, @floatFromInt(r.w)) * sx);
    const fh = @round(@as(f64, @floatFromInt(r.h)) * sy);

    var px: u32 = @intFromFloat(@max(fx, 0));
    var py: u32 = @intFromFloat(@max(fy, 0));
    if (px >= frame_w) px = frame_w - 1;
    if (py >= frame_h) py = frame_h - 1;

    var pw: u32 = @intFromFloat(@max(fw, 1));
    var ph: u32 = @intFromFloat(@max(fh, 1));
    pw = @min(pw, frame_w - px);
    ph = @min(ph, frame_h - py);
    if (pw == 0 or ph == 0) return null;
    return .{ .x = px, .y = py, .w = pw, .h = ph };
}

test "normalize any drag direction" {
    const r1 = normalize(10, 20, 30, 50);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 20, .w = 20, .h = 30 }, r1);
    const r2 = normalize(30, 50, 10, 20);
    try std.testing.expectEqual(r1, r2);
}

test "clampRect" {
    const r = clampRect(.{ .x = -5, .y = 10, .w = 50, .h = 100 }, 40, 50);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 10, .w = 40, .h = 40 }, r);
}

test "square constraint" {
    const r = squareFrom(10, 10, 30, 15);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 10, .w = 20, .h = 20 }, r);
    const r2 = squareFrom(10, 10, 5, 15);
    try std.testing.expectEqual(Rect{ .x = 5, .y = 10, .w = 5, .h = 5 }, r2);
}

test "mapToPixels at integer and fractional scale" {
    const a = mapToPixels(.{ .x = 10, .y = 20, .w = 100, .h = 50 }, 1000, 500, 2000, 1000).?;
    try std.testing.expectEqual(PixelRect{ .x = 20, .y = 40, .w = 200, .h = 100 }, a);

    const b = mapToPixels(.{ .x = 8, .y = 8, .w = 80, .h = 80 }, 1000, 800, 1250, 1000).?;
    try std.testing.expectEqual(@as(u32, 10), b.x);
    try std.testing.expectEqual(@as(u32, 10), b.y);
    try std.testing.expectEqual(@as(u32, 100), b.w);
    try std.testing.expectEqual(@as(u32, 100), b.h);
}

test "mapToPixels clamps to the frame" {
    const r = mapToPixels(.{ .x = 990, .y = 490, .w = 50, .h = 50 }, 1000, 500, 1000, 500).?;
    try std.testing.expectEqual(@as(u32, 990), r.x);
    try std.testing.expectEqual(@as(u32, 10), r.w);
    try std.testing.expectEqual(@as(u32, 10), r.h);
}

test "empty selections map to null" {
    try std.testing.expect(mapToPixels(.{}, 100, 100, 200, 200) == null);
}
