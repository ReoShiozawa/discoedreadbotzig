const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zigcord_dep = b.dependency("zigcord", .{});
    const zigcord_module = zigcord_dep.module("zigcord");

    const weebsocket_dep = b.dependency("weebsocket", .{});
    const weebsocket_module = weebsocket_dep.module("weebsocket");

    const main_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigcord", .module = zigcord_module },
            .{ .name = "weebsocket", .module = weebsocket_module },
        },
    });

    const exe = b.addExecutable(.{
        .name = "zig-yomiage",
        .root_module = main_module,
    });

    // libopus リンク (macOS Homebrew)
    exe.addIncludePath(.{ .cwd_relative = "/opt/homebrew/include" });
    exe.addLibraryPath(.{ .cwd_relative = "/opt/homebrew/lib" });
    exe.linkSystemLibrary("opus");
    exe.linkLibC();

    b.installArtifact(exe);
}