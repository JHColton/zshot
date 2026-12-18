//! A top-down BGRA8 image in display orientation. Format records the
//! original backend's identifier for diagnostics only.
const std = @import("std");
const shm = @import("../wl/shm.zig");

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
    pool: ?*shm.Pool = null,
    pixels_owned: bool = true,

    pub fn dropPool(self: *Frame) void {
        if (self.pool) |pool| {
            pool.deinit();
            self.pool = null;
        }
    }

    pub fn deinit(self: *Frame) void {
        self.a.free(self.screen);
        self.dropPool();
        if (self.pixels_owned) {
            self.a.free(if (self.storage.len > 0) self.storage else self.pixels);
        }
    }
};
