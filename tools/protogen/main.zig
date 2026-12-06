//! Wayland protocol XML -> Zig metadata generator.
//!
//! Reads one or more protocol XML files (argv[1..]) and writes a single Zig
//! source file to stdout. The output is self-contained: it defines the
//! metadata types used by the Wayland wire implementation plus one namespace
//! per protocol interface (opcode constants, request/event tables, enums).
//!
//! Descriptions are intentionally ignored: zshot only needs marshal metadata.

const std = @import("std");

const ArgKind = enum { int, uint, fixed, string, object, new_id, array, fd };

const Arg = struct {
    name: []const u8,
    kind: ArgKind,
    iface: ?[]const u8 = null,
    enum_name: ?[]const u8 = null,
    allow_null: bool = false,
};

const Msg = struct {
    name: []const u8,
    since: u32 = 1,
    destructor: bool = false,
    args: std.ArrayList(Arg) = .empty,
};

const EnumEntry = struct { name: []const u8, value: u32 };

const Enum = struct {
    name: []const u8,
    bitfield: bool = false,
    entries: std.ArrayList(EnumEntry) = .empty,
};

const Iface = struct {
    name: []const u8,
    version: u32 = 1,
    requests: std.ArrayList(*Msg) = .empty,
    events: std.ArrayList(*Msg) = .empty,
    enums: std.ArrayList(*Enum) = .empty,
};

const Attr = struct { name: []const u8, value: []const u8 };

const Tag = struct {
    name: []const u8,
    closing: bool = false,
    self_closing: bool = false,
    attrs: []const Attr = &.{},

    fn get(self: Tag, key: []const u8) ?[]const u8 {
        for (self.attrs) |a| {
            if (std.mem.eql(u8, a.name, key)) return a.value;
        }
        return null;
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

const Parser = struct {
    src: []const u8,
    a: std.mem.Allocator,
    pos: usize = 0,
    ifaces: *std.ArrayList(*Iface),
    cur_iface: ?*Iface = null,
    cur_msg: ?*Msg = null,
    cur_enum: ?*Enum = null,

    fn fail(self: *Parser, comptime msg: []const u8) error{Parse} {
        const line = std.mem.count(u8, self.src[0..@min(self.pos, self.src.len)], "\n") + 1;
        std.debug.print("protogen: {s} at line {d}\n", .{ msg, line });
        return error.Parse;
    }

    fn skipTo(self: *Parser, needle: []const u8) !void {
        const idx = std.mem.indexOfPos(u8, self.src, self.pos, needle) orelse
            return self.fail("unterminated construct");
        self.pos = idx + needle.len;
    }

    fn parseTag(self: *Parser) !?Tag {
        while (self.pos < self.src.len) {
            while (self.pos < self.src.len and self.src[self.pos] != '<') self.pos += 1;
            if (self.pos >= self.src.len) return null;

            const rest = self.src[self.pos..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                try self.skipTo("-->");
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<?")) {
                try self.skipTo("?>");
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<!")) {
                try self.skipTo(">");
                continue;
            }
            break;
        }
        if (self.pos >= self.src.len) return null;

        std.debug.assert(self.src[self.pos] == '<');
        self.pos += 1;

        var closing = false;
        if (self.pos < self.src.len and self.src[self.pos] == '/') {
            closing = true;
            self.pos += 1;
        }

        const name_start = self.pos;
        while (self.pos < self.src.len and !isSpace(self.src[self.pos]) and
            self.src[self.pos] != '>' and self.src[self.pos] != '/')
        {
            self.pos += 1;
        }
        const name = self.src[name_start..self.pos];
        if (name.len == 0) return self.fail("empty tag name");

        var attrs: std.ArrayList(Attr) = .empty;
        var self_closing = false;

        while (true) {
            while (self.pos < self.src.len and isSpace(self.src[self.pos])) self.pos += 1;
            if (self.pos >= self.src.len) return self.fail("unterminated tag");
            const c = self.src[self.pos];
            if (c == '>') {
                self.pos += 1;
                break;
            }
            if (c == '/') {
                if (self.pos + 1 >= self.src.len or self.src[self.pos + 1] != '>') {
                    return self.fail("bad self closing tag");
                }
                self.pos += 2;
                self_closing = true;
                break;
            }

            const an_start = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] != '=' and
                !isSpace(self.src[self.pos]) and self.src[self.pos] != '>')
            {
                self.pos += 1;
            }
            const an = self.src[an_start..self.pos];
            while (self.pos < self.src.len and isSpace(self.src[self.pos])) self.pos += 1;
            if (self.pos >= self.src.len or self.src[self.pos] != '=') {
                return self.fail("attribute without value");
            }
            self.pos += 1;
            while (self.pos < self.src.len and isSpace(self.src[self.pos])) self.pos += 1;
            if (self.pos >= self.src.len) return self.fail("missing attribute quote");
            const quote = self.src[self.pos];
            if (quote != '"' and quote != '\'') return self.fail("bad attribute quote");
            self.pos += 1;
            const av_start = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] != quote) self.pos += 1;
            if (self.pos >= self.src.len) return self.fail("unterminated attribute");
            const av = self.src[av_start..self.pos];
            self.pos += 1;
            try attrs.append(self.a, .{ .name = an, .value = av });
        }

        return .{
            .name = name,
            .closing = closing,
            .self_closing = self_closing,
            .attrs = attrs.items,
        };
    }

    fn parseArgKind(s: []const u8) !ArgKind {
        if (std.mem.eql(u8, s, "int")) return .int;
        if (std.mem.eql(u8, s, "uint")) return .uint;
        if (std.mem.eql(u8, s, "fixed")) return .fixed;
        if (std.mem.eql(u8, s, "string")) return .string;
        if (std.mem.eql(u8, s, "object")) return .object;
        if (std.mem.eql(u8, s, "new_id")) return .new_id;
        if (std.mem.eql(u8, s, "array")) return .array;
        if (std.mem.eql(u8, s, "fd")) return .fd;
        std.debug.print("protogen: unknown arg type '{s}'\n", .{s});
        return error.Parse;
    }

    fn onTag(self: *Parser, tag: Tag) !void {
        if (tag.closing) {
            if (std.mem.eql(u8, tag.name, "interface")) {
                self.cur_iface = null;
            } else if (std.mem.eql(u8, tag.name, "request") or
                std.mem.eql(u8, tag.name, "event"))
            {
                self.cur_msg = null;
            } else if (std.mem.eql(u8, tag.name, "enum")) {
                self.cur_enum = null;
            }
            return;
        }

        if (std.mem.eql(u8, tag.name, "interface")) {
            const name = tag.get("name") orelse return self.fail("interface without name");
            const ver_s = tag.get("version") orelse "1";
            const version = try std.fmt.parseInt(u32, ver_s, 0);
            const iface = try self.a.create(Iface);
            iface.* = .{ .name = name, .version = version };
            try self.ifaces.append(self.a, iface);
            self.cur_iface = iface;
            self.cur_msg = null;
            self.cur_enum = null;
            return;
        }

        if (std.mem.eql(u8, tag.name, "request") or std.mem.eql(u8, tag.name, "event")) {
            const iface = self.cur_iface orelse return self.fail("message outside interface");
            const name = tag.get("name") orelse return self.fail("message without name");
            const since = if (tag.get("since")) |s| try std.fmt.parseInt(u32, s, 0) else 1;
            const is_req = std.mem.eql(u8, tag.name, "request");
            const destructor = if (is_req)
                (tag.get("type") != null and std.mem.eql(u8, tag.get("type").?, "destructor"))
            else
                false;

            const msg = try self.a.create(Msg);
            msg.* = .{ .name = name, .since = since, .destructor = destructor };
            if (is_req) {
                try iface.requests.append(self.a, msg);
            } else {
                try iface.events.append(self.a, msg);
            }
            self.cur_msg = msg;
            return;
        }

        if (std.mem.eql(u8, tag.name, "arg")) {
            const msg = self.cur_msg orelse return self.fail("arg outside message");
            const name = tag.get("name") orelse "";
            const type_s = tag.get("type") orelse return self.fail("arg without type");
            const kind = try parseArgKind(type_s);
            const allow_null = if (tag.get("allow-null")) |v| std.mem.eql(u8, v, "true") else false;
            try msg.args.append(self.a, .{
                .name = name,
                .kind = kind,
                .iface = tag.get("interface"),
                .enum_name = tag.get("enum"),
                .allow_null = allow_null,
            });
            return;
        }

        if (std.mem.eql(u8, tag.name, "enum")) {
            const iface = self.cur_iface orelse return self.fail("enum outside interface");
            const name = tag.get("name") orelse return self.fail("enum without name");
            const bitfield = if (tag.get("bitfield")) |v| std.mem.eql(u8, v, "true") else false;
            const e = try self.a.create(Enum);
            e.* = .{ .name = name, .bitfield = bitfield };
            try iface.enums.append(self.a, e);
            self.cur_enum = e;
            return;
        }

        if (std.mem.eql(u8, tag.name, "entry")) {
            const e = self.cur_enum orelse return self.fail("entry outside enum");
            const name = tag.get("name") orelse return self.fail("entry without name");
            const value_s = tag.get("value") orelse return self.fail("entry without value");
            const value = try std.fmt.parseInt(u32, value_s, 0);
            try e.entries.append(self.a, .{ .name = name, .value = value });
            return;
        }
    }

    fn run(self: *Parser) !void {
        while (try self.parseTag()) |tag| {
            try self.onTag(tag);
        }
    }
};

fn sanitize(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name) |c| {
        if (c == '-' or c == ' ') {
            try out.append(a, '_');
        } else if (std.ascii.isAlphanumeric(c) or c == '_') {
            try out.append(a, c);
        } else {
            try out.append(a, '_');
        }
    }
    if (out.items.len == 0) try out.append(a, '_');
    if (std.ascii.isDigit(out.items[0])) try out.insert(a, 0, '_');
    if (isKeyword(out.items)) try out.append(a, '_');
    return out.items;
}

fn isKeyword(name: []const u8) bool {
    const kws = [_][]const u8{
        "addrspace",      "align",    "allowzero", "and",       "anyframe",    "anytype",
        "asm",            "async",    "await",     "bool",      "break",       "callconv",
        "catch",          "comptime", "const",     "continue",  "defer",       "else",
        "enum",           "errdefer", "error",     "export",    "extern",      "false",
        "fn",             "for",      "if",        "inline",    "isize",       "linksection",
        "noalias",        "noinline", "noreturn",  "nosuspend", "null",        "opaque",
        "or",             "orelse",   "packed",    "pub",       "resume",      "return",
        "struct",         "suspend",  "switch",    "test",      "threadlocal", "true",
        "try",            "type",     "undefined", "union",     "unreachable", "usize",
        "usingnamespace", "var",      "void",      "volatile",  "while",       "u8",
        "u16",            "u32",      "u64",       "u128",      "i8",          "i16",
        "i32",            "i64",      "i128",      "f16",       "f32",         "f64",
        "f80",            "f128",     "c_int",     "c_uint",    "c_long",      "c_ulong",
        "c_char",         "c_short",  "c_ushort",  "anyopaque",
    };
    for (kws) |k| if (std.mem.eql(u8, k, name)) return true;
    return false;
}

/// wayland-scanner inserts implicit "interface" (string) and "version" (uint)
/// arguments before a new_id argument that has no interface, which is how
/// wl_registry.bind is encoded on the wire ("usun").
fn applyScannerQuirks(a: std.mem.Allocator, ifaces: []*Iface) !void {
    for (ifaces) |iface| {
        if (!std.mem.eql(u8, iface.name, "wl_registry")) continue;
        for (iface.requests.items) |msg| {
            if (!std.mem.eql(u8, msg.name, "bind")) continue;
            msg.args = .empty;
            try msg.args.append(a, .{ .name = "name", .kind = .uint });
            try msg.args.append(a, .{ .name = "interface", .kind = .string });
            try msg.args.append(a, .{ .name = "version", .kind = .uint });
            try msg.args.append(a, .{ .name = "id", .kind = .new_id, .iface = "wl_registry" });
        }
    }
}

fn writeAll(fd: std.c.fd_t, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const n = std.c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) return error.WriteFailed;
        if (n == 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

fn readFile(a: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try a.dupeSentinel(u8, path, 0);
    const fd = std.c.open(path_z.ptr, .{});
    if (fd < 0) {
        std.debug.print("protogen: cannot open {s}\n", .{path});
        return error.OpenFailed;
    }
    defer _ = std.c.close(fd);

    var out: std.ArrayList(u8) = .empty;
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(a, buf[0..@intCast(n)]);
    }
    return out.toOwnedSlice(a);
}

const Writer = struct {
    a: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn print(self: *Writer, comptime fmt: []const u8, args: anytype) !void {
        try self.buf.print(self.a, fmt, args);
    }

    fn write(self: *Writer, s: []const u8) !void {
        try self.buf.appendSlice(self.a, s);
    }
};

fn writeArg(w: *Writer, arg: Arg) !void {
    try w.print("            .{{ .name = \"{s}\", .kind = .{s}", .{ arg.name, @tagName(arg.kind) });
    if (arg.iface) |s| try w.print(", .iface = \"{s}\"", .{s});
    if (arg.enum_name) |s| try w.print(", .enum_name = \"{s}\"", .{s});
    if (arg.allow_null) try w.write(", .allow_null = true");
    try w.write(" },\n");
}

pub fn main(init: std.process.Init.Minimal) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var argv: std.ArrayList([]const u8) = .empty;
    var it = std.process.Args.Iterator.init(init.args);
    while (it.next()) |arg| try argv.append(a, arg);
    if (argv.items.len < 3) {
        std.debug.print("usage: protogen <out.zig> <protocol.xml>...\n", .{});
        return error.Usage;
    }
    // The build system passes the output file as the final argument.
    const out_path = argv.items[argv.items.len - 1];

    var ifaces: std.ArrayList(*Iface) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    for (argv.items[1 .. argv.items.len - 1]) |path| {
        try files.append(a, path);
        const src = try readFile(a, path);
        var p = Parser{ .src = src, .a = a, .ifaces = &ifaces };
        try p.run();
    }

    try applyScannerQuirks(a, ifaces.items);

    var w = Writer{ .a = a };
    try w.write(
        \\//! Generated by tools/protogen from protocol/*.xml. DO NOT EDIT.
        \\//!
        \\//! Source files:
    );
    for (files.items) |f| {
        try w.print("\n//!   {s}", .{std.fs.path.basename(f)});
    }
    try w.write(
        \\
        \\const std = @import("std");
        \\
        \\pub const ArgKind = enum(u8) { int, uint, fixed, string, object, new_id, array, fd };
        \\
        \\pub const Arg = struct {
        \\    name: []const u8,
        \\    kind: ArgKind,
        \\    iface: ?[]const u8 = null,
        \\    enum_name: ?[]const u8 = null,
        \\    allow_null: bool = false,
        \\};
        \\
        \\pub const Message = struct {
        \\    name: []const u8,
        \\    opcode: u16,
        \\    since: u32,
        \\    args: []const Arg,
        \\    destructor: bool = false,
        \\};
        \\
        \\pub const Interface = struct {
        \\    name: []const u8,
        \\    version: u32,
        \\    requests: []const Message,
        \\    events: []const Message,
        \\};
        \\
        \\
    );

    for (ifaces.items) |iface| {
        const iname = try sanitize(a, iface.name);
        try w.print("pub const {s} = struct {{\n", .{iname});
        try w.print("    pub const name: []const u8 = \"{s}\";\n", .{iface.name});
        try w.print("    pub const version: u32 = {d};\n", .{iface.version});

        try w.write("    pub const Request = struct {\n");
        for (iface.requests.items, 0..) |msg, i| {
            try w.print("        pub const {s}: u16 = {d};\n", .{ try sanitize(a, msg.name), i });
        }
        try w.write("    };\n");
        try w.write("    pub const Event = struct {\n");
        for (iface.events.items, 0..) |msg, i| {
            try w.print("        pub const {s}: u16 = {d};\n", .{ try sanitize(a, msg.name), i });
        }
        try w.write("    };\n\n");

        try w.print("    pub const requests: [{d}]Message = .{{\n", .{iface.requests.items.len});
        for (iface.requests.items, 0..) |msg, i| {
            try w.print(
                "        .{{ .name = \"{s}\", .opcode = {d}, .since = {d}, .destructor = {} , .args = &.{{\n",
                .{ msg.name, i, msg.since, msg.destructor },
            );
            for (msg.args.items) |arg| try writeArg(&w, arg);
            try w.write("        } },\n");
        }
        try w.write("    };\n");

        try w.print("    pub const events: [{d}]Message = .{{\n", .{iface.events.items.len});
        for (iface.events.items, 0..) |msg, i| {
            try w.print(
                "        .{{ .name = \"{s}\", .opcode = {d}, .since = {d}, .args = &.{{\n",
                .{ msg.name, i, msg.since },
            );
            for (msg.args.items) |arg| try writeArg(&w, arg);
            try w.write("        } },\n");
        }
        try w.write("    };\n\n");

        try w.write(
            \\    pub const iface: Interface = .{
            \\        .name = name,
            \\        .version = version,
            \\        .requests = &requests,
            \\        .events = &events,
            \\    };
            \\
        );

        if (iface.enums.items.len > 0) {
            try w.write("    pub const Enum = struct {\n");
            for (iface.enums.items) |e| {
                try w.print("        pub const {s} = struct {{\n", .{try sanitize(a, e.name)});
                for (e.entries.items) |entry| {
                    try w.print("            pub const {s}: u32 = {d};\n", .{
                        try sanitize(a, entry.name), entry.value,
                    });
                }
                try w.write("        };\n");
            }
            try w.write("    };\n");
        }
        try w.write("};\n\n");
    }

    try w.print("pub const interfaces = [{d}]*const Interface{{\n", .{ifaces.items.len});
    for (ifaces.items) |iface| {
        try w.print("    &{s}.iface,\n", .{try sanitize(a, iface.name)});
    }
    try w.write(
        \\};
        \\
        \\pub fn find(name: []const u8) ?*const Interface {
        \\    inline for (interfaces) |iface| {
        \\        if (std.mem.eql(u8, iface.name, name)) return iface;
        \\    }
        \\    return null;
        \\}
    );

    try writeFile(a, out_path, w.buf.items);
}

fn writeFile(a: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const path_z = try a.dupeSentinel(u8, path, 0);
    const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
    const fd = std.c.open(path_z.ptr, flags, @as(c_uint, 0o644));
    if (fd < 0) {
        std.debug.print("protogen: cannot create {s}\n", .{path});
        return error.OpenFailed;
    }
    defer _ = std.c.close(fd);
    try writeAll(fd, data);
}
