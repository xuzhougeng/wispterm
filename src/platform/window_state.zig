//! Window/UI state persistence — save/restore window geometry + onboarding flags
//! across sessions. Pure serialization/validation lives in window_state_codec.zig;
//! this module is the I/O layer (state file + display validation).

const app_io = @import("../runtime.zig");
const std = @import("std");
const platform_display = @import("display.zig");
const platform_dirs = @import("dirs.zig");
const codec = @import("window_state_codec.zig");

pub const PersistedState = codec.PersistedState;

/// Saved window geometry for restore. `width`/`height` are framebuffer pixels and
/// are null when no valid size was stored.
pub const WindowState = struct {
    x: i32,
    y: i32,
    width: ?i32 = null,
    height: ?i32 = null,
};

/// Saved quake-mode drop-down outer frame (screen coords). All fields required —
/// loadQuakeFrame returns null unless a complete, plausibly-sized frame is stored.
pub const QuakeFrame = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

// Last known windowed (non-maximized/fullscreen) top-left, in screen coords.
// Updated each frame while the window is windowed (see rememberWindowedPosition
// in AppWindow.zig) so the save-on-close path has a real position to persist when
// the window is closed while maximized or fullscreen.
pub threadlocal var g_windowed_x: i32 = 0;
pub threadlocal var g_windowed_y: i32 = 0;

/// Return the state file path in the platform config directory.
pub fn stateFilePath(allocator: std.mem.Allocator) ?[]const u8 {
    return platform_dirs.stateFilePath(allocator) catch null;
}

fn loadPersisted(allocator: std.mem.Allocator) codec.PersistedState {
    const path = stateFilePath(allocator) orelse return .{};
    defer allocator.free(path);
    const data = std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, allocator, .limited(4096)) catch return .{};
    defer allocator.free(data);
    return codec.parse(data);
}

fn savePersisted(allocator: std.mem.Allocator, state: codec.PersistedState) void {
    const path = stateFilePath(allocator) orelse return;
    defer allocator.free(path);
    var buf: [768]u8 = undefined;
    const content = codec.format(&buf, state) catch return;
    // Create the config directory first: on a first-ever launch it does not
    // exist yet (Config.ensureConfigExists only runs later, in the window
    // loop), and the bring-up crash fuse writes its marker through here before
    // then — without this, createFile fails and the marker is silently lost,
    // so the fuse never engages and the app crashes again (issue #259).
    if (std.fs.path.dirname(path)) |dir| std.Io.Dir.cwd().createDirPath(app_io.io(), dir) catch {};
    if (std.Io.Dir.cwd().createFile(app_io.io(), path, .{})) |file| {
        defer file.close(app_io.io());
        file.writeStreamingAll(app_io.io(), content) catch {};
    } else |_| {}
}

/// Load saved window geometry. Returns null unless a position is stored and its
/// restored frame lands on a visible monitor. Size is included only when stored
/// and non-degenerate.
pub fn loadWindowState(allocator: std.mem.Allocator) ?WindowState {
    const state = loadPersisted(allocator);
    const x = state.x orelse return null;
    const y = state.y orelse return null;

    // Check a point inside the restored frame, not just the saved origin.
    if (!platform_display.isPointOnAnyDisplay(x + 50, y + 50)) {
        std.debug.print("Saved window position ({}, {}) is off-screen, ignoring\n", .{ x, y });
        return null;
    }

    var result = WindowState{ .x = x, .y = y };
    if (state.width) |w| {
        if (state.height) |h| {
            if (codec.sizeIsValid(w, h)) {
                result.width = w;
                result.height = h;
            }
        }
    }
    return result;
}

/// Save window geometry (read-modify-write to preserve the onboarding flag).
/// `width`/`height` are framebuffer pixels; pass null to preserve the last saved
/// size (e.g. when saving while maximized/fullscreen).
pub fn saveWindowGeometry(allocator: std.mem.Allocator, x: i32, y: i32, width: ?i32, height: ?i32) void {
    const current = loadPersisted(allocator);
    savePersisted(allocator, codec.mergeGeometry(current, x, y, width, height));
}

/// Load the saved quake drop-down frame. Returns null unless all four fields are
/// stored and the size is non-degenerate. The caller is responsible for
/// validating the frame against the current monitor work area (resolution /
/// monitor changes), as `applyQuakeFrame` already does for the in-session frame.
pub fn loadQuakeFrame(allocator: std.mem.Allocator) ?QuakeFrame {
    const state = loadPersisted(allocator);
    const x = state.quake_x orelse return null;
    const y = state.quake_y orelse return null;
    const w = state.quake_width orelse return null;
    const h = state.quake_height orelse return null;
    if (!codec.sizeIsValid(w, h)) return null;
    return .{ .x = x, .y = y, .width = w, .height = h };
}

/// Save the quake drop-down outer frame (read-modify-write to preserve windowed
/// geometry + the onboarding flag).
pub fn saveQuakeFrame(allocator: std.mem.Allocator, x: i32, y: i32, width: i32, height: i32) void {
    const current = loadPersisted(allocator);
    savePersisted(allocator, codec.mergeQuakeFrame(current, x, y, width, height));
}

/// Whether the first-launch AI-agent setup form has already been shown.
pub fn aiSetupPrompted(allocator: std.mem.Allocator) bool {
    return loadPersisted(allocator).ai_setup_prompted;
}

/// Record that the first-launch AI-agent setup form has been shown
/// (read-modify-write to preserve geometry). No-op if already set.
pub fn setAiSetupPrompted(allocator: std.mem.Allocator) void {
    var current = loadPersisted(allocator);
    if (current.ai_setup_prompted) return;
    current.ai_setup_prompted = true;
    savePersisted(allocator, current);
}

/// Whether the one-time Copilot discoverability hint has already been shown.
pub fn copilotHintShown(allocator: std.mem.Allocator) bool {
    return loadPersisted(allocator).copilot_hint_shown;
}

/// Record that the Copilot hint has been shown (read-modify-write to preserve
/// geometry + other onboarding flags). No-op if already set.
pub fn setCopilotHintShown(allocator: std.mem.Allocator) void {
    var current = loadPersisted(allocator);
    if (current.copilot_hint_shown) return;
    current.copilot_hint_shown = true;
    savePersisted(allocator, current);
}

/// The remembered right-dock width, or null when none was saved yet.
pub fn rightDockWidth(allocator: std.mem.Allocator) ?i32 {
    return loadPersisted(allocator).right_dock_width;
}

/// Remember the right-dock width (read-modify-write to preserve geometry and
/// onboarding flags). No-op when unchanged.
pub fn setRightDockWidth(allocator: std.mem.Allocator, width: i32) void {
    var current = loadPersisted(allocator);
    if (current.right_dock_width) |w| if (w == width) return;
    current.right_dock_width = width;
    savePersisted(allocator, current);
}

/// The last app version whose "What's New" the user has seen (empty when none).
/// The returned slice is copied into `buf`; pass a buffer at least
/// `codec.version_max_len` bytes.
pub fn lastSeenVersion(allocator: std.mem.Allocator, buf: []u8) []const u8 {
    const v = loadPersisted(allocator).lastSeenVersion();
    const n = @min(v.len, buf.len);
    @memcpy(buf[0..n], v[0..n]);
    return buf[0..n];
}

/// Record `version` as the last-seen "What's New" version (read-modify-write to
/// preserve geometry + the onboarding flag). No-op if already equal.
pub fn recordSeenVersion(allocator: std.mem.Allocator, version: []const u8) void {
    const current = loadPersisted(allocator);
    if (std.mem.eql(u8, current.lastSeenVersion(), version)) return;
    savePersisted(allocator, codec.withLastSeenVersion(current, version));
}

/// The stored D3D present bring-up marker (empty when none). The returned
/// slice is copied into `buf`; pass at least `codec.bringup_max_len` bytes.
pub fn d3dBringup(allocator: std.mem.Allocator, buf: []u8) []const u8 {
    const m = loadPersisted(allocator).d3dBringup();
    const n = @min(m.len, buf.len);
    @memcpy(buf[0..n], m[0..n]);
    return buf[0..n];
}

/// Persist a D3D bring-up marker (read-modify-write). Written *before* the
/// first presenter init so a driver crash during bring-up leaves it behind.
pub fn recordD3dBringup(allocator: std.mem.Allocator, marker: []const u8) void {
    const current = loadPersisted(allocator);
    savePersisted(allocator, codec.withD3dBringup(current, marker));
}

/// Clear the marker after the process survived its first present — but only
/// a "probing" marker. A "blocked" marker must persist across launches, or a
/// machine whose driver crashes at init would alternate crash/run forever.
pub fn settleD3dBringup(allocator: std.mem.Allocator) void {
    const current = loadPersisted(allocator);
    if (current.d3d_bringup_len == 0) return;
    if (!std.mem.startsWith(u8, current.d3dBringup(), "probing:")) return;
    savePersisted(allocator, codec.withD3dBringup(current, ""));
}

/// Persist "blocked:<version>" so every later launch of this app version
/// skips the D3D present path from frame 0. Written when the flip path
/// proved broken or degraded *mid-session* — the only supported way to be on
/// GDI is to never flip-present the HWND, so recovery happens at the next
/// launch rather than in-session. An upgrade retries the flip path once.
pub fn blockD3dBringup(allocator: std.mem.Allocator, version: []const u8) void {
    const dxgi_core = @import("dxgi_core.zig");
    var buf: [dxgi_core.bringup_marker_max_len]u8 = undefined;
    const marker = dxgi_core.bringupBlockedMarker(&buf, version) catch return;
    recordD3dBringup(allocator, marker);
}

/// The stored native D3D11 renderer fallback marker (empty when none). Separate
/// from the OpenGL+DXGI presenter bring-up fuse above.
pub fn d3d11Fallback(allocator: std.mem.Allocator, buf: []u8) []const u8 {
    const m = loadPersisted(allocator).d3d11Fallback();
    const n = @min(m.len, buf.len);
    @memcpy(buf[0..n], m[0..n]);
    return buf[0..n];
}

/// Persist a native D3D11 renderer fallback marker. Later Phase V slices will
/// decide when to write it; this helper only provides the state-file plumbing.
pub fn recordD3d11Fallback(allocator: std.mem.Allocator, marker: []const u8) void {
    const current = loadPersisted(allocator);
    savePersisted(allocator, codec.withD3d11Fallback(current, marker));
}

test "savePersisted creates the config directory on a fresh profile" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Point the config dir at a not-yet-created nested subdirectory, mirroring
    // a first-ever launch where %APPDATA%\wispterm has never existed. The
    // bring-up crash fuse writes its marker here *before* the window loop runs
    // ensureConfigExists, so savePersisted must create the directory itself or
    // the marker is silently lost and the fuse never engages (issue #259).
    const base = try tmp.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(base);
    const config_dir = try std.fs.path.join(allocator, &.{ base, "missing", "wispterm" });
    defer allocator.free(config_dir);

    platform_dirs.setTestConfigDirForCurrentThread(config_dir);
    defer platform_dirs.clearTestConfigDirForCurrentThread();

    recordD3dBringup(allocator, "probing:9.9.9");

    var buf: [codec.bringup_max_len]u8 = undefined;
    try std.testing.expectEqualStrings("probing:9.9.9", d3dBringup(allocator, &buf));
}

test "d3d11 fallback marker persists independently from d3d bringup" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmp.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(base);
    const config_dir = try std.fs.path.join(allocator, &.{ base, "d3d11-fallback", "wispterm" });
    defer allocator.free(config_dir);

    platform_dirs.setTestConfigDirForCurrentThread(config_dir);
    defer platform_dirs.clearTestConfigDirForCurrentThread();

    recordD3dBringup(allocator, "probing:9.9.9");
    const marker = "d3d11:v1;kind=blocked;version=9.9.9;adapter=v10ded2684l1234abcd00000000;reason=device_lost";
    recordD3d11Fallback(allocator, marker);

    var bringup_buf: [codec.bringup_max_len]u8 = undefined;
    var fallback_buf: [codec.d3d11_fallback_max_len]u8 = undefined;
    try std.testing.expectEqualStrings("probing:9.9.9", d3dBringup(allocator, &bringup_buf));
    try std.testing.expectEqualStrings(marker, d3d11Fallback(allocator, &fallback_buf));

    recordD3d11Fallback(allocator, "");
    try std.testing.expectEqualStrings("", d3d11Fallback(allocator, &fallback_buf));
    try std.testing.expectEqualStrings("probing:9.9.9", d3dBringup(allocator, &bringup_buf));
}
