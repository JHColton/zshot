//! Thin libc/POSIX layer.
//!
//! zshot links libc (glibc/musl on Linux, libSystem on macOS for tests) but does
//! not use `std.Io` for its runtime I/O: the Wayland connection needs raw
//! `sendmsg`/`recvmsg` with SCM_RIGHTS, which is not exposed elsewhere in Zig
//! 0.17's standard library.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

pub const fd_t = c.fd_t;
pub const socklen_t = c.socklen_t;
pub const sockaddr = c.sockaddr;
pub const msghdr = c.msghdr;
pub const msghdr_const = c.msghdr_const;
pub const cmsghdr = c.cmsghdr;
pub const pollfd = c.pollfd;

pub const iovec = std.posix.iovec;
pub const iovec_const = std.posix.iovec_const;

pub const AF = std.posix.AF;
pub const SOCK = std.posix.SOCK;
pub const SOL = std.posix.SOL;
pub const SCM = std.posix.SCM;
pub const POLL = std.posix.POLL;
pub const FD_CLOEXEC = std.posix.FD_CLOEXEC;
pub const E = std.posix.E;

/// Bytes to round a cmsg length up to (CMSG_ALIGN). Computed locally so the
/// same source builds with Zig 0.16 and 0.17 (0.16 has no std.c.cmsg_align).
pub const cmsg_align: usize = switch (builtin.os.tag) {
    .linux => @sizeOf(c_long),
    else => 4,
};

pub const F_SETFD: c_int = 2;
pub const SIGPIPE: c_int = 13;
pub const SIG_IGN: usize = 1;

pub fn errnoOf(rc: anytype) E {
    return c.errno(rc);
}

pub fn close(fd: fd_t) void {
    _ = c.close(fd);
}

pub fn setCloexec(fd: fd_t) void {
    _ = c.fcntl(fd, F_SETFD, @as(c_int, FD_CLOEXEC));
}

pub fn ignoreSigpipe() void {
    // Avoid dying when writing to a closed Wayland socket or clipboard pipe.
    _ = signal(SIGPIPE, SIG_IGN);
}

extern "c" fn signal(sig: c_int, handler: usize) usize;

pub fn socketPair() ![2]fd_t {
    var fds: [2]fd_t = undefined;
    const rc = c.socketpair(@intCast(AF.UNIX), @intCast(SOCK.STREAM), 0, &fds);
    if (rc < 0) return error.SocketFailed;
    setCloexec(fds[0]);
    setCloexec(fds[1]);
    return fds;
}

pub const SockAddrUn = if (builtin.os.tag == .linux) extern struct {
    family: u16,
    path: [108]u8,
} else extern struct {
    len: u8,
    family: u8,
    path: [104]u8,
};

pub fn connectUnix(path: []const u8, abstract: bool) !fd_t {
    const fd = c.socket(@intCast(AF.UNIX), @intCast(SOCK.STREAM), 0);
    if (fd < 0) return error.SocketFailed;
    errdefer close(fd);
    setCloexec(fd);

    var addr = std.mem.zeroes(SockAddrUn);
    if (builtin.os.tag == .linux) {
        addr.family = AF.UNIX;
    } else {
        addr.family = AF.UNIX;
    }
    const max_path = if (builtin.os.tag == .linux) addr.path.len else addr.path.len;
    if (path.len > max_path) return error.PathTooLong;
    if (abstract) {
        // Abstract namespace: leading NUL, then the name.
        if (builtin.os.tag != .linux) return error.Unsupported;
        addr.path[0] = 0;
        @memcpy(addr.path[1 .. 1 + path.len], path);
    } else {
        @memcpy(addr.path[0..path.len], path);
    }
    if (builtin.os.tag != .linux) {
        addr.len = @intCast(@offsetOf(SockAddrUn, "path") + path.len + 1);
    }

    const rc = c.connect(fd, @ptrCast(&addr), @sizeOf(SockAddrUn));
    if (rc < 0) {
        const e = errnoOf(rc);
        return switch (e) {
            .NOENT => error.SocketNotFound,
            .CONNREFUSED => error.ConnectionRefused,
            .ACCES, .PERM => error.PermissionDenied,
            .NOTSOCK => error.SocketNotFound,
            else => error.ConnectFailed,
        };
    }
    return fd;
}

pub fn poll(fds: []pollfd, timeout_ms: i32) !usize {
    const rc = c.poll(fds.ptr, @intCast(fds.len), timeout_ms);
    if (rc < 0) {
        if (errnoOf(rc) == .INTR) return 0;
        return error.PollFailed;
    }
    return @intCast(rc);
}

fn controlSize(fd_count: usize) usize {
    return cmsg_align + cmsg_align(fd_count * @sizeOf(c_int)) + 16;
}

fn cmsgAlign(len: usize) usize {
    return (len + cmsg_align - 1) & ~(cmsg_align - 1);
}

fn putFds(control: []u8, fds: []const fd_t) usize {
    const hdr = cmsgAlign(@sizeOf(cmsghdr));
    const data_len = fds.len * @sizeOf(c_int);
    @memset(control, 0);
    const h: *cmsghdr = @ptrCast(@alignCast(control.ptr));
    h.len = @intCast(hdr + data_len);
    h.level = @intCast(SOL.SOCKET);
    h.type = @intCast(SCM.RIGHTS);
    @memcpy(control[hdr .. hdr + data_len], std.mem.sliceAsBytes(fds));
    return hdr + cmsgAlign(data_len);
}

fn takeFds(control: []const u8, out: *std.ArrayList(fd_t), a: std.mem.Allocator) !void {
    var off: usize = 0;
    const hdr = cmsgAlign(@sizeOf(cmsghdr));
    while (off + @sizeOf(cmsghdr) <= control.len) {
        const h: *const cmsghdr = @ptrFromInt(@intFromPtr(control.ptr) + off);
        if (h.len < hdr or off + h.len > control.len) break;
        if (h.level == @as(@TypeOf(h.level), @intCast(SOL.SOCKET)) and
            h.type == @as(@TypeOf(h.type), @intCast(SCM.RIGHTS)))
        {
            const data_len = h.len - hdr;
            const count = data_len / @sizeOf(c_int);
            const data: [*]const u8 = @ptrFromInt(@intFromPtr(control.ptr) + off + hdr);
            var i: usize = 0;
            while (i < count) : (i += 1) {
                var v: c_int = undefined;
                @memcpy(std.mem.asBytes(&v), data[i * @sizeOf(c_int) ..][0..@sizeOf(c_int)]);
                const fd: fd_t = @intCast(v);
                setCloexec(fd);
                try out.append(a, fd);
            }
        }
        off += cmsgAlign(h.len);
    }
}

/// Send all bytes, attaching `fds` to the first chunk.
pub fn sendAll(fd: fd_t, data: []const u8, fds: []const fd_t) !void {
    var control_buf: [256]u8 align(8) = undefined;
    var sent: usize = 0;
    var first = true;
    while (sent < data.len) {
        var iov = [1]iovec_const{.{ .base = data.ptr + sent, .len = data.len - sent }};
        var msg = std.mem.zeroes(msghdr_const);
        msg.iov = &iov;
        msg.iovlen = @intCast(iov.len);
        if (first and fds.len > 0) {
            const controllen = putFds(&control_buf, fds);
            msg.control = &control_buf;
            msg.controllen = @intCast(controllen);
        }
        const rc = c.sendmsg(fd, &msg, 0);
        if (rc < 0) {
            const e = errnoOf(rc);
            if (e == .INTR) continue;
            return switch (e) {
                .PIPE, .CONNRESET => error.Closed,
                .AGAIN => error.WouldBlock,
                else => error.WriteFailed,
            };
        }
        if (rc == 0) return error.WriteFailed;
        sent += @intCast(rc);
        first = false;
    }
}

/// Receive available bytes and any file descriptors attached to them.
/// Returns 0 on clean EOF.
pub fn recvSome(fd: fd_t, buf: []u8, fds_out: *std.ArrayList(fd_t), a: std.mem.Allocator) !usize {
    var control_buf: [256]u8 align(8) = undefined;
    @memset(&control_buf, 0);
    var iov = [1]iovec{.{ .base = buf.ptr, .len = buf.len }};
    var msg = std.mem.zeroes(msghdr);
    msg.iov = &iov;
    msg.iovlen = @intCast(iov.len);
    msg.control = &control_buf;
    msg.controllen = @intCast(control_buf.len);

    const rc = c.recvmsg(fd, &msg, 0);
    if (rc < 0) {
        const e = errnoOf(rc);
        if (e == .INTR) return 0;
        return switch (e) {
            .CONNRESET, .PIPE => error.Closed,
            .AGAIN => error.WouldBlock,
            else => error.ReadFailed,
        };
    }
    if (msg.controllen > 0) {
        try takeFds(control_buf[0..msg.controllen], fds_out, a);
    }
    return @intCast(rc);
}

pub fn waitReadable(fd: fd_t, timeout_ms: i32) !bool {
    var fds = [1]pollfd{.{ .fd = fd, .events = @intCast(POLL.IN), .revents = 0 }};
    const n = try poll(&fds, timeout_ms);
    if (n == 0) return false;
    const revents = fds[0].revents;
    if (revents & @as(@TypeOf(revents), @intCast(POLL.NVAL)) != 0) return error.Closed;
    // POLLIN, POLLHUP and POLLERR all deserve a read() attempt: read returns
    // buffered data first and then 0 (EOF) / an error.
    return true;
}

pub fn pipe() ![2]fd_t {
    var fds: [2]fd_t = undefined;
    const rc = c.pipe(&fds);
    if (rc < 0) return error.PipeFailed;
    setCloexec(fds[0]);
    setCloexec(fds[1]);
    return fds;
}

pub fn readFd(fd: fd_t, buf: []u8) !usize {
    const rc = c.read(fd, buf.ptr, buf.len);
    if (rc < 0) {
        if (errnoOf(rc) == .INTR) return 0;
        return error.ReadFailed;
    }
    return @intCast(rc);
}

pub fn writeFd(fd: fd_t, buf: []const u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        const rc = c.write(fd, buf.ptr + off, buf.len - off);
        if (rc < 0) {
            if (errnoOf(rc) == .INTR) continue;
            return error.WriteFailed;
        }
        if (rc == 0) return error.WriteFailed;
        off += @intCast(rc);
    }
}

pub fn memfdCreate(name: []const u8, size: usize) !fd_t {
    if (comptime builtin.os.tag != .linux) return error.Unsupported;
    const fd = std.posix.memfd_create(name, 0) catch return error.MemfdFailed;
    setCloexec(fd);
    const rc = c.ftruncate(fd, @intCast(size));
    if (rc < 0) {
        close(fd);
        return error.TruncateFailed;
    }
    return fd;
}

pub fn mmapShared(fd: fd_t, len: usize) ![]align(std.heap.page_size_min) u8 {
    return std.posix.mmap(
        null,
        len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        fd,
        0,
    );
}

pub fn nowMs() i64 {
    var ts: std.posix.timespec = undefined;
    const rc = c.clock_gettime(.MONOTONIC, &ts);
    if (rc != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;

pub fn getenvStr(name: [*:0]const u8) ?[]const u8 {
    const v = getenv(name) orelse return null;
    return std.mem.span(v);
}

extern "c" fn getuid() c_uint;

pub fn uid() c_uint {
    return getuid();
}

pub const Tm = extern struct {
    sec: c_int = 0,
    min: c_int = 0,
    hour: c_int = 0,
    mday: c_int = 0,
    mon: c_int = 0,
    year: c_int = 0,
    wday: c_int = 0,
    yday: c_int = 0,
    isdst: c_int = 0,
    gmtoff: c_long = 0,
    zone: ?[*:0]const u8 = null,
};

extern "c" fn localtime_r(timep: *const i64, result: *Tm) ?*Tm;
extern "c" fn time(tloc: ?*i64) i64;

pub fn localTime(now: i64) Tm {
    var tm: Tm = .{};
    _ = localtime_r(&now, &tm);
    return tm;
}

pub fn nowSeconds() i64 {
    return time(null);
}

// --- file helpers ---------------------------------------------------------

pub fn createFile(path: [*:0]const u8, mode: c_uint) !fd_t {
    const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
    const rc = c.open(path, flags, mode);
    if (rc < 0) {
        return switch (errnoOf(rc)) {
            .ACCES, .PERM => error.AccessDenied,
            .NOENT => error.FileNotFound,
            .ISDIR => error.IsDir,
            else => error.OpenFailed,
        };
    }
    setCloexec(rc);
    return rc;
}

pub fn mkdirOne(path: [*:0]const u8) !void {
    const rc = c.mkdir(path, 0o755);
    if (rc < 0 and errnoOf(rc) != .EXIST) return error.MkdirFailed;
}

pub fn rename(old: [*:0]const u8, new: [*:0]const u8) !void {
    const rc = c.rename(old, new);
    if (rc < 0) return error.RenameFailed;
}

pub fn unlinkQuiet(path: [*:0]const u8) void {
    _ = c.unlink(path);
}

pub fn readlinkAlloc(a: std.mem.Allocator, path: [*:0]const u8) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const rc = c.readlink(path, &buf, buf.len);
    if (rc < 0) return error.ReadlinkFailed;
    return a.dupe(u8, buf[0..@intCast(rc)]);
}

// --- process / files ------------------------------------------------------

extern "c" fn fork() c_int;
extern "c" fn _exit(status: c_int) noreturn;
extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*]const ?[*:0]const u8) c_int;
extern "c" fn getpid() c_int;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;

pub fn forkProcess() !c_int {
    const rc = fork();
    if (rc < 0) return error.ForkFailed;
    return rc;
}

pub fn exitProcess(code: c_int) noreturn {
    _exit(code);
}

pub fn pid() c_int {
    return getpid();
}

pub fn pathExists(path: [*:0]const u8) bool {
    return access(path, 0) == 0;
}

/// Fork and exec `argv`; the parent waits for the child. Used for notify-send.
pub fn spawnAndWait(argv: []const [*:0]const u8) void {
    if (argv.len == 0 or argv.len > 15) return;
    var arr: [16]?[*:0]const u8 = undefined;
    for (argv, 0..) |p, i| arr[i] = p;
    arr[argv.len] = null;

    const rc = fork();
    if (rc < 0) return;
    if (rc == 0) {
        _ = execvp(arr[0].?, &arr);
        _exit(127);
    }
    var status: c_int = 0;
    _ = waitpid(rc, &status, 0);
}

pub fn readFileAlloc(a: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try a.dupeSentinel(u8, path, 0);
    defer a.free(path_z);
    const fd = c.open(path_z.ptr, .{});
    if (fd < 0) return error.FileNotFound;
    defer _ = c.close(fd);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(a, buf[0..@intCast(n)]);
    }
    return out.toOwnedSlice(a);
}
