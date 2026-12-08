//! Clipboard ownership: offer image/png via wl_data_source; a forked child
//! then serves the payload while the parent exits (wl-copy style). The
//! caller assigns the encoded payload to the state before forking.

const std = @import("std");
const csys = @import("../csys.zig");
const log = @import("../log.zig");
const protocol = @import("protocol");
const client = @import("../wl/client.zig");

pub const TIMEOUT_MS: i64 = 300_000;

pub const State = struct {
    a: std.mem.Allocator,
    client: *client.Client,
    device: u32 = 0,
    source: u32 = 0,
    /// Payload to serve. Assigned by the caller after encoding, before
    /// forking the serving child; empty until then.
    png: []const u8 = &.{},
    done: bool = false,
    sends: usize = 0,
    deadline_ms: i64 = 0,
};

/// Create a data source and take the selection. Must be called while the
/// overlay still has input focus/serial (the serial goes stale once focus
/// moves, e.g. when the overlay unmaps). The caller assigns `st.png`
/// after encoding and before forking the serving child; any transfer
/// requests arriving in between simply stay queued in the socket buffer
/// until the child starts serving.
pub fn setup(a: std.mem.Allocator, c: *client.Client, serial: u32) !*State {
    if (c.seat_id == 0 or c.data_device_manager_id == 0) return error.NoSeat;
    if (serial == 0) return error.NoSerial;

    const st = try a.create(State);
    st.* = .{
        .a = a,
        .client = c,
        .deadline_ms = csys.nowMs() + TIMEOUT_MS,
    };

    st.device = try c.conn.allocateId();
    try c.conn.register(st.device, &protocol.wl_data_device.iface, st);
    try c.conn.request(c.data_device_manager_id, &protocol.wl_data_device_manager.iface, protocol.wl_data_device_manager.Request.get_data_device, &.{
        .{ .new_id = st.device },
        .{ .object = c.seat_id },
    });

    st.source = try c.conn.allocateId();
    try c.conn.register(st.source, &protocol.wl_data_source.iface, st);
    try c.conn.request(c.data_device_manager_id, &protocol.wl_data_device_manager.iface, protocol.wl_data_device_manager.Request.create_data_source, &.{
        .{ .new_id = st.source },
    });
    try c.conn.request(st.source, &protocol.wl_data_source.iface, protocol.wl_data_source.Request.offer, &.{
        .{ .string = "image/png" },
    });
    try c.conn.request(st.device, &protocol.wl_data_device.iface, protocol.wl_data_device.Request.set_selection, &.{
        .{ .object = st.source },
        .{ .uint = serial },
    });
    try c.conn.flush();
    if (log.verbose) log.debug("clipboard: selection offered (serial {d})", .{serial});
    return st;
}

/// Child-side event loop. Returns when the selection is replaced or timed out.
pub fn serve(c: *client.Client, st: *State) void {
    c.setUserHook(st, onEvent);
    while (!st.done) {
        if (csys.nowMs() > st.deadline_ms) break;
        if (c.fatal != null) break;
        _ = c.pump(500) catch break;
    }
    if (log.verbose) log.debug("clipboard: served {d} transfer(s), exiting", .{st.sends});
}

fn onEvent(ctx: ?*anyopaque, proxy: @import("../wl/wire.zig").Proxy, opcode: u16, args: []const @import("../wl/wire.zig").Value) void {
    const st: *State = @ptrCast(@alignCast(ctx.?));
    if (proxy.iface != &protocol.wl_data_source.iface) return;
    if (proxy.id != st.source) return;

    if (opcode == protocol.wl_data_source.Event.send) {
        if (args.len < 2) return;
        const mime = args[0].asString() orelse "";
        const maybe_fd = args[1].asFd();
        if (!std.mem.eql(u8, mime, "image/png")) {
            if (maybe_fd) |fd| csys.close(fd);
            return;
        }
        const fd = maybe_fd orelse return;
        csys.writeFd(fd, st.png) catch {};
        csys.close(fd);
        st.sends += 1;
    } else if (opcode == protocol.wl_data_source.Event.cancelled) {
        st.done = true;
    }
}
