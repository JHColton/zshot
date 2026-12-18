//! Public capture boundary. No D-Bus or Qt-specific types in callers.
const std = @import("std");
const wl = @import("../wl/client.zig");
const shm = @import("../wl/shm.zig");
const sd = @import("../kwin/sd_bus.zig");
const kwin = @import("../kwin/screenshooter.zig");
const native = @import("native.zig");
const log = @import("../log.zig");
pub const Frame = @import("frame.zig").Frame;
pub const Kind = enum { auto, kwin, ext, wlr };

pub const Capabilities = struct {
    ext: bool,
    wlr: bool,
    layer_shell: bool,

    pub fn detect(c: *wl.Client) Capabilities {
        return .{
            .ext = c.findGlobal("ext_output_image_capture_source_manager_v1") != null and
                c.findGlobal("ext_image_copy_capture_manager_v1") != null,
            .wlr = c.findGlobal("zwlr_screencopy_manager_v1") != null,
            .layer_shell = c.findGlobal("zwlr_layer_shell_v1") != null,
        };
    }

    fn choose(self: Capabilities, requested: Kind) !Kind {
        return switch (requested) {
            .auto => if (self.ext) .ext else if (self.wlr) .wlr else .kwin,
            .ext => if (self.ext) .ext else error.BackendUnavailable,
            .wlr => if (self.wlr) .wlr else error.BackendUnavailable,
            .kwin => .kwin,
        };
    }

    pub fn report(self: Capabilities) void {
        const present = blk: {
            var dbus = sd.SdBus.open() catch break :blk false;
            defer dbus.close();
            break :blk dbus.hasKWin();
        };
        const preferred = self.choose(.auto) catch unreachable;
        log.info("capture: ext={} wlr={} kwin={} layer-shell={}", .{ self.ext, self.wlr, present, self.layer_shell });
        log.info("auto: {s}", .{if (preferred == .kwin and !present) "unavailable" else @tagName(preferred)});
    }
};

pub const Backend = struct {
    kind: Kind,
    client: *wl.Client,
    dbus: ?sd.SdBus = null,
    managers: native.Managers = .{},

    pub fn open(c: *wl.Client, requested: Kind) !Backend {
        const caps = Capabilities.detect(c);
        const kind = try caps.choose(requested);
        var self = Backend{ .kind = kind, .client = c };
        if (kind == .kwin) {
            self.dbus = sd.SdBus.open() catch |e| {
                if (requested == .auto) return error.NoCaptureBackend;
                return e;
            };
            errdefer self.close();
            if (requested == .auto and !self.dbus.?.hasKWin()) return error.NoCaptureBackend;
        } else {
            self.managers = try native.Managers.init(c, kind == .ext, kind == .wlr or (requested == .auto and caps.wlr));
        }
        log.debug("capture backend: {s}", .{@tagName(kind)});
        return self;
    }

    pub fn close(self: *Backend) void {
        if (self.dbus) |*dbus| dbus.close();
        self.dbus = null;
    }

    /// KWin can select the active output itself. Native protocols take a
    /// wl_output, so use the first live output unless explicitly named.
    pub fn captureOne(self: *Backend, name: ?[]const u8, cursor: bool) !Frame {
        if (self.dbus) |*dbus| {
            if (name) |n| return kwin.captureScreen(self.client.a, dbus.backend(), n, .{ .include_cursor = cursor });
            return kwin.captureActive(self.client.a, dbus.backend(), .{ .include_cursor = cursor });
        }
        if (name) |n| return self.captureOutput(self.client.outputByName(n) orelse return error.InvalidScreen, cursor);
        for (self.client.outputs.items) |o| {
            if (!o.removed) return self.captureOutput(o, cursor);
        }
        return error.NoOutputs;
    }

    pub fn captureOutput(self: *Backend, output: *wl.Output, cursor: bool) !Frame {
        if (output.removed) return error.InvalidScreen;
        const dbus = if (self.dbus) |*d| d else return self.managers.capture(output, cursor);
        var cap = try kwin.beginCapture(dbus.backend(), output.name(), .{ .include_cursor = cursor });
        const pool = shm.createPool(self.client.a, self.client, cap.capacity()) catch |e| {
            cap.abandon();
            return e;
        };
        errdefer pool.deinit();
        var frame = try cap.finish(self.client.a, pool.map);
        frame.pool = pool;
        return frame;
    }
};

test "capability selection requires both ext globals and honors overrides" {
    const t = std.testing;
    var c = wl.Client{ .a = t.allocator, .conn = undefined, .transport = undefined, .user_ctx = null, .user_event = null };
    defer c.globals.deinit(c.a);
    const names = [_][]const u8{ "ext_image_copy_capture_manager_v1", "zwlr_screencopy_manager_v1", "ext_output_image_capture_source_manager_v1", "zwlr_layer_shell_v1" };
    for (names, 0..) |name, i| {
        try c.globals.append(c.a, .{ .name = @intCast(i), .interface = name, .version = 1 });
        const caps = Capabilities.detect(&c);
        try t.expectEqual(([_]Kind{ .kwin, .wlr, .ext, .ext })[i], try caps.choose(.auto));
        try t.expectEqual(i == 3, caps.layer_shell);
        if (i < 2) try t.expectError(error.BackendUnavailable, caps.choose(.ext));
        if (i == 0) try t.expectError(error.BackendUnavailable, caps.choose(.wlr));
        if (i > 0) try t.expectEqual(Kind.wlr, try caps.choose(.wlr));
        try t.expectEqual(Kind.kwin, try caps.choose(.kwin));
    }
}
