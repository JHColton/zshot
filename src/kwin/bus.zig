//! Backend interface for KWin's org.kde.KWin.ScreenShot2 D-Bus API.
//!
//! Kept behind a small vtable so the capture pipeline can be unit tested with a
//! mock on macOS, and so a future ScreenShot3 (memfd) backend can be added
//! without touching the UI.

const csys = @import("../csys.zig");

pub const Error = error{
    LibraryMissing,
    ConnectFailed,
    CallFailed,
    NotAuthorized,
    InvalidScreen,
    Cancelled,
    UnexpectedReply,
    OutOfMemory,
    Unsupported,
};

pub const Options = struct {
    native_resolution: bool = true,
    include_cursor: bool = false,
};

pub const Reply = struct {
    width: u32 = 0,
    height: u32 = 0,
    stride: u32 = 0,
    format: u32 = 0,
    scale: f64 = 1.0,
    screen_buf: [128]u8 = undefined,
    screen_len: usize = 0,

    pub fn screen(self: *const Reply) []const u8 {
        return self.screen_buf[0..self.screen_len];
    }

    pub fn setScreen(self: *Reply, name: []const u8) void {
        const n = @min(name.len, self.screen_buf.len);
        @memcpy(self.screen_buf[0..n], name[0..n]);
        self.screen_len = n;
    }
};

pub const Backend = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        captureScreen: *const fn (
            ctx: *anyopaque,
            screen_name: []const u8,
            write_fd: csys.fd_t,
            opts: Options,
        ) Error!Reply,
        captureActiveScreen: *const fn (
            ctx: *anyopaque,
            write_fd: csys.fd_t,
            opts: Options,
        ) Error!Reply,
        deinit: *const fn (ctx: *anyopaque) void,
    };

    pub fn captureScreen(
        self: Backend,
        screen_name: []const u8,
        write_fd: csys.fd_t,
        opts: Options,
    ) Error!Reply {
        return self.vtable.captureScreen(self.ctx, screen_name, write_fd, opts);
    }

    pub fn captureActiveScreen(self: Backend, write_fd: csys.fd_t, opts: Options) Error!Reply {
        return self.vtable.captureActiveScreen(self.ctx, write_fd, opts);
    }

    pub fn deinit(self: Backend) void {
        self.vtable.deinit(self.ctx);
    }
};
