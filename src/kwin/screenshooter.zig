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

    if (reply.stride < reply.width * 4) return Error.CaptureFailed;
    if (reply.format != 6 and reply.format != 5 and reply.format != 4) {
        log.err("unsupported KWin image format {d} (expected QImage ARGB32)", .{reply.format});
        return Error.CaptureFailed;
    }

    const expected: usize = @as(usize, reply.stride) * reply.height;
    if (expected == 0 or expected > 512 * 1024 * 1024) return Error.CaptureFailed;

    const pixels = try a.alloc(u8, expected);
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

    return Frame{
        .a = a,
        .width = reply.width,
        .height = reply.height,
        .stride = reply.stride,
        .format = reply.format,
        .scale = reply.scale,
        .screen = screen,
        .pixels = pixels,
    };
}
