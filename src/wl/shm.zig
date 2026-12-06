//! wl_shm helpers: memfd-backed pools and buffers.

const std = @import("std");
const csys = @import("../csys.zig");
const wire = @import("../wl/wire.zig");
const protocol = @import("protocol");
const client = @import("../wl/client.zig");

pub const Error = error{
    Unsupported,
    MemfdFailed,
    TruncateFailed,
    MmapFailed,
    OutOfMemory,
    PoolFailed,
};

pub const Pool = struct {
    id: u32,
    fd: csys.fd_t,
    map: []align(std.heap.page_size_min) u8,
    size: usize,

    pub fn deinit(self: *Pool) void {
        std.posix.munmap(self.map);
        csys.close(self.fd);
    }
};

/// Create a wl_shm pool backed by a memfd of `size` bytes.
pub fn createPool(a: std.mem.Allocator, c: *client.Client, size: usize) Error!*Pool {
    if (comptime @import("builtin").os.tag != .linux) return Error.Unsupported;
    const fd = csys.memfdCreate("zshot-shm", size) catch return Error.MemfdFailed;
    errdefer csys.close(fd);
    const map = csys.mmapShared(fd, size) catch return Error.MmapFailed;
    errdefer std.posix.munmap(map);

    const pool_id = c.conn.allocateId() catch return Error.OutOfMemory;
    c.conn.register(pool_id, &protocol.wl_shm_pool.iface, null) catch return Error.OutOfMemory;
    c.conn.request(c.shm_id, &protocol.wl_shm.iface, protocol.wl_shm.Request.create_pool, &.{
        .{ .new_id = pool_id },
        .{ .fd = fd },
        .{ .int = @intCast(size) },
    }) catch return Error.PoolFailed;

    const pool = try a.create(Pool);
    pool.* = .{ .id = pool_id, .fd = fd, .map = map, .size = size };
    return pool;
}

pub fn createBuffer(
    a: std.mem.Allocator,
    c: *client.Client,
    pool_id: u32,
    offset: i32,
    width: u32,
    height: u32,
    stride: u32,
    format: u32,
) Error!u32 {
    const id = c.conn.allocateId() catch return Error.OutOfMemory;
    c.conn.register(id, &protocol.wl_buffer.iface, null) catch return Error.OutOfMemory;
    c.conn.request(pool_id, &protocol.wl_shm_pool.iface, protocol.wl_shm_pool.Request.create_buffer, &.{
        .{ .new_id = id },
        .{ .int = offset },
        .{ .int = @intCast(width) },
        .{ .int = @intCast(height) },
        .{ .int = @intCast(stride) },
        .{ .uint = format },
    }) catch return Error.PoolFailed;
    _ = a;
    return id;
}
