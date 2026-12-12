const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    _ = b.addModule("sdl", .{
        .root_source_file = b.path("sdl.zig"),
        .target = target,
    });
    // The parent supplies translated declarations. Only the desktop links SDL3.
}
