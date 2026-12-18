//! Wayland client core: registry discovery, output enumeration and seat setup.
//!
//! The interactive overlay lives in src/ui/overlay.zig and receives pointer,
//! keyboard, xdg_surface and xdg_toplevel events through the `user_event` hook.

const std = @import("std");
const wire = @import("wire.zig");
const protocol = @import("protocol");
const log = @import("../log.zig");

pub const Global = struct {
    name: u32,
    interface: []const u8,
    version: u32,
};

pub const Output = struct {
    client: *Client,
    registry_name: u32,
    id: u32 = 0, // wl_output proxy
    xdg_id: u32 = 0, // zxdg_output_v1 proxy
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    desc_buf: [128]u8 = undefined,
    desc_len: usize = 0,
    logical_x: i32 = 0,
    logical_y: i32 = 0,
    logical_w: i32 = 0,
    logical_h: i32 = 0,
    scale: i32 = 1,
    transform: u32 = 0,
    described: bool = false,
    removed: bool = false,

    pub fn name(self: *const Output) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn setName(self: *Output, s: []const u8) void {
        const n = @min(s.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], s[0..n]);
        self.name_len = n;
    }

    pub fn setDescription(self: *Output, s: []const u8) void {
        const n = @min(s.len, self.desc_buf.len);
        @memcpy(self.desc_buf[0..n], s[0..n]);
        self.desc_len = n;
    }

    pub fn description(self: *const Output) []const u8 {
        return self.desc_buf[0..self.desc_len];
    }
};

pub const Seat = struct {
    id: u32 = 0,
    pointer_id: ?u32 = null,
    keyboard_id: ?u32 = null,
    capabilities: u32 = 0,
    name: [64]u8 = undefined,
    name_len: usize = 0,
};

pub const UserEventFn = *const fn (
    ctx: ?*anyopaque,
    proxy: wire.Proxy,
    opcode: u16,
    args: []const wire.Value,
) void;

pub const Purpose = enum { registry, capture, overlay };

pub const Client = struct {
    a: std.mem.Allocator,
    transport: *wire.UnixTransport,
    conn: wire.Connection,
    user_ctx: ?*anyopaque,
    user_event: ?UserEventFn,
    fatal: ?anyerror = null,

    globals: std.ArrayList(Global) = .empty,
    outputs: std.ArrayList(*Output) = .empty,
    seat: Seat = .{},

    registry_id: u32 = 0,
    compositor_id: u32 = 0,
    shm_id: u32 = 0,
    subcompositor_id: u32 = 0,
    wm_base_id: u32 = 0,
    output_manager_id: u32 = 0,
    viewporter_id: u32 = 0,
    cursor_shape_manager_id: u32 = 0,
    data_device_manager_id: u32 = 0,
    seat_id: u32 = 0,
    cursor_shape_device_id: ?u32 = null,

    pub fn connect(
        a: std.mem.Allocator,
        display: ?[]const u8,
        runtime_dir: ?[]const u8,
        purpose: Purpose,
    ) !*Client {
        const transport = try a.create(wire.UnixTransport);
        transport.* = try wire.UnixTransport.init(display, runtime_dir);

        const self = try a.create(Client);
        self.* = .{
            .a = a,
            .transport = transport,
            .conn = undefined,
            .user_ctx = null,
            .user_event = null,
        };
        self.conn = try wire.Connection.init(a, transport.transport(), self, eventHandler);

        errdefer self.deinit();
        try self.discover(purpose);
        if (self.fatal) |e| return e;
        return self;
    }

    pub fn setUserHook(self: *Client, ctx: ?*anyopaque, f: ?UserEventFn) void {
        self.user_ctx = ctx;
        self.user_event = f;
    }

    pub fn refreshSeat(self: *Client) !void {
        try self.setupSeat();
    }

    pub fn deinit(self: *Client) void {
        self.conn.deinit();
        self.transport.close();
        for (self.outputs.items) |o| self.a.destroy(o);
        self.outputs.deinit(self.a);
        self.globals.deinit(self.a);
    }

    fn discover(self: *Client, purpose: Purpose) !void {
        self.registry_id = try self.conn.getRegistry();
        try self.conn.roundtrip();
        if (self.fatal) |e| return e;

        if (purpose == .registry) return;
        self.shm_id = try self.bindByName("wl_shm", &protocol.wl_shm.iface, 1);
        if (purpose == .overlay) {
            self.compositor_id = try self.bindByName("wl_compositor", &protocol.wl_compositor.iface, 4);
            self.subcompositor_id = try self.bindByName("wl_subcompositor", &protocol.wl_subcompositor.iface, 1);
            self.wm_base_id = try self.bindByName("xdg_wm_base", &protocol.xdg_wm_base.iface, 2);
            self.output_manager_id = try self.bindByName("zxdg_output_manager_v1", &protocol.zxdg_output_manager_v1.iface, 3);
            self.seat_id = try self.bindByName("wl_seat", &protocol.wl_seat.iface, 5);
            self.viewporter_id = try self.bindByName("wp_viewporter", &protocol.wp_viewporter.iface, 1);
            self.cursor_shape_manager_id = self.bindOptional("wp_cursor_shape_manager_v1", &protocol.wp_cursor_shape_manager_v1.iface, 1);
            self.data_device_manager_id = try self.bindByName("wl_data_device_manager", &protocol.wl_data_device_manager.iface, 3);
        } else {
            self.output_manager_id = self.bindOptional("zxdg_output_manager_v1", &protocol.zxdg_output_manager_v1.iface, 3);
        }

        // Create an xdg_output for every wl_output so we get stable connector
        // names (needed to address KWin's CaptureScreen) and logical geometry.
        for (self.globals.items) |g| {
            if (!std.mem.eql(u8, g.interface, "wl_output")) continue;
            const out = try self.a.create(Output);
            out.* = .{ .client = self, .registry_name = g.name };
            try self.outputs.append(self.a, out);

            out.id = try self.conn.bind(self.registry_id, g.name, &protocol.wl_output.iface, @min(g.version, 4));
            if (self.conn.findProxy(out.id)) |p| p.data = @ptrCast(out);

            if (self.output_manager_id != 0) {
                const xdg_id = try self.conn.allocateId();
                try self.conn.register(xdg_id, &protocol.zxdg_output_v1.iface, @ptrCast(out));
                out.xdg_id = xdg_id;
                try self.conn.request(self.output_manager_id, &protocol.zxdg_output_manager_v1.iface, protocol.zxdg_output_manager_v1.Request.get_xdg_output, &.{
                    .{ .new_id = xdg_id },
                    .{ .object = out.id },
                });
            }
        }

        try self.conn.roundtrip();
        if (self.fatal) |e| return e;
        try self.setupSeat();
    }

    fn setupSeat(self: *Client) !void {
        if (self.seat_id == 0) return;
        if (self.seat.pointer_id == null and (self.seat.capabilities & 1) != 0) {
            const pid = try self.conn.allocateId();
            try self.conn.register(pid, &protocol.wl_pointer.iface, &self.seat);
            self.seat.pointer_id = pid;
            try self.conn.request(self.seat_id, &protocol.wl_seat.iface, protocol.wl_seat.Request.get_pointer, &.{.{ .new_id = pid }});
        }
        if (self.seat.keyboard_id == null and (self.seat.capabilities & 2) != 0) {
            const kid = try self.conn.allocateId();
            try self.conn.register(kid, &protocol.wl_keyboard.iface, &self.seat);
            self.seat.keyboard_id = kid;
            try self.conn.request(self.seat_id, &protocol.wl_seat.iface, protocol.wl_seat.Request.get_keyboard, &.{.{ .new_id = kid }});
        }
        if (self.seat.pointer_id != null and self.cursor_shape_manager_id != 0 and self.cursor_shape_device_id == null) {
            const cid = try self.conn.allocateId();
            try self.conn.register(cid, &protocol.wp_cursor_shape_device_v1.iface, &self.seat);
            self.cursor_shape_device_id = cid;
            try self.conn.request(self.cursor_shape_manager_id, &protocol.wp_cursor_shape_manager_v1.iface, protocol.wp_cursor_shape_manager_v1.Request.get_pointer, &.{
                .{ .new_id = cid },
                .{ .object = self.seat.pointer_id.? },
            });
        }
    }

    pub fn findGlobal(self: *Client, name: []const u8) ?Global {
        for (self.globals.items) |g| {
            if (std.mem.eql(u8, g.interface, name)) return g;
        }
        return null;
    }

    pub fn bindByName(self: *Client, comptime name: []const u8, iface: *const protocol.Interface, max_version: u32) !u32 {
        const g = self.findGlobal(name) orelse {
            std.debug.print("zshot: compositor does not advertise {s}\n", .{name});
            return error.MissingGlobal;
        };
        return self.conn.bind(self.registry_id, g.name, iface, @min(g.version, max_version));
    }

    pub fn bindOptional(self: *Client, comptime name: []const u8, iface: *const protocol.Interface, max_version: u32) u32 {
        const g = self.findGlobal(name) orelse return 0;
        return self.conn.bind(self.registry_id, g.name, iface, @min(g.version, max_version)) catch 0;
    }

    pub fn roundtrip(self: *Client) !void {
        try self.conn.roundtrip();
        if (self.fatal) |e| return e;
    }

    pub fn pump(self: *Client, timeout_ms: i32) !bool {
        const got = try self.conn.pumpOnce(timeout_ms);
        if (self.fatal) |e| return e;
        return got;
    }

    pub fn outputByName(self: *Client, name: []const u8) ?*Output {
        for (self.outputs.items) |o| {
            if (!o.removed and std.mem.eql(u8, o.name(), name)) return o;
        }
        return null;
    }

    fn eventHandler(ctx: ?*anyopaque, proxy: wire.Proxy, opcode: u16, args: []const wire.Value) void {
        const self: *Client = @ptrCast(@alignCast(ctx.?));
        self.handleEvent(proxy, opcode, args);
    }

    fn handleEvent(self: *Client, proxy: wire.Proxy, opcode: u16, args: []const wire.Value) void {
        // Used only for physical key codes. This fd can arrive while a native
        // screenshot is in flight, before the overlay handler is installed.
        if (proxy.iface == &protocol.wl_keyboard.iface and opcode == protocol.wl_keyboard.Event.keymap) {
            if (args[1].asFd()) |fd| @import("../csys.zig").close(fd);
            return;
        }
        if (proxy.iface == &protocol.wl_registry.iface) {
            self.onRegistry(opcode, args) catch |e| {
                self.fatal = e;
            };
            return;
        }
        if (proxy.iface == &protocol.wl_output.iface) {
            const out: *Output = @ptrCast(@alignCast(proxy.data orelse return));
            self.onOutput(out, opcode, args);
            return;
        }
        if (proxy.iface == &protocol.zxdg_output_v1.iface) {
            const out: *Output = @ptrCast(@alignCast(proxy.data orelse return));
            self.onXdgOutput(out, opcode, args);
            return;
        }
        if (proxy.iface == &protocol.xdg_wm_base.iface) {
            if (opcode == protocol.xdg_wm_base.Event.ping) {
                if (args.len >= 1) {
                    if (args[0].asUint()) |serial| {
                        self.conn.request(proxy.id, &protocol.xdg_wm_base.iface, protocol.xdg_wm_base.Request.pong, &.{.{ .uint = serial }}) catch |e| {
                            self.fatal = e;
                        };
                    }
                }
            }
            return;
        }
        if (proxy.iface == &protocol.wl_seat.iface) {
            if (opcode == protocol.wl_seat.Event.capabilities) {
                if (args.len >= 1) {
                    if (args[0].asUint()) |caps| self.seat.capabilities = caps;
                }
            }
            if (self.user_event) |f| f(self.user_ctx, proxy, opcode, args);
            return;
        }
        if (self.user_event) |f| f(self.user_ctx, proxy, opcode, args);
    }

    fn onRegistry(self: *Client, opcode: u16, args: []const wire.Value) !void {
        if (opcode == protocol.wl_registry.Event.global) {
            if (args.len < 3) return;
            const name = args[0].asUint() orelse return;
            const iface_name = args[1].asString() orelse return;
            const version = args[2].asUint() orelse return;
            const copy = try self.a.dupe(u8, iface_name);
            try self.globals.append(self.a, .{ .name = name, .interface = copy, .version = version });
        } else if (opcode == protocol.wl_registry.Event.global_remove) {
            if (args.len < 1) return;
            const name = args[0].asUint() orelse return;
            for (self.outputs.items) |o| {
                if (o.registry_name == name) o.removed = true;
            }
        }
    }

    fn onOutput(self: *Client, out: *Output, opcode: u16, args: []const wire.Value) void {
        _ = self;
        switch (opcode) {
            protocol.wl_output.Event.scale => {
                if (args.len >= 1) {
                    if (args[0].asInt()) |v| out.scale = v;
                }
            },
            protocol.wl_output.Event.geometry => {
                // x, y, physical_width, physical_height, subpixel (int),
                // make (string), model (string), transform (int enum).
                if (args.len >= 8) {
                    if (args[7].asInt()) |v| out.transform = @intCast(@max(v, 0));
                }
            },
            protocol.wl_output.Event.name => {
                if (args.len >= 1) {
                    if (args[0].asString()) |s| out.setName(s);
                }
            },
            protocol.wl_output.Event.description => {
                if (args.len >= 1) {
                    if (args[0].asString()) |s| out.setDescription(s);
                }
            },
            else => {},
        }
    }

    fn onXdgOutput(self: *Client, out: *Output, opcode: u16, args: []const wire.Value) void {
        _ = self;
        switch (opcode) {
            protocol.zxdg_output_v1.Event.logical_position => {
                if (args.len >= 2) {
                    if (args[0].asInt()) |v| out.logical_x = v;
                    if (args[1].asInt()) |v| out.logical_y = v;
                }
            },
            protocol.zxdg_output_v1.Event.logical_size => {
                if (args.len >= 2) {
                    if (args[0].asInt()) |v| out.logical_w = v;
                    if (args[1].asInt()) |v| out.logical_h = v;
                }
            },
            protocol.zxdg_output_v1.Event.name => {
                if (args.len >= 1) {
                    if (args[0].asString()) |s| out.setName(s);
                }
            },
            protocol.zxdg_output_v1.Event.description => {
                if (args.len >= 1) {
                    if (args[0].asString()) |s| out.setDescription(s);
                }
            },
            protocol.zxdg_output_v1.Event.done => out.described = true,
            else => {},
        }
    }
};

/// Low-level connection probe used when the full client cannot start. It only
/// connects, requests the registry and lists globals, so failures point at a
/// specific stage (socket, framing, or missing globals).
pub fn probe(a: std.mem.Allocator, display: ?[]const u8, runtime_dir: ?[]const u8) !void {
    log.info("probe: connecting (WAYLAND_DISPLAY={s}, XDG_RUNTIME_DIR={s})", .{
        display orelse "(unset)", runtime_dir orelse "(unset)",
    });
    const tr = a.create(wire.UnixTransport) catch return error.OutOfMemory;
    tr.* = wire.UnixTransport.init(display, runtime_dir) catch |e| {
        log.err("probe: socket connect failed: {s}", .{@errorName(e)});
        return e;
    };
    defer tr.close();
    log.info("probe: socket connected", .{});

    var ctx = ProbeCtx{ .a = a };
    var conn = wire.Connection.init(a, tr.transport(), &ctx, ProbeCtx.event) catch |e| {
        log.err("probe: connection init failed: {s}", .{@errorName(e)});
        return e;
    };
    defer conn.deinit();

    const reg = conn.getRegistry() catch |e| {
        log.err("probe: get_registry request failed: {s}", .{@errorName(e)});
        return e;
    };
    _ = reg;
    log.info("probe: sent get_registry; waiting for globals", .{});
    conn.roundtrip() catch |e| {
        log.err("probe: registry roundtrip failed: {s}", .{@errorName(e)});
        if (conn.errorMessage().len > 0) {
            log.err("probe: compositor error {d}: {s}", .{ conn.errorCode(), conn.errorMessage() });
        }
        return e;
    };
    log.info("probe: registry roundtrip ok, {d} global(s)", .{ctx.globals.items.len});
    for (ctx.globals.items) |g| {
        log.info("  {s} version {d}", .{ g.interface, g.version });
    }

    const required = [_][]const u8{
        "wl_compositor", "wl_shm",                 "wl_subcompositor",
        "xdg_wm_base",   "zxdg_output_manager_v1", "wl_seat",
        "wp_viewporter", "wl_data_device_manager",
    };
    for (required) |name| {
        var found = false;
        for (ctx.globals.items) |g| {
            if (std.mem.eql(u8, g.interface, name)) found = true;
        }
        if (!found) log.err("probe: required global '{s}' is MISSING", .{name});
    }
}

const ProbeCtx = struct {
    a: std.mem.Allocator,
    globals: std.ArrayList(ProbeGlobal) = .empty,

    const ProbeGlobal = struct { interface: []const u8, version: u32 };

    fn event(ctx: ?*anyopaque, proxy: wire.Proxy, opcode: u16, args: []const wire.Value) void {
        const self: *ProbeCtx = @ptrCast(@alignCast(ctx.?));
        if (proxy.iface != &protocol.wl_registry.iface) return;
        if (opcode != protocol.wl_registry.Event.global) return;
        if (args.len < 3) return;
        const iface = args[1].asString() orelse return;
        const version = args[2].asUint() orelse return;
        const copy = self.a.dupe(u8, iface) catch return;
        self.globals.append(self.a, .{ .interface = copy, .version = version }) catch {};
    }
};
