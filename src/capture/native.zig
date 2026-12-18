//! One-shot output capture. Managers are bound once per connection.
//! No surface is mapped until every output has completed.
const std = @import("std");
const p = @import("protocol");
const wl = @import("../wl/client.zig");
const wire = @import("../wl/wire.zig");
const shm = @import("../wl/shm.zig");
const csys = @import("../csys.zig");
const log = @import("../log.zig");
const Layout = @import("pixels.zig").Layout;
const Frame = @import("frame.zig").Frame;

const Sources = p.ext_output_image_capture_source_manager_v1;
const Source = p.ext_image_capture_source_v1;
const Copy = p.ext_image_copy_capture_manager_v1;
const Session = p.ext_image_copy_capture_session_v1;
const Ext = p.ext_image_copy_capture_frame_v1;
const Screencopy = p.zwlr_screencopy_manager_v1;
const Wlr = p.zwlr_screencopy_frame_v1;

pub const Managers = struct {
    sources: u32 = 0,
    copy: u32 = 0,
    screencopy: u32 = 0,
    wlr_version: u32 = 0,

    pub fn init(c: *wl.Client, ext: bool, wlr: bool) !Managers {
        var m = Managers{};
        if (ext) {
            m.sources = try c.bindByName(Sources.iface.name, &Sources.iface, 1);
            m.copy = try c.bindByName(Copy.iface.name, &Copy.iface, 1);
        }
        if (wlr) {
            m.wlr_version = @min(c.findGlobal(Screencopy.iface.name).?.version, 3);
            m.screencopy = try c.bindByName(Screencopy.iface.name, &Screencopy.iface, m.wlr_version);
        }
        return m;
    }

    pub fn capture(self: Managers, output: *wl.Output, cursor: bool) !Frame {
        if (self.copy != 0) {
            return self.take(output, cursor, true) catch |e| {
                // Only fall back on incompatible buffer negotiation. Never
                // retry a denied/stopped session via a different interface.
                if (e != error.UnsupportedShmFormat or self.screencopy == 0) return e;
                log.debug("{s}: ext has no compatible shm format, trying wlr", .{output.name()});
                return self.take(output, cursor, false);
            };
        }
        return self.take(output, cursor, false);
    }

    fn take(self: Managers, output: *wl.Output, cursor: bool, ext: bool) !Frame {
        const c = output.client;
        var job = Job{ .version = self.wlr_version, .transform = if (ext) 0 else output.transform };
        // Preserve the old hook explicitly: the client is shared with the UI.
        const old_ctx = c.user_ctx;
        const old_fn = c.user_event;
        c.setUserHook(&job, Job.event);
        defer c.setUserHook(old_ctx, old_fn);
        const deadline = csys.nowMs() + 10_000;
        if (ext) {
            const src = try newObject(c, Source);
            try c.conn.request(self.sources, &Sources.iface, Sources.Request.create_source, &.{
                .{ .new_id = src }, .{ .object = output.id },
            });
            job.session = try newObject(c, Session);
            try c.conn.request(self.copy, &Copy.iface, Copy.Request.create_session, &.{
                .{ .new_id = job.session }, .{ .object = src }, .{ .uint = if (cursor) Copy.Enum.options.paint_cursors else 0 },
            });
            try destroy(c, src, Source);
        } else {
            job.frame = try newObject(c, Wlr);
            try c.conn.request(self.screencopy, &Screencopy.iface, Screencopy.Request.capture_output, &.{
                .{ .new_id = job.frame }, .{ .int = @intFromBool(cursor) }, .{ .object = output.id },
            });
        }
        defer if (job.session != 0) destroy(c, job.session, Session) catch {};
        defer if (job.frame != 0) {
            if (ext) destroy(c, job.frame, Ext) catch {} else destroy(c, job.frame, Wlr) catch {};
        };

        try job.wait(output, deadline, &job.negotiated);
        var layout = job.layout;
        const size = try layout.validate(ext);
        log.debug("{s}: {s} shm {d}x{d}, stride {d}, format 0x{x}", .{
            output.name(), if (ext) "ext" else "wlr", layout.width, layout.height, layout.stride, layout.format.?,
        });
        var pool = try shm.createPool(c.a, c, size);
        errdefer pool.deinit();
        const buffer = try shm.createBuffer(c.a, c, pool.id, 0, layout.width, layout.height, layout.stride, layout.format.?);
        if (ext) {
            job.frame = try newObject(c, Ext);
            try c.conn.request(job.session, &Session.iface, Session.Request.create_frame, &.{.{ .new_id = job.frame }});
            try c.conn.request(job.frame, &Ext.iface, Ext.Request.attach_buffer, &.{.{ .object = buffer }});
            try c.conn.request(job.frame, &Ext.iface, Ext.Request.damage_buffer, &.{
                .{ .int = 0 }, .{ .int = 0 }, .{ .int = @intCast(layout.width) }, .{ .int = @intCast(layout.height) },
            });
            try c.conn.request(job.frame, &Ext.iface, Ext.Request.capture, &.{});
        } else {
            try c.conn.request(job.frame, &Wlr.iface, Wlr.Request.copy, &.{.{ .object = buffer }});
        }
        try job.wait(output, deadline, &job.ready);
        try destroy(c, buffer, p.wl_buffer);
        if (job.transform > 7) return error.InvalidFrame;
        const dst = layout.upright(job.transform);
        const in_place = job.transform == 0 and !job.invert and layout.stride == dst.stride;
        if (in_place) {
            layout.convert(pool.map, pool.map, 0, false);
        } else {
            const upright = try shm.createPool(c.a, c, @as(usize, dst.stride) * dst.height);
            errdefer upright.deinit();
            layout.convert(pool.map, upright.map, job.transform, job.invert);
            try destroy(c, pool.id, p.wl_shm_pool);
            pool.deinit();
            pool = upright;
        }
        return .{
            .a = c.a,
            .width = dst.width,
            .height = dst.height,
            .stride = dst.stride,
            .format = layout.format.?,
            .screen = try c.a.dupe(u8, output.name()),
            .scale = @as(f64, @floatFromInt(dst.width)) / @as(f64, @floatFromInt(@max(1, output.logical_w))),
            .pixels = pool.map,
            .pixels_owned = false,
            .pool = pool,
        };
    }
};

fn newObject(c: *wl.Client, comptime T: type) !u32 {
    const id = try c.conn.allocateId();
    try c.conn.register(id, &T.iface, null);
    return id;
}

fn destroy(c: *wl.Client, id: u32, comptime T: type) !void {
    // Retain the proxy for any events already queued by the compositor.
    try c.conn.request(id, &T.iface, T.Request.destroy, &.{});
}

const Job = struct {
    version: u32,
    session: u32 = 0,
    frame: u32 = 0,
    pending: Layout = .{},
    layout: Layout = .{},
    negotiated: bool = false,
    ready: bool = false,
    failure: ?anyerror = null,
    transform: u32 = 0,
    invert: bool = false,

    fn wait(self: *Job, out: *wl.Output, deadline: i64, done: *const bool) !void {
        while (true) {
            if (self.failure) |e| return e;
            if (out.removed) return error.InvalidScreen;
            if (done.*) return;
            const left = deadline - csys.nowMs();
            if (left <= 0) return error.Timeout;
            _ = try out.client.pump(@intCast(left));
        }
    }

    fn event(ctx: ?*anyopaque, proxy: wire.Proxy, op: u16, args: []const wire.Value) void {
        const self: *Job = @ptrCast(@alignCast(ctx.?));
        if (proxy.id == self.session and proxy.iface == &Session.iface) {
            switch (op) {
                Session.Event.buffer_size => {
                    self.pending.width = args[0].uint;
                    self.pending.height = args[1].uint;
                },
                Session.Event.shm_format => self.pending.offer(args[0].uint),
                Session.Event.done => {
                    self.layout = self.pending;
                    self.pending = .{};
                    self.negotiated = true;
                },
                Session.Event.stopped => self.failure = error.CaptureStopped,
                else => {},
            }
        } else if (proxy.id == self.frame and proxy.iface == &Ext.iface) {
            switch (op) {
                Ext.Event.transform => self.transform = args[0].uint,
                Ext.Event.ready => self.ready = true,
                Ext.Event.failed => self.failure = switch (args[0].uint) {
                    Ext.Enum.failure_reason.buffer_constraints => error.BufferConstraintsChanged,
                    Ext.Enum.failure_reason.stopped => error.CaptureStopped,
                    else => error.CaptureFailed,
                },
                else => {},
            }
        } else if (proxy.id == self.frame and proxy.iface == &Wlr.iface) {
            switch (op) {
                Wlr.Event.buffer => {
                    self.layout = .{ .format = args[0].uint, .width = args[1].uint, .height = args[2].uint, .stride = args[3].uint };
                    self.negotiated = self.version < 3;
                },
                Wlr.Event.buffer_done => self.negotiated = true,
                Wlr.Event.flags => self.invert = args[0].uint & Wlr.Enum.flags.y_invert != 0,
                Wlr.Event.ready => self.ready = true,
                Wlr.Event.failed => self.failure = error.CaptureFailed,
                else => {},
            }
        }
    }
};

test "ext accepts unordered constraints, handles replacement batches and stopped sessions" {
    const t = std.testing;
    var job = Job{ .version = 0, .session = 2, .frame = 3 };
    const s = wire.Proxy{ .id = 2, .iface = &Session.iface };
    const frame = wire.Proxy{ .id = 3, .iface = &Ext.iface };
    Job.event(&job, s, Session.Event.shm_format, &.{.{ .uint = 1 }});
    Job.event(&job, s, Session.Event.buffer_size, &.{ .{ .uint = 32 }, .{ .uint = 24 } });
    try t.expect(!job.negotiated);
    Job.event(&job, s, Session.Event.done, &.{});
    try t.expect(job.negotiated);
    try t.expectEqual(3072, try job.layout.validate(true));
    Job.event(&job, s, Session.Event.buffer_size, &.{ .{ .uint = 16 }, .{ .uint = 12 } });
    Job.event(&job, s, Session.Event.done, &.{});
    try t.expectError(error.UnsupportedShmFormat, job.layout.validate(true));
    Job.event(&job, frame, Ext.Event.transform, &.{.{ .uint = 3 }});
    Job.event(&job, frame, Ext.Event.ready, &.{});
    try t.expect(job.ready and job.transform == 3);
    Job.event(&job, s, Session.Event.stopped, &.{});
    try t.expect(job.failure.? == error.CaptureStopped);
}

test "wlr v1/v2 negotiate immediately, v3 awaits buffer_done, only ready completes" {
    const t = std.testing;
    for (1..4) |v| {
        var job = Job{ .version = @intCast(v), .frame = 4 };
        const f = wire.Proxy{ .id = 4, .iface = &Wlr.iface };
        Job.event(&job, f, Wlr.Event.buffer, &.{ .{ .uint = 0 }, .{ .uint = 20 }, .{ .uint = 10 }, .{ .uint = 96 } });
        try t.expectEqual(v < 3, job.negotiated);
        if (v == 3) Job.event(&job, f, Wlr.Event.buffer_done, &.{});
        try t.expect(job.negotiated and !job.ready);
        try t.expectEqual(960, try job.layout.validate(false));
        Job.event(&job, f, Wlr.Event.flags, &.{.{ .uint = 1 }});
        Job.event(&job, f, Wlr.Event.ready, &.{});
        try t.expect(job.invert and job.ready);
    }
}

test "capture ignores stale events and reports failure without waiting for ready" {
    const t = std.testing;
    var job = Job{ .version = 3, .frame = 8 };
    Job.event(&job, .{ .id = 7, .iface = &Wlr.iface }, Wlr.Event.ready, &.{});
    try t.expect(!job.ready);
    Job.event(&job, .{ .id = 8, .iface = &Wlr.iface }, Wlr.Event.failed, &.{});
    try t.expect(job.failure.? == error.CaptureFailed);
    Job.event(&job, .{ .id = 8, .iface = &Ext.iface }, Ext.Event.failed, &.{.{ .uint = Ext.Enum.failure_reason.buffer_constraints }});
    try t.expect(job.failure.? == error.BufferConstraintsChanged);
}
