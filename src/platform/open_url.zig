const std = @import("std");
const builtin = @import("builtin");

pub const Backend = enum {
    windows,
    macos,
    posix,
    unsupported,
};

pub fn backendForOs(comptime os_tag: std.Target.Os.Tag) Backend {
    return switch (os_tag) {
        .windows => .windows,
        .macos => .macos,
        .linux, .freebsd => .posix,
        else => .unsupported,
    };
}

const impl = switch (backendForOs(builtin.os.tag)) {
    .windows => @import("open_url_windows.zig"),
    .macos => @import("open_url_macos.zig"),
    .posix => @import("open_url_posix.zig"),
    .unsupported => @import("open_url_unsupported.zig"),
};

pub const Kind = enum {
    unknown,
    text,
    html,
};

pub const Request = struct {
    kind: Kind = .unknown,
    url: []const u8,
};

pub fn open(allocator: std.mem.Allocator, request: Request) bool {
    return impl.open(allocator, request);
}

/// Open the native file manager with `path` highlighted (Explorer on Windows,
/// Finder on macOS, the containing folder on Linux). Best-effort: returns false
/// when the platform has no file manager integration.
pub fn reveal(allocator: std.mem.Allocator, path: []const u8) bool {
    return impl.reveal(allocator, path);
}

test "platform open url API accepts a typed request without a native window handle" {
    const request = Request{ .kind = .html, .url = "https://example.test" };

    try std.testing.expectEqual(Kind.html, request.kind);
    try std.testing.expectEqualStrings("https://example.test", request.url);
    try std.testing.expectEqual(@as(usize, 2), @typeInfo(@TypeOf(open)).@"fn".param_types.len);
    try std.testing.expect(@typeInfo(@TypeOf(open)).@"fn".param_types[0].? == std.mem.Allocator);
    try std.testing.expect(@typeInfo(@TypeOf(open)).@"fn".param_types[1].? == Request);
    try std.testing.expect(@typeInfo(@TypeOf(open)).@"fn".return_type.? == bool);
}

test "platform open url selects backend by target OS" {
    try std.testing.expectEqual(Backend.windows, backendForOs(.windows));
    try std.testing.expectEqual(Backend.posix, backendForOs(.linux));
    try std.testing.expectEqual(Backend.macos, backendForOs(.macos));
}
