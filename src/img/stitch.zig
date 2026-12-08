//! Stitch a selection spanning multiple outputs into one BGRA image.
//!
//! Mirrors Spectacle's combined-image semantics: the selection is a rect
//! in global logical coordinates (real output offsets preserved, pockets
//! where no output covers the rect stay transparent), and every segment
//! is resampled to the highest scale factor among the intersected outputs
//! so magnification is uniform across the seam. Segment destination
//! edges are computed from the logical edges directly (edge-based
//! rounding), so adjacent tiles share edges exactly — no seams or gaps.

const std = @import("std");
const selection = @import("../ui/selection.zig");
const resample = @import("resample.zig");

pub const Tile = struct {
    pixels: []const u8, // BGRA8 frame, native resolution
    stride: u32,
    frame_w: u32,
    frame_h: u32,
    logical: selection.Rect, // global logical rect of this output
};

pub const Stitched = struct {
    pixels: []u8, // BGRA, transparent where no output covered the rect
    width: u32,
    height: u32,
};

pub const Error = error{ OutOfMemory, InvalidSelection } || resample.Error;

fn scaledEdge(v: i32, scale: f64) u32 {
    const f = @round(@as(f64, @floatFromInt(@max(v, 0))) * scale);
    return @intFromFloat(@max(f, 0));
}

/// Stitch `rect` (global logical coordinates) from `tiles` into a new
/// BGRA image at the maximum scale factor of the intersected tiles.
pub fn stitch(a: std.mem.Allocator, tiles: []const Tile, rect: selection.Rect) Error!Stitched {
    if (rect.isEmpty()) return Error.InvalidSelection;

    var scale_max: f64 = 0;
    var any = false;
    for (tiles) |t| {
        if (t.logical.w <= 0 or t.logical.h <= 0) continue;
        if (selection.intersect(rect, t.logical).isEmpty()) continue;
        const s = @as(f64, @floatFromInt(t.frame_w)) / @as(f64, @floatFromInt(t.logical.w));
        scale_max = @max(scale_max, s);
        any = true;
    }
    if (!any or scale_max <= 0) return Error.InvalidSelection;

    const width = @max(scaledEdge(rect.w, scale_max), 1);
    const height = @max(scaledEdge(rect.h, scale_max), 1);
    const canvas = try a.alloc(u8, @as(usize, width) * height * 4);
    errdefer a.free(canvas);
    @memset(canvas, 0); // transparent pockets

    for (tiles) |t| {
        const inter = selection.intersect(rect, t.logical);
        if (inter.isEmpty()) continue;
        const local = selection.translated(inter, -t.logical.x, -t.logical.y);
        const pr = selection.mapToPixels(local, t.logical.w, t.logical.h, t.frame_w, t.frame_h) orelse continue;

        const dx0 = scaledEdge(inter.x - rect.x, scale_max);
        const dx1 = scaledEdge(inter.x + inter.w - rect.x, scale_max);
        const dy0 = scaledEdge(inter.y - rect.y, scale_max);
        const dy1 = scaledEdge(inter.y + inter.h - rect.y, scale_max);
        if (dx1 <= dx0 or dy1 <= dy0) continue;

        try resample.resampleBgra(
            canvas,
            @as(usize, width) * 4,
            dx0,
            dy0,
            t.pixels,
            t.stride,
            pr.x,
            pr.y,
            pr.w,
            pr.h,
            dx1 - dx0,
            dy1 - dy0,
        );
    }

    return .{ .pixels = canvas, .width = width, .height = height };
}

fn solidTile(a: std.mem.Allocator, px: [4]u8, frame_w: u32, frame_h: u32) ![]u8 {
    const buf = try a.alloc(u8, @as(usize, frame_w) * frame_h * 4);
    for (0..frame_h) |y| {
        for (0..frame_w) |x| {
            @memcpy(buf[(y * frame_w + x) * 4 ..][0..4], &px);
        }
    }
    return buf;
}

fn pxAt(img: []const u8, stride: usize, x: usize, y: usize) [4]u8 {
    return img[y * stride + x * 4 ..][0..4].*;
}

test "stitch two scales with a transparent pocket" {
    const a = std.testing.allocator;
    // Tile A: logical (0,0,10x10) at scale 2 (20x20 frame), tile B:
    // logical (10,10,10x10) at scale 1 (10x10 frame), offset like a
    // bottom-aligned smaller monitor.
    const red = try solidTile(a, .{ 200, 0, 0, 255 }, 20, 20);
    defer a.free(red);
    const blue = try solidTile(a, .{ 0, 0, 200, 255 }, 10, 10);
    defer a.free(blue);
    const tiles = [_]Tile{
        .{ .pixels = red, .stride = 80, .frame_w = 20, .frame_h = 20, .logical = .{ .x = 0, .y = 0, .w = 10, .h = 10 } },
        .{ .pixels = blue, .stride = 40, .frame_w = 10, .frame_h = 10, .logical = .{ .x = 10, .y = 10, .w = 10, .h = 10 } },
    };
    // Global rect (5,5,15x15): spans both tiles plus two pockets.
    const img = try stitch(a, &tiles, .{ .x = 5, .y = 5, .w = 15, .h = 15 });
    defer a.free(img.pixels);
    // Common scale = max(2, 1) = 2 -> 30x30 canvas.
    try std.testing.expectEqual(@as(u32, 30), img.width);
    try std.testing.expectEqual(@as(u32, 30), img.height);
    const stride = @as(usize, img.width) * 4;
    try std.testing.expectEqual([4]u8{ 200, 0, 0, 255 }, pxAt(img.pixels, stride, 0, 0)); // A segment
    try std.testing.expectEqual([4]u8{ 200, 0, 0, 255 }, pxAt(img.pixels, stride, 9, 9)); // A segment edge
    try std.testing.expectEqual([4]u8{ 0, 0, 200, 255 }, pxAt(img.pixels, stride, 10, 10)); // B segment starts (seam)
    try std.testing.expectEqual([4]u8{ 0, 0, 200, 255 }, pxAt(img.pixels, stride, 29, 29)); // B segment
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, pxAt(img.pixels, stride, 29, 0)); // pocket TR
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, pxAt(img.pixels, stride, 0, 29)); // pocket BL
}

test "stitch rejects empty and uncovered selections" {
    const a = std.testing.allocator;
    const red = try solidTile(a, .{ 200, 0, 0, 255 }, 10, 10);
    defer a.free(red);
    const tiles = [_]Tile{
        .{ .pixels = red, .stride = 40, .frame_w = 10, .frame_h = 10, .logical = .{ .x = 0, .y = 0, .w = 10, .h = 10 } },
    };
    try std.testing.expectError(Error.InvalidSelection, stitch(a, &tiles, .{}));
    try std.testing.expectError(Error.InvalidSelection, stitch(a, &tiles, .{ .x = 100, .y = 100, .w = 5, .h = 5 }));
}
