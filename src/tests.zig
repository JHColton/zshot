const std = @import("std");
const protocol = @import("protocol");

test "protocol metadata was generated" {
    try std.testing.expect(protocol.interfaces.len > 30);
    try std.testing.expect(protocol.find("wl_display") != null);
    try std.testing.expect(protocol.find("xdg_toplevel") != null);
    try std.testing.expect(protocol.find("zwlr_layer_shell_v1") != null);
    try std.testing.expect(protocol.find("ext_output_image_capture_source_manager_v1") != null);
    try std.testing.expect(protocol.find("ext_image_copy_capture_manager_v1") != null);
    try std.testing.expect(protocol.find("zwlr_screencopy_manager_v1") != null);
}

test "known opcodes" {
    try std.testing.expectEqual(@as(u16, 0), protocol.wl_display.Request.sync);
    try std.testing.expectEqual(@as(u16, 1), protocol.wl_display.Request.get_registry);
    try std.testing.expectEqual(@as(u16, 1), protocol.wl_surface.Request.attach);
    try std.testing.expectEqual(@as(u16, 2), protocol.xdg_wm_base.Request.get_xdg_surface);
}

test {
    _ = @import("wl/wire_test.zig");
    _ = @import("wl/clipboard.zig");
}

test {
    _ = @import("img/png.zig");
    _ = @import("img/resample.zig");
    _ = @import("img/stitch.zig");
}

test {
    _ = @import("kwin/screenshooter_test.zig");
}

test {
    _ = @import("ui/selection.zig");
    _ = @import("ui/badge.zig");
}

test {
    _ = @import("config.zig");
    _ = @import("actions.zig");
}

test {
    _ = @import("capture/backend.zig");
    _ = @import("capture/native.zig");
    _ = @import("capture/pixels.zig");
}
