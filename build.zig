const std = @import("std");

const protocol_files = [_][]const u8{
    "wayland.xml",
    "xdg-shell.xml",
    "xdg-output-unstable-v1.xml",
    "viewporter.xml",
    "cursor-shape-v1.xml",
    "xdg-activation-v1.xml",
    "ext-image-capture-source-v1.xml",
    "ext-image-copy-capture-v1.xml",
    "wlr-screencopy-unstable-v1.xml",
    "wlr-layer-shell-unstable-v1.xml",
};

pub fn build(b: *std.Build) void {
    const host_os = b.graph.host.result.os.tag;

    // This project targets Linux/Wayland. When building from a non-Linux host
    // (e.g. macOS during development), default to a dynamically linked
    // x86_64-linux-gnu binary that runs on Fedora. Override with -Dtarget=...
    const default_target: std.Target.Query = if (host_os == .linux)
        .{}
    else
        .{
            .cpu_arch = .x86_64,
            .os_tag = .linux,
            .abi = .gnu,
            .glibc_version = .{ .major = 2, .minor = 39, .patch = 0 },
        };

    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});
    // @tagName keeps this working across Zig versions where the enum was
    // named OptimizeMode with capitalized variants (0.16) or Optimize with
    // lowercase variants (0.17+).
    const is_debug = std.ascii.eqlIgnoreCase(@tagName(optimize), "debug");
    const strip = b.option(bool, "strip", "Strip debug symbols from the binary") orelse !is_debug;

    // Host tool: protocol XML -> Zig metadata (generated at build time).
    const protogen = b.addExecutable(.{
        .name = "protogen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/protogen/main.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .link_libc = true,
        }),
    });
    const gen = b.addRunArtifact(protogen);
    for (protocol_files) |name| {
        gen.addFileArg(b.path(b.fmt("protocol/{s}", .{name})));
    }
    const proto_src = gen.addOutputFileArg("protocol_gen.zig");
    const protocol_mod = b.createModule(.{ .root_source_file = proto_src });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
        },
    });
    const exe = b.addExecutable(.{ .name = "zshot", .root_module = exe_mod });
    b.installArtifact(exe);

    // Application icon set (generated from assets/icons/zshot-master.webp).
    // Installed alongside the binary so `zig build install --prefix ...`
    // produces a complete prefix; --setup also installs the embedded
    // 256px icon for manual binary-only installs.
    const icon_sizes = [_]u32{ 16, 24, 32, 48, 64, 128, 256, 512 };
    for (icon_sizes) |size| {
        b.installFile(
            b.fmt("assets/icons/hicolor/{d}x{d}/apps/zshot.png", .{ size, size }),
            b.fmt("share/icons/hicolor/{d}x{d}/apps/zshot.png", .{ size, size }),
        );
    }

    // Unit tests run on the build host. They exercise portable modules
    // (wire format, selection math, PNG, config, mocked KWin D-Bus calls).
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .link_libc = true,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
        },
    });
    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    const run_cmd = b.addRunArtifact(exe);
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run zshot (must be a Linux target or host)");
    run_step.dependOn(&run_cmd.step);
}
