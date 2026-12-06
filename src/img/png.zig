//! Minimal PNG encoder (8-bit RGB, filter 0) built on std.compress.flate.
//!
//! Screenshots are opaque, so we emit color type 2 (truecolor, no alpha) which
//! is smaller than RGBA and accepted by every clipboard consumer.

const std = @import("std");

pub const Error = error{ OutOfMemory, EncodeFailed };

/// Encode a BGRA (little-endian ARGB32) region as PNG.
/// `src_stride` is in bytes. The region must be inside the source image.
pub fn encodeBgraRegion(
    a: std.mem.Allocator,
    src: []const u8,
    src_stride: usize,
    x: u32,
    y: u32,
    w: u32,
    h: u32,
) ![]u8 {
    if (w == 0 or h == 0) return Error.EncodeFailed;
    const bytes_per_px: usize = 4;
    const ux: usize = x;
    const uy: usize = y;
    const uw: usize = w;
    const uh: usize = h;
    if (src_stride < uw * bytes_per_px) return Error.EncodeFailed;
    if (uy + uh > src.len / @max(src_stride, 1)) return Error.EncodeFailed;
    if (ux + uw > src_stride / bytes_per_px) return Error.EncodeFailed;

    // Compress the filtered scanlines first.
    var compressed = std.Io.Writer.Allocating.initCapacity(a, 64 * 1024) catch return Error.OutOfMemory;
    var compressed_owned = false;
    defer if (!compressed_owned) compressed.deinit();

    const history = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(history);
    const flate = try a.create(std.compress.flate.Compress);
    defer a.destroy(flate);
    flate.* = try std.compress.flate.Compress.init(
        &compressed.writer,
        history,
        .zlib,
        .level_4,
    );

    const row_bytes = uw * 3;
    const rgb = try a.alloc(u8, row_bytes);
    defer a.free(rgb);

    var row: usize = 0;
    while (row < uh) : (row += 1) {
        try flate.writer.writeByte(0); // filter: None
        const src_off = (uy + row) * src_stride + ux * bytes_per_px;
        const srow = src[src_off .. src_off + uw * bytes_per_px];
        var i: usize = 0;
        while (i < uw) : (i += 1) {
            const b = srow[i * 4 + 0];
            const g = srow[i * 4 + 1];
            const r = srow[i * 4 + 2];
            rgb[i * 3 + 0] = r;
            rgb[i * 3 + 1] = g;
            rgb[i * 3 + 2] = b;
        }
        try flate.writer.writeAll(rgb);
    }
    try flate.finish();

    const idat = try compressed.toOwnedSlice();
    compressed_owned = true;
    defer a.free(idat);

    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(a);

    try png.appendSlice(a, &[_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a });
    {
        var ihdr: [13]u8 = undefined;
        std.mem.writeInt(u32, ihdr[0..4], w, .big);
        std.mem.writeInt(u32, ihdr[4..8], h, .big);
        ihdr[8] = 8; // bit depth
        ihdr[9] = 2; // color type: truecolor
        ihdr[10] = 0; // compression
        ihdr[11] = 0; // filter
        ihdr[12] = 0; // interlace
        try writeChunk(&png, a, "IHDR", &ihdr);
    }
    try writeChunk(&png, a, "IDAT", idat);
    try writeChunk(&png, a, "IEND", &.{});

    return png.toOwnedSlice(a);
}

fn writeChunk(out: *std.ArrayList(u8), a: std.mem.Allocator, kind: []const u8, data: []const u8) !void {
    std.debug.assert(kind.len == 4);
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(a, &len);

    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);

    try out.appendSlice(a, kind[0..4]);
    try out.appendSlice(a, data);

    var c: [4]u8 = undefined;
    std.mem.writeInt(u32, &c, crc.final(), .big);
    try out.appendSlice(a, &c);
}

test "encode a 2x2 bgra image" {
    const a = std.testing.allocator;
    // row 0: red, green; row 1: blue, white (BGRA bytes)
    const src = [_]u8{
        0,   0, 255, 255, 0,   255, 0,   255,
        255, 0, 0,   255, 255, 255, 255, 255,
    };
    const png = try encodeBgraRegion(a, &src, 8, 0, 0, 2, 2);
    defer a.free(png);

    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a }, png[0..8]);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, png[16..20], .big));
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, png[20..24], .big));
    try std.testing.expectEqual(@as(u8, 8), png[24]);
    try std.testing.expectEqual(@as(u8, 2), png[25]);

    // Find IDAT and inflate it.
    var off: usize = 8;
    var idat: ?[]const u8 = null;
    while (off + 12 <= png.len) {
        const len = std.mem.readInt(u32, png[off..][0..4], .big);
        const kind = png[off + 4 .. off + 8];
        if (std.mem.eql(u8, kind, "IDAT")) {
            idat = png[off + 8 .. off + 8 + len];
            break;
        }
        off += 12 + len;
    }
    try std.testing.expect(idat != null);

    var input = std.Io.Reader.fixed(idat.?);
    var history: [std.compress.flate.max_window_len]u8 = undefined;
    var dec = std.compress.flate.Decompress.init(&input, .zlib, &history);
    var raw_buf: [14]u8 = undefined;
    try dec.reader.readSliceAll(&raw_buf);
    const raw = &raw_buf;

    // 2 rows of (filter byte + 3 bytes per pixel)
    try std.testing.expectEqual(@as(usize, 2 * (1 + 6)), raw.len);
    try std.testing.expectEqual(@as(u8, 0), raw[0]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0, 0, 255, 0 }, raw[1..7]);
    try std.testing.expectEqual(@as(u8, 0), raw[7]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 255, 255, 255, 255 }, raw[8..14]);
}
