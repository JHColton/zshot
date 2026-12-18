//! Frozen drag-to-capture overlay for KDE Wayland.
//!
//! One layer surface or fullscreen toplevel per output. The parent surface carries
//! the frozen frame; a single ARGB canvas above it dims everything outside the
//! selection and leaves a transparent hole inside it, and draws the border and
//! crosshair. A badge subsurface shows the pixel size.
//!
//! Drags are tracked in global logical coordinates (real output offsets
//! preserved), so a selection can span outputs; each overlay displays its
//! intersection with the global rect. Selections fully inside one output
//! keep the single-frame crop path; spanning selections are stitched by
//! the caller (see img/stitch.zig).
//!
//! Updates repaint only the symmetric difference between the old and new
//! selection plus the old/new chrome bands, so cost follows pointer movement
//! rather than selection area.

const std = @import("std");
const csys = @import("../csys.zig");
const log = @import("../log.zig");
const wire = @import("../wl/wire.zig");
const protocol = @import("protocol");
const wlclient = @import("../wl/client.zig");
const shm = @import("../wl/shm.zig");
const capture = @import("../capture/backend.zig");
const Layer = protocol.zwlr_layer_surface_v1;
const Shell = protocol.zwlr_layer_shell_v1;
pub const selection = @import("selection.zig");
const badge_mod = @import("badge.zig");

pub const Config = struct {
    dim: bool = true,
    dim_opacity: f32 = 0.45,
    border_width: i32 = 2,
    crosshair: bool = true,
    show_size: bool = true,
    include_cursor: bool = false,
    min_size: i32 = 2,
};

pub const Result = union(enum) {
    /// Selection fully inside one output: crop that frame directly.
    single: struct {
        output: *wlclient.Output,
        frame: *capture.Frame,
        rect: selection.Rect, // logical coordinates on that output
        mods: u32,
        serial: u32,
    },
    /// Selection spanning outputs (or extending into dead space between
    /// them): rect is in global logical coordinates; the caller stitches
    /// the intersected outputs (see img/stitch.zig).
    span: struct {
        rect: selection.Rect,
        mods: u32,
        serial: u32,
    },
};

pub const Error = error{
    NoOutputs,
    ConfigureTimeout,
    OutOfMemory,
    CaptureFailed,
    PoolFailed,
};

const Point = struct { x: i32 = 0, y: i32 = 0 };

const Child = struct {
    surface: u32,
    subsurface: u32,
    viewport: u32,
    attached: ?u32 = null,
    pos_x: i32 = 0,
    pos_y: i32 = 0,
    vp_w: i32 = 0,
    vp_h: i32 = 0,
};

const Overlay = struct {
    app: *App,
    output: *wlclient.Output,
    frame: *capture.Frame,

    surface: u32 = 0,
    xdg_surface: u32 = 0,
    toplevel: u32 = 0,
    layer: u32 = 0,
    viewport: u32 = 0,

    configured_surface: bool = false,
    configured_toplevel: bool = false,
    acked: bool = false,
    config_serial: u32 = 0,
    pending_w: i32 = 0,
    pending_h: i32 = 0,
    logical_w: i32 = 0,
    logical_h: i32 = 0,

    frame_buffer: u32 = 0,

    canvas: *Child = undefined,
    badge: *Child = undefined,
    badge_obj: *badge_mod.Badge = undefined,
    canvas_pool: *shm.Pool = undefined,
    canvas_buffer: u32 = 0,
    canvas_map: []align(std.heap.page_size_min) u8 = undefined,
    canvas_stride: u32 = 0,
    canvas_old_border: [4]selection.Rect = .{ .{}, .{}, .{}, .{} },
    canvas_old_cross: [2]selection.Rect = .{ .{}, .{} },

    sel_rect: selection.Rect = .{},
    dragging: bool = false,
    built: bool = false,
    pools_live: bool = false,
    frame_cb: ?u32 = null,
    badge_text: [64]u8 = undefined,
    badge_len: usize = 0,
    badge_scale: i32 = 0,
    badge_used: badge_mod.TextRect = .{ .w = 0, .h = 0 },

    fn scaleX(self: *const Overlay) f64 {
        if (self.logical_w <= 0) return 1;
        return @as(f64, @floatFromInt(self.frame.width)) / @as(f64, @floatFromInt(self.logical_w));
    }

    fn scaleY(self: *const Overlay) f64 {
        if (self.logical_h <= 0) return 1;
        return @as(f64, @floatFromInt(self.frame.height)) / @as(f64, @floatFromInt(self.logical_h));
    }
};

const Pointer = struct {
    surface: ?u32 = null,
    x: i32 = 0,
    y: i32 = 0,
    serial: u32 = 0,
    down: bool = false,
};

const Keyboard = struct {
    focus: ?u32 = null,
    mods: u32 = 0,
    serial: u32 = 0,
};

pub const App = struct {
    a: std.mem.Allocator,
    client: *wlclient.Client,
    cfg: Config,
    shell: u32 = 0,
    overlays: std.ArrayList(*Overlay) = .empty,
    frames: std.ArrayList(*capture.Frame) = .empty,

    pointer: Pointer = .{},
    /// Pointer position in global logical coordinates (output origin +
    /// surface-local), tracked across outputs so a drag can span them.
    /// `pointer` above stays surface-local for the focused surface.
    virtual_pointer: Point = .{},
    keyboard: Keyboard = .{},
    /// Overlay where the current drag started (pacing/frame-callback anchor).
    drag: ?*Overlay = null,
    drag_start_virtual: Point = .{},
    cursor_device: ?u32 = null,

    result: ?Result = null,
    last_serial: u32 = 0,
    cancelled: bool = false,
    fatal: ?anyerror = null,
    started_ms: i64 = 0,
    pending_refresh: bool = false,

    pub fn deinit(self: *App) void {
        self.client.setUserHook(null, null);
        for (self.overlays.items) |ov| teardownOverlay(self, ov);
        dropPools(self);
        self.overlays.deinit(self.a);
        for (self.frames.items) |f| {
            f.deinit();
            self.a.destroy(f);
        }
        self.frames.deinit(self.a);
    }

    fn req(self: *App, id: u32, iface: *const protocol.Interface, opcode: u16, args: []const wire.Value) void {
        self.client.conn.request(id, iface, opcode, args) catch |e| {
            if (self.fatal == null) self.fatal = e;
        };
    }

    fn flush(self: *App) void {
        self.client.conn.flush() catch |e| {
            if (self.fatal == null) self.fatal = e;
        };
    }
};

pub fn start(
    a: std.mem.Allocator,
    client: *wlclient.Client,
    backend: ?*capture.Backend,
    cfg: Config,
) !*App {
    const app = try a.create(App);
    app.* = .{
        .a = a,
        .client = client,
        .cfg = cfg,
        .started_ms = csys.nowMs(),
    };
    errdefer app.deinit();
    // Keep KWin's existing fullscreen path. Native backends can place the
    // overlay independently of the window manager's tiling policy.
    const native = if (backend) |b| b.kind != .kwin else blk: {
        const caps = capture.Capabilities.detect(client);
        break :blk caps.ext or caps.wlr;
    };
    if (native) app.shell = client.bindOptional(Shell.iface.name, &Shell.iface, 1);
    client.setUserHook(app, userEvent);
    // Seat capabilities may have arrived during discovery; make sure the
    // pointer/keyboard (and cursor-shape device) exist before we need input.
    client.refreshSeat() catch {};
    app.cursor_device = client.cursor_shape_device_id;

    // Capture pumps the shared connection. Only start configuring surfaces
    // after all captures so a configure cannot be eaten by the capture hook.
    var outputs: std.ArrayList(*wlclient.Output) = .empty;
    defer outputs.deinit(a);
    for (client.outputs.items) |o| {
        if (o.removed or o.logical_w <= 0 or o.logical_h <= 0) continue;
        if (backend) |b| if (b.kind == .kwin and o.name().len == 0) continue;
        try outputs.append(a, o);
        const frame = try a.create(capture.Frame);
        try app.frames.ensureUnusedCapacity(a, 1);
        frame.* = if (backend) |b| b.captureOutput(o, cfg.include_cursor) catch |e| {
            log.err("failed to capture {s}: {s}", .{ o.name(), @errorName(e) });
            return e;
        } else try synthFrame(a, o);
        app.frames.appendAssumeCapacity(frame);
    }
    if (outputs.items.len == 0) return Error.NoOutputs;
    for (outputs.items, app.frames.items) |o, frame| {
        if (o.removed) return error.InvalidScreen;
        try createWindow(app, o, frame);
    }

    // Wait for configure events, then build the chrome and map the windows.
    const deadline = csys.nowMs() + 3000;
    while (true) {
        var all = true;
        for (app.overlays.items) |ov| {
            if (!ov.configured_surface or !ov.configured_toplevel) all = false;
        }
        if (app.cancelled) return error.Cancelled;
        if (all) break;
        if (csys.nowMs() > deadline) return Error.ConfigureTimeout;
        _ = client.pump(100) catch |e| return e;
        if (app.fatal) |e| return e;
    }

    for (app.overlays.items) |ov| try buildChrome(app, ov);
    app.flush();
    return app;
}

/// Synthetic frame for `--demo` (no D-Bus/capture required).
fn synthFrame(a: std.mem.Allocator, o: *wlclient.Output) !capture.Frame {
    const w: u32 = @intCast(@max(o.logical_w, 1));
    const h: u32 = @intCast(@max(o.logical_h, 1));
    const stride: u32 = w * 4;
    const pixels = try a.alloc(u8, @as(usize, stride) * h);
    errdefer a.free(pixels);
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const off = @as(usize, y) * stride;
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const r: u8 = @intCast(@min(255, (x * 255) / @max(w, 1)));
            const g: u8 = @intCast(@min(255, (y * 255) / @max(h, 1)));
            const checker: u8 = if (((x / 64) + (y / 64)) % 2 == 0) 40 else 0;
            const b: u8 = @intCast(@min(255, 80 + checker));
            const p = off + @as(usize, x) * 4;
            pixels[p + 0] = b;
            pixels[p + 1] = g;
            pixels[p + 2] = r;
            pixels[p + 3] = 255;
        }
    }
    return .{
        .a = a,
        .width = w,
        .height = h,
        .stride = stride,
        .format = 6,
        .scale = 1.0,
        .screen = try a.dupe(u8, o.name()),
        .pixels = pixels,
        .storage = pixels,
    };
}

fn createWindow(app: *App, output: *wlclient.Output, frame: *capture.Frame) !void {
    const c = app.client;
    const ov = try app.a.create(Overlay);
    ov.* = .{ .app = app, .output = output, .frame = frame };

    ov.surface = try c.conn.allocateId();
    try c.conn.register(ov.surface, &protocol.wl_surface.iface, @ptrCast(ov));
    try c.conn.request(c.compositor_id, &protocol.wl_compositor.iface, protocol.wl_compositor.Request.create_surface, &.{.{ .new_id = ov.surface }});

    if (app.shell != 0) {
        ov.layer = try c.conn.allocateId();
        try c.conn.register(ov.layer, &Layer.iface, @ptrCast(ov));
        try c.conn.request(app.shell, &Shell.iface, Shell.Request.get_layer_surface, &.{
            .{ .new_id = ov.layer },               .{ .object = ov.surface }, .{ .object = output.id },
            .{ .uint = Shell.Enum.layer.overlay }, .{ .string = "zshot" },
        });
        const anchor = Layer.Enum.anchor;
        try c.conn.request(ov.layer, &Layer.iface, Layer.Request.set_anchor, &.{
            .{ .uint = anchor.top | anchor.bottom | anchor.left | anchor.right },
        });
        try c.conn.request(ov.layer, &Layer.iface, Layer.Request.set_size, &.{ .{ .uint = 0 }, .{ .uint = 0 } });
        try c.conn.request(ov.layer, &Layer.iface, Layer.Request.set_exclusive_zone, &.{.{ .int = -1 }});
        try c.conn.request(ov.layer, &Layer.iface, Layer.Request.set_keyboard_interactivity, &.{.{ .uint = Layer.Enum.keyboard_interactivity.exclusive }});
    } else {
        ov.xdg_surface = try c.conn.allocateId();
        try c.conn.register(ov.xdg_surface, &protocol.xdg_surface.iface, @ptrCast(ov));
        try c.conn.request(c.wm_base_id, &protocol.xdg_wm_base.iface, protocol.xdg_wm_base.Request.get_xdg_surface, &.{
            .{ .new_id = ov.xdg_surface },
            .{ .object = ov.surface },
        });

        ov.toplevel = try c.conn.allocateId();
        try c.conn.register(ov.toplevel, &protocol.xdg_toplevel.iface, @ptrCast(ov));
        try c.conn.request(ov.xdg_surface, &protocol.xdg_surface.iface, protocol.xdg_surface.Request.get_toplevel, &.{.{ .new_id = ov.toplevel }});

        try c.conn.request(ov.toplevel, &protocol.xdg_toplevel.iface, protocol.xdg_toplevel.Request.set_title, &.{.{ .string = "zshot" }});
        try c.conn.request(ov.toplevel, &protocol.xdg_toplevel.iface, protocol.xdg_toplevel.Request.set_app_id, &.{.{ .string = "zshot" }});
        try c.conn.request(ov.toplevel, &protocol.xdg_toplevel.iface, protocol.xdg_toplevel.Request.set_fullscreen, &.{.{ .object = output.id }});
    }
    try c.conn.request(ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.commit, &.{});

    try app.overlays.append(app.a, ov);
}

fn buildChrome(app: *App, ov: *Overlay) !void {
    if (ov.built) return;
    const c = app.client;

    ov.logical_w = if (ov.pending_w > 0) ov.pending_w else ov.output.logical_w;
    ov.logical_h = if (ov.pending_h > 0) ov.pending_h else ov.output.logical_h;
    if (ov.logical_w <= 0 or ov.logical_h <= 0) return Error.ConfigureTimeout;

    // Parent viewport shows the frozen frame at the full logical size.
    ov.viewport = try createViewport(app, ov.surface);
    app.req(ov.viewport, &protocol.wp_viewport.iface, protocol.wp_viewport.Request.set_source, &.{
        .{ .fixed = toFixed(0) },
        .{ .fixed = toFixed(0) },
        .{ .fixed = toFixed(@intCast(ov.frame.width)) },
        .{ .fixed = toFixed(@intCast(ov.frame.height)) },
    });
    app.req(ov.viewport, &protocol.wp_viewport.iface, protocol.wp_viewport.Request.set_destination, &.{
        .{ .int = ov.logical_w },
        .{ .int = ov.logical_h },
    });

    const stride: u32 = ov.frame.stride;
    // Native captures and KWin already use a pool. Only the synthetic
    // demo frame needs to be moved from heap storage into shared memory.
    if (ov.frame.pool == null) {
        const pool = try shm.createPool(app.a, c, ov.frame.pixels.len);
        @memcpy(pool.map, ov.frame.pixels);
        app.a.free(ov.frame.pixels);
        ov.frame.pool = pool;
        ov.frame.pixels = pool.map;
        ov.frame.storage = &.{};
        ov.frame.pixels_owned = false;
    }
    ov.frame_buffer = try shm.createBuffer(app.a, c, ov.frame.pool.?.id, 0, ov.frame.width, ov.frame.height, stride, 0);

    app.req(ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.set_buffer_scale, &.{.{ .int = 1 }});
    app.req(ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.attach, &.{
        .{ .object = ov.frame_buffer },
        .{ .int = 0 },
        .{ .int = 0 },
    });
    app.req(ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.damage, &.{
        .{ .int = 0 },
        .{ .int = 0 },
        .{ .int = ov.logical_w },
        .{ .int = ov.logical_h },
    });

    var prev: u32 = ov.surface;
    ov.canvas = try addChild(app, ov, prev, null);
    prev = ov.canvas.surface;
    ov.canvas_stride = @intCast(ov.logical_w * 4);
    const canvas_size = @as(usize, ov.canvas_stride) * @as(usize, @intCast(ov.logical_h));
    ov.canvas_pool = try shm.createPool(app.a, c, canvas_size);
    ov.canvas_map = ov.canvas_pool.map;
    @memset(ov.canvas_map, 0);
    if (app.cfg.dim) {
        const a: u8 = @intFromFloat(@max(@min(app.cfg.dim_opacity, 1.0), 0.0) * 255.0);
        canvasFill(ov, .{ .x = 0, .y = 0, .w = ov.logical_w, .h = ov.logical_h }, .{ .b = 0, .g = 0, .r = 0, .a = a });
    }
    ov.canvas_buffer = try shm.createBuffer(app.a, c, ov.canvas_pool.id, 0, @intCast(ov.logical_w), @intCast(ov.logical_h), ov.canvas_stride, 0);
    setAttached(app, ov.canvas, ov.canvas_buffer);
    setViewport(app, ov.canvas, .{ .x = 0, .y = 0, .w = ov.logical_w, .h = ov.logical_h }, ov.logical_w, ov.logical_h);
    setPosition(app, ov.canvas, 0, 0);
    commitChild(app, ov.canvas, ov.logical_w, ov.logical_h);

    ov.badge = try addChild(app, ov, prev, null);
    ov.badge_obj = try badge_mod.Badge.init(app.a, c);
    app.req(ov.badge.viewport, &protocol.wp_viewport.iface, protocol.wp_viewport.Request.set_source, &.{
        .{ .fixed = toFixed(0) },
        .{ .fixed = toFixed(0) },
        .{ .fixed = toFixed(1) },
        .{ .fixed = toFixed(1) },
    });
    app.req(ov.badge.viewport, &protocol.wp_viewport.iface, protocol.wp_viewport.Request.set_destination, &.{
        .{ .int = 1 },
        .{ .int = 1 },
    });

    app.req(ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.commit, &.{});
    ov.built = true;
    ov.pools_live = true;
    app.flush();
}

fn createViewport(app: *App, surface: u32) !u32 {
    const id = try app.client.conn.allocateId();
    try app.client.conn.register(id, &protocol.wp_viewport.iface, null);
    try app.client.conn.request(app.client.viewporter_id, &protocol.wp_viewporter.iface, protocol.wp_viewporter.Request.get_viewport, &.{
        .{ .new_id = id },
        .{ .object = surface },
    });
    return id;
}

fn addChild(app: *App, ov: *Overlay, above: u32, buffer: ?u32) !*Child {
    const c = app.client;
    const child = try app.a.create(Child);
    child.* = .{ .surface = 0, .subsurface = 0, .viewport = 0 };

    child.surface = try c.conn.allocateId();
    try c.conn.register(child.surface, &protocol.wl_surface.iface, @ptrCast(ov));
    try c.conn.request(c.compositor_id, &protocol.wl_compositor.iface, protocol.wl_compositor.Request.create_surface, &.{.{ .new_id = child.surface }});

    child.subsurface = try c.conn.allocateId();
    try c.conn.register(child.subsurface, &protocol.wl_subsurface.iface, null);
    try c.conn.request(c.subcompositor_id, &protocol.wl_subcompositor.iface, protocol.wl_subcompositor.Request.get_subsurface, &.{
        .{ .new_id = child.subsurface },
        .{ .object = child.surface },
        .{ .object = ov.surface },
    });

    child.viewport = try createViewport(app, child.surface);

    // Children must never receive input; the parent handles it.
    const region = try c.conn.allocateId();
    try c.conn.register(region, &protocol.wl_region.iface, null);
    try c.conn.request(c.compositor_id, &protocol.wl_compositor.iface, protocol.wl_compositor.Request.create_region, &.{.{ .new_id = region }});
    try c.conn.request(child.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.set_input_region, &.{.{ .object = region }});
    try c.conn.request(region, &protocol.wl_region.iface, protocol.wl_region.Request.destroy, &.{});

    try c.conn.request(child.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.set_buffer_scale, &.{.{ .int = 1 }});
    if (buffer) |b| {
        try c.conn.request(child.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.attach, &.{
            .{ .object = b },
            .{ .int = 0 },
            .{ .int = 0 },
        });
        child.attached = b;
    }

    try c.conn.request(child.subsurface, &protocol.wl_subsurface.iface, protocol.wl_subsurface.Request.place_above, &.{.{ .object = above }});
    return child;
}

fn commitChild(app: *App, child: *Child, w: i32, h: i32) void {
    if (w > 0 and h > 0) {
        app.req(child.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.damage, &.{
            .{ .int = 0 },
            .{ .int = 0 },
            .{ .int = w },
            .{ .int = h },
        });
    }
    app.req(child.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.commit, &.{});
}

fn setAttached(app: *App, child: *Child, buffer: ?u32) void {
    if (child.attached == buffer) return;
    app.req(child.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.attach, &.{
        .{ .object = buffer },
        .{ .int = 0 },
        .{ .int = 0 },
    });
    child.attached = buffer;
}

fn setViewport(app: *App, child: *Child, src: ?selection.Rect, dst_w: i32, dst_h: i32) void {
    if (src) |s| {
        app.req(child.viewport, &protocol.wp_viewport.iface, protocol.wp_viewport.Request.set_source, &.{
            .{ .fixed = toFixed(s.x) },
            .{ .fixed = toFixed(s.y) },
            .{ .fixed = toFixed(s.w) },
            .{ .fixed = toFixed(s.h) },
        });
    }
    if (child.vp_w != dst_w or child.vp_h != dst_h) {
        app.req(child.viewport, &protocol.wp_viewport.iface, protocol.wp_viewport.Request.set_destination, &.{
            .{ .int = dst_w },
            .{ .int = dst_h },
        });
        child.vp_w = dst_w;
        child.vp_h = dst_h;
    }
}

fn setPosition(app: *App, child: *Child, x: i32, y: i32) void {
    if (child.pos_x == x and child.pos_y == y) return;
    app.req(child.subsurface, &protocol.wl_subsurface.iface, protocol.wl_subsurface.Request.set_position, &.{
        .{ .int = x },
        .{ .int = y },
    });
    child.pos_x = x;
    child.pos_y = y;
}

fn logicalRect(ov: *Overlay) selection.Rect {
    return .{
        .x = ov.output.logical_x,
        .y = ov.output.logical_y,
        .w = ov.logical_w,
        .h = ov.logical_h,
    };
}

/// Union of all overlay logical rects (the clamp target for a drag).
fn outputBounds(app: *App) selection.Rect {
    var min_x: i32 = std.math.maxInt(i32);
    var min_y: i32 = std.math.maxInt(i32);
    var max_x: i32 = std.math.minInt(i32);
    var max_y: i32 = std.math.minInt(i32);
    var any = false;
    for (app.overlays.items) |ov| {
        const r = logicalRect(ov);
        if (r.isEmpty()) continue;
        any = true;
        min_x = @min(min_x, r.x);
        min_y = @min(min_y, r.y);
        max_x = @max(max_x, r.x + r.w);
        max_y = @max(max_y, r.y + r.h);
    }
    if (!any) return .{};
    return .{ .x = min_x, .y = min_y, .w = max_x - min_x, .h = max_y - min_y };
}

/// Highest frame scale (device px per logical px) across all outputs —
/// the common scale a spanning selection is stitched at.
fn maxScale(app: *App) f64 {
    var s: f64 = 1;
    for (app.overlays.items) |ov| {
        if (ov.logical_w > 0) {
            s = @max(s, ov.scaleX());
        }
    }
    return s;
}

/// Global selection rect, clamped to the union of all outputs. For a
/// within-one-output drag this is exactly the old per-output rect.
fn currentRect(app: *App) selection.Rect {
    if (app.drag == null) return .{};
    const r = if ((app.keyboard.mods & 1) != 0)
        selection.squareFrom(app.drag_start_virtual.x, app.drag_start_virtual.y, app.virtual_pointer.x, app.virtual_pointer.y)
    else
        selection.normalize(app.drag_start_virtual.x, app.drag_start_virtual.y, app.virtual_pointer.x, app.virtual_pointer.y);
    return selection.intersect(r, outputBounds(app));
}

/// Intersection of a global rect with one output, in surface-local coords.
fn localRect(ov: *Overlay, grect: selection.Rect) selection.Rect {
    const i = selection.intersect(grect, logicalRect(ov));
    if (i.isEmpty()) return .{};
    return selection.translated(i, -ov.output.logical_x, -ov.output.logical_y);
}

fn localPointer(app: *App, ov: *Overlay) Point {
    return .{
        .x = app.virtual_pointer.x - ov.output.logical_x,
        .y = app.virtual_pointer.y - ov.output.logical_y,
    };
}

fn requestFrame(app: *App, ov: *Overlay) void {
    if (ov.frame_cb != null) return;
    const id = app.client.conn.allocateId() catch return;
    app.client.conn.register(id, &protocol.wl_callback.iface, null) catch return;
    app.client.conn.request(ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.frame, &.{.{ .new_id = id }}) catch return;
    ov.frame_cb = id;
}

fn markDirty(app: *App, ov: *Overlay) void {
    app.pending_refresh = true;
    if (ov.frame_cb == null) {
        app.pending_refresh = false;
        refresh(app);
    }
}

fn onFrameDone(app: *App, id: u32, args: []const wire.Value) void {
    _ = args;
    var found: ?*Overlay = null;
    for (app.overlays.items) |ov| {
        if (ov.frame_cb == id) {
            found = ov;
            break;
        }
    }
    const ov = found orelse return;
    ov.frame_cb = null;
    app.client.conn.destroyProxy(id);
    if (app.pending_refresh and app.drag == ov and !app.cancelled) {
        app.pending_refresh = false;
        refresh(app);
    }
}

fn refresh(app: *App) void {
    const start_ov = app.drag orelse return;
    // Ask for the next presented frame before committing; the callback is the
    // pacing signal, so a 60 Hz and a 75 Hz output each refresh at their rate.
    // The drag-start output anchors pacing; other outputs are committed with
    // their damage each refresh and present on commit.
    if (start_ov.frame_cb == null) requestFrame(app, start_ov);
    const grect = currentRect(app);
    const span = !selection.containsRect(logicalRect(start_ov), grect);
    var start_committed = false;

    for (app.overlays.items) |ov| {
        const local = localRect(ov, grect);
        const prev = ov.sel_rect;
        if (local.isEmpty() and prev.isEmpty()) continue;
        if (local.isEmpty()) {
            hideSelection(app, ov, prev);
        } else {
            const badge_px: ?selection.PixelRect = if (span and ov == start_ov) blk: {
                const s = maxScale(app);
                break :blk .{
                    .x = 0,
                    .y = 0,
                    .w = @intFromFloat(@round(@as(f64, @floatFromInt(@max(grect.w, 0))) * s)),
                    .h = @intFromFloat(@round(@as(f64, @floatFromInt(@max(grect.h, 0))) * s)),
                };
            } else null;
            showSelection(app, ov, local, prev, badge_px, span and ov != start_ov);
        }
        ov.sel_rect = local;

        // Subsurface moves/resizes are damaged by the compositor; the parent only
        // needs a tiny damage to be presented and fire the frame callback.
        damageRect(app, ov, .{ .x = 0, .y = 0, .w = 1, .h = 1 });
        app.req(ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.commit, &.{});
        if (ov == start_ov) start_committed = true;
    }
    if (!start_committed) {
        // Invariant the pacing depends on: every refresh must commit the
        // drag-start surface at least once, or the frame callback requested
        // above never fires, pending_refresh is never serviced, and the
        // selection freezes (this bites at drag start, where the rect is
        // still empty and the loop above commits nothing).
        damageRect(app, start_ov, .{ .x = 0, .y = 0, .w = 1, .h = 1 });
        app.req(start_ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.commit, &.{});
    }
    app.flush();
}

const CanvasColor = struct { b: u8, g: u8, r: u8, a: u8 };

fn dimColor(app: *App) CanvasColor {
    if (!app.cfg.dim) return .{ .b = 0, .g = 0, .r = 0, .a = 0 };
    const a: u8 = @intFromFloat(@max(@min(app.cfg.dim_opacity, 1.0), 0.0) * 255.0);
    return .{ .b = 0, .g = 0, .r = 0, .a = a };
}

fn canvasFill(ov: *Overlay, r: selection.Rect, c: CanvasColor) void {
    const x0 = @max(r.x, 0);
    const y0 = @max(r.y, 0);
    const x1 = @min(r.x + r.w, ov.logical_w);
    const y1 = @min(r.y + r.h, ov.logical_h);
    if (x0 >= x1 or y0 >= y1) return;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        const row = @as(usize, @intCast(y)) * ov.canvas_stride;
        while (x < x1) : (x += 1) {
            const off = row + @as(usize, @intCast(x)) * 4;
            ov.canvas_map[off + 0] = c.b;
            ov.canvas_map[off + 1] = c.g;
            ov.canvas_map[off + 2] = c.r;
            ov.canvas_map[off + 3] = c.a;
        }
    }
}

fn canvasDamage(app: *App, ov: *Overlay, r: selection.Rect) void {
    const x0 = @max(r.x, 0);
    const y0 = @max(r.y, 0);
    const x1 = @min(r.x + r.w, ov.logical_w);
    const y1 = @min(r.y + r.h, ov.logical_h);
    if (x0 >= x1 or y0 >= y1) return;
    app.req(ov.canvas.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.damage, &.{
        .{ .int = x0 },
        .{ .int = y0 },
        .{ .int = x1 - x0 },
        .{ .int = y1 - y0 },
    });
}

/// Up to four rectangles covering `a` minus `b`.
fn subtractRect(a: selection.Rect, b: selection.Rect, out: *[4]selection.Rect) usize {
    if (a.isEmpty()) return 0;
    const ax1 = a.x + a.w;
    const ay1 = a.y + a.h;
    const ix0 = @max(a.x, b.x);
    const iy0 = @max(a.y, b.y);
    const ix1 = @min(ax1, b.x + b.w);
    const iy1 = @min(ay1, b.y + b.h);
    if (ix0 >= ix1 or iy0 >= iy1) {
        out[0] = a;
        return 1;
    }
    var n: usize = 0;
    if (iy0 > a.y) {
        out[n] = .{ .x = a.x, .y = a.y, .w = a.w, .h = iy0 - a.y };
        n += 1;
    }
    if (iy1 < ay1) {
        out[n] = .{ .x = a.x, .y = iy1, .w = a.w, .h = ay1 - iy1 };
        n += 1;
    }
    if (ix0 > a.x) {
        out[n] = .{ .x = a.x, .y = iy0, .w = ix0 - a.x, .h = iy1 - iy0 };
        n += 1;
    }
    if (ix1 < ax1) {
        out[n] = .{ .x = ix1, .y = iy0, .w = ax1 - ix1, .h = iy1 - iy0 };
        n += 1;
    }
    return n;
}

fn paintSelection(app: *App, ov: *Overlay, old: selection.Rect, new: selection.Rect) void {
    var rects: [4]selection.Rect = undefined;
    var n = subtractRect(old, new, &rects);
    for (rects[0..n]) |r| {
        canvasFill(ov, r, dimColor(app));
        canvasDamage(app, ov, r);
    }
    n = subtractRect(new, old, &rects);
    for (rects[0..n]) |r| {
        canvasFill(ov, r, .{ .b = 0, .g = 0, .r = 0, .a = 0 });
        canvasDamage(app, ov, r);
    }
}

fn restoreChrome(app: *App, ov: *Overlay, r: selection.Rect, sel: selection.Rect) void {
    // Old chrome sits on top of the base layer: dim outside the selection,
    // transparent inside it. Restore exactly that before drawing new chrome.
    canvasFill(ov, r, dimColor(app));
    canvasDamage(app, ov, r);
    const ix0 = @max(r.x, sel.x);
    const iy0 = @max(r.y, sel.y);
    const ix1 = @min(r.x + r.w, sel.x + sel.w);
    const iy1 = @min(r.y + r.h, sel.y + sel.h);
    if (ix0 < ix1 and iy0 < iy1) {
        const inside = selection.Rect{ .x = ix0, .y = iy0, .w = ix1 - ix0, .h = iy1 - iy0 };
        canvasFill(ov, inside, .{ .b = 0, .g = 0, .r = 0, .a = 0 });
        canvasDamage(app, ov, inside);
    }
}

fn hideSelection(app: *App, ov: *Overlay, prev_rect: selection.Rect) void {
    paintSelection(app, ov, prev_rect, .{});
    for (ov.canvas_old_border) |r| {
        canvasFill(ov, r, dimColor(app));
        canvasDamage(app, ov, r);
    }
    for (ov.canvas_old_cross) |r| {
        canvasFill(ov, r, dimColor(app));
        canvasDamage(app, ov, r);
    }
    ov.canvas_old_border = .{ .{}, .{}, .{}, .{} };
    ov.canvas_old_cross = .{ .{}, .{} };
    app.req(ov.canvas.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.commit, &.{});
    setAttached(app, ov.badge, null);
    app.req(ov.badge.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.commit, &.{});
}

fn showSelection(app: *App, ov: *Overlay, rect: selection.Rect, prev_rect: selection.Rect, badge_px: ?selection.PixelRect, hide_badge: bool) void {
    const pr = selection.mapToPixels(rect, ov.logical_w, ov.logical_h, ov.frame.width, ov.frame.height) orelse return;

    const bw = @max(app.cfg.border_width, 1);
    const strips = [4]selection.Rect{
        .{ .x = rect.x - bw, .y = rect.y - bw, .w = rect.w + 2 * bw, .h = bw }, // top
        .{ .x = rect.x - bw, .y = rect.y + rect.h, .w = rect.w + 2 * bw, .h = bw }, // bottom
        .{ .x = rect.x - bw, .y = rect.y, .w = bw, .h = rect.h }, // left
        .{ .x = rect.x + rect.w, .y = rect.y, .w = bw, .h = rect.h }, // right
    };
    const lp = localPointer(app, ov);
    const vert: selection.Rect = if (lp.x >= 0 and lp.x < ov.logical_w)
        .{ .x = lp.x - @divTrunc(bw, 2), .y = 0, .w = bw, .h = ov.logical_h }
    else
        .{};
    const horiz: selection.Rect = if (lp.y >= 0 and lp.y < ov.logical_h)
        .{ .x = 0, .y = lp.y - @divTrunc(bw, 2), .w = ov.logical_w, .h = bw }
    else
        .{};
    const cross = [2]selection.Rect{ vert, horiz };

    // Reveal/dim only the symmetric difference of the old and new selection;
    // this keeps the update proportional to the movement, not the area.
    paintSelection(app, ov, prev_rect, rect);

    for (ov.canvas_old_border) |r| restoreChrome(app, ov, r, rect);
    for (ov.canvas_old_cross) |r| restoreChrome(app, ov, r, rect);
    const border = CanvasColor{ .b = 255, .g = 255, .r = 255, .a = 255 };
    const cross_col = CanvasColor{ .b = 160, .g = 160, .r = 160, .a = 160 };
    for (strips) |r| {
        canvasFill(ov, r, border);
        canvasDamage(app, ov, r);
    }
    if (app.cfg.crosshair) {
        for (cross) |r| {
            canvasFill(ov, r, cross_col);
            canvasDamage(app, ov, r);
        }
    }
    ov.canvas_old_border = strips;
    ov.canvas_old_cross = if (app.cfg.crosshair) cross else .{ .{}, .{} };
    app.req(ov.canvas.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.commit, &.{});

    if (hide_badge) {
        // Spanning drag: only the drag-start overlay shows the badge (with
        // the stitched size); detach it everywhere else.
        setAttached(app, ov.badge, null);
        app.req(ov.badge.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.commit, &.{});
    }
    if (app.cfg.show_size and !hide_badge) {
        const dims = badge_px orelse pr;
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d} x {d}", .{ dims.w, dims.h }) catch return;
        const ratio = ov.scaleX();
        const s: i32 = @max(1, @as(i32, @intFromFloat(@ceil(ratio))));
        if (s != ov.badge_scale or text.len != ov.badge_len or !std.mem.eql(u8, ov.badge_text[0..ov.badge_len], text)) {
            ov.badge_used = ov.badge_obj.render(text, s);
            @memcpy(ov.badge_text[0..text.len], text);
            ov.badge_len = text.len;
            ov.badge_scale = s;
        }
        const used = ov.badge_used;
        if (used.w == 0 or used.h == 0) return;
        setAttached(app, ov.badge, ov.badge_obj.buffer);
        app.req(ov.badge.viewport, &protocol.wp_viewport.iface, protocol.wp_viewport.Request.set_source, &.{
            .{ .fixed = toFixed(0) },
            .{ .fixed = toFixed(0) },
            .{ .fixed = toFixed(@intCast(used.w)) },
            .{ .fixed = toFixed(@intCast(used.h)) },
        });
        var dw: i32 = @intCast(used.w / @as(u32, @intCast(s)));
        var dh: i32 = @intCast(used.h / @as(u32, @intCast(s)));
        dw = @max(dw, 1);
        dh = @max(dh, 1);
        app.req(ov.badge.viewport, &protocol.wp_viewport.iface, protocol.wp_viewport.Request.set_destination, &.{
            .{ .int = dw },
            .{ .int = dh },
        });
        var bx: i32 = rect.x + 8;
        var by: i32 = rect.y + 8;
        if (bx + dw > ov.logical_w) bx = @max(0, ov.logical_w - dw - 8);
        if (by + dh > ov.logical_h) by = @max(0, rect.y - dh - 8);
        setPosition(app, ov.badge, bx, by);
        commitChild(app, ov.badge, dw, dh);
    }
}

fn damageRect(app: *App, ov: *Overlay, r: selection.Rect) void {
    if (r.isEmpty()) return;
    app.req(ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.damage, &.{
        .{ .int = r.x },
        .{ .int = r.y },
        .{ .int = r.w },
        .{ .int = r.h },
    });
}

fn findBySurface(app: *App, surface: u32) ?*Overlay {
    for (app.overlays.items) |ov| {
        if (ov.surface == surface) return ov;
    }
    return null;
}

fn overlayByXdgSurface(app: *App, id: u32) ?*Overlay {
    for (app.overlays.items) |ov| {
        if (ov.xdg_surface == id) return ov;
    }
    return null;
}

fn overlayByToplevel(app: *App, id: u32) ?*Overlay {
    for (app.overlays.items) |ov| {
        if (ov.toplevel == id) return ov;
    }
    return null;
}

fn toFixed(v: i32) i32 {
    return v * 256;
}

fn fixedToInt(v: i32) i32 {
    return @intFromFloat(@round(@as(f64, @floatFromInt(v)) / 256.0));
}

fn setCursor(app: *App) void {
    const dev = app.cursor_device orelse return;
    app.req(dev, &protocol.wp_cursor_shape_device_v1.iface, protocol.wp_cursor_shape_device_v1.Request.set_shape, &.{
        .{ .uint = app.pointer.serial },
        .{ .uint = protocol.wp_cursor_shape_device_v1.Enum.shape.crosshair },
    });
}

pub fn run(app: *App) !void {
    while (app.result == null and !app.cancelled) {
        if (app.fatal) |e| return e;
        _ = app.client.pump(500) catch |e| {
            if (e == error.ConnClosed) return error.ConnClosed;
            return e;
        };
        for (app.overlays.items) |ov| {
            if (ov.output.removed) {
                app.cancelled = true;
                break;
            }
        }
    }
    if (app.fatal) |e| return e;
}

/// Unmap and destroy all overlay windows (screen goes live again), but
/// keep the shm pools mapped: callers still need frame pixels for
/// encoding. Pair with `dropPools` once encoding is done.
pub fn unmap(app: *App) void {
    for (app.overlays.items) |ov| teardownOverlay(app, ov);
    app.flush();
    // Let the compositor process the unmaps/destroys before the caller frees
    // the shm pools or exits; otherwise a stale frame can linger briefly.
    app.client.roundtrip() catch {};
}

/// Munmap all pool mappings. Must be called before forking the clipboard
/// owner, which would otherwise inherit every overlay pool.
pub fn dropPools(app: *App) void {
    for (app.overlays.items) |ov| {
        if (ov.pools_live) {
            ov.badge_obj.deinit();
            ov.canvas_pool.deinit();
            ov.frame.dropPool();
            ov.pools_live = false;
        }
    }
}

pub fn teardown(app: *App) void {
    unmap(app);
    dropPools(app);
}

fn teardownOverlay(app: *App, ov: *Overlay) void {
    if (ov.surface == 0 or !ov.built) return;
    // The compositor can still deliver the pending callback during unmap.
    ov.frame_cb = null;

    // Unmap first so the frozen frame/dim never flashes while children go away.
    app.req(ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.attach, &.{
        .{ .object = null },
        .{ .int = 0 },
        .{ .int = 0 },
    });
    app.req(ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.commit, &.{});

    for ([_]*Child{ ov.canvas, ov.badge }) |child| {
        app.req(child.subsurface, &protocol.wl_subsurface.iface, protocol.wl_subsurface.Request.destroy, &.{});
        app.req(child.viewport, &protocol.wp_viewport.iface, protocol.wp_viewport.Request.destroy, &.{});
        app.req(child.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.destroy, &.{});
    }
    if (ov.layer != 0) {
        app.req(ov.layer, &Layer.iface, Layer.Request.destroy, &.{});
    } else {
        app.req(ov.toplevel, &protocol.xdg_toplevel.iface, protocol.xdg_toplevel.Request.destroy, &.{});
        app.req(ov.xdg_surface, &protocol.xdg_surface.iface, protocol.xdg_surface.Request.destroy, &.{});
    }
    app.req(ov.viewport, &protocol.wp_viewport.iface, protocol.wp_viewport.Request.destroy, &.{});
    app.req(ov.surface, &protocol.wl_surface.iface, protocol.wl_surface.Request.destroy, &.{});

    app.req(ov.canvas_buffer, &protocol.wl_buffer.iface, protocol.wl_buffer.Request.destroy, &.{});
    app.req(ov.badge_obj.buffer, &protocol.wl_buffer.iface, protocol.wl_buffer.Request.destroy, &.{});
    app.req(ov.frame_buffer, &protocol.wl_buffer.iface, protocol.wl_buffer.Request.destroy, &.{});
    ov.built = false;
}

fn userEvent(ctx: ?*anyopaque, proxy: wire.Proxy, opcode: u16, args: []const wire.Value) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (proxy.iface == &protocol.wl_pointer.iface) {
        onPointer(app, opcode, args);
    } else if (proxy.iface == &protocol.wl_keyboard.iface) {
        onKeyboard(app, opcode, args);
    } else if (proxy.iface == &Layer.iface) {
        const ov: *Overlay = @ptrCast(@alignCast(proxy.data orelse return));
        if (opcode == Layer.Event.closed) {
            app.cancelled = true;
        } else if (opcode == Layer.Event.configure) {
            app.req(ov.layer, &Layer.iface, Layer.Request.ack_configure, &.{.{ .uint = args[0].uint }});
            if (args[1].uint > 65535 or args[2].uint > 65535) {
                app.fatal = error.InvalidFrame;
                return;
            }
            ov.pending_w = @intCast(args[1].uint);
            ov.pending_h = @intCast(args[2].uint);
            ov.configured_surface = true;
            ov.configured_toplevel = true;
        }
    } else if (proxy.iface == &protocol.xdg_surface.iface) {
        const ov = overlayByXdgSurface(app, proxy.id) orelse return;
        if (opcode == protocol.xdg_surface.Event.configure) {
            if (args.len >= 1) {
                if (args[0].asUint()) |serial| ov.config_serial = serial;
            }
            ov.configured_surface = true;
            app.req(ov.xdg_surface, &protocol.xdg_surface.iface, protocol.xdg_surface.Request.ack_configure, &.{
                .{ .uint = ov.config_serial },
            });
        }
    } else if (proxy.iface == &protocol.xdg_toplevel.iface) {
        const ov = overlayByToplevel(app, proxy.id) orelse return;
        if (opcode == protocol.xdg_toplevel.Event.configure) {
            if (args.len >= 2) {
                if (args[0].asInt()) |w| {
                    if (w > 0) ov.pending_w = w;
                }
                if (args[1].asInt()) |h| {
                    if (h > 0) ov.pending_h = h;
                }
            }
            ov.configured_toplevel = true;
        } else if (opcode == protocol.xdg_toplevel.Event.close) {
            app.cancelled = true;
        }
    } else if (proxy.iface == &protocol.wl_callback.iface) {
        onFrameDone(app, proxy.id, args);
    } else if (proxy.iface == &protocol.wl_seat.iface) {
        if (opcode == protocol.wl_seat.Event.capabilities) {
            // Capability changes (e.g. hotplugged mouse) are rare; re-run setup.
            app.client.refreshSeat() catch |e| {
                if (app.fatal == null) app.fatal = e;
            };
            if (app.client.cursor_shape_device_id) |id| app.cursor_device = id;
        }
    }
}

fn onPointer(app: *App, opcode: u16, args: []const wire.Value) void {
    if (opcode == protocol.wl_pointer.Event.enter) {
        if (args.len >= 4) {
            const serial = args[0].asUint() orelse return;
            app.pointer.serial = serial;
            app.last_serial = serial;
            app.pointer.surface = args[1].asObject();
            app.pointer.x = fixedToInt(args[2].asFixed() orelse return);
            app.pointer.y = fixedToInt(args[3].asFixed() orelse return);
            if (app.pointer.surface) |surf| {
                if (findBySurface(app, surf)) |ov| {
                    app.virtual_pointer = .{
                        .x = ov.output.logical_x + app.pointer.x,
                        .y = ov.output.logical_y + app.pointer.y,
                    };
                    if (log.verbose) log.debug("pointer enter surface={d} local={d},{d} virtual={d},{d} cursor_device={any}", .{ surf, app.pointer.x, app.pointer.y, app.virtual_pointer.x, app.virtual_pointer.y, app.cursor_device != null });
                } else if (log.verbose) {
                    log.debug("pointer enter surface={d} local={d},{d} (no overlay)", .{ surf, app.pointer.x, app.pointer.y });
                }
            }
            setCursor(app);
        }
    } else if (opcode == protocol.wl_pointer.Event.motion) {
        if (args.len >= 3) {
            const nx = fixedToInt(args[1].asFixed() orelse return);
            const ny = fixedToInt(args[2].asFixed() orelse return);
            app.pointer.x = nx;
            app.pointer.y = ny;
            if (app.pointer.surface) |surf| {
                if (findBySurface(app, surf)) |ov| {
                    app.virtual_pointer = .{
                        .x = ov.output.logical_x + nx,
                        .y = ov.output.logical_y + ny,
                    };
                }
            }
            const drag_ov = app.drag orelse return;
            if (log.verbose) log.debug("pointer motion local={d},{d} virtual={d},{d}", .{ nx, ny, app.virtual_pointer.x, app.virtual_pointer.y });
            markDirty(app, drag_ov);
        }
    } else if (opcode == protocol.wl_pointer.Event.button) {
        if (args.len >= 4) {
            const serial = args[0].asUint() orelse return;
            const button = args[2].asUint() orelse return;
            const state = args[3].asUint() orelse return;
            app.pointer.serial = serial;
            app.last_serial = serial;
            if (button == 272 and state == 1) {
                const ov = findBySurface(app, app.pointer.surface orelse return) orelse return;
                app.drag = ov;
                ov.dragging = true;
                const p = selection.clampPoint(app.pointer.x, app.pointer.y, ov.logical_w, ov.logical_h);
                app.drag_start_virtual = .{
                    .x = ov.output.logical_x + p.x,
                    .y = ov.output.logical_y + p.y,
                };
                app.virtual_pointer = app.drag_start_virtual;
                if (log.verbose) log.debug("drag start on {s} virtual={d},{d}", .{ ov.output.name(), app.drag_start_virtual.x, app.drag_start_virtual.y });
                for (app.overlays.items) |o| o.sel_rect = .{};
                app.pointer.down = true;
                setCursor(app);
                markDirty(app, ov);
            } else if (button == 272 and state == 0) {
                if (app.drag != null) finishDrag(app);
            } else if (button == 273 and state == 1) {
                app.cancelled = true;
            }
        }
    } else if (opcode == protocol.wl_pointer.Event.leave) {
        app.pointer.surface = null;
    }
}

fn finishDrag(app: *App) void {
    const ov = app.drag orelse return;
    const rect = currentRect(app); // global logical coordinates
    app.drag = null;
    ov.dragging = false;
    app.pointer.down = false;

    if (rect.w < app.cfg.min_size or rect.h < app.cfg.min_size) {
        if (log.verbose) log.debug("selection too small, cancelling", .{});
        app.cancelled = true;
        return;
    }
    if (log.verbose) log.debug("drag finish rect={d},{d} {d}x{d} contained={any}", .{ rect.x, rect.y, rect.w, rect.h, selection.containsRect(logicalRect(ov), rect) });
    if (selection.containsRect(logicalRect(ov), rect)) {
        app.result = .{ .single = .{
            .output = ov.output,
            .frame = ov.frame,
            .rect = selection.translated(rect, -ov.output.logical_x, -ov.output.logical_y),
            .mods = app.keyboard.mods,
            .serial = app.last_serial,
        } };
    } else {
        app.result = .{ .span = .{
            .rect = rect,
            .mods = app.keyboard.mods,
            .serial = app.last_serial,
        } };
    }
}

fn onKeyboard(app: *App, opcode: u16, args: []const wire.Value) void {
    if (opcode == protocol.wl_keyboard.Event.enter) {
        if (args.len >= 1) {
            if (args[0].asUint()) |serial| {
                app.keyboard.serial = serial;
                app.last_serial = serial;
            }
        }
        app.keyboard.focus = if (args.len >= 2) args[1].asObject() else null;
    } else if (opcode == protocol.wl_keyboard.Event.leave) {
        app.keyboard.focus = null;
    } else if (opcode == protocol.wl_keyboard.Event.key) {
        if (args.len >= 4) {
            const key = args[2].asUint() orelse return;
            const state = args[3].asUint() orelse return;
            if (state == 1) {
                if (key == 1) { // Escape
                    app.cancelled = true;
                } else if (key == 28) { // Enter: confirm an in-progress drag
                    if (app.drag != null) finishDrag(app);
                }
            }
            if (args[0].asUint()) |serial| {
                app.keyboard.serial = serial;
                app.last_serial = serial;
            }
        }
    } else if (opcode == protocol.wl_keyboard.Event.modifiers) {
        if (args.len >= 2) {
            if (args[1].asUint()) |mods| app.keyboard.mods = mods;
        }
        if (args.len >= 1) {
            if (args[0].asUint()) |serial| {
                app.keyboard.serial = serial;
                app.last_serial = serial;
            }
        }
    }
}
