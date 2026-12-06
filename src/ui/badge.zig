//! Live selection-size badge rendered with the embedded 8x8 bitmap font.
//!
//! The badge is a single fixed-size ARGB8888 buffer per output; on each update
//! we repaint the used area and let wp_viewport crop it, so no buffer churn.

const std = @import("std");
const shm = @import("../wl/shm.zig");
const client = @import("../wl/client.zig");
const font = @import("font.zig");

pub const max_width: u32 = 512;
pub const max_height: u32 = 64;

pub const TextRect = struct { w: u32, h: u32 };

pub const Badge = struct {
    pool: *shm.Pool,
    buffer: u32,
    map: []align(std.heap.page_size_min) u8,
    stride: u32,

    pub fn init(a: std.mem.Allocator, c: *client.Client) !*Badge {
        const pool = try shm.createPool(a, c, max_width * max_height * 4);
        const buffer = try shm.createBuffer(a, c, pool.id, 0, max_width, max_height, max_width * 4, 0);
        const self = try a.create(Badge);
        self.* = .{
            .pool = pool,
            .buffer = buffer,
            .map = pool.map,
            .stride = max_width * 4,
        };
        return self;
    }

    pub fn deinit(self: *Badge) void {
        self.pool.deinit();
    }

    /// Paint `text` at integer device scale `s`, returning the used area in
    /// device pixels. The caller crops with wp_viewport.
    pub fn render(self: *Badge, text: []const u8, s_in: i32) TextRect {
        return paint(self.map, self.stride, text, s_in);
    }
};

/// Paint text into an ARGB8888 (premultiplied) buffer. Exposed for tests.
pub fn paint(map: []u8, stride: usize, text: []const u8, s_in: i32) TextRect {
    const s: i32 = @max(1, s_in);
    const pad: i32 = 4 * s;
    const glyph_w: i32 = @as(i32, font.width) * s;
    const glyph_h: i32 = @as(i32, font.height) * s;

    var max_chars: usize = text.len;
    const available = @as(i32, max_width) - 2 * pad;
    if (available <= 0) return .{ .w = 0, .h = 0 };
    const fit_chars: usize = @intCast(@divTrunc(available, @max(glyph_w, 1)));
    if (max_chars > fit_chars) max_chars = fit_chars;

    const used_w: u32 = @intCast(@as(i32, @intCast(max_chars)) * glyph_w + 2 * pad);
    const used_h: u32 = @intCast(glyph_h + 2 * pad);
    if (used_w == 0 or used_h == 0) return .{ .w = 0, .h = 0 };
    if (used_w > max_width or used_h > max_height) return .{ .w = 0, .h = 0 };

    // Clear and paint background (premultiplied ARGB8888).
    const used_bytes = @as(usize, used_w) * 4;
    var row: u32 = 0;
    while (row < used_h) : (row += 1) {
        const off = @as(usize, row) * stride;
        var i: usize = 0;
        while (i < used_bytes) : (i += 4) {
            // Premultiplied ARGB8888: (14,16,20) at 80% opacity.
            map[off + i + 0] = 11; // B
            map[off + i + 1] = 13; // G
            map[off + i + 2] = 16; // R
            map[off + i + 3] = 205; // A
        }
    }

    var cx: i32 = pad;
    for (text[0..max_chars]) |ch| {
        if (font.glyph(ch)) |g| {
            var gy: usize = 0;
            while (gy < 8) : (gy += 1) {
                const bits = g[gy];
                var gx: usize = 0;
                while (gx < 8) : (gx += 1) {
                    if ((bits >> @intCast(gx)) & 1 == 0) continue;
                    var py: i32 = 0;
                    while (py < s) : (py += 1) {
                        const y = @as(i32, pad) + @as(i32, @intCast(gy)) * s + py;
                        const yoff = @as(usize, @intCast(y)) * stride;
                        var px: i32 = 0;
                        while (px < s) : (px += 1) {
                            const x = cx + @as(i32, @intCast(gx)) * s + px;
                            const off = yoff + @as(usize, @intCast(x)) * 4;
                            map[off + 0] = 255;
                            map[off + 1] = 255;
                            map[off + 2] = 255;
                            map[off + 3] = 255;
                        }
                    }
                }
            }
        }
        cx += glyph_w;
    }
    return .{ .w = used_w, .h = used_h };
}

test "badge renders used area and glyph pixels" {
    const a = std.testing.allocator;
    const map = try a.alloc(u8, max_width * max_height * 4);
    defer a.free(map);
    @memset(map, 0);

    const r = paint(map, max_width * 4, "12", 1);
    try std.testing.expectEqual(@as(u32, 24), r.w);
    try std.testing.expectEqual(@as(u32, 16), r.h);
    // Background corner is painted with alpha 205.
    try std.testing.expectEqual(@as(u8, 205), map[3]);
    // Some text pixel is opaque white.
    var found = false;
    var i: usize = 0;
    while (i < @as(usize, r.h) * max_width * 4) : (i += 4) {
        if (map[i] == 255 and map[i + 1] == 255 and map[i + 2] == 255) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

test "badge truncates oversized text" {
    const a = std.testing.allocator;
    const map = try a.alloc(u8, max_width * max_height * 4);
    defer a.free(map);
    @memset(map, 0);
    const r = paint(map, max_width * 4, "this text is much too long to fit on the badge", 3);
    try std.testing.expect(r.w > 0 and r.w <= max_width);
    try std.testing.expect(r.h > 0 and r.h <= max_height);
}
