//! Capture pipeline: ask KWin for a screen via D-Bus and drain the pipe.
//!
//! KWin sends the D-Bus reply *before* its writer thread starts and the writer
//! uses a non-blocking pipe, so after the call returns we can simply read the
//! expected number of bytes (the writer unblocks as we drain).
//!
//! Capture is two-phase (`beginCapture` + `Capture.finish`) so callers that
//! already own a suitably sized buffer (the overlay's wl_shm pool) can drain
//! straight into it — one copy of the frame total, converted in place —
//! instead of allocating a heap frame and memcpy-ing it into the pool. The
//! convenience `captureScreen`/`captureActive` wrappers allocate the buffer.

const std = @import("std");
const csys = @import("../csys.zig");
const bus = @import("bus.zig");
const log = @import("../log.zig");

pub const Frame = struct {
    a: std.mem.Allocator,
    width: u32,
    height: u32,
    stride: u32,
    format: u32,
    scale: f64,
    screen: []u8,
    pixels: []u8,
    /// Full allocation backing `pixels` when `pixels_owned` (the pixel
    /// slice may be a shorter view after in-place conversion shrinks the
    /// source). Empty when the caller owns the destination buffer (e.g. a
    /// wl_shm pool drained into directly).
    storage: []u8 = &.{},
    pixels_owned: bool = true,

    pub fn deinit(self: *Frame) void {
        self.a.free(self.screen);
        if (self.pixels_owned) {
            self.a.free(if (self.storage.len > 0) self.storage else self.pixels);
        }
    }
};

pub const Error = bus.Error || error{
    PipeFailed,
    CaptureFailed,
    Timeout,
    ReadFailed,
};

pub const READ_TIMEOUT_MS: i64 = 10_000;

/// A capture whose D-Bus reply has arrived (dimensions known) but whose
/// pixels have not been drained yet. `finish` consumes it (the read fd is
/// always closed); call `abandon` instead if giving up before finishing.
pub const Capture = struct {
    reply: bus.Reply,
    read_fd: csys.fd_t,
    expected: usize,
    start_ms: i64,

    /// Bytes a destination buffer must hold: the raw source size, grown to
    /// the BGRA8 size when in-place conversion expands (3→4 or 2→4 bpp).
    pub fn capacity(self: *const Capture) usize {
        if (isDirectFormat(self.reply.format)) return self.expected;
        const converted = @as(usize, self.reply.width) * 4 * self.reply.height;
        return @max(self.expected, converted);
    }

    pub fn abandon(self: *Capture) void {
        csys.close(self.read_fd);
    }

    /// Drain the pipe into `dst` (length >= `capacity()`), converting to
    /// 8-bit BGRA in place when the source format needs it. The returned
    /// frame borrows `dst`; ownership stays with the caller.
    pub fn finish(self: *Capture, a: std.mem.Allocator, dst: []u8) Error!Frame {
        defer csys.close(self.read_fd);
        const reply = &self.reply;

        if (dst.len < self.capacity()) {
            log.err("capture destination too small: {d} < {d}", .{ dst.len, self.capacity() });
            return Error.CaptureFailed;
        }

        const pixels = dst[0..self.expected];
        const deadline = self.start_ms + READ_TIMEOUT_MS;
        var off: usize = 0;
        while (off < self.expected) {
            const now = csys.nowMs();
            if (now >= deadline) return Error.Timeout;
            const remaining: i32 = @intCast(deadline - now);
            const ready = csys.waitReadable(self.read_fd, remaining) catch |e| switch (e) {
                error.Closed => false,
                else => return Error.ReadFailed,
            };
            if (!ready) {
                // EOF: the writer is gone. If we got a short frame, fail.
                break;
            }
            const n = csys.readFd(self.read_fd, pixels[off..]) catch return Error.ReadFailed;
            if (n == 0) break;
            off += n;
        }
        if (off != self.expected) {
            log.err("short capture: expected {d} bytes, got {d}", .{ self.expected, off });
            return Error.CaptureFailed;
        }
        if (log.verbose) {
            log.debug("captured {s} {d}x{d} stride {d} format {d} scale {d:.2} in {d} ms", .{
                reply.screen(), reply.width, reply.height, reply.stride, reply.format, reply.scale, csys.nowMs() - self.start_ms,
            });
        }

        const screen = try a.dupe(u8, reply.screen());
        errdefer a.free(screen);

        // Normalize every supported KWin pixel format to 8-bit BGRA (Qt ARGB32
        // little-endian layout), which the overlay crop and PNG encoder expect.
        var stride: u32 = reply.stride;
        var format: u32 = reply.format;
        var pix_len = self.expected;
        if (!isDirectFormat(format)) {
            convertInPlace(dst, reply.width, reply.height, reply.stride, format) catch |e| {
                log.err("failed to convert KWin format {d}: {s}", .{ format, @errorName(e) });
                return Error.CaptureFailed;
            };
            stride = reply.width * 4;
            format = 5;
            pix_len = @as(usize, reply.width) * 4 * reply.height;
            if (log.verbose) log.debug("converted KWin format {d} to BGRA8 ({d}x{d})", .{ reply.format, reply.width, reply.height });
        }

        return .{
            .a = a,
            .width = reply.width,
            .height = reply.height,
            .stride = stride,
            .format = format,
            .scale = reply.scale,
            .screen = screen,
            .pixels = dst[0..pix_len],
            .pixels_owned = false,
        };
    }
};

/// Start a capture: create the pipe, make the D-Bus call, validate the
/// reply geometry. Pixels are not drained yet — see `Capture.finish`.
pub fn beginCapture(
    backend: bus.Backend,
    screen_name: ?[]const u8,
    opts: bus.Options,
) Error!Capture {
    const fds = csys.pipe() catch return Error.PipeFailed;
    errdefer csys.close(fds[0]);

    const reply = if (screen_name) |name|
        try backend.captureScreen(name, fds[1], opts)
    else
        try backend.captureActiveScreen(fds[1], opts);

    // KWin duplicated the fd; close ours so the reader sees EOF when it is done.
    csys.close(fds[1]);

    const bpp = bytesPerPixel(reply.format) orelse {
        log.err("unsupported KWin image format {d}", .{reply.format});
        csys.close(fds[0]);
        return Error.CaptureFailed;
    };
    log.debug("KWin frame: {d}x{d} stride={d} format={d} bpp={d} scale={d:.2}", .{
        reply.width, reply.height, reply.stride, reply.format, bpp, reply.scale,
    });
    if (reply.stride < reply.width * bpp) {
        log.err("invalid stride {d}: {d}x{d} format {d} needs at least {d} bytes/row", .{
            reply.stride, reply.width, reply.height, reply.format, reply.width * bpp,
        });
        csys.close(fds[0]);
        return Error.CaptureFailed;
    }

    const expected: usize = @as(usize, reply.stride) * reply.height;
    if (expected == 0 or expected > 512 * 1024 * 1024) {
        log.err("implausible frame size: {d}x{d} stride={d} => {d} bytes", .{
            reply.width, reply.height, reply.stride, expected,
        });
        csys.close(fds[0]);
        return Error.CaptureFailed;
    }

    return .{
        .reply = reply,
        .read_fd = fds[0],
        .expected = expected,
        .start_ms = csys.nowMs(),
    };
}

pub fn captureScreen(
    a: std.mem.Allocator,
    backend: bus.Backend,
    screen_name: []const u8,
    opts: bus.Options,
) Error!Frame {
    return captureVia(a, backend, screen_name, opts);
}

pub fn captureActive(
    a: std.mem.Allocator,
    backend: bus.Backend,
    opts: bus.Options,
) Error!Frame {
    return captureVia(a, backend, null, opts);
}

fn captureVia(
    a: std.mem.Allocator,
    backend: bus.Backend,
    screen_name: ?[]const u8,
    opts: bus.Options,
) Error!Frame {
    var cap = try beginCapture(backend, screen_name, opts);
    const buf = a.alloc(u8, cap.capacity()) catch {
        cap.abandon();
        return Error.OutOfMemory;
    };
    errdefer a.free(buf);
    var frame = try cap.finish(a, buf);
    frame.pixels_owned = true;
    frame.storage = buf;
    return frame;
}

fn isDirectFormat(format: u32) bool {
    // Qt Format_RGB32/ARGB32/ARGB32_Premultiplied: already BGRA8 bytes.
    return format == 4 or format == 5 or format == 6;
}

fn bytesPerPixel(format: u32) ?usize {
    return switch (format) {
        4, 5, 6 => 4, // Format_RGB32 / ARGB32 / ARGB32_Premultiplied
        13 => 3, // Format_RGB888
        16, 17, 18 => 4, // Format_RGBX8888 / RGBA8888 / RGBA8888_Premultiplied
        25, 26, 27 => 8, // Format_RGBX64 / RGBA64 / RGBA64_Premultiplied
        28 => 2, // Format_Grayscale16
        29 => 3, // Format_BGR888
        else => null,
    };
}

/// Exact `(v + 128) / 257` (round-to-nearest 16→8 bit) without division.
/// The result is the high byte, ±1 depending on the low byte; these
/// comptime tables hold the thresholds: below `down[hi]` the result is
/// `hi - 1`, at or above `up[hi]` it is `hi + 1`, in between it is `hi`.
/// (Exhaustively tested against the division for every u16 below.)
const scale16_down: [256]u16 = blk: {
    @setEvalBranchQuota(100_000);
    var t: [256]u16 = undefined;
    for (0..256, 0..) |hi, i| {
        var thr: u16 = 0;
        while (thr < 256 and (hi * 256 + thr + 128) / 257 < hi) : (thr += 1) {}
        t[i] = thr;
    }
    break :blk t;
};
const scale16_up: [256]u16 = blk: {
    @setEvalBranchQuota(100_000);
    var t: [256]u16 = undefined;
    for (0..256, 0..) |hi, i| {
        var thr: u16 = 256;
        for (0..256) |lo| {
            if ((hi * 256 + lo + 128) / 257 > hi) {
                thr = @intCast(lo);
                break;
            }
        }
        t[i] = thr;
    }
    break :blk t;
};

fn scale16to8(v: u16) u8 {
    const hi: usize = v >> 8;
    const lo: u16 = v & 0xff;
    if (lo >= scale16_up[hi]) return @intCast(hi + 1);
    if (lo < scale16_down[hi]) return @intCast(hi - 1);
    return @intCast(hi);
}

test "scale16to8 matches (v + 128) / 257 for every u16" {
    for (0..65536) |vi| {
        const v: u16 = @intCast(vi);
        const expected: u8 = @intCast((vi + 128) / 257);
        try std.testing.expectEqual(expected, scale16to8(v));
    }
}

/// Convert the frame at the start of `buf` to 8-bit BGRA in place.
/// `buf` must hold at least `max(src_stride*height, width*4*height)` bytes.
/// Same-size formats convert forward, shrinking formats (8→4 bpp) forward,
/// and expanding formats (3→4, 2→4 bpp) backward, so a pixel's bytes are
/// always held in registers before its destination bytes are written.
fn convertInPlace(buf: []u8, width: u32, height: u32, src_stride: u32, format: u32) Error!void {
    const w: usize = width;
    const h: usize = height;
    const dst_stride: usize = w * 4;

    switch (format) {
        16, 17 => { // RGBX8888 / RGBA8888: swap R and B, force or keep alpha.
            var y: usize = 0;
            while (y < h) : (y += 1) {
                const row = y * src_stride;
                var x: usize = 0;
                while (x < w) : (x += 1) {
                    const off = row + x * 4;
                    const px = std.mem.readInt(u32, buf[off..][0..4], .little);
                    const swapped = (px & 0x0000_ff00) | ((px >> 16) & 0xff) | ((px & 0xff) << 16);
                    const out_px = if (format == 16)
                        swapped | 0xff00_0000
                    else
                        swapped | (px & 0xff00_0000);
                    std.mem.writeInt(u32, buf[off..][0..4], out_px, .little);
                }
            }
        },
        18 => { // RGBA8888_Premultiplied
            var y: usize = 0;
            while (y < h) : (y += 1) {
                const row = y * src_stride;
                var x: usize = 0;
                while (x < w) : (x += 1) {
                    const off = row + x * 4;
                    var r: u32 = buf[off + 0];
                    var g: u32 = buf[off + 1];
                    var b: u32 = buf[off + 2];
                    const alpha: u32 = buf[off + 3];
                    if (alpha != 0 and alpha != 255) {
                        r = @min(255, (r * 255 + alpha / 2) / alpha);
                        g = @min(255, (g * 255 + alpha / 2) / alpha);
                        b = @min(255, (b * 255 + alpha / 2) / alpha);
                    }
                    buf[off + 0] = @intCast(b);
                    buf[off + 1] = @intCast(g);
                    buf[off + 2] = @intCast(r);
                    buf[off + 3] = @intCast(alpha);
                }
            }
        },
        25, 26 => { // RGBX64 / RGBA64, 8 -> 4 bpp forward.
            var y: usize = 0;
            while (y < h) : (y += 1) {
                const srow = y * src_stride;
                const drow = y * dst_stride;
                var x: usize = 0;
                while (x < w) : (x += 1) {
                    const so = srow + x * 8;
                    const doff = drow + x * 4;
                    const r16 = std.mem.readInt(u16, buf[so..][0..2], .little);
                    const g16 = std.mem.readInt(u16, buf[so + 2 ..][0..2], .little);
                    const b16 = std.mem.readInt(u16, buf[so + 4 ..][0..2], .little);
                    const a16 = std.mem.readInt(u16, buf[so + 6 ..][0..2], .little);
                    buf[doff + 0] = scale16to8(b16);
                    buf[doff + 1] = scale16to8(g16);
                    buf[doff + 2] = scale16to8(r16);
                    buf[doff + 3] = if (format == 25) 255 else scale16to8(a16);
                }
            }
        },
        27 => { // RGBA64_Premultiplied, 8 -> 4 bpp forward.
            var y: usize = 0;
            while (y < h) : (y += 1) {
                const srow = y * src_stride;
                const drow = y * dst_stride;
                var x: usize = 0;
                while (x < w) : (x += 1) {
                    const so = srow + x * 8;
                    const doff = drow + x * 4;
                    var r: u64 = std.mem.readInt(u16, buf[so..][0..2], .little);
                    var g: u64 = std.mem.readInt(u16, buf[so + 2 ..][0..2], .little);
                    var b: u64 = std.mem.readInt(u16, buf[so + 4 ..][0..2], .little);
                    const alpha: u64 = std.mem.readInt(u16, buf[so + 6 ..][0..2], .little);
                    if (alpha != 0 and alpha != 65535) {
                        r = @min(65535, (r * 65535 + alpha / 2) / alpha);
                        g = @min(65535, (g * 65535 + alpha / 2) / alpha);
                        b = @min(65535, (b * 65535 + alpha / 2) / alpha);
                    }
                    buf[doff + 0] = scale16to8(@intCast(b));
                    buf[doff + 1] = scale16to8(@intCast(g));
                    buf[doff + 2] = scale16to8(@intCast(r));
                    buf[doff + 3] = scale16to8(@intCast(alpha));
                }
            }
        },
        13 => { // RGB888 -> BGRA, expanding, backward.
            var y = h;
            while (y > 0) {
                y -= 1;
                var x = w;
                while (x > 0) {
                    x -= 1;
                    const so = y * src_stride + x * 3;
                    const r = buf[so + 0];
                    const g = buf[so + 1];
                    const b = buf[so + 2];
                    const doff = y * dst_stride + x * 4;
                    buf[doff + 0] = b;
                    buf[doff + 1] = g;
                    buf[doff + 2] = r;
                    buf[doff + 3] = 255;
                }
            }
        },
        29 => { // BGR888 -> BGRA, expanding, backward.
            var y = h;
            while (y > 0) {
                y -= 1;
                var x = w;
                while (x > 0) {
                    x -= 1;
                    const so = y * src_stride + x * 3;
                    const b = buf[so + 0];
                    const g = buf[so + 1];
                    const r = buf[so + 2];
                    const doff = y * dst_stride + x * 4;
                    buf[doff + 0] = b;
                    buf[doff + 1] = g;
                    buf[doff + 2] = r;
                    buf[doff + 3] = 255;
                }
            }
        },
        28 => { // Grayscale16 -> BGRA, expanding, backward.
            var y = h;
            while (y > 0) {
                y -= 1;
                var x = w;
                while (x > 0) {
                    x -= 1;
                    const so = y * src_stride + x * 2;
                    const gray = scale16to8(std.mem.readInt(u16, buf[so..][0..2], .little));
                    const doff = y * dst_stride + x * 4;
                    buf[doff + 0] = gray;
                    buf[doff + 1] = gray;
                    buf[doff + 2] = gray;
                    buf[doff + 3] = 255;
                }
            }
        },
        else => return Error.CaptureFailed,
    }
}
