//! Debug helper: encode a tiny PNG to /tmp/zshot-probe.png for external
//! validation (Pillow/ImageMagick). Not part of the zshot binary.
const std = @import("std");
const png = @import("png");

extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
extern "c" fn close(fd: c_int) c_int;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 4x2 BGRA: red, green, blue, white / black, gray, yellow, cyan
    const src = [_]u8{
        0, 0, 255, 255, 0,   255, 0,   255, 255, 0,   0,   255, 255, 255, 255, 255,
        0, 0, 0,   255, 128, 128, 128, 255, 0,   255, 255, 255, 255, 255, 0,   255,
    };
    const data = try png.encodeBgraRegion(a, &src, 16, 0, 0, 4, 2);
    const fd = open("/tmp/zshot-probe.png", 0x241, @as(c_uint, 0o644));
    if (fd < 0) return error.OpenFailed;
    defer _ = close(fd);
    var off: usize = 0;
    while (off < data.len) {
        const n = write(fd, data.ptr + off, data.len - off);
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
    std.debug.print("wrote {d} bytes\n", .{data.len});
}
