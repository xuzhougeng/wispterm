//! App — coordinates multiple terminal windows.
//!
//! Owns shared configuration and manages the lifecycle of AppWindow instances.
//! Each window runs on its own thread with an independent native message pump,
//! OpenGL context, fonts, and terminal state.

const app_io = @import("runtime.zig");
const std = @import("std");
const builtin = @import("builtin");
const Config = @import("config.zig");
const AppWindow = @import("AppWindow.zig");
const ai_chat = @import("assistant/conversation/session.zig");
const app_metadata = @import("app_metadata.zig");
const keybind = @import("keybind.zig");
const memory_digest_scheduler = @import("memory_digest/scheduler.zig");
const console_host_policy = @import("platform/console_host_policy.zig");
const platform_com = @import("platform/com.zig");
const platform_device_name = @import("platform/device_name.zig");
const platform_display = @import("platform/display.zig");
const font_backend = @import("platform/font_backend.zig");
const platform_pty_command = @import("platform/pty_command.zig");
const platform_shell_env = @import("platform/shell_env.zig");
const platform_notifications = @import("platform/notifications.zig");
const platform_thread_control = @import("platform/thread_control.zig");
const window_backend = @import("platform/window_backend.zig");
const remote = @import("remote_client.zig");
const RemoteHub = @import("remote_hub.zig");
const sync_service = @import("sync/service.zig");
const weixin = @import("weixin/controller.zig");
const weixin_types = @import("weixin/types.zig");
const feishu = @import("feishu/controller.zig");
const feishu_types = @import("feishu/types.zig");
const feishu_binding = @import("feishu/binding.zig");
const ctl_server = @import("ctl/server.zig");
const ctl_discovery = @import("ctl/discovery.zig");
const ctl_remote_host = @import("ctl/remote_host.zig");
const ctl_remote_link = @import("ctl/remote_link.zig");
const ctl_remote_wire = @import("ctl/remote_wire.zig");
const ctl_pair_ui = @import("ctl/pair_ui.zig");
const ctl_control_indicator = @import("ctl/control_indicator.zig");
const i18n = @import("i18n.zig");
const lan_stream = @import("lan_stream.zig");
const port_forward_manager_mod = @import("port_forward/manager.zig");
const platform_dirs = @import("platform/dirs.zig");
const platform_open_url = @import("platform/open_url.zig");
const update_check = @import("update_check.zig");
const update_install = @import("update_install.zig");
const update_apply = @import("platform/update_apply.zig");
const update_inplace_mod = @import("update_inplace.zig");
const whats_new_gate = @import("whats_new_gate.zig");
const platform_window_state = @import("platform/window_state.zig");

const App = @This();

// ============================================================================
// Fields
// ============================================================================

allocator: std.mem.Allocator,

// Resolved platform shell command.
shell_cmd_buf: platform_pty_command.CommandLineBuffer,
shell_cmd_len: usize,

// Config values (read-only after init)
scrollback_limit: u32,
font_family: []const u8,
font_family_cjk: ?[]const u8,
font_family_fallback: ?[]const u8,
font_weight: font_backend.FontWeight,
font_size: u32,
cursor_style: Config.CursorStyle,
cursor_blink: bool,
theme: Config.Theme,
shader_path: ?[]const u8,

// Terminal dimensions from config
initial_cols: u16,
initial_rows: u16,
/// True when window-width/window-height were explicitly set in config (>0).
/// When set, the configured cell grid wins over a remembered window size.
window_size_from_config: bool,

// Window state options
maximize: bool,
fullscreen: bool,
title: ?[]const u8,
quake_mode: bool,
keybinds: keybind.Set,

// Debug flags
debug_fps: bool,
debug_draw_calls: bool,
debug_memory: bool,

// Split config
unfocused_split_opacity: f32,
split_divider_color: ?Config.Color,
focus_follows_mouse: bool,
copy_on_select: bool,
right_click_action: Config.RightClickAction,
url_open_mode: Config.UrlOpenMode,
ssh_legacy_algorithms: bool,
ssh_advertise_terminal_capabilities: bool,
weixin_notify_forward: bool,
desktop_notifications: bool,
confirm_close_running_program: bool,
agent_screen_detection: bool,

// Background image
background_image: ?[]const u8,
background_opacity: f32,
background_image_mode: Config.BackgroundImageMode,

// Remote access config
remote_enabled: bool,
remote_server_url: ?[]const u8,
remote_server_fingerprint: ?[]const u8,
remote_device_name: ?[]const u8,
remote_session_key: ?[]const u8,
/// Message producer shared by every remote transport (relay client, LAN
/// message channel). Null when neither remote-enabled nor lan-stream-enabled.
remote_hub: ?*RemoteHub.Hub,
remote_client: ?*remote.Client,

// WeChat direct (embedded ilink). Independent from the remote relay client.
weixin_controller: ?*weixin.Controller,

// Feishu long-connection channel. Created by startFeishu().
feishu_controller: ?*feishu.Controller = null,

// Local agent terminal control API (wisptermctl). Created by startAgentControl().
agent_control_server: ?*ctl_server.Server = null,

// Links to the paired devices this instance controls (wisptermctl --remote):
// the control server forwards to them. Created with the server; the dialer
// is what their relay connections share and must stay where it is.
agent_control_links: ?*ctl_remote_link.Manager = null,
agent_control_dialer: ctl_remote_wire.Dialer = .{},

// Device control through the relay (wisptermctl --remote on a paired device).
// Created by startAgentControlRemote() whenever the relay client runs, with
// the mode `agent-control-remote` asks for; a config reload changes the mode.
agent_control_remote_host: ?*ctl_remote_host.Host = null,
/// The relay address the remote host was started on, for pairing strings.
/// Written once, before any window runs; freed at exit.
agent_control_relay_url: ?[]u8 = null,
/// The relay key to put into pairing codes, from the same config.
agent_control_relay_key: ?[]u8 = null,

// LAN screen stream for the phone app. Created by startLanStream().
lan_stream_server: ?*lan_stream.Server = null,

port_forward_manager: port_forward_manager_mod.Manager,

// AI agent config
ai_agent_enabled: bool,
ai_agent_permission: ai_chat.AgentPermission,
ai_agent_command_timeout_ms: u32,
ai_agent_output_limit: u32,
ai_agent_working_dir: []const u8,
ai_subagent_profile: []const u8,
jina_api_key: []const u8,
ai_agent_usage_check: bool,
ai_agent_install_check: bool,
ai_memory_enabled: bool,
ai_distill_suggest: bool,
console_host_preference: console_host_policy.Preference,

// Session persistence
restore_tabs_on_startup: bool,

// Update check state
auto_update_check: bool,
/// `auto-update = download`: stage a found release in the background.
auto_update_download: bool,
/// Background download + in-place swap for signed Windows portable installs.
update_inplace: update_inplace_mod.Controller,
whats_new_on_update: bool,
copilot_hint: bool,
window_show_toolbar: Config.WindowShowToolbar,
file_explorer_position: Config.FileExplorerPosition,
update_mutex: app_io.Mutex,
update_result: update_check.CheckResult,
update_latest_version_buf: [32]u8,
update_release_url_buf: [256]u8,
update_asset_name_buf: [update_check.asset_name_buffer_len]u8,
update_asset_download_url_buf: [update_check.asset_download_url_buffer_len]u8,
update_asset_digest_buf: [update_check.asset_digest_buffer_len]u8,
available_update: update_check.CheckResult,
available_update_package: update_check.ReleasePackage,
available_latest_version_buf: [32]u8,
available_release_url_buf: [256]u8,
available_asset_name_buf: [update_check.asset_name_buffer_len]u8,
available_asset_download_url_buf: [update_check.asset_download_url_buffer_len]u8,
available_asset_digest_buf: [update_check.asset_digest_buffer_len]u8,
pending_download_update: update_check.CheckResult,
pending_download_package: update_check.ReleasePackage,
download_latest_version_buf: [32]u8,
download_release_url_buf: [256]u8,
download_asset_name_buf: [update_check.asset_name_buffer_len]u8,
download_asset_download_url_buf: [update_check.asset_download_url_buffer_len]u8,
download_asset_digest_buf: [update_check.asset_digest_buffer_len]u8,
update_thread: ?std.Thread,
update_check_in_flight: bool,
download_thread: ?std.Thread,
download_in_flight: bool,
download_worker_running: bool,
download_completed: bool,
startup_update_check_started: bool,

// Window management
windows: std.ArrayListUnmanaged(*AppWindow),
mutex: app_io.Mutex,
window_threads: std.ArrayListUnmanaged(std.Thread),
/// Spawned window threads that have not yet returned from `windowThreadMain`.
/// Counted independently of `window_threads` so a failed `append` that detaches
/// the handle still waits for the worker to finish teardown.
live_window_threads: std.atomic.Value(usize) = .init(0),

// Position for next spawned window (cascading)
next_window_x: ?i32 = null,
next_window_y: ?i32 = null,

// CWD for next spawned window (working directory inheritance)
next_window_cwd: platform_pty_command.CwdBuffer = undefined,
next_window_cwd_len: usize = 0,

// Recipe file path for next spawned window (named-workspace restore). When
// set, the new window restores this recipe instead of opening a default tab.
next_window_recipe_path: [std.Io.Dir.max_path_bytes]u8 = undefined,
next_window_recipe_path_len: usize = 0,

// ============================================================================
// Initialization
// ============================================================================

fn dupeStr(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    return allocator.dupe(u8, s);
}

fn dupeOptStr(allocator: std.mem.Allocator, s: ?[]const u8) !?[]const u8 {
    return if (s) |v| try allocator.dupe(u8, v) else null;
}

fn freeOptStr(allocator: std.mem.Allocator, s: ?[]const u8) void {
    if (s) |v| allocator.free(v);
}

pub fn resolveShellCommandLine(out_buf: *platform_pty_command.CommandLineBuffer, cmd: []const u8) usize {
    const len = platform_pty_command.resolveShellCommandLine(out_buf, cmd);
    // shell=wsl (or any custom command that resolves to wsl.exe) is only honored
    // when a WSL distro is actually installed. Otherwise fall back to a
    // guaranteed local shell so the default tab does not spawn a broken wsl.exe
    // pane that splits would then propagate.
    if (platform_pty_command.shellFallBackDecision(
        platform_pty_command.launchKindForCommand(out_buf[0..len :0]),
        platform_pty_command.wslAvailable(),
    )) {
        return platform_pty_command.resolveShellCommandLine(out_buf, platform_pty_command.guaranteedLocalShellCommand());
    }
    return len;
}

/// Initialize the App with configuration.
pub fn init(allocator: std.mem.Allocator, cfg: Config) !App {
    const font_family = try dupeStr(allocator, cfg.@"font-family");
    errdefer allocator.free(font_family);
    const font_family_cjk = try dupeOptStr(allocator, cfg.@"font-family-cjk");
    errdefer freeOptStr(allocator, font_family_cjk);
    const font_family_fallback = try dupeOptStr(allocator, cfg.@"font-family-fallback");
    errdefer freeOptStr(allocator, font_family_fallback);
    const shader_path = try dupeOptStr(allocator, cfg.@"custom-shader");
    errdefer freeOptStr(allocator, shader_path);
    const title = try dupeOptStr(allocator, cfg.title);
    errdefer freeOptStr(allocator, title);
    const remote_server_url = try dupeOptStr(allocator, cfg.@"remote-server-url");
    errdefer freeOptStr(allocator, remote_server_url);
    const remote_server_fingerprint = try dupeOptStr(allocator, cfg.@"remote-server-fingerprint");
    errdefer freeOptStr(allocator, remote_server_fingerprint);
    const remote_device_name = try dupeOptStr(allocator, cfg.@"remote-device-name");
    errdefer freeOptStr(allocator, remote_device_name);
    const remote_session_key = try dupeOptStr(allocator, cfg.@"remote-session-key");
    errdefer freeOptStr(allocator, remote_session_key);
    const remote_hub_ptr = startRemoteHub(allocator, cfg.@"remote-enabled" or cfg.@"lan-stream-enabled");
    errdefer if (remote_hub_ptr) |hub| hub.destroy();
    const remote_client_ptr = startRemoteClient(allocator, remote_hub_ptr, cfg.@"remote-enabled", remote_server_url, remote_device_name, remote_session_key, cfg.@"remote-relay-key");
    errdefer if (remote_client_ptr) |client| client.destroy();
    const background_image = try dupeOptStr(allocator, cfg.@"background-image");
    errdefer freeOptStr(allocator, background_image);
    const ai_agent_working_dir = try dupeStr(allocator, cfg.@"ai-agent-working-dir");
    errdefer allocator.free(ai_agent_working_dir);
    const ai_subagent_profile = try dupeStr(allocator, cfg.@"ai-subagent-profile");
    errdefer allocator.free(ai_subagent_profile);
    const jina_api_key = try dupeStr(allocator, cfg.@"jina-api-key");
    errdefer allocator.free(jina_api_key);

    var initial_cwd_buf: platform_pty_command.CwdBuffer = undefined;
    var initial_cwd_len: usize = 0;
    if (cfg.@"working-directory") |dir| {
        if (dir.len > 0) {
            const owned_cwd = try platform_pty_command.allocCwdFromUtf8(allocator, dir);
            defer platform_pty_command.freeCwd(allocator, owned_cwd);
            initial_cwd_len = @min(owned_cwd.len, initial_cwd_buf.len - 1);
            @memcpy(initial_cwd_buf[0..initial_cwd_len], owned_cwd[0..initial_cwd_len]);
            initial_cwd_buf[initial_cwd_len] = 0;
        }
    }

    // Ghostty `env` config: shared by every PTY the platform backends spawn.
    platform_shell_env.set(allocator, &cfg.env) catch |err| {
        std.log.warn("failed to apply env config: {}", .{err});
    };

    var app = App{
        .allocator = allocator,
        .shell_cmd_buf = undefined,
        .shell_cmd_len = 0,
        .scrollback_limit = cfg.@"scrollback-limit",
        .font_family = font_family,
        .font_family_cjk = font_family_cjk,
        .font_family_fallback = font_family_fallback,
        .font_weight = font_backend.fontWeightFromValue(cfg.@"font-style".value()),
        .font_size = cfg.@"font-size",
        .cursor_style = cfg.@"cursor-style",
        .cursor_blink = cfg.@"cursor-style-blink",
        .theme = cfg.resolved_theme,
        .shader_path = shader_path,
        .initial_cols = if (cfg.@"window-width" > 0) cfg.@"window-width" else 80,
        .initial_rows = if (cfg.@"window-height" > 0) cfg.@"window-height" else 24,
        .window_size_from_config = cfg.@"window-width" > 0 or cfg.@"window-height" > 0,
        .maximize = cfg.maximize,
        .fullscreen = cfg.fullscreen,
        .title = title,
        .quake_mode = cfg.@"quake-mode",
        .keybinds = cfg.keybinds,
        .debug_fps = cfg.@"wispterm-debug-fps",
        .debug_draw_calls = cfg.@"wispterm-debug-draw-calls",
        .debug_memory = cfg.@"wispterm-debug-memory",
        .unfocused_split_opacity = cfg.@"unfocused-split-opacity",
        .split_divider_color = cfg.@"split-divider-color",
        .focus_follows_mouse = cfg.@"focus-follows-mouse",
        .copy_on_select = cfg.@"copy-on-select",
        .right_click_action = cfg.@"right-click-action",
        .url_open_mode = cfg.@"url-open-mode",
        .ssh_legacy_algorithms = cfg.@"ssh-legacy-algorithms",
        .ssh_advertise_terminal_capabilities = cfg.@"ssh-advertise-terminal-capabilities",
        .weixin_notify_forward = cfg.@"weixin-notify-forward",
        .desktop_notifications = cfg.@"desktop-notifications",
        .confirm_close_running_program = cfg.@"confirm-close-running-program",
        .agent_screen_detection = cfg.@"agent-screen-detection",
        .background_image = background_image,
        .background_opacity = cfg.@"background-opacity",
        .background_image_mode = cfg.@"background-image-mode",
        .remote_enabled = cfg.@"remote-enabled",
        .remote_server_url = remote_server_url,
        .remote_server_fingerprint = remote_server_fingerprint,
        .remote_device_name = remote_device_name,
        .remote_session_key = remote_session_key,
        .remote_hub = remote_hub_ptr,
        .remote_client = remote_client_ptr,
        // Created later by startWeixin(), once App lives at a stable address.
        .weixin_controller = null,
        // Created later by startAgentControl().
        .agent_control_server = null,
        .port_forward_manager = port_forward_manager_mod.Manager.init(allocator),
        .ai_agent_enabled = cfg.@"ai-agent-enabled",
        .ai_agent_permission = cfg.@"ai-agent-permission",
        .ai_agent_command_timeout_ms = cfg.@"ai-agent-command-timeout-ms",
        .ai_agent_output_limit = cfg.@"ai-agent-output-limit",
        .ai_agent_working_dir = ai_agent_working_dir,
        .ai_subagent_profile = ai_subagent_profile,
        .jina_api_key = jina_api_key,
        .ai_agent_usage_check = cfg.@"ai-agent-usage-check",
        .ai_agent_install_check = cfg.@"ai-agent-install-check",
        .ai_memory_enabled = cfg.@"ai-memory-enabled",
        .ai_distill_suggest = cfg.@"ai-distill-suggest",
        .console_host_preference = cfg.@"windows-conpty",
        .restore_tabs_on_startup = cfg.@"restore-tabs-on-startup",
        .auto_update_check = autoUpdateChecks(&cfg),
        .auto_update_download = cfg.@"auto-update" == .download,
        .update_inplace = update_inplace_mod.Controller.init(allocator, window_backend.postWakeup),
        .whats_new_on_update = cfg.@"whats-new-on-update",
        .copilot_hint = cfg.@"copilot-hint",
        .window_show_toolbar = cfg.@"window-show-toolbar",
        .file_explorer_position = cfg.@"file-explorer-position",
        .update_mutex = .{},
        .update_result = .{ .state = .idle },
        .update_latest_version_buf = undefined,
        .update_release_url_buf = undefined,
        .update_asset_name_buf = undefined,
        .update_asset_download_url_buf = undefined,
        .update_asset_digest_buf = undefined,
        .available_update = .{ .state = .idle },
        .available_update_package = update_install.defaultPackage(),
        .available_latest_version_buf = undefined,
        .available_release_url_buf = undefined,
        .available_asset_name_buf = undefined,
        .available_asset_download_url_buf = undefined,
        .available_asset_digest_buf = undefined,
        .pending_download_update = .{ .state = .idle },
        .pending_download_package = update_install.defaultPackage(),
        .download_latest_version_buf = undefined,
        .download_release_url_buf = undefined,
        .download_asset_name_buf = undefined,
        .download_asset_download_url_buf = undefined,
        .download_asset_digest_buf = undefined,
        .update_thread = null,
        .update_check_in_flight = false,
        .download_thread = null,
        .download_in_flight = false,
        .download_worker_running = false,
        .download_completed = false,
        .startup_update_check_started = false,
        .next_window_cwd = initial_cwd_buf,
        .next_window_cwd_len = initial_cwd_len,
        .windows = .empty,
        .mutex = .{},
        .window_threads = .empty,
    };

    app.shell_cmd_len = resolveShellCommandLine(&app.shell_cmd_buf, cfg.shell);
    std.debug.print("Shell command resolved: '{s}'\n", .{cfg.shell});
    if (app.remote_client) |client| {
        std.debug.print("Remote session key: {s}\n", .{client.sessionKey()});
    }

    return app;
}

fn startRemoteHub(allocator: std.mem.Allocator, enabled: bool) ?*RemoteHub.Hub {
    if (!enabled) return null;
    return RemoteHub.Hub.create(allocator) catch |err| {
        std.debug.print("Remote hub disabled: {}\n", .{err});
        return null;
    };
}

fn startRemoteClient(
    allocator: std.mem.Allocator,
    hub: ?*RemoteHub.Hub,
    enabled: bool,
    server_url: ?[]const u8,
    device_name: ?[]const u8,
    session_key: ?[]const u8,
    relay_key: ?[]const u8,
) ?*remote.Client {
    if (!enabled) return null;
    const hub_ptr = hub orelse return null;
    const raw_url = server_url orelse return null;
    const url = std.mem.trim(u8, raw_url, " \t\r\n");
    if (url.len == 0) return null;

    return remote.Client.create(allocator, hub_ptr, .{
        .server_url = url,
        .device_name = device_name,
        .session_key = session_key,
        .relay_key = std.mem.trim(u8, relay_key orelse "", " \t\r\n"),
    }) catch |err| {
        std.debug.print("Remote client disabled: {}\n", .{err});
        return null;
    };
}

/// Load app-owned SSH forwarding rules and start enabled auto-start entries.
/// Call after `App.init` returns and the App value is at its final address; the
/// manager contains a mutex and child handles, so it should not be used before
/// the App has settled.
pub fn startPortForwarding(self: *App, cfg: *const Config) void {
    if (platform_dirs.pathInConfigDir(self.allocator, "port_forwards")) |path| {
        defer self.allocator.free(path);
        self.port_forward_manager.setStoragePath(path) catch |err| {
            std.debug.print("Port forwarding storage disabled: {}\n", .{err});
            return;
        };
        if (self.port_forward_manager.load()) |loaded| {
            if (loaded) {
                std.debug.print("Port forwarding rules loaded from {s}\n", .{path});
            }
        } else |err| {
            std.debug.print("Port forwarding rules load failed: {}\n", .{err});
        }
        self.port_forward_manager.startAuto(cfg.@"ssh-legacy-algorithms");
    } else |err| {
        std.debug.print("Port forwarding storage unavailable: {}\n", .{err});
    }
}

// WeChat direct (embedded ilink). App owns the controller's lifecycle; the
// Control vtable lives in AppWindow (it needs UI-thread tab/overlay state,
// marshalled from the poller thread). See AppWindow.chatopsControl.
//
// Cross-compiles to the Windows exe; not yet run (no Windows runtime / live
// WeChat here). /term-/keys terminal delegation and the AI transcript (for
// reply-progress streaming) remain stubbed in AppWindow — see its TODOs.

/// Creates and starts the WeChat direct controller when enabled. Call once,
/// after App is at its final address (see main.zig).
pub fn startWeixin(self: *App, cfg: *const Config) void {
    if (!cfg.@"weixin-direct-enabled") return;
    const state_path = platform_dirs.pathInConfigDir(self.allocator, "weixin.json") catch return;
    defer self.allocator.free(state_path);

    const settings = weixin_types.Settings{
        .enabled = true,
        .reply_timeout_ms = std.math.clamp(cfg.@"weixin-reply-timeout-ms", 5000, 180000),
        .allowed_user = cfg.@"weixin-allowed-user" orelse "",
    };
    const controller = weixin.Controller.create(self.allocator, state_path, AppWindow.chatopsControl(), settings) catch |err| {
        std.debug.print("weixin-direct disabled: {}\n", .{err});
        return;
    };
    controller.start() catch {};
    self.weixin_controller = controller;
}

/// Creates and starts the Feishu long-connection controller when enabled.
/// Credentials come from config keys; falls back to env FEISHU_APP_ID /
/// FEISHU_APP_SECRET when a config key is absent or empty. Call once, after
/// App is at its final address (see main.zig).
pub fn startFeishu(self: *App, cfg: *const Config) void {
    if (!cfg.@"feishu-enabled") return;

    const configured_app_id = cfg.@"feishu-app-id" orelse "";
    const env_app_id: ?[]u8 = if (configured_app_id.len == 0)
        app_io.environ().getAlloc(self.allocator, "FEISHU_APP_ID") catch null
    else
        null;
    defer if (env_app_id) |v| self.allocator.free(v);
    const app_id: []const u8 = if (configured_app_id.len != 0) configured_app_id else env_app_id orelse "";

    const configured_app_secret = cfg.@"feishu-app-secret" orelse "";
    const env_app_secret: ?[]u8 = if (configured_app_secret.len == 0)
        app_io.environ().getAlloc(self.allocator, "FEISHU_APP_SECRET") catch null
    else
        null;
    defer if (env_app_secret) |v| self.allocator.free(v);
    const app_secret: []const u8 = if (configured_app_secret.len != 0) configured_app_secret else env_app_secret orelse "";

    if (app_id.len == 0 or app_secret.len == 0) {
        std.log.warn("feishu-enabled but credentials missing; skipping feishu startup", .{});
        return;
    }

    // Select the API region (China feishu.cn vs international larksuite.com) before
    // any network call. Process-wide singleton — see feishu_types.apiBase().
    feishu_types.setRegion(cfg.@"feishu-international");

    const creds = feishu_types.Credentials{ .app_id = app_id, .app_secret = app_secret };
    const binding_cfg = feishu_binding.Config{
        .allowed_user = cfg.@"feishu-allowed-user" orelse "",
    };
    const controller = feishu.Controller.create(self.allocator, creds, binding_cfg, AppWindow.chatopsControl()) catch |err| {
        std.debug.print("feishu disabled: {}\n", .{err});
        return;
    };
    controller.start() catch {};
    self.feishu_controller = controller;
}

/// Starts the local agent terminal control API (wisptermctl) when enabled.
/// Binds 127.0.0.1, generates a random token, and writes the discovery file
/// (port + token, 0600) so the client can auto-connect. Call once, after App is
/// at its final address (see main.zig). No-op unless agent-control-enabled.
pub fn startAgentControl(self: *App, cfg: *const Config) void {
    if (!cfg.@"agent-control-enabled") return;

    var token_bytes: [16]u8 = undefined;
    app_io.io().random(&token_bytes);
    const token_hex = std.fmt.bytesToHex(token_bytes, .lower); // [32]u8

    const server = ctl_server.Server.create(self.allocator, AppWindow.agentControl(), &token_hex, cfg.@"agent-control-port") catch |err| {
        std.debug.print("agent-control disabled: {}\n", .{err});
        return;
    };
    ctl_discovery.write(self.allocator, .{ .port = server.port, .token = server.token }) catch |err| {
        std.debug.print("agent-control discovery file write failed: {}\n", .{err});
        server.destroy();
        return;
    };
    // Before the listener starts: the server reads its forwarder unlocked.
    const links = self.createAgentControlLinks(cfg);
    if (links) |manager| server.forwarder = manager.forwarder();
    server.start() catch |err| {
        std.debug.print("agent-control listener failed to start: {}\n", .{err});
        ctl_discovery.remove(self.allocator);
        server.destroy();
        if (links) |manager| manager.destroy();
        return;
    };
    self.agent_control_server = server;
    self.agent_control_links = links;
    AppWindow.enableAgentControl();
    std.debug.print("agent-control listening on 127.0.0.1:{d}\n", .{server.port});
}

/// The controller side of device control: what `wisptermctl --remote <device>`
/// is forwarded through. Nothing is dialled until a request names a device, so
/// this costs an idle thread when no device is paired. Null (and `--remote`
/// answers "not available") if it cannot be set up.
fn createAgentControlLinks(self: *App, cfg: *const Config) ?*ctl_remote_link.Manager {
    var name_buf: platform_device_name.Buffer = undefined;
    self.agent_control_dialer = ctl_remote_wire.Dialer.init(self.localDeviceName(cfg, &name_buf));
    const manager = ctl_remote_link.Manager.create(self.allocator, .{
        .wires = self.agent_control_dialer.factory(),
    }) catch |err| {
        std.debug.print("agent-control: remote devices unavailable: {}\n", .{err});
        return null;
    };
    manager.start() catch |err| {
        std.debug.print("agent-control: remote devices unavailable: {}\n", .{err});
        manager.destroy();
        return null;
    };
    return manager;
}

/// Starts the device-control host: paired devices reach this WispTerm's
/// terminals through the relay (`agent-control-remote`). Call once, after App
/// is at its final address and after startAgentControl (see main.zig).
///
/// The host is created whenever the relay client runs, even with the setting
/// off, so that changing `agent-control-remote` applies on a config reload;
/// while it is off the host answers nothing. `remote-enabled` itself still
/// takes a restart, as it does for the relay client.
pub fn startAgentControlRemote(self: *App, cfg: *const Config) void {
    const hub = self.remote_hub orelse return;
    if (self.remote_client == null) return;

    const mode = self.agentControlRemoteMode(cfg);
    var name_buf: platform_device_name.Buffer = undefined;
    const host = ctl_remote_host.Host.create(self.allocator, hub, AppWindow.agentControl(), .{
        .device_name = self.localDeviceName(cfg, &name_buf),
        .mode = mode,
        // The title bar shows who is in control; each window redraws when it
        // sees `agentControlChangeCount` move, so the worker only wakes them.
        .on_change = .{ .notify_fn = wakeWindows },
    }) catch |err| {
        std.debug.print("agent-control-remote disabled: {}\n", .{err});
        return;
    };
    self.agent_control_remote_host = host;
    if (cfg.@"remote-server-url") |url| {
        self.agent_control_relay_url = self.allocator.dupe(u8, std.mem.trim(u8, url, " \t\r\n")) catch null;
    }
    if (cfg.@"remote-relay-key") |key| {
        self.agent_control_relay_key = self.allocator.dupe(u8, std.mem.trim(u8, key, " \t\r\n")) catch null;
    }
    if (mode != .off) {
        // The Control answers from snapshots the UI publishes only once agent
        // control is enabled; the loopback server need not be running.
        AppWindow.enableAgentControl();
        std.debug.print("agent-control-remote: accepting paired devices ({s})\n", .{@tagName(mode)});
    }
}

fn wakeWindows(_: ?*anyopaque) void {
    window_backend.postWakeup();
}

/// Where this instance stands as a device to be controlled, for the pairing
/// form: the relay address, session key and name a pairing string must carry,
/// or why there is none. What it returns stays valid while the app runs.
pub fn agentControlHere(self: *const App) ctl_pair_ui.Here {
    const host = self.agent_control_remote_host orelse return .{ .block = .remote_off };
    const client = self.remote_client orelse return .{ .block = .remote_off };
    const url = self.agent_control_relay_url orelse return .{ .block = .remote_off };
    return .{
        .block = if (client.hasFixedSessionKey()) null else .no_fixed_key,
        .local = .{ .server_url = url, .session_key = client.sessionKey(), .relay_key = self.agent_control_relay_key orelse "", .device_name = host.deviceName() },
        .mode = host.currentMode().access(),
    };
}

/// The pairing file changed: a device that was removed, or paired again,
/// loses the session it has open.
pub fn agentControlPairingsChanged(self: *App) void {
    if (self.agent_control_remote_host) |host| host.pairingsChanged();
}

/// The devices controlling this instance right now.
pub fn agentControlControllers(self: *App, out: *[ctl_remote_host.max_sessions]ctl_remote_host.ControllerInfo) usize {
    const host = self.agent_control_remote_host orelse return 0;
    return host.controllers(out);
}

/// The title bar's "Controlled by <device>", or "" when nobody is in control.
pub fn agentControlLabel(self: *App, buf: []u8) []const u8 {
    var infos: [ctl_remote_host.max_sessions]ctl_remote_host.ControllerInfo = undefined;
    const count = self.agentControlControllers(&infos);
    return ctl_control_indicator.label(buf, infos[0..count], switch (i18n.lang()) {
        .en => .en,
        .zh_CN => .zh_CN,
    });
}

/// Moves whenever `agentControlControllers` would answer differently.
pub fn agentControlChangeCount(self: *const App) u64 {
    const host = self.agent_control_remote_host orelse return 0;
    return host.changeCount();
}

/// What `agent-control-remote` amounts to right now. A controller finds this
/// device by its session key, so without a fixed one the setting cannot work
/// and is treated as off.
fn agentControlRemoteMode(self: *const App, cfg: *const Config) ctl_remote_host.Mode {
    const requested: ctl_remote_host.Mode = switch (cfg.@"agent-control-remote") {
        .off => return .off,
        .read => .read,
        .write => .write,
    };
    const client = self.remote_client orelse return .off;
    if (!client.hasFixedSessionKey()) {
        std.debug.print("agent-control-remote ignored: remote-session-key must be set (restart after setting it)\n", .{});
        return .off;
    }
    return requested;
}

/// The name a controller sees for this device: `remote-device-name`, else the
/// machine's host name.
fn localDeviceName(self: *const App, cfg: *const Config, buf: *platform_device_name.Buffer) []const u8 {
    return platform_device_name.local(self.allocator, cfg.@"remote-device-name", buf);
}

/// Starts the LAN screen stream (Bonjour `_wispterm._tcp`) when enabled. The
/// phone authenticates with remote-session-key, so that must be set too.
pub fn startLanStream(self: *App, cfg: *const Config) void {
    if (!cfg.@"lan-stream-enabled") return;
    const key = std.mem.trim(u8, cfg.@"remote-session-key" orelse "", " \t\r\n");
    if (key.len == 0) {
        std.debug.print("lan-stream disabled: remote-session-key is not set\n", .{});
        return;
    }
    if (comptime !lan_stream.supported) {
        std.debug.print("lan-stream disabled: not supported on this platform yet\n", .{});
        return;
    }
    var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const name = cfg.@"remote-device-name" orelse (std.posix.gethostname(&host_buf) catch "WispTerm");
    // Phones pair with the same key whichever way they come in: when the relay
    // client reserved a suffixed key (`_1`, …) for this instance, use that.
    const effective_key = if (self.remote_client) |client| client.sessionKey() else key;
    const server = lan_stream.Server.create(self.allocator, .{
        .name = name,
        .key = effective_key,
        .hub = self.remote_hub,
        .source = switch (cfg.@"lan-stream-source") {
            .window => .window,
            .display => .display,
        },
        .display_index = cfg.@"lan-stream-display",
        .fps = cfg.@"lan-stream-fps",
    }) catch |err| {
        std.debug.print("lan-stream disabled: {}\n", .{err});
        return;
    };
    server.start() catch |err| {
        std.debug.print("lan-stream listener failed to start: {}\n", .{err});
        server.destroy();
        return;
    };
    self.lan_stream_server = server;
    std.debug.print("lan-stream \"{s}\" listening on port {d} (caps={s}, source={s}, fps={d})\n", .{ name, server.port, server.capabilities(), @tagName(server.source), cfg.@"lan-stream-fps" });
}

/// Get the shell command as a native null-terminated command line.
pub fn getShellCmd(self: *const App) platform_pty_command.CommandLine {
    return self.shell_cmd_buf[0..self.shell_cmd_len :0];
}

/// Take the initial CWD for a new window (copies into provided buffer, clears source).
/// Returns the length of the CWD, or 0 if no CWD was set.
pub fn takeInitialCwd(self: *App, out_buf: *platform_pty_command.CwdBuffer) usize {
    self.mutex.lock();
    defer self.mutex.unlock();

    if (self.next_window_cwd_len == 0) return 0;

    const len = self.next_window_cwd_len;
    @memcpy(out_buf[0..len], self.next_window_cwd[0..len]);
    out_buf[len] = 0;
    self.next_window_cwd_len = 0;
    return len;
}

/// Take the recipe path staged for the next spawned window (copies into the
/// provided buffer, clears source). Returns the path length, or 0 when no
/// recipe was staged.
pub fn takeInitialRecipePath(self: *App, out_buf: *[std.Io.Dir.max_path_bytes]u8) usize {
    self.mutex.lock();
    defer self.mutex.unlock();

    if (self.next_window_recipe_path_len == 0) return 0;

    const len = self.next_window_recipe_path_len;
    @memcpy(out_buf[0..len], self.next_window_recipe_path[0..len]);
    self.next_window_recipe_path_len = 0;
    return len;
}

/// Replace an owned string field with a new dupe. Frees the old value.
fn replaceStr(self: *App, old: *[]const u8, new: []const u8) void {
    const duped = self.allocator.dupe(u8, new) catch return;
    self.allocator.free(old.*);
    old.* = duped;
}

fn replaceOptStr(self: *App, old: *?[]const u8, new: ?[]const u8) void {
    const duped = if (new) |v| (self.allocator.dupe(u8, v) catch return) else null;
    freeOptStr(self.allocator, old.*);
    old.* = duped;
}

/// Update cached config values from a reloaded config.
/// Called by windows when they detect a config change via hot-reload.
pub fn updateConfig(self: *App, cfg: *const Config) void {
    self.mutex.lock();
    defer self.mutex.unlock();

    self.scrollback_limit = cfg.@"scrollback-limit";
    platform_shell_env.set(self.allocator, &cfg.env) catch |err| {
        std.log.warn("failed to apply env config: {}", .{err});
    };
    self.replaceStr(&self.font_family, cfg.@"font-family");
    self.replaceOptStr(&self.font_family_cjk, cfg.@"font-family-cjk");
    self.replaceOptStr(&self.font_family_fallback, cfg.@"font-family-fallback");
    self.font_weight = font_backend.fontWeightFromValue(cfg.@"font-style".value());
    self.font_size = cfg.@"font-size";
    self.cursor_style = cfg.@"cursor-style";
    self.cursor_blink = cfg.@"cursor-style-blink";
    self.theme = cfg.resolved_theme;
    self.replaceOptStr(&self.shader_path, cfg.@"custom-shader");
    self.initial_cols = if (cfg.@"window-width" > 0) cfg.@"window-width" else 80;
    self.initial_rows = if (cfg.@"window-height" > 0) cfg.@"window-height" else 24;
    self.window_size_from_config = cfg.@"window-width" > 0 or cfg.@"window-height" > 0;
    self.debug_fps = cfg.@"wispterm-debug-fps";
    self.debug_draw_calls = cfg.@"wispterm-debug-draw-calls";
    self.debug_memory = cfg.@"wispterm-debug-memory";
    self.unfocused_split_opacity = cfg.@"unfocused-split-opacity";
    self.split_divider_color = cfg.@"split-divider-color";
    self.focus_follows_mouse = cfg.@"focus-follows-mouse";
    self.copy_on_select = cfg.@"copy-on-select";
    self.right_click_action = cfg.@"right-click-action";
    self.url_open_mode = cfg.@"url-open-mode";
    self.ssh_legacy_algorithms = cfg.@"ssh-legacy-algorithms";
    self.ssh_advertise_terminal_capabilities = cfg.@"ssh-advertise-terminal-capabilities";
    self.weixin_notify_forward = cfg.@"weixin-notify-forward";
    self.desktop_notifications = cfg.@"desktop-notifications";
    self.confirm_close_running_program = cfg.@"confirm-close-running-program";
    self.agent_screen_detection = cfg.@"agent-screen-detection";
    self.replaceOptStr(&self.background_image, cfg.@"background-image");
    self.background_opacity = cfg.@"background-opacity";
    self.background_image_mode = cfg.@"background-image-mode";
    self.remote_enabled = cfg.@"remote-enabled";
    self.replaceOptStr(&self.remote_server_url, cfg.@"remote-server-url");
    self.replaceOptStr(&self.remote_server_fingerprint, cfg.@"remote-server-fingerprint");
    self.replaceOptStr(&self.remote_device_name, cfg.@"remote-device-name");
    self.replaceOptStr(&self.remote_session_key, cfg.@"remote-session-key");
    if (self.agent_control_remote_host) |host| {
        const mode = self.agentControlRemoteMode(cfg);
        if (mode != .off) AppWindow.enableAgentControl();
        host.setMode(mode);
    }
    self.replaceOptStr(&self.title, cfg.title);
    self.quake_mode = cfg.@"quake-mode";
    self.keybinds = cfg.keybinds;
    self.ai_agent_enabled = cfg.@"ai-agent-enabled";
    self.ai_agent_permission = cfg.@"ai-agent-permission";
    self.ai_agent_command_timeout_ms = cfg.@"ai-agent-command-timeout-ms";
    self.ai_agent_output_limit = cfg.@"ai-agent-output-limit";
    self.replaceStr(&self.ai_agent_working_dir, cfg.@"ai-agent-working-dir");
    self.replaceStr(&self.ai_subagent_profile, cfg.@"ai-subagent-profile");
    self.replaceStr(&self.jina_api_key, cfg.@"jina-api-key");
    self.ai_agent_usage_check = cfg.@"ai-agent-usage-check";
    self.ai_agent_install_check = cfg.@"ai-agent-install-check";
    self.ai_memory_enabled = cfg.@"ai-memory-enabled";
    self.ai_distill_suggest = cfg.@"ai-distill-suggest";
    self.console_host_preference = cfg.@"windows-conpty";
    self.restore_tabs_on_startup = cfg.@"restore-tabs-on-startup";
    self.auto_update_check = autoUpdateChecks(cfg);
    self.auto_update_download = cfg.@"auto-update" == .download;
    self.whats_new_on_update = cfg.@"whats-new-on-update";
    self.copilot_hint = cfg.@"copilot-hint";
    self.window_show_toolbar = cfg.@"window-show-toolbar";
    self.file_explorer_position = cfg.@"file-explorer-position";
    self.shell_cmd_len = resolveShellCommandLine(&self.shell_cmd_buf, cfg.shell);
}

// ============================================================================
// Update checks
// ============================================================================

/// Decide whether to auto-show the "What's New" modal on launch, and record the
/// current build as last-seen unconditionally (so the popup shows at most once
/// per upgrade, and toggling the option off never resurfaces a stale popup).
/// Returns true when the caller should open the modal.
pub fn shouldShowWhatsNewOnStartup(self: *App, allocator: std.mem.Allocator) bool {
    const current = app_metadata.version;
    var seen_buf: [32]u8 = undefined;
    const last_seen = platform_window_state.lastSeenVersion(allocator, &seen_buf);
    const notes_present = app_metadata.release_notes.len > 0;
    const show = self.whats_new_on_update and
        whats_new_gate.whatsNewDecision(last_seen, current, notes_present) == .show;
    platform_window_state.recordSeenVersion(allocator, current);
    return show;
}

pub fn maybeStartStartupUpdateCheck(self: *App) void {
    var should_start = false;
    {
        self.update_mutex.lock();
        defer self.update_mutex.unlock();
        if (self.auto_update_check and !self.startup_update_check_started) {
            self.startup_update_check_started = true;
            should_start = true;
        }
    }
    if (should_start) self.startUpdateCheck(false);
}

pub fn requestManualUpdateCheck(self: *App) void {
    self.startUpdateCheck(true);
}

fn startUpdateCheck(self: *App, show_failures: bool) void {
    self.joinFinishedUpdateThread();

    {
        self.update_mutex.lock();
        defer self.update_mutex.unlock();
        if (self.update_check_in_flight or self.download_in_flight or self.download_worker_running) return;
        self.update_check_in_flight = true;
        self.update_result = .{ .state = if (show_failures) .checking else .idle };
    }

    const thread = std.Thread.spawn(.{}, updateCheckThreadMain, .{ self, show_failures }) catch |err| {
        std.debug.print("Update check: failed to spawn thread: {}\n", .{err});
        self.update_mutex.lock();
        defer self.update_mutex.unlock();
        self.update_check_in_flight = false;
        self.update_result = .{ .state = if (show_failures) .failed else .idle };
        return;
    };

    self.update_mutex.lock();
    defer self.update_mutex.unlock();
    self.update_thread = thread;
}

fn updateCheckThreadMain(app: *App, show_failures: bool) void {
    var latest_version_buf: [32]u8 = undefined;
    var release_url_buf: [256]u8 = undefined;
    var asset_name_buf: [update_check.asset_name_buffer_len]u8 = undefined;
    var asset_download_url_buf: [update_check.asset_download_url_buffer_len]u8 = undefined;
    var asset_digest_buf: [update_check.asset_digest_buffer_len]u8 = undefined;
    const package = update_install.currentPackage(app.allocator) catch update_install.defaultPackage();
    var result = update_check.fetchLatestReleaseForPackage(
        app.allocator,
        app_metadata.version,
        package,
        .{
            .latest_version = &latest_version_buf,
            .release_url = &release_url_buf,
            .asset_name = &asset_name_buf,
            .asset_download_url = &asset_download_url_buf,
            .asset_digest = &asset_digest_buf,
        },
    );
    if (!show_failures and result.state != .update_available and result.release_url.len == 0) {
        result = .{ .state = .idle };
    }
    // Keep the release metadata available even while an automatic staging
    // worker is running. If staging fails, the user can retry through
    // "Download Update" instead of losing the asset after the failure toast.
    if (result.state == .update_available) app.rememberAvailableUpdate(result, package);
    // `auto-update = download` on an install that can replace itself: stage
    // it quietly; the titlebar pill appears once it is verified. A manual
    // check still says so.
    if (result.state == .update_available and app.auto_update_download and
        app.update_inplace.startStaging(stageRequest(result)))
    {
        const staged = app.update_inplace.currentPhase() == .ready;
        if (show_failures and staged) app.update_inplace.noteManualCheck();
        app.storeUpdateResult(if (show_failures and !staged) .{
            .state = .downloading,
            .latest_version = result.latest_version,
            .release_url = result.release_url,
        } else .{ .state = .idle }, package);
        return;
    }
    app.storeUpdateResult(result, package);
}

fn stageRequest(result: update_check.CheckResult) update_inplace_mod.StageRequest {
    return .{
        .tag = result.latest_version,
        .asset_name = result.asset_name,
        .asset_url = result.asset_download_url,
        .asset_digest = result.asset_digest,
    };
}

/// `auto-update-check = false` (older spelling) or `auto-update = off`
/// turn the startup check off.
fn autoUpdateChecks(cfg: *const Config) bool {
    return cfg.@"auto-update-check" and cfg.@"auto-update" != .off;
}

fn storeUpdateResult(self: *App, result: update_check.CheckResult, package: update_check.ReleasePackage) void {
    self.update_mutex.lock();
    defer self.update_mutex.unlock();
    if (self.download_in_flight or self.download_worker_running) {
        self.update_check_in_flight = false;
        return;
    }
    const copied = update_check.copyResult(
        result,
        .{
            .latest_version = &self.update_latest_version_buf,
            .release_url = &self.update_release_url_buf,
            .asset_name = &self.update_asset_name_buf,
            .asset_download_url = &self.update_asset_download_url_buf,
            .asset_digest = &self.update_asset_digest_buf,
        },
    );
    self.update_result = copied;
    if (copied.state == .update_available) {
        const available = update_check.copyResult(
            result,
            .{
                .latest_version = &self.available_latest_version_buf,
                .release_url = &self.available_release_url_buf,
                .asset_name = &self.available_asset_name_buf,
                .asset_download_url = &self.available_asset_download_url_buf,
                .asset_digest = &self.available_asset_digest_buf,
            },
        );
        if (available.state == .update_available) {
            self.available_update = available;
            self.available_update_package = package;
        }
    }
    self.update_check_in_flight = false;
}

fn rememberAvailableUpdate(self: *App, result: update_check.CheckResult, package: update_check.ReleasePackage) void {
    self.update_mutex.lock();
    defer self.update_mutex.unlock();
    const copied = update_check.copyResult(
        result,
        .{
            .latest_version = &self.available_latest_version_buf,
            .release_url = &self.available_release_url_buf,
            .asset_name = &self.available_asset_name_buf,
            .asset_download_url = &self.available_asset_download_url_buf,
            .asset_digest = &self.available_asset_digest_buf,
        },
    );
    if (copied.state == .update_available) {
        self.available_update = copied;
        self.available_update_package = package;
    }
}

pub fn consumeUpdateResult(self: *App) update_check.CheckResult {
    self.update_mutex.lock();
    defer self.update_mutex.unlock();

    if (self.update_result.state == .idle or self.update_result.state == .checking) {
        return .{ .state = .idle };
    }

    const result = self.update_result;
    self.update_result = .{ .state = .idle };
    return result;
}

pub fn copyLatestReleaseUrl(self: *App, out: []u8) ?[]const u8 {
    self.update_mutex.lock();
    defer self.update_mutex.unlock();

    const url = if (self.update_result.release_url.len > 0)
        self.update_result.release_url
    else
        update_check.latest_release_page_url;
    return copyBounded(out, url);
}

pub fn hasDownloadableUpdate(self: *App) bool {
    self.update_mutex.lock();
    defer self.update_mutex.unlock();

    return !self.download_in_flight and
        !self.download_worker_running and
        self.available_update.state == .update_available and
        self.available_update.asset_download_url.len > 0;
}

pub fn requestUpdateDownload(self: *App) void {
    self.joinFinishedUpdateThread();
    self.joinFinishedDownloadThread();

    // An install that replaces itself stages the release next to it instead
    // of saving the zip to Downloads; the titlebar pill takes it from there.
    {
        self.update_mutex.lock();
        const available = self.available_update;
        const busy = self.download_in_flight or self.download_worker_running;
        self.update_mutex.unlock();
        if (!busy and available.state == .update_available and
            self.update_inplace.startStaging(stageRequest(available)))
        {
            if (self.update_inplace.currentPhase() == .ready) {
                self.update_inplace.noteManualCheck();
                return;
            }
            self.update_mutex.lock();
            defer self.update_mutex.unlock();
            self.update_result = .{ .state = .downloading, .latest_version = available.latest_version };
            return;
        }
    }

    {
        self.update_mutex.lock();
        defer self.update_mutex.unlock();
        if (self.download_in_flight or self.download_worker_running) return;
        if (self.available_update.state != .update_available or self.available_update.asset_download_url.len == 0) {
            self.update_result = .{ .state = .download_failed };
            return;
        }
        if (!self.copyPendingDownloadUpdateLocked()) {
            self.update_result = .{ .state = .download_failed };
            return;
        }
        self.download_in_flight = true;
        self.download_completed = false;
        self.download_worker_running = true;
        self.update_result = self.pendingDownloadResultWithStateLocked(.downloading);
    }

    const thread = std.Thread.spawn(.{}, updateDownloadThreadMain, .{self}) catch |err| {
        std.debug.print("Update download: failed to spawn thread: {}\n", .{err});
        self.update_mutex.lock();
        defer self.update_mutex.unlock();
        self.download_worker_running = false;
        self.download_in_flight = false;
        self.update_result = self.pendingDownloadResultWithStateLocked(.download_failed);
        return;
    };

    self.update_mutex.lock();
    defer self.update_mutex.unlock();
    self.download_thread = thread;
}

fn updateDownloadThreadMain(app: *App) void {
    var latest_version_buf: [32]u8 = undefined;
    var release_url_buf: [256]u8 = undefined;
    var asset_name_buf: [update_check.asset_name_buffer_len]u8 = undefined;
    var asset_download_url_buf: [update_check.asset_download_url_buffer_len]u8 = undefined;
    const update = blk: {
        app.update_mutex.lock();
        defer app.update_mutex.unlock();
        break :blk update_check.copyResult(
            app.pending_download_update,
            .{
                .latest_version = &latest_version_buf,
                .release_url = &release_url_buf,
                .asset_name = &asset_name_buf,
                .asset_download_url = &asset_download_url_buf,
            },
        );
    };
    if (update.state != .update_available or
        update.asset_download_url.len == 0 or
        update.asset_name.len == 0)
    {
        app.storeDownloadFailure();
        return;
    }

    const dest_path = update_install.downloadDestPath(app.allocator, update.asset_name) catch |err| {
        std.debug.print("Update download: failed to resolve Downloads path: {}\n", .{err});
        app.storeDownloadFailure();
        return;
    };
    defer app.allocator.free(dest_path);

    update_install.downloadAsset(app.allocator, update.asset_download_url, dest_path) catch |err| {
        std.debug.print("Update download: failed to download asset: {}\n", .{err});
        app.storeDownloadFailure();
        return;
    };

    app.storeDownloadComplete();
    // Best-effort: surface the saved archive so the user can unzip it.
    _ = platform_open_url.reveal(app.allocator, dest_path);
}

fn copyPendingDownloadUpdateLocked(self: *App) bool {
    const copied = update_check.copyResult(
        self.available_update,
        .{
            .latest_version = &self.download_latest_version_buf,
            .release_url = &self.download_release_url_buf,
            .asset_name = &self.download_asset_name_buf,
            .asset_download_url = &self.download_asset_download_url_buf,
            .asset_digest = &self.download_asset_digest_buf,
        },
    );
    if (copied.state != .update_available or copied.asset_download_url.len == 0) return false;
    self.pending_download_update = copied;
    self.pending_download_package = self.available_update_package;
    return true;
}

fn pendingDownloadResultWithStateLocked(self: *const App, state: update_check.State) update_check.CheckResult {
    return .{
        .state = state,
        .latest_version = self.pending_download_update.latest_version,
        .release_url = self.pending_download_update.release_url,
        .asset_name = self.pending_download_update.asset_name,
        .asset_download_url = self.pending_download_update.asset_download_url,
        .asset_size = self.pending_download_update.asset_size,
    };
}

fn storeDownloadFailure(self: *App) void {
    self.update_mutex.lock();
    defer self.update_mutex.unlock();
    self.download_worker_running = false;
    self.download_in_flight = false;
    self.download_completed = false;
    self.update_result = self.pendingDownloadResultWithStateLocked(.download_failed);
}

fn storeDownloadComplete(self: *App) void {
    self.update_mutex.lock();
    defer self.update_mutex.unlock();
    self.download_worker_running = false;
    self.download_completed = true;
    self.update_result = self.pendingDownloadResultWithStateLocked(.downloaded);
}

/// Apply the downloaded macOS update in place and quit so the helper can swap
/// and relaunch. Returns false (no quit) when not applicable — caller shows the
/// manual fallback. Safe to call on any platform: non-macOS returns false.
pub fn requestUpdateInstall(self: *App) bool {
    if (!update_apply.isSupported()) return false;

    var asset_buf: [128]u8 = undefined;
    var asset_len: usize = 0;
    {
        self.update_mutex.lock();
        defer self.update_mutex.unlock();
        const name = self.pending_download_update.asset_name;
        if (!self.download_completed or name.len == 0 or name.len > asset_buf.len) return false;
        asset_len = name.len;
        @memcpy(asset_buf[0..asset_len], name[0..asset_len]);
    }

    const dmg_path = update_install.downloadDestPath(self.allocator, asset_buf[0..asset_len]) catch return false;
    defer self.allocator.free(dmg_path);

    const exe_path = std.process.executablePathAlloc(app_io.io(), self.allocator) catch return false;
    defer self.allocator.free(exe_path);

    update_apply.applyUpdate(self.allocator, dmg_path, exe_path) catch |err| {
        std.debug.print("Update install: failed: {}\n", .{err});
        return false;
    };

    window_backend.requestQuit();
    return true;
}

/// UI thread, once per loop iteration: what the in-place updater finished.
pub fn pollInPlaceUpdate(self: *App) update_inplace_mod.Outcome {
    return self.update_inplace.takeOutcome();
}

/// The staged release's tag while the titlebar Update pill is up.
pub fn inPlaceReadyVersion(self: *App, buf: []u8) ?[]const u8 {
    return self.update_inplace.readyVersion(buf);
}

/// Swap the staged release in and restart into it (confirmed by the user).
/// The result arrives through `pollInPlaceUpdate`.
pub fn requestInPlaceRestart(self: *App) bool {
    return self.update_inplace.startRestart();
}

/// As the app exits: install a staged release so the next launch runs it.
pub fn installStagedUpdateOnExit(self: *App) void {
    self.update_inplace.installOnExit();
}

fn copyBounded(out: []u8, value: []const u8) ?[]const u8 {
    if (out.len == 0 or value.len == 0) return null;
    const len = @min(out.len, value.len);
    @memcpy(out[0..len], value[0..len]);
    return out[0..len];
}

fn joinFinishedDownloadThread(self: *App) void {
    var thread: ?std.Thread = null;
    {
        self.update_mutex.lock();
        defer self.update_mutex.unlock();
        if (!self.download_worker_running) {
            thread = self.download_thread;
            self.download_thread = null;
        }
    }
    if (thread) |t| t.join();
}

fn joinFinishedUpdateThread(self: *App) void {
    var thread: ?std.Thread = null;
    {
        self.update_mutex.lock();
        defer self.update_mutex.unlock();
        if (!self.update_check_in_flight) {
            thread = self.update_thread;
            self.update_thread = null;
        }
    }
    if (thread) |t| t.join();
}

fn joinUpdateThread(self: *App) void {
    var thread: ?std.Thread = null;
    {
        self.update_mutex.lock();
        defer self.update_mutex.unlock();
        thread = self.update_thread;
        self.update_thread = null;
    }
    if (thread) |t| t.join();
}

fn joinDownloadThread(self: *App) void {
    var thread: ?std.Thread = null;
    {
        self.update_mutex.lock();
        defer self.update_mutex.unlock();
        thread = self.download_thread;
        self.download_thread = null;
    }
    if (thread) |t| t.join();
}

// ============================================================================
// Window Management
// ============================================================================

/// Run the first window on the main thread. Blocks until that window closes.
/// After returning, waits for all spawned window threads to finish.
///
/// On macOS the close-button no longer terminates the process (matches
/// Terminal.app / VS Code). After the first window closes the main thread
/// enters an idle pump loop:
///   * Dock-icon reopen → spawn a fresh window on a new thread (so all
///     thread-local globals — font atlas, glyph cache, UI flags — start
///     from their declared defaults instead of inheriting stale state from
///     the previous main-thread session).
///   * cmd+Q / app-menu Quit → drain the quit flag and tear down.
pub fn run(self: *App) !void {
    try self.runFirstWindowOnce();

    if (builtin.os.tag == .macos) {
        self.macIdleUntilQuit();
    }

    // Wait for all spawned window threads to finish
    self.joinAllWindowThreads();
}

/// Construct and run a first-window on the main thread (one window session).
/// Adds to / removes from the global window list around the run call.
fn runFirstWindowOnce(self: *App) !void {
    var first_window = try AppWindow.init(self.allocator, self);
    defer first_window.deinit();

    {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.windows.append(self.allocator, &first_window);
    }

    first_window.run();

    {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.windows.items, 0..) |w, i| {
            if (w == &first_window) {
                _ = self.windows.swapRemove(i);
                break;
            }
        }
    }
}

/// macOS-only: main-thread idle loop that runs once the initial first-window
/// has returned. Pumps NSApp events so AppDelegate callbacks (reopen,
/// terminate) fire, and either spawns a fresh window on a worker thread when
/// the user clicks the Dock icon or returns when quit is requested.
fn macIdleUntilQuit(self: *App) void {
    while (true) {
        // Block (up to 250ms) waiting for the next AppKit event. The blocking
        // wait keeps the main run loop alive, which is what drains the GCD
        // main queue used by wispterm_macos_run_on_main(). Without it, worker
        // threads calling setContentSize/setFrame/etc would deadlock waiting
        // for the main thread to come back from app_io.sleep().
        window_backend.pumpAppEvents(0.25);

        if (window_backend.consumeQuitRequest()) return;
        if (window_backend.consumeReopenRequest()) {
            // Spawn on a worker thread (same code path as Ctrl+Shift+N) so
            // thread-local globals start fresh. Main thread keeps idling so
            // it can pump AppKit and respond to the next reopen/quit.
            self.requestNewWindow(null, null);
        }
    }
}

/// Request a new window to be spawned on a separate thread.
/// Called from the `new_window` keybind in any window.
/// If parent_handle is provided, the new window will cascade from that position.
/// If cwd is provided, the new window's first tab will start in that directory.
pub fn requestNewWindow(self: *App, parent_handle: ?window_backend.NativeHandle, cwd: ?platform_pty_command.CwdSlice) void {
    self.mutex.lock();

    // Get parent window position for cascading
    if (parent_handle) |handle| {
        if (window_backend.windowRectForNativeHandle(handle)) |rect| {
            const new_x = rect.left + 30;
            const new_y = rect.top + 30;
            // Validate that the new position is on a visible monitor
            if (platform_display.isPointOnAnyDisplay(new_x + 50, new_y + 50)) {
                self.next_window_x = new_x;
                self.next_window_y = new_y;
            }
            // If off-screen, don't set position - window will use default
        }
    }

    // Store CWD for new window
    if (cwd) |dir| {
        const len = @min(dir.len, self.next_window_cwd.len - 1);
        @memcpy(self.next_window_cwd[0..len], dir[0..len]);
        self.next_window_cwd[len] = 0;
        self.next_window_cwd_len = len;
    } else {
        self.next_window_cwd_len = 0;
    }

    self.mutex.unlock();

    // Increment before spawn so the worker cannot finish and decrement first
    // (that would wrap the counter). Roll back if spawn itself fails.
    _ = self.live_window_threads.fetchAdd(1, .monotonic);
    const thread = std.Thread.spawn(.{}, windowThreadMain, .{self}) catch |err| {
        _ = self.live_window_threads.fetchSub(1, .monotonic);
        std.debug.print("Failed to spawn window thread: {}\n", .{err});
        return;
    };

    // Track the thread so we can join it later
    self.mutex.lock();
    defer self.mutex.unlock();
    self.window_threads.append(self.allocator, thread) catch {
        std.debug.print("Failed to track window thread, detaching\n", .{});
        thread.detach();
    };
}

/// Request a new window that restores the named-workspace recipe at
/// `recipe_path` instead of opening a default tab. The path is staged in a
/// slot (same pattern as next_window_cwd) and consumed by the new window's
/// startup branch.
pub fn requestNewWindowWithRecipe(self: *App, parent_handle: ?window_backend.NativeHandle, recipe_path: []const u8) void {
    {
        self.mutex.lock();
        defer self.mutex.unlock();
        const len = @min(recipe_path.len, self.next_window_recipe_path.len);
        @memcpy(self.next_window_recipe_path[0..len], recipe_path[0..len]);
        self.next_window_recipe_path_len = len;
    }
    self.requestNewWindow(parent_handle, null);
}

/// Thread entry point for spawned windows.
fn windowThreadMain(app: *App) void {
    defer _ = app.live_window_threads.fetchSub(1, .acq_rel);

    // Initialize the native UI thread apartment for platform backends.
    const com_apartment = platform_com.initUiThread();
    defer com_apartment.deinit();

    std.debug.print("Window thread started\n", .{});

    // Create the window
    var window = AppWindow.init(app.allocator, app) catch |err| {
        std.debug.print("Failed to create window: {}\n", .{err});
        return;
    };
    defer window.deinit();

    // Add to window list
    {
        app.mutex.lock();
        defer app.mutex.unlock();
        app.windows.append(app.allocator, &window) catch {
            std.debug.print("Failed to add window to list\n", .{});
        };
    }

    // Run the window (blocks until closed)
    window.run();

    // Remove from list
    {
        app.mutex.lock();
        defer app.mutex.unlock();
        for (app.windows.items, 0..) |w, i| {
            if (w == &window) {
                _ = app.windows.swapRemove(i);
                break;
            }
        }
    }

    std.debug.print("Window thread exiting\n", .{});
}

/// Wait for all spawned window threads to finish.
fn joinAllWindowThreads(self: *App) void {
    // On macOS the main thread owns the GCD main queue. Worker windows destroy
    // NSWindow (and WKWebView) via dispatch_sync onto that queue, so a blocking
    // Thread.join() here starves teardown and deadlocks for ~30s (issue #611).
    // Ghostty does not hit this: its AppKit host closes windows on the main
    // thread already. Keep pumping until every worker has left windowThreadMain.
    if (comptime builtin.os.tag == .macos) {
        const thread_join = @import("appwindow/thread_join.zig");
        thread_join.pumpWhileLive(&self.live_window_threads, window_backend.pumpAppEvents, 0.05);
    }

    // Take ownership of the thread list
    self.mutex.lock();
    const threads = self.window_threads.toOwnedSlice(self.allocator) catch {
        self.mutex.unlock();
        return;
    };
    self.mutex.unlock();

    defer self.allocator.free(threads);

    for (threads) |thread| {
        thread.join();
    }
}

// ============================================================================
// Shutdown
// ============================================================================

/// Request all windows to close through the native window backend.
/// The windows will exit their run loops and threads will terminate.
pub fn requestShutdown(self: *App) void {
    self.mutex.lock();
    defer self.mutex.unlock();

    for (self.windows.items) |window| {
        if (window.getNativeHandle()) |handle| {
            _ = window_backend.postCloseMessage(handle);
        }
    }
}

/// Request all windows to close without showing interactive close confirmation.
/// Used after launching the updater helper so the old process exits promptly.
pub fn requestImmediateShutdown(self: *App) void {
    self.mutex.lock();
    defer self.mutex.unlock();

    for (self.windows.items) |window| {
        window.requestForceClose();
        if (window.getNativeHandle()) |handle| {
            _ = window_backend.postCloseMessage(handle);
        }
    }
}

// ============================================================================
// Cleanup
// ============================================================================

pub fn deinit(self: *App) void {
    // Join any remaining threads
    self.joinAllWindowThreads();
    self.joinUpdateThread();
    self.joinDownloadThread();
    self.update_inplace.deinit();
    memory_digest_scheduler.deinit();
    // Joins the sync worker (it waits for an in-flight request to finish).
    sync_service.stop();

    if (self.remote_client) |client| {
        client.destroy();
        self.remote_client = null;
    }

    // After the relay client (nothing delivers control frames any more),
    // before the hub it is registered with.
    if (self.agent_control_remote_host) |host| {
        host.destroy();
        self.agent_control_remote_host = null;
    }
    if (self.agent_control_relay_url) |url| {
        self.allocator.free(url);
        self.agent_control_relay_url = null;
    }
    if (self.agent_control_relay_key) |key| {
        std.crypto.secureZero(u8, key);
        self.allocator.free(key);
        self.agent_control_relay_key = null;
    }

    // Cut short the requests waiting on a paired device, so the server's
    // workers come back at once instead of after their own timeouts.
    if (self.agent_control_links) |links| links.beginShutdown();

    if (self.agent_control_server) |server| {
        server.destroy(); // stops + joins the accept thread, frees the listener
        self.agent_control_server = null;
        ctl_discovery.remove(self.allocator);
    }

    // After the server: none of its workers is inside a link any more.
    if (self.agent_control_links) |links| {
        links.destroy();
        self.agent_control_links = null;
    }

    if (self.lan_stream_server) |server| {
        server.destroy();
        self.lan_stream_server = null;
    }

    // After every transport is gone: the hub must outlive them.
    if (self.remote_hub) |hub| {
        hub.destroy();
        self.remote_hub = null;
    }

    if (self.weixin_controller) |controller| {
        if (!controller.destroyForProcessExit(.{
            .request_synchronous_io_cancel = platform_thread_control.requestSynchronousIoCancel,
            .wait_for_exit = platform_thread_control.waitForExit,
        })) {
            std.debug.print("weixin controller left allocated for process exit after shutdown timeout; exiting now\n", .{});
            std.process.exit(0);
        }
        self.weixin_controller = null;
    }

    if (self.feishu_controller) |controller| {
        controller.stop();
        controller.destroy();
        self.feishu_controller = null;
    }

    self.port_forward_manager.deinit();

    // Remove the Windows tray icon (no-op elsewhere) before the process exits.
    platform_notifications.cleanup();

    // Free owned string copies
    self.allocator.free(self.font_family);
    freeOptStr(self.allocator, self.font_family_cjk);
    freeOptStr(self.allocator, self.font_family_fallback);
    self.allocator.free(self.ai_agent_working_dir);
    self.allocator.free(self.ai_subagent_profile);
    self.allocator.free(self.jina_api_key);
    freeOptStr(self.allocator, self.shader_path);
    freeOptStr(self.allocator, self.title);
    freeOptStr(self.allocator, self.remote_server_url);
    freeOptStr(self.allocator, self.remote_server_fingerprint);
    freeOptStr(self.allocator, self.remote_device_name);
    freeOptStr(self.allocator, self.remote_session_key);
    freeOptStr(self.allocator, self.background_image);

    self.windows.deinit(self.allocator);
    self.window_threads.deinit(self.allocator);
}

test "app: macOS window-thread join pumps the main queue (issue 611)" {
    const source = @embedFile("App.zig");
    const join_fn = "fn joinAllWindowThreads";
    const join_at = std.mem.indexOf(u8, source, join_fn) orelse return error.MissingJoin;
    const body = source[join_at..@min(source.len, join_at + 1500)];
    try std.testing.expect(std.mem.indexOf(u8, body, "live_window_threads") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "pumpWhileLive") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "pumpAppEvents") != null);

    const spawn_fn = "pub fn requestNewWindow(self: *App,";
    const spawn_at = std.mem.indexOf(u8, source, spawn_fn) orelse return error.MissingSpawn;
    const spawn_body = source[spawn_at..@min(source.len, spawn_at + 2500)];
    try std.testing.expect(std.mem.indexOf(u8, spawn_body, "live_window_threads.fetchAdd") != null);

    const thread_fn = "fn windowThreadMain";
    const thread_at = std.mem.indexOf(u8, source, thread_fn) orelse return error.MissingThreadMain;
    const thread_body = source[thread_at..@min(source.len, thread_at + 400)];
    try std.testing.expect(std.mem.indexOf(u8, thread_body, "live_window_threads.fetchSub") != null);
}

test "app: updateConfig refreshes configured shell command" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const initial_shell = platform_pty_command.configReloadTestInitialShell();
    const next_shell = platform_pty_command.configReloadTestNextShell();

    var cfg = Config{};
    cfg.shell = initial_shell;
    var app = try App.init(allocator, cfg);
    defer app.deinit();

    var next = Config{};
    next.shell = next_shell;
    app.updateConfig(&next);

    var expected_buf: platform_pty_command.CommandLineBuffer = undefined;
    const expected_len = platform_pty_command.resolveShellCommandLine(&expected_buf, next_shell);
    const CommandUnit = @TypeOf(expected_buf[0]);
    try testing.expectEqualSlices(CommandUnit, expected_buf[0..expected_len], app.getShellCmd());
}

test "app: working-directory seeds initial cwd once" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var app = try App.init(allocator, .{ .@"working-directory" = "/tmp/wispterm-project" });
    defer app.deinit();

    var cwd_buf: platform_pty_command.CwdBuffer = undefined;
    const len = app.takeInitialCwd(&cwd_buf);
    var utf8: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = platform_pty_command.cwdToUtf8(&utf8, platform_pty_command.cwdFromBuffer(&cwd_buf, len)).?;
    try testing.expectEqualStrings("/tmp/wispterm-project", cwd);
    try testing.expectEqual(@as(usize, 0), app.takeInitialCwd(&cwd_buf));
}

test "app: WeChat direct can start while remote client is active" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(tmp_root);
    const config_dir = try std.fs.path.join(allocator, &.{ tmp_root, "config" });
    defer allocator.free(config_dir);

    platform_dirs.setTestConfigDirForCurrentThread(config_dir);
    defer platform_dirs.clearTestConfigDirForCurrentThread();
    try tmp.dir.createDirPath(app_io.io(), "config");

    const cfg = Config{
        .@"remote-enabled" = true,
        .@"weixin-direct-enabled" = true,
    };
    var app = try App.init(allocator, cfg);
    defer app.deinit();

    app.remote_client = @ptrFromInt(@as(usize, 0x1000));
    defer app.remote_client = null;

    app.startWeixin(&cfg);

    try testing.expect(app.weixin_controller != null);
}

test "app: pending download snapshot remains stable when update buffers change" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var app = try App.init(allocator, .{});
    defer app.deinit();

    app.storeUpdateResult(.{
        .state = .update_available,
        .latest_version = "v0.28.0",
        .release_url = "https://example.test/releases/v0.28.0",
        .asset_name = "selected-update.zip",
        .asset_download_url = "https://example.test/selected-update.zip",
        .asset_size = 28,
    }, update_install.runtimePackage(true, true));

    app.update_mutex.lock();
    const copied = app.copyPendingDownloadUpdateLocked();
    app.update_mutex.unlock();
    try testing.expect(copied);

    app.storeUpdateResult(.{
        .state = .update_available,
        .latest_version = "v0.29.0",
        .release_url = "https://example.test/releases/v0.29.0",
        .asset_name = "newer-update.zip",
        .asset_download_url = "https://example.test/newer-update.zip",
        .asset_size = 29,
    }, update_install.runtimePackage(false, false));

    app.update_mutex.lock();
    defer app.update_mutex.unlock();
    try testing.expectEqual(update_install.runtimePackage(true, true), app.pending_download_package);
    try testing.expectEqualStrings("v0.28.0", app.pending_download_update.latest_version);
    try testing.expectEqualStrings("https://example.test/releases/v0.28.0", app.pending_download_update.release_url);
    try testing.expectEqualStrings("selected-update.zip", app.pending_download_update.asset_name);
    try testing.expectEqualStrings("https://example.test/selected-update.zip", app.pending_download_update.asset_download_url);
    try testing.expectEqual(@as(u64, 28), app.pending_download_update.asset_size);
}

test "app: retryable update metadata survives a later failed check" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var app = try App.init(allocator, .{});
    defer app.deinit();

    app.storeUpdateResult(.{
        .state = .update_available,
        .latest_version = "v0.28.0",
        .release_url = "https://example.test/releases/v0.28.0",
        .asset_name = "selected-update.zip",
        .asset_download_url = "https://example.test/selected-update.zip",
        .asset_size = 28,
    }, update_install.runtimePackage(true, true));

    app.storeUpdateResult(.{
        .state = .failed,
        .latest_version = "v0.29.0",
        .release_url = "https://example.test/releases/v0.29.0",
    }, update_install.runtimePackage(false, false));

    app.update_mutex.lock();
    defer app.update_mutex.unlock();
    try testing.expectEqualStrings("v0.28.0", app.available_update.latest_version);
    try testing.expectEqualStrings("selected-update.zip", app.available_update.asset_name);
    try testing.expectEqualStrings("https://example.test/selected-update.zip", app.available_update.asset_download_url);
    try testing.expectEqual(update_install.runtimePackage(true, true), app.available_update_package);
}

test "app: downloadability reports only stored update with download asset" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var app = try App.init(allocator, .{});
    defer app.deinit();

    try testing.expect(!app.hasDownloadableUpdate());

    app.storeUpdateResult(.{
        .state = .update_available,
        .latest_version = "v0.28.0",
        .release_url = "https://example.test/releases/v0.28.0",
    }, update_install.runtimePackage(true, false));
    try testing.expect(!app.hasDownloadableUpdate());

    app.storeUpdateResult(.{
        .state = .update_available,
        .latest_version = "v0.28.0",
        .release_url = "https://example.test/releases/v0.28.0",
        .asset_name = "installable-update.zip",
        .asset_download_url = "https://example.test/installable-update.zip",
        .asset_size = 28,
    }, update_install.runtimePackage(true, false));
    try testing.expect(app.hasDownloadableUpdate());

    app.update_mutex.lock();
    app.download_in_flight = true;
    app.update_mutex.unlock();
    try testing.expect(!app.hasDownloadableUpdate());
}

test "app: update check result does not replace download progress while download is active" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var app = try App.init(allocator, .{});
    defer app.deinit();

    app.storeUpdateResult(.{
        .state = .update_available,
        .latest_version = "v0.28.0",
        .release_url = "https://example.test/releases/v0.28.0",
        .asset_name = "installable-update.zip",
        .asset_download_url = "https://example.test/installable-update.zip",
        .asset_size = 28,
    }, update_install.runtimePackage(true, false));

    app.update_mutex.lock();
    try testing.expect(app.copyPendingDownloadUpdateLocked());
    app.download_in_flight = true;
    app.download_worker_running = true;
    app.update_result = app.pendingDownloadResultWithStateLocked(.downloading);
    app.update_mutex.unlock();

    app.storeUpdateResult(.{
        .state = .update_available,
        .latest_version = "v0.29.0",
        .release_url = "https://example.test/releases/v0.29.0",
        .asset_name = "newer-update.zip",
        .asset_download_url = "https://example.test/newer-update.zip",
        .asset_size = 29,
    }, update_install.runtimePackage(false, false));

    app.update_mutex.lock();
    defer app.update_mutex.unlock();
    try testing.expectEqual(update_check.State.downloading, app.update_result.state);
    try testing.expectEqualStrings("v0.28.0", app.update_result.latest_version);
    try testing.expectEqual(update_install.runtimePackage(true, false), app.pending_download_package);
    try testing.expectEqualStrings("v0.28.0", app.available_update.latest_version);
}

test "app: download completion can be joined while duplicate downloads stay blocked" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var app = try App.init(allocator, .{});
    defer app.deinit();

    app.storeUpdateResult(.{
        .state = .update_available,
        .latest_version = "v0.28.0",
        .release_url = "https://example.test/releases/v0.28.0",
        .asset_name = "installable-update.zip",
        .asset_download_url = "https://example.test/installable-update.zip",
        .asset_size = 28,
    }, update_install.runtimePackage(true, false));

    app.update_mutex.lock();
    try testing.expect(app.copyPendingDownloadUpdateLocked());
    app.download_in_flight = true;
    app.download_worker_running = true;
    app.update_result = app.pendingDownloadResultWithStateLocked(.downloading);
    app.update_mutex.unlock();

    app.storeDownloadComplete();

    app.update_mutex.lock();
    defer app.update_mutex.unlock();
    try testing.expect(app.download_in_flight);
    try testing.expect(!app.download_worker_running);
    try testing.expectEqual(update_check.State.downloaded, app.update_result.state);
    try testing.expectEqualStrings("https://example.test/releases/v0.28.0", app.update_result.release_url);
}

test "app: download_completed is durable across consumeUpdateResult" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var app = try App.init(allocator, .{});
    defer app.deinit();

    // Set up pending download state directly and call storeDownloadComplete
    app.update_mutex.lock();
    try testing.expect(app.copyPendingDownloadUpdateLocked() == false); // nothing set yet
    // Manually seed pending_download_update so storeDownloadComplete has something to store
    _ = std.mem.print(&app.download_asset_name_buf, "test-update.zip", .{}) catch unreachable;
    app.pending_download_update.asset_name = app.download_asset_name_buf[0..15];
    app.download_worker_running = true;
    app.update_mutex.unlock();

    // Before completion: flag is false
    try testing.expect(!app.download_completed);

    app.storeDownloadComplete();

    // After storeDownloadComplete: flag must be true and durable
    try testing.expect(app.download_completed);

    // Consuming the result resets update_result but must NOT clear download_completed
    _ = app.consumeUpdateResult();
    try testing.expect(app.download_completed); // durable: survives consume

    // A new download start clears it
    app.update_mutex.lock();
    app.download_completed = false; // ponytail: simulate requestUpdateDownload locked block
    app.update_mutex.unlock();
    try testing.expect(!app.download_completed);

    // storeDownloadFailure also clears it
    app.update_mutex.lock();
    app.download_worker_running = true;
    app.update_mutex.unlock();
    app.storeDownloadComplete(); // set true again
    try testing.expect(app.download_completed);
    app.storeDownloadFailure();
    try testing.expect(!app.download_completed);
}
