//! WispTerm entry point.
//!
//! Handles CLI args and special commands, then creates an App which
//! manages one or more AppWindow instances. Most terminal logic lives
//! in AppWindow.zig.

const app_io = @import("runtime.zig");
const std = @import("std");
const update_inplace = @import("update_inplace.zig");
const builtin = @import("builtin");
const Config = @import("config.zig");
const App = @import("App.zig");
const memory_digest_scheduler = @import("memory_digest/scheduler.zig");
const image_decoder = @import("image_decoder.zig");
const app_metadata = @import("app_metadata.zig");
const platform_console = @import("platform/console.zig");
const font_backend = @import("platform/font_backend.zig");
const render_diagnostics = @import("render_diagnostics.zig");
const window_backend = @import("platform/window_backend.zig");
const gpu = @import("renderer/gpu/gpu.zig");
const i18n = @import("i18n.zig");
const ai_chat = @import("assistant/conversation/session.zig");
const build_options = @import("build_options");
const diag_log = @import("diag_log.zig");

/// Diagnostic builds (-Ddebug-console) route std.log to the on-disk debug log;
/// normal builds keep std defaults (zero cost).
pub const std_options: std.Options = if (build_options.debug_console)
    .{ .logFn = diag_log.logFn, .log_level = .debug }
else
    .{};

/// Diagnostic builds write a crash report before aborting; normal builds use the
/// default panic.
pub const panic = if (build_options.debug_console)
    std.debug.FullPanic(diag_log.panicFn)
else
    std.debug.FullPanic(std.debug.defaultPanic);

// ============================================================================
// Font Discovery Test Functions (use --list-fonts or --test-font-discovery)
// ============================================================================

fn prepareCliConsole() void {
    platform_console.prepareCliConsole();
}

/// macOS-only: .app bundles launched by launchd inherit cwd "/", which then
/// leaks into every new shell session (initial_cwd, getActiveCwd, PTY
/// inherited cwd). Reroot to $HOME so newly spawned tabs/splits land where
/// the user expects, while leaving wispterm alone when it was invoked from a
/// real shell with a meaningful cwd.
///
/// Wrapped in a comptime os.tag check so Windows builds skip the whole body
/// — std.posix.getenv is a @compileError on Windows (env strings are
/// WTF-16, not UTF-8), and an unguarded reference here breaks the Windows
/// release build.
fn rerootCwdFromBundleRootIfNeeded() void {
    if (builtin.os.tag == .macos) {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = app_io.currentPath(&buf) catch return;
        if (!std.mem.eql(u8, cwd, "/")) return;
        const home = app_io.environ().getPosix("HOME") orelse return;
        std.process.setCurrentPath(app_io.io(), home) catch {};
    }
}

fn listSystemFonts(allocator: std.mem.Allocator, writer: anytype) !void {
    try writer.print("Listing system fonts...\nBackend: {s}\n\n", .{font_backend.discoveryDisplayName()});

    var discovery = font_backend.FontDiscovery.init() catch |err| {
        try writer.print("{s}: {}\n", .{ font_backend.discoveryInitErrorPrefix(), err });
        return err;
    };
    defer discovery.deinit();

    const families = try discovery.listFontFamilies(allocator);
    defer {
        for (families) |f| allocator.free(f);
        allocator.free(families);
    }

    try writer.print("Found {} font families:\n", .{families.len});
    for (families, 0..) |family, i| {
        try writer.print("  {d:4}. {s}\n", .{ i + 1, family });
    }
}

fn testFontDiscovery(allocator: std.mem.Allocator, writer: anytype) !void {
    try writer.print("Testing font discovery...\n\n", .{});

    var discovery = font_backend.FontDiscovery.init() catch |err| {
        try writer.print("{s}: {}\n", .{ font_backend.discoveryInitErrorPrefix(), err });
        return err;
    };
    defer discovery.deinit();

    // Test fonts to look for
    const test_fonts = [_][]const u8{
        "JetBrains Mono",
        "Cascadia Code",
        "Consolas",
        "Courier New",
        "Arial",
        "Segoe UI",
        "NonExistentFont12345",
    };

    for (test_fonts) |font_name| {
        try writer.print("Looking for '{s}'... ", .{font_name});

        if (discovery.findFontFilePath(allocator, font_name, .NORMAL, .NORMAL)) |maybe_result| {
            if (maybe_result) |result| {
                var r = result;
                defer r.deinit();
                try writer.writeAll("FOUND\n");
                try writer.print("  Path: {s}\n", .{result.path});
                try writer.print("  Face index: {}\n\n", .{result.face_index});
            } else {
                try writer.writeAll("NOT FOUND\n\n");
            }
        } else |err| {
            try writer.print("ERROR: {}\n\n", .{err});
        }
    }
}

pub fn main(context: std.process.Init) !void {
    app_io.init(context);
    const allocator = context.gpa;

    // Handle special commands before loading full config
    const cli_command_mode =
        Config.hasCommand(allocator, "help") or
        Config.hasCommand(allocator, "h") or
        Config.hasCommand(allocator, "version") or
        Config.hasCommand(allocator, "v") or
        Config.hasCommand(allocator, "list-fonts") or
        Config.hasCommand(allocator, "list-themes") or
        Config.hasCommand(allocator, "test-font-discovery") or
        Config.hasCommand(allocator, "show-config-path");
    if (cli_command_mode) prepareCliConsole();

    if (Config.hasCommand(allocator, "help") or Config.hasCommand(allocator, "h")) {
        Config.printHelp();
        return;
    }
    if (Config.hasCommand(allocator, "version") or Config.hasCommand(allocator, "v")) {
        var output = std.Io.File.stdout().writerStreaming(app_io.io(), &.{});
        try app_metadata.printVersion(&output.interface);
        return;
    }
    if (Config.hasCommand(allocator, "list-fonts")) {
        var output = std.Io.File.stdout().writerStreaming(app_io.io(), &.{});
        try listSystemFonts(allocator, &output.interface);
        return;
    }
    if (Config.hasCommand(allocator, "list-themes")) {
        Config.listThemes();
        return;
    }
    if (Config.hasCommand(allocator, "test-font-discovery")) {
        var output = std.Io.File.stdout().writerStreaming(app_io.io(), &.{});
        try testFontDiscovery(allocator, &output.interface);
        return;
    }
    if (Config.hasCommand(allocator, "show-config-path")) {
        Config.printConfigPath(allocator);
        return;
    }

    // In-app GPU render benchmark: needs a real window + GPU context, so it
    // runs through the normal App/AppWindow startup with a flag that makes
    // AppWindow substitute a virtual benchmark surface and drive the loop.
    if (Config.hasCommand(allocator, "benchmark")) {
        @import("benchmark/driver.zig").enabled = true;
    }

    if (build_options.debug_console) {
        diag_log.init();
        diag_log.installCrashHandlers();
        std.log.info("diagnostic build start version={s}", .{build_options.app_version});
    }
    defer if (build_options.debug_console) diag_log.close();

    std.debug.print("WispTerm starting...\n", .{});
    // Relaunched by an in-place update: tell the old version we are up, wait
    // for it to exit (it owns ports we bind), and clean up after the swap.
    update_inplace.onStartup(allocator);
    rerootCwdFromBundleRootIfNeeded();
    image_decoder.install();

    // Load configuration: defaults → config file → CLI flags
    const cfg = try Config.load(allocator);
    defer cfg.deinit(allocator);

    if (cfg.config_path) |path| {
        std.debug.print("Config loaded from: {s}\n", .{path});
    } else {
        std.debug.print("No config file found, using defaults\n", .{});
    }

    // Apply memory-digest scheduler settings from the initial config load.
    // AppWindow.init only copies individual fields out of App (not the whole
    // Config), so this is the one place that sees the full Config before
    // window setup; applyReloadedConfig covers every later hot-reload.
    memory_digest_scheduler.updateSettings(.{
        .enabled = cfg.@"memory-digest-enabled",
        .profile_name = cfg.@"memory-digest-profile",
        .run_after = cfg.@"memory-digest-run-after",
        .scan_remote = cfg.@"memory-digest-scan-remote",
        .backfill_days = cfg.@"memory-digest-backfill-days",
        .max_chars = cfg.@"memory-digest-max-chars",
        .input_budget_chars = cfg.@"memory-digest-input-budget-chars",
    });

    // Resolve UI language (explicit config > system locale > en) before any
    // window/UI renders. Restart-applied (no live switch in v1).
    i18n.applyConfig(allocator, cfg.language);

    // Honor the config opt-in for render diagnostics before any window/GL
    // exists, so the very first WM_SIZE/WM_DPICHANGED events are captured.
    render_diagnostics.enableFromConfig(cfg.@"wispterm-debug-render");

    // Present-path selection must be decided before the first window is
    // created (the presenter is built right after the GL context).
    const use_legacy_gl_dx_present = cfg.@"wispterm-d3d-present" and gpu.active != .d3d11;
    window_backend.setFlipPresentEnabled(use_legacy_gl_dx_present);

    // Bring-up crash fuse: presenter init runs driver code (wglDX*NV, D3D11)
    // that broken ICDs crash in instead of failing — which previously meant
    // the app never opened again on those machines. Leave a marker before
    // the first attempt; AppWindow clears it after the first survived
    // present. Finding our own marker at startup = last bring-up died →
    // stop trying the D3D path for this app version (an upgrade retries).
    if (comptime builtin.os.tag == .windows) {
        if (use_legacy_gl_dx_present) {
            const window_state = @import("platform/window_state.zig");
            const dxgi_core = @import("platform/dxgi_core.zig");
            var stored_buf: [dxgi_core.bringup_marker_max_len]u8 = undefined;
            const stored = window_state.d3dBringup(allocator, &stored_buf);
            var marker_buf: [dxgi_core.bringup_marker_max_len]u8 = undefined;
            switch (dxgi_core.bringupFuseDecision(stored, app_metadata.version)) {
                .blocked => {
                    window_backend.setFlipPresentEnabled(false);
                    render_diagnostics.log("dx-present bring-up fuse tripped (\"{s}\") — GDI for this version", .{stored});
                    std.debug.print("Win32: last DXGI present bring-up did not survive; using SwapBuffers for v{s}\n", .{app_metadata.version});
                    if (dxgi_core.bringupMarkerIsProbing(stored)) {
                        if (dxgi_core.bringupBlockedMarker(&marker_buf, app_metadata.version)) |m|
                            window_state.recordD3dBringup(allocator, m)
                        else |_| {}
                    }
                },
                .attempt => {
                    if (dxgi_core.bringupProbingMarker(&marker_buf, app_metadata.version)) |m|
                        window_state.recordD3dBringup(allocator, m)
                    else |_| {}
                },
            }
        }
    }

    // Create the App and run (first window on main thread, spawned windows on separate threads)
    var app = try App.init(allocator, cfg);
    defer ai_chat.deinitAccessRules();
    defer ai_chat.deinitMcpTools(allocator);
    defer app.deinit();
    ai_chat.loadAccessRules(allocator);
    // Build the MCP tool catalog from <configDir>/mcp.json + the disk catalog
    // cache. No MCP server is spawned at startup — discovery happens in the
    // panel "Test" probe or on first mcp_activate (see mcp_catalog.zig).
    ai_chat.reloadMcpTools(allocator);

    // App now lives at a stable address; start app-owned background services
    // before opening the first window.
    app.startPortForwarding(&cfg);

    // Start the WeChat direct bridge (no-op unless weixin-direct-enabled is set).
    app.startWeixin(&cfg);

    // Start the Feishu long-connection channel (no-op unless feishu-enabled is set).
    app.startFeishu(&cfg);

    // Start the local agent terminal control API (no-op unless agent-control-enabled).
    app.startAgentControl(&cfg);

    // Let paired devices control this instance through the relay (answers
    // nothing unless agent-control-remote is read or write).
    app.startAgentControlRemote(&cfg);

    // Start the LAN screen stream for the phone app (no-op unless lan-stream-enabled).
    app.startLanStream(&cfg);

    try app.run();
    // Quitting with an update staged installs it: the next launch runs it.
    app.installStagedUpdateOnExit();

    std.debug.print("WispTerm exiting...\n", .{});
}
