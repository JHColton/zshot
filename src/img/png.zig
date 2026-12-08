//! Minimal PNG encoder (8-bit RGB/RGBA). Compression uses the system zlib
//! when available (runtime-loaded, like libsystemd for sd-bus) and falls
//! back to std.compress.flate otherwise; both run at level 4.
//!
//! Screenshots are opaque, so the default is color type 2 (truecolor, no
//! alpha) which is smaller than RGBA and accepted by every clipboard
//! consumer. `encodeBgraRegionRgba` emits color type 6 for images that
//! contain transparency (multi-output stitches with pocket areas).
//!
//! Each scanline is filtered with whichever of Up/Sub/None gives the
//! lowest sum of absolute signed bytes (the usual PNG heuristic). Paeth
//! was measured and rejected: its branchy per-byte predictor costs more
//! encode time (~125 ms on a 4K frame in ReleaseSafe) than its small
//! additional size win is worth on the interactive hotkey path, whereas
//! Sub/Up are single subtracts. Filtering is the main size lever for
//! DEFLATE on screen content — flat areas and repeated rows collapse to
//! near-zero runs (measured: ~90% smaller on text-heavy 4K frames, ~35%
//! on photo content) — while DEFLATE stays at level 4. With std-flate
//! that filtering cost ~2x encode time on full frames; the system zlib
//! path compresses filtered data ~2x faster than std-flate at similar
//! sizes, more than recovering it.

const std = @import("std");

pub const Error = error{ OutOfMemory, EncodeFailed };

/// Encode a BGRA (little-endian ARGB32) region as PNG (color type 2).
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
    return encodeRegion(a, src, src_stride, x, y, w, h, false);
}

/// Like `encodeBgraRegion` but color type 6 (RGBA): alpha is preserved,
/// which transparent (pocket) pixels in stitched multi-output images need.
pub fn encodeBgraRegionRgba(
    a: std.mem.Allocator,
    src: []const u8,
    src_stride: usize,
    x: u32,
    y: u32,
    w: u32,
    h: u32,
) ![]u8 {
    return encodeRegion(a, src, src_stride, x, y, w, h, true);
}

fn encodeRegion(
    a: std.mem.Allocator,
    src: []const u8,
    src_stride: usize,
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    include_alpha: bool,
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

    const channels: usize = if (include_alpha) 4 else 3;
    const row_bytes = uw * channels;
    const rgb = try a.alloc(u8, row_bytes);
    defer a.free(rgb);
    const prev = try a.alloc(u8, row_bytes);
    defer a.free(prev);
    @memset(prev, 0);
    const cand = try a.alloc(u8, row_bytes);
    defer a.free(cand);
    const best = try a.alloc(u8, row_bytes);
    defer a.free(best);

    // Filtered scanlines for the whole region, then one-shot compression.
    // Page-allocated (not the caller's arena) so it is returned to the OS
    // before returning — the clipboard fork child must not inherit it.
    const page_a = std.heap.page_allocator;
    const filtered = try page_a.alloc(u8, (row_bytes + 1) * uh);
    defer page_a.free(filtered);

    var row: usize = 0;
    while (row < uh) : (row += 1) {
        const src_off = (uy + row) * src_stride + ux * bytes_per_px;
        const srow = src[src_off .. src_off + uw * bytes_per_px];
        var i: usize = 0;
        while (i < uw) : (i += 1) {
            const b = srow[i * 4 + 0];
            const g = srow[i * 4 + 1];
            const r = srow[i * 4 + 2];
            rgb[i * channels + 0] = r;
            rgb[i * channels + 1] = g;
            rgb[i * channels + 2] = b;
            if (include_alpha) rgb[i * channels + 3] = srow[i * 4 + 3];
        }

        // Up first (repeated rows score ~0 and prune the rest via the
        // early-exit limit), then Sub, then None.
        var best_kind: Filter = .up;
        var best_score = filterUp(rgb, prev, best, std.math.maxInt(u64));
        const sub_score = filterSub(rgb, cand, best_score, channels);
        if (sub_score < best_score) {
            best_score = sub_score;
            best_kind = .sub;
            @memcpy(best, cand);
        }
        if (scoreBytes(rgb, best_score) < best_score) {
            best_kind = .none;
            @memcpy(best, rgb);
        }

        const frow = filtered[row * (row_bytes + 1) ..][0..(row_bytes + 1)];
        frow[0] = @intFromEnum(best_kind);
        @memcpy(frow[1..], best);
        @memcpy(prev, rgb);
    }

    const comp = try compressFiltered(filtered);
    defer page_a.free(comp.storage);
    const idat = comp.data;

    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(a);

    try png.appendSlice(a, &[_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a });
    {
        var ihdr: [13]u8 = undefined;
        std.mem.writeInt(u32, ihdr[0..4], w, .big);
        std.mem.writeInt(u32, ihdr[4..8], h, .big);
        ihdr[8] = 8; // bit depth
        ihdr[9] = if (include_alpha) 6 else 2; // color type: RGBA / truecolor
        ihdr[10] = 0; // compression
        ihdr[11] = 0; // filter
        ihdr[12] = 0; // interlace
        try writeChunk(&png, a, "IHDR", &ihdr);
    }
    try writeChunk(&png, a, "IDAT", idat);
    try writeChunk(&png, a, "IEND", &.{});

    return png.toOwnedSlice(a);
}

const Compressed = struct {
    data: []const u8,
    /// Allocation to free via page_allocator (may be longer than `data`
    /// for the zlib path, whose output buffer is compressBound-sized).
    storage: []u8,
};

const FnCompressBound = *const fn (source_len: c_ulong) callconv(.c) c_ulong;
const FnCompress2 = *const fn (
    dest: [*]u8,
    dest_len: *c_ulong,
    source: [*]const u8,
    source_len: c_ulong,
    level: c_int,
) callconv(.c) c_int;

/// Compress filtered scanlines as a zlib stream. Preferred path is the
/// system zlib (`libz.so.1`, loaded at runtime like libsystemd for sd-bus):
/// its deflate is several times faster than std.compress.flate on filtered
/// screenshot data at the same level. Falls back to std flate when libz or
/// its symbols are unavailable, or if compress2 reports an error.
fn compressFiltered(filtered: []const u8) !Compressed {
    const page_a = std.heap.page_allocator;

    var lib_opt: ?std.DynLib = std.DynLib.open("libz.so.1") catch null;
    if (lib_opt) |*lib| {
        defer lib.close();
        if (lib.lookup(FnCompressBound, "compressBound")) |bound_fn| {
            if (lib.lookup(FnCompress2, "compress2")) |comp_fn| {
                const bound = bound_fn(@intCast(filtered.len));
                if (bound > 0) {
                    if (page_a.alloc(u8, bound)) |buf| {
                        var blen: c_ulong = bound;
                        const rc = comp_fn(buf.ptr, &blen, filtered.ptr, @intCast(filtered.len), 4);
                        if (rc == 0) {
                            return .{ .data = buf[0..@as(usize, @intCast(blen))], .storage = buf };
                        }
                        page_a.free(buf);
                    } else |_| {}
                }
            }
        }
    }

    var compressed = std.Io.Writer.Allocating.initCapacity(page_a, 64 * 1024) catch return Error.OutOfMemory;
    errdefer compressed.deinit();
    const history = try page_a.alloc(u8, std.compress.flate.max_window_len);
    defer page_a.free(history);
    const flate = try page_a.create(std.compress.flate.Compress);
    defer page_a.destroy(flate);
    flate.* = try std.compress.flate.Compress.init(&compressed.writer, history, .zlib, .level_4);
    flate.writer.writeAll(filtered) catch return Error.OutOfMemory;
    flate.finish() catch return Error.OutOfMemory;
    const idat = try compressed.toOwnedSlice();
    return .{ .data = idat, .storage = idat };
}

// PNG filter type numbers on the wire: 3 is Average and 4 is Paeth, which
// we never emit (see the module comment for why Paeth is not worth it here).
const Filter = enum(u8) { none = 0, sub = 1, up = 2 };

/// Sum of absolute values of the bytes interpreted as signed — the standard
/// PNG filter heuristic (values near 0 compress best). Stops early once the
/// score reaches `limit`, returning the partial score (>= limit).
fn scoreBytes(buf: []const u8, limit: u64) u64 {
    var score: u64 = 0;
    for (buf) |byte| {
        score += @abs(@as(i8, @bitCast(byte)));
        if (score >= limit) return score;
    }
    return score;
}

/// Up-filter `rgb` into `out`, returning its heuristic score. Aborts early
/// (returning a score >= limit, with `out` partially written and discarded
/// by the caller) once the score reaches `limit`, since such a candidate
/// can no longer win. The zipped-slice loop keeps bounds checks out of the
/// inner loop in ReleaseSafe builds.
fn filterUp(rgb: []const u8, prev: []const u8, out: []u8, limit: u64) u64 {
    var score: u64 = 0;
    for (rgb, prev, out) |byte, up_byte, *dest| {
        const filtered = byte -% up_byte;
        dest.* = filtered;
        score += @abs(@as(i8, @bitCast(filtered)));
        if (score >= limit) return score;
    }
    return score;
}

/// Sub-filter `rgb` into `out` (3 bytes/px: predictor is the byte 3 back),
/// returning its heuristic score with the same early-exit contract.
fn filterSub(rgb: []const u8, out: []u8, limit: u64, bpp: usize) u64 {
    var score: u64 = 0;
    const head = @min(rgb.len, bpp);
    for (0..head) |i| {
        out[i] = rgb[i];
        score += @abs(@as(i8, @bitCast(rgb[i])));
        if (score >= limit) return score;
    }
    for (rgb[bpp..], rgb[0 .. rgb.len - bpp], out[bpp..]) |byte, left, *dest| {
        const filtered = byte -% left;
        dest.* = filtered;
        score += @abs(@as(i8, @bitCast(filtered)));
        if (score >= limit) return score;
    }
    return score;
}

inline fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const p: i32 = @as(i32, a) + @as(i32, b) - @as(i32, c);
    const pa = @abs(p - @as(i32, a));
    const pb = @abs(p - @as(i32, b));
    const pc = @abs(p - @as(i32, c));
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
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

    // Inflate IDAT, unfilter, and check the RGB pixels round-trip. Row 1
    // scores best with Sub filtering (filter 1).
    const decoded = try inflateAndUnfilter(a, png, 2, 2, 3);
    defer a.free(decoded.rgb);
    defer a.free(decoded.filters);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255 }, decoded.rgb);
    try std.testing.expectEqual(@as(u8, 1), decoded.filters[1]);
}

test "adaptive filters round-trip a gradient" {
    const a = std.testing.allocator;
    const w = 32;
    const h = 16;
    const src = try a.alloc(u8, w * h * 4);
    defer a.free(src);
    const expected = try a.alloc(u8, w * h * 3);
    defer a.free(expected);
    for (0..h) |y| {
        for (0..w) |x| {
            const r: u8 = @intCast(x * 8);
            const g: u8 = @intCast(y * 16);
            const b: u8 = @intCast((x + y) * 4);
            const so = (y * w + x) * 4;
            src[so + 0] = b;
            src[so + 1] = g;
            src[so + 2] = r;
            src[so + 3] = 255;
            const doff = (y * w + x) * 3;
            expected[doff + 0] = r;
            expected[doff + 1] = g;
            expected[doff + 2] = b;
        }
    }
    const png = try encodeBgraRegion(a, src, w * 4, 0, 0, w, h);
    defer a.free(png);
    const decoded = try inflateAndUnfilter(a, png, w, h, 3);
    defer a.free(decoded.rgb);
    defer a.free(decoded.filters);
    try std.testing.expectEqualSlices(u8, expected, decoded.rgb);
    var any_filtered = false;
    for (decoded.filters) |f| {
        if (f != 0) any_filtered = true;
    }
    try std.testing.expect(any_filtered);
}

test "RGBA encode preserves alpha and uses color type 6" {
    const a = std.testing.allocator;
    // BGRA source: opaque red-ish, then fully transparent black.
    const src = [_]u8{ 30, 20, 10, 40, 0, 0, 0, 0 };
    const png = try encodeBgraRegionRgba(a, &src, 8, 0, 0, 2, 1);
    defer a.free(png);
    try std.testing.expectEqual(@as(u8, 6), png[25]); // IHDR color type
    const decoded = try inflateAndUnfilter(a, png, 2, 1, 4);
    defer a.free(decoded.rgb);
    defer a.free(decoded.filters);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 20, 30, 40, 0, 0, 0, 0 }, decoded.rgb);
}

/// Test helper: inflate the (single) IDAT chunk and undo PNG row filters.
/// Caller owns both returned slices.
fn inflateAndUnfilter(a: std.mem.Allocator, png: []const u8, w: usize, h: usize, bpp: usize) !struct { rgb: []u8, filters: []u8 } {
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

    const row_bytes = w * bpp;
    const raw = try a.alloc(u8, (row_bytes + 1) * h);
    defer a.free(raw);
    var input = std.Io.Reader.fixed(idat.?);
    var history: [std.compress.flate.max_window_len]u8 = undefined;
    var dec = std.compress.flate.Decompress.init(&input, .zlib, &history);
    try dec.reader.readSliceAll(raw);

    const rgb = try a.alloc(u8, row_bytes * h);
    errdefer a.free(rgb);
    const filters = try a.alloc(u8, h);
    errdefer a.free(filters);
    for (0..h) |y| {
        const raw_row = raw[y * (row_bytes + 1) ..][0..(row_bytes + 1)];
        const filt = raw_row[0];
        filters[y] = filt;
        const row = rgb[y * row_bytes ..][0..row_bytes];
        const prev_row = if (y == 0) &[_]u8{} else rgb[(y - 1) * row_bytes ..][0..row_bytes];
        for (row, raw_row[1..], 0..) |*dest, fbyte, i| {
            const left: u8 = if (i >= bpp) row[i - bpp] else 0;
            const up: u8 = if (prev_row.len == 0) 0 else prev_row[i];
            const up_left: u8 = if (i >= bpp and prev_row.len != 0) prev_row[i - bpp] else 0;
            const pred: u8 = switch (filt) {
                0 => 0,
                1 => left,
                2 => up,
                3 => @intCast((@as(u16, left) + @as(u16, up)) / 2),
                4 => paethPredictor(left, up, up_left),
                else => return error.EncodeFailed,
            };
            dest.* = fbyte +% pred;
        }
    }
    return .{ .rgb = rgb, .filters = filters };
}
