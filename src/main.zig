//! zshot entry point and CLI.

const std = @import("std");
const builtin = @import("builtin");
const csys = @import("csys.zig");
const log = @import("log.zig");
const config = @import("config.zig");
const actions = @import("actions.zig");
const capture = @import("capture/backend.zig");
const setup = @import("kwin/setup.zig");
const png = @import("img/png.zig");
const stitch = @import("img/stitch.zig");
const wlclient = @import("wl/client.zig");
const clipboard = @import("wl/clipboard.zig");
const overlay_mod = @import("ui/overlay.zig");

pub const version = "1.0.0";

const Mode = enum { overlay, capture_file, selftest, setup, version, help, print_config, list_backends, probe };

const Cli = struct {
    mode: Mode = .overlay,
    backend: capture.Kind = .auto,
    path: ?[]const u8 = null,
    output: ?[]const u8 = null,
    verbose: bool = false,
    include_cursor: bool = false,
    action: ?config.Action = null,
    dir: ?[]const u8 = null,
    filename: ?[]const u8 = null,
    no_dim: bool = false,
    dim_opacity: ?f32 = null,
    no_crosshair: bool = false,
    no_size: bool = false,
    no_notify: bool = false,
    demo: bool = false,
};

pub fn main(init: std.process.Init.Minimal) !void {
    csys.ignoreSigpipe();
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const code = run(arena.allocator(), init);
    std.process.exit(code);
}

fn usage() void {
    const text =
        \\zshot — fast Wayland screenshot utility
        \\
        \\Usage: zshot [options]
        \\
        \\  (no options)             Freeze screens, drag to capture
        \\  --copy | --save | --both Override the default confirm action
        \\  --full                   Save one screen (KWin active, otherwise first)
        \\  --output NAME            With --full/--capture-file: choose an output
        \\  --dir PATH               Save directory (default Pictures/Screenshots)
        \\  --filename TEMPLATE      Filename template (%Y %m %d %H %M %S %s)
        \\  --no-dim                 Do not dim outside the selection
        \\  --dim-opacity N          Dim opacity, 0.0 - 1.0
        \\  --no-crosshair           Hide the crosshair guides
        \\  --no-size                Hide the selection size badge
        \\  --include-cursor         Capture the pointer too
        \\  --no-notify              Do not send desktop notifications
        \\  --capture-file PATH      Capture one screen to PATH (no overlay)
        \\  --print-config           Print effective configuration and exit
        \\  --demo                   Overlay + selection with synthetic frames (no capture)
        \\  --backend NAME           auto (default), kwin, ext, or wlr
        \\  --list-backends          Show available capture interfaces without capturing
        \\  --probe                  Low-level Wayland connect + global registry dump
        \\  --selftest               Diagnose Wayland and test the selected backend
        \\  --setup                  Install the .desktop authorization for KWin
        \\  --verbose                Verbose diagnostics
        \\  --version, --help
        \\
        \\At confirm time: Shift = save, Ctrl = copy + save.
        \\Exit codes: 0 ok, 1 cancelled, 2 usage, 3 environment, 4 capture, 5 output
        \\
    ;
    csys.writeFd(1, text) catch {};
}

fn parseArgs(a: std.mem.Allocator, init: std.process.Init.Minimal, cli: *Cli) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    var it = std.process.Args.Iterator.init(init.args);
    while (it.next()) |arg| try argv.append(a, arg);

    var i: usize = 1;
    while (i < argv.items.len) : (i += 1) {
        const arg = argv.items[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            cli.mode = .help;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            cli.mode = .version;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            cli.verbose = true;
        } else if (std.mem.eql(u8, arg, "--include-cursor")) {
            cli.include_cursor = true;
        } else if (std.mem.eql(u8, arg, "--copy")) {
            cli.action = .copy;
        } else if (std.mem.eql(u8, arg, "--save")) {
            cli.action = .save;
        } else if (std.mem.eql(u8, arg, "--both")) {
            cli.action = .both;
        } else if (std.mem.eql(u8, arg, "--no-dim")) {
            cli.no_dim = true;
        } else if (std.mem.eql(u8, arg, "--no-crosshair")) {
            cli.no_crosshair = true;
        } else if (std.mem.eql(u8, arg, "--no-size")) {
            cli.no_size = true;
        } else if (std.mem.eql(u8, arg, "--no-notify")) {
            cli.no_notify = true;
        } else if (std.mem.eql(u8, arg, "--dim-opacity")) {
            i += 1;
            if (i >= argv.items.len) return fail("--dim-opacity requires a value");
            cli.dim_opacity = std.fmt.parseFloat(f32, argv.items[i]) catch {
                return fail("--dim-opacity expects a number between 0 and 1");
            };
        } else if (std.mem.eql(u8, arg, "--backend")) {
            i += 1;
            if (i >= argv.items.len) return fail("--backend requires auto, kwin, ext, or wlr");
            cli.backend = std.meta.stringToEnum(capture.Kind, argv.items[i]) orelse return fail("unknown backend (use auto, kwin, ext, or wlr)");
        } else if (std.mem.eql(u8, arg, "--list-backends")) {
            cli.mode = .list_backends;
        } else if (std.mem.eql(u8, arg, "--demo")) {
            cli.demo = true;
        } else if (std.mem.eql(u8, arg, "--selftest")) {
            cli.mode = .selftest;
        } else if (std.mem.eql(u8, arg, "--probe")) {
            cli.mode = .probe;
        } else if (std.mem.eql(u8, arg, "--setup")) {
            cli.mode = .setup;
        } else if (std.mem.eql(u8, arg, "--print-config")) {
            cli.mode = .print_config;
        } else if (std.mem.eql(u8, arg, "--full")) {
            cli.mode = .capture_file; // full-screen capture without overlay
        } else if (std.mem.eql(u8, arg, "--capture-file")) {
            i += 1;
            if (i >= argv.items.len) return fail("--capture-file requires a path");
            cli.mode = .capture_file;
            cli.path = argv.items[i];
        } else if (std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i >= argv.items.len) return fail("--output requires an output name");
            cli.output = argv.items[i];
        } else if (std.mem.eql(u8, arg, "--dir")) {
            i += 1;
            if (i >= argv.items.len) return fail("--dir requires a path");
            cli.dir = argv.items[i];
        } else if (std.mem.eql(u8, arg, "--filename")) {
            i += 1;
            if (i >= argv.items.len) return fail("--filename requires a value");
            cli.filename = argv.items[i];
        } else {
            log.err("unknown argument '{s}'", .{arg});
            return false;
        }
    }
    return true;
}

fn fail(comptime msg: []const u8) bool {
    log.err(msg, .{});
    return false;
}

fn env(init: std.process.Init.Minimal, key: []const u8) ?[]const u8 {
    return init.environ.getPosix(key);
}

fn effectiveConfig(a: std.mem.Allocator, cli: Cli) config.Config {
    var cfg = config.load(a);
    if (cli.dir) |d| cfg.save_dir = d;
    if (cli.filename) |f| cfg.filename = f;
    if (cli.no_dim) cfg.dim = false;
    if (cli.dim_opacity) |o| cfg.dim_opacity = std.math.clamp(o, 0.0, 1.0);
    if (cli.no_crosshair) cfg.crosshair = false;
    if (cli.no_size) cfg.show_size = false;
    if (cli.include_cursor) cfg.include_cursor = true;
    if (cli.no_notify) cfg.notify = .never;
    if (cli.action) |act| cfg.default_action = act;
    return cfg;
}

fn run(a: std.mem.Allocator, init: std.process.Init.Minimal) u8 {
    var cli = Cli{};
    const ok = parseArgs(a, init, &cli) catch {
        log.err("out of memory", .{});
        return 6;
    };
    if (!ok) {
        usage();
        return 2;
    }
    log.verbose = cli.verbose;

    return switch (cli.mode) {
        .help => blk: {
            usage();
            break :blk 0;
        },
        .version => blk: {
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "zshot {s} (zig {d}.{d}.{d})\n", .{
                version,
                builtin.zig_version.major,
                builtin.zig_version.minor,
                builtin.zig_version.patch,
            }) catch "zshot\n";
            csys.writeFd(1, msg) catch {};
            break :blk 0;
        },
        .print_config => blk: {
            const cfg = effectiveConfig(a, cli);
            const text = config.writeEffective(a, cfg) catch break :blk 6;
            csys.writeFd(1, text) catch {};
            break :blk 0;
        },
        .setup => runSetup(a),
        .selftest => runSelftest(a, init, cli),
        .list_backends => blk: {
            const client = connectClientOrDiagnose(a, env(init, "WAYLAND_DISPLAY"), env(init, "XDG_RUNTIME_DIR"), .registry) orelse break :blk 3;
            defer client.deinit();
            capture.Capabilities.detect(client).report();
            break :blk 0;
        },
        .probe => runProbe(a, init),
        .capture_file => runCaptureFile(a, cli),
        .overlay => runOverlay(a, cli),
    };
}

fn describeOpenError(e: anyerror) u8 {
    switch (e) {
        error.NoCaptureBackend, error.BackendUnavailable => {
            log.err("capture backend unavailable. Run zshot --list-backends or --probe", .{});
            return 3;
        },
        error.LibraryMissing => {
            log.err("could not load libsystemd.so.0 (needed for KWin's D-Bus capture API)", .{});
            log.info("on Fedora this is provided by the systemd-libs package", .{});
            return 3;
        },
        error.ConnectFailed => {
            log.err("could not connect to the session D-Bus", .{});
            log.info("are you running inside a Plasma Wayland session?", .{});
            return 3;
        },
        else => {
            log.err("unexpected D-Bus setup error: {s}", .{@errorName(e)});
            return 3;
        },
    }
}

fn describeCaptureError(e: anyerror) u8 {
    switch (e) {
        error.NotAuthorized => {
            log.err("KWin refused the capture: not authorized", .{});
            log.info("run `zshot --setup` once to install ~/.local/share/applications/zshot.desktop,", .{});
            log.info("then retry. (KWin matches the .desktop Exec against this executable.)", .{});
            return 3;
        },
        error.InvalidScreen => {
            log.err("unknown or disconnected output", .{});
            log.info("check the monitor name reported by your compositor (e.g. eDP-1)", .{});
            return 4;
        },
        error.Cancelled => {
            log.info("capture cancelled", .{});
            return 1;
        },
        error.LibraryMissing, error.ConnectFailed => return describeOpenError(e),
        error.UnsupportedShmFormat => {
            log.err("the compositor did not offer a supported shared-memory capture format", .{});
            return 4;
        },
        error.Timeout => {
            log.err("timed out waiting for the screenshot", .{});
            return 4;
        },
        else => {
            log.err("capture failed: {s}", .{@errorName(e)});
            return 4;
        },
    }
}

fn connectClientOrDiagnose(
    a: std.mem.Allocator,
    display: ?[]const u8,
    runtime_dir: ?[]const u8,
    purpose: wlclient.Purpose,
) ?*wlclient.Client {
    return wlclient.Client.connect(a, display, runtime_dir, purpose) catch |e| {
        explainWaylandConnectError(e);
        log.info("running low-level Wayland probe...", .{});
        wlclient.probe(a, display, runtime_dir) catch |pe| {
            log.err("probe failed: {s}", .{@errorName(pe)});
        };
        return null;
    };
}

fn requireWayland() bool {
    if (csys.getenvStr("XDG_RUNTIME_DIR") == null) {
        log.err("WAYLAND_DISPLAY / XDG_RUNTIME_DIR are not set", .{});
        log.info("run zshot from a terminal inside your Wayland session", .{});
        return false;
    }
    return true;
}

fn printWaylandDiagnostics() void {
    const display = csys.getenvStr("WAYLAND_DISPLAY");
    const runtime = csys.getenvStr("XDG_RUNTIME_DIR");
    const session = csys.getenvStr("XDG_SESSION_TYPE");
    const session_id = csys.getenvStr("XDG_SESSION_ID");
    log.info("WAYLAND_DISPLAY={s}", .{display orelse "(unset)"});
    log.info("XDG_RUNTIME_DIR={s}", .{runtime orelse "(unset)"});
    log.info("XDG_SESSION_TYPE={s}", .{session orelse "(unset)"});
    if (session_id) |id| log.info("XDG_SESSION_ID={s}", .{id});
    log.info("uid={d}", .{csys.uid()});

    if (runtime) |dir| {
        var i: u32 = 0;
        var found: usize = 0;
        while (i < 10) : (i += 1) {
            var pbuf: [160]u8 = undefined;
            const p = std.fmt.bufPrint(&pbuf, "{s}/wayland-{d}", .{ dir, i }) catch continue;
            var zbuf: [161]u8 = undefined;
            if (p.len >= zbuf.len) continue;
            @memcpy(zbuf[0..p.len], p);
            zbuf[p.len] = 0;
            if (csys.pathExists(@ptrCast(&zbuf))) {
                log.info("wayland socket {s}: present", .{p});
                found += 1;
            }
        }
        if (found == 0) log.info("no wayland-* sockets in {s}", .{dir});
    }
    if (display) |d| {
        if (d.len > 0 and d[0] == '/') {
            var zbuf: [256]u8 = undefined;
            if (d.len < zbuf.len) {
                @memcpy(zbuf[0..d.len], d);
                zbuf[d.len] = 0;
                log.info("absolute WAYLAND_DISPLAY {s}: {s}", .{ d, if (csys.pathExists(@ptrCast(&zbuf))) "present" else "MISSING" });
            }
        }
    }
}

fn explainWaylandConnectError(e: anyerror) void {
    log.err("Wayland connect failed: {s}", .{@errorName(e)});
    printWaylandDiagnostics();
    switch (e) {
        error.PermissionDenied, error.AccessDenied => log.info("the socket exists but is not accessible; are you running as another user / with sudo?", .{}),
        error.ConnectionRefused => log.info("a stale WAYLAND_DISPLAY socket is present; log out and back in, or unset WAYLAND_DISPLAY", .{}),
        error.SocketNotFound, error.NotConnected => log.info("no Wayland socket found; check that this terminal belongs to the Wayland session", .{}),
        else => {},
    }
    log.info("verify: `echo $XDG_SESSION_TYPE` must print wayland, not x11", .{});
    log.info("run zshot from a terminal inside the session (not ssh, sudo, or a container)", .{});
}

fn runCaptureFile(a: std.mem.Allocator, cli: Cli) u8 {
    if (!requireWayland()) return 3;
    const cfg = effectiveConfig(a, cli);

    const client = connectClientOrDiagnose(a, csys.getenvStr("WAYLAND_DISPLAY"), csys.getenvStr("XDG_RUNTIME_DIR"), .capture) orelse return 3;
    defer client.deinit();
    var backend = capture.Backend.open(client, cli.backend) catch |e| return describeOpenError(e);
    defer backend.close();
    var frame = backend.captureOne(cli.output, cfg.include_cursor) catch |e| return describeCaptureError(e);
    defer frame.deinit();

    const path = cli.path orelse blk: {
        const dir = actions.resolveSaveDir(a, cfg.save_dir);
        const name = actions.formatFilename(a, cfg.filename, csys.nowSeconds()) catch {
            log.err("invalid filename template", .{});
            return 2;
        };
        break :blk actions.save(a, dir, name, png.encodeBgraRegion(a, frame.pixels, frame.stride, 0, 0, frame.width, frame.height) catch {
            log.err("PNG encoding failed", .{});
            return 5;
        }) catch |e| {
            log.err("could not save capture: {s}", .{@errorName(e)});
            return 5;
        };
    };

    if (cli.path != null) {
        const data = png.encodeBgraRegion(a, frame.pixels, frame.stride, 0, 0, frame.width, frame.height) catch {
            log.err("PNG encoding failed", .{});
            return 5;
        };
        writeFile(path, data) catch |e| {
            log.err("could not write {s}: {s}", .{ path, @errorName(e) });
            return 5;
        };
    }

    log.info("captured {s} {d}x{d} -> {s}", .{ frame.screen, frame.width, frame.height, path });
    if (cfg.notify != .never) {
        var buf: [1200]u8 = undefined;
        const body = std.fmt.bufPrint(&buf, "Saved {s}", .{path}) catch "Screenshot saved";
        actions.notify("zshot", body);
    }
    return 0;
}

fn writeFile(path: []const u8, data: []const u8) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= path_buf.len) return error.NameTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const fd = try csys.createFile(@ptrCast(&path_buf), 0o644);
    defer csys.close(fd);
    try csys.writeFd(fd, data);
}

fn runSetup(a: std.mem.Allocator) u8 {
    const result = setup.install(a) catch |e| {
        switch (e) {
            error.Unsupported => log.err("--setup is only supported on Linux", .{}),
            error.NoHome => log.err("HOME is not set", .{}),
            else => log.err("setup failed: {s}", .{@errorName(e)}),
        }
        return 3;
    };

    log.info("installed {s}", .{result.desktop_path});
    log.info("  Exec={s}", .{result.exe_path});
    log.info("installed icon {s}", .{result.icon_path});
    log.info("", .{});
    log.info("Bind zshot to a shortcut in your compositor. On KDE:", .{});
    log.info("  System Settings -> Keyboard -> Shortcuts -> Applications -> zshot", .{});
    log.info("  then set its trigger (e.g. Print).", .{});
    log.info("  Bind it to the zshot entry installed above; do not copy", .{});
    log.info("  zshot.desktop or bind the key to a copy of it.", .{});
    log.info("", .{});
    log.info("If KWin still reports NoAuthorized, run `kbuildsycoca6` (or log out/in).", .{});
    log.info("After moving the zshot binary, re-run `zshot --setup`.", .{});
    return 0;
}

fn runProbe(a: std.mem.Allocator, init: std.process.Init.Minimal) u8 {
    log.info("zshot {s} probe (zig {d}.{d}.{d})", .{
        version,
        builtin.zig_version.major,
        builtin.zig_version.minor,
        builtin.zig_version.patch,
    });
    printWaylandDiagnostics();
    wlclient.probe(a, env(init, "WAYLAND_DISPLAY"), env(init, "XDG_RUNTIME_DIR")) catch |e| {
        log.err("probe failed: {s}", .{@errorName(e)});
        return 3;
    };
    log.info("probe: OK", .{});
    return 0;
}

fn runSelftest(a: std.mem.Allocator, init: std.process.Init.Minimal, cli: Cli) u8 {
    log.info("zshot {s} selftest (zig {d}.{d}.{d}, {s}-{s})", .{
        version,
        builtin.zig_version.major,
        builtin.zig_version.minor,
        builtin.zig_version.patch,
        @tagName(builtin.os.tag),
        @tagName(builtin.cpu.arch),
    });

    var problems: u8 = 0;
    if (env(init, "WAYLAND_DISPLAY")) |v| {
        log.info("WAYLAND_DISPLAY={s}", .{v});
    } else {
        log.err("WAYLAND_DISPLAY is not set", .{});
        problems += 1;
    }
    if (env(init, "XDG_RUNTIME_DIR")) |v| {
        log.info("XDG_RUNTIME_DIR={s}", .{v});
    } else {
        log.err("XDG_RUNTIME_DIR is not set", .{});
        problems += 1;
    }
    if (env(init, "DBUS_SESSION_BUS_ADDRESS")) |v| {
        log.info("DBUS_SESSION_BUS_ADDRESS={s}", .{v});
    } else {
        log.info("DBUS_SESSION_BUS_ADDRESS not set (sd-bus will use the default user bus)", .{});
    }

    const client = connectClientOrDiagnose(
        a,
        env(init, "WAYLAND_DISPLAY"),
        env(init, "XDG_RUNTIME_DIR"),
        .overlay,
    ) orelse return 3;
    defer client.deinit();
    log.info("wayland: connected", .{});
    for (client.outputs.items) |o| {
        log.info("output: {s} ({s}) logical={d}x{d}+{d},{d} scale={d}", .{
            if (o.name().len > 0) o.name() else "?",
            if (o.description().len > 0) o.description() else "no description",
            o.logical_w,
            o.logical_h,
            o.logical_x,
            o.logical_y,
            o.scale,
        });
    }

    var backend = capture.Backend.open(client, cli.backend) catch |e| return describeOpenError(e);
    defer backend.close();
    log.info("backend: {s}", .{@tagName(backend.kind)});
    const t0 = csys.nowMs();
    var frame = backend.captureOne(cli.output, cli.include_cursor) catch |e| return describeCaptureError(e);
    defer frame.deinit();
    const capture_ms = csys.nowMs() - t0;

    log.info("capture ok: screen={s} {d}x{d} stride={d} format={d} scale={d:.2} in {d} ms", .{
        frame.screen, frame.width, frame.height, frame.stride, frame.format, frame.scale, capture_ms,
    });

    const t1 = csys.nowMs();
    const data = png.encodeBgraRegion(a, frame.pixels, frame.stride, 0, 0, frame.width, frame.height) catch {
        log.err("PNG encoding failed", .{});
        return 5;
    };
    log.info("png ok: {d} bytes in {d} ms", .{ data.len, csys.nowMs() - t1 });

    if (problems > 0) {
        log.err("selftest finished with {d} environment problem(s)", .{problems});
        return 3;
    }
    log.info("selftest: OK", .{});
    return 0;
}

fn runOverlay(a: std.mem.Allocator, cli: Cli) u8 {
    if (!requireWayland()) return 3;
    const cfg = effectiveConfig(a, cli);

    const client = wlclient.Client.connect(
        a,
        csys.getenvStr("WAYLAND_DISPLAY"),
        csys.getenvStr("XDG_RUNTIME_DIR"),
        .overlay,
    ) catch |e| {
        log.err("Wayland connect failed: {s}", .{@errorName(e)});
        log.info("this must run inside a Wayland session", .{});
        return 3;
    };
    defer client.deinit();

    var backend: ?capture.Backend = if (cli.demo) null else capture.Backend.open(client, cli.backend) catch |e| return describeOpenError(e);
    defer if (backend) |*b| b.close();

    const ov_cfg = overlay_mod.Config{
        .dim = cfg.dim,
        .dim_opacity = cfg.dim_opacity,
        .border_width = cfg.border_width,
        .crosshair = cfg.crosshair,
        .show_size = cfg.show_size,
        .include_cursor = cfg.include_cursor,
    };
    const app = overlay_mod.start(a, client, if (backend) |*b| b else null, ov_cfg) catch |e| {
        switch (e) {
            overlay_mod.Error.NoOutputs => log.err("no usable outputs found", .{}),
            overlay_mod.Error.ConfigureTimeout => log.err("timed out waiting for the compositor to configure the overlay", .{}),
            else => return describeCaptureError(e),
        }
        return 4;
    };
    defer app.deinit();

    if (log.verbose) log.debug("froze {d} output(s)", .{app.overlays.items.len});
    overlay_mod.run(app) catch |e| {
        log.err("event loop failed: {s}", .{@errorName(e)});
        return 4;
    };

    if (app.cancelled) {
        log.info("cancelled", .{});
        return 1;
    }
    const result = app.result orelse {
        log.err("no selection", .{});
        return 4;
    };
    const result_mods = switch (result) {
        .single => |s| s.mods,
        .span => |s| s.mods,
    };
    const result_serial = switch (result) {
        .single => |s| s.serial,
        .span => |s| s.serial,
    };

    const action = config.resolveAction(cfg.default_action, cli.action, result_mods);
    const want_copy = action == .copy or action == .both;
    const want_save = action == .save or action == .both;

    // Take the clipboard selection while the overlay still has focus: the
    // serial goes stale once focus moves (unmap generates leave events).
    // The payload is assigned after encoding, before forking the server.
    var clip_state: ?*clipboard.State = null;
    var copy_failed = false;
    if (want_copy) {
        clip_state = clipboard.setup(a, client, result_serial) catch |e| blk: {
            log.err("clipboard setup failed: {s}", .{@errorName(e)});
            copy_failed = true;
            break :blk null;
        };
    }

    // Unmap before encoding: release-to-live-desktop latency becomes just
    // unmap+roundtrip instead of encode time. The shm pools stay mapped
    // (frame pixels live there) and are dropped after encoding.
    const t_unmap = csys.nowMs();
    overlay_mod.unmap(app);
    if (log.verbose) log.debug("unmap in {d} ms", .{csys.nowMs() - t_unmap});

    const t0 = csys.nowMs();
    var out_w: u32 = 0;
    var out_h: u32 = 0;
    const png_bytes: []u8 = switch (result) {
        .single => |s| blk: {
            const pr = overlay_mod.selection.mapToPixels(
                s.rect,
                s.output.logical_w,
                s.output.logical_h,
                s.frame.width,
                s.frame.height,
            ) orelse {
                log.err("empty selection", .{});
                return 1;
            };
            out_w = pr.w;
            out_h = pr.h;
            break :blk png.encodeBgraRegion(
                a,
                s.frame.pixels,
                s.frame.stride,
                pr.x,
                pr.y,
                pr.w,
                pr.h,
            ) catch {
                log.err("PNG encoding failed", .{});
                return 5;
            };
        },
        .span => |s| blk: {
            const tiles = a.alloc(stitch.Tile, app.overlays.items.len) catch {
                log.err("out of memory building stitch tiles", .{});
                return 5;
            };
            for (app.overlays.items, 0..) |ov, i| {
                tiles[i] = .{
                    .pixels = ov.frame.pixels,
                    .stride = ov.frame.stride,
                    .frame_w = ov.frame.width,
                    .frame_h = ov.frame.height,
                    .logical = .{
                        .x = ov.output.logical_x,
                        .y = ov.output.logical_y,
                        .w = ov.logical_w,
                        .h = ov.logical_h,
                    },
                };
            }
            const img = stitch.stitch(a, tiles, s.rect) catch |e| {
                log.err("stitch failed: {s}", .{@errorName(e)});
                return 5;
            };
            out_w = img.width;
            out_h = img.height;
            // Spans can contain transparent pockets (dead space between
            // outputs), hence RGBA rather than the opaque RGB path.
            break :blk png.encodeBgraRegionRgba(
                a,
                img.pixels,
                @as(usize, img.width) * 4,
                0,
                0,
                img.width,
                img.height,
            ) catch {
                log.err("PNG encoding failed", .{});
                return 5;
            };
        },
    };
    const encode_ms = csys.nowMs() - t0;

    if (clip_state) |st| st.png = png_bytes;

    var saved_path: ?[]const u8 = null;
    if (want_save) {
        const dir = actions.resolveSaveDir(a, cfg.save_dir);
        const name = actions.formatFilename(a, cfg.filename, csys.nowSeconds()) catch {
            log.err("invalid filename template", .{});
            return 2;
        };
        saved_path = actions.save(a, dir, name, png_bytes) catch |e| {
            log.err("could not save screenshot: {s}", .{@errorName(e)});
            return 5;
        };
    }

    overlay_mod.dropPools(app);

    // Notify only after the fullscreen overlay is unmapped; a popup appearing
    // over the frozen session tears/fades against it and leaves artifacts.
    if (saved_path) |p| {
        if (cfg.notify != .never) {
            var buf: [1200]u8 = undefined;
            const body = std.fmt.bufPrint(&buf, "Saved {s}", .{p}) catch "Screenshot saved";
            actions.notify("zshot", body);
        }
    }

    if (clip_state) |st| {
        if (cfg.notify == .always) {
            var buf: [256]u8 = undefined;
            const body = std.fmt.bufPrint(&buf, "Copied {d}x{d} screenshot", .{ out_w, out_h }) catch "Copied screenshot";
            actions.notify("zshot", body);
        }
        const pid = csys.forkProcess() catch {
            log.err("could not fork the clipboard owner", .{});
            return 5;
        };
        if (pid == 0) {
            clipboard.serve(client, st);
            csys.exitProcess(0);
        }
        // The child owns the selection now; the parent must not touch the
        // Wayland connection again.
        std.process.exit(0);
    }

    if (saved_path) |p| {
        log.info("saved {s} ({d}x{d} pixels, encode {d} ms)", .{ p, out_w, out_h, encode_ms });
    }
    if (copy_failed) return 5;
    return 0;
}
