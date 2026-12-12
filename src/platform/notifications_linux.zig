//! Linux notification backend: window attention via SDL_FlashWindow and
//! desktop notifications via the `notify-send` command-line tool.
//!
//! notify-send is part of libnotify and present on most desktop Linux systems
//! (GNOME, KDE, XFCE, etc.). When absent the call is silently swallowed.

const app_io = @import("../runtime.zig");
const std = @import("std");
const c = @import("../apprt/sdl.zig").c;
const platform_window = @import("window.zig");

const NativeHandle = platform_window.NativeHandle;

/// No-op on Linux: SDL has no cross-platform alert-sound API.
/// The terminal bell is already handled by the pty/VT layer writing '\x07'.
pub fn bell() void {}

pub fn bindWindow(handle: NativeHandle) void {
    _ = handle;
}

/// Flash the taskbar/window-decoration entry until the window is focused.
pub fn requestAttention(handle: NativeHandle) void {
    const win: *c.SDL_Window = @ptrCast(handle);
    _ = c.SDL_FlashWindow(win, c.SDL_FLASH_UNTIL_FOCUSED);
}

/// Spawn `notify-send` with the given title and body.
/// If notify-send is absent or fails the error is silently discarded.
pub fn showDesktopNotification(title: [:0]const u8, body: [:0]const u8) void {
    var spawn_options: std.process.SpawnOptions = .{ .argv = &.{ "notify-send", std.mem.span(title.ptr), std.mem.span(body.ptr) } };
    spawn_options.stdout = .ignore;
    spawn_options.stderr = .ignore;
    var child = std.process.spawn(app_io.io(), spawn_options) catch return;
    _ = child.wait(app_io.io()) catch {};
}

/// Linux has no authorization gate for desktop notifications.
pub fn notificationAuthStatus() u8 {
    return 2; // authorized
}

/// No authorization request needed on Linux.
pub fn requestNotificationAuth() void {}

pub fn handleCallback(
    msg: platform_window.MessageId,
    wparam: platform_window.WordParam,
    lparam: platform_window.LongParam,
) bool {
    _ = msg;
    _ = wparam;
    _ = lparam;
    return false;
}

/// notify-send spawns leave nothing to tear down.
pub fn cleanup() void {}
