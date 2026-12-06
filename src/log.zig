const std = @import("std");

pub var verbose: bool = false;

pub fn info(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("zshot: " ++ fmt ++ "\n", args);
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("zshot: warning: " ++ fmt ++ "\n", args);
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("zshot: error: " ++ fmt ++ "\n", args);
}

pub fn debug(comptime fmt: []const u8, args: anytype) void {
    if (verbose) std.debug.print("zshot: debug: " ++ fmt ++ "\n", args);
}
