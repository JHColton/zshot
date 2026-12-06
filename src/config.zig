//! Configuration file: ~/.config/zshot/config (XDG), simple INI syntax.
//!
//! Unknown keys are ignored (logged in verbose mode) so future versions can add
//! options without breaking existing configs.

const std = @import("std");
const csys = @import("csys.zig");
const log = @import("log.zig");

pub const Action = enum { copy, save, both };
pub const Notify = enum { never, save, always };

pub const Config = struct {
    default_action: Action = .copy,
    save_dir: []const u8 = "",
    filename: []const u8 = "Screenshot_%Y-%m-%d_%H-%M-%S.png",
    notify: Notify = .save,
    include_cursor: bool = false,

    dim: bool = true,
    dim_opacity: f32 = 0.45,
    border_width: i32 = 2,
    crosshair: bool = true,
    show_size: bool = true,
};

pub fn load(a: std.mem.Allocator) Config {
    const path = configPath(a) catch return .{};
    defer a.free(path);
    const text = csys.readFileAlloc(a, path) catch return .{};
    defer a.free(text);
    if (log.verbose) log.debug("loaded config {s}", .{path});
    return parse(a, text);
}

fn configPath(a: std.mem.Allocator) ![]u8 {
    if (csys.getenvStr("XDG_CONFIG_HOME")) |xdg| {
        return std.fmt.allocPrint(a, "{s}/zshot/config", .{xdg});
    }
    const home = csys.getenvStr("HOME") orelse return error.NoHome;
    return std.fmt.allocPrint(a, "{s}/.config/zshot/config", .{home});
}

pub fn parse(a: std.mem.Allocator, text: []const u8) Config {
    var cfg = Config{};
    var section: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse continue;
            section = std.mem.trim(u8, line[1..end], " \t");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = unquote(std.mem.trim(u8, line[eq + 1 ..], " \t"));

        if (std.mem.eql(u8, section, "general")) {
            if (std.mem.eql(u8, key, "default_action")) {
                if (parseAction(value)) |act| cfg.default_action = act;
            } else if (std.mem.eql(u8, key, "save_dir")) {
                cfg.save_dir = a.dupe(u8, value) catch cfg.save_dir;
            } else if (std.mem.eql(u8, key, "filename")) {
                cfg.filename = a.dupe(u8, value) catch cfg.filename;
            } else if (std.mem.eql(u8, key, "notify")) {
                if (parseNotify(value)) |n| cfg.notify = n;
            } else if (std.mem.eql(u8, key, "include_cursor")) {
                if (parseBool(value)) |b| cfg.include_cursor = b;
            } else {
                if (log.verbose) log.debug("unknown config key general.{s}", .{key});
            }
        } else if (std.mem.eql(u8, section, "ui")) {
            if (std.mem.eql(u8, key, "dim")) {
                if (parseBool(value)) |b| cfg.dim = b;
            } else if (std.mem.eql(u8, key, "dim_opacity")) {
                if (std.fmt.parseFloat(f32, value)) |f| {
                    cfg.dim_opacity = std.math.clamp(f, 0.0, 1.0);
                } else |_| {}
            } else if (std.mem.eql(u8, key, "border_width")) {
                if (std.fmt.parseInt(i32, value, 10)) |n| {
                    cfg.border_width = std.math.clamp(n, 1, 16);
                } else |_| {}
            } else if (std.mem.eql(u8, key, "crosshair")) {
                if (parseBool(value)) |b| cfg.crosshair = b;
            } else if (std.mem.eql(u8, key, "show_size")) {
                if (parseBool(value)) |b| cfg.show_size = b;
            } else {
                if (log.verbose) log.debug("unknown config key ui.{s}", .{key});
            }
        }
    }
    return cfg;
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or
        (s[0] == '\'' and s[s.len - 1] == '\'')))
    {
        return s[1 .. s.len - 1];
    }
    return s;
}

pub fn parseAction(s: []const u8) ?Action {
    if (std.ascii.eqlIgnoreCase(s, "copy")) return .copy;
    if (std.ascii.eqlIgnoreCase(s, "save")) return .save;
    if (std.ascii.eqlIgnoreCase(s, "both")) return .both;
    log.warn("invalid default_action '{s}' (expected copy|save|both)", .{s});
    return null;
}

pub fn parseNotify(s: []const u8) ?Notify {
    if (std.ascii.eqlIgnoreCase(s, "never")) return .never;
    if (std.ascii.eqlIgnoreCase(s, "save")) return .save;
    if (std.ascii.eqlIgnoreCase(s, "always")) return .always;
    log.warn("invalid notify value '{s}' (expected never|save|always)", .{s});
    return null;
}

pub fn parseBool(s: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(s, "true") or std.mem.eql(u8, s, "1") or
        std.ascii.eqlIgnoreCase(s, "yes") or std.ascii.eqlIgnoreCase(s, "on")) return true;
    if (std.ascii.eqlIgnoreCase(s, "false") or std.mem.eql(u8, s, "0") or
        std.ascii.eqlIgnoreCase(s, "no") or std.ascii.eqlIgnoreCase(s, "off")) return false;
    return null;
}

/// Resolve the confirm action: explicit CLI override wins, then Ctrl (both),
/// then Shift (save), then the configured default.
pub fn resolveAction(default: Action, override: ?Action, mods: u32) Action {
    if (override) |o| return o;
    if ((mods & (1 << 2)) != 0) return .both; // Control
    if ((mods & (1 << 0)) != 0) return .save; // Shift
    return default;
}

pub fn writeEffective(a: std.mem.Allocator, cfg: Config) ![]u8 {
    return std.fmt.allocPrint(a,
        \\[general]
        \\default_action = {s}
        \\save_dir = {s}
        \\filename = {s}
        \\notify = {s}
        \\include_cursor = {}
        \\
        \\[ui]
        \\dim = {}
        \\dim_opacity = {d:.2}
        \\border_width = {d}
        \\crosshair = {}
        \\show_size = {}
        \\
    , .{
        @tagName(cfg.default_action),
        if (cfg.save_dir.len == 0) "(default)" else cfg.save_dir,
        cfg.filename,
        @tagName(cfg.notify),
        cfg.include_cursor,
        cfg.dim,
        cfg.dim_opacity,
        cfg.border_width,
        cfg.crosshair,
        cfg.show_size,
    });
}

test "parse config values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\[general]
        \\default_action = both
        \\save_dir = ~/Shots
        \\filename = shot_%s.png
        \\notify = never
        \\include_cursor = true
        \\[ui]
        \\dim = false
        \\dim_opacity = 0.7
        \\border_width = 4
        \\crosshair = no
        \\show_size = 0
        \\
    ;
    const cfg = parse(a, text);
    try std.testing.expectEqual(Action.both, cfg.default_action);
    try std.testing.expectEqualStrings("~/Shots", cfg.save_dir);
    try std.testing.expectEqualStrings("shot_%s.png", cfg.filename);
    try std.testing.expectEqual(Notify.never, cfg.notify);
    try std.testing.expect(cfg.include_cursor);
    try std.testing.expect(!cfg.dim);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), cfg.dim_opacity, 0.001);
    try std.testing.expectEqual(@as(i32, 4), cfg.border_width);
    try std.testing.expect(!cfg.crosshair);
    try std.testing.expect(!cfg.show_size);
}

test "unicode comment lines and unknown keys are ignored" {
    const a = std.testing.allocator;
    const cfg = parse(a, "# comment\n\n[general]\nnope = 1\n[ui]\nborder_width = 99\n");
    try std.testing.expectEqual(@as(i32, 16), cfg.border_width);
}

test "resolve action precedence" {
    try std.testing.expectEqual(Action.copy, resolveAction(.copy, null, 0));
    try std.testing.expectEqual(Action.save, resolveAction(.copy, null, 1));
    try std.testing.expectEqual(Action.both, resolveAction(.copy, null, 4));
    try std.testing.expectEqual(Action.save, resolveAction(.copy, .save, 4));
}
