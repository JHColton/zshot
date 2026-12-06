//! Capture pipeline: ask KWin for a screen via D-Bus and drain the pipe.
//!
//! KWin sends the D-Bus reply *before* its writer thread starts and the writer
//! uses a non-blocking pipe, so after the call returns we can simply read the
//! expected number of bytes (the writer unblocks as we drain).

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
    pixels_owned: bool = true,

    pub fn deinit(self: *Frame) void {
        self.a.free(self.screen);
        if (self.pixels_owned) self.a.free(self.pixels);
    }
};

pub const Error = bus.Error || error{
    PipeFailed,
    CaptureFailed,
    Timeout,
    ReadFailed,
};

pub const READ_TIMEOUT_MS: i64 = 10_000;

pub fn captureScreen(
    a: std.mem.Allocator,
    backend: bus.Backend,
    screen_name: []const u8,
    opts: bus.Options,
) Error!Frame {
    return captureImpl(a, backend, screen_name, opts);
}

pub fn captureActive(
    a: std.mem.Allocator,
    backend: bus.Backend,
    opts: bus.Options,
) Error!Frame {
    return captureImpl(a, backend, null, opts);
}

fn captureImpl(
    a: std.mem.Allocator,
    backend: bus.Backend,
    screen_name: ?[]const u8,
    opts: bus.Options,
) Error!Frame {
    const fds = csys.pipe() catch return Error.PipeFailed;
    var write_open = true;
    defer csys.close(fds[0]);
    defer if (write_open) csys.close(fds[1]);

    const reply = if (screen_name) |name|
        try backend.captureScreen(name, fds[1], opts)
    else
        try backend.captureActiveScreen(fds[1], opts);

    // KWin duplicated the fd; close ours so the reader sees EOF when it is done.
    csys.close(fds[1]);
    write_open = false;

    const bpp = bytesPerPixel(reply.format) orelse {
        log.err("unsupported KWin image format {d}", .{reply.format});
        return Error.CaptureFailed;
    };
    log.debug("KWin frame: {d}x{d} stride={d} format={d} bpp={d} scale={d:.2}", .{
        reply.width, reply.height, reply.stride, reply.format, bpp, reply.scale,
    });
    if (reply.stride < reply.width * bpp) {
        log.err("invalid stride {d}: {d}x{d} format {d} needs at least {d} bytes/row", .{
            reply.stride, reply.width, reply.height, reply.format, reply.width * bpp,
        });
        return Error.CaptureFailed;
    }

    const expected: usize = @as(usize, reply.stride) * reply.height;
    if (expected == 0 or expected > 512 * 1024 * 1024) {
        log.err("implausible frame size: {d}x{d} stride={d} => {d} bytes", .{
            reply.width, reply.height, reply.stride, expected,
        });
        return Error.CaptureFailed;
    }

    var pixels = try a.alloc(u8, expected);
    errdefer a.free(pixels);

    const start = csys.nowMs();
    const deadline = start + READ_TIMEOUT_MS;
    var off: usize = 0;
    while (off < expected) {
        const now = csys.nowMs();
        if (now >= deadline) return Error.Timeout;
        const remaining: i32 = @intCast(deadline - now);
        const ready = csys.waitReadable(fds[0], remaining) catch |e| switch (e) {
            error.Closed => false,
            else => return Error.ReadFailed,
        };
        if (!ready) {
            // EOF: the writer is gone. If we got a short frame, fail.
            break;
        }
        const n = csys.readFd(fds[0], pixels[off..]) catch return Error.ReadFailed;
        if (n == 0) break;
        off += n;
    }
    if (off != expected) {
        log.err("short capture: expected {d} bytes, got {d}", .{ expected, off });
        return Error.CaptureFailed;
    }
    if (log.verbose) {
        log.debug("captured {s} {d}x{d} stride {d} format {d} scale {d:.2} in {d} ms", .{
            reply.screen(), reply.width, reply.height, reply.stride, reply.format, reply.scale, csys.nowMs() - start,
        });
    }

    const screen = try a.dupe(u8, reply.screen());
    errdefer a.free(screen);

    // Normalize every supported KWin pixel format to 8-bit BGRA (Qt ARGB32
    // little-endian layout), which the overlay crop and PNG encoder expect.
    var stride: u32 = reply.stride;
    var format: u32 = reply.format;
    if (format != 4 and format != 5 and format != 6) {
        const converted = convertToBgra8(a, pixels, reply.width, reply.height, reply.stride, format) catch |e| {
            log.err("failed to convert KWin format {d}: {s}", .{ format, @errorName(e) });
            return Error.CaptureFailed;
        };
        a.free(pixels);
        pixels = converted;
        stride = reply.width * 4;
        format = 5;
        if (log.verbose) log.debug("converted KWin format {d} to BGRA8 ({d}x{d})", .{ reply.format, reply.width, reply.height });
    }

    return Frame{
        .a = a,
        .width = reply.width,
        .height = reply.height,
        .stride = stride,
        .format = format,
        .scale = reply.scale,
        .screen = screen,
        .pixels = pixels,
    };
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

fn convertToBgra8(
    a: std.mem.Allocator,
    src: []const u8,
    width: u32,
    height: u32,
    src_stride: u32,
    format: u32,
) ![]u8 {
    const bpp = bytesPerPixel(format) orelse return error.CaptureFailed;
    const dst_stride: usize = @as(usize, width) * 4;
    const dst = try a.alloc(u8, dst_stride * height);
    errdefer a.free(dst);

    const premultiplied = format == 18 or format == 27;
    const is16 = format == 25 or format == 26 or format == 27 or format == 28;

    var y: usize = 0;
    while (y < height) : (y += 1) {
        const srow = src[y * src_stride ..];
        const drow = dst[y * dst_stride ..];
        var x: usize = 0;
        while (x < width) : (x += 1) {
            const so = x * bpp;
            const do = x * 4;
            var r: u32 = 0;
            var g: u32 = 0;
            var b: u32 = 0;
            var alpha: u32 = 255;

            switch (format) {
                16, 17, 18 => {
                    // Qt RGBX8888/RGBA8888: byte-ordered R, G, B, A/X.
                    r = srow[so];
                    g = srow[so + 1];
                    b = srow[so + 2];
                    alpha = if (format == 16) 255 else srow[so + 3];
                },
                25, 26, 27 => {
                    // Qt RGBX64/RGBA64: halfword-ordered R, G, B, A/X.
                    r = std.mem.readInt(u16, srow[so..][0..2], .little);
                    g = std.mem.readInt(u16, srow[so + 2 ..][0..2], .little);
                    b = std.mem.readInt(u16, srow[so + 4 ..][0..2], .little);
                    alpha = if (format == 25) 65535 else std.mem.readInt(u16, srow[so + 6 ..][0..2], .little);
                },
                28 => {
                    // Grayscale16: one halfword per pixel.
                    const gray = std.mem.readInt(u16, srow[so..][0..2], .little);
                    r = gray;
                    g = gray;
                    b = gray;
                },
                13 => {
                    r = srow[so];
                    g = srow[so + 1];
                    b = srow[so + 2];
                },
                29 => {
                    b = srow[so];
                    g = srow[so + 1];
                    r = srow[so + 2];
                },
                else => return error.CaptureFailed,
            }

            if (premultiplied and alpha != 0 and alpha != 65535 and alpha != 255) {
                const max: u64 = if (is16) 65535 else 255;
                const al: u64 = alpha;
                r = @intCast(@min(max, (@as(u64, r) * max + al / 2) / al));
                g = @intCast(@min(max, (@as(u64, g) * max + al / 2) / al));
                b = @intCast(@min(max, (@as(u64, b) * max + al / 2) / al));
            }

            const r8: u8 = if (is16) @intCast((r + 128) / 257) else @intCast(r);
            const g8: u8 = if (is16) @intCast((g + 128) / 257) else @intCast(g);
            const b8: u8 = if (is16) @intCast((b + 128) / 257) else @intCast(b);
            const a8: u8 = if (is16) @intCast((alpha + 128) / 257) else @intCast(alpha);

            // Destination is Qt ARGB32 little-endian: B, G, R, A.
            drow[do] = b8;
            drow[do + 1] = g8;
            drow[do + 2] = r8;
            drow[do + 3] = a8;
        }
    }
    return dst;
}
