//! Resample a BGRA region into a destination rectangle.
//!
//! Used when stitching a selection that spans outputs with different
//! scale factors: each output's native crop is resampled to the common
//! (highest) scale. Downscaling uses exact area averaging; upscaling uses
//! bilinear interpolation (the equivalent of Spectacle's smooth QPainter
//! scaling). A 1:1 copy is a plain row memcpy.

const std = @import("std");

pub const Error = error{InvalidRegion};

/// Resample the `sw`x`sh` BGRA region at (`sx`, `sy`) in `src` (row stride
/// `src_stride`) into the `dw`x`dh` rectangle at (`dst_x`, `dst_y`) in
/// `dst` (row stride `dst_stride`). All strides/sizes in bytes/pixels of
/// 4-byte BGRA pixels. The destination rectangle must fit in `dst`.
pub fn resampleBgra(
    dst: []u8,
    dst_stride: usize,
    dst_x: u32,
    dst_y: u32,
    src: []const u8,
    src_stride: usize,
    sx: u32,
    sy: u32,
    sw: u32,
    sh: u32,
    dw: u32,
    dh: u32,
) Error!void {
    if (sw == 0 or sh == 0) return Error.InvalidRegion;

    if (dw == sw and dh == sh) {
        for (0..sh) |row| {
            const soff = @as(usize, sy + @as(u32, @intCast(row))) * src_stride + @as(usize, sx) * 4;
            const doff = @as(usize, dst_y + @as(u32, @intCast(row))) * dst_stride + @as(usize, dst_x) * 4;
            @memcpy(dst[doff..][0..@as(usize, sw) * 4], src[soff..][0..@as(usize, sw) * 4]);
        }
        return;
    }

    if (dw <= sw and dh <= sh) {
        try areaAverage(dst, dst_stride, dst_x, dst_y, src, src_stride, sx, sy, sw, sh, dw, dh);
    } else {
        try bilinear(dst, dst_stride, dst_x, dst_y, src, src_stride, sx, sy, sw, sh, dw, dh);
    }
}

fn areaAverage(
    dst: []u8,
    dst_stride: usize,
    dst_x: u32,
    dst_y: u32,
    src: []const u8,
    src_stride: usize,
    sx: u32,
    sy: u32,
    sw: u32,
    sh: u32,
    dw: u32,
    dh: u32,
) Error!void {
    const swf: f64 = @floatFromInt(sw);
    const shf: f64 = @floatFromInt(sh);
    for (0..dh) |dy| {
        const fy0 = @as(f64, @floatFromInt(dy)) * shf / @as(f64, @floatFromInt(dh));
        const fy1 = @as(f64, @floatFromInt(dy + 1)) * shf / @as(f64, @floatFromInt(dh));
        const iy0: u32 = @intFromFloat(@floor(fy0));
        const iy1: u32 = @min(sh, @as(u32, @intFromFloat(@ceil(fy1))));
        for (0..dw) |dx| {
            const fx0 = @as(f64, @floatFromInt(dx)) * swf / @as(f64, @floatFromInt(dw));
            const fx1 = @as(f64, @floatFromInt(dx + 1)) * swf / @as(f64, @floatFromInt(dw));
            const ix0: u32 = @intFromFloat(@floor(fx0));
            const ix1: u32 = @min(sw, @as(u32, @intFromFloat(@ceil(fx1))));

            var acc: [4]f64 = .{ 0, 0, 0, 0 };
            var iy = iy0;
            while (iy < iy1) : (iy += 1) {
                const wy = @min(fy1, @as(f64, @floatFromInt(iy + 1))) - @max(fy0, @as(f64, @floatFromInt(iy)));
                if (wy <= 0) continue;
                var ix = ix0;
                while (ix < ix1) : (ix += 1) {
                    const wx = @min(fx1, @as(f64, @floatFromInt(ix + 1))) - @max(fx0, @as(f64, @floatFromInt(ix)));
                    if (wx <= 0) continue;
                    const weight = wx * wy;
                    const off = @as(usize, sy + iy) * src_stride + @as(usize, sx + ix) * 4;
                    for (0..4) |c| {
                        acc[c] += @as(f64, @floatFromInt(src[off + c])) * weight;
                    }
                }
            }
            const total = (fx1 - fx0) * (fy1 - fy0);
            const doff = @as(usize, dst_y + @as(u32, @intCast(dy))) * dst_stride + @as(usize, dst_x + @as(u32, @intCast(dx))) * 4;
            for (0..4) |c| {
                dst[doff + c] = @intFromFloat(@round(std.math.clamp(acc[c] / total, 0, 255)));
            }
        }
    }
}

fn bilinear(
    dst: []u8,
    dst_stride: usize,
    dst_x: u32,
    dst_y: u32,
    src: []const u8,
    src_stride: usize,
    sx: u32,
    sy: u32,
    sw: u32,
    sh: u32,
    dw: u32,
    dh: u32,
) Error!void {
    // 16.16 fixed-point coordinates/weights: integer-only inner loop
    // (per-pixel f64 cost ~130 ms on a 1080p->3360x1890 upscale; this is
    // several times faster and bit-exact for power-of-two fractions).
    const FRAC: i64 = 65536;
    const step_x: i64 = @intCast((@as(u128, sw) << 16) / dw);
    const step_y: i64 = @intCast((@as(u128, sh) << 16) / dh);

    var cy: i64 = @divTrunc(step_y, 2) - @divTrunc(FRAC, 2);
    for (0..dh) |dy| {
        defer cy += step_y;
        const cy_c = std.math.clamp(cy, 0, (@as(i64, @intCast(sh - 1))) * FRAC);
        const iy0: u32 = @intCast(@as(u64, @intCast(cy_c >> 16)));
        const iy1: u32 = @min(sh - 1, iy0 + 1);
        const ty: u64 = @intCast(cy_c & 0xffff);

        var cx: i64 = @divTrunc(step_x, 2) - @divTrunc(FRAC, 2);
        for (0..dw) |dx| {
            defer cx += step_x;
            const cx_c = std.math.clamp(cx, 0, (@as(i64, @intCast(sw - 1))) * FRAC);
            const ix0: u32 = @intCast(@as(u64, @intCast(cx_c >> 16)));
            const ix1: u32 = @min(sw - 1, ix0 + 1);
            const tx: u64 = @intCast(cx_c & 0xffff);

            const FRACU: u64 = 65536;
            const corners = [_]struct { x: u32, y: u32, w: u64 }{
                .{ .x = ix0, .y = iy0, .w = (FRACU - tx) * (FRACU - ty) },
                .{ .x = ix1, .y = iy0, .w = tx * (FRACU - ty) },
                .{ .x = ix0, .y = iy1, .w = (FRACU - tx) * ty },
                .{ .x = ix1, .y = iy1, .w = tx * ty },
            };
            var acc: [4]u64 = .{ 0, 0, 0, 0 };
            for (corners) |cn| {
                if (cn.w == 0) continue;
                const off = @as(usize, sy + cn.y) * src_stride + @as(usize, sx + cn.x) * 4;
                for (0..4) |c| {
                    acc[c] += @as(u64, src[off + c]) * cn.w;
                }
            }
            const doff = @as(usize, dst_y + @as(u32, @intCast(dy))) * dst_stride + @as(usize, dst_x + @as(u32, @intCast(dx))) * 4;
            for (0..4) |c| {
                dst[doff + c] = @intCast(@min(@as(u64, 255), (acc[c] + (1 << 31)) >> 32));
            }
        }
    }
}

fn grayPx(v: u8) [4]u8 {
    return .{ v, v, v, 255 };
}

test "identity copy respects source and destination strides/offsets" {
    const a = std.testing.allocator;
    // 4x2 source, stride 20 (padding), region at (1,0) size 2x2.
    const src = try a.alloc(u8, 20 * 2);
    defer a.free(src);
    @memset(src, 0xee);
    for (0..2) |y| {
        for (0..4) |x| {
            const v: u8 = @intCast(y * 4 + x);
            @memcpy(src[(y * 20 + x * 4)..][0..4], &grayPx(v * 10));
        }
    }
    const dst = try a.alloc(u8, 16 * 4);
    defer a.free(dst);
    @memset(dst, 0);
    try resampleBgra(dst, 16, 1, 1, src, 20, 1, 0, 2, 2, 2, 2);
    // dst pixel (1,1) = src (1,0) = 10; dst (2,2) = src (2,1) = 60.
    try std.testing.expectEqual(grayPx(10), dst[(1 * 16 + 1 * 4)..][0..4].*);
    try std.testing.expectEqual(grayPx(60), dst[(2 * 16 + 2 * 4)..][0..4].*);
}

test "downscale averages exactly" {
    const a = std.testing.allocator;
    const src = [_]u8{ 0,0,0,255, 64,64,64,255, 128,128,128,255, 255,255,255,255 };
    const dst = try a.alloc(u8, 2 * 4);
    defer a.free(dst);
    try resampleBgra(dst, 8, 0, 0, &src, 16, 0, 0, 4, 1, 2, 1);
    try std.testing.expectEqual(grayPx(32), dst[0..4].*);
    try std.testing.expectEqual(grayPx(192), dst[4..8].*);
}

test "upscale interpolates bilinearly" {
    const a = std.testing.allocator;
    const src = [_]u8{ 0,0,0,255, 255,255,255,255 };
    const dst = try a.alloc(u8, 4 * 4);
    defer a.free(dst);
    try resampleBgra(dst, 16, 0, 0, &src, 8, 0, 0, 2, 1, 4, 1);
    const expect = [_]u8{ 0, 64, 191, 255 };
    for (expect, 0..) |v, i| {
        try std.testing.expectEqual(grayPx(v), dst[(i * 4)..][0..4].*);
    }
}

test "solid color is invariant under any resampling" {
    const a = std.testing.allocator;
    const src = try a.alloc(u8, 8 * 8 * 4);
    defer a.free(src);
    for (0..64) |i| @memcpy(src[i * 4 ..][0..4], &grayPx(77));
    const dst = try a.alloc(u8, 5 * 3 * 4);
    defer a.free(dst);
    try resampleBgra(dst, 20, 0, 0, src, 32, 0, 0, 8, 8, 5, 3);
    for (0..15) |i| {
        try std.testing.expectEqual(grayPx(77), dst[(i * 4)..][0..4].*);
    }
}
