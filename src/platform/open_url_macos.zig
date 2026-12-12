const std = @import("std");

extern fn wispterm_macos_workspace_open_url(url: [*:0]const u8) bool;
extern fn wispterm_macos_workspace_open_path(path: [*:0]const u8, reveal: bool) bool;

pub fn open(allocator: std.mem.Allocator, request: anytype) bool {
    const url = allocator.dupeSentinel(u8, request.url, 0) catch return false;
    defer allocator.free(url);
    return wispterm_macos_workspace_open_url(url.ptr);
}

pub fn reveal(allocator: std.mem.Allocator, path: []const u8) bool {
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(path_z);
    return wispterm_macos_workspace_open_path(path_z.ptr, true);
}
