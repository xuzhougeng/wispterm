//! Overlay rendering for AppWindow.
//!
//! Scrollbar (virtual overlay with idle visibility), resize overlay ("cols x rows"),
//! debug overlays (FPS, draw calls), split dividers, and unfocused split overlays.

const app_io = @import("../runtime.zig");
const std = @import("std");
const AppWindow = @import("../AppWindow.zig");
const ai_chat = @import("../assistant/conversation/session.zig");
const api_key_resolver = @import("../assistant/conversation/api_key_resolver.zig");
const ai_chat_protocol = @import("../assistant/conversation/protocol.zig");
const assistant_profile_store = @import("../assistant/profile/store.zig");
const titlebar = AppWindow.titlebar;
const font = AppWindow.font;
const tab = AppWindow.tab;
const gpu = AppWindow.gpu;
const split_layout = AppWindow.split_layout;
const browser_panel = AppWindow.browser_panel;
const Surface = @import("../Surface.zig");
const SplitTree = @import("../split_tree.zig");
const Config = @import("../config.zig");
const themes_embed = @import("../themes.zig");
const input_key = @import("../input/key.zig");
const hit_test = @import("../input/hit_test.zig");
const ssh_prompt = @import("../ssh/prompt.zig");
const ssh_connection = @import("../ssh/connection.zig");
const ssh_profile_store = @import("../ssh/profile_store.zig");
const app_metadata = @import("../app_metadata.zig");
const command_center_state = @import("../command/center_state.zig");
const ctl_ui_state = @import("../ctl/ui_state.zig");
const pair_ui = @import("../ctl/pair_ui.zig");
const command_palette_history_view = @import("../command/palette_history_view.zig");
const command_palette_model = @import("../command/palette_model.zig");
const command_registry = @import("../command/registry.zig");
const agent_history = @import("../agent/history.zig");
const platform_dirs = @import("../platform/dirs.zig");
const platform_http = @import("../platform/http_client.zig");
const platform_open_url = @import("../platform/open_url.zig");
const platform_pty_command = @import("../platform/pty_command.zig");
const shell_integration = @import("../platform/shell_integration.zig");
const update_check = @import("../update_check.zig");
const update_pill_state = @import("../update_pill_state.zig");
const keybind = @import("../keybind.zig");
const overlay_keys = @import("overlay_keys.zig");
const overlay_state = @import("overlays/state.zig");
const confirm_modals = @import("overlays/confirm_modals.zig");
const settings_page = @import("overlays/settings_page.zig");
const settings_page_layout = @import("overlays/settings_page_layout.zig");
const settings_page_renderer = @import("settings_page_renderer.zig");
const settings_picker = @import("overlays/settings_picker.zig");
const toasts = @import("overlays/toasts.zig");
const ssh_profiles = @import("overlays/ssh_profiles.zig");
const ssh_profiles_layout = @import("overlays/ssh_profiles_layout.zig");
const mcp_servers = @import("overlays/mcp_servers.zig");
const mcp_registry = @import("../tools/mcp_registry.zig");
const platform_editor = @import("../platform/editor.zig");
const mcp_probe = @import("../assistant/mcp_probe.zig");
const assistant_profiles = @import("overlays/assistant_profiles.zig");
const feishu_config = @import("overlays/feishu_config.zig");
const quick_ai_config = @import("overlays/quick_ai_config.zig");
const pane_decorations = @import("overlays/pane_decorations.zig");
const pair_form = @import("../ctl/pair_form.zig");
const recipe_form_state = @import("../recipe/form_state.zig");
const recipe_store = @import("../recipe/store.zig");
const recipe_ui = @import("../recipe/ui_state.zig");
const credential_store = @import("../credential/store.zig");
const sync_service = @import("../sync/service.zig");
const quick_verify = @import("../assistant/quick_verify.zig");
const oauth_codec = @import("../assistant/oauth/codec.zig");
const oauth_login = @import("../assistant/oauth/login.zig");
const window_backend = @import("../platform/window_backend.zig");
const feishu_registration = @import("../feishu/registration.zig");
const feishu_reg_panel = @import("../feishu/registration_panel.zig");
const session_launcher = @import("overlays/session_launcher.zig");
const command_palette_state = @import("overlays/command_palette_state.zig");
const command_palette_layout = @import("overlays/command_palette_layout.zig");
const btw_conversation = @import("overlays/btw_conversation.zig");
const close_confirm = @import("../close_confirm.zig");
const close_confirm_state = @import("../ui/close_shortcut_confirm.zig");
const weixin_qr_panel = @import("../weixin/qr_panel.zig");
const weixin_types = @import("../weixin/types.zig");
const i18n = @import("../i18n.zig");
const ai_model_switch = @import("../assistant/conversation/model_switch.zig");
const agent_integration_prompt = @import("../terminal_agents/integration_prompt.zig");
const ai_history_time = @import("../terminal_agents/sessions/time.zig");

const ui_pipeline = @import("ui_pipeline.zig");

const TabState = tab.TabState;
const SplitRect = split_layout.SplitRect;
const primitives = @import("overlays/primitives.zig");
const mixColor = primitives.mixColor;
pub const renderRoundedQuadAlpha = primitives.renderRoundedQuadAlpha;
pub const scrollbar = @import("overlays/scrollbar.zig");
pub const resize = @import("overlays/resize.zig");
pub const startup_shortcuts = @import("overlays/startup_shortcuts.zig");
pub const copilot_edge_handle = @import("overlays/copilot_edge_handle.zig");

pub const SCROLLBAR_WIDTH = scrollbar.SCROLLBAR_WIDTH;
pub const ScrollbarGeometry = scrollbar.ScrollbarGeometry;
pub const scrollbarGeometryForSurface = scrollbar.scrollbarGeometryForSurface;
pub const scrollbarGeometry = scrollbar.scrollbarGeometry;
pub const scrollbarShow = scrollbar.scrollbarShow;
pub const scrollbarShowForSurface = scrollbar.scrollbarShowForSurface;
pub const renderScrollbarForSurface = scrollbar.renderScrollbarForSurface;
pub const renderScrollbar = scrollbar.renderScrollbar;
pub const scrollbarHitTest = scrollbar.scrollbarHitTest;
pub const scrollbarHitTestForSurface = scrollbar.scrollbarHitTestForSurface;
pub const scrollbarThumbHitTest = scrollbar.scrollbarThumbHitTest;
pub const scrollbarDrag = scrollbar.scrollbarDrag;
pub const scrollbarDragForSurface = scrollbar.scrollbarDragForSurface;

pub const RESIZE_OVERLAY_DURATION_MS = resize.RESIZE_OVERLAY_DURATION_MS;
pub const resizeOverlayShow = resize.resizeOverlayShow;
pub const renderResizeOverlay = resize.renderResizeOverlay;
pub const renderResizeOverlayWithOffset = resize.renderResizeOverlayWithOffset;
pub const renderResizeOverlayForSurface = resize.renderResizeOverlayForSurface;
pub const startupShortcutsShow = startup_shortcuts.startupShortcutsShow;
pub const startupShortcutsDismiss = startup_shortcuts.startupShortcutsDismiss;
pub const startupShortcutsToggle = startup_shortcuts.startupShortcutsToggle;
pub const renderStartupShortcutsOverlay = startup_shortcuts.renderStartupShortcutsOverlay;
pub const renderCopilotEdgeHandle = copilot_edge_handle.render;
pub const copilotEdgeHandleSetTarget = copilot_edge_handle.setProximityTarget;
pub const copilotEdgeHandleSetHovered = copilot_edge_handle.setHovered;
pub const copilotEdgeHandleStartShimmer = copilot_edge_handle.startShimmer;

// Heap-allocated on first use: as a direct `threadlocal` struct this was the
// single largest entry in the TLS template (~2.3 MB), which Windows commits
// privately for EVERY thread — see renderer/gpu/d3d11/vertex.zig for the
// same pattern. Only window/render threads ever touch overlay state.
threadlocal var g_overlay_state: ?*overlay_state.OverlayState = null;

fn overlayState() *overlay_state.OverlayState {
    if (g_overlay_state == null) {
        const s = std.heap.page_allocator.create(overlay_state.OverlayState) catch
            @panic("out of memory allocating overlay state");
        s.* = .{};
        g_overlay_state = s;
    }
    return g_overlay_state.?;
}

/// Free this thread's overlay state storage (window-thread teardown). A later
/// accidental use safely reallocates fresh state instead of dangling.
pub fn releaseThreadState() void {
    if (g_overlay_state) |s| {
        s.deinit(AppWindow.g_allocator orelse std.heap.page_allocator);
        std.heap.page_allocator.destroy(s);
        g_overlay_state = null;
    }
}

pub fn bindCommandHost(host: overlay_state.CommandHost) void {
    overlayState().command_host = host;
}

fn integrationPromptState() *overlay_state.IntegrationPromptState {
    return &overlayState().integration_prompt;
}

fn settingsState() *settings_page.State {
    return &overlayState().settings;
}

fn toastState() *toasts.State {
    return &overlayState().toasts;
}

fn confirmState() *confirm_modals.State {
    return &overlayState().confirms;
}

fn sshState() *ssh_profiles.State {
    return &overlayState().ssh;
}

fn mcpState() *mcp_servers.State {
    return &overlayState().mcp;
}

fn assistantProfiles() *assistant_profiles.State {
    return &overlayState().assistant_profiles;
}

fn feishuForm() *overlay_state.FeishuFormState {
    return &overlayState().feishu;
}

fn feishuConfig() *feishu_config.State {
    return &overlayState().feishu.config;
}

fn quickAiForm() *overlay_state.QuickAiFormState {
    return &overlayState().quick_ai;
}

fn quickAi() *quick_ai_config.State {
    return &overlayState().quick_ai.config;
}

fn launcherState() *session_launcher.State {
    return &overlayState().session;
}

fn btwState() *btw_conversation.State {
    return &overlayState().btw;
}

fn whatsNewState() *overlay_state.WhatsNewState {
    return &overlayState().whats_new;
}

fn commandPaletteState() *command_palette_state.State {
    return &overlayState().command_palette;
}

fn switchModelTarget() ?*AppWindow.ai_chat.Session {
    const ptr = launcherState().switch_model_target orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn setSwitchModelTarget(session: ?*AppWindow.ai_chat.Session) void {
    launcherState().switch_model_target = @ptrCast(session);
}

// ============================================================================
// Split divider rendering
// ============================================================================

const SPLIT_DIVIDER_WIDTH = tab.SPLIT_DIVIDER_WIDTH;

/// Unfocused split opacity (default 0.7, configurable)
pub threadlocal var g_unfocused_split_opacity: f32 = 0.7;

/// Split divider color (null = use scrollbar style with alpha)
pub threadlocal var g_split_divider_color: ?[3]f32 = null;

const DebugLineRect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

pub const TransferCancelConfirmAction = overlay_keys.TransferCancelConfirmAction;

const SSH_CWD_HELP_URL = "https://github.com/xuzhougeng/wispterm#ssh-current-directory-for-downloads-and-uploads";
const update_prompt_model = @import("overlays/update_prompt_model.zig");
const UpdatePromptAction = update_prompt_model.UpdatePromptAction;
const md = @import("../markdown_text.zig");
const whats_new_model = @import("overlays/whats_new_model.zig");

pub const CloseConfirmVariant = confirm_modals.CloseConfirmVariant;

const WindowCloseConfirmLayout = struct {
    panel_x: f32,
    panel_top_px: f32,
    panel_w: f32,
    panel_h: f32,
    close_x: f32,
    close_top_px: f32,
    close_w: f32,
    close_h: f32,
    cancel_x: f32,
    cancel_top_px: f32,
    cancel_w: f32,
    cancel_h: f32,
};

const TransferCancelConfirmLayout = struct {
    panel_x: f32,
    panel_top_px: f32,
    panel_w: f32,
    panel_h: f32,
    interrupt_x: f32,
    interrupt_top_px: f32,
    interrupt_w: f32,
    interrupt_h: f32,
    keep_x: f32,
    keep_top_px: f32,
    keep_w: f32,
    keep_h: f32,
};

// ============================================================================
// Command center
// ============================================================================

const COMMAND_PALETTE_FILTER_MAX = command_palette_state.FILTER_MAX;

const THEME_OVERRIDE_KEYS = [_][]const u8{
    "background",
    "foreground",
    "cursor-color",
    "cursor-text",
    "selection-background",
    "selection-foreground",
    "palette",
};

const CommandAction = command_center_state.CommandAction;
const CommandEntry = command_center_state.CommandEntry;
const COMMAND_ENTRIES = command_center_state.command_entries;

const PaletteItem = union(enum) {
    command: usize,
    snippet: usize,
    ssh_profile: usize,
    recipe: usize,
    password: usize,
    tmux_profile: usize,
    ai_profile: usize,
    theme: usize,
};

// User-defined snippets: `<config-dir>/snippets/*.md`, parsed by command_registry
// (frontmatter name=title, description=detail, body=text sent to the active PTY).
// State lives in overlayState().snippets; reloaded each time the palette opens
// (see commandPaletteOpenWithMode).
fn snippetsState() *overlay_state.SnippetState {
    return &overlayState().snippets;
}

fn loadSnippets() void {
    const snippets = snippetsState();
    if (snippets.loaded) return;
    snippets.loaded = true;
    const allocator = AppWindow.g_allocator orelse return;
    const dir_path = platform_dirs.configDir(allocator) catch return;
    defer allocator.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(app_io.io(), dir_path, .{}) catch return;
    defer dir.close(app_io.io());
    snippets.items = command_registry.listCommands(allocator, dir, "snippets") catch &.{};
}

fn freeSnippets() void {
    const snippets = snippetsState();
    if (snippets.items.len == 0) return;
    const allocator = AppWindow.g_allocator orelse return;
    command_registry.freeCommandList(allocator, snippets.items);
    snippets.items = &.{};
}

// The snippet body is the exact bytes to send to the active session. Authors
// include a trailing newline when they want the command to run immediately;
// otherwise it is only inserted at the prompt for review. The caller
// (commandPaletteExecute*) has already closed the palette and the triggering
// keypress/click drives the repaint, so this only needs the PTY write.
fn sendSnippet(idx: usize) void {
    const items = snippetsState().items;
    if (idx >= items.len) return;
    AppWindow.input.writeTextToActivePty(items[idx].body);
}

const CommandPaletteMode = command_center_state.CommandPaletteMode;

/// Result-list capacity, decoupled from the 14-row render window: the list
/// scrolls (selection-follow + wheel) through everything the rebuild collects.
/// Sized for all commands + user snippets/profiles + a broad theme search.
const PALETTE_SCRATCH_CAP: usize = 512;
threadlocal var g_palette_scratch: [PALETTE_SCRATCH_CAP]PaletteItem = undefined;
threadlocal var g_palette_scratch_len: usize = 0;
threadlocal var g_command_palette_history_rows: []agent_history.Row = &.{};

// Palette animations: open fade/slide-in, close fade-out, and a highlight bar
// that slides between rows. Same time-based pattern as startup_shortcuts /
// copilot_edge_handle; anyOverlayActive keeps frames coming while these run.
const PALETTE_FADE_IN_MS: i64 = 140;
const PALETTE_FADE_OUT_MS: i64 = 100;
const PALETTE_HL_MS: i64 = 120;

/// All time-based overlay animation state (palette fade/slide/highlight plus
/// the per-overlay AutoFade table), aggregated into one global so the
/// global-state guard ceiling stays flat.
const OverlayAnim = struct {
    remote_key_copy_rect: ?DebugLineRect = null,
    remote_key_copied_until_ms: i64 = 0,
    palette_opened_at_ms: i64 = 0,
    palette_closing_at_ms: i64 = 0,
    hl_from: f32 = -1, // -1 = snap to target on next frame
    hl_target: f32 = -1,
    hl_start_ms: i64 = 0,
    auto_fades: [std.enums.values(AutoFadeId).len]AutoFade = @splat(.{}),
};
threadlocal var g_overlay_anim: OverlayAnim = .{};

fn animProgress(elapsed_ms: i64, duration_ms: i64) f32 {
    if (elapsed_ms <= 0) return 0;
    if (elapsed_ms >= duration_ms) return 1;
    return @as(f32, @floatFromInt(elapsed_ms)) / @as(f32, @floatFromInt(duration_ms));
}

fn easeOutCubic(t: f32) f32 {
    const u = 1.0 - t;
    return 1.0 - u * u * u;
}

fn paletteHighlightCurrent(now_ms: i64) f32 {
    const e = easeOutCubic(animProgress(now_ms - g_overlay_anim.hl_start_ms, PALETTE_HL_MS));
    return g_overlay_anim.hl_from + (g_overlay_anim.hl_target - g_overlay_anim.hl_from) * e;
}

/// Advance the highlight-bar animation toward `target` (a display-row index)
/// and return the current animated position.
fn paletteHighlightPos(now_ms: i64, target: f32) f32 {
    if (g_overlay_anim.hl_from < 0) {
        g_overlay_anim.hl_from = target;
        g_overlay_anim.hl_target = target;
        g_overlay_anim.hl_start_ms = now_ms;
        return target;
    }
    if (g_overlay_anim.hl_target != target) {
        g_overlay_anim.hl_from = paletteHighlightCurrent(now_ms);
        g_overlay_anim.hl_target = target;
        g_overlay_anim.hl_start_ms = now_ms;
    }
    return paletteHighlightCurrent(now_ms);
}

/// Draw the sliding selection highlight at its animated position. `target` is
/// the selected row's display index; geometry mirrors rowSlot.selected_fill.
fn drawPaletteHighlight(
    layout: CommandPaletteLayout,
    window_height: f32,
    text_h: f32,
    now_ms: i64,
    target: f32,
    color: [3]f32,
    alpha: f32,
) void {
    const slot0 = command_palette_layout.rowSlot(layout, window_height, 0, text_h);
    const pos = paletteHighlightPos(now_ms, target);
    const y = slot0.selected_fill.y - pos * layout.row_h;
    renderRoundedQuadAlpha(slot0.selected_fill.x, y, slot0.selected_fill.w, slot0.selected_fill.h, 5, color, alpha);
}

/// Frame-driven fade for overlay open/close transitions. Detects visibility
/// edges at render time — no open/close call-site hooks needed. The overlay's
/// render function feeds its visible flag to autoFade() every frame and draws
/// with the returned factor via ui_pipeline.g_ui_fade; anyOverlayActive polls
/// animating() so frames keep coming while a transition runs.
const AutoFade = struct {
    was_visible: bool = false,
    opened_at: i64 = 0,
    closing_at: i64 = 0,

    const IN_MS: i64 = 140;
    const OUT_MS: i64 = 100;

    /// Advance with this frame's visibility; returns the fade factor to draw
    /// with, or null when the overlay is fully hidden.
    fn frame(self: *AutoFade, visible: bool, now: i64) ?f32 {
        if (visible and !self.was_visible) {
            self.opened_at = now;
            self.closing_at = 0;
        } else if (!visible and self.was_visible) {
            self.closing_at = now;
        }
        self.was_visible = visible;
        if (visible) return easeOutCubic(animProgress(now - self.opened_at, IN_MS));
        if (self.closing_at != 0) {
            if (now - self.closing_at < OUT_MS)
                return 1.0 - animProgress(now - self.closing_at, OUT_MS);
            self.closing_at = 0;
        }
        return null;
    }

    fn animating(self: *const AutoFade, now: i64) bool {
        if (self.was_visible) return now - self.opened_at < IN_MS;
        return self.closing_at != 0 and now - self.closing_at < OUT_MS;
    }
};

const AutoFadeId = enum {
    session_launcher,
    settings_page,
    mcp_servers,
    jupyter_picker,
    copilot_picker,
    whats_new,
    window_close_confirm,
    restore_defaults_confirm,
    update_restart_confirm,
    integration_prompt,
    transfer_cancel_confirm,
};

/// Per-frame entry point for an overlay's open/close fade (see AutoFade).
fn autoFade(id: AutoFadeId, visible: bool) ?f32 {
    return g_overlay_anim.auto_fades[@backingInt(id)].frame(visible, app_io.milliTimestamp());
}

/// Whether a palette animation still needs per-frame repaints. Consulted by
/// anyOverlayActive; settles (returns false) once every animation finished.
fn commandPaletteAnimActive(now: i64) bool {
    const state = commandPaletteState();
    if (state.visible) {
        if (now - g_overlay_anim.palette_opened_at_ms < PALETTE_FADE_IN_MS) return true;
        if (g_overlay_anim.hl_from >= 0 and g_overlay_anim.hl_target != g_overlay_anim.hl_from and
            now - g_overlay_anim.hl_start_ms < PALETTE_HL_MS) return true;
        return false;
    }
    if (g_overlay_anim.palette_closing_at_ms != 0) {
        if (!state.isHistoryMode() and now - g_overlay_anim.palette_closing_at_ms < PALETTE_FADE_OUT_MS) return true;
        g_overlay_anim.palette_closing_at_ms = 0;
    }
    return false;
}

const CommandPaletteLayout = command_palette_layout.Layout;

pub fn commandPaletteVisible() bool {
    return commandPaletteState().visible;
}

fn commandPaletteIsHistoryMode() bool {
    return commandPaletteState().isHistoryMode();
}

fn commandPaletteSetMode(mode: CommandPaletteMode) void {
    var state = commandCenterStateSnapshot();
    state.commandPaletteSetMode(mode);
    commandCenterStateCommit(state);
}

fn commandPaletteOpenWithMode(mode: CommandPaletteMode) void {
    freeSnippets(); // re-read snippet files on each open so edits show without restart
    snippetsState().loaded = false;
    // Same for recipes: re-scan <config-dir>/recipes on each palette open.
    if (AppWindow.g_allocator) |alloc| recipe_ui.invalidateRecipeList(alloc);
    credential_store.invalidatePaletteList();
    if (!commandPaletteState().visible) {
        g_overlay_anim.palette_opened_at_ms = app_io.milliTimestamp();
        g_overlay_anim.palette_closing_at_ms = 0;
        g_overlay_anim.hl_from = -1;
    }
    var state = commandCenterStateSnapshot();
    state.commandPaletteOpenWithMode(mode);
    commandCenterStateCommit(state);
}

pub fn commandPaletteOpen() void {
    commandPaletteOpenWithMode(.commands);
}

pub fn commandPaletteClose() void {
    if (commandPaletteState().visible) g_overlay_anim.palette_closing_at_ms = app_io.milliTimestamp();
    var state = commandCenterStateSnapshot();
    state.commandPaletteClose();
    commandCenterStateCommit(state);
}

pub fn commandPaletteToggle() void {
    if (commandPaletteState().visible) {
        commandPaletteClose();
    } else {
        commandPaletteOpen();
    }
}

pub fn commandPaletteMove(delta: i32) void {
    if (commandPaletteIsHistoryMode()) return;
    commandPaletteState().moveSelection(delta, commandPaletteVisibleCount());
}

/// Mouse-wheel handling for the command center. The list scrolls by moving the
/// selection (which the view follows via commandPaletteFirstVisibleIndex),
/// matching the keyboard Up/Down model. Positive delta scrolls toward the top,
/// mirroring whatsNewHandleScroll(). Clamps at the ends so the wheel never wraps.
pub fn commandPaletteHandleScroll(delta_y: f64) void {
    if (!commandPaletteState().visible) return;
    const step: i32 = if (delta_y > 0) -1 else if (delta_y < 0) 1 else 0;
    if (step == 0) return;
    if (commandPaletteIsHistoryMode()) {
        commandPaletteMoveAgentHistory(step);
        return;
    }
    commandPaletteState().scrollSelection(step, commandPaletteVisibleCount());
}

pub fn commandPaletteAgentHistoryVisible() bool {
    return commandPaletteIsHistoryMode();
}

pub fn commandPaletteMoveAgentHistory(delta: i32) void {
    commandPaletteSyncAgentHistoryRows();
    var view = buildHistoryView() orelse {
        var state0 = commandCenterStateSnapshot();
        state0.commandPaletteMoveAgentHistory(delta, g_command_palette_history_rows.len);
        commandCenterStateCommit(state0);
        return;
    };
    defer view.deinit(AppWindow.g_allocator.?);
    var state = commandCenterStateSnapshot();
    state.commandPaletteMoveAgentHistory(delta, view.rowCount());
    commandCenterStateCommit(state);
}

pub fn commandPaletteCycleHistorySource() void {
    var state = commandCenterStateSnapshot();
    state.commandPaletteCycleHistorySource();
    commandCenterStateCommit(state);
}

pub fn commandPaletteDeleteSelectedAgentHistory() bool {
    if (!commandPaletteIsHistoryMode()) return false;
    commandPaletteSyncAgentHistoryRows();
    var view = buildHistoryView() orelse return false;
    defer view.deinit(AppWindow.g_allocator.?);
    const state = commandCenterStateSnapshot();
    const ord = state.commandPaletteSelectedAgentHistoryIndex(view.rowCount()) orelse return false;
    const orig = view.filtered[ord];
    return commandPaletteDeleteAgentHistoryIndex(orig);
}

pub fn commandPaletteOpenConversationCenter() void {
    commandPaletteClose();
    _ = AppWindow.spawnConversationCenterTab();
}

pub fn commandPaletteLeaveAgentHistory() void {
    if (!commandPaletteIsHistoryMode()) return;
    var state = commandCenterStateSnapshot();
    state.commandPaletteLeaveAgentHistory();
    commandCenterStateCommit(state);
}

fn sessionsMode() bool {
    return commandPaletteState().mode == .agent_sessions;
}

const session_palette = @import("overlays/session_palette.zig");

pub fn refreshAgentSessions(reset: bool) AppWindow.UiEffect {
    const state = overlayState();
    return session_palette.refresh(&state.agent_sessions, &state.command_palette, state.command_host.collect_sessions, reset);
}

pub fn commandPaletteBackspace() void {
    commandPaletteState().backspaceFilter(commandPaletteVisibleCount());
    _ = refreshAgentSessions(true);
}

pub fn commandPaletteClearFilter() void {
    commandPaletteState().clearFilter(commandPaletteVisibleCount());
    _ = refreshAgentSessions(true);
}

pub fn commandPaletteInsertChar(codepoint: u21) void {
    commandPaletteState().insertChar(codepoint, commandPaletteVisibleCount());
    _ = refreshAgentSessions(true);
}

pub fn commandPaletteExecuteSelected() void {
    if (sessionsMode()) {
        const target = overlayState().agent_sessions.selected(commandPaletteState().selected) orelse return;
        const focus = overlayState().command_host.focus_session orelse return;
        commandPaletteClose();
        if (!focus(target)) showStatusToast(i18n.s().sessions_gone);
        return;
    }
    if (commandPaletteIsHistoryMode()) {
        _ = commandPaletteActivateSelectedAgentHistory();
        return;
    }
    rebuildPaletteScratch();
    if (g_palette_scratch_len == 0) return;
    const selected = commandPaletteState().selected;
    if (selected >= g_palette_scratch_len) return;
    const item = g_palette_scratch[selected];
    commandPaletteClose();
    executePaletteItem(item);
}

pub fn commandPaletteExecuteAt(xpos: f64, ypos: f64, window_width: f32, window_height: f32, top_offset: f32) bool {
    if (commandPaletteIsHistoryMode()) {
        if (commandPaletteHistoryOpenCenterHit(xpos, ypos, window_width, window_height, top_offset)) {
            commandPaletteOpenConversationCenter();
            return true;
        }
        commandPaletteSyncAgentHistoryRows();
        const row_idx = commandPaletteHistoryHitTestIndex(xpos, ypos, window_width, window_height, top_offset) orelse
            return commandPaletteContainsPoint(xpos, ypos, window_width, window_height, top_offset);
        _ = commandPaletteActivateAgentHistoryRow(row_idx);
        return true;
    }
    const index = commandPaletteHitTest(xpos, ypos, window_width, window_height, top_offset) orelse return false;
    if (sessionsMode()) {
        const hit = overlayState().agent_sessions.item(index) orelse return true;
        if (hit == .session) {
            commandPaletteState().selected = hit.session.index;
            commandPaletteExecuteSelected();
        }
        return true;
    }
    rebuildPaletteScratch();
    if (index >= g_palette_scratch_len) return false;
    const item = g_palette_scratch[index];
    commandPaletteClose();
    executePaletteItem(item);
    return true;
}

pub fn commandPaletteContainsPoint(xpos: f64, ypos: f64, window_width: f32, window_height: f32, top_offset: f32) bool {
    const layout = commandPaletteLayout(window_width, window_height, top_offset);
    const x: f32 = @floatCast(xpos);
    const y: f32 = @floatCast(ypos);
    return x >= layout.box_x and x <= layout.box_x + layout.box_w and
        y >= layout.box_top_px and y <= layout.box_top_px + layout.box_h;
}

pub fn closeConfirmOpen(action: close_confirm.PendingClose, variant: CloseConfirmVariant) void {
    confirmState().openCloseConfirm(action, variant);
}

pub fn windowCloseConfirmClose() void {
    confirmState().closeWindowConfirm();
}

fn executeCloseKeyAction(action: confirm_modals.CloseKeyAction) void {
    switch (action) {
        .none => {},
        .close_window => AppWindow.requestGracefulClose(),
        .close_focused_split => AppWindow.closeFocusedSplit(),
        .close_tab => |idx| AppWindow.closeTab(idx),
    }
}

pub fn windowCloseConfirmVisible() bool {
    return confirmState().window_close_visible;
}

pub fn windowCloseConfirmHandleKey(ev: input_key.KeyEvent) AppWindow.UiEffect {
    if (!windowCloseConfirmVisible()) return .none;
    executeCloseKeyAction(confirmState().handleWindowCloseKey(ev));
    return .repaint;
}

pub fn windowCloseConfirmExecuteAt(xpos: f64, ypos: f64, window_width: f32, window_height: f32) bool {
    if (!windowCloseConfirmVisible()) return false;
    const layout = windowCloseConfirmLayout(window_width, window_height);
    if (pointInTopRect(xpos, ypos, layout.close_x, layout.close_top_px, layout.close_w, layout.close_h)) {
        executeCloseKeyAction(confirmState().confirmClose());
        return true;
    }
    if (pointInTopRect(xpos, ypos, layout.cancel_x, layout.cancel_top_px, layout.cancel_w, layout.cancel_h)) {
        windowCloseConfirmClose();
        return true;
    }
    return pointInTopRect(xpos, ypos, layout.panel_x, layout.panel_top_px, layout.panel_w, layout.panel_h);
}

pub fn updateRestartConfirmOpen() void {
    confirmState().openUpdateRestart();
}

pub fn updateRestartConfirmClose() void {
    confirmState().closeUpdateRestart();
}

pub fn updateRestartConfirmVisible() bool {
    return confirmState().update_restart_visible;
}

/// Restart into the staged update. The swap and the wait for the new version
/// run on the updater's worker; AppWindow quits once it reports `.quit`.
fn updateRestartConfirmApply() void {
    updateRestartConfirmClose();
    const app = AppWindow.g_app orelse return;
    if (app.requestInPlaceRestart()) {
        showStatusToast(i18n.s().update_restarting);
    } else {
        showStatusToast(i18n.s().update_restart_failed);
    }
}

pub fn updateRestartConfirmHandleKey(ev: input_key.KeyEvent) AppWindow.UiEffect {
    if (!updateRestartConfirmVisible()) return .none;
    switch (confirmState().handleUpdateRestartKey(ev)) {
        .apply => updateRestartConfirmApply(),
        .cancel, .none => {},
    }
    return .repaint;
}

/// Mouse handling for the update-restart dialog (same geometry as the
/// window-close dialog). True when the click was consumed.
pub fn updateRestartConfirmExecuteAt(xpos: f64, ypos: f64, window_width: f32, window_height: f32) bool {
    if (!updateRestartConfirmVisible()) return false;
    const layout = windowCloseConfirmLayout(window_width, window_height);
    if (pointInTopRect(xpos, ypos, layout.close_x, layout.close_top_px, layout.close_w, layout.close_h)) {
        updateRestartConfirmApply();
        return true;
    }
    if (pointInTopRect(xpos, ypos, layout.cancel_x, layout.cancel_top_px, layout.cancel_w, layout.cancel_h)) {
        updateRestartConfirmClose();
        return true;
    }
    return pointInTopRect(xpos, ypos, layout.panel_x, layout.panel_top_px, layout.panel_w, layout.panel_h);
}

pub fn restoreDefaultsConfirmOpen() void {
    confirmState().openRestoreDefaults();
}

pub fn restoreDefaultsConfirmClose() void {
    confirmState().closeRestoreDefaults();
}

pub fn restoreDefaultsConfirmVisible() bool {
    return confirmState().restore_defaults_visible;
}

/// Reset the settings-page keys to their defaults, then refresh the live config
/// so the settings page reflects the change immediately, and close the dialog.
fn restoreDefaultsConfirmApply() void {
    const allocator = AppWindow.g_allocator orelse {
        restoreDefaultsConfirmClose();
        return;
    };
    Config.resetSettingsToDefaults(allocator) catch {};
    settingsPageReloadCfg();
    restoreDefaultsConfirmClose();
}

pub fn restoreDefaultsConfirmHandleKey(ev: input_key.KeyEvent) AppWindow.UiEffect {
    if (!restoreDefaultsConfirmVisible()) return .none;
    switch (confirmState().handleRestoreDefaultsKey(ev)) {
        .apply => restoreDefaultsConfirmApply(),
        .cancel, .none => {},
    }
    return .repaint;
}

/// Mouse handling for the restore-defaults dialog. Returns true when the click
/// was consumed (a button or anywhere inside the panel), mirroring
/// windowCloseConfirmExecuteAt so clicks never fall through to the settings page.
pub fn restoreDefaultsConfirmExecuteAt(xpos: f64, ypos: f64, window_width: f32, window_height: f32) bool {
    if (!restoreDefaultsConfirmVisible()) return false;
    const layout = windowCloseConfirmLayout(window_width, window_height);
    if (pointInTopRect(xpos, ypos, layout.close_x, layout.close_top_px, layout.close_w, layout.close_h)) {
        restoreDefaultsConfirmApply();
        return true;
    }
    if (pointInTopRect(xpos, ypos, layout.cancel_x, layout.cancel_top_px, layout.cancel_w, layout.cancel_h)) {
        restoreDefaultsConfirmClose();
        return true;
    }
    return pointInTopRect(xpos, ypos, layout.panel_x, layout.panel_top_px, layout.panel_w, layout.panel_h);
}

pub fn integrationPromptOpen() void {
    integrationPromptState().scroll = 0;
    integrationPromptState().visible = true;
}

pub fn integrationPromptClose() void {
    integrationPromptState().visible = false;
}

pub fn integrationPromptVisible() bool {
    return integrationPromptState().visible;
}

fn copyIntegrationPrompt() void {
    if (AppWindow.input.copyTextToClipboard(agent_integration_prompt.promptText())) {
        integrationPromptCopySucceeded();
    } else {
        showStatusToast("Copy failed; select the prompt text manually");
    }
}

fn integrationPromptCopySucceeded() void {
    showStatusToast("Integration prompt copied");
    integrationPromptClose();
}

pub fn integrationPromptHandleKey(ev: input_key.KeyEvent) void {
    if (!integrationPromptState().visible) return;
    switch (ev.key) {
        .escape => integrationPromptClose(),
        .enter => copyIntegrationPrompt(),
        .page_up => integrationPromptState().scroll -= 8,
        .page_down => integrationPromptState().scroll += 8,
        .arrow_up => integrationPromptState().scroll -= 1,
        .arrow_down => integrationPromptState().scroll += 1,
        .home => integrationPromptState().scroll = 0,
        .end => integrationPromptState().scroll = std.math.maxInt(i32),
        else => {},
    }
}

pub fn integrationPromptHandleScroll(delta_y: f64) void {
    if (!integrationPromptState().visible) return;
    integrationPromptState().scroll += if (delta_y > 0) @as(i64, -3) else 3;
}

pub fn integrationPromptExecuteAt(xpos: f64, ypos: f64, window_width: f32, window_height: f32) bool {
    if (!integrationPromptState().visible) return false;
    const layout = integrationPromptLayout(window_width, window_height);
    if (pointInTopRect(xpos, ypos, layout.close_x, layout.close_top_px, layout.close_w, layout.close_h)) {
        copyIntegrationPrompt();
        return true;
    }
    if (pointInTopRect(xpos, ypos, layout.cancel_x, layout.cancel_top_px, layout.cancel_w, layout.cancel_h)) {
        integrationPromptClose();
        return true;
    }
    if (pointInTopRect(xpos, ypos, layout.panel_x, layout.panel_top_px, layout.panel_w, layout.panel_h)) return true;
    integrationPromptClose();
    return true;
}

pub fn transferCancelConfirmOpen() void {
    confirmState().openTransferCancel();
}

pub fn transferCancelConfirmClose() void {
    confirmState().closeTransferCancel();
}

pub fn transferCancelConfirmVisible() bool {
    return confirmState().transfer_cancel_visible;
}

pub const TransferCancelKeyResult = struct {
    action: TransferCancelConfirmAction = .none,
    effect: AppWindow.UiEffect = .none,
};

pub fn transferCancelConfirmHandleKeyEffect(ev: input_key.KeyEvent) TransferCancelKeyResult {
    if (!transferCancelConfirmVisible()) return .{};
    const action = confirmState().handleTransferCancelKey(ev);
    return .{ .action = action, .effect = .repaint };
}

pub fn transferCancelConfirmHandleKey(ev: input_key.KeyEvent) TransferCancelConfirmAction {
    return transferCancelConfirmHandleKeyEffect(ev).action;
}

pub fn transferCancelConfirmExecuteAt(xpos: f64, ypos: f64, window_width: f32, window_height: f32) TransferCancelConfirmAction {
    if (!transferCancelConfirmVisible()) return .none;
    const layout = transferCancelConfirmLayout(window_width, window_height);
    if (pointInTopRect(xpos, ypos, layout.interrupt_x, layout.interrupt_top_px, layout.interrupt_w, layout.interrupt_h)) {
        transferCancelConfirmClose();
        return .interrupt;
    }
    if (pointInTopRect(xpos, ypos, layout.keep_x, layout.keep_top_px, layout.keep_w, layout.keep_h)) {
        transferCancelConfirmClose();
        return .keep;
    }
    if (pointInTopRect(xpos, ypos, layout.panel_x, layout.panel_top_px, layout.panel_w, layout.panel_h)) return .none;
    transferCancelConfirmClose();
    return .keep;
}

fn transferCancelConfirmLayoutForTest(window_width: f32, window_height: f32) TransferCancelConfirmLayout {
    return transferCancelConfirmLayout(window_width, window_height);
}

fn transferCancelConfirmExecuteAtForTest(xpos: f32, ypos: f32, window_width: f32, window_height: f32) TransferCancelConfirmAction {
    return transferCancelConfirmExecuteAt(xpos, ypos, window_width, window_height);
}

fn executeCommand(action: CommandAction) void {
    switch (action) {
        .new_tab => sessionLauncherOpenFromCommandPalette(),
        .load_openssh_config => loadOpenSshConfigDefault(),
        .new_agent => openDefaultAgentSessionFromCommandCenter(),
        .toggle_ai_copilot => AppWindow.toggleAiCopilot(),
        .send_to_copilot => _ = AppWindow.sendSelectionToCopilot(),
        .manage_ai_profiles => openAiListFromCommandPalette(),
        .manage_mcp_servers => openMcpServersFromCommandPalette(),
        .select_agent_history => commandPaletteOpenAgentHistory(),
        .agent_sessions => {
            commandPaletteOpenWithMode(.agent_sessions);
            _ = refreshAgentSessions(true);
        },
        .undo_close => if (overlayState().command_host.undo_close) |undo| undo(),
        .fork_session => AppWindow.forkActiveAiChatSession(null),
        .split_right => AppWindow.splitFocused(.right),
        .split_down => AppWindow.splitFocused(.down),
        .split_left => AppWindow.splitFocused(.left),
        .split_up => AppWindow.splitFocused(.up),
        .focus_previous => _ = AppWindow.gotoSplit(.previous_wrapped),
        .focus_next => _ = AppWindow.gotoSplit(.next_wrapped),
        .equalize_splits => AppWindow.equalizeSplits(),
        .transpose_split => _ = AppWindow.transposeSplits(),
        .close_split_or_tab => AppWindow.input.closePanelOrTab(),
        .toggle_sidebar => AppWindow.input.toggleSidebar(),
        .toggle_file_explorer => AppWindow.input.toggleFileExplorer(),
        .toggle_ssh_latency => if (overlayState().command_host.toggle_ssh_latency) |toggle| toggle(),
        .toggle_browser_panel => AppWindow.input.toggleBrowserPanel(),
        .open_jupyter_panel => AppWindow.input.openJupyterPanel(),
        .toggle_quake => AppWindow.toggleQuakeVisibility(),
        .open_settings => settingsPageOpen(),
        .show_shortcuts => startupShortcutsShow(),
        .open_config => if (AppWindow.g_allocator) |alloc| Config.openConfigInEditor(alloc),
        .font_size_decrease => AppWindow.input.adjustFontSize(-1),
        .font_size_increase => AppWindow.input.adjustFontSize(1),
        .toggle_maximize => AppWindow.input.toggleMaximize(),
        .copy_remote_key => {
            _ = AppWindow.input.copyRemoteSessionKeyToClipboard();
        },
        .connect_wechat => connectWeixinDirect(),
        .start_wechat => startWeixinDirect(),
        .stop_wechat => stopWeixinDirect(),
        .wechat_status => showWeixinDirectStatus(),
        .unbind_wechat => unbindWeixinDirect(),
        .configure_feishu => openFeishuConfigForm(),
        .quick_configure_ai => openQuickAiForm(),
        .export_ai_chat_markdown => AppWindow.exportActiveAiChatMarkdown(.full),
        .export_ai_chat_markdown_clean => AppWindow.exportActiveAiChatMarkdown(.clean),
        .show_version => showVersionToast(),
        .check_for_updates => {
            showUpdateCheckingToast();
            if (AppWindow.g_app) |app| app.requestManualUpdateCheck();
        },
        .download_update => {
            if (AppWindow.g_app) |app| {
                if (app.hasDownloadableUpdate()) {
                    showUpdatePrompt(.{ .state = .downloading }, .none);
                    app.requestUpdateDownload();
                } else {
                    showUpdateDownloadUnavailableToast();
                }
            } else {
                showUpdateDownloadUnavailableToast();
            }
        },
        .install_update => {
            if (AppWindow.g_app) |app| {
                if (!app.requestUpdateInstall()) showUpdatePrompt(.{ .state = .downloaded }, .none);
            } else {
                showUpdateDownloadUnavailableToast();
            }
        },
        .open_latest_release => openLatestRelease(),
        .show_whats_new => showWhatsNew(),
        .show_integration_prompt => integrationPromptOpen(),
        .open_memory_center => {
            _ = AppWindow.spawnMemoryCenterTab();
        },
        .open_conversation_center => {
            _ = AppWindow.spawnConversationCenterTab();
        },
        .open_skill_center => {
            _ = AppWindow.spawnSkillCenterTab();
        },
        .open_port_forwarding => {
            _ = AppWindow.spawnPortForwardingTab();
        },
        .split_preview => {
            if (AppWindow.g_allocator) |gpa| {
                // Focus the new (empty) preview so Ctrl+Shift+W closes it.
                if (AppWindow.tab.splitIntoPreview(gpa)) |pane| {
                    _ = AppWindow.tab.focusPreviewPane(pane);
                }
                AppWindow.applyUiEffect(.repaint);
            }
        },
        .run_memory_digest_now => {
            _ = AppWindow.runMemoryDigestNow();
        },
        .show_prompt_queue => {
            if (AppWindow.activeAiChat() orelse AppWindow.activeCopilotSessionForInput()) |session| {
                session.togglePromptQueuePanel();
                AppWindow.applyUiEffect(.repaint);
            } else {
                showStatusToast("No active AI session");
            }
        },
        .clear_prompt_queue => {
            if (AppWindow.activeAiChat() orelse AppWindow.activeCopilotSessionForInput()) |session| {
                const cleared = session.clearPromptQueue();
                var msg_buf: [48]u8 = undefined;
                const msg = std.mem.print(&msg_buf, "Cleared {d} queued prompt(s)", .{cleared}) catch "Prompt queue cleared";
                showStatusToast(msg);
            } else {
                showStatusToast("No active AI session");
            }
        },
        .star_repo => openRepoStar(),
        .save_workspace_recipe => openRecipeForm(),
        .pair_controlling_device => openPairForm(.controller),
        .add_remote_device => openPairForm(.device),
        .open_recipe => showStatusToast(i18n.s().toast_recipe_open_hint),
        .open_password_store => _ = AppWindow.openPasswordStoreTab(),
        .open_sync => _ = AppWindow.openSyncTab(),
        .sync_now => syncNowFromCommand(),
        .import_recipe => {
            if (AppWindow.g_allocator) |alloc| AppWindow.importWorkspaceRecipeFromFile(alloc);
        },
        .export_recipe => {
            if (AppWindow.g_allocator) |alloc| AppWindow.exportCurrentWorkspaceRecipe(alloc);
        },
    }
}

pub fn openRepoStar() void {
    const allocator = AppWindow.g_allocator orelse return;
    _ = platform_open_url.open(allocator, .{ .url = update_check.repo_url });
}

fn activeWeixinController() ?*weixin_qr_panel.Controller {
    const app = AppWindow.g_app orelse return null;
    return app.weixin_controller;
}

fn connectWeixinDirect() void {
    const allocator = AppWindow.g_allocator orelse std.heap.page_allocator;
    const controller = activeWeixinController() orelse {
        showStatusToast(i18n.s().toast_enable_weixin_first);
        return;
    };
    weixin_qr_panel.start(allocator, controller) catch {
        showStatusToast(i18n.s().toast_wechat_login_failed);
        return;
    };
    AppWindow.applyUiEffect(.{ .needs_rebuild = true });
}

fn startWeixinDirect() void {
    const controller = activeWeixinController() orelse {
        showStatusToast(i18n.s().toast_enable_weixin_first);
        return;
    };
    const before = controller.statusSnapshot();
    if (before.running) {
        showStatusToast(i18n.s().toast_wechat_poller_already_running);
        return;
    }
    controller.start() catch |err| {
        std.debug.print("weixin direct start failed from command palette: {}\n", .{err});
        showStatusToast(i18n.s().toast_wechat_start_failed);
        return;
    };
    const after = controller.statusSnapshot();
    if (after.running) {
        showStatusToast(i18n.s().toast_wechat_poller_started);
    } else if (after.has_token) {
        showStatusToast(i18n.s().toast_wechat_binding_saved_stopped);
    } else {
        showStatusToast(i18n.s().toast_wechat_not_connected);
    }
}

fn stopWeixinDirect() void {
    const controller = activeWeixinController() orelse {
        showStatusToast(i18n.s().toast_wechat_not_active);
        return;
    };
    const before = controller.statusSnapshot();
    if (!before.running and !before.has_token and !before.login_active) {
        showStatusToast(i18n.s().toast_wechat_not_connected);
        return;
    }
    controller.stop();
    if (before.running) {
        showStatusToast(i18n.s().toast_wechat_poller_stopped);
    } else if (before.login_active) {
        showStatusToast(i18n.s().toast_wechat_login_waiting);
    } else {
        showStatusToast(i18n.s().toast_wechat_poller_already_stopped);
    }
}

fn showWeixinDirectStatus() void {
    const controller = activeWeixinController() orelse {
        showStatusToast(i18n.s().toast_wechat_direct_disabled);
        return;
    };
    const s = controller.statusSnapshot();
    var buf: [64]u8 = undefined;
    const msg = weixinStatusMessage(&buf, s);
    showStatusToast(msg);
}

fn weixinStatusMessage(buf: []u8, s: weixin_qr_panel.Controller.Status) []const u8 {
    if (s.login_active) {
        return std.mem.print(buf, "WeChat login: {s}", .{weixinLoginStatusName(s.login_status)}) catch "WeChat login active";
    }
    if (s.running) {
        return std.mem.print(buf, "WeChat running (owner={s}, bot={s})", .{ yesNo(s.has_owner), yesNo(s.has_bot_id) }) catch "WeChat running";
    }
    if (s.has_token) return "WeChat stopped (binding saved)";
    return "WeChat not connected";
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

fn weixinLoginStatusName(status: weixin_types.QrStatusKind) []const u8 {
    return switch (status) {
        .wait => "waiting",
        .scaned => "scanned",
        .confirmed => "confirmed",
        .expired => "expired",
        .unknown => "unknown",
    };
}

fn unbindWeixinDirect() void {
    const controller = activeWeixinController() orelse {
        showStatusToast(i18n.s().toast_wechat_not_active);
        return;
    };
    controller.unbind() catch {
        showStatusToast(i18n.s().toast_wechat_unbind_failed);
        return;
    };
    weixin_qr_panel.close();
    showStatusToast(i18n.s().toast_wechat_unbound);
}

pub fn weixinQrPanelHandleAction(action: weixin_qr_panel.Action) void {
    switch (action) {
        .none => {},
        .close => {
            if (weixin_qr_panel.controller()) |controller| controller.cancelLogin();
            weixin_qr_panel.close();
            AppWindow.applyUiEffect(.repaint);
        },
        .retry => {
            const allocator = AppWindow.g_allocator orelse std.heap.page_allocator;
            const controller = weixin_qr_panel.controller() orelse activeWeixinController() orelse {
                showStatusToast(i18n.s().toast_wechat_not_active);
                return;
            };
            weixin_qr_panel.start(allocator, controller) catch {
                showStatusToast(i18n.s().toast_wechat_login_failed);
                return;
            };
            AppWindow.applyUiEffect(.repaint);
        },
        .unbind => unbindWeixinDirect(),
    }
}

pub fn commandPaletteOpenAgentHistory() void {
    var state = commandCenterStateSnapshot();
    state.commandPaletteOpenAgentHistory();
    commandCenterStateCommit(state);
    commandPaletteRefreshAgentHistoryRows();
}

fn commandPaletteFilter() []const u8 {
    return commandPaletteState().filterSlice();
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return command_palette_model.containsIgnoreCase(haystack, needle);
}

fn commandEntryMatches(entry: CommandEntry) bool {
    const filter = commandPaletteFilter();
    if (filter.len == 0) return true;
    return commandEntryTitleMatches(entry, filter) or commandEntrySecondaryMatches(entry, filter);
}

fn commandEntryTitleMatches(entry: CommandEntry, filter: []const u8) bool {
    // Match the English source title always (so e.g. typing "settings" finds 设置),
    // plus the localized title (so 中文 search works too).
    if (containsIgnoreCase(entry.title, filter)) return true;
    if (i18n.commandTitle(entry.action)) |localized| {
        if (containsIgnoreCase(localized, filter)) return true;
    }
    return false;
}

fn commandEntrySecondaryMatches(entry: CommandEntry, filter: []const u8) bool {
    var shortcut_buf: [64]u8 = undefined;
    if (containsIgnoreCase(entry.detail, filter)) return true;
    if (i18n.commandDetail(entry.action)) |localized| {
        if (containsIgnoreCase(localized, filter)) return true;
    }
    return containsIgnoreCase(commandEntryShortcut(entry, &shortcut_buf), filter);
}

test "tmuxSessionName sanitizes a profile name to a tmux-safe session name" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("wispterm-NGS00", tmuxSessionName(&buf, "NGS00"));
    try std.testing.expectEqualStrings("wispterm-prod_db_1", tmuxSessionName(&buf, "prod.db:1"));
    try std.testing.expectEqualStrings("wispterm-a_b_c", tmuxSessionName(&buf, "a b\tc"));
    try std.testing.expectEqualStrings("wispterm", tmuxSessionName(&buf, ""));
}

test "command palette filter accepts UTF-8 CJK and backspaces whole codepoints" {
    commandPaletteClearFilter();
    defer commandPaletteClearFilter();
    commandPaletteInsertChar('a'); // ASCII (1 byte)
    commandPaletteInsertChar(0x8BBE); // 设 (3 bytes)
    commandPaletteInsertChar(0x7F6E); // 置 (3 bytes)
    try std.testing.expectEqualStrings("a设置", commandPaletteFilter());
    commandPaletteBackspace(); // removes 置 as one codepoint, not one byte
    try std.testing.expectEqualStrings("a设", commandPaletteFilter());
    commandPaletteBackspace();
    try std.testing.expectEqualStrings("a", commandPaletteFilter());
    commandPaletteBackspace();
    try std.testing.expectEqualStrings("", commandPaletteFilter());
}

test "command palette matches English source even when title is localized" {
    defer i18n.setLang(.en);
    const entry = CommandEntry{
        .title = "Settings",
        .detail = "Open the settings page",
        .shortcut = "",
        .action = .open_settings,
    };
    i18n.setLang(.zh_CN);
    try std.testing.expect(commandEntryTitleMatches(entry, "settings")); // English finds the zh-labeled command
    try std.testing.expect(commandEntryTitleMatches(entry, "设置")); // Chinese also matches
    try std.testing.expect(!commandEntryTitleMatches(entry, "zzz"));
    i18n.setLang(.en);
    try std.testing.expect(commandEntryTitleMatches(entry, "Settings"));
    try std.testing.expect(!commandEntryTitleMatches(entry, "设置")); // no localized title under en
}

fn setCommandPaletteFilterForTest(filter: []const u8) void {
    commandPaletteState().setFilterForTest(filter);
}

fn paletteContainsSshProfileForTest(profile_idx: usize) bool {
    for (g_palette_scratch[0..g_palette_scratch_len]) |item| {
        switch (item) {
            .ssh_profile => |idx| {
                if (idx == profile_idx) return true;
            },
            else => {},
        }
    }
    return false;
}

fn paletteContainsTmuxProfileForTest(profile_idx: usize) bool {
    for (g_palette_scratch[0..g_palette_scratch_len]) |item| {
        switch (item) {
            .tmux_profile => |idx| {
                if (idx == profile_idx) return true;
            },
            else => {},
        }
    }
    return false;
}

fn paletteContainsSnippetForTest(snippet_idx: usize) bool {
    for (g_palette_scratch[0..g_palette_scratch_len]) |item| {
        switch (item) {
            .snippet => |idx| {
                if (idx == snippet_idx) return true;
            },
            else => {},
        }
    }
    return false;
}

test "command palette surfaces user snippets and filters them by name/description" {
    const previous_palette = commandPaletteState().*;
    const previous_scratch_len = g_palette_scratch_len;
    const previous_snippets = snippetsState().items;
    const previous_snippets_loaded = snippetsState().loaded;
    const previous_ssh_loaded = sshState().profiles_loaded;
    const previous_ai_loaded = assistantProfiles().profiles_loaded;
    defer {
        commandPaletteState().* = previous_palette;
        g_palette_scratch_len = previous_scratch_len;
        snippetsState().items = previous_snippets;
        snippetsState().loaded = previous_snippets_loaded;
        sshState().profiles_loaded = previous_ssh_loaded;
        assistantProfiles().profiles_loaded = previous_ai_loaded;
    }

    var snippets = [_]command_registry.CustomCommand{
        .{ .name = @constCast("deploy"), .description = @constCast("ship to prod"), .action = null, .body = @constCast("make deploy\n") },
        .{ .name = @constCast("logs"), .description = @constCast("tail server logs"), .action = null, .body = @constCast("tail -f app.log\n") },
    };
    commandPaletteState().mode = .commands;
    snippetsState().items = &snippets;
    snippetsState().loaded = true; // prevent loadSnippets from re-reading disk over our fixtures
    sshState().profiles_loaded = true;
    assistantProfiles().profiles_loaded = true;

    // Empty filter lists the user's snippets after the built-in commands
    // (the list scrolls past the render window; themes stay search-only).
    setCommandPaletteFilterForTest("");
    rebuildPaletteScratch();
    try std.testing.expect(paletteContainsSnippetForTest(0));
    try std.testing.expect(paletteContainsSnippetForTest(1));

    // Name match.
    setCommandPaletteFilterForTest("deploy");
    rebuildPaletteScratch();
    try std.testing.expect(paletteContainsSnippetForTest(0));
    try std.testing.expect(!paletteContainsSnippetForTest(1));

    // Description match (filter absent from the name).
    setCommandPaletteFilterForTest("server");
    rebuildPaletteScratch();
    try std.testing.expect(!paletteContainsSnippetForTest(0));
    try std.testing.expect(paletteContainsSnippetForTest(1));
}

test "command palette includes tmux profile actions for SSH profile search" {
    const previous_state = commandPaletteState().*;
    const previous_scratch_len = g_palette_scratch_len;
    const previous_ssh_loaded = sshState().profiles_loaded;
    const previous_ssh_count = sshState().profile_count;
    var previous_ssh_profiles: [SSH_PROFILE_MAX]SshProfile = undefined;
    if (previous_ssh_count > 0) @memcpy(previous_ssh_profiles[0..previous_ssh_count], sshState().profiles[0..previous_ssh_count]);
    const previous_ai_loaded = assistantProfiles().profiles_loaded;
    const previous_ai_count = assistantProfiles().profile_count;
    var previous_ai_profiles: [AI_PROFILE_MAX]AiProfile = undefined;
    if (previous_ai_count > 0) @memcpy(previous_ai_profiles[0..previous_ai_count], assistantProfiles().profiles[0..previous_ai_count]);
    defer {
        commandPaletteState().* = previous_state;
        g_palette_scratch_len = previous_scratch_len;
        sshState().profiles_loaded = previous_ssh_loaded;
        sshState().profile_count = previous_ssh_count;
        if (previous_ssh_count > 0) @memcpy(sshState().profiles[0..previous_ssh_count], previous_ssh_profiles[0..previous_ssh_count]);
        assistantProfiles().profiles_loaded = previous_ai_loaded;
        assistantProfiles().profile_count = previous_ai_count;
        if (previous_ai_count > 0) @memcpy(assistantProfiles().profiles[0..previous_ai_count], previous_ai_profiles[0..previous_ai_count]);
    }

    commandPaletteState().mode = .commands;
    sshState().profiles_loaded = true;
    sshState().profile_count = 2;
    sshState().profiles[0] = makeSshProfile("CPU2", "10.0.0.1", "user", "22");
    sshState().profiles[1] = makeSshProfile("GPU", "10.0.0.2", "user", "22");
    assistantProfiles().profiles_loaded = true;
    assistantProfiles().profile_count = 0;

    setCommandPaletteFilterForTest("CPU");
    rebuildPaletteScratch();
    try std.testing.expect(paletteContainsSshProfileForTest(0));
    try std.testing.expect(paletteContainsTmuxProfileForTest(0));
    try std.testing.expect(!paletteContainsTmuxProfileForTest(1));

    setCommandPaletteFilterForTest("tmux");
    rebuildPaletteScratch();
    try std.testing.expect(paletteContainsTmuxProfileForTest(0));
    try std.testing.expect(paletteContainsTmuxProfileForTest(1));
}

fn commandEntryKeybindAction(action: CommandAction) ?keybind.Action {
    return switch (action) {
        .new_tab => .new_session,
        .toggle_ai_copilot => .toggle_ai_copilot,
        .send_to_copilot => .send_to_copilot,
        .split_right => .split_right,
        .split_down => .split_down,
        .focus_previous => .focus_previous,
        .focus_next => .focus_next,
        .equalize_splits => .equalize_splits,
        .transpose_split => .transpose_split,
        .close_split_or_tab => .close_panel_or_tab,
        .undo_close => .undo_close,
        .toggle_sidebar => .toggle_sidebar,
        .toggle_file_explorer => .toggle_file_explorer,
        .toggle_quake => .toggle_quake,
        .open_settings => .open_settings,
        .open_config => .open_config,
        .font_size_decrease => .font_size_decrease,
        .font_size_increase => .font_size_increase,
        .toggle_maximize => .toggle_maximize,
        else => null,
    };
}

fn commandEntryShortcut(entry: CommandEntry, buf: []u8) []const u8 {
    if (entry.action == .toggle_ssh_latency) {
        if (overlayState().command_host.ssh_latency_label) |label| return label(buf);
    }
    if (commandEntryKeybindAction(entry.action)) |action| {
        if (keybind.formatActionShortcut(&AppWindow.g_keybinds, action, buf)) |shortcut| return shortcut;
        return "";
    }
    return entry.shortcut;
}

test "SSH latency command dispatches through the host and shows its reading" {
    const Fake = struct {
        var called = false;
        fn toggle() void {
            called = true;
        }
        fn label(_: []u8) []const u8 {
            return "RTT 24.5 ms";
        }
    };
    const previous_host = overlayState().command_host;
    defer bindCommandHost(previous_host);
    Fake.called = false;
    bindCommandHost(.{ .toggle_ssh_latency = Fake.toggle, .ssh_latency_label = Fake.label });
    for (COMMAND_ENTRIES) |entry| {
        if (entry.action != .toggle_ssh_latency) continue;
        executeCommand(entry.action);
        try std.testing.expect(Fake.called);
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings("RTT 24.5 ms", commandEntryShortcut(entry, &buf));
        return;
    }
    return error.MissingSshLatencyCommand;
}

fn rebuildPaletteScratch() void {
    if (commandPaletteIsHistoryMode()) {
        g_palette_scratch_len = 0;
        return;
    }
    const filter = commandPaletteFilter();
    g_palette_scratch_len = 0;
    loadSnippets();

    if (filter.len == 0) {
        // Empty filter: every command plus the user's own entries (snippets,
        // SSH profiles, AI profiles), scrollable past the render window.
        // Themes stay search-only — 453 embedded entries would drown the list.
        for (COMMAND_ENTRIES, 0..) |entry, idx| {
            if (!commandEntryMatches(entry)) continue;
            if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
            g_palette_scratch[g_palette_scratch_len] = .{ .command = idx };
            g_palette_scratch_len += 1;
        }
        for (snippetsState().items, 0..) |_, idx| {
            if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
            g_palette_scratch[g_palette_scratch_len] = .{ .snippet = idx };
            g_palette_scratch_len += 1;
        }
        loadSshProfiles();
        for (0..sshState().profile_count) |profile_idx| {
            if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
            g_palette_scratch[g_palette_scratch_len] = .{ .ssh_profile = profile_idx };
            g_palette_scratch_len += 1;
        }
        loadAiProfiles();
        for (0..assistantProfiles().profile_count) |ai_idx| {
            if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
            g_palette_scratch[g_palette_scratch_len] = .{ .ai_profile = ai_idx };
            g_palette_scratch_len += 1;
        }
        return;
    }

    for (COMMAND_ENTRIES, 0..) |entry, idx| {
        if (!commandEntryTitleMatches(entry, filter)) continue;
        if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
        g_palette_scratch[g_palette_scratch_len] = .{ .command = idx };
        g_palette_scratch_len += 1;
    }
    for (snippetsState().items, 0..) |snippet, idx| {
        if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
        if (!containsIgnoreCase(snippet.name, filter) and !containsIgnoreCase(snippet.description, filter)) continue;
        g_palette_scratch[g_palette_scratch_len] = .{ .snippet = idx };
        g_palette_scratch_len += 1;
    }
    for (COMMAND_ENTRIES, 0..) |entry, idx| {
        if (commandEntryTitleMatches(entry, filter)) continue;
        if (!commandEntrySecondaryMatches(entry, filter)) continue;
        if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
        g_palette_scratch[g_palette_scratch_len] = .{ .command = idx };
        g_palette_scratch_len += 1;
    }
    loadSshProfiles();
    for (0..sshState().profile_count) |profile_idx| {
        if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
        const profile = &sshState().profiles[profile_idx];
        const name = profileField(profile, .name);
        if (command_palette_model.sshProfileNameMatchesFilter(name, filter)) {
            g_palette_scratch[g_palette_scratch_len] = .{ .ssh_profile = profile_idx };
            g_palette_scratch_len += 1;
            if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
        }
        if (command_palette_model.tmuxProfileMatchesFilter(name, filter)) {
            g_palette_scratch[g_palette_scratch_len] = .{ .tmux_profile = profile_idx };
            g_palette_scratch_len += 1;
        }
    }
    // Recipes are search-only results (like themes): typing a recipe name and
    // pressing Enter restores it into a new window.
    if (AppWindow.g_allocator) |alloc| recipe_ui.ensureRecipeList(alloc);
    for (recipe_ui.recipeItems(), 0..) |info, recipe_idx| {
        if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
        if (!command_palette_model.recipeNameMatchesFilter(info.name, filter)) continue;
        g_palette_scratch[g_palette_scratch_len] = .{ .recipe = recipe_idx };
        g_palette_scratch_len += 1;
    }
    // Passwords: search-only rows; Enter copies the secret to the clipboard.
    if (AppWindow.g_allocator) |alloc| credential_store.ensurePaletteList(alloc);
    for (credential_store.paletteItems(), 0..) |entry, pw_idx| {
        if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
        if (!command_palette_model.passwordNameMatchesFilter(entry.name, filter)) continue;
        g_palette_scratch[g_palette_scratch_len] = .{ .password = pw_idx };
        g_palette_scratch_len += 1;
    }
    loadAiProfiles();
    for (0..assistantProfiles().profile_count) |ai_idx| {
        if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
        const profile = &assistantProfiles().profiles[ai_idx];
        if (!command_palette_model.aiProfileLabelMatchesFilter(aiProfileField(profile, .name), filter)) continue;
        g_palette_scratch[g_palette_scratch_len] = .{ .ai_profile = ai_idx };
        g_palette_scratch_len += 1;
    }
    for (&themes_embed.entries, 0..) |th, ti| {
        if (g_palette_scratch_len >= PALETTE_SCRATCH_CAP) break;
        if (!containsIgnoreCase(th.name, filter)) continue;
        g_palette_scratch[g_palette_scratch_len] = .{ .theme = ti };
        g_palette_scratch_len += 1;
    }
}

fn executePaletteItem(item: PaletteItem) void {
    switch (item) {
        .command => |cmd_idx| executeCommand(COMMAND_ENTRIES[cmd_idx].action),
        .snippet => |snippet_idx| sendSnippet(snippet_idx),
        .ssh_profile => |profile_idx| connectSshProfile(profile_idx),
        .recipe => |recipe_idx| openRecipeFromPalette(recipe_idx),
        .password => |pw_idx| copyPasswordFromPalette(pw_idx),
        .tmux_profile => |profile_idx| connectSshProfileTmux(profile_idx),
        .ai_profile => |profile_idx| _ = spawnAiProfileWithAgentOverride(profile_idx, null),
        .theme => |ti| applyEmbeddedThemeFromPalette(ti),
    }
}

fn syncNowFromCommand() void {
    const alloc = AppWindow.g_allocator orelse return;
    if (!sync_service.isSetUp(alloc)) {
        _ = AppWindow.openSyncTab();
        showStatusToast(i18n.s().toast_sync_setup_first);
        return;
    }
    sync_service.requestSync(true);
    showStatusToast(i18n.s().toast_sync_started);
}

fn copyPasswordFromPalette(pw_idx: usize) void {
    const alloc = AppWindow.g_allocator orelse return;
    const items = credential_store.paletteItems();
    if (pw_idx >= items.len) return;
    const secret = credential_store.reveal(alloc, &items[pw_idx]) catch return;
    defer credential_store.wipe(alloc, secret);
    if (secret.len == 0 or !AppWindow.input.copyTextToClipboard(secret)) return;
    var msg_buf: [160]u8 = undefined;
    const msg = std.mem.print(&msg_buf, "{s}{s}", .{ i18n.s().toast_password_copied, items[pw_idx].name }) catch i18n.s().toast_password_copied;
    showStatusToast(msg);
}

fn openRecipeFromPalette(recipe_idx: usize) void {
    const items = recipe_ui.recipeItems();
    if (recipe_idx >= items.len) return;
    AppWindow.openRecipeInNewWindow(items[recipe_idx].path);
}

fn commandPaletteClearAgentHistoryRows() void {
    if (AppWindow.g_allocator) |allocator| {
        agent_history.freeRows(allocator, g_command_palette_history_rows);
    }
    g_command_palette_history_rows = &.{};
    commandPaletteState().history_revision = 0;
}

fn commandPaletteRefreshAgentHistoryRows() void {
    commandPaletteClearAgentHistoryRows();
    const allocator = AppWindow.g_allocator orelse return;
    const snapshot = AppWindow.snapshotAgentHistoryRowsForCommandPalette(allocator) catch return;
    g_command_palette_history_rows = snapshot.rows;
    commandPaletteState().history_revision = snapshot.revision;
}

fn commandPaletteSyncAgentHistoryRows() void {
    const state = commandCenterStateSnapshot();
    if (!state.commandPaletteShouldRefreshAgentHistory(
        commandPaletteState().history_revision,
        AppWindow.agentHistoryRevision(),
    )) return;
    commandPaletteRefreshAgentHistoryRows();
}

/// Build the current filtered/grouped view from the loaded history rows + live
/// filter/source. Caller owns the View and must `deinit` it. Null on no allocator.
fn buildHistoryView() ?command_palette_history_view.View {
    const allocator = AppWindow.g_allocator orelse return null;
    const now_ms = app_io.milliTimestamp();
    const tz = ai_history_time.localOffsetSeconds();
    return command_palette_history_view.build(
        allocator,
        g_command_palette_history_rows,
        commandPaletteFilter(),
        commandPaletteState().history_source,
        now_ms,
        tz,
    ) catch null;
}

fn applyEmbeddedThemeFromPalette(theme_index: usize) void {
    const allocator = AppWindow.g_allocator orelse return;
    if (theme_index >= themes_embed.entries.len) return;
    Config.removeConfigKeys(allocator, &THEME_OVERRIDE_KEYS) catch {};
    Config.setConfigValue(allocator, "theme", themes_embed.entries[theme_index].name) catch {};
    AppWindow.reloadConfigImmediate(allocator);
}

fn commandPaletteVisibleCount() usize {
    if (sessionsMode()) return overlayState().agent_sessions.len;
    rebuildPaletteScratch();
    return g_palette_scratch_len;
}

fn commandPaletteResultCount() usize {
    if (sessionsMode()) return overlayState().agent_sessions.item_count;
    if (commandPaletteIsHistoryMode()) return commandPaletteState().history_item_count;
    return commandPaletteVisibleCount();
}

fn historyBucketLabel(b: command_palette_history_view.Bucket) []const u8 {
    return switch (b) {
        .today => i18n.s().cmd_palette_group_today,
        .yesterday => i18n.s().cmd_palette_group_yesterday,
        .past_week => i18n.s().cmd_palette_group_past_week,
        .earlier => i18n.s().cmd_palette_group_earlier,
    };
}

fn historySourceLabel(src: command_palette_history_view.SourceFilter) []const u8 {
    return switch (src) {
        .all => i18n.s().cmd_palette_source_all,
        .sidebar => i18n.s().cmd_palette_source_sidebar,
        .tab => i18n.s().cmd_palette_source_tab,
    };
}

/// First visible item index that keeps `focus_item` inside a window of `rendered`
/// items out of `count`.
fn historyWindowStart(count: usize, rendered: usize, focus_item: usize) usize {
    if (rendered == 0 or count <= rendered) return 0;
    if (focus_item < rendered) return 0;
    return @min(focus_item - rendered + 1, count - rendered);
}

/// The items-index of the row whose ordinal == selected_ord (0 if not found).
fn historySelectedItemIndex(view: command_palette_history_view.View, selected_ord: usize) usize {
    for (view.items, 0..) |it, i| {
        switch (it) {
            .row => |ord| if (ord == selected_ord) return i,
            .header => {},
        }
    }
    return 0;
}

fn overlayTextHeight() f32 {
    return @max(1.0, font.g_titlebar_cell_height);
}

/// Clamp an overlay box height so the centered panel never paints past the
/// content area on very short windows. The *RowCapacity helpers already size the
/// box to fit in the common case; this guards the degenerate case where even the
/// header + one row + footer exceeds the window.
fn clampOverlayBoxHeight(box_h: f32, content_height: f32) f32 {
    return @max(1.0, @min(box_h, content_height - 32.0));
}

fn overlayLineHeight() f32 {
    return @round(@max(24.0, overlayTextHeight() + 8.0));
}

fn overlayRowHeight(min_h: f32) f32 {
    return @round(@max(min_h, overlayTextHeight() + 14.0));
}

fn overlayControlHeight(min_h: f32) f32 {
    return @round(@max(min_h, overlayTextHeight() + 12.0));
}

fn textYFromTop(window_height: f32, top_px: f32) f32 {
    return @round(window_height - top_px - overlayTextHeight());
}

fn rowTextY(row_y: f32, row_h: f32) f32 {
    return @round(row_y + (row_h - overlayTextHeight()) / 2.0);
}

fn commandPaletteFirstVisibleIndex(rendered_rows: usize) usize {
    const count = commandPaletteResultCount();
    const selected = if (sessionsMode())
        overlayState().agent_sessions.position(commandPaletteState().selected)
    else if (commandPaletteIsHistoryMode())
        commandPaletteState().history_selected
    else
        commandPaletteState().selected;
    return command_palette_layout.firstVisibleIndex(rendered_rows, count, selected);
}

fn commandPaletteLayout(window_width: f32, window_height: f32, top_offset: f32) CommandPaletteLayout {
    if (sessionsMode()) return command_palette_layout.sessionsLayout(
        window_width,
        window_height,
        top_offset,
        font.g_titlebar_cell_height,
        commandPaletteResultCount(),
        paletteDpiScale(),
    );
    return command_palette_layout.compute(
        window_width,
        window_height,
        top_offset,
        font.g_titlebar_cell_height,
        commandPaletteResultCount(),
        paletteDpiScale(),
    );
}

/// Physical-pixels-per-logical-point factor, so point-based palette widths
/// match Ghostty's on any display density.
fn paletteDpiScale() f32 {
    const default_dpi: f32 = @floatFromInt(platform_display.default_dpi);
    return @max(1.0, @as(f32, @floatFromInt(font.g_dpi)) / default_dpi);
}

const platform_display = @import("../platform/display.zig");
const ui_patterns = @import("ui_patterns.zig");

pub const ImeCaretPx = struct { x: f32, y: f32, h: f32 };

/// Pixel position (top-down client coords) of the command-palette filter caret,
/// so the OS IME composition/candidate window anchors to the filter — not the
/// underlying terminal/AI-chat cursor. Returns null when the palette is not in
/// text-filter mode. Inputs must match what renderCommandPalette is called with.
pub fn commandPaletteImeCaret(window_width: f32, window_height: f32, top_offset: f32) ?ImeCaretPx {
    if (!commandPaletteState().visible) return null;
    if (commandPaletteIsHistoryMode()) return null; // history mode has no text filter
    const layout = commandPaletteLayout(window_width, window_height, top_offset);
    const pad_x: f32 = 16; // must match renderCommandPalette
    const text_x = @round(layout.box_x + pad_x);
    const cell_h = font.g_titlebar_cell_height;
    return .{
        .x = text_x + measureTitlebarText(commandPaletteFilter()),
        .y = layout.box_top_px + (layout.filter_h - cell_h) / 2,
        .h = cell_h,
    };
}

fn commandPaletteHitTest(xpos: f64, ypos: f64, window_width: f32, window_height: f32, top_offset: f32) ?usize {
    const layout = commandPaletteLayout(window_width, window_height, top_offset);
    const x: f32 = @floatCast(xpos);
    const y: f32 = @floatCast(ypos);
    if (x < layout.box_x or x > layout.box_x + layout.box_w) return null;
    if (y < layout.row_top_px) return null;

    const row_f = (y - layout.row_top_px) / layout.row_h;
    if (row_f < 0) return null;
    const row: usize = @intFromFloat(@floor(row_f));
    if (row >= layout.rendered_rows) return null;
    return commandPaletteFirstVisibleIndex(layout.rendered_rows) + row;
}

fn commandPaletteHistoryOpenCenterHit(xpos: f64, ypos: f64, window_width: f32, window_height: f32, top_offset: f32) bool {
    const layout = commandPaletteLayout(window_width, window_height, top_offset);
    const x: f32 = @floatCast(xpos);
    const y: f32 = @floatCast(ypos);
    if (y < layout.box_top_px or y >= layout.row_top_px) return false;
    const pad_x: f32 = 16;
    const chip_w = measureTitlebarText(historySourceLabel(commandPaletteState().history_source));
    const open_w = measureTitlebarText(i18n.s().cmd_palette_open_conversation_center);
    const toolbar = command_palette_layout.historyToolbar(layout.box_x, layout.box_w, pad_x, open_w, chip_w, 16);
    return x >= toolbar.open_x and x <= toolbar.open_x + toolbar.open_w;
}

fn commandPaletteHistoryHitTestIndex(xpos: f64, ypos: f64, window_width: f32, window_height: f32, top_offset: f32) ?usize {
    const layout = commandPaletteLayout(window_width, window_height, top_offset);
    const x: f32 = @floatCast(xpos);
    const y: f32 = @floatCast(ypos);
    if (x < layout.box_x or x > layout.box_x + layout.box_w) return null;
    if (y < layout.row_top_px) return null;

    const row_f = (y - layout.row_top_px) / layout.row_h;
    if (row_f < 0) return null;
    const row: usize = @intFromFloat(@floor(row_f));
    if (row >= layout.rendered_rows) return null;

    var view = buildHistoryView() orelse return null;
    defer view.deinit(AppWindow.g_allocator.?);
    const selectable = view.rowCount();
    if (selectable == 0) return null;
    const selected_ord = @min(commandPaletteState().history_selected, selectable - 1);
    const focus_item = historySelectedItemIndex(view, selected_ord);
    const first_item = historyWindowStart(view.items.len, layout.rendered_rows, focus_item);
    const item_idx = first_item + row;
    if (item_idx >= view.items.len) return null;
    return switch (view.items[item_idx]) {
        .header => null, // clicking a group header is a no-op
        .row => |ord| view.filtered[ord], // raw index into g_command_palette_history_rows
    };
}

fn commandPaletteActivateSelectedAgentHistory() bool {
    if (!commandPaletteIsHistoryMode()) return false;
    commandPaletteSyncAgentHistoryRows();
    var view = buildHistoryView() orelse return false;
    defer view.deinit(AppWindow.g_allocator.?);
    const state = commandCenterStateSnapshot();
    const ord = state.commandPaletteActivateSelected(view.rowCount()) orelse return false;
    const orig = view.filtered[ord];
    return commandPaletteActivateAgentHistoryIndex(orig);
}

fn commandPaletteActivateAgentHistoryRow(row_idx: usize) bool {
    if (!commandPaletteIsHistoryMode()) return false;
    commandPaletteSyncAgentHistoryRows();
    var state = commandCenterStateSnapshot();
    _ = state.commandPaletteActivateHistoryRow(row_idx, g_command_palette_history_rows.len) orelse return false;
    commandCenterStateCommit(state);
    return commandPaletteActivateAgentHistoryIndex(row_idx);
}

fn commandPaletteActivateAgentHistoryIndex(row_idx: usize) bool {
    if (!commandPaletteIsHistoryMode()) return false;
    if (row_idx >= g_command_palette_history_rows.len) return false;

    // Sidebar-origin conversations restore into the active tab's Copilot
    // sidebar; tab conversations reopen as a full AI-chat tab. The sidebar
    // branch runs before the palette closes, so the row pointer stays valid.
    if (g_command_palette_history_rows[row_idx].copilot) {
        AppWindow.loadCopilotConversationById(g_command_palette_history_rows[row_idx].session_id);
        commandPaletteClose();
        return true;
    }

    if (AppWindow.reopenAiChatTabFromHistorySessionId(g_command_palette_history_rows[row_idx].session_id)) {
        commandPaletteClose();
        return true;
    }

    const allocator = AppWindow.g_allocator orelse return false;
    const session_id = allocator.dupe(u8, g_command_palette_history_rows[row_idx].session_id) catch return false;
    defer allocator.free(session_id);

    commandPaletteRefreshAgentHistoryRows();

    var state = commandCenterStateSnapshot();
    const refreshed_idx = findAgentHistoryRowBySessionId(session_id) orelse {
        state.commandPaletteClampAgentHistorySelection(g_command_palette_history_rows.len);
        commandCenterStateCommit(state);
        return false;
    };
    _ = state.commandPaletteActivateHistoryRow(refreshed_idx, g_command_palette_history_rows.len) orelse return false;
    commandCenterStateCommit(state);

    if (!AppWindow.reopenAiChatTabFromHistorySessionId(g_command_palette_history_rows[refreshed_idx].session_id)) return false;
    commandPaletteClose();
    return true;
}

fn commandPaletteDeleteAgentHistoryIndex(row_idx: usize) bool {
    if (!commandPaletteIsHistoryMode()) return false;
    if (row_idx >= g_command_palette_history_rows.len) return false;
    if (!AppWindow.deleteAiChatHistorySessionId(g_command_palette_history_rows[row_idx].session_id)) return false;

    commandPaletteRefreshAgentHistoryRows();

    var state = commandCenterStateSnapshot();
    state.commandPaletteClampAgentHistorySelection(g_command_palette_history_rows.len);
    commandCenterStateCommit(state);
    return true;
}

fn findAgentHistoryRowBySessionId(session_id: []const u8) ?usize {
    for (g_command_palette_history_rows, 0..) |row, idx| {
        if (std.mem.eql(u8, row.session_id, session_id)) return idx;
    }
    return null;
}

fn windowCloseConfirmLayout(window_width: f32, window_height: f32) WindowCloseConfirmLayout {
    const panel_w = ui_patterns.modalWidth(window_width, 620, window_width - 128, 860, 24);
    const panel_h = @round(@max(250.0, overlayTextHeight() * 4.0 + 132.0));
    const panel_x = @round(@max(24.0, (window_width - panel_w) / 2.0));
    const panel_top_px = @round(@max(48.0, (window_height - panel_h) / 2.0));

    const button_h = @round(@max(38.0, overlayTextHeight() + 16.0));
    const button_w = @round(@max(142.0, measureTitlebarText("Close") + 40.0));
    const cancel_w = @round(@max(130.0, measureTitlebarText("Cancel") + 42.0));
    const gap: f32 = 12.0;
    const button_top_px = panel_top_px + panel_h - 30.0 - button_h;
    const cancel_x = panel_x + panel_w - 32.0 - cancel_w;
    const close_x = cancel_x - gap - button_w;

    return .{
        .panel_x = panel_x,
        .panel_top_px = panel_top_px,
        .panel_w = panel_w,
        .panel_h = panel_h,
        .close_x = close_x,
        .close_top_px = button_top_px,
        .close_w = button_w,
        .close_h = button_h,
        .cancel_x = cancel_x,
        .cancel_top_px = button_top_px,
        .cancel_w = cancel_w,
        .cancel_h = button_h,
    };
}

const INTEGRATION_PROMPT_COPY_LABEL = "Copy Prompt";
const INTEGRATION_PROMPT_CLOSE_LABEL = "Close";

fn integrationPromptLayout(window_width: f32, window_height: f32) WindowCloseConfirmLayout {
    const panel_w = ui_patterns.modalWidth(window_width, 360, window_width - 96, 960, 24);
    const desired_h = @min(@max(360.0, window_height - 96.0), 560.0);
    const panel_h = @round(@min(desired_h, @max(220.0, window_height - 48.0)));
    const panel_x = @round(@max(24.0, (window_width - panel_w) / 2.0));
    const panel_top_px = @round(@max(24.0, (window_height - panel_h) / 2.0));

    const button_h = @round(@max(38.0, overlayTextHeight() + 16.0));
    const copy_w = @round(@max(154.0, measureTitlebarText(INTEGRATION_PROMPT_COPY_LABEL) + 44.0));
    const close_w = @round(@max(130.0, measureTitlebarText(INTEGRATION_PROMPT_CLOSE_LABEL) + 42.0));
    const gap: f32 = 12.0;
    const button_top_px = panel_top_px + panel_h - 30.0 - button_h;
    const cancel_x = panel_x + panel_w - 32.0 - close_w;
    const close_x = cancel_x - gap - copy_w;

    return .{
        .panel_x = panel_x,
        .panel_top_px = panel_top_px,
        .panel_w = panel_w,
        .panel_h = panel_h,
        .close_x = close_x,
        .close_top_px = button_top_px,
        .close_w = copy_w,
        .close_h = button_h,
        .cancel_x = cancel_x,
        .cancel_top_px = button_top_px,
        .cancel_w = close_w,
        .cancel_h = button_h,
    };
}

fn transferCancelConfirmLayout(window_width: f32, window_height: f32) TransferCancelConfirmLayout {
    const panel_w = ui_patterns.modalWidth(window_width, 320, window_width - 48, 440, 24);
    const panel_h: f32 = 152;
    const panel_x = @round((window_width - panel_w) / 2);
    const bottom_margin: f32 = 96;
    const panel_top_px = @round(@max(18.0, window_height - bottom_margin - panel_h));
    const button_h: f32 = 34;
    const button_top_px = panel_top_px + panel_h - 22 - button_h;
    const gap: f32 = 10;
    const interrupt_w = @round(@max(118.0, measureTitlebarText("Interrupt") + 34.0));
    const keep_w = @round(@max(92.0, measureTitlebarText("Keep") + 34.0));
    const interrupt_x = panel_x + panel_w - 24.0 - interrupt_w;
    const keep_x = interrupt_x - gap - keep_w;

    return .{
        .panel_x = panel_x,
        .panel_top_px = panel_top_px,
        .panel_w = panel_w,
        .panel_h = panel_h,
        .interrupt_x = interrupt_x,
        .interrupt_top_px = button_top_px,
        .interrupt_w = interrupt_w,
        .interrupt_h = button_h,
        .keep_x = keep_x,
        .keep_top_px = button_top_px,
        .keep_w = keep_w,
        .keep_h = button_h,
    };
}

fn pointInTopRect(xpos: f64, ypos: f64, x: f32, top_px: f32, w: f32, h: f32) bool {
    const x_f: f32 = @floatCast(xpos);
    const y_f: f32 = @floatCast(ypos);
    return x_f >= x and x_f <= x + w and y_f >= top_px and y_f <= top_px + h;
}

fn measureTitlebarText(text: []const u8) f32 {
    var text_width: f32 = 0;
    var view = std.unicode.Utf8View.init(text) catch {
        // Malformed UTF-8: fall back to per-byte measurement.
        for (text) |ch| text_width += titlebar.titlebarGlyphAdvance(@intCast(ch));
        return text_width;
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        text_width += titlebar.titlebarGlyphAdvance(cp);
    }
    return text_width;
}

fn renderSettingsTextLimited(text: []const u8, x: f32, y: f32, color: [3]f32, max_width: f32) f32 {
    return titlebar.renderTextLimited(text, @round(x), @round(y), color, @max(0, max_width));
}

fn renderTitlebarText(text: []const u8, x_start: f32, y: f32, color: [3]f32) void {
    var x = @round(x_start);
    const y_aligned = @round(y);
    var view = std.unicode.Utf8View.init(text) catch {
        // Malformed UTF-8: fall back to per-byte rendering.
        for (text) |ch| {
            titlebar.renderTitlebarChar(@intCast(ch), x, y_aligned, color);
            x += titlebar.titlebarGlyphAdvance(@intCast(ch));
        }
        return;
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        titlebar.renderTitlebarChar(cp, x, y_aligned, color);
        x += titlebar.titlebarGlyphAdvance(cp);
    }
}

fn renderTitlebarTextStrong(text: []const u8, x_start: f32, y: f32, color: [3]f32) void {
    const x = @round(x_start);
    const y_aligned = @round(y);
    renderTitlebarText(text, x, y_aligned, color);
    renderTitlebarText(text, x + 1, y_aligned, color);
}

fn renderTitlebarTextLimited(text: []const u8, x_start: f32, y: f32, color: [3]f32, max_w: f32) void {
    const x = @round(x_start);
    _ = titlebar.renderTextLimited(text, x, @round(y), color, @max(0, x_start + max_w - x));
}

fn renderTextColumns(left: []const u8, right: []const u8, x: f32, right_edge: f32, y: f32, left_color: [3]f32, right_color: [3]f32) void {
    const columns = ui_patterns.textColumns(right_edge - x, measureTitlebarText(left), measureTitlebarText(right), 18);
    renderTitlebarTextLimited(left, x, y, left_color, columns.left_w);
    renderTitlebarTextLimited(right, x + columns.right_x, y, right_color, columns.right_w);
}

fn renderTitlebarTextStrongLimited(text: []const u8, x_start: f32, y: f32, color: [3]f32, max_w: f32) void {
    if (max_w <= 0) return;
    const x = @round(x_start);
    const y_aligned = @round(y);
    renderTitlebarTextLimited(text, x, y_aligned, color, max_w - 1);
    renderTitlebarTextLimited(text, x + 1, y_aligned, color, max_w - 1);
}

const jupyter_picker = @import("../jupyter/picker.zig");
const copilot_picker = @import("../assistant/sidebar/picker.zig");

/// Render the multi-server Jupyter picker overlay.
pub fn renderJupyterPicker(window_width: f32, window_height: f32) void {
    const fade = autoFade(.jupyter_picker, jupyter_picker.isVisible()) orelse return;
    titlebar.clearTextHint();
    ui_pipeline.g_ui_fade = fade;
    defer ui_pipeline.g_ui_fade = 1.0;
    const n = jupyter_picker.count();
    if (n == 0) return;

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const panel = mixColor(bg, fg, 0.05);
    const border = mixColor(bg, fg, 0.18);
    const sel_bg = mixColor(bg, accent, 0.5);
    const text_color = mixColor(bg, fg, 0.88);

    const row_h: f32 = @max(28.0, font.g_titlebar_cell_height + 12);
    const box_w: f32 = @min(window_width - 80, 720);
    const title_h: f32 = row_h;
    const bottom_pad: f32 = 16;
    // Clamp the row count to what fits the window, then scroll to keep the
    // selected server visible (the list is keyboard/wheel navigable).
    const usable_h = @max(row_h, window_height - 32.0 - title_h - bottom_pad);
    const fit: usize = @intFromFloat(@max(1.0, @floor(usable_h / row_h)));
    const visible = @min(n, fit);
    const scroll = jupyter_picker.firstVisible(jupyter_picker.selectedIndex(), visible, n);
    const box_h: f32 = clampOverlayBoxHeight(title_h + row_h * @as(f32, @floatFromInt(visible)) + bottom_pad, window_height);
    const box_x = @round((window_width - box_w) / 2);
    const box_top = @round(@max(16.0, (window_height - box_h) / 2));
    const box_y = @round(window_height - box_top - box_h);

    ui_pipeline.fillQuadAlpha(0, 0, window_width, window_height, .{ 0.0, 0.0, 0.0 }, 0.30);
    renderRoundedQuadAlpha(box_x - 1, box_y - 1, box_w + 2, box_h + 2, 9, border, 0.5);
    renderRoundedQuadAlpha(box_x, box_y, box_w, box_h, 8, panel, 0.99);

    const title_y = @round(box_y + box_h - title_h + (title_h - font.g_titlebar_cell_height) / 2);
    _ = titlebar.renderTextLimited("Select a Jupyter server (Up/Down, Enter, Esc)", box_x + 16, title_y, mixColor(bg, fg, 0.6), box_w - 32);

    var display: usize = 0;
    while (display < visible) : (display += 1) {
        const i = scroll + display;
        if (i >= n) break;
        const row_top_px = box_top + title_h + row_h * @as(f32, @floatFromInt(display));
        const row_y = @round(window_height - row_top_px - row_h);
        if (i == jupyter_picker.selectedIndex()) {
            renderRoundedQuadAlpha(box_x + 8, row_y + 3, box_w - 16, row_h - 6, 5, sel_bg, 0.6);
        }
        const ty = @round(row_y + (row_h - font.g_titlebar_cell_height) / 2);
        _ = titlebar.renderTextLimited(jupyter_picker.urlAt(i), box_x + 18, ty, text_color, box_w - 36);
    }

    // Scrollbar thumb when the list is taller than the window.
    if (n > visible and visible > 0) {
        const total_f: f32 = @floatFromInt(n);
        const vis_f: f32 = @floatFromInt(visible);
        const track_h = row_h * vis_f;
        const track_top_px = box_top + title_h;
        const sb_w: f32 = 3;
        const sb_x = box_x + box_w - sb_w - 6;
        const track_gl_y = @round(window_height - track_top_px - track_h);
        ui_pipeline.fillQuadAlpha(sb_x, track_gl_y, sb_w, track_h, mixColor(bg, fg, 0.25), 0.30);
        const thumb_h = @max(24.0, @round(track_h * vis_f / total_f));
        const max_scroll_f: f32 = @floatFromInt(n - visible);
        const scroll_f: f32 = @floatFromInt(scroll);
        const thumb_offset = if (max_scroll_f > 0) @round((track_h - thumb_h) * (scroll_f / max_scroll_f)) else 0;
        const thumb_gl_y = @round(window_height - (track_top_px + thumb_offset) - thumb_h);
        ui_pipeline.fillQuadAlpha(sb_x, thumb_gl_y, sb_w, thumb_h, accent, 0.55);
    }
}

/// Render the Copilot conversation picker overlay (mirror of renderJupyterPicker).
pub fn renderCopilotPicker(window_width: f32, window_height: f32) void {
    const fade = autoFade(.copilot_picker, copilot_picker.isVisible()) orelse return;
    titlebar.clearTextHint();
    ui_pipeline.g_ui_fade = fade;
    defer ui_pipeline.g_ui_fade = 1.0;
    const total = copilot_picker.rowCount(); // conversations + "+ New" row
    if (total == 0) return;

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const panel = mixColor(bg, fg, 0.05);
    const border = mixColor(bg, fg, 0.18);
    const sel_bg = mixColor(bg, accent, 0.5);
    const text_color = mixColor(bg, fg, 0.88);
    const meta_color = mixColor(bg, fg, 0.54);

    const row_h: f32 = @max(28.0, font.g_titlebar_cell_height + 12);
    const box_w: f32 = @min(window_width - 80, 720);
    const title_h: f32 = row_h;
    const bottom_pad: f32 = 16;
    const usable_h = @max(row_h, window_height - 32.0 - title_h - bottom_pad);
    const fit: usize = @intFromFloat(@max(1.0, @floor(usable_h / row_h)));
    const visible = @min(total, fit);
    const scroll = copilot_picker.firstVisible(copilot_picker.selectedIndex(), visible, total);
    const box_h: f32 = clampOverlayBoxHeight(title_h + row_h * @as(f32, @floatFromInt(visible)) + bottom_pad, window_height);
    const box_x = @round((window_width - box_w) / 2);
    const box_top = @round(@max(16.0, (window_height - box_h) / 2));
    const box_y = @round(window_height - box_top - box_h);

    ui_pipeline.fillQuadAlpha(0, 0, window_width, window_height, .{ 0.0, 0.0, 0.0 }, 0.30);
    renderRoundedQuadAlpha(box_x - 1, box_y - 1, box_w + 2, box_h + 2, 9, border, 0.5);
    renderRoundedQuadAlpha(box_x, box_y, box_w, box_h, 8, panel, 0.99);

    const title_y = @round(box_y + box_h - title_h + (title_h - font.g_titlebar_cell_height) / 2);
    _ = titlebar.renderTextLimited(i18n.s().copilot_picker_title, box_x + 16, title_y, mixColor(bg, fg, 0.6), box_w - 32);

    const now_ms = app_io.milliTimestamp();
    var display: usize = 0;
    while (display < visible) : (display += 1) {
        const i = scroll + display;
        if (i >= total) break;
        const row_top_px = box_top + title_h + row_h * @as(f32, @floatFromInt(display));
        const row_y = @round(window_height - row_top_px - row_h);
        if (i == copilot_picker.selectedIndex()) {
            renderRoundedQuadAlpha(box_x + 8, row_y + 3, box_w - 16, row_h - 6, 5, sel_bg, 0.6);
        }
        const ty = @round(row_y + (row_h - font.g_titlebar_cell_height) / 2);
        if (i == copilot_picker.count()) {
            // Trailing "+ New conversation" action row.
            renderTitlebarTextLimited(i18n.s().copilot_picker_new, box_x + 18, ty, text_color, box_w - 36);
        } else {
            var tbuf: [32]u8 = undefined;
            const rel = copilot_picker.formatRelativeTime(now_ms, copilot_picker.updatedAt(i), &tbuf);
            const rel_w = measureTitlebarText(rel);
            const meta_right = box_x + box_w - 18;
            renderTitlebarText(rel, meta_right - rel_w, ty, meta_color);
            renderTitlebarTextLimited(copilot_picker.titleAt(i), box_x + 18, ty, text_color, (meta_right - rel_w) - (box_x + 18) - 12);
        }
    }

    // Scrollbar thumb when the list is taller than the window.
    if (total > visible and visible > 0) {
        const total_f: f32 = @floatFromInt(total);
        const vis_f: f32 = @floatFromInt(visible);
        const track_h = row_h * vis_f;
        const track_top_px = box_top + title_h;
        const sb_w: f32 = 3;
        const sb_x = box_x + box_w - sb_w - 6;
        const track_gl_y = @round(window_height - track_top_px - track_h);
        ui_pipeline.fillQuadAlpha(sb_x, track_gl_y, sb_w, track_h, mixColor(bg, fg, 0.25), 0.30);
        const thumb_h = @max(24.0, @round(track_h * vis_f / total_f));
        const max_scroll_f: f32 = @floatFromInt(total - visible);
        const scroll_f: f32 = @floatFromInt(scroll);
        const thumb_offset = if (max_scroll_f > 0) @round((track_h - thumb_h) * (scroll_f / max_scroll_f)) else 0;
        const thumb_gl_y = @round(window_height - (track_top_px + thumb_offset) - thumb_h);
        ui_pipeline.fillQuadAlpha(sb_x, thumb_gl_y, sb_w, thumb_h, accent, 0.55);
    }
}

pub fn renderBrowserUrlBar(window_width: f32, window_height: f32, top_offset: f32) void {
    if (!browser_panel.isVisibleForActiveTab()) return;

    const bounds = browser_panel.boundsForWindow(
        @intFromFloat(@round(window_width)),
        @intFromFloat(@round(window_height)),
        top_offset,
        AppWindow.leftPanelsWidth(),
        AppWindow.browserPanelRightOffset(),
    );
    const url_bar = browser_panel.urlBarBounds(bounds) orelse return;

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const panel_bg = mixColor(bg, fg, 0.055);
    const field_bg = mixColor(bg, fg, 0.12);
    const field_border = if (browser_panel.urlBarFocused()) accent else mixColor(bg, fg, 0.28);
    const text_color = mixColor(bg, fg, 0.88);
    const placeholder_color = mixColor(bg, fg, 0.48);

    const panel_x: f32 = @floatFromInt(bounds.left);
    const panel_w: f32 = @floatFromInt(bounds.right - bounds.left);
    const bar_top: f32 = @floatFromInt(url_bar.top);
    const bar_bottom: f32 = @floatFromInt(url_bar.bottom);
    const bar_h = @max(1.0, bar_bottom - bar_top);
    const bar_y = @round(window_height - bar_bottom);
    ui_pipeline.fillQuadAlpha(panel_x, bar_y, panel_w, bar_h, panel_bg, 0.98);

    const margin = browser_panel.URL_BAR_MARGIN;
    const close_layout: hit_test.PanelHeaderLayout = .{
        .visible = true,
        .left = @floatFromInt(url_bar.left),
        .right = @floatFromInt(url_bar.right),
        .top = @floatFromInt(url_bar.top),
        .height = @floatFromInt(url_bar.bottom - url_bar.top),
    };
    const close = hit_test.panelHeaderButtonRect(close_layout, 0) orelse return;
    const toggle_rect = hit_test.panelHeaderButtonRect(close_layout, 1);
    const refresh_rect = hit_test.panelHeaderButtonRect(close_layout, 2);
    const close_btn_w: f32 = @floatCast(close.width);
    const close_x = @round(@as(f32, @floatCast(close.left)));
    const input_x = @round(@as(f32, @floatFromInt(url_bar.left)) + margin);
    const first_button_x = if (refresh_rect) |r| @round(@as(f32, @floatCast(r.left))) else close_x;
    const input_w = @max(1.0, first_button_x - input_x - margin);
    const input_h = @max(24.0, bar_h - margin * 2);
    const input_y = @round(bar_y + margin);
    renderRoundedQuadAlpha(input_x - 1, input_y - 1, input_w + 2, input_h + 2, 6, field_border, if (browser_panel.urlBarFocused()) 0.70 else 0.34);
    renderRoundedQuadAlpha(input_x, input_y, input_w, input_h, 5, field_bg, 0.96);

    const text = browser_panel.urlBarText();
    const shown_text = if (text.len == 0) "Enter URL" else text;
    const shown_color = if (text.len == 0) placeholder_color else text_color;
    const text_x = input_x + 10;
    const text_y = @round(input_y + (input_h - font.g_titlebar_cell_height) / 2);
    const text_max_w = @max(1.0, input_w - 22);
    if (browser_panel.urlBarSelectAll()) {
        const selection_w = @min(text_max_w, measureTitlebarText(shown_text) + 6);
        renderRoundedQuadAlpha(text_x - 3, input_y + 5, selection_w, @max(8.0, input_h - 10), 3, mixColor(bg, accent, 0.58), 0.64);
    }
    const text_end = titlebar.renderTextLimited(shown_text, text_x, text_y, shown_color, text_max_w);

    if (browser_panel.urlBarFocused() and !browser_panel.urlBarSelectAll()) {
        const cursor_x = @min(input_x + input_w - 10, @max(text_x, text_end + 1));
        ui_pipeline.fillQuadAlpha(cursor_x, input_y + 6, 1.5, @max(8.0, input_h - 12), accent, 0.90);
    }

    const close_hovered = blk: {
        const win = AppWindow.g_window orelse break :blk false;
        if (win.mouse_x < 0 or win.mouse_y < 0) break :blk false;
        break :blk hit_test.panelHeaderCloseButton(close_layout, @floatFromInt(win.mouse_x), @floatFromInt(win.mouse_y));
    };
    if (close_hovered) {
        ui_pipeline.fillQuadAlpha(close_x + 6, bar_y + @round((bar_h - 20) / 2), 20, 20, mixColor(bg, fg, 0.14), 0.95);
    }
    titlebar.renderCloseIcon(close_x, bar_y, close_btn_w, bar_h, if (close_hovered) fg else mixColor(bg, fg, 0.68));

    if (toggle_rect) |t| {
        const t_left = @round(@as(f32, @floatCast(t.left)));
        const toggle_hovered = blk: {
            const win = AppWindow.g_window orelse break :blk false;
            if (win.mouse_x < 0 or win.mouse_y < 0) break :blk false;
            break :blk hit_test.panelHeaderSecondButton(close_layout, @floatFromInt(win.mouse_x), @floatFromInt(win.mouse_y));
        };
        if (toggle_hovered) {
            ui_pipeline.fillQuadAlpha(t_left + 6, bar_y + @round((bar_h - 20) / 2), 20, 20, mixColor(bg, fg, 0.14), 0.95);
        }
        const glyph_color = if (toggle_hovered) fg else mixColor(bg, fg, 0.68);
        const gx = t_left + @as(f32, @floatCast(t.width)) / 2 - 6;
        const gy = bar_y + bar_h / 2 - 6;
        if (browser_panel.displayMode() == .full) {
            ui_pipeline.fillQuadAlpha(gx, gy, 12, 12, glyph_color, 0.9);
        } else {
            ui_pipeline.fillQuadAlpha(gx, gy, 12, 1.5, glyph_color, 0.9);
            ui_pipeline.fillQuadAlpha(gx, gy + 10.5, 12, 1.5, glyph_color, 0.9);
            ui_pipeline.fillQuadAlpha(gx, gy, 1.5, 12, glyph_color, 0.9);
            ui_pipeline.fillQuadAlpha(gx + 10.5, gy, 1.5, 12, glyph_color, 0.9);
        }
    }

    if (refresh_rect) |r| {
        const r_left = @round(@as(f32, @floatCast(r.left)));
        const refresh_hovered = blk: {
            const win = AppWindow.g_window orelse break :blk false;
            if (win.mouse_x < 0 or win.mouse_y < 0) break :blk false;
            break :blk hit_test.panelHeaderButton(close_layout, 2, @floatFromInt(win.mouse_x), @floatFromInt(win.mouse_y));
        };
        if (refresh_hovered) {
            ui_pipeline.fillQuadAlpha(r_left + 6, bar_y + @round((bar_h - 20) / 2), 20, 20, mixColor(bg, fg, 0.14), 0.95);
        }
        const glyph_color = if (refresh_hovered) fg else mixColor(bg, fg, 0.68);
        const cx = r_left + @as(f32, @floatCast(r.width)) / 2;
        const cy = bar_y + bar_h / 2;
        ui_pipeline.fillQuadAlpha(cx - 5, cy - 6, 8, 1.5, glyph_color, 0.9);
        ui_pipeline.fillQuadAlpha(cx + 3, cy - 6, 1.5, 6, glyph_color, 0.9);
        ui_pipeline.fillQuadAlpha(cx - 5, cy + 4.5, 8, 1.5, glyph_color, 0.9);
        ui_pipeline.fillQuadAlpha(cx - 6.5, cy - 1, 1.5, 6, glyph_color, 0.9);
    }

    ui_pipeline.fillQuadAlpha(panel_x, bar_y, panel_w, 1, mixColor(bg, fg, 0.18), 0.55);
}

pub fn btwConversationVisible() bool {
    return btwState().visible();
}

pub fn btwConversationSession() ?*ai_chat.Session {
    const opaque_ptr = btwState().session orelse return null;
    return @ptrCast(@alignCast(opaque_ptr));
}

pub fn openBtwConversation(source: *ai_chat.Session, initial_prompt: []const u8) void {
    const allocator = AppWindow.g_allocator orelse return;
    const session = source.createBtwSession(allocator, initial_prompt) catch {
        showStatusToast("Could not open BTW conversation");
        return;
    };
    btwState().set(session, struct {
        fn deinit(opaque_ptr: *anyopaque) void {
            const owned: *ai_chat.Session = @ptrCast(@alignCast(opaque_ptr));
            owned.deinit();
        }
    }.deinit);
}

pub fn closeBtwConversation() void {
    btwState().close();
}

pub fn btwConversationLayout(window_width: f32, top_offset: f32) btw_conversation.Layout {
    return btw_conversation.layout(window_width, top_offset);
}

pub fn btwConversationHandleChar(codepoint: u21) AppWindow.UiEffect {
    const session = btwConversationSession() orelse return .none;
    session.handleChar(codepoint);
    return .repaint;
}

pub fn btwConversationHandleKey(ev: input_key.KeyEvent, wrap_cols: usize) AppWindow.UiEffect {
    const session = btwConversationSession() orelse return .none;
    if (ev.key == .escape and !session.requestState().inflight) {
        closeBtwConversation();
        return .repaint;
    }
    session.handleKeyWithWrapCols(ev, wrap_cols);
    return .repaint;
}

pub fn btwConversationHandleScroll(delta_y: f64) AppWindow.UiEffect {
    const session = btwConversationSession() orelse return .none;
    const delta: f32 = -@as(f32, @floatCast(delta_y)) * 72.0 / 120.0;
    session.scrollBy(delta);
    return .repaint;
}

pub fn renderBtwConversation(window_width: f32, window_height: f32, top_offset: f32) void {
    const session = btwConversationSession() orelse return;
    const layout = btw_conversation.layout(window_width, top_offset);
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const banner_y = @round(window_height - layout.banner_top_px - layout.banner_h);

    ui_pipeline.fillQuadAlpha(0, 0, window_width, window_height, .{ 0.0, 0.0, 0.0 }, 0.54);
    ui_pipeline.fillQuadAlpha(layout.chat_x - 1, 0, layout.chat_w + 2, window_height - layout.banner_top_px + 1, mixColor(bg, accent, 0.32), 0.72);
    ui_pipeline.fillQuad(layout.chat_x, banner_y, layout.chat_w, layout.banner_h, mixColor(bg, fg, 0.065));
    renderTitlebarTextStrong("BTW · Temporary conversation", layout.chat_x + 18, rowTextY(banner_y, layout.banner_h), mixColor(fg, accent, 0.16));
    const hint = "Isolated from the original context · Esc stops, then closes";
    const hint_w = measureTitlebarText(hint);
    if (hint_w + 420 < layout.chat_w) {
        renderTitlebarText(hint, layout.chat_x + layout.chat_w - hint_w - 18, rowTextY(banner_y, layout.banner_h), mixColor(bg, fg, 0.56));
    } else {
        const compact_hint = "Esc";
        renderTitlebarText(compact_hint, layout.chat_x + layout.chat_w - measureTitlebarText(compact_hint) - 18, rowTextY(banner_y, layout.banner_h), mixColor(bg, fg, 0.56));
    }
    AppWindow.assistant_conversation_renderer.render(
        session,
        window_width,
        window_height,
        layout.chat_top_px,
        layout.chat_x,
        layout.chat_w,
        false,
    );
}

/// Render the command center overlay.
pub fn renderCommandPalette(window_width: f32, window_height: f32, top_offset: f32) void {
    const now_ms = app_io.milliTimestamp();
    const palette_visible = commandPaletteState().visible;
    // Closed palettes keep drawing their (preserved) contents while the
    // fade-out runs. History mode skips the fade: its rows are freed on close.
    const closing = !palette_visible and g_overlay_anim.palette_closing_at_ms != 0 and
        !commandPaletteState().isHistoryMode() and
        now_ms - g_overlay_anim.palette_closing_at_ms < PALETTE_FADE_OUT_MS;
    if (!palette_visible and !closing) return;
    if (palette_visible) commandPaletteSyncAgentHistoryRows();

    var history_view: ?command_palette_history_view.View = null;
    const hist_alloc = AppWindow.g_allocator;
    defer if (history_view) |*v| {
        if (hist_alloc) |a| v.deinit(a);
    };
    if (commandPaletteIsHistoryMode()) {
        history_view = buildHistoryView();
        commandPaletteState().history_item_count = if (history_view) |v| v.items.len else 0;
    }

    var fade: f32 = 1.0;
    var slide: f32 = 0.0;
    if (palette_visible) {
        const t = easeOutCubic(animProgress(now_ms - g_overlay_anim.palette_opened_at_ms, PALETTE_FADE_IN_MS));
        fade = t;
        slide = -8.0 * paletteDpiScale() * (1.0 - t); // drop in from slightly above the rest position
    } else {
        fade = 1.0 - animProgress(now_ms - g_overlay_anim.palette_closing_at_ms, PALETTE_FADE_OUT_MS);
    }

    titlebar.clearTextHint();
    var layout = commandPaletteLayout(window_width, window_height, top_offset);
    layout.box_top_px += slide;
    layout.row_top_px += slide;
    const text_h = overlayTextHeight();
    const chrome = command_palette_layout.panelChrome(layout, window_width, window_height);

    const bg = AppWindow.g_theme.background;
    // Text/chrome colors converge to the background as the panel fades, so
    // glyphs (which have no alpha channel) fade with the quads.
    const fg = mixColor(bg, AppWindow.g_theme.foreground, fade);
    const accent = mixColor(bg, AppWindow.g_theme.cursor_color, fade);
    const panel_color = mixColor(bg, fg, 0.035);
    const border_color = mixColor(bg, fg, 0.28);
    const muted = mixColor(bg, fg, 0.62);
    const dim = mixColor(bg, fg, 0.44);

    // Ghostty-style chrome: a faint scrim, a soft drop shadow (two stacked
    // translucent quads offset downward), then the bordered panel.
    ui_pipeline.fillQuadAlpha(chrome.scrim.x, chrome.scrim.y, chrome.scrim.w, chrome.scrim.h, .{ 0.0, 0.0, 0.0 }, 0.10 * fade);
    renderRoundedQuadAlpha(chrome.panel.x - 6, chrome.panel.y - 12, chrome.panel.w + 12, chrome.panel.h + 14, 16, .{ 0.0, 0.0, 0.0 }, 0.10 * fade);
    renderRoundedQuadAlpha(chrome.panel.x - 2, chrome.panel.y - 6, chrome.panel.w + 4, chrome.panel.h + 7, 12, .{ 0.0, 0.0, 0.0 }, 0.16 * fade);
    renderRoundedQuadAlpha(chrome.border.x, chrome.border.y, chrome.border.w, chrome.border.h, 11, border_color, 0.55 * fade);
    renderRoundedQuadAlpha(chrome.panel.x, chrome.panel.y, chrome.panel.w, chrome.panel.h, 10, panel_color, 0.98 * fade);

    // Filter field: borderless text on the panel with a divider below,
    // like Ghostty's query row.
    const pad_x: f32 = 16;
    const filter_chrome = command_palette_layout.fieldChrome(layout, window_height, pad_x, text_h);
    const filter_text_y = filter_chrome.text_y;
    var filter_text_w = filter_chrome.field.w;
    if (sessionsMode()) {
        var label_buf: [160]u8 = undefined;
        const name = i18n.commandTitle(.agent_sessions) orelse "Agent Sessions";
        const label = std.mem.print(&label_buf, "{s}  {d}", .{ name, overlayState().agent_sessions.len }) catch name;
        const width = @min(filter_text_w * 0.6, measureTitlebarText(label));
        renderTitlebarTextLimited(label, filter_chrome.field.x + filter_text_w - width, filter_text_y, muted, width);
        filter_text_w = @max(0, filter_text_w - width - pad_x);
    } else if (commandPaletteIsHistoryMode()) {
        const chip = historySourceLabel(commandPaletteState().history_source);
        const chip_w = measureTitlebarText(chip);
        const open_label = i18n.s().cmd_palette_open_conversation_center;
        const open_w = measureTitlebarText(open_label);
        const toolbar = command_palette_layout.historyToolbar(layout.box_x, layout.box_w, pad_x, open_w, chip_w, 16);
        renderTitlebarTextLimited(open_label, toolbar.open_x, filter_text_y, mixColor(fg, accent, 0.42), toolbar.open_w);
        renderTitlebarTextLimited(chip, toolbar.source_x, filter_text_y, mixColor(fg, accent, 0.20), toolbar.source_w);
        filter_text_w = toolbar.filter_w;
    }
    const filter = commandPaletteFilter();
    if (filter.len > 0) {
        renderTitlebarTextLimited(filter, filter_chrome.field.x, filter_text_y, fg, filter_text_w);
    } else {
        const placeholder = if (sessionsMode()) i18n.s().sessions_search else if (commandPaletteIsHistoryMode()) i18n.s().cmd_palette_history_search_placeholder else i18n.s().cmd_palette_filter_placeholder;
        renderTitlebarTextLimited(placeholder, filter_chrome.field.x, filter_text_y, dim, filter_text_w);
    }
    ui_pipeline.fillQuadAlpha(chrome.panel.x, filter_chrome.field.y, chrome.panel.w, 1, mixColor(bg, fg, 0.22), 0.60 * fade);

    if (sessionsMode()) {
        const first = commandPaletteFirstVisibleIndex(layout.rendered_rows);
        session_palette.render(&overlayState().agent_sessions, commandPaletteState(), layout, first, .{
            .text = renderTitlebarTextLimited,
            .columns = renderTextColumns,
            .quad = ui_pipeline.fillQuadAlpha,
            .highlight = drawPaletteHighlight,
            .fg = fg,
            .muted = muted,
            .accent = accent,
            .scale = paletteDpiScale(),
            .fade = fade,
            .now_ms = now_ms,
            .pad_x = pad_x,
            .text_h = text_h,
            .window_height = window_height,
        });
    } else if (commandPaletteIsHistoryMode()) {
        const selectable = if (history_view) |v| v.rowCount() else 0;
        if (history_view == null or selectable == 0) {
            const empty_text = i18n.s().cmd_palette_no_sessions;
            const empty_y = command_palette_layout.emptyTextY(layout, window_height, text_h);
            renderTitlebarTextLimited(empty_text, layout.box_x + @max(pad_x, (layout.box_w - measureTitlebarText(empty_text)) / 2), empty_y, muted, layout.box_w - pad_x * 2);
        } else {
            const view = history_view.?;
            const selected_ord = @min(commandPaletteState().history_selected, selectable - 1);
            const focus_item = historySelectedItemIndex(view, selected_ord);
            const first_item = historyWindowStart(view.items.len, layout.rendered_rows, focus_item);

            if (focus_item >= first_item and focus_item - first_item < layout.rendered_rows) {
                const target: f32 = @floatFromInt(focus_item - first_item);
                drawPaletteHighlight(layout, window_height, text_h, now_ms, target, accent, 0.22 * fade);
            }

            var display_row: usize = 0;
            while (display_row < layout.rendered_rows) : (display_row += 1) {
                const item_idx = first_item + display_row;
                if (item_idx >= view.items.len) break;
                const slot = command_palette_layout.rowSlot(layout, window_height, display_row, text_h);
                const text_y = slot.text_y;
                switch (view.items[item_idx]) {
                    .header => |b| {
                        const label = historyBucketLabel(b);
                        renderTitlebarTextLimited(label, @round(layout.box_x + pad_x + 2), text_y, mixColor(bg, fg, 0.40), layout.box_w - pad_x * 2 - 2);
                    },
                    .row => |ord| {
                        const row = g_command_palette_history_rows[view.filtered[ord]];
                        const selected = ord == selected_ord;
                        const row_title_color = if (selected) fg else mixColor(bg, fg, 0.86);
                        const meta_color = if (selected) mixColor(fg, accent, 0.08) else mixColor(bg, fg, 0.54);
                        const title_x = @round(layout.box_x + pad_x + 2);
                        const meta_right = layout.box_x + layout.box_w - pad_x;

                        var tbuf: [32]u8 = undefined;
                        const rel = copilot_picker.formatRelativeTime(now_ms, row.updated_at, &tbuf);
                        const rel_w = @min(measureTitlebarText(rel), @max(0, (meta_right - title_x) * 0.25));
                        renderTitlebarTextLimited(rel, meta_right - rel_w, text_y, meta_color, rel_w);
                        const tag = if (row.copilot) i18n.s().cmd_palette_sidebar_tag else row.model;
                        renderTextColumns(row.title, tag, title_x, meta_right - rel_w - 14, text_y, row_title_color, meta_color);
                    },
                }
            }
        }
    } else {
        rebuildPaletteScratch();
        if (g_palette_scratch_len == 0) {
            const empty_text = "No matching results";
            const empty_y = command_palette_layout.emptyTextY(layout, window_height, text_h);
            renderTitlebarTextLimited(empty_text, layout.box_x + @max(pad_x, (layout.box_w - measureTitlebarText(empty_text)) / 2), empty_y, muted, layout.box_w - pad_x * 2);
        } else {
            const first_row = commandPaletteFirstVisibleIndex(layout.rendered_rows);
            const sel_idx = commandPaletteState().selected;
            if (sel_idx >= first_row and sel_idx - first_row < layout.rendered_rows) {
                const target: f32 = @floatFromInt(sel_idx - first_row);
                drawPaletteHighlight(layout, window_height, text_h, now_ms, target, accent, 0.22 * fade);
            }
            var display_row: usize = 0;
            while (display_row < layout.rendered_rows) : (display_row += 1) {
                const item_idx = first_row + display_row;
                if (item_idx >= g_palette_scratch_len) break;
                const item = g_palette_scratch[item_idx];
                const selected = item_idx == commandPaletteState().selected;

                const slot = command_palette_layout.rowSlot(layout, window_height, display_row, text_h);
                const row_title_color = if (selected) fg else mixColor(bg, fg, 0.86);
                const shortcut_color = if (selected) mixColor(fg, accent, 0.08) else mixColor(bg, fg, 0.54);

                const text_y = slot.text_y;
                const title_x = @round(layout.box_x + pad_x + 2);

                switch (item) {
                    .command => |cmd_idx| {
                        const entry = COMMAND_ENTRIES[cmd_idx];
                        var shortcut_buf: [64]u8 = undefined;
                        const shortcut = commandEntryShortcut(entry, &shortcut_buf);
                        renderTextColumns(i18n.commandTitle(entry.action) orelse entry.title, shortcut, title_x, layout.box_x + layout.box_w - pad_x, text_y, row_title_color, shortcut_color);
                    },
                    .snippet => |snippet_idx| {
                        const snippet_items = snippetsState().items;
                        if (snippet_idx >= snippet_items.len) continue;
                        const snippet = snippet_items[snippet_idx];
                        const suffix = "  send";
                        renderTextColumns(snippet.name, suffix, title_x, layout.box_x + layout.box_w - pad_x, text_y, row_title_color, shortcut_color);
                    },
                    .recipe => |recipe_idx| {
                        const recipe_items = recipe_ui.recipeItems();
                        if (recipe_idx >= recipe_items.len) continue;
                        var title_buf: [recipe_store.NAME_MAX + 8]u8 = undefined;
                        const recipe_title = std.mem.print(title_buf[0..], "Recipe: {s}", .{recipe_items[recipe_idx].name}) catch "Recipe";
                        const suffix = "  new window";
                        renderTextColumns(recipe_title, suffix, title_x, layout.box_x + layout.box_w - pad_x, text_y, row_title_color, shortcut_color);
                    },
                    .password => |pw_idx| {
                        const pw_items = credential_store.paletteItems();
                        if (pw_idx >= pw_items.len) continue;
                        var title_buf: [160]u8 = undefined;
                        const pw_title = std.mem.print(title_buf[0..], "Password: {s}", .{pw_items[pw_idx].name}) catch "Password";
                        const suffix = "  copy";
                        renderTextColumns(pw_title, suffix, title_x, layout.box_x + layout.box_w - pad_x, text_y, row_title_color, shortcut_color);
                    },
                    .ssh_profile => |profile_idx| {
                        if (profile_idx >= sshState().profile_count) continue;
                        const profile = &sshState().profiles[profile_idx];
                        var title_buf: [SSH_FIELD_MAX + 5]u8 = undefined;
                        const ssh_title = std.mem.print(title_buf[0..], "SSH: {s}", .{profileField(profile, .name)}) catch "SSH";
                        var target_buf: [SSH_FIELD_MAX * 2]u8 = undefined;
                        const target = sshProfileTarget(profile, &target_buf);
                        renderTextColumns(ssh_title, target, title_x, layout.box_x + layout.box_w - pad_x, text_y, row_title_color, shortcut_color);
                    },
                    .tmux_profile => |profile_idx| {
                        if (profile_idx >= sshState().profile_count) continue;
                        const profile = &sshState().profiles[profile_idx];
                        var title_buf: [SSH_FIELD_MAX + 6]u8 = undefined;
                        const tmux_title = std.mem.print(title_buf[0..], "tmux: {s}", .{profileField(profile, .name)}) catch "tmux";
                        var target_buf: [SSH_FIELD_MAX * 2]u8 = undefined;
                        const target = sshProfileTarget(profile, target_buf[0..]);
                        renderTextColumns(tmux_title, target, title_x, layout.box_x + layout.box_w - pad_x, text_y, row_title_color, shortcut_color);
                    },
                    .ai_profile => |profile_idx| {
                        if (profile_idx >= assistantProfiles().profile_count) continue;
                        const profile = &assistantProfiles().profiles[profile_idx];
                        var title_buf: [AI_FIELD_MAX + 8]u8 = undefined;
                        const ai_title = std.mem.print(title_buf[0..], "AI: {s}", .{aiProfileField(profile, .name)}) catch "AI";
                        var tag_buf: [24]u8 = undefined;
                        const mode = aiProfileModeLabel(profile);
                        const tag = if (profile_idx == defaultAiProfileIndex())
                            (std.mem.print(tag_buf[0..], "{s} (default)", .{mode}) catch mode)
                        else
                            mode;
                        renderTextColumns(ai_title, tag, title_x, layout.box_x + layout.box_w - pad_x, text_y, row_title_color, shortcut_color);
                    },
                    .theme => |ti| {
                        const name = themes_embed.entries[ti].name;
                        const suffix = "  theme";
                        renderTextColumns(name, suffix, title_x, layout.box_x + layout.box_w - pad_x, text_y, row_title_color, shortcut_color);
                    },
                }
            }
        }
    }

    // Scrollbar indicator when more results exist than fit (short windows or
    // long result lists). The list scrolls via keyboard/click selection-follow
    // and the mouse wheel.
    const total_results = commandPaletteResultCount();
    if (total_results > layout.rendered_rows and layout.rendered_rows > 0) {
        // History mode windows over display items (rows + group headers), so the
        // thumb must track the same item-index window the list render uses, not the
        // raw-ordinal window commandPaletteFirstVisibleIndex assumes.
        const first_row = if (commandPaletteIsHistoryMode()) blk: {
            const v = history_view orelse break :blk 0;
            const selectable = v.rowCount();
            const selected_ord = if (selectable == 0) 0 else @min(commandPaletteState().history_selected, selectable - 1);
            break :blk historyWindowStart(v.items.len, layout.rendered_rows, historySelectedItemIndex(v, selected_ord));
        } else commandPaletteFirstVisibleIndex(layout.rendered_rows);
        if (command_palette_layout.scrollbar(layout, window_height, total_results, first_row)) |sb| {
            ui_pipeline.fillQuadAlpha(sb.track.x, sb.track.y, sb.track.w, sb.track.h, mixColor(bg, fg, 0.25), 0.30 * fade);
            ui_pipeline.fillQuadAlpha(sb.thumb.x, sb.thumb.y, sb.thumb.w, sb.thumb.h, accent, 0.55 * fade);
        }
    }
}

// ============================================================================
// New session / SSH launcher
// ============================================================================

const profile_codec = @import("overlays/profile_codec.zig");
const openssh_config_import = @import("../ssh/openssh_config_import.zig");
const SSH_FIELD_COUNT = ssh_profiles.SSH_FIELD_COUNT;
const SSH_FIELD_MAX = ssh_profiles.SSH_FIELD_MAX;
const SSH_PROFILE_MAX = ssh_profiles.SSH_PROFILE_MAX;
const SSH_PROFILE_NONE = ssh_profiles.SSH_PROFILE_NONE;
const SSH_LIST_MAX_VISIBLE_ROWS = ssh_profiles_layout.LIST_MAX_VISIBLE_ROWS;
const AI_FIELD_COUNT = assistant_profiles.AI_FIELD_COUNT;
const AI_FIELD_MAX = assistant_profiles.AI_FIELD_MAX;
const AI_PROFILE_MAX = assistant_profiles.AI_PROFILE_MAX;
const AI_PROFILE_NONE = assistant_profiles.AI_PROFILE_NONE;
const FEISHU_FIELD_COUNT = feishu_config.FEISHU_FIELD_COUNT;
const FEISHU_ROW_COUNT = feishu_config.FEISHU_ROW_COUNT;
const FeishuField = feishu_config.FeishuField;
const SshField = profile_codec.SshField;
const AiField = profile_codec.AiField;

const SessionAction = enum {
    local_shell,
    ssh,
    tmux,
    wsl,
    ai_chat,
    ai_history,
    port_forwarding,
    memory_center,
    settings,
    ai_history_local,
    ai_history_wsl,
    ai_history_ssh,
    connect_selected,
    load_openssh_config,
    new_ssh,
    edit_selected,
    delete_selected,
    connect_ai_selected,
    new_ai,
    edit_ai_selected,
    delete_ai_selected,
    connect,
    save,
    connect_ai,
    save_ai,
    feishu_save,
    feishu_scan,
    recipe_save,
    pair_row,
    cancel,
};

const SshListMode = ssh_profiles.SshListMode;

const AiListMode = assistant_profiles.AiListMode;

const AiHistorySourceChoice = session_launcher.AiHistorySourceChoice;

const SshProfile = profile_codec.SshProfile;
pub const AgentSshConnectResult = union(enum) {
    connected: *Surface,
    not_found,
    failed,
};

pub const DefaultAgentOpenResult = enum {
    opened,
    form_opened,
    failed,
};

const AiProfile = profile_codec.AiProfile;

const SessionLayout = struct {
    box_x: f32,
    box_top_px: f32,
    box_w: f32,
    box_h: f32,
    header_h: f32,
    filter_h: f32,
    first_row_top_px: f32,
    row_h: f32,
    /// Total rows in the active mode.
    row_count: usize,
    /// Rows that fit in the box for the current window height.
    visible_rows: usize,
    /// Index of the first rendered row (scroll offset, selection-following).
    scroll: usize,
};

pub threadlocal var g_session_launcher_visible: bool = false;
threadlocal var g_session_launcher_return_to_command_palette: bool = false;
threadlocal var g_ai_list_visible: bool = false;
threadlocal var g_ai_history_source_visible: bool = false;
// Feishu credential form rides on the session-launcher overlay plumbing
// (render/input/hit-test are all gated by sessionLauncherVisible()); openFeishuConfigForm
// sets g_session_launcher_visible so those gates fire, then feishuForm().visible
// short-circuits the launcher branches. State lives in overlayState().feishu (not a new
// top-level global — see global_state_guard; not in command_center_state — Task 2 scope).
// Launcher transient state (AI history source selection + switch-model target)
// now lives in `overlayState().session` (session_launcher.State), reached
// through `launcherState()` / `switchModelTarget()` / `setSwitchModelTarget()`.
// SSH list/form state now lives in `overlayState().ssh` (ssh_profiles.State),
// reached through `sshState()`.
// AI list/form state now lives in `overlayState().assistant_profiles` (assistant_profiles.State),
// reached through `assistantProfiles()`.

pub const RemoteAgentOpenResult = enum {
    opened,
    no_profile,
    failed,
};

pub const NamedAgentOpenResult = enum {
    opened,
    no_profile,
    unknown_profile,
    failed,
};

pub const ModelProfileSwitchResult = enum {
    switched,
    no_profile,
    unknown_profile,
    failed,
};

const SSH_PASSWORD_PROMPT_MIN_WAIT_MS: i64 = 250;
const SSH_PASSWORD_PROMPT_TIMEOUT_MS: i64 = 60_000;
const SSH_PROMPT_SCAN_MAX_COLS: usize = 4096;

pub fn sessionLauncherVisible() bool {
    return commandCenterStateSnapshot().sessionLauncherVisible();
}

/// Serialize the overlay layer (which modal is up, selection, filter) for the
/// wisptermctl `ui-state` command. Reads threadlocal command-center globals, so
/// it must run on the UI thread — AppWindow's render-tick publisher calls it and
/// hands the JSON to the ctl server thread. Complements `panes` (topology).
pub fn buildUiStateJson(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8)) !void {
    const st = commandCenterStateSnapshot();
    const history_mode = st.commandPaletteIsHistoryMode();
    // commandPaletteVisibleCount() rebuilds the filtered-results scratch, so only
    // pay for it when the palette is showing the command list.
    const visible_count: usize = if (st.command_palette_visible and !history_mode)
        commandPaletteVisibleCount()
    else
        0;
    try ctl_ui_state.writeJson(allocator, out, .{
        .command_palette_visible = st.command_palette_visible,
        .command_palette_mode = if (history_mode) .history else if (sessionsMode()) .agent_sessions else .commands,
        .command_palette_selected = st.command_palette_selected,
        .command_palette_visible_count = visible_count,
        .command_palette_filter = commandPaletteFilter(),
        .history_selected = st.command_palette_history_selected,
        .history_source = switch (st.command_palette_history_source) {
            .all => .all,
            .sidebar => .sidebar,
            .tab => .tab,
        },
        .session_launcher_visible = st.session_launcher_visible,
        .session_launcher_selected = st.session_launcher_selected,
        .settings_visible = st.settings_visible,
        .ai_form_visible = st.ai_form_visible,
        .ssh_form_visible = st.ssh_form_visible,
        .ai_list_visible = st.ai_list_visible,
        .ssh_list_visible = st.ssh_list_visible,
        .ai_history_source_visible = st.ai_history_source_visible,
        .startup_shortcuts_visible = st.startup_shortcuts_visible,
    });
}

fn commandCenterStateSnapshot() command_center_state.State {
    const palette = commandPaletteState();
    return .{
        .command_palette_visible = palette.visible,
        .command_palette_selected = palette.selected,
        .command_palette_filter_len = palette.filter_len,
        .command_palette_mode = palette.mode,
        .command_palette_history_selected = palette.history_selected,
        .command_palette_history_source = palette.history_source,
        .startup_shortcuts_visible = startup_shortcuts.g_startup_shortcuts_visible,
        .session_launcher_visible = g_session_launcher_visible,
        .session_launcher_selected = launcherState().selected,
        .session_launcher_return_to_command_palette = g_session_launcher_return_to_command_palette,
        .ssh_list_visible = sshState().list_visible,
        .ssh_form_visible = sshState().form_visible,
        .ai_list_visible = g_ai_list_visible,
        .ai_form_visible = assistantProfiles().form_visible,
        .ai_history_source_visible = g_ai_history_source_visible,
        .settings_visible = settingsState().visible,
    };
}

fn commandCenterStateCommit(state: command_center_state.State) void {
    const previous = commandCenterStateSnapshot();
    if (command_center_state.historyRowsNeedCleanup(previous, state)) {
        commandPaletteClearAgentHistoryRows();
    }
    commandCenterStateApply(state);
}

fn commandCenterStateApply(state: command_center_state.State) void {
    const palette = commandPaletteState();
    palette.visible = state.command_palette_visible;
    palette.selected = state.command_palette_selected;
    palette.filter_len = state.command_palette_filter_len;
    palette.mode = state.command_palette_mode;
    palette.history_selected = state.command_palette_history_selected;
    palette.history_source = state.command_palette_history_source;
    startup_shortcuts.g_startup_shortcuts_visible = state.startup_shortcuts_visible;
    g_session_launcher_visible = state.session_launcher_visible;
    launcherState().selected = state.session_launcher_selected;
    g_session_launcher_return_to_command_palette = state.session_launcher_return_to_command_palette;
    sshState().list_visible = state.ssh_list_visible;
    sshState().form_visible = state.ssh_form_visible;
    g_ai_list_visible = state.ai_list_visible;
    assistantProfiles().form_visible = state.ai_form_visible;
    g_ai_history_source_visible = state.ai_history_source_visible;
    settingsState().visible = state.settings_visible;
    // Feishu form isn't tracked in command_center_state; any overlay transition that goes
    // through commit clears it. openFeishuConfigForm re-sets it AFTER commandPaletteClose(),
    // so it can't be stomped on open. Prevents the feishu render gate from firing stale when
    // another launcher mode (AI list, SSH, plain launcher) reuses g_session_launcher_visible.
    feishuForm().visible = false;
    quickAiForm().visible = false;
    recipe_ui.form().hide();
    pair_ui.close();
}

pub fn sessionLauncherOpen() void {
    var state = commandCenterStateSnapshot();
    state.sessionLauncherOpen();
    commandCenterStateCommit(state);
    resetSessionLauncherTransientModes();
}

pub fn sessionLauncherOpenFromCommandPalette() void {
    var state = commandCenterStateSnapshot();
    state.sessionLauncherOpenFromCommandPalette();
    commandCenterStateCommit(state);
    resetSessionLauncherTransientModes();
}

fn resetSessionLauncherTransientModes() void {
    sshState().list_mode = .manage;
    assistantProfiles().list_mode = .manage;
    launcherState().ai_history_source_selected = 0;
}

pub fn sessionLauncherClose() void {
    var state = commandCenterStateSnapshot();
    state.sessionLauncherClose();
    commandCenterStateCommit(state);
    resetSessionLauncherTransientModes();
}

fn sessionLauncherBackOrClose() void {
    var state = commandCenterStateSnapshot();
    if (!state.sessionLauncherBackToCommandPalette()) {
        state.sessionLauncherClose();
    }
    commandCenterStateCommit(state);
    resetSessionLauncherTransientModes();
}

fn sessionLauncherCancelLabel() []const u8 {
    return if (g_session_launcher_return_to_command_palette) i18n.s().sl_back else i18n.s().sl_cancel;
}

fn markSessionLauncherReturnToCommandPalette() void {
    g_session_launcher_return_to_command_palette = true;
}

fn openAiListFromCommandPalette() void {
    openAiList();
    markSessionLauncherReturnToCommandPalette();
}

fn openMcpServersFromCommandPalette() void {
    const allocator = AppWindow.g_allocator orelse return;
    mcpState().open(allocator);
}

/// Persist the panel's servers to mcp.json AND refresh the runtime MCP tool
/// cache, so every edit (add/edit/delete/toggle) takes effect immediately with
/// no separate save or reload step. This is the panel's whole save story now —
/// there is no Ctrl-S and no manual reload key.
fn persistMcp() void {
    const allocator = AppWindow.g_allocator orelse return;
    mcpState().save(allocator) catch {};
    ai_chat.reloadMcpTools(allocator);
}

/// Open `<config-dir>/mcp.json` in the OS default text editor (creating an empty
/// template first if it doesn't exist), then close the panel. Closing avoids the
/// stale in-memory list clobbering the file the user is about to hand-edit: on
/// reopen the panel re-reads mcp.json from disk. Bound to the "Edit mcp.json"
/// action row — the panel intentionally has no in-app JSON editor.
fn openMcpJsonInEditor() void {
    const allocator = AppWindow.g_allocator orelse return;
    mcp_registry.ensureConfigFile(allocator) catch return;
    const path = mcp_registry.configPath(allocator) catch return;
    defer allocator.free(path);
    _ = platform_editor.openTextFile(allocator, .{ .path = path });
    mcpState().visible = false;
}

pub fn mcpServersVisible() bool {
    return mcpState().visible;
}

/// Append one printable-ASCII byte to `field`, going through the existing
/// `formField`/`setFormField` pair rather than reaching into mcp_servers'
/// buffers directly. Mirrors appendSshFormText's append semantics, just
/// expressed against a State that only exposes whole-field get/set.
fn appendMcpFormChar(field: mcp_servers.Field, ch: u8) void {
    const current = mcpState().formField(field);
    if (current.len >= mcp_servers.FIELD_MAX) return;
    var buf: [mcp_servers.FIELD_MAX]u8 = undefined;
    @memcpy(buf[0..current.len], current);
    buf[current.len] = ch;
    mcpState().setFormField(field, buf[0 .. current.len + 1]);
}

fn backspaceMcpFormField(field: mcp_servers.Field) void {
    const current = mcpState().formField(field);
    if (current.len == 0) return;
    var buf: [mcp_servers.FIELD_MAX]u8 = undefined;
    @memcpy(buf[0 .. current.len - 1], current[0 .. current.len - 1]);
    mcpState().setFormField(field, buf[0 .. current.len - 1]);
}

/// Typed-character input. In the list view it feeds the search filter (like the
/// SSH picker); in the form view it types into the focused text field (action
/// rows ignore it). Space is reserved as the list's enable/disable toggle, so it
/// never enters the filter.
pub fn mcpServersInsertChar(codepoint: u21) void {
    if (codepoint < 0x20 or codepoint >= 0x7f) return; // printable ASCII only
    const st = mcpState();
    switch (st.view) {
        .list => {
            if (codepoint == 0x20) return; // space toggles the selected server, not filter
            st.appendListFilter(@intCast(codepoint));
        },
        .form => {
            const field = st.form_focus.field() orelse return; // action rows take no text
            appendMcpFormChar(field, @intCast(codepoint));
        },
    }
}

/// Paste (⌘V): into the list search filter or the focused form field.
pub fn mcpServersPasteText(text: []const u8) bool {
    const st = mcpState();
    switch (st.view) {
        .list => {
            for (text) |ch| {
                if (ch > 0x20 and ch < 0x7f) st.appendListFilter(ch);
            }
            return true;
        },
        .form => {
            const field = st.form_focus.field() orelse return false;
            for (text) |ch| {
                if (ch < 0x20 or ch >= 0x7f) continue;
                appendMcpFormChar(field, ch);
            }
            return true;
        },
    }
}

/// Enter on a list row: edit the highlighted server, or run the highlighted
/// action row (new server / edit mcp.json / close).
fn mcpRunListRow() AppWindow.UiEffect {
    const st = mcpState();
    switch (st.listActionForRow(st.list_selected)) {
        .server => if (st.selectedServerIndex()) |i| st.beginEdit(i),
        .new_server => st.beginAdd(),
        .edit_json => openMcpJsonInEditor(),
        .close => st.visible = false,
    }
    return .repaint;
}

/// Kick off a background "Test" probe against the command/args currently typed
/// in the form — so it tests exactly what you see, whether adding or editing.
fn mcpStartProbeFromForm() AppWindow.UiEffect {
    const st = mcpState();
    // ponytail: single in-flight probe — re-pressing Test while one runs just
    // repaints instead of racing a second probe thread against `probe`.
    if (st.probe.status == .running) return .repaint;
    const command = st.formField(.command);
    if (command.len == 0) {
        st.form_error = error.EmptyCommand;
        return .repaint;
    }
    const allocator = AppWindow.g_allocator orelse return .none;
    var args_buf: [64][]const u8 = undefined;
    var args_len: usize = 0;
    var it = std.mem.tokenizeAny(u8, st.formField(.args), " \t");
    while (it.next()) |tok| {
        if (args_len >= args_buf.len) break;
        args_buf[args_len] = tok;
        args_len += 1;
    }
    st.form_error = null;
    st.probe.status = .running;
    st.probe.target_index = st.editing_index;
    const name = std.mem.trim(u8, st.formField(.name), " \t");
    mcp_probe.start(allocator, command, args_buf[0..args_len], if (name.len > 0) name else null, mcpProbeDone, @ptrCast(st));
    return .repaint;
}

/// Enter/activation on a form row: save (any field row or the Save row), test,
/// delete, or cancel. Save and delete auto-persist + reload (see `persistMcp`).
fn mcpRunFormRow() AppWindow.UiEffect {
    const st = mcpState();
    switch (st.form_focus) {
        .name, .command, .args, .save => {
            st.commitForm() catch |err| {
                st.form_error = err;
                return .repaint;
            };
            st.form_error = null;
            st.view = .list;
            persistMcp();
        },
        .test_conn => return mcpStartProbeFromForm(),
        .delete => {
            if (st.editing_index != mcp_servers.EDIT_INDEX_NONE) {
                st.removeAt(st.editing_index);
                persistMcp();
            }
            st.view = .list;
        },
        .cancel => st.view = .list,
    }
    return .repaint;
}

/// Keyboard handling for the MCP servers panel. The list view is a filterable
/// picker: type to filter, ↑↓/Tab to move, Enter to activate the highlighted
/// row, Space to enable/disable the highlighted server, Esc to clear the filter
/// or close. The form view walks its rows with Tab/↑↓ and activates with Enter.
/// There is no Ctrl-S or reload key — every mutation persists immediately.
pub fn mcpServersHandleKey(ev: input_key.KeyEvent) AppWindow.UiEffect {
    const st = mcpState();
    switch (st.view) {
        .list => switch (ev.key) {
            .arrow_up => st.moveSelection(-1),
            .arrow_down, .tab => st.moveSelection(1),
            .backspace => st.backspaceListFilter(),
            .enter => return mcpRunListRow(),
            .space => {
                if (st.selectedServerIndex()) |i| {
                    st.toggleAt(i);
                    persistMcp();
                } else return .none;
            },
            .escape => {
                if (st.list_filter_len > 0) st.clearListFilter() else st.visible = false;
            },
            else => return .none,
        },
        .form => switch (ev.key) {
            .tab, .arrow_down => st.formFocusNext(),
            .arrow_up => st.formFocusPrev(),
            .backspace => if (st.form_focus.field()) |f| backspaceMcpFormField(f) else return .none,
            .enter => return mcpRunFormRow(),
            .escape => st.view = .list,
            else => return .none,
        },
    }
    return .repaint;
}

/// `mcp_probe.start`'s completion callback — runs on its worker thread, not
/// the UI thread. `ctx` is the `*mcp_servers.State` pointer captured via
/// `mcpState()` back on the main thread when the probe was started (in
/// `mcpServersHandleKey`'s `.key_t` case). It is deliberately NOT re-derived
/// by calling `mcpState()` here: `g_overlay_state` is `threadlocal`, so
/// invoking `mcpState()` from this thread would silently resolve to a
/// different, never-initialized copy and the result would never reach the
/// UI's real state.
// ponytail: `probe`'s fixed-buffer fields are written here without a lock.
// The single in-flight guard (see `.key_t`) plus POD copy semantics make the
// worst case one stale render frame, not corruption; upgrade to a
// mutex-guarded channel (see assistant/quick_verify.zig) if that ever needs
// tightening.
fn mcpProbeDone(ctx: *anyopaque, r: mcp_probe.Result) void {
    const st: *mcp_servers.State = @ptrCast(@alignCast(ctx));
    st.applyProbeResult(st.probe.target_index, r);
    window_backend.postWakeup();
}

pub fn sessionLauncherInsertChar(codepoint: u21) void {
    if (codepoint < 0x20 or codepoint == 0x7f) return;
    if (pair_ui.form().visible) {
        if (AppWindow.g_allocator) |allocator| pair_ui.insertChar(allocator, codepoint);
        return AppWindow.applyUiEffect(.{ .needs_rebuild = true });
    }
    if (recipe_ui.form().visible) {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(codepoint, &buf) catch return;
        recipe_ui.form().append(buf[0..n]);
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        return;
    }
    if (feishuForm().visible) {
        const field = feishuConfig().focusedField() orelse return;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(codepoint, &buf) catch return;
        feishuConfig().append(field, buf[0..n]);
        return;
    }
    if (quickAiForm().visible) {
        if (quickAi().focus != quick_ai_config.ROW_KEY) return;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(codepoint, &buf) catch return;
        quickAi().append(buf[0..n]);
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        return;
    }
    if (sshState().list_visible) {
        appendSshListFilterCodepoint(codepoint);
        return;
    }
    if (sshState().form_visible) {
        if (codepoint > 0x7f) return;
        if (sshState().focus >= SSH_FIELD_COUNT) return;
        const field = sshState().focus;
        if (field == @backingInt(SshField.auth_method) or field == @backingInt(SshField.proxy_type)) return; // ←/→ toggle, not free text
        if (sshState().lens[field] >= SSH_FIELD_MAX) return;
        sshState().bufs[field][sshState().lens[field]] = @intCast(codepoint);
        sshState().lens[field] += 1;
        return;
    }
    if (assistantProfiles().form_visible) {
        if (assistantProfiles().focus >= AI_FIELD_COUNT) return;
        appendAiFormCodepoint(assistantProfiles().focus, codepoint);
    }
}

pub fn sessionLauncherPasteText(text: []const u8) bool {
    if (pair_ui.form().visible) {
        if (AppWindow.g_allocator) |allocator| pair_ui.paste(allocator, text);
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        return true;
    }
    if (recipe_ui.form().visible) {
        recipe_ui.form().append(text);
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        return true;
    }
    if (feishuForm().visible) {
        const field = feishuConfig().focusedField() orelse return false;
        feishuConfig().append(field, text);
        return true;
    }
    if (quickAiForm().visible) {
        if (quickAi().focus != quick_ai_config.ROW_KEY) return false;
        quickAi().append(text);
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        return true;
    }
    if (sshState().list_visible) {
        appendSshListFilterText(text);
        return true;
    }
    if (assistantProfiles().form_visible) {
        if (assistantProfiles().focus >= AI_FIELD_COUNT) return false;
        appendAiFormText(assistantProfiles().focus, text);
        return true;
    }
    if (sshState().form_visible) {
        if (sshState().focus >= SSH_FIELD_COUNT) return false;
        if (sshState().focus == @backingInt(SshField.auth_method) or sshState().focus == @backingInt(SshField.proxy_type)) return true; // toggle field, ignore paste
        appendSshFormText(sshState().focus, text);
        return true;
    }
    return false;
}

fn aiHistorySourceSshRow() usize {
    return if (platform_pty_command.sessionLauncherWslRow() != null) 2 else 1;
}

fn aiHistorySourceCancelRow() usize {
    return aiHistorySourceSshRow() + 1;
}

fn aiHistorySourceRowCount() usize {
    return aiHistorySourceCancelRow() + 1;
}

fn aiHistorySourceChoiceForRow(row: usize) ?AiHistorySourceChoice {
    if (row == 0) return .local;
    if (platform_pty_command.sessionLauncherWslRow()) |wsl_row| {
        if (row == wsl_row - 1) return .wsl;
    }
    if (row == aiHistorySourceSshRow()) return .ssh;
    return null;
}

fn handleAiHistorySourceKey(ev: input_key.KeyEvent) void {
    const row_count = aiHistorySourceRowCount();
    switch (ev.key) {
        .arrow_down, .tab => launcherState().historySourceNext(row_count),
        .arrow_up => launcherState().historySourcePrev(row_count),
        .enter => runAiHistorySourceRow(launcherState().ai_history_source_selected),
        .key_l => runAiHistorySourceRow(0),
        .key_w => {
            if (platform_pty_command.sessionLauncherWslRow() != null) runAiHistorySourceRow(1);
        },
        .key_s => runAiHistorySourceRow(aiHistorySourceSshRow()),
        else => {},
    }
}

pub fn sessionLauncherHandleKey(ev: input_key.KeyEvent) AppWindow.UiEffect {
    sessionLauncherHandleKeyImpl(ev);
    return .repaint;
}

fn sessionLauncherHandleKeyImpl(ev: input_key.KeyEvent) void {
    if (pair_ui.form().visible) {
        const allocator = AppWindow.g_allocator orelse return;
        return performPairAction(pair_ui.handleKey(allocator, ev));
    }
    if (recipe_ui.form().visible) {
        switch (ev.key) {
            .tab, .arrow_down => recipe_ui.form().focusNextRow(),
            .arrow_up => recipe_ui.form().focusPrevRow(),
            .enter => submitRecipeForm(),
            .backspace => recipe_ui.form().backspace(),
            .escape => closeRecipeForm(),
            else => {},
        }
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        return;
    }
    if (feishuForm().visible) {
        switch (ev.key) {
            .tab, .arrow_down => feishuConfig().focusNextRow(),
            .arrow_up => feishuConfig().focusPrevRow(),
            .arrow_left, .arrow_right => feishuConfig().toggleFocusedBool(),
            .enter => switch (feishuConfig().focus) {
                feishu_config.SAVE_ROW => saveFeishuConfig(),
                feishu_config.SCAN_ROW => startFeishuRegistration(),
                else => feishuConfig().toggleFocusedBool(), // toggle rows flip; field rows no-op
            },
            .backspace => if (feishuConfig().focusedField()) |f| feishuConfig().backspace(f),
            .escape => closeFeishuConfigForm(),
            else => {},
        }
        return;
    }
    if (quickAiForm().visible) {
        switch (ev.key) {
            .tab, .arrow_down => quickAi().focusNextRow(),
            .arrow_up => quickAi().focusPrevRow(),
            .enter => switch (quickAi().focus) {
                quick_ai_config.ROW_OPEN_REGISTER => openQuickAiUrl(quick_ai_config.REGISTER_URL),
                quick_ai_config.ROW_OPEN_TUTORIAL => openQuickAiUrl(quick_ai_config.TUTORIAL_URL),
                quick_ai_config.ROW_KEY => quickAi().focus = quick_ai_config.ROW_VERIFY,
                quick_ai_config.ROW_VERIFY => startQuickAiVerify(),
                else => {},
            },
            .backspace => if (quickAi().focus == quick_ai_config.ROW_KEY) quickAi().backspace(),
            .escape => closeQuickAiForm(),
            else => {},
        }
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        return;
    }
    if (ev.key == .escape) {
        if (sshState().list_visible and sshState().list_filter_len > 0) {
            clearSshListFilter();
            return;
        }
        if (sshState().list_visible and sshState().list_mode == .ai_history_select) {
            openAiHistorySourcePicker();
            return;
        }
        sessionLauncherBackOrClose();
        return;
    }

    if (!sshState().form_visible and !assistantProfiles().form_visible) {
        if (g_ai_history_source_visible) {
            handleAiHistorySourceKey(ev);
            return;
        }
        if (sshState().list_visible) {
            handleSshListKey(ev);
            return;
        }
        if (g_ai_list_visible) {
            handleAiListKey(ev);
            return;
        }
        switch (ev.key) {
            .arrow_down, .tab => launcherState().selected = (launcherState().selected + 1) % platform_pty_command.sessionLauncherRowCount(),
            .arrow_up => launcherState().selected = if (launcherState().selected == 0) platform_pty_command.sessionLauncherRowCount() - 1 else launcherState().selected - 1,
            .enter => runSessionLauncherRow(launcherState().selected),
            .key_p => {
                launcherState().selected = 0;
                runSessionLauncherRow(launcherState().selected);
            },
            .key_s => {
                launcherState().selected = 1;
                runSessionLauncherRow(launcherState().selected);
            },
            .key_w => {
                if (platform_pty_command.sessionLauncherWslRow()) |wsl_row| {
                    launcherState().selected = wsl_row;
                    runSessionLauncherRow(launcherState().selected);
                }
            },
            .key_a => {
                launcherState().selected = platform_pty_command.sessionLauncherAiAgentRow();
                runSessionLauncherRow(launcherState().selected);
            },
            .key_h => {
                launcherState().selected = platform_pty_command.sessionLauncherAiHistoryRow();
                runSessionLauncherRow(launcherState().selected);
            },
            else => {},
        }
        return;
    }

    if (assistantProfiles().form_visible) {
        switch (ev.key) {
            .tab, .arrow_down => assistantProfiles().focusNextRow(),
            .arrow_up => assistantProfiles().focusPrevRow(),
            .arrow_right => _ = cycleFocusedAiFormChoice(true),
            .arrow_left => _ = cycleFocusedAiFormChoice(false),
            .backspace => {
                if (assistantProfiles().focus < AI_FIELD_COUNT) backspaceAiFormField(assistantProfiles().focus);
            },
            .enter => runAiFormFocusAction(),
            else => {},
        }
        return;
    }

    switch (ev.key) {
        .tab, .arrow_down => sshState().focusNextRow(),
        .arrow_up => sshState().focusPrevRow(),
        .arrow_right => _ = cycleFocusedSshFormChoice(true),
        .arrow_left => _ = cycleFocusedSshFormChoice(false),
        .backspace => {
            // auth_method is a ←/→ toggle, not a text field — never backspace it.
            if (sshState().focus < SSH_FIELD_COUNT and sshState().focus != @backingInt(SshField.auth_method) and sshState().focus != @backingInt(SshField.proxy_type) and sshState().lens[sshState().focus] > 0) sshState().lens[sshState().focus] -= 1;
        },
        .enter => runSshFormFocusAction(),
        else => {},
    }
}

/// Mouse-wheel handling for the session launcher. Scrolls by moving the active
/// mode's selected/focused row (the view follows it), clamped at the ends so the
/// wheel never wraps. Positive delta scrolls toward the top, mirroring
/// whatsNewHandleScroll().
pub fn sessionLauncherHandleScroll(delta_y: f64) void {
    if (!sessionLauncherVisible()) return;
    const step: i32 = if (delta_y > 0) -1 else if (delta_y < 0) 1 else 0;
    if (step == 0) return;
    const count = sessionActiveRowCount();
    if (count == 0) return;
    const sel = sessionActiveSelectionPtr();
    if (step < 0) {
        if (sel.* == 0) return;
        sel.* -= 1;
    } else {
        if (sel.* + 1 >= count) return;
        sel.* += 1;
    }
}

pub fn sessionLauncherContainsPoint(xpos: f64, ypos: f64, window_width: f32, window_height: f32, top_offset: f32) bool {
    const layout = sessionLayout(window_width, window_height, top_offset);
    const x: f32 = @floatCast(xpos);
    const y: f32 = @floatCast(ypos);
    return x >= layout.box_x and x <= layout.box_x + layout.box_w and
        y >= layout.box_top_px and y <= layout.box_top_px + layout.box_h;
}

pub fn sessionLauncherExecuteAt(xpos: f64, ypos: f64, window_width: f32, window_height: f32, top_offset: f32) bool {
    const action = sessionHitTest(xpos, ypos, window_width, window_height, top_offset) orelse return false;
    switch (action) {
        .local_shell => openLocalShellSession(),
        .ssh => openSshList(),
        .tmux => openTmuxSshPicker(),
        .wsl => openWslSession(),
        .ai_chat => openDefaultAiSession(),
        .ai_history => openAiHistorySourcePicker(),
        .port_forwarding => openPortForwardingPage(),
        .memory_center => openMemoryCenterPage(),
        .settings => settingsPageOpen(),
        .ai_history_local => openLocalAiHistorySession(),
        .ai_history_wsl => openWslAiHistorySession(),
        .ai_history_ssh => openAiHistorySshPicker(),
        .connect_selected => runSshListRow(sshState().list_selected),
        .load_openssh_config => loadOpenSshConfigDefault(),
        .new_ssh => openSshFormNew(),
        .edit_selected => openSshEditPicker(),
        .delete_selected => openSshDeletePicker(),
        .connect_ai_selected => runAiListRow(assistantProfiles().list_selected),
        .new_ai => openAiFormNew(),
        .edit_ai_selected => openAiEditPicker(),
        .delete_ai_selected => openAiDeletePicker(),
        .connect => connectSshFromForm(),
        .save => saveSshFormOnly(),
        .connect_ai => connectAiFromForm(),
        .save_ai => saveAiFormOnly(),
        .feishu_save => saveFeishuConfig(),
        .feishu_scan => startFeishuRegistration(),
        .recipe_save => submitRecipeForm(),
        .pair_row => performPairAction(pair_ui.form().activate()),
        .cancel => sessionLauncherBackOrClose(),
    }
    return true;
}

fn openLocalShellSession() void {
    sessionLauncherClose();
    _ = AppWindow.spawnConfiguredLocalShellTab();
}

fn openWslSession() void {
    sessionLauncherClose();
    var command_buf: [1024]u8 = undefined;
    const command = platform_pty_command.wslInteractiveCommand(command_buf[0..], null) orelse return;
    _ = AppWindow.spawnTabWithCommandUtf8(command);
}

fn openAiHistorySourcePicker() void {
    g_session_launcher_visible = false;
    sshState().list_visible = false;
    sshState().form_visible = false;
    g_ai_list_visible = false;
    assistantProfiles().form_visible = false;
    g_ai_history_source_visible = true;
    launcherState().ai_history_source_selected = 0;
}

fn openLocalAiHistorySession() void {
    sessionLauncherClose();
    _ = AppWindow.spawnAiHistoryTab(.{
        .id = "local",
        .name = "Local",
        .target = .local,
    });
}

fn openWslAiHistorySession() void {
    sessionLauncherClose();
    _ = AppWindow.spawnAiHistoryTab(.{
        .id = "wsl-default",
        .name = "WSL",
        .target = .{ .wsl = .{} },
    });
}

fn openAiHistorySshPicker() void {
    loadSshProfiles();
    openSshProfilePicker(.ai_history_select);
}

fn openSshAiHistorySession(profile_idx: usize) void {
    if (profile_idx >= sshState().profile_count) return;
    const profile = &sshState().profiles[profile_idx];
    const name = profileField(profile, .name);
    sessionLauncherClose();
    _ = AppWindow.spawnAiHistoryTab(.{
        .id = name,
        .name = name,
        .target = .{ .ssh = .{ .profile_name = name } },
    });
}

fn runAiHistorySourceRow(row: usize) void {
    if (aiHistorySourceChoiceForRow(row)) |choice| {
        switch (choice) {
            .local => openLocalAiHistorySession(),
            .wsl => openWslAiHistorySession(),
            .ssh => openAiHistorySshPicker(),
        }
    } else {
        sessionLauncherClose();
    }
}

fn sessionLauncherActionForRow(row: usize) ?SessionAction {
    if (row >= platform_pty_command.sessionLauncherRowCount()) return null;
    if (row == 0) return .local_shell;
    if (row == 1) return .ssh;
    if (row == platform_pty_command.sessionLauncherTmuxRow()) return .tmux;
    if (platform_pty_command.sessionLauncherWslRow()) |wsl_row| {
        if (row == wsl_row) return .wsl;
    }
    if (row == platform_pty_command.sessionLauncherAiAgentRow()) return .ai_chat;
    if (row == platform_pty_command.sessionLauncherAiHistoryRow()) return .ai_history;
    if (row == platform_pty_command.sessionLauncherPortForwardRow()) return .port_forwarding;
    if (row == platform_pty_command.sessionLauncherMemoryCenterRow()) return .memory_center;
    if (row == platform_pty_command.sessionLauncherSettingsRow()) return .settings;
    return null;
}

fn runSessionLauncherRow(row: usize) void {
    switch (sessionLauncherActionForRow(row) orelse return) {
        .local_shell => openLocalShellSession(),
        .ssh => openSshList(),
        .tmux => openTmuxSshPicker(),
        .wsl => openWslSession(),
        .ai_chat => openDefaultAiSession(),
        .ai_history => openAiHistorySourcePicker(),
        .port_forwarding => openPortForwardingPage(),
        .memory_center => openMemoryCenterPage(),
        .settings => settingsPageOpen(),
        else => {},
    }
}

fn openPortForwardingPage() void {
    sessionLauncherClose();
    _ = AppWindow.spawnPortForwardingTab();
}

fn openMemoryCenterPage() void {
    sessionLauncherClose();
    _ = AppWindow.spawnMemoryCenterTab();
}

fn openSshList() void {
    loadSshProfiles();
    g_session_launcher_visible = false;
    g_ai_history_source_visible = false;
    sshState().list_visible = true;
    sshState().form_visible = false;
    sshState().list_mode = .manage;
    clearSshDeleteSelection();
    clearSshListFilter();
    clampSshListSelection();
}

fn openSshEditPicker() void {
    openSshProfilePicker(.edit_select);
}

fn openSshDeletePicker() void {
    openSshProfilePicker(.delete_select);
}

fn openSshProfilePicker(mode: SshListMode) void {
    if (sshState().profile_count == 0 and mode != .ai_history_select and mode != .tmux_connect) return;
    g_session_launcher_visible = false;
    g_ai_history_source_visible = false;
    sshState().list_visible = true;
    sshState().form_visible = false;
    sshState().list_mode = mode;
    if (mode == .delete_select) clearSshDeleteSelection();
    clearSshListFilter();
    clampSshListSelection();
}

fn openSshFormNew() void {
    clearSshForm();
    sshState().edit_index = SSH_PROFILE_NONE;
    openSshForm();
}

fn openSshFormEdit(index: usize) void {
    if (index >= sshState().profile_count) return;
    clearSshForm();
    for (0..SSH_FIELD_COUNT) |i| {
        sshState().lens[i] = @min(sshState().profiles[index].lens[i], SSH_FIELD_MAX);
        @memcpy(sshState().bufs[i][0..sshState().lens[i]], sshState().profiles[index].fields[i][0..sshState().lens[i]]);
    }
    sshState().edit_index = index;
    openSshForm();
}

fn openSshForm() void {
    sshState().list_visible = false;
    g_session_launcher_visible = false;
    g_ai_history_source_visible = false;
    sshState().form_visible = true;
    sshState().focus = @backingInt(SshField.name);
    if (sshState().lens[@backingInt(SshField.port)] == 0) {
        sshState().bufs[@backingInt(SshField.port)][0] = '2';
        sshState().bufs[@backingInt(SshField.port)][1] = '2';
        sshState().lens[@backingInt(SshField.port)] = 2;
    }
}

fn clearSshForm() void {
    sshState().lens = @splat(0);
    sshState().bufs[@backingInt(SshField.port)][0] = '2';
    sshState().bufs[@backingInt(SshField.port)][1] = '2';
    sshState().lens[@backingInt(SshField.port)] = 2;
    appendSshFormText(@backingInt(SshField.auth_method), profile_codec.defaultSshFormAuthMethod());
}

fn handleSshListKey(ev: input_key.KeyEvent) void {
    const row_count = sshListRowCount();
    switch (ev.key) {
        .arrow_down, .tab => sshState().list_selected = (sshState().list_selected + 1) % row_count,
        .arrow_up => sshState().list_selected = if (sshState().list_selected == 0) row_count - 1 else sshState().list_selected - 1,
        .enter => runSshListRow(sshState().list_selected),
        .space => {
            if (sshState().list_mode == .delete_select) {
                _ = toggleSshDeleteSelectionAtVisibleRow(sshState().list_selected);
            }
        },
        .backspace => backspaceSshListFilter(),
        else => {},
    }
}

fn sshListRowCount() usize {
    // Pure row arithmetic lives in ssh_profiles_layout; this thin orchestrator
    // snapshots the active mode + filtered profile count and delegates.
    return ssh_profiles_layout.listRowCount(sshState().list_mode, sshVisibleProfileCount());
}

const SshManageAction = ssh_profiles_layout.ManageAction;

fn sshManageActionForRow(row: usize, visible_profile_count: usize) SshManageAction {
    return ssh_profiles_layout.manageActionForRow(row, visible_profile_count);
}

fn sshListFilter() []const u8 {
    return sshState().listFilter();
}

fn clearSshListFilter() void {
    sshState().clearListFilter();
    resetSshListSelection();
}

fn backspaceSshListFilter() void {
    if (sshState().list_filter_len == 0) return;
    sshState().list_filter_len -= 1;
    resetSshListSelection();
}

fn appendSshListFilterCodepoint(codepoint: u21) void {
    if (codepoint > 0x7f) return;
    if (sshState().list_filter_len >= sshState().list_filter_buf.len) return;
    sshState().list_filter_buf[sshState().list_filter_len] = @intCast(codepoint);
    sshState().list_filter_len += 1;
    resetSshListSelection();
}

fn appendSshListFilterText(text: []const u8) void {
    for (text) |ch| {
        if (ch < 0x20 or ch == 0x7f) continue;
        if (sshState().list_filter_len >= sshState().list_filter_buf.len) break;
        sshState().list_filter_buf[sshState().list_filter_len] = ch;
        sshState().list_filter_len += 1;
    }
    resetSshListSelection();
}

fn sshProfileMatchesFilter(profile: *const SshProfile) bool {
    const filter = sshListFilter();
    if (filter.len == 0) return true;
    if (containsIgnoreCase(profileField(profile, .name), filter)) return true;
    if (containsIgnoreCase(profileField(profile, .ip), filter)) return true;
    if (containsIgnoreCase(profileField(profile, .user), filter)) return true;
    if (containsIgnoreCase(profileField(profile, .port), filter)) return true;
    if (containsIgnoreCase(profileField(profile, .proxy_jump), filter)) return true;
    var target_buf: [SSH_FIELD_MAX * 2]u8 = undefined;
    return containsIgnoreCase(sshProfileTarget(profile, target_buf[0..]), filter);
}

fn sshVisibleProfileCount() usize {
    var count: usize = 0;
    for (0..sshState().profile_count) |idx| {
        if (sshProfileMatchesFilter(&sshState().profiles[idx])) count += 1;
    }
    return count;
}

fn sshVisibleProfileIndexAt(visible_row: usize) ?usize {
    var count: usize = 0;
    for (0..sshState().profile_count) |idx| {
        if (!sshProfileMatchesFilter(&sshState().profiles[idx])) continue;
        if (count == visible_row) return idx;
        count += 1;
    }
    return null;
}

fn clampSshListSelection() void {
    const row_count = sshListRowCount();
    if (row_count == 0) {
        sshState().list_selected = 0;
        return;
    }
    sshState().list_selected = @min(sshState().list_selected, row_count - 1);
}

fn resetSshListSelection() void {
    sshState().list_selected = 0;
    clampSshListSelection();
}

fn clearSshDeleteSelection() void {
    @memset(sshState().delete_selected[0..], false);
}

fn sshDeleteSelectionCount() usize {
    var count: usize = 0;
    for (0..sshState().profile_count) |idx| {
        if (sshState().delete_selected[idx]) count += 1;
    }
    return count;
}

fn toggleSshDeleteSelectionAtVisibleRow(row: usize) bool {
    const profile_idx = sshVisibleProfileIndexAt(row) orelse return false;
    if (profile_idx >= sshState().profile_count) return false;
    sshState().delete_selected[profile_idx] = !sshState().delete_selected[profile_idx];
    return true;
}

fn deleteSelectedSshProfiles() usize {
    var write_idx: usize = 0;
    var deleted: usize = 0;
    for (0..sshState().profile_count) |read_idx| {
        if (sshState().delete_selected[read_idx]) {
            deleted += 1;
            continue;
        }
        if (write_idx != read_idx) {
            sshState().profiles[write_idx] = sshState().profiles[read_idx];
        }
        write_idx += 1;
    }
    if (deleted == 0) return 0;
    sshState().profile_count = write_idx;
    clearSshDeleteSelection();
    clampSshListSelection();
    if (AppWindow.g_allocator) |allocator| saveSshProfiles(allocator);
    return deleted;
}

fn sshField(field: SshField) []const u8 {
    const idx: usize = @backingInt(field);
    return sshState().bufs[idx][0..sshState().lens[idx]];
}

const profileField = profile_codec.profileField;

fn parseSshAuthMethod(value: []const u8) ?ssh_connection.SshAuthMethod {
    return ssh_connection.SshAuthMethod.parse(std.mem.trim(u8, value, " \t\r\n"));
}

fn defaultSshAuthMethodForPassword(password: []const u8) ssh_connection.SshAuthMethod {
    return if (password.len > 0) .password else .credentials;
}

fn sshFormAuthMethod() ?ssh_connection.SshAuthMethod {
    const raw = sshField(.auth_method);
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return defaultSshAuthMethodForPassword(sshField(.password));
    return parseSshAuthMethod(raw);
}

/// Cycle the auth-method form field to the next/previous valid method. The field
/// is constrained to password/key/credentials, so users toggle with ←/→ instead
/// of typing an arbitrary string.
fn cycleSshFormAuthMethod(forward: bool) void {
    const idx = @backingInt(SshField.auth_method);
    const current: ssh_connection.SshAuthMethod = sshFormAuthMethod() orelse .credentials;
    const next = current.cycle(forward).fieldValue();
    const len = @min(next.len, SSH_FIELD_MAX);
    @memcpy(sshState().bufs[idx][0..len], next[0..len]);
    sshState().lens[idx] = len;
}

/// Advance the focused SSH form row if it is a ←/→ choice row (auth method).
/// Shared by the arrow keys and a mouse click on the row (click = forward).
/// Returns whether the focused row was a choice row.
fn cycleFocusedSshFormChoice(forward: bool) bool {
    if (sshState().focus == @backingInt(SshField.proxy_type)) {
        const kind = ssh_connection.network_proxy.Kind.parse(sshField(.proxy_type)) orelse .none;
        sshState().setFormField(.proxy_type, kind.cycle(forward).fieldValue());
        return true;
    }
    if (sshState().focus != @backingInt(SshField.auth_method)) return false;
    cycleSshFormAuthMethod(forward);
    return true;
}

/// Auth-method row display: current method name plus the ←/→ toggle affordance.
fn sshAuthMethodDisplay() []const u8 {
    const S = struct {
        threadlocal var buf: [48]u8 = undefined;
    };
    const m: ssh_connection.SshAuthMethod = sshFormAuthMethod() orelse .credentials;
    return std.mem.print(&S.buf, "{s}   <-/->", .{m.fieldValue()}) catch m.fieldValue();
}

fn sshProxyTypeDisplay() []const u8 {
    const kind = ssh_connection.network_proxy.Kind.parse(sshField(.proxy_type)) orelse .none;
    const label = switch (kind) {
        .none => i18n.s().sl_ssh_proxy_none,
        .socks5 => "SOCKS5",
        .http => "HTTP CONNECT",
    };
    return std.mem.print(&sshState().proxy_display_buf, "{s}   <-/->", .{label}) catch label;
}

fn sshProfileAuthMethod(profile: *const SshProfile) ?ssh_connection.SshAuthMethod {
    const raw = profileField(profile, .auth_method);
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return defaultSshAuthMethodForPassword(profileField(profile, .password));
    return parseSshAuthMethod(raw);
}

fn isIdentityFileSafe(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |ch| {
        if (ch < 0x20 or ch == 0x7f) return false;
    }
    return true;
}

fn sshConnectionFromProfile(profile: *const SshProfile) ?ssh_connection.SshConnection {
    const ip = profileField(profile, .ip);
    const user = profileField(profile, .user);
    const port = profileField(profile, .port);
    const password = profileField(profile, .password);
    const proxy_jump = profileField(profile, .proxy_jump);
    const auth_method = sshProfileAuthMethod(profile) orelse return null;
    const identity_file = profileField(profile, .identity_file);
    if (ip.len == 0 or user.len == 0) return null;
    if (!isSshTokenSafe(ip) or !isSshTokenSafe(user)) return null;
    if (port.len > 0 and !isPortTokenSafe(port)) return null;
    if (!command_palette_model.isProxyJumpSafe(proxy_jump)) return null;
    if (auth_method == .password and password.len == 0) return null;
    if (auth_method == .key and !isIdentityFileSafe(identity_file)) return null;

    var conn = ssh_connection.SshConnection.fromParts(.{
        .user = user,
        .host = ip,
        .port = port,
        .proxy_jump = proxy_jump,
        .password = password,
        .auth_method = auth_method,
        .identity_file = identity_file,
    });
    conn.network_proxy = ssh_connection.network_proxy.Config.fromFields(
        profileField(profile, .proxy_type),
        profileField(profile, .proxy_host),
        profileField(profile, .proxy_port),
    ) orelse return null;
    if (!conn.network_proxy.allowsJump(proxy_jump)) return null;
    conn.legacy_algorithms = AppWindow.g_ssh_legacy_algorithms;
    return conn;
}

fn findSshProfileIndex(identifier_raw: []const u8) ?usize {
    loadSshProfiles();
    return findLoadedSshProfileIndex(identifier_raw);
}

fn findLoadedSshProfileIndex(identifier_raw: []const u8) ?usize {
    const identifier = std.mem.trim(u8, identifier_raw, " \t\r\n");
    if (identifier.len == 0) return null;

    for (0..sshState().profile_count) |idx| {
        if (std.ascii.eqlIgnoreCase(identifier, profileField(&sshState().profiles[idx], .name))) return idx;
    }
    for (0..sshState().profile_count) |idx| {
        if (std.ascii.eqlIgnoreCase(identifier, profileField(&sshState().profiles[idx], .ip))) return idx;
    }
    return null;
}

pub fn agentConnectSshProfile(identifier: []const u8) AgentSshConnectResult {
    const idx = findSshProfileIndex(identifier) orelse return .not_found;
    const surface = connectSshProfileReturningSurface(idx) orelse return .failed;
    return .{ .connected = surface };
}

pub fn aiHistoryConnectSshProfile(identifier: []const u8, remote_command: []const u8) AgentSshConnectResult {
    const idx = findSshProfileIndex(identifier) orelse return .not_found;
    const surface = connectSshProfileReturningSurfaceWithCommand(idx, remote_command) orelse return .failed;
    return .{ .connected = surface };
}

pub fn aiHistorySshConnection(identifier: []const u8) ?ssh_connection.SshConnection {
    const idx = findSshProfileIndex(identifier) orelse return null;
    if (idx >= sshState().profile_count) return null;
    return sshConnectionFromProfile(&sshState().profiles[idx]);
}

/// Enumerate the saved SSH profile names (UI thread; loads the threadlocal
/// store on demand). Returns an owned slice of owned name strings — the caller
/// frees each name and then the slice. Used by the Skill Center to build one
/// scan column per SSH profile. Empty/unsafe names are skipped.
pub fn sshProfileNames(allocator: std.mem.Allocator) ![][]u8 {
    loadSshProfiles();
    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |n| allocator.free(n);
        out.deinit(allocator);
    }
    for (0..sshState().profile_count) |idx| {
        const name = profileField(&sshState().profiles[idx], .name);
        if (name.len == 0) continue;
        try out.append(allocator, try allocator.dupe(u8, name));
    }
    return out.toOwnedSlice(allocator);
}

const copySshProfileField = profile_codec.copySshProfileField;

const makeSshProfile = profile_codec.makeSshProfile;

const OpenSshImportStats = struct {
    created: usize = 0,
    updated: usize = 0,
    skipped: usize = 0,
    capped: bool = false,
};

fn mergeOpenSshCandidate(candidate: openssh_config_import.Candidate, stats: *OpenSshImportStats) void {
    const name = candidate.name();
    const host = candidate.host();
    const user = candidate.user();
    const port = candidate.port();
    const proxy_jump = candidate.proxyJump();
    if (name.len == 0 or host.len == 0 or user.len == 0) {
        stats.skipped += 1;
        return;
    }
    if (!isSshTokenSafe(name) or !isSshTokenSafe(host) or !isSshTokenSafe(user)) {
        stats.skipped += 1;
        return;
    }
    if (!isPortTokenSafe(port) or !command_palette_model.isProxyJumpSafe(proxy_jump)) {
        stats.skipped += 1;
        return;
    }

    // Dedup by Host alias only: same server on multiple ports (e.g. port
    // forwards / containers) are distinct OpenSSH Host blocks, so merging by
    // shared HostName/IP would collapse them into one. ponytail: name-only.
    const found_idx = findLoadedSshProfileIndex(name);
    var created_new = false;
    const idx = found_idx orelse blk: {
        if (sshState().profile_count >= SSH_PROFILE_MAX) {
            stats.capped = true;
            return;
        }
        const next = sshState().profile_count;
        sshState().profile_count += 1;
        sshState().profiles[next] = .{};
        created_new = true;
        break :blk next;
    };

    if (idx >= sshState().profile_count) {
        stats.skipped += 1;
        return;
    }

    if (created_new) {
        stats.created += 1;
    } else {
        stats.updated += 1;
    }
    const profile = &sshState().profiles[idx];
    copySshProfileField(profile, .name, name);
    copySshProfileField(profile, .ip, host);
    copySshProfileField(profile, .user, user);
    copySshProfileField(profile, .port, if (port.len > 0) port else "22");
    copySshProfileField(profile, .proxy_jump, proxy_jump);
    if (created_new) {
        copySshProfileField(profile, .auth_method, ssh_connection.SshAuthMethod.credentials.fieldValue());
        copySshProfileField(profile, .identity_file, "");
    }
}

fn opensshCandidateSetForTest(candidate: *openssh_config_import.Candidate, comptime field: enum { name, host, user, port, proxy_jump }, value: []const u8) void {
    const len = @min(value.len, openssh_config_import.FIELD_MAX);
    switch (field) {
        .name => {
            @memcpy(candidate.name_buf[0..len], value[0..len]);
            candidate.name_len = len;
        },
        .host => {
            @memcpy(candidate.host_buf[0..len], value[0..len]);
            candidate.host_len = len;
        },
        .user => {
            @memcpy(candidate.user_buf[0..len], value[0..len]);
            candidate.user_len = len;
        },
        .port => {
            @memcpy(candidate.port_buf[0..len], value[0..len]);
            candidate.port_len = len;
        },
        .proxy_jump => {
            @memcpy(candidate.proxy_jump_buf[0..len], value[0..len]);
            candidate.proxy_jump_len = len;
        },
    }
}

pub fn agentSaveSshProfile(allocator: std.mem.Allocator, args: AppWindow.ai_chat.SshProfileSaveArgs) !AppWindow.ai_chat.SavedSshProfile {
    loadSshProfiles();

    const host = std.mem.trim(u8, args.host, " \t\r\n");
    const user = std.mem.trim(u8, args.user, " \t\r\n");
    const name_raw = std.mem.trim(u8, args.name, " \t\r\n");
    const port_raw = std.mem.trim(u8, args.port, " \t\r\n");
    const port = if (port_raw.len > 0) port_raw else "22";
    const proxy_jump = std.mem.trim(u8, args.proxy_jump, " \t\r\n");
    const identity_file = std.mem.trim(u8, args.identity_file, " \t\r\n");
    const auth_method_raw = std.mem.trim(u8, args.auth_method, " \t\r\n");
    if (host.len == 0 or user.len == 0) return error.InvalidProfile;
    if (!isSshTokenSafe(host) or !isSshTokenSafe(user)) return error.InvalidProfile;
    if (!isPortTokenSafe(port)) return error.InvalidProfile;
    if (!command_palette_model.isProxyJumpSafe(proxy_jump)) return error.InvalidProfile;

    const lookup = if (name_raw.len > 0) name_raw else host;
    const found_idx = findSshProfileIndex(lookup) orelse findSshProfileIndex(host);
    const updated_existing = found_idx != null;
    const idx = found_idx orelse blk: {
        if (sshState().profile_count >= SSH_PROFILE_MAX) return error.ProfileLimit;
        break :blk sshState().profile_count;
    };

    // Validate the complete candidate before changing the cached profile list.
    // A malformed proxy must not leave an empty profile or half-update an old one.
    var candidate: SshProfile = if (updated_existing) sshState().profiles[idx] else .{};
    const profile = &candidate;
    const auth_method = if (auth_method_raw.len > 0)
        (parseSshAuthMethod(auth_method_raw) orelse return error.InvalidProfile)
    else if (args.password.len > 0)
        ssh_connection.SshAuthMethod.password
    else if (identity_file.len > 0)
        ssh_connection.SshAuthMethod.key
    else if (updated_existing)
        (sshProfileAuthMethod(profile) orelse defaultSshAuthMethodForPassword(profileField(profile, .password)))
    else
        ssh_connection.SshAuthMethod.credentials;
    const password_to_save = if (auth_method == .password)
        (if (args.password.len > 0) args.password else profileField(profile, .password))
    else
        "";
    const identity_to_save = if (auth_method == .key)
        (if (identity_file.len > 0) identity_file else profileField(profile, .identity_file))
    else
        "";
    if (auth_method == .password and password_to_save.len == 0) return error.InvalidProfile;
    if (auth_method == .key and !isIdentityFileSafe(identity_to_save)) return error.InvalidProfile;

    const final_name = if (name_raw.len > 0)
        name_raw
    else if (updated_existing and profileField(profile, .name).len > 0)
        profileField(profile, .name)
    else
        host;

    const network_route = ssh_connection.network_proxy.Config.fromFields(
        if (args.proxy_type.len > 0) args.proxy_type else profileField(profile, .proxy_type),
        if (args.proxy_host.len > 0) args.proxy_host else profileField(profile, .proxy_host),
        if (args.proxy_port.len > 0) args.proxy_port else profileField(profile, .proxy_port),
    ) orelse return error.InvalidProfile;
    if (network_route.kind == .none and args.proxy_type.len == 0 and (args.proxy_host.len > 0 or args.proxy_port.len > 0)) return error.InvalidProfile;
    const effective_jump = if (proxy_jump.len > 0) proxy_jump else profileField(profile, .proxy_jump);
    if (!network_route.allowsJump(effective_jump)) return error.InvalidProfile;

    copySshProfileField(profile, .name, final_name);
    copySshProfileField(profile, .ip, host);
    copySshProfileField(profile, .user, user);
    copySshProfileField(profile, .password, password_to_save);
    if (proxy_jump.len > 0 or !updated_existing) {
        copySshProfileField(profile, .proxy_jump, proxy_jump);
    }
    copySshProfileField(profile, .proxy_type, network_route.kind.fieldValue());
    copySshProfileField(profile, .proxy_host, network_route.host());
    copySshProfileField(profile, .proxy_port, network_route.port());
    copySshProfileField(profile, .port, port);
    copySshProfileField(profile, .auth_method, auth_method.fieldValue());
    copySshProfileField(profile, .identity_file, identity_to_save);

    if (updated_existing and auth_method == .password and args.password.len == 0 and
        !profile_codec.reachesSameServer(&sshState().profiles[idx], profile)) return error.SavedPasswordOtherServer;

    sshState().profiles[idx] = candidate;
    if (!updated_existing) sshState().profile_count += 1;
    saveSshProfiles(allocator);

    const saved_name = profileField(profile, .name);
    const saved_host = profileField(profile, .ip);
    const saved_user = profileField(profile, .user);
    const saved_port = profileField(profile, .port);
    const saved_auth_method = profileField(profile, .auth_method);
    const name_copy = try allocator.dupe(u8, saved_name);
    errdefer allocator.free(name_copy);
    const host_copy = try allocator.dupe(u8, saved_host);
    errdefer allocator.free(host_copy);
    const user_copy = try allocator.dupe(u8, saved_user);
    errdefer allocator.free(user_copy);
    const port_copy = try allocator.dupe(u8, saved_port);
    errdefer allocator.free(port_copy);
    const auth_method_copy = try allocator.dupe(u8, saved_auth_method);
    errdefer allocator.free(auth_method_copy);
    return .{
        .name = name_copy,
        .host = host_copy,
        .user = user_copy,
        .port = port_copy,
        .auth_method = auth_method_copy,
        .updated_existing = updated_existing,
        .password_saved = profileField(profile, .password).len > 0,
        .identity_file_saved = profileField(profile, .identity_file).len > 0,
    };
}

fn runSshListRow(row: usize) void {
    const visible_profile_count = sshVisibleProfileCount();
    switch (sshState().list_mode) {
        .manage => {
            switch (sshManageActionForRow(row, visible_profile_count)) {
                .profile => {
                    const profile_idx = sshVisibleProfileIndexAt(row) orelse return;
                    connectSshProfile(profile_idx);
                },
                .load_openssh_config => loadOpenSshConfigDefault(),
                .new_ssh => openSshFormNew(),
                .edit_ssh => openSshEditPicker(),
                .delete_ssh => openSshDeletePicker(),
                .cancel => sessionLauncherClose(),
            }
        },
        .edit_select => {
            if (row < visible_profile_count) {
                const profile_idx = sshVisibleProfileIndexAt(row) orelse return;
                openSshFormEdit(profile_idx);
            } else {
                openSshList();
            }
        },
        .delete_select => {
            if (row < visible_profile_count) {
                if (sshDeleteSelectionCount() > 0) {
                    _ = toggleSshDeleteSelectionAtVisibleRow(row);
                } else {
                    const profile_idx = sshVisibleProfileIndexAt(row) orelse return;
                    deleteSshProfile(profile_idx);
                    openSshList();
                }
            } else if (row == visible_profile_count) {
                if (deleteSelectedSshProfiles() > 0) openSshList();
            } else {
                openSshList();
            }
        },
        .ai_history_select => {
            if (row < visible_profile_count) {
                const profile_idx = sshVisibleProfileIndexAt(row) orelse return;
                openSshAiHistorySession(profile_idx);
            } else {
                openAiHistorySourcePicker();
            }
        },
        .tmux_connect => {
            if (row < visible_profile_count) {
                const profile_idx = sshVisibleProfileIndexAt(row) orelse return;
                connectSshProfileTmux(profile_idx);
            } else {
                sessionLauncherClose();
            }
        },
    }
}

fn deleteSshProfile(idx: usize) void {
    if (sshState().profile_count == 0) return;
    if (idx >= sshState().profile_count) return;
    var i = idx;
    while (i + 1 < sshState().profile_count) : (i += 1) {
        sshState().profiles[i] = sshState().profiles[i + 1];
    }
    sshState().profile_count -= 1;
    clearSshDeleteSelection();
    clampSshListSelection();
    if (AppWindow.g_allocator) |allocator| saveSshProfiles(allocator);
}

fn connectSshFromForm() void {
    const idx = saveSshFormProfile() orelse return;
    connectSshProfile(idx);
}

fn saveSshFormOnly() void {
    _ = saveSshFormProfile() orelse return;
    openSshList();
}

fn runSshFormFocusAction() void {
    if (sshState().focus < SSH_FIELD_COUNT) {
        sshState().focusNextRow();
        return;
    }
    switch (sshState().focus - SSH_FIELD_COUNT) {
        0 => connectSshFromForm(),
        1 => saveSshFormOnly(),
        else => openSshList(),
    }
}

fn saveSshFormProfile() ?usize {
    const allocator = AppWindow.g_allocator orelse return null;
    const ip = sshField(.ip);
    const user = sshField(.user);
    const port = sshField(.port);
    const auth_method = sshFormAuthMethod() orelse return null;
    if (ip.len == 0 or user.len == 0) return null;
    if (!isSshTokenSafe(ip) or !isSshTokenSafe(user)) return null;
    if (port.len > 0 and !isPortTokenSafe(port)) return null;
    if (!command_palette_model.isProxyJumpSafe(sshField(.proxy_jump))) return null;
    if (auth_method == .password and sshField(.password).len == 0) return null;
    if (auth_method == .key and !isIdentityFileSafe(sshField(.identity_file))) return null;

    const network_route = ssh_connection.network_proxy.Config.fromFields(sshField(.proxy_type), sshField(.proxy_host), sshField(.proxy_port)) orelse {
        showStatusToast(i18n.s().sl_ssh_proxy_invalid);
        return null;
    };
    if (!network_route.allowsJump(sshField(.proxy_jump))) {
        showStatusToast(i18n.s().sl_ssh_proxy_jump_conflict);
        return null;
    }

    const idx = if (sshState().edit_index != SSH_PROFILE_NONE)
        sshState().edit_index
    else blk: {
        if (sshState().profile_count >= SSH_PROFILE_MAX) return null;
        const next = sshState().profile_count;
        sshState().profile_count += 1;
        break :blk next;
    };

    for (0..SSH_FIELD_COUNT) |i| {
        sshState().profiles[idx].lens[i] = sshState().lens[i];
        @memcpy(sshState().profiles[idx].fields[i][0..sshState().lens[i]], sshState().bufs[i][0..sshState().lens[i]]);
    }
    copySshProfileField(&sshState().profiles[idx], .proxy_type, network_route.kind.fieldValue());
    copySshProfileField(&sshState().profiles[idx], .proxy_host, network_route.host());
    copySshProfileField(&sshState().profiles[idx], .proxy_port, network_route.port());
    copySshProfileField(&sshState().profiles[idx], .auth_method, auth_method.fieldValue());
    if (auth_method != .password) copySshProfileField(&sshState().profiles[idx], .password, "");
    if (auth_method != .key) copySshProfileField(&sshState().profiles[idx], .identity_file, "");
    if (sshState().profiles[idx].lens[@backingInt(SshField.name)] == 0) {
        const host = sshField(.ip);
        const len = @min(host.len, SSH_FIELD_MAX);
        @memcpy(sshState().profiles[idx].fields[@backingInt(SshField.name)][0..len], host[0..len]);
        sshState().profiles[idx].lens[@backingInt(SshField.name)] = len;
    }

    saveSshProfiles(allocator);
    sshState().edit_index = idx;
    return idx;
}

fn connectSshProfile(idx: usize) void {
    _ = connectSshProfileReturningSurface(idx);
}

/// Derive a tmux-safe session name from a profile name: `wispterm-<name>` with
/// every char outside [A-Za-z0-9_-] replaced by '_'. Empty name → "wispterm".
/// `buf` must be at least 9 + name.len bytes.
fn tmuxSessionName(buf: []u8, profile_name: []const u8) []const u8 {
    const prefix = "wispterm";
    @memcpy(buf[0..prefix.len], prefix);
    if (profile_name.len == 0) return buf[0..prefix.len];
    buf[prefix.len] = '-';
    var n: usize = prefix.len + 1;
    for (profile_name) |c| {
        if (n >= buf.len) break;
        buf[n] = if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') c else '_';
        n += 1;
    }
    return buf[0..n];
}

/// Open the SSH profile picker in tmux-connect mode (mirrors the AI-history SSH
/// picker). Picking a profile starts a tmux control-mode session.
fn openTmuxSshPicker() void {
    loadSshProfiles();
    openSshProfilePicker(.tmux_connect);
}

/// Connect the profile at `idx` in tmux control mode: `ssh … tmux -CC new -A -s
/// wispterm-<profile>`. No surface is spawned — the controller owns the tabs.
fn connectSshProfileTmux(idx: usize) void {
    if (idx >= sshState().profile_count) return;
    const profile = &sshState().profiles[idx];
    const name = profileField(profile, .name);
    const conn = sshConnectionFromProfile(profile) orelse return;

    var name_buf: [96]u8 = undefined;
    const session_name = tmuxSessionName(&name_buf, name);
    var remote_buf: [128]u8 = undefined;
    const remote = std.mem.print(&remote_buf, "tmux -CC new -A -s {s}", .{session_name}) catch return;

    var cmd_buf: [8192]u8 = undefined;
    const cmd = platform_pty_command.sshControlCommand(cmd_buf[0..], .{
        .user = conn.user(),
        .host = conn.host(),
        .port = conn.port(),
        .auth_method = conn.auth_method,
        .identity_file = conn.identityFile(),
        .password_auth = conn.password_auth,
        .legacy_algorithms = AppWindow.g_ssh_legacy_algorithms,
        .terminal_capabilities = tab.g_ssh_terminal_capabilities,
        .proxy_jump = conn.proxyJump(),
        .network_proxy = conn.network_proxy,
        .remote_command = remote,
    }) orelse return;

    sessionLauncherClose();
    _ = AppWindow.startTmuxSession(cmd, if (conn.usesPasswordAuth()) conn.password() else "", name, conn);
}

/// Connect a profile by name in tmux mode (dev/automation hook).
pub fn connectProfileByNameTmux(name: []const u8) bool {
    loadSshProfiles();
    var idx: usize = 0;
    while (idx < sshState().profile_count) : (idx += 1) {
        if (std.mem.eql(u8, profileField(&sshState().profiles[idx], .name), name)) {
            connectSshProfileTmux(idx);
            return true;
        }
    }
    return false;
}

/// Connect the SSH profile with the given name (Phase 3d programmatic/test
/// entry). Loads profiles if needed; returns false if no profile matches.
pub fn connectProfileByName(name: []const u8) bool {
    loadSshProfiles();
    var idx: usize = 0;
    while (idx < sshState().profile_count) : (idx += 1) {
        if (std.mem.eql(u8, profileField(&sshState().profiles[idx], .name), name)) {
            connectSshProfile(idx);
            return true;
        }
    }
    return false;
}

fn connectSshProfileReturningSurface(idx: usize) ?*Surface {
    // Let OpenSSH start the account's configured login shell. A synthetic
    // remote command must not be used to forge terminal identity (#579).
    return connectSshProfileReturningSurfaceWithCommand(idx, "");
}

fn connectSshProfileReturningSurfaceWithCommand(idx: usize, remote_command: []const u8) ?*Surface {
    if (idx >= sshState().profile_count) return null;
    const profile = &sshState().profiles[idx];
    const server_name = profileField(profile, .name);
    const conn = sshConnectionFromProfile(profile) orelse return null;

    var command_buf: [8192]u8 = undefined;
    const command = platform_pty_command.sshInteractiveCommand(command_buf[0..], .{
        .user = conn.user(),
        .host = conn.host(),
        .port = conn.port(),
        .auth_method = conn.auth_method,
        .identity_file = conn.identityFile(),
        .password_auth = conn.password_auth,
        .legacy_algorithms = AppWindow.g_ssh_legacy_algorithms,
        .terminal_capabilities = tab.g_ssh_terminal_capabilities,
        .proxy_jump = conn.proxyJump(),
        .network_proxy = conn.network_proxy,
        .remote_command = remote_command,
    }) orelse return null;

    sessionLauncherClose();
    if (AppWindow.spawnTabWithCommandUtf8ReturningSurface(command)) |surface| {
        surface.setSshConnectionValue(conn);
        if (server_name.len > 0) {
            surface.setTitleOverride(server_name);
        }
        if (conn.usesPasswordAuth()) {
            scheduleSshPasswordForSurface(surface);
        }
        return surface;
    }
    return null;
}

fn isSshTokenSafe(value: []const u8) bool {
    // A leading '-' would be parsed by ssh/scp as an option, not a user/host.
    if (value.len == 0 or value[0] == '-') return false;
    for (value) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-' or ch == '_' or ch == '@') continue;
        return false;
    }
    return true;
}

fn isPortTokenSafe(value: []const u8) bool {
    if (value.len == 0) return true;
    for (value) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

/// Queue password entry for a new SSH surface.
///
/// OpenSSH only consumes the password after it has printed the password prompt.
/// Arm SSH password autofill for `surface`. Once the remote password prompt
/// shows up (after a short settle delay), `tickSessionLauncher` types the
/// password stored in the surface's `ssh_connection`. Per-surface (no single
/// global slot), so many sessions (re)connecting at once each get filled.
/// Callers only arm password-auth connections (key auth is left to native ssh).
pub fn scheduleSshPasswordForSurface(surface: *Surface) void {
    const now = app_io.milliTimestamp();
    surface.ssh_autofill_due_ms = now + SSH_PASSWORD_PROMPT_MIN_WAIT_MS;
    surface.ssh_autofill_deadline_ms = now + SSH_PASSWORD_PROMPT_TIMEOUT_MS;
}

/// Re-supply an SSH password from the saved profile config and arm autofill.
/// Used on session restore: the snapshot carries no password (security invariant
/// I1 — never persisted to session.json), so the password is matched back from
/// the profile by host/user/port and copied into the live `ssh_connection`.
/// No-op if the surface is not SSH, no profile matches, or the match is key-auth.
pub fn armSshPasswordFromProfileForSurface(surface: *Surface) void {
    var conn = surface.ssh_connection orelse return;
    if (!fillSshPasswordFromProfile(&conn)) return;
    // Copy the password into the live ssh_connection so this connect (and any
    // later Enter-reconnect of the same pane) can autofill it.
    surface.setSshConnectionValue(conn);
    scheduleSshPasswordForSurface(surface);
}

/// Match `conn` to a saved password profile by host/user/port and copy its
/// password in. Returns false (conn untouched) when none matches or the match
/// is key-auth. Also used for restored SSH preview panes.
pub fn fillSshPasswordFromProfile(conn: *Surface.SshConnection) bool {
    loadSshProfiles();
    var idx: usize = 0;
    while (idx < sshState().profile_count) : (idx += 1) {
        const profile = &sshState().profiles[idx];
        if (!std.mem.eql(u8, profileField(profile, .ip), conn.host())) continue;
        if (!std.mem.eql(u8, profileField(profile, .user), conn.user())) continue;
        const p_port = profileField(profile, .port);
        const c_port = conn.port();
        const ports_match = std.mem.eql(u8, p_port, c_port) or
            (p_port.len == 0 and std.mem.eql(u8, c_port, "22")) or
            (c_port.len == 0 and std.mem.eql(u8, p_port, "22"));
        if (!ports_match) continue;
        if ((sshProfileAuthMethod(profile) orelse return false) != .password) return false;
        const password = profileField(profile, .password);
        if (password.len == 0) return false;
        var filled = Surface.SshConnection.fromParts(.{
            .user = conn.user(),
            .host = conn.host(),
            .port = conn.port(),
            .password = password,
            .proxy_jump = conn.proxyJump(),
            .network_proxy = conn.network_proxy,
            .auth_method = .password,
        });
        filled.legacy_algorithms = AppWindow.g_ssh_legacy_algorithms;
        conn.* = filled;
        return true;
    }
    return false;
}

pub fn tickSessionLauncher() void {
    const now = app_io.milliTimestamp();
    for (0..tab.g_tab_count) |tab_index| {
        const tab_state = tab.g_tabs[tab_index] orelse continue;
        if (tab_state.kind != .terminal) continue;
        var it = tab_state.tree.surfaces();
        while (it.next()) |entry| {
            maybeInjectSshPassword(entry.surface, now);
        }
    }
}

/// Inject the armed SSH password into `surface` once its own password prompt is
/// on screen. Each surface is independent, so concurrently-restoring sessions
/// each fill their own prompt. `ssh_autofill_deadline_ms == 0` means not armed.
fn maybeInjectSshPassword(surface: *Surface, now: i64) void {
    if (surface.ssh_autofill_deadline_ms == 0) return;
    if (now < surface.ssh_autofill_due_ms) return;
    if (now > surface.ssh_autofill_deadline_ms) {
        surface.ssh_autofill_deadline_ms = 0; // gave up waiting for the prompt
        return;
    }
    if (surface.ssh_connection) |*conn| {
        const pw = conn.password();
        if (pw.len == 0) {
            surface.ssh_autofill_deadline_ms = 0;
            return;
        }
        if (!surfaceHasSshPasswordPrompt(surface)) return; // prompt not up yet
        var buf: [129]u8 = undefined; // ssh_connection password_buf is [128]
        const len = @min(pw.len, buf.len - 1);
        @memcpy(buf[0..len], pw[0..len]);
        buf[len] = '\r';
        AppWindow.input.writeTextToSurfacePty(surface, buf[0 .. len + 1]);
        surface.ssh_autofill_deadline_ms = 0; // injected once
    } else {
        surface.ssh_autofill_deadline_ms = 0;
    }
}

fn surfaceHasSshPasswordPrompt(surface: *Surface) bool {
    var line_buf: [SSH_PROMPT_SCAN_MAX_COLS]u8 = undefined;

    surface.render_state.mutex.lock();
    defer surface.render_state.mutex.unlock();

    const rows: usize = @intCast(surface.size.grid.rows);
    const cols: usize = @min(@as(usize, @intCast(surface.size.grid.cols)), line_buf.len);
    const screen = surface.terminal.screens.active;

    for (0..rows) |row| {
        var last_col: ?usize = null;
        for (0..cols) |col| {
            const cell_data = screen.pages.getCell(.{ .viewport = .{
                .x = @intCast(col),
                .y = @intCast(row),
            } }) orelse continue;
            const cp = cell_data.cell.codepoint();
            if (cp != 0 and cp != ' ') last_col = col;
        }

        const end_col = last_col orelse continue;
        var len: usize = 0;
        for (0..end_col + 1) |col| {
            const cell_data = screen.pages.getCell(.{ .viewport = .{
                .x = @intCast(col),
                .y = @intCast(row),
            } }) orelse {
                line_buf[len] = ' ';
                len += 1;
                continue;
            };

            const wide_val: u2 = @backingInt(cell_data.cell.wide);
            if (wide_val == 2 or wide_val == 3) continue;

            const cp = cell_data.cell.codepoint();
            if (cp == 0 or cp == ' ' or cp > 0x7f) {
                line_buf[len] = ' ';
                len += 1;
            } else {
                line_buf[len] = @intCast(cp);
                len += 1;
            }
        }

        if (ssh_prompt.containsPasswordPromptText(line_buf[0..len])) return true;
    }

    return false;
}

fn openAiList() void {
    loadAiProfiles();
    g_session_launcher_visible = false;
    sshState().list_visible = false;
    sshState().form_visible = false;
    g_ai_history_source_visible = false;
    g_ai_list_visible = true;
    assistantProfiles().form_visible = false;
    assistantProfiles().list_mode = .manage;
    assistantProfiles().list_selected = @min(assistantProfiles().list_selected, aiListRowCount() - 1);
}

fn openDefaultAiSession() void {
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) {
        openQuickAiForm(); // no AI configured: guide setup via Quick Configure, not the full form
        return;
    }
    connectAiProfile(defaultAiProfileIndex());
}

fn openDefaultAgentSessionFromCommandCenter() void {
    loadAiProfiles();
    switch (command_center_state.resolveNewAgentLaunch(assistantProfiles().profile_count != 0)) {
        .open_form => openQuickAiForm(), // no AI configured: guide setup via Quick Configure, not the full form
        .connect_default_profile_as_agent => connectAiProfileWithAgentOverride(defaultAiProfileIndex(), "true"),
    }
}

pub fn hasAiProfiles() bool {
    loadAiProfiles();
    return assistantProfiles().profile_count > 0;
}

pub fn openDefaultAgentSessionForStartup() DefaultAgentOpenResult {
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) {
        openQuickAiForm(); // no AI configured: guide setup via Quick Configure, not the full form
        return .form_opened;
    }
    return if (spawnAiProfileWithAgentOverride(defaultAiProfileIndex(), "true")) .opened else .failed;
}

pub fn openDefaultAgentSessionForRemote() RemoteAgentOpenResult {
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) return .no_profile;
    return if (spawnAiProfileWithAgentOverride(defaultAiProfileIndex(), "true")) .opened else .failed;
}

pub fn openAgentSessionForRemoteProfile(profile_name: []const u8) NamedAgentOpenResult {
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) return .no_profile;
    const idx = blk: {
        const name = std.mem.trim(u8, profile_name, " \t\r\n");
        if (name.len == 0) break :blk defaultAiProfileIndex();
        var names: [AI_PROFILE_MAX][]const u8 = undefined;
        for (0..assistantProfiles().profile_count) |i| names[i] = aiProfileField(&assistantProfiles().profiles[i], .name);
        break :blk ai_model_switch.matchProfileByName(names[0..assistantProfiles().profile_count], name) orelse return .unknown_profile;
    };
    return if (spawnAiProfileWithAgentOverride(idx, "true")) .opened else .failed;
}

pub fn aiModelProfileList(allocator: std.mem.Allocator) ![]u8 {
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) return allocator.dupe(u8, "");
    const default_idx = defaultAiProfileIndex();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (0..assistantProfiles().profile_count) |idx| {
        const profile = &assistantProfiles().profiles[idx];
        const name = aiProfileField(profile, .name);
        const model = aiProfileField(profile, .model);
        try out.print(allocator, "- {s}", .{name});
        if (model.len != 0 and !std.mem.eql(u8, name, model)) {
            try out.print(allocator, " ({s})", .{model});
        }
        if (idx == default_idx) try out.appendSlice(allocator, " [default]");
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

fn openAiEditPicker() void {
    openAiProfilePicker(.edit_select);
}

fn openAiDeletePicker() void {
    openAiProfilePicker(.delete_select);
}

fn openAiProfilePicker(mode: AiListMode) void {
    if (assistantProfiles().profile_count == 0) return;
    g_session_launcher_visible = false;
    sshState().list_visible = false;
    sshState().form_visible = false;
    g_ai_list_visible = true;
    assistantProfiles().form_visible = false;
    assistantProfiles().list_mode = mode;
    assistantProfiles().list_selected = if (assistantProfiles().list_selected < assistantProfiles().profile_count) assistantProfiles().list_selected else 0;
}

fn openAiFormNew() void {
    clearAiForm();
    assistantProfiles().edit_index = AI_PROFILE_NONE;
    openAiForm();
}

fn openAiFormEdit(index: usize) void {
    if (index >= assistantProfiles().profile_count) return;
    clearAiForm();
    for (0..AI_FIELD_COUNT) |i| {
        assistantProfiles().lens[i] = @min(assistantProfiles().profiles[index].lens[i], AI_FIELD_MAX);
        @memcpy(assistantProfiles().bufs[i][0..assistantProfiles().lens[i]], assistantProfiles().profiles[index].fields[i][0..assistantProfiles().lens[i]]);
    }
    assistantProfiles().edit_index = index;
    openAiForm();
}

pub fn openAiConfigForSession(session: *AppWindow.ai_chat.Session) void {
    loadAiProfiles();

    session.mutex.lock();
    const profile_idx = findAiProfileForSession(session.title(), session.baseUrl(), session.model());
    session.mutex.unlock();

    if (profile_idx) |idx| {
        openAiFormEdit(idx);
        assistantProfiles().focus = @backingInt(AiField.api_key);
        return;
    }

    clearAiForm();
    session.mutex.lock();
    setAiDefault(.name, if (session.title().len > 0) session.title() else AppWindow.ai_chat.DEFAULT_NAME);
    setAiDefault(.base_url, session.baseUrl());
    setAiDefault(.api_key, session.apiKey());
    setAiDefault(.model, session.model());
    setAiDefault(.system_prompt, session.systemPrompt());
    setAiDefault(.thinking, session.thinkingConfigValue());
    setAiDefault(.reasoning_effort, session.reasoningEffort());
    setAiDefault(.stream, session.streamConfigValue());
    setAiDefault(.agent, session.agentConfigValue());
    setAiDefault(.protocol, session.apiProtocolName());
    setAiDefault(.vision, session.visionConfigValue());
    var max_tokens_buf: [16]u8 = undefined;
    if (std.mem.print(max_tokens_buf[0..], "{d}", .{session.maxTokens()})) |s| {
        setAiDefault(.max_tokens, s);
    } else |_| {}
    session.mutex.unlock();

    assistantProfiles().edit_index = AI_PROFILE_NONE;
    openAiForm();
    assistantProfiles().focus = @backingInt(AiField.api_key);
}

pub fn openAiConfigForMissingCopilotApi() void {
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) {
        openQuickAiForm(); // no AI at all: guide setup via Quick Configure
        return;
    }
    // A profile exists but its API key is missing: jump to that profile's key field.
    openAiFormEdit(defaultAiProfileIndex());
    assistantProfiles().focus = @backingInt(AiField.api_key);
}

fn findAiProfileForSession(name: []const u8, base_url: []const u8, model: []const u8) ?usize {
    if (name.len > 0) {
        for (0..assistantProfiles().profile_count) |idx| {
            if (std.mem.eql(u8, aiProfileField(&assistantProfiles().profiles[idx], .name), name)) return idx;
        }
    }

    if (base_url.len > 0 and model.len > 0) {
        for (0..assistantProfiles().profile_count) |idx| {
            if (std.mem.eql(u8, aiProfileField(&assistantProfiles().profiles[idx], .base_url), base_url) and
                std.mem.eql(u8, aiProfileField(&assistantProfiles().profiles[idx], .model), model))
            {
                return idx;
            }
        }
    }

    return null;
}

fn openAiForm() void {
    sshState().list_visible = false;
    sshState().form_visible = false;
    g_ai_list_visible = false;
    g_session_launcher_visible = false;
    settingsState().visible = false;
    assistantProfiles().form_visible = true;
    assistantProfiles().focus = @backingInt(AiField.name);
}

// Feishu credential form: opened from the command palette (Task 3). Rides on the
// session-launcher render/input plumbing, so it keeps g_session_launcher_visible true
// (the only flag sessionLauncherVisible() checks that we can set without touching
// command_center_state) and short-circuits the launcher branches via feishuForm().visible.
// NOTE: never log app_secret; app-id is prefilled but the secret is left blank on open.
fn openFeishuConfigForm() void {
    sshState().list_visible = false;
    sshState().form_visible = false;
    g_ai_list_visible = false;
    assistantProfiles().form_visible = false;
    g_ai_history_source_visible = false;
    settingsState().visible = false;
    commandPaletteClose();
    const st = feishuConfig();
    st.reset();
    feishuForm().secret_already_set = false;
    if (AppWindow.g_allocator) |allocator| {
        var cfg = Config.load(allocator) catch Config{};
        defer cfg.deinit(allocator);
        st.enabled = cfg.@"feishu-enabled"; // reflect current enable state in the form's toggle row
        st.international = cfg.@"feishu-international"; // reflect current region in the form's toggle row
        if (cfg.@"feishu-app-id") |id| st.setValue(.app_id, id); // app-id prefilled; secret never prefilled
        feishuForm().secret_already_set = cfg.@"feishu-app-secret" != null; // boolean only — secret value never read into the form
    }
    st.focus = 0;
    g_session_launcher_visible = true;
    feishuForm().visible = true;
}

fn closeFeishuConfigForm() void {
    feishuForm().visible = false;
    g_session_launcher_visible = false;
    feishuConfig().reset();
}

/// Quick Configure AI: guided overlay to paste + verify a DeepSeek key.
/// Rides on the session-launcher plumbing like the Feishu form.
pub fn openQuickAiForm() void {
    sshState().list_visible = false;
    sshState().form_visible = false;
    g_ai_list_visible = false;
    assistantProfiles().form_visible = false;
    g_ai_history_source_visible = false;
    settingsState().visible = false;
    commandPaletteClose();
    quickAi().reset();
    g_session_launcher_visible = true;
    quickAiForm().visible = true;
    AppWindow.applyUiEffect(.{ .needs_rebuild = true });
}

fn closeQuickAiForm() void {
    quickAiForm().visible = false;
    g_session_launcher_visible = false;
    quickAi().reset();
    AppWindow.applyUiEffect(.{ .needs_rebuild = true });
}

// ============================================================================
// Pairing forms (inside the session-launcher box). State, wording and the
// pairing itself live in ctl/pair_ui.zig; this is the part that needs the app.
// ============================================================================

fn openPairForm(kind: pair_form.Kind) void {
    sshState().list_visible = false;
    sshState().form_visible = false;
    g_ai_list_visible = false;
    assistantProfiles().form_visible = false;
    g_ai_history_source_visible = false;
    commandPaletteClose(); // the commit closes the pairing form; it is opened below
    g_session_launcher_visible = true;
    switch (kind) {
        .controller => pair_ui.openController(pairHere()),
        .device => pair_ui.openDevice(),
    }
    AppWindow.applyUiEffect(.{ .needs_rebuild = true });
}

fn pairHere() pair_ui.Here {
    const app = AppWindow.g_app orelse return .{ .block = .remote_off };
    return app.agentControlHere();
}

fn performPairAction(action: pair_form.Action) void {
    switch (action) {
        .none => {},
        .copy => pair_ui.copied(AppWindow.input.copyTextToClipboard(pair_ui.form().code())),
        .close => {
            pair_ui.close();
            g_session_launcher_visible = false;
        },
        .submit => if (AppWindow.g_allocator) |allocator| switch (pair_ui.submit(allocator, pairHere())) {
            .none => {},
            // A device paired again under a name loses its old key at once.
            .paired => if (AppWindow.g_app) |app| app.agentControlPairingsChanged(),
            .added => |toast| {
                g_session_launcher_visible = false;
                showStatusToast(toast.text());
            },
        },
    }
    AppWindow.applyUiEffect(.{ .needs_rebuild = true });
}

fn renderPairForm(layout: SessionLayout, window_height: f32) void {
    const st = pair_ui.form();
    var value_buf: [96]u8 = undefined;
    for (st.rows(), 0..) |row, index| {
        renderSessionRow(layout, window_height, index, pair_ui.rowLabel(row), pair_ui.rowValue(row, &value_buf), st.focus == index);
    }
}

// ============================================================================
// Workspace recipe naming form (single-line, inside the session-launcher box)
// ============================================================================

pub fn openRecipeForm() void {
    sshState().list_visible = false;
    sshState().form_visible = false;
    g_ai_list_visible = false;
    assistantProfiles().form_visible = false;
    g_ai_history_source_visible = false;
    settingsState().visible = false;
    commandPaletteClose(); // the commit hides the recipe form; show() below re-sets it
    g_session_launcher_visible = true;
    recipe_ui.form().show();
    AppWindow.applyUiEffect(.{ .needs_rebuild = true });
}

fn closeRecipeForm() void {
    recipe_ui.form().hide();
    g_session_launcher_visible = false;
    AppWindow.applyUiEffect(.{ .needs_rebuild = true });
}

fn submitRecipeForm() void {
    var name_buf: [recipe_store.NAME_MAX]u8 = undefined;
    const name = recipe_store.sanitizeName(&name_buf, recipe_ui.form().name()) orelse {
        showStatusToast(i18n.s().toast_recipe_invalid_name);
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        return;
    };
    const allocator = AppWindow.g_allocator orelse return;
    if (AppWindow.saveWorkspaceRecipe(allocator, name)) {
        closeRecipeForm();
    }
}

fn openQuickAiUrl(url: []const u8) void {
    if (AppWindow.g_allocator) |alloc| _ = platform_open_url.open(alloc, .{ .url = url });
}

fn startQuickAiVerify() void {
    const k = quickAi().key();
    if (k.len == 0) {
        quickAi().status = .empty;
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        return;
    }
    quickAi().status = .verifying;
    AppWindow.applyUiEffect(.{ .needs_rebuild = true });
    _ = quick_verify.start(quick_ai_config.BASE_URL, k, window_backend.postWakeup);
}

fn applyQuickAiConfig() void {
    const allocator = AppWindow.g_allocator orelse return;
    const profiles = assistantProfiles().profiles[0..];
    var count = assistant_profile_store.loadProfiles(allocator, profiles);
    count = quick_ai_config.upsertProfiles(profiles, count, quickAi().key());
    if (!quick_ai_config.profilePresent(profiles, count)) {
        quickAi().status = .store_full;
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        return; // do not persist config keys, save, toast success, or close
    }
    assistantProfiles().profile_count = count;
    _ = assistant_profile_store.saveProfiles(allocator, profiles[0..count]);
    Config.setConfigValue(allocator, "ai-default-profile", quick_ai_config.PROFILE_NAME) catch {};
    Config.setConfigValue(allocator, "ai-subagent-profile", quick_ai_config.PROFILE_NAME) catch {};
    showStatusToast(i18n.s().toast_quick_ai_done);
    closeQuickAiForm();
}

/// Called every frame from the main loop. Drains a finished verify result and,
/// if the overlay is still open, applies it (success) or shows the error.
pub fn tickQuickAiVerify() void {
    const outcome = quick_verify.take() orelse return; // always drain to clear the channel
    if (!quickAiForm().visible) return; // overlay was closed mid-verify — drop stale result
    switch (outcome) {
        .ok => applyQuickAiConfig(),
        .invalid_key => quickAi().status = .invalid,
        .network_error => quickAi().status = .network,
    }
    AppWindow.applyUiEffect(.{ .needs_rebuild = true });
}

fn startFeishuRegistration() void {
    const allocator = AppWindow.g_allocator orelse std.heap.page_allocator;
    feishu_registration.setWakeupHook(&AppWindow.postWakeup);
    feishu_registration.start(allocator, feishuConfig().international) catch {
        showStatusToast(i18n.s().toast_feishu_scan_failed);
        return;
    };
    feishu_reg_panel.open();
    AppWindow.applyUiEffect(.repaint);
}

pub fn feishuRegPanelHandleAction(action: feishu_reg_panel.Action) void {
    switch (action) {
        .none => {},
        .close => {
            feishu_registration.cancel();
            feishu_reg_panel.close();
            AppWindow.applyUiEffect(.repaint);
        },
        .retry => {
            const allocator = AppWindow.g_allocator orelse std.heap.page_allocator;
            feishu_registration.setWakeupHook(&AppWindow.postWakeup);
            feishu_registration.start(allocator, feishuConfig().international) catch {
                showStatusToast(i18n.s().toast_feishu_scan_failed);
                return;
            };
            feishu_reg_panel.open();
            AppWindow.applyUiEffect(.repaint);
        },
    }
}

/// 渲染层在检测到注册成功时调用:把凭据回填进飞书配置表单并关面板。
pub fn applyFeishuRegistrationSuccess() void {
    if (feishu_reg_panel.takeSuccessCreds()) |creds| {
        feishuConfig().setValue(.app_id, creds.app_id);
        if (creds.app_secret.len > 0) feishuConfig().setValue(.app_secret, creds.app_secret);
        showStatusToast(i18n.s().toast_feishu_scan_success);
    }
    feishu_registration.cancel();
    feishu_reg_panel.close();
    AppWindow.applyUiEffect(.repaint);
}

pub fn feishuRegPanelVisible() bool {
    return feishu_reg_panel.visible();
}

pub fn feishuRegPanelExecuteAt(xpos: f64, ypos: f64, w: f32, h: f32, top: f32) feishu_reg_panel.Action {
    return feishu_reg_panel.executeAt(xpos, ypos, w, h, top);
}

fn saveFeishuConfig() void {
    if (AppWindow.g_allocator) |allocator| {
        const st = feishuConfig();
        Config.setConfigValue(allocator, "feishu-enabled", if (st.enabled) "true" else "false") catch {};
        Config.setConfigValue(allocator, "feishu-international", if (st.international) "true" else "false") catch {};
        const app_id = st.value(.app_id);
        if (app_id.len > 0) Config.setConfigValue(allocator, "feishu-app-id", app_id) catch {};
        const secret = st.value(.app_secret);
        if (secret.len > 0) Config.setConfigValue(allocator, "feishu-app-secret", secret) catch {}; // blank leaves existing
    }
    closeFeishuConfigForm();
    showStatusToast(i18n.s().toast_feishu_restart);
}

fn setAiDefault(field: AiField, value: []const u8) void {
    const idx: usize = @backingInt(field);
    const len = @min(value.len, AI_FIELD_MAX);
    @memcpy(assistantProfiles().bufs[idx][0..len], value[0..len]);
    assistantProfiles().lens[idx] = len;
}

const setProfileDefault = profile_codec.setProfileDefault;

fn clearAiForm() void {
    assistantProfiles().lens = @splat(0);
    setAiDefault(.name, AppWindow.ai_chat.DEFAULT_NAME);
    setAiDefault(.base_url, AppWindow.ai_chat.DEFAULT_BASE_URL);
    setAiDefault(.model, AppWindow.ai_chat.DEFAULT_MODEL);
    setAiDefault(.system_prompt, AppWindow.ai_chat.DEFAULT_SYSTEM_PROMPT);
    setAiDefault(.thinking, AppWindow.ai_chat.DEFAULT_THINKING);
    setAiDefault(.reasoning_effort, AppWindow.ai_chat.DEFAULT_REASONING_EFFORT);
    setAiDefault(.stream, AppWindow.ai_chat.DEFAULT_STREAM);
    setAiDefault(.agent, AppWindow.ai_chat.DEFAULT_AGENT);
    setAiDefault(.protocol, AppWindow.ai_chat.DEFAULT_PROTOCOL);
    setAiDefault(.max_tokens, AppWindow.ai_chat.DEFAULT_MAX_TOKENS);
    setAiDefault(.vision, AppWindow.ai_chat.defaultVisionForModel(AppWindow.ai_chat.DEFAULT_MODEL));
}

fn appendAiFormCodepoint(field: usize, codepoint: u21) void {
    if (field >= AI_FIELD_COUNT) return;
    // Protocol and Vision are ←/→ toggles. Sign in is a device-code action.
    if (field == @backingInt(AiField.protocol)) return;
    if (field == @backingInt(AiField.vision)) return;
    if (field == @backingInt(AiField.command)) return;
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(codepoint, &buf) catch return;
    if (assistantProfiles().lens[field] + len > AI_FIELD_MAX) return;
    @memcpy(assistantProfiles().bufs[field][assistantProfiles().lens[field]..][0..len], buf[0..len]);
    assistantProfiles().lens[field] += len;
}

fn appendAiFormText(field: usize, text: []const u8) void {
    if (field >= AI_FIELD_COUNT) return;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > text.len) break;
        const codepoint = std.unicode.utf8Decode(text[i .. i + len]) catch {
            i += 1;
            continue;
        };
        if (codepoint >= 0x20 and codepoint != 0x7f) {
            appendAiFormCodepoint(field, codepoint);
        }
        i += len;
    }
}

fn appendSshFormText(field: usize, text: []const u8) void {
    if (field >= SSH_FIELD_COUNT) return;
    for (text) |ch| {
        if (ch < 0x20 or ch >= 0x7f) continue;
        if (sshState().lens[field] >= SSH_FIELD_MAX) return;
        sshState().bufs[field][sshState().lens[field]] = ch;
        sshState().lens[field] += 1;
    }
}

fn backspaceAiFormField(field: usize) void {
    if (field >= AI_FIELD_COUNT or assistantProfiles().lens[field] == 0) return;
    // Protocol and Vision are toggle fields; they are not text-editable.
    if (field == @backingInt(AiField.protocol)) return;
    if (field == @backingInt(AiField.vision)) return;
    if (field == @backingInt(AiField.command)) return;
    assistantProfiles().lens[field] -= 1;
    while (assistantProfiles().lens[field] > 0 and (assistantProfiles().bufs[field][assistantProfiles().lens[field]] & 0xC0) == 0x80) {
        assistantProfiles().lens[field] -= 1;
    }
}

/// Cycle the Protocol form field to the next/previous valid protocol. The field
/// is constrained to valid values, so users toggle with ←/→ instead of typing.
fn cycleAiFormProtocol(forward: bool) void {
    const idx = @backingInt(AiField.protocol);
    const current = AppWindow.ai_chat.ApiProtocol.parse(assistantProfiles().bufs[idx][0..assistantProfiles().lens[idx]]);
    const next = current.cycle(forward);
    setAiDefault(.protocol, next.name());
    const preset = next.subscriptionPreset() orelse return;
    const base = aiField(.base_url);
    if (base.len == 0 or std.mem.eql(u8, base, AppWindow.ai_chat.DEFAULT_BASE_URL) or AppWindow.ai_chat.ApiProtocol.isSubscriptionBaseUrl(base)) {
        setAiDefault(.base_url, preset.base_url);
    }
    const model = aiField(.model);
    if (model.len == 0 or std.mem.eql(u8, model, AppWindow.ai_chat.DEFAULT_MODEL) or AppWindow.ai_chat.ApiProtocol.isSubscriptionModel(model)) {
        // Vision follows the replaced model's default unless the user toggled it.
        if (std.mem.eql(u8, aiField(.vision), AppWindow.ai_chat.defaultVisionForModel(model))) {
            setAiDefault(.vision, AppWindow.ai_chat.defaultVisionForModel(preset.model));
        }
        setAiDefault(.model, preset.model);
    }
}

test "cycleAiFormProtocol prefills subscription endpoint and model from the defaults" {
    const saved_protocol_len = assistantProfiles().lens[@backingInt(AiField.protocol)];
    const saved_protocol_buf = assistantProfiles().bufs[@backingInt(AiField.protocol)];
    const saved_base_len = assistantProfiles().lens[@backingInt(AiField.base_url)];
    const saved_base_buf = assistantProfiles().bufs[@backingInt(AiField.base_url)];
    const saved_model_len = assistantProfiles().lens[@backingInt(AiField.model)];
    const saved_model_buf = assistantProfiles().bufs[@backingInt(AiField.model)];
    const saved_vision_len = assistantProfiles().lens[@backingInt(AiField.vision)];
    const saved_vision_buf = assistantProfiles().bufs[@backingInt(AiField.vision)];
    defer {
        assistantProfiles().lens[@backingInt(AiField.protocol)] = saved_protocol_len;
        assistantProfiles().bufs[@backingInt(AiField.protocol)] = saved_protocol_buf;
        assistantProfiles().lens[@backingInt(AiField.base_url)] = saved_base_len;
        assistantProfiles().bufs[@backingInt(AiField.base_url)] = saved_base_buf;
        assistantProfiles().lens[@backingInt(AiField.model)] = saved_model_len;
        assistantProfiles().bufs[@backingInt(AiField.model)] = saved_model_buf;
        assistantProfiles().lens[@backingInt(AiField.vision)] = saved_vision_len;
        assistantProfiles().bufs[@backingInt(AiField.vision)] = saved_vision_buf;
    }

    setAiDefault(.protocol, "anthropic");
    setAiDefault(.base_url, AppWindow.ai_chat.DEFAULT_BASE_URL);
    setAiDefault(.model, AppWindow.ai_chat.DEFAULT_MODEL);
    setAiDefault(.vision, AppWindow.ai_chat.defaultVisionForModel(AppWindow.ai_chat.DEFAULT_MODEL));
    try std.testing.expectEqualStrings("on", aiField(.vision)); // deepseek-flash accepts images
    cycleAiFormProtocol(true);
    try std.testing.expectEqualStrings("codex", aiField(.protocol));
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api", aiField(.base_url));
    try std.testing.expectEqualStrings("gpt-5.4", aiField(.model));
    try std.testing.expectEqualStrings("off", aiField(.vision)); // the default-on Vision left with deepseek-flash

    setAiDefault(.vision, "on"); // a user toggle survives a model swap
    cycleAiFormProtocol(true); // codex -> kimi replaces the subscription model
    try std.testing.expectEqualStrings("kimi", aiField(.protocol));
    try std.testing.expectEqualStrings("kimi-for-coding", aiField(.model));
    try std.testing.expectEqualStrings("on", aiField(.vision));
    setAiDefault(.model, "leave-me");
    setAiDefault(.base_url, "https://example.test/v1");
    cycleAiFormProtocol(true); // kimi -> xai must keep a custom endpoint and model
    try std.testing.expectEqualStrings("xai", aiField(.protocol));
    try std.testing.expectEqualStrings("https://example.test/v1", aiField(.base_url));
    try std.testing.expectEqualStrings("leave-me", aiField(.model));
}

/// Protocol row display: the current protocol name plus a small ASCII toggle
/// affordance (←/→ switches between the valid protocols).
fn aiProtocolDisplay() []const u8 {
    const S = struct {
        threadlocal var buf: [48]u8 = undefined;
    };
    const p = AppWindow.ai_chat.ApiProtocol.parse(aiField(.protocol));
    return std.mem.print(&S.buf, "{s}   <-/->", .{p.name()}) catch p.name();
}

/// Vision is an on/off ←/→ toggle (default on only for image-capable models such
/// as deepseek-flash). Models with vision enabled can receive images pasted into
/// the chat composer with Ctrl+Shift+V.
fn toggleAiFormVision() void {
    const on = AppWindow.ai_chat.parseVisionEnabled(aiField(.vision));
    setAiDefault(.vision, if (on) "off" else "on");
}

/// Advance the focused AI form row if it is a ←/→ choice row (protocol, vision).
/// Shared by the arrow keys and a mouse click on the row (click = forward).
/// Returns whether the focused row was a choice row.
fn cycleFocusedAiFormChoice(forward: bool) bool {
    const focus = assistantProfiles().focus;
    if (focus == @backingInt(AiField.protocol)) {
        cycleAiFormProtocol(forward);
        return true;
    }
    if (focus == @backingInt(AiField.vision)) {
        toggleAiFormVision();
        return true;
    }
    return false;
}

test "cycleFocusedAiFormChoice advances only the ←/→ choice rows" {
    const saved_focus = assistantProfiles().focus;
    const saved_vision_len = assistantProfiles().lens[@backingInt(AiField.vision)];
    const saved_vision_buf = assistantProfiles().bufs[@backingInt(AiField.vision)];
    const saved_model_len = assistantProfiles().lens[@backingInt(AiField.model)];
    const saved_model_buf = assistantProfiles().bufs[@backingInt(AiField.model)];
    defer {
        assistantProfiles().focus = saved_focus;
        assistantProfiles().lens[@backingInt(AiField.vision)] = saved_vision_len;
        assistantProfiles().bufs[@backingInt(AiField.vision)] = saved_vision_buf;
        assistantProfiles().lens[@backingInt(AiField.model)] = saved_model_len;
        assistantProfiles().bufs[@backingInt(AiField.model)] = saved_model_buf;
    }

    setAiDefault(.vision, "on");
    assistantProfiles().focus = @backingInt(AiField.vision);
    try std.testing.expect(cycleFocusedAiFormChoice(true));
    try std.testing.expectEqualStrings("off", aiField(.vision));
    try std.testing.expect(cycleFocusedAiFormChoice(true));
    try std.testing.expectEqualStrings("on", aiField(.vision));

    setAiDefault(.model, "leave-me");
    assistantProfiles().focus = @backingInt(AiField.model);
    try std.testing.expect(!cycleFocusedAiFormChoice(true)); // text rows are not cycled by a click
    try std.testing.expectEqualStrings("leave-me", aiField(.model));
}

/// Vision row display: on/off plus the ←/→ toggle affordance.
fn aiVisionDisplay() []const u8 {
    const S = struct {
        threadlocal var buf: [32]u8 = undefined;
    };
    const on = AppWindow.ai_chat.parseVisionEnabled(aiField(.vision));
    return std.mem.print(&S.buf, "{s}   <-/->", .{if (on) "on" else "off"}) catch (if (on) "on" else "off");
}

fn handleAiListKey(ev: input_key.KeyEvent) void {
    const row_count = aiListRowCount();
    switch (ev.key) {
        .arrow_down, .tab => assistantProfiles().list_selected = (assistantProfiles().list_selected + 1) % row_count,
        .arrow_up => assistantProfiles().list_selected = if (assistantProfiles().list_selected == 0) row_count - 1 else assistantProfiles().list_selected - 1,
        .enter => runAiListRow(assistantProfiles().list_selected),
        else => {},
    }
}

fn aiListRowCount() usize {
    return switch (assistantProfiles().list_mode) {
        .manage => assistantProfiles().profile_count + 4,
        .edit_select, .delete_select, .switch_model => assistantProfiles().profile_count + 1,
    };
}

fn aiField(field: AiField) []const u8 {
    const idx: usize = @backingInt(field);
    return assistantProfiles().bufs[idx][0..assistantProfiles().lens[idx]];
}

const aiProfileField = profile_codec.aiProfileField;

fn runAiListRow(row: usize) void {
    switch (assistantProfiles().list_mode) {
        .manage => {
            if (row < assistantProfiles().profile_count) {
                connectAiProfile(row);
                return;
            }
            const action_row = row - assistantProfiles().profile_count;
            switch (action_row) {
                0 => openAiFormNew(),
                1 => openAiEditPicker(),
                2 => openAiDeletePicker(),
                else => sessionLauncherClose(),
            }
        },
        .edit_select => {
            if (row < assistantProfiles().profile_count) {
                openAiFormEdit(row);
            } else {
                openAiList();
            }
        },
        .delete_select => {
            if (row < assistantProfiles().profile_count) {
                deleteAiProfile(row);
                openAiList();
            } else {
                openAiList();
            }
        },
        .switch_model => {
            if (row < assistantProfiles().profile_count) {
                if (switchModelTarget()) |session| _ = applyProfileToSession(session, row);
            }
            launcherState().clearSwitchTarget();
            sessionLauncherClose();
        },
    }
}

fn deleteAiProfile(idx: usize) void {
    if (assistantProfiles().profile_count == 0) return;
    if (idx >= assistantProfiles().profile_count) return;
    if (assistantProfiles().profiles[idx].managed_by_magpie) {
        showStatusToast("Manage this profile in Magpie / 请在 Magpie 中管理此配置");
        return;
    }
    const deleted_is_default = std.mem.eql(u8, aiProfileField(&assistantProfiles().profiles[idx], .name), aiDefaultProfileName());
    var i = idx;
    while (i + 1 < assistantProfiles().profile_count) : (i += 1) {
        assistantProfiles().profiles[i] = assistantProfiles().profiles[i + 1];
    }
    assistantProfiles().profile_count -= 1;
    assistantProfiles().list_selected = @min(assistantProfiles().list_selected, aiListRowCount() - 1);
    if (deleted_is_default) {
        if (AppWindow.g_allocator) |allocator| Config.removeConfigKeys(allocator, &.{"ai-default-profile"}) catch {};
        invalidateAiDefaultName();
    }
    if (AppWindow.g_allocator) |allocator| saveAiProfiles(allocator);
}

fn connectAiFromForm() void {
    const idx = saveAiFormProfile() orelse return;
    connectAiProfile(idx);
}

fn saveAiFormOnly() void {
    _ = saveAiFormProfile() orelse return;
    sessionLauncherClose();
}

fn cancelAiFormOrLauncher() void {
    sessionLauncherBackOrClose();
}

fn oauthWake() void {
    window_backend.postWakeup();
}

fn oauthOpen(url: []const u8) void {
    _ = platform_open_url.open(std.heap.page_allocator, .{ .kind = .html, .url = url });
}

fn startSubscriptionSignIn() void {
    const provider = oauth_clientProvider() orelse return;
    if (!oauth_login.start(provider, oauthWake, oauthOpen)) {
        showStatusToast(i18n.s().sl_ai_oauth_busy);
    }
}

fn oauth_clientProvider() ?oauth_codec.Provider {
    return oauth_codec.Provider.parse(AppWindow.ai_chat.ApiProtocol.parse(aiField(.protocol)).name());
}

fn signInRowDisplay() []const u8 {
    const S = struct {
        threadlocal var buf: [96]u8 = undefined;
    };
    const provider = oauth_clientProvider() orelse return "—";
    const status = oauth_login.row(provider);
    if (status.phase == .waiting and status.code_len > 0) {
        return std.mem.print(&S.buf, "{s}  {s}", .{ status.code[0..status.code_len], i18n.s().sl_ai_oauth_waiting }) catch i18n.s().sl_ai_oauth_waiting;
    }
    if (status.phase == .waiting) return i18n.s().sl_ai_oauth_connecting;
    if (status.phase == .failed and status.detail_len > 0) {
        return std.mem.print(&S.buf, "{s} {s}", .{ i18n.s().sl_ai_oauth_failed, status.detail[0..status.detail_len] }) catch i18n.s().sl_ai_oauth_failed;
    }
    if (status.phase == .failed) return i18n.s().sl_ai_oauth_failed;
    if (status.has_credential or status.phase == .done) return i18n.s().sl_ai_oauth_signed_in;
    return i18n.s().sl_ai_oauth_enter;
}

fn runAiFormFocusAction() void {
    if (assistantProfiles().focus == @backingInt(AiField.command)) {
        if (oauth_clientProvider() != null) {
            startSubscriptionSignIn();
            return;
        }
        assistantProfiles().focusNextRow();
        return;
    }
    if (assistantProfiles().focus < AI_FIELD_COUNT) {
        assistantProfiles().focusNextRow();
        return;
    }
    switch (assistantProfiles().focus - AI_FIELD_COUNT) {
        0 => connectAiFromForm(),
        1 => saveAiFormOnly(),
        else => cancelAiFormOrLauncher(),
    }
}

fn saveAiFormProfile() ?usize {
    const allocator = AppWindow.g_allocator orelse return null;
    const base_url = aiField(.base_url);
    const model = aiField(.model);
    if (!aiProfileInputsValid(aiField(.protocol), base_url, model)) return null;

    const editing_existing = assistantProfiles().edit_index != AI_PROFILE_NONE;
    if (editing_existing and assistantProfiles().profiles[assistantProfiles().edit_index].managed_by_magpie) {
        showStatusToast("Manage this profile in Magpie / 请在 Magpie 中管理此配置");
        return null;
    }
    const idx = if (editing_existing)
        assistantProfiles().edit_index
    else blk: {
        const st = assistantProfiles();
        const managed_count: usize = if (assistant_profile_store.magpie.managedIndex(st.profiles[0..st.profile_count]) != null) 1 else 0;
        if (st.profile_count - managed_count >= assistant_profile_store.PERSONAL_PROFILE_MAX) return null;
        const next = st.profile_count;
        st.profiles[next] = .{};
        assistantProfiles().profile_count += 1;
        break :blk next;
    };

    // Capture the pre-edit name so a rename of the current default profile
    // can keep `ai-default-profile` pointing at it instead of falling back
    // to the first profile.
    var old_name_buf: [256]u8 = undefined;
    var old_name_len: usize = 0;
    if (editing_existing) {
        const old_name = aiProfileField(&assistantProfiles().profiles[idx], .name);
        old_name_len = @min(old_name.len, old_name_buf.len);
        @memcpy(old_name_buf[0..old_name_len], old_name[0..old_name_len]);
    }

    for (0..AI_FIELD_COUNT) |i| {
        assistantProfiles().profiles[idx].lens[i] = assistantProfiles().lens[i];
        @memcpy(assistantProfiles().profiles[idx].fields[i][0..assistantProfiles().lens[i]], assistantProfiles().bufs[i][0..assistantProfiles().lens[i]]);
    }
    if (assistantProfiles().profiles[idx].lens[@backingInt(AiField.name)] == 0) {
        const fallback = if (model.len > 0) model else aiField(.protocol);
        const len = @min(fallback.len, AI_FIELD_MAX);
        @memcpy(assistantProfiles().profiles[idx].fields[@backingInt(AiField.name)][0..len], fallback[0..len]);
        assistantProfiles().profiles[idx].lens[@backingInt(AiField.name)] = len;
    }

    if (editing_existing and old_name_len > 0) {
        const old_name = old_name_buf[0..old_name_len];
        const new_name = aiProfileField(&assistantProfiles().profiles[idx], .name);
        if (!std.mem.eql(u8, old_name, new_name) and std.mem.eql(u8, old_name, aiDefaultProfileName())) {
            Config.setConfigValue(allocator, "ai-default-profile", new_name) catch {};
            invalidateAiDefaultName();
        }
    }

    saveAiProfiles(allocator);
    assistantProfiles().edit_index = idx;
    return idx;
}

fn connectAiProfile(idx: usize) void {
    connectAiProfileWithAgentOverride(idx, null);
}

fn connectAiProfileWithAgentOverride(idx: usize, agent_override: ?[]const u8) void {
    _ = spawnAiProfileWithAgentOverride(idx, agent_override);
}

fn spawnAiProfileWithAgentOverride(idx: usize, agent_override: ?[]const u8) bool {
    if (idx >= assistantProfiles().profile_count) return false;
    const profile = &assistantProfiles().profiles[idx];
    const name = aiProfileField(profile, .name);
    const base_url = aiProfileField(profile, .base_url);
    const api_key = aiProfileField(profile, .api_key);
    const model = aiProfileField(profile, .model);
    const system_prompt = aiProfileField(profile, .system_prompt);
    const thinking = aiProfileField(profile, .thinking);
    const reasoning_effort = aiProfileField(profile, .reasoning_effort);
    const stream_val = aiProfileField(profile, .stream);
    const agent_val = agent_override orelse aiProfileField(profile, .agent);
    const protocol = aiProfileField(profile, .protocol);
    const max_tokens = std.fmt.parseInt(u32, std.mem.trim(u8, aiProfileField(profile, .max_tokens), " \t"), 10) catch 8192;
    const vision_val = aiProfileField(profile, .vision);
    if (!aiProfileInputsValid(protocol, base_url, model)) return false;

    sessionLauncherClose();
    return AppWindow.spawnAiChatTab(name, base_url, api_key, model, protocol, system_prompt, thinking, reasoning_effort, profile.efforts, stream_val, agent_val, max_tokens, vision_val);
}

/// Apply profile `idx` to the given live session in place (provider/model only)
/// and kick off the background summary. Returns false on an invalid profile.
fn applyProfileToSession(session: *AppWindow.ai_chat.Session, idx: usize) bool {
    if (idx >= assistantProfiles().profile_count) return false;
    const profile = &assistantProfiles().profiles[idx];
    const base_url = aiProfileField(profile, .base_url);
    const api_key = aiProfileField(profile, .api_key);
    const model = aiProfileField(profile, .model);
    const thinking = aiProfileField(profile, .thinking);
    const reasoning_effort = aiProfileField(profile, .reasoning_effort);
    const protocol = aiProfileField(profile, .protocol);
    const max_tokens = std.fmt.parseInt(u32, std.mem.trim(u8, aiProfileField(profile, .max_tokens), " \t"), 10) catch 8192;
    const vision_val = aiProfileField(profile, .vision);
    if (!aiProfileInputsValid(protocol, base_url, model)) return false;
    ai_chat.applyProviderProfile(session, base_url, api_key, model, protocol, thinking, reasoning_effort, profile.efforts, max_tokens, vision_val);
    AppWindow.applyUiEffect(.repaint);
    return true;
}

pub fn switchSessionModelByProfileName(session: *AppWindow.ai_chat.Session, profile_name: []const u8) ModelProfileSwitchResult {
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) return .no_profile;
    var names: [AI_PROFILE_MAX][]const u8 = undefined;
    for (0..assistantProfiles().profile_count) |i| names[i] = aiProfileField(&assistantProfiles().profiles[i], .name);
    const idx = ai_model_switch.matchProfileByName(names[0..assistantProfiles().profile_count], profile_name) orelse return .unknown_profile;
    return if (applyProfileToSession(session, idx)) .switched else .failed;
}

/// Open the profile picker in switch-model mode, bound to `session`.
pub fn openSwitchModelPicker(session: *AppWindow.ai_chat.Session) void {
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) {
        session.appendLocalToolMessage(i18n.s().ai_model_no_profiles);
        AppWindow.applyUiEffect(.repaint);
        return;
    }
    setSwitchModelTarget(session);
    openAiList(); // sets visibility flags + mode .manage
    assistantProfiles().list_mode = .switch_model;
    assistantProfiles().list_selected = @min(assistantProfiles().list_selected, aiListRowCount() - 1);
}

/// `/model <name>`: match by name and apply directly; on no match, note the
/// available profiles in the transcript and fall back to opening the picker.
pub fn switchModelByName(session: *AppWindow.ai_chat.Session, name: []const u8) void {
    switch (switchSessionModelByProfileName(session, name)) {
        .switched => return,
        .no_profile, .unknown_profile, .failed => {
            session.appendLocalToolMessage(i18n.s().ai_model_unknown_profile);
            openSwitchModelPicker(session);
        },
    }
}

/// Build a standalone copilot Session from the default AI profile (Issue #98).
/// Mirrors spawnAiProfileWithAgentOverride's profile reading but returns a
/// Session with copilot mode + the copilot system prompt, instead of a tab.
pub fn makeCopilotSessionForDefaultProfile() ?*ai_chat.Session {
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) return null;
    const idx = defaultAiProfileIndex();
    if (idx >= assistantProfiles().profile_count) return null;
    const profile = &assistantProfiles().profiles[idx];
    const base_url = aiProfileField(profile, .base_url);
    const api_key = aiProfileField(profile, .api_key);
    const model = aiProfileField(profile, .model);
    const thinking = aiProfileField(profile, .thinking);
    const reasoning_effort = aiProfileField(profile, .reasoning_effort);
    const stream_val = aiProfileField(profile, .stream);
    const protocol = aiProfileField(profile, .protocol);
    const max_tokens = std.fmt.parseInt(u32, std.mem.trim(u8, aiProfileField(profile, .max_tokens), " \t"), 10) catch 8192;
    const vision_val = aiProfileField(profile, .vision);
    if (!aiProfileInputsValid(protocol, base_url, model)) return null;
    const allocator = AppWindow.g_allocator orelse return null;
    const session = ai_chat.Session.initWithVision(
        allocator,
        "Copilot",
        base_url,
        api_key,
        model,
        protocol,
        ai_chat.COPILOT_SYSTEM_PROMPT,
        thinking,
        reasoning_effort,
        stream_val,
        "true", // agent_enabled
        vision_val,
    ) catch return null;
    session.max_tokens = max_tokens;
    session.effort_levels = profile.efforts;
    session.copilot = true;
    return session;
}

pub const DefaultAiProfileSnapshot = struct {
    base_url: []u8,
    api_key: []u8,
    model: []u8,
    protocol: ai_chat.ApiProtocol,
    thinking_enabled: bool,
    reasoning_effort: []u8,
    max_tokens: u32,

    pub fn deinit(self: *DefaultAiProfileSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.base_url);
        allocator.free(self.api_key);
        allocator.free(self.model);
        allocator.free(self.reasoning_effort);
        self.* = undefined;
    }
};

pub fn defaultAiProfileSnapshot(allocator: std.mem.Allocator) ?DefaultAiProfileSnapshot {
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) return null;
    const idx = defaultAiProfileIndex();
    if (idx >= assistantProfiles().profile_count) return null;
    const profile = &assistantProfiles().profiles[idx];
    const base_url = aiProfileField(profile, .base_url);
    const api_key = aiProfileField(profile, .api_key);
    const model = aiProfileField(profile, .model);
    const thinking = aiProfileField(profile, .thinking);
    const reasoning_effort = aiProfileField(profile, .reasoning_effort);
    const protocol = aiProfileField(profile, .protocol);
    const max_tokens = std.fmt.parseInt(u32, std.mem.trim(u8, aiProfileField(profile, .max_tokens), " \t"), 10) catch 8192;
    if (base_url.len == 0 or model.len == 0) return null;
    if (!isHttpUrlish(base_url)) return null;

    const base_url_copy = allocator.dupe(u8, base_url) catch return null;
    const api_key_copy = allocator.dupe(u8, api_key) catch {
        allocator.free(base_url_copy);
        return null;
    };
    const model_copy = allocator.dupe(u8, model) catch {
        allocator.free(base_url_copy);
        allocator.free(api_key_copy);
        return null;
    };
    const reasoning_copy = allocator.dupe(u8, reasoning_effort) catch {
        allocator.free(base_url_copy);
        allocator.free(api_key_copy);
        allocator.free(model_copy);
        return null;
    };
    return .{
        .base_url = base_url_copy,
        .api_key = api_key_copy,
        .model = model_copy,
        .protocol = defaultAiProfileSnapshotProtocol(base_url, protocol),
        .thinking_enabled = !std.mem.eql(u8, thinking, "disabled"),
        .reasoning_effort = reasoning_copy,
        .max_tokens = max_tokens,
    };
}

fn defaultAiProfileSnapshotProtocol(base_url: []const u8, protocol: []const u8) ai_chat.ApiProtocol {
    var parsed = ai_chat.ApiProtocol.parse(protocol);
    if (parsed == .chat_completions and ai_chat_protocol.isAnthropicBaseUrl(base_url)) {
        parsed = .anthropic;
    }
    return parsed;
}

test "default AI profile snapshot normalizes Anthropic URL with default protocol" {
    try std.testing.expectEqual(
        ai_chat.ApiProtocol.anthropic,
        defaultAiProfileSnapshotProtocol("https://api.anthropic.com", ""),
    );
}

test "overlays: missing copilot API with no profile opens Quick Configure" {
    const saved_loaded = assistantProfiles().profiles_loaded;
    const saved_count = assistantProfiles().profile_count;
    const saved_list = g_ai_list_visible;
    const saved_form = assistantProfiles().form_visible;
    const saved_quick = quickAiForm().visible;
    const saved_launcher = g_session_launcher_visible;
    defer {
        assistantProfiles().profiles_loaded = saved_loaded;
        assistantProfiles().profile_count = saved_count;
        g_ai_list_visible = saved_list;
        assistantProfiles().form_visible = saved_form;
        quickAiForm().visible = saved_quick;
        g_session_launcher_visible = saved_launcher;
    }

    assistantProfiles().profiles_loaded = true;
    assistantProfiles().profile_count = 0;
    g_ai_list_visible = true;
    assistantProfiles().form_visible = false;
    quickAiForm().visible = false;

    openAiConfigForMissingCopilotApi();

    // No AI configured → guide setup via the Quick Configure overlay, not the full
    // 13-field profile form (which assistantProfiles().form_visible tracks).
    try std.testing.expect(quickAiForm().visible);
    try std.testing.expect(!assistantProfiles().form_visible);
    try std.testing.expect(!g_ai_list_visible);
}

/// Cached value of the `ai-default-profile` config key. Cached to avoid file
/// IO on every render frame; invalidated on in-app writes.
fn aiDefaultProfileName() []const u8 {
    if (!assistantProfiles().default_loaded) {
        assistantProfiles().default_loaded = true;
        assistantProfiles().default_name_len = 0;
        const allocator = AppWindow.g_allocator orelse return "";
        var cfg = Config.load(allocator) catch return "";
        defer cfg.deinit(allocator);
        const name = cfg.@"ai-default-profile";
        const len = @min(name.len, assistantProfiles().default_name_buf.len);
        @memcpy(assistantProfiles().default_name_buf[0..len], name[0..len]);
        assistantProfiles().default_name_len = len;
    }
    return assistantProfiles().default_name_buf[0..assistantProfiles().default_name_len];
}

fn invalidateAiDefaultName() void {
    assistantProfiles().default_loaded = false;
}

/// Cache of the `ai-subagent-profile` config key, pushed by the app layer at
/// startup and on config reload (no file IO on the resolve path).
const SubagentProfileName = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn set(self: *SubagentProfileName, name: []const u8) void {
        const len = @min(name.len, self.buf.len);
        @memcpy(self.buf[0..len], name[0..len]);
        self.len = len;
    }

    fn slice(self: *const SubagentProfileName) []const u8 {
        return self.buf[0..self.len];
    }
};
threadlocal var g_subagent_profile_name: SubagentProfileName = .{};

pub fn setSubagentProfileName(name: []const u8) void {
    g_subagent_profile_name.set(name);
}

/// ai_chat.SubagentProfileResolver: map the configured profile name to owned
/// credentials. Any miss (unset key, unknown name, invalid profile) returns
/// null — the subagent then falls back to the main conversation's profile.
/// API key for a conversation restored from history, taken from the saved AI
/// profiles (registered as `api_key_resolver`'s resolver by AppWindow).
pub fn resolveApiKeyForEndpoint(base_url: []const u8, model: []const u8, out: []u8) ?[]const u8 {
    loadAiProfiles();
    var candidates: [assistant_profiles.AI_PROFILE_MAX]api_key_resolver.Candidate = undefined;
    const count = @min(assistantProfiles().profile_count, candidates.len);
    for (0..count) |i| {
        const profile = &assistantProfiles().profiles[i];
        candidates[i] = .{ .base_url = aiProfileField(profile, .base_url), .model = aiProfileField(profile, .model), .api_key = aiProfileField(profile, .api_key) };
    }
    const key = api_key_resolver.pickKey(candidates[0..count], base_url, model) orelse return null;
    if (key.len > out.len) return null;
    @memcpy(out[0..key.len], key);
    return out[0..key.len];
}

pub fn resolveSubagentProfileOverride(allocator: std.mem.Allocator) ?ai_chat.SubagentProfileOverride {
    const name = g_subagent_profile_name.slice();
    if (name.len == 0) return null;
    loadAiProfiles();
    var found: ?usize = null;
    for (0..assistantProfiles().profile_count) |i| {
        if (std.mem.eql(u8, aiProfileField(&assistantProfiles().profiles[i], .name), name)) {
            found = i;
            break;
        }
    }
    const idx = found orelse return null;
    const profile = &assistantProfiles().profiles[idx];
    const base_url = aiProfileField(profile, .base_url);
    const model = aiProfileField(profile, .model);
    if (base_url.len == 0 or model.len == 0) return null;
    if (!isHttpUrlish(base_url)) return null;

    const base_url_copy = allocator.dupe(u8, base_url) catch return null;
    const api_key_copy = allocator.dupe(u8, aiProfileField(profile, .api_key)) catch {
        allocator.free(base_url_copy);
        return null;
    };
    const model_copy = allocator.dupe(u8, model) catch {
        allocator.free(base_url_copy);
        allocator.free(api_key_copy);
        return null;
    };
    const reasoning_copy = allocator.dupe(u8, aiProfileField(profile, .reasoning_effort)) catch {
        allocator.free(base_url_copy);
        allocator.free(api_key_copy);
        allocator.free(model_copy);
        return null;
    };
    return .{
        .base_url = base_url_copy,
        .api_key = api_key_copy,
        .model = model_copy,
        .protocol = ai_chat.ApiProtocol.parse(aiProfileField(profile, .protocol)),
        .thinking_enabled = !std.mem.eql(u8, aiProfileField(profile, .thinking), "disabled"),
        .reasoning_effort = reasoning_copy,
        .max_tokens = std.fmt.parseInt(u32, std.mem.trim(u8, aiProfileField(profile, .max_tokens), " \t"), 10) catch 8192,
    };
}

/// Index of the default AI profile, resolved by name from config. Falls back
/// to the first profile. Returns 0 when no profiles exist (callers guard).
fn defaultAiProfileIndex() usize {
    loadAiProfiles();
    const st = assistantProfiles();
    if (assistant_profile_store.magpie.managedIndex(st.profiles[0..st.profile_count])) |idx| return idx;
    if (assistantProfiles().profile_count == 0) return 0;
    var names: [AI_PROFILE_MAX][]const u8 = undefined;
    for (0..assistantProfiles().profile_count) |i| {
        names[i] = aiProfileField(&assistantProfiles().profiles[i], .name);
    }
    return command_palette_model.resolveDefaultIndex(names[0..assistantProfiles().profile_count], aiDefaultProfileName());
}

/// Name of the profile `delta` positions from the current default, wrapping in
/// both directions (+1 for next, -1 for previous). Empty when no profiles exist.
fn cycledDefaultAiProfileName(delta: i64) []const u8 {
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) return "";
    const idx = command_palette_model.cycleIndex(defaultAiProfileIndex(), assistantProfiles().profile_count, delta);
    return aiProfileField(&assistantProfiles().profiles[idx], .name);
}

/// Persist the default AI profile `delta` positions from the current one
/// (+1 next, -1 previous). No-op when no profiles exist.
fn cycleDefaultAiProfile(delta: i64) void {
    const allocator = AppWindow.g_allocator orelse return;
    loadAiProfiles();
    if (assistantProfiles().profile_count == 0) return;
    const next_name = cycledDefaultAiProfileName(delta);
    Config.setConfigValue(allocator, "ai-default-profile", next_name) catch {};
    invalidateAiDefaultName();
}

fn isHttpUrlish(value: []const u8) bool {
    return std.mem.startsWith(u8, value, "https://") or std.mem.startsWith(u8, value, "http://");
}

/// Gate for the fields a profile needs before save/connect.
fn aiProfileInputsValid(protocol: []const u8, base_url: []const u8, model: []const u8) bool {
    _ = protocol;
    return base_url.len > 0 and model.len > 0 and isHttpUrlish(base_url);
}

test "aiProfileInputsValid requires an http base url and a model" {
    try std.testing.expect(!aiProfileInputsValid(
        "codex",
        "",
        "gpt",
    ));
    try std.testing.expect(!aiProfileInputsValid("", "api.example.com", "gpt"));
    try std.testing.expect(aiProfileInputsValid("kimi", "https://api.kimi.com/coding", "kimi-for-coding"));
}

fn loadAiProfiles() void {
    if (assistantProfiles().profiles_loaded) return;
    assistantProfiles().profiles_loaded = true;
    const allocator = AppWindow.g_allocator orelse return;
    assistantProfiles().profile_count = assistant_profile_store.loadAvailableProfiles(allocator, assistantProfiles().profiles[0..]);
    assistantProfiles().known_count = 0;
    assistantProfiles().rememberProfileNames();
}

fn saveAiProfiles(allocator: std.mem.Allocator) void {
    const st = assistantProfiles();
    if (!assistant_profile_store.saveProfilesKeepingNew(allocator, st.profiles[0..st.profile_count], st.knownNames())) showStatusToast("Failed to save AI profiles");
    st.rememberProfileNames();
}

fn loadSshProfiles() void {
    if (sshState().profiles_loaded) return;
    sshState().profiles_loaded = true;
    const allocator = AppWindow.g_allocator orelse return;
    sshState().profile_count = ssh_profile_store.loadProfiles(allocator, sshState().profiles[0..]);
    sshState().known_count = 0;
    sshState().rememberProfileNames();
}

/// Sync rewrote ssh_hosts / ai_profiles: drop this window's cached list so the
/// next use reloads it. Deferred (false) while a list or form that indexes
/// into the cache is open; the caller retries.
pub fn reloadProfileCachesAfterSync(ssh: bool, ai: bool) bool {
    if (ssh and (sshState().list_visible or sshState().form_visible)) return false;
    if (ai and (g_ai_list_visible or assistantProfiles().form_visible)) return false;
    if (ssh) sshState().profiles_loaded = false;
    if (ai) assistantProfiles().profiles_loaded = false;
    return true;
}

fn saveSshProfiles(allocator: std.mem.Allocator) void {
    if (!saveSshProfilesChecked(allocator)) showStatusToast("Failed to save SSH profiles");
}

fn saveSshProfilesChecked(allocator: std.mem.Allocator) bool {
    const st = sshState();
    defer st.rememberProfileNames();
    return ssh_profile_store.saveProfilesKeepingNew(allocator, st.profiles[0..st.profile_count], st.knownNames());
}

fn loadOpenSshConfigDefault() void {
    const allocator = AppWindow.g_allocator orelse return;
    loadSshProfiles();

    const path = platform_dirs.openSshConfigPath(allocator) catch {
        openSshList();
        showStatusToast("OpenSSH config not found");
        return;
    };
    defer allocator.free(path);

    const content = std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, allocator, .limited(1024 * 1024)) catch {
        openSshList();
        showStatusToast("OpenSSH config not found");
        return;
    };
    defer allocator.free(content);

    var candidates_buf: [SSH_PROFILE_MAX]openssh_config_import.Candidate = undefined;
    const candidates = openssh_config_import.parseCandidates(content, &candidates_buf);
    var stats = OpenSshImportStats{};
    for (candidates) |candidate| mergeOpenSshCandidate(candidate, &stats);

    var saved = true;
    if (stats.created + stats.updated > 0) {
        saved = saveSshProfilesChecked(allocator);
    }
    openSshList();

    var msg_buf: [96]u8 = undefined;
    const msg = if (stats.created + stats.updated == 0)
        "No OpenSSH hosts imported"
    else if (!saved)
        std.mem.print(&msg_buf, "Imported {d}, updated {d} SSH profiles (not saved)", .{ stats.created, stats.updated }) catch "Imported OpenSSH profiles (not saved)"
    else
        std.mem.print(&msg_buf, "Imported {d}, updated {d} SSH profiles", .{ stats.created, stats.updated }) catch "Imported OpenSSH profiles";
    showStatusToast(msg);
}

fn sessionTwoColumnWidth(left: []const u8, right: []const u8) f32 {
    const right_w = if (right.len > 0) measureTitlebarText(right) + 36.0 else 0.0;
    return measureTitlebarText(left) + right_w + 80.0;
}

fn sessionLauncherTitle() []const u8 {
    if (pair_ui.form().visible) return pair_ui.title();
    if (recipe_ui.form().visible) return i18n.s().recipe_form_title;
    if (feishuForm().visible) return i18n.s().feishu_form_title;
    if (quickAiForm().visible) return i18n.s().quick_ai_form_title;
    if (g_ai_history_source_visible) return i18n.s().sl_sessions;
    if (assistantProfiles().form_visible) {
        return i18n.s().sl_ai_agent;
    }
    if (g_ai_list_visible) {
        return switch (assistantProfiles().list_mode) {
            .manage => i18n.s().sl_llm_providers,
            .edit_select => i18n.s().sl_edit_llm_provider,
            .delete_select => i18n.s().sl_delete_llm_provider,
            .switch_model => i18n.s().sl_switch_model_title,
        };
    }
    if (sshState().form_visible) return i18n.s().sl_ssh_server;
    if (sshState().list_visible) {
        return switch (sshState().list_mode) {
            .manage => i18n.s().sl_ssh_servers,
            .edit_select => i18n.s().sl_edit_ssh_server,
            .delete_select => i18n.s().sl_delete_ssh_server,
            .ai_history_select => "Sessions SSH Profile",
            .tmux_connect => "tmux SSH Profile",
        };
    }
    return i18n.s().sl_new_session;
}

fn sessionLauncherHint() []const u8 {
    if (pair_ui.form().visible) return pair_ui.hint();
    if (recipe_ui.form().visible) return i18n.s().recipe_form_hint;
    if (feishuForm().visible) return i18n.s().toast_feishu_restart;
    if (g_ai_history_source_visible) return "Choose a source";
    if (assistantProfiles().form_visible) {
        return assistantProfiles().managedHint(i18n.s().sl_magpie_context, i18n.s().sl_hint_magpie_form) orelse i18n.s().sl_hint_ai_form;
    }
    if (g_ai_list_visible) {
        return switch (assistantProfiles().list_mode) {
            .manage => i18n.s().sl_hint_ai_manage,
            .edit_select => i18n.s().sl_hint_choose_profile_edit,
            .delete_select => i18n.s().sl_hint_choose_profile_delete,
            .switch_model => i18n.s().sl_switch_model_hint,
        };
    }
    if (sshState().form_visible) return i18n.s().sl_hint_ssh_form;
    if (sshState().list_visible) {
        const has_filter = sshState().list_filter_len > 0;
        return switch (sshState().list_mode) {
            .manage => if (has_filter) i18n.s().sl_hint_ssh_filter_edits else i18n.s().sl_hint_ssh_filter_manage,
            .edit_select => if (has_filter) i18n.s().sl_hint_ssh_filter_choose_edit else i18n.s().sl_hint_choose_server_edit,
            .delete_select => if (has_filter) i18n.s().sl_hint_ssh_filter_choose_delete else i18n.s().sl_hint_choose_server_delete,
            .ai_history_select => if (has_filter) "Filter profiles" else "Choose a profile or go back",
            .tmux_connect => if (has_filter) "Filter profiles" else "Choose a profile or go back",
        };
    }
    return i18n.s().sl_hint_main;
}

fn sessionDesiredBoxWidth() f32 {
    const title = sessionLauncherTitle();
    const hint = sessionLauncherHint();
    var desired = @max(measureTitlebarText(title), measureTitlebarText(hint)) + 48.0;
    if (pair_ui.form().visible) {
        // Wide enough for both instruction lines (the strong text needs a
        // couple of pixels over its measure) and for every row's value.
        desired = @max(desired, @max(measureTitlebarText(hint), measureTitlebarText(pair_ui.hintMore())) + 56.0);
        var value_buf: [96]u8 = undefined;
        for (pair_ui.form().rows()) |row| {
            desired = @max(desired, sessionTwoColumnWidth(pair_ui.rowLabel(row), pair_ui.rowValue(row, &value_buf)));
        }
    }
    if (sshState().list_visible) {
        desired = @max(desired, measureTitlebarText(i18n.s().sl_search_ssh_servers) + 96.0);
    }

    if (assistantProfiles().form_visible) {
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_profile_name, aiField(.name)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_base_url, aiField(.base_url)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_api_key, aiField(.api_key)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_model, aiField(.model)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_system, aiField(.system_prompt)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_thinking, aiField(.thinking)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_effort, aiField(.reasoning_effort)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_stream, aiField(.stream)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_protocol, aiProtocolDisplay()));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_max_tokens, aiField(.max_tokens)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_vision, aiVisionDisplay()));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_command, signInRowDisplay()));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_save_open, i18n.s().sl_v_agent));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_save, i18n.s().sl_v_profile));
        desired = @max(desired, sessionTwoColumnWidth(sessionLauncherCancelLabel(), "Esc"));
        return desired;
    }

    if (sshState().form_visible) {
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ssh_server_name, sshField(.name)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ssh_ip_host, sshField(.ip)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ssh_user, sshField(.user)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ssh_password, sshField(.password)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ssh_port, sshField(.port)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ssh_jump_host, sshField(.proxy_jump)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ssh_proxy_type, sshProxyTypeDisplay()));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ssh_proxy_host, sshField(.proxy_host)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ssh_proxy_port, sshField(.proxy_port)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ssh_auth_method, sshAuthMethodDisplay()));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ssh_identity_file, sshField(.identity_file)));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_save_connect, platform_pty_command.sshLauncherDetail()));
        desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_save, i18n.s().sl_v_profile));
        desired = @max(desired, sessionTwoColumnWidth(sessionLauncherCancelLabel(), "Esc"));
        return desired;
    }

    if (g_ai_list_visible) {
        var row: usize = 0;
        while (row < assistantProfiles().profile_count) : (row += 1) {
            var detail_buf: [AI_FIELD_MAX]u8 = undefined;
            const profile = &assistantProfiles().profiles[row];
            const model = aiProfileField(profile, .model);
            const base_url = aiProfileField(profile, .base_url);
            const detail = if (model.len > 0)
                model
            else
                std.mem.print(&detail_buf, "{s}", .{base_url}) catch "";
            desired = @max(desired, sessionTwoColumnWidth(aiProfileField(profile, .name), detail));
        }
        switch (assistantProfiles().list_mode) {
            .manage => {
                desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_new_llm_provider, i18n.s().sl_v_add));
                desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_edit_llm_provider, if (assistantProfiles().profile_count > 0) i18n.s().sl_v_choose else i18n.s().sl_v_no_profile));
                desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_delete_llm_provider, if (assistantProfiles().profile_count > 0) i18n.s().sl_v_choose else i18n.s().sl_v_no_profile));
                desired = @max(desired, sessionTwoColumnWidth(sessionLauncherCancelLabel(), "Esc"));
            },
            .edit_select, .delete_select, .switch_model => {
                desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_back, i18n.s().sl_v_manage));
            },
        }
        return desired;
    }

    if (sshState().list_visible) {
        var profile_idx: usize = 0;
        while (profile_idx < sshState().profile_count) : (profile_idx += 1) {
            var target_buf: [SSH_FIELD_MAX * 2]u8 = undefined;
            const profile = &sshState().profiles[profile_idx];
            if (!sshProfileMatchesFilter(profile)) continue;
            const host = profileField(profile, .ip);
            const user = profileField(profile, .user);
            const port = profileField(profile, .port);
            const target = if (port.len > 0)
                std.mem.print(&target_buf, "{s}@{s}:{s}", .{ user, host, port }) catch ""
            else
                std.mem.print(&target_buf, "{s}@{s}", .{ user, host }) catch "";
            desired = @max(desired, sessionTwoColumnWidth(profileField(profile, .name), target));
        }
        switch (sshState().list_mode) {
            .manage => {
                desired = @max(desired, sessionTwoColumnWidth("Load OpenSSH config", "~/.ssh/config"));
                desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_new_ssh_server, i18n.s().sl_v_add));
                desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_edit_ssh_server, if (sshState().profile_count > 0) i18n.s().sl_v_choose else i18n.s().sl_v_no_server));
                desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_delete_ssh_server, if (sshState().profile_count > 0) i18n.s().sl_v_choose else i18n.s().sl_v_no_server));
                desired = @max(desired, sessionTwoColumnWidth(sessionLauncherCancelLabel(), "Esc"));
            },
            .edit_select, .delete_select => {
                if (sshState().list_mode == .delete_select) {
                    desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_delete_selected_ssh_servers, i18n.s().sl_v_choose));
                }
                desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_back, i18n.s().sl_v_manage));
            },
            .ai_history_select => {
                desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_back, i18n.s().sl_sessions));
            },
            .tmux_connect => {
                desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_back, "tmux"));
            },
        }
        return desired;
    }

    if (g_ai_history_source_visible) {
        desired = @max(desired, sessionTwoColumnWidth("Local", "This computer"));
        if (platform_pty_command.sessionLauncherWslRow() != null) {
            desired = @max(desired, sessionTwoColumnWidth("WSL", "Default distro"));
        }
        desired = @max(desired, sessionTwoColumnWidth("SSH Profile...", "Choose server"));
        desired = @max(desired, sessionTwoColumnWidth(sessionLauncherCancelLabel(), "Esc"));
        return desired;
    }

    desired = @max(desired, sessionTwoColumnWidth(AppWindow.configuredLocalShellSessionTitle(), AppWindow.configuredLocalShellSessionDetail()));
    desired = @max(desired, sessionTwoColumnWidth("SSH", i18n.s().sl_v_connect_server));
    if (platform_pty_command.sessionLauncherWslRow() != null) {
        desired = @max(desired, sessionTwoColumnWidth("WSL", platform_pty_command.wslLauncherDetail()));
    }
    desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_ai_agent, defaultAiModeLabel()));
    desired = @max(desired, sessionTwoColumnWidth(i18n.s().sl_sessions, i18n.s().sl_sessions_detail));
    desired = @max(desired, sessionTwoColumnWidth(i18n.s().pf_title, i18n.s().pf_detail));
    desired = @max(desired, sessionTwoColumnWidth(i18n.s().memory_center_title, i18n.s().sl_memory_detail));
    desired = @max(desired, sessionTwoColumnWidth(i18n.s().settings_title, i18n.s().sl_settings_detail));
    return desired;
}

/// Total rows in the currently active session-launcher mode.
fn sessionActiveRowCount() usize {
    return if (pair_ui.form().visible)
        pair_ui.form().rowCount()
    else if (recipe_ui.form().visible)
        recipe_form_state.ROW_COUNT
    else if (feishuForm().visible)
        FEISHU_ROW_COUNT
    else if (quickAiForm().visible)
        quick_ai_config.ROW_COUNT
    else if (assistantProfiles().form_visible)
        AI_FIELD_COUNT + 3
    else if (g_ai_list_visible)
        aiListRowCount()
    else if (g_ai_history_source_visible)
        aiHistorySourceRowCount()
    else if (sshState().form_visible)
        SSH_FIELD_COUNT + 3
    else if (sshState().list_visible)
        sshListRowCount()
    else
        platform_pty_command.sessionLauncherRowCount();
}

/// Selected/focused row of the currently active session-launcher mode.
fn sessionActiveSelection() usize {
    return if (pair_ui.form().visible)
        pair_ui.form().focus
    else if (recipe_ui.form().visible)
        recipe_ui.form().focus
    else if (feishuForm().visible)
        feishuConfig().focus
    else if (quickAiForm().visible)
        quickAi().focus
    else if (assistantProfiles().form_visible)
        assistantProfiles().focus
    else if (g_ai_list_visible)
        assistantProfiles().list_selected
    else if (g_ai_history_source_visible)
        launcherState().ai_history_source_selected
    else if (sshState().form_visible)
        sshState().focus
    else if (sshState().list_visible)
        sshState().list_selected
    else
        launcherState().selected;
}

/// Mutable pointer to the active mode's selection (for the mouse wheel).
fn sessionActiveSelectionPtr() *usize {
    return if (pair_ui.form().visible)
        &pair_ui.form().focus
    else if (recipe_ui.form().visible)
        &recipe_ui.form().focus
    else if (feishuForm().visible)
        &feishuConfig().focus
    else if (quickAiForm().visible)
        &quickAi().focus
    else if (assistantProfiles().form_visible)
        &assistantProfiles().focus
    else if (g_ai_list_visible)
        &assistantProfiles().list_selected
    else if (g_ai_history_source_visible)
        &launcherState().ai_history_source_selected
    else if (sshState().form_visible)
        &sshState().focus
    else if (sshState().list_visible)
        &sshState().list_selected
    else
        &launcherState().selected;
}

/// Rows that fit within the box for the given window height. Mirrors
/// commandPaletteRowCapacity().
fn sessionRowCapacity(content_height: f32, base_h: f32, row_h: f32, row_count: usize) usize {
    if (row_count == 0) return 0;
    const usable_h = @max(row_h, content_height - 32.0 - base_h);
    if (usable_h <= row_h) return 1;
    const fit: usize = @intFromFloat(@max(1.0, @floor(usable_h / row_h)));
    const capped = @min(row_count, fit);
    return if (sshState().list_visible) @min(capped, SSH_LIST_MAX_VISIBLE_ROWS) else capped;
}

/// First row to render so the selected row stays visible. Mirrors
/// commandPaletteFirstVisibleIndex().
fn sessionFirstVisibleRow(selection: usize, visible_rows: usize, row_count: usize) usize {
    if (visible_rows == 0 or row_count <= visible_rows) return 0;
    const sel = @min(selection, row_count - 1);
    if (sel < visible_rows) return 0;
    return @min(sel - visible_rows + 1, row_count - visible_rows);
}

fn sessionLayout(window_width: f32, window_height: f32, top_offset: f32) SessionLayout {
    const content_height = @max(1, window_height - top_offset);
    const min_box_w: f32 = if (sshState().form_visible or sshState().list_visible or assistantProfiles().form_visible or g_ai_list_visible) 460 else 360;
    const box_w = ui_patterns.modalWidth(window_width, min_box_w, sessionDesiredBoxWidth(), 760, 24);
    const row_h = overlayRowHeight(38);
    // The pair forms explain themselves in two lines (what "write" allows).
    const header_lines: f32 = if (pair_ui.form().visible) 3 else 2;
    const header_h = @round(18 + overlayLineHeight() * header_lines + 12);
    const filter_h = if (sshState().list_visible) overlayControlHeight(42) else 0;
    const filter_gap: f32 = if (sshState().list_visible) 12 else 0;
    const bottom_pad = @round(@max(20.0, overlayTextHeight() * 0.55));
    const row_count = sessionActiveRowCount();
    const visible_rows = sessionRowCapacity(content_height, header_h + filter_h + filter_gap + bottom_pad, row_h, row_count);
    const scroll = sessionFirstVisibleRow(sessionActiveSelection(), visible_rows, row_count);
    const box_h = @round(clampOverlayBoxHeight(header_h + filter_h + filter_gap + row_h * @as(f32, @floatFromInt(visible_rows)) + bottom_pad, content_height));
    const box_x = @round(@max(16, (window_width - box_w) / 2));
    const box_top_px = @round(top_offset + @max(16, (content_height - box_h) / 2));
    return .{
        .box_x = box_x,
        .box_top_px = box_top_px,
        .box_w = box_w,
        .box_h = box_h,
        .header_h = header_h,
        .filter_h = filter_h,
        .first_row_top_px = box_top_px + header_h + filter_h + filter_gap,
        .row_h = row_h,
        .row_count = row_count,
        .visible_rows = visible_rows,
        .scroll = scroll,
    };
}

fn sessionHitTest(xpos: f64, ypos: f64, window_width: f32, window_height: f32, top_offset: f32) ?SessionAction {
    const layout = sessionLayout(window_width, window_height, top_offset);
    const x: f32 = @floatCast(xpos);
    const y: f32 = @floatCast(ypos);
    if (x < layout.box_x or x > layout.box_x + layout.box_w) return null;
    if (y < layout.first_row_top_px) return null;
    const visible_index: usize = @intFromFloat(@floor((y - layout.first_row_top_px) / layout.row_h));
    if (visible_index >= layout.visible_rows) return null;
    const row = visible_index + layout.scroll;

    if (pair_ui.form().visible) {
        return if (pair_ui.form().click(row)) .pair_row else null;
    }

    if (recipe_ui.form().visible) {
        if (row >= recipe_form_state.ROW_COUNT) return null;
        recipe_ui.form().focus = row;
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        if (row == recipe_form_state.ROW_SAVE) return .recipe_save;
        return null;
    }

    if (feishuForm().visible) {
        if (row >= FEISHU_ROW_COUNT) return null;
        feishuConfig().focus = row;
        if (row == feishu_config.SAVE_ROW) return .feishu_save;
        if (row == feishu_config.SCAN_ROW) return .feishu_scan;
        feishuConfig().toggleFocusedBool(); // toggle rows flip on click; field rows no-op
        return null;
    }

    if (quickAiForm().visible) {
        if (row >= quick_ai_config.ROW_COUNT) return null;
        quickAi().focus = row;
        AppWindow.applyUiEffect(.{ .needs_rebuild = true });
        return null;
    }

    if (g_ai_history_source_visible) {
        if (row >= aiHistorySourceRowCount()) return null;
        launcherState().ai_history_source_selected = row;
        return switch (aiHistorySourceChoiceForRow(row) orelse return .cancel) {
            .local => .ai_history_local,
            .wsl => .ai_history_wsl,
            .ssh => .ai_history_ssh,
        };
    }

    if (sshState().list_visible) {
        if (row >= sshListRowCount()) return null;
        sshState().list_selected = row;
        if (row < sshVisibleProfileCount()) return .connect_selected;
        if (sshState().list_mode != .manage) return .connect_selected;
        return switch (sshManageActionForRow(row, sshVisibleProfileCount())) {
            .profile => .connect_selected,
            .load_openssh_config => .load_openssh_config,
            .new_ssh => .new_ssh,
            .edit_ssh => .edit_selected,
            .delete_ssh => .delete_selected,
            else => .cancel,
        };
    }

    if (g_ai_list_visible) {
        if (row >= aiListRowCount()) return null;
        assistantProfiles().list_selected = row;
        if (row < assistantProfiles().profile_count) return .connect_ai_selected;
        if (assistantProfiles().list_mode != .manage) return .connect_ai_selected;
        return switch (row - assistantProfiles().profile_count) {
            0 => .new_ai,
            1 => .edit_ai_selected,
            2 => .delete_ai_selected,
            else => .cancel,
        };
    }

    if (!sshState().form_visible and !assistantProfiles().form_visible) {
        const action = sessionLauncherActionForRow(row) orelse return null;
        launcherState().selected = row;
        return action;
    }

    if (assistantProfiles().form_visible) {
        if (row < AI_FIELD_COUNT) {
            assistantProfiles().focus = row;
            _ = cycleFocusedAiFormChoice(true); // ←/→ choice rows advance on click
            return null;
        }
        assistantProfiles().focus = row;
        return switch (row) {
            AI_FIELD_COUNT => .connect_ai,
            AI_FIELD_COUNT + 1 => .save_ai,
            AI_FIELD_COUNT + 2 => .cancel,
            else => null,
        };
    }

    if (row < SSH_FIELD_COUNT) {
        sshState().focus = row;
        _ = cycleFocusedSshFormChoice(true); // ←/→ choice rows advance on click
        return null;
    }
    sshState().focus = row;
    return switch (row) {
        SSH_FIELD_COUNT => .connect,
        SSH_FIELD_COUNT + 1 => .save,
        SSH_FIELD_COUNT + 2 => .cancel,
        else => null,
    };
}

fn renderSessionRow(layout: SessionLayout, window_height: f32, row: usize, left: []const u8, right: []const u8, selected: bool) void {
    // Skip rows scrolled out of view above or below the visible window.
    if (row < layout.scroll) return;
    const visible_index = row - layout.scroll;
    if (visible_index >= layout.visible_rows) return;
    const row_top = @round(layout.first_row_top_px + @as(f32, @floatFromInt(visible_index)) * layout.row_h);
    const row_y = @round(window_height - row_top - layout.row_h);
    const x = layout.box_x + 18;
    const w = layout.box_w - 36;
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const row_color = if (selected) mixColor(bg, accent, 0.34) else mixColor(bg, fg, 0.055);
    ui_pipeline.fillQuadAlpha(x, row_y + 3, w, layout.row_h - 6, row_color, if (selected) 0.82 else 0.78);
    if (selected) ui_pipeline.fillQuadAlpha(x, row_y + 3, 3, layout.row_h - 6, accent, 0.86);
    const text_y = rowTextY(row_y, layout.row_h);
    const left_color = if (selected) mixColor(fg, accent, 0.12) else mixColor(bg, fg, 0.88);
    const left_x = x + 12;
    const right_edge = layout.box_x + layout.box_w - 34;
    if (right.len > 0) {
        const right_w = measureTitlebarText(right);
        const right_color = if (selected) mixColor(fg, accent, 0.08) else mixColor(bg, fg, 0.56);
        const columns = ui_patterns.textColumns(right_edge - left_x, measureTitlebarText(left) + 1, right_w + 1, 18);
        const right_draw_w = columns.right_w;
        const right_x = @round(right_edge - right_draw_w);
        renderTitlebarTextStrongLimited(left, left_x, text_y, left_color, right_x - left_x - 18);
        renderTitlebarTextStrongLimited(right, right_x, text_y, right_color, right_draw_w);
    } else {
        renderTitlebarTextStrongLimited(left, left_x, text_y, left_color, w - 24);
    }
}

fn renderSessionField(layout: SessionLayout, window_height: f32, row: usize, label: []const u8, value: []const u8, masked: bool) void {
    renderSessionFieldValue(layout, window_height, row, label, value, masked, sshState().focus == row);
}

fn renderAiSessionField(layout: SessionLayout, window_height: f32, row: usize, label: []const u8, value: []const u8, masked: bool) void {
    renderSessionFieldValue(layout, window_height, row, label, value, masked, assistantProfiles().focus == row);
}

fn renderSessionFieldValue(layout: SessionLayout, window_height: f32, row: usize, label: []const u8, value: []const u8, masked: bool, selected: bool) void {
    var display_buf: [AI_FIELD_MAX]u8 = undefined;
    const display = if (masked) blk: {
        const len = @min(value.len, display_buf.len);
        @memset(display_buf[0..len], '*');
        break :blk display_buf[0..len];
    } else value;
    renderSessionRow(layout, window_height, row, label, display, selected);
}

fn renderSshProfileRow(layout: SessionLayout, window_height: f32, row: usize, profile: *const SshProfile, selected: bool) void {
    var target_buf: [SSH_FIELD_MAX * 2]u8 = undefined;
    const target = sshProfileTarget(profile, target_buf[0..]);
    renderSessionRow(layout, window_height, row, profileField(profile, .name), target, selected);
}

fn renderSshListProfileRow(layout: SessionLayout, window_height: f32, row: usize, profile_idx: usize, profile: *const SshProfile, selected: bool) void {
    if (sshState().list_mode != .delete_select) {
        renderSshProfileRow(layout, window_height, row, profile, selected);
        return;
    }

    var target_buf: [SSH_FIELD_MAX * 2]u8 = undefined;
    const target = sshProfileTarget(profile, target_buf[0..]);
    var label_buf: [SSH_FIELD_MAX + 4]u8 = undefined;
    const mark = if (profile_idx < sshState().delete_selected.len and sshState().delete_selected[profile_idx]) "[x]" else "[ ]";
    const label = std.mem.print(label_buf[0..], "{s} {s}", .{ mark, profileField(profile, .name) }) catch profileField(profile, .name);
    renderSessionRow(layout, window_height, row, label, target, selected);
}

fn sshProfileTarget(profile: *const SshProfile, target_buf: []u8) []const u8 {
    const host = profileField(profile, .ip);
    const user = profileField(profile, .user);
    const port = profileField(profile, .port);
    return if (port.len > 0)
        std.mem.print(target_buf, "{s}@{s}:{s}", .{ user, host, port }) catch host
    else
        std.mem.print(target_buf, "{s}@{s}", .{ user, host }) catch host;
}

fn renderAiProfileRow(layout: SessionLayout, window_height: f32, row: usize, profile: *const AiProfile, selected: bool) void {
    const name = aiProfileField(profile, .name);
    const mode = aiProfileModeLabel(profile);
    var detail_buf: [48]u8 = undefined;
    const detail = if (row == defaultAiProfileIndex())
        (std.mem.print(detail_buf[0..], "{s}{s}", .{ mode, i18n.s().sl_default_suffix }) catch mode)
    else
        mode;
    renderSessionRow(layout, window_height, row, name, detail, selected);
}

fn aiModeText(value: []const u8) []const u8 {
    if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "enabled")) return i18n.s().sl_ai_agent_field;
    return i18n.s().sl_mode_chat;
}

fn aiProfileModeLabel(profile: *const AiProfile) []const u8 {
    return aiModeText(aiProfileField(profile, .agent));
}

fn defaultAiModeLabel() []const u8 {
    loadAiProfiles();
    if (assistantProfiles().profile_count > 0) return aiProfileModeLabel(&assistantProfiles().profiles[defaultAiProfileIndex()]);
    return aiModeText(AppWindow.ai_chat.DEFAULT_AGENT);
}

fn quickAiStatusText() []const u8 {
    return switch (quickAi().status) {
        .idle => i18n.s().quick_ai_status_idle,
        .verifying => i18n.s().quick_ai_status_verifying,
        .empty => i18n.s().quick_ai_status_empty,
        .invalid => i18n.s().quick_ai_status_invalid,
        .network => i18n.s().quick_ai_status_network,
        .store_full => i18n.s().quick_ai_status_full,
        .ok => i18n.s().toast_quick_ai_done,
    };
}

// Draws the recipe naming form inside the session-launcher box: one plain-text
// name row plus a Save row (modeled on renderQuickAiConfigForm).
fn renderRecipeForm(layout: SessionLayout, window_height: f32) void {
    const st = recipe_ui.form();
    renderSessionRow(layout, window_height, recipe_form_state.ROW_NAME, i18n.s().recipe_name_label, st.name(), st.focus == recipe_form_state.ROW_NAME);
    renderSessionRow(layout, window_height, recipe_form_state.ROW_SAVE, i18n.s().recipe_save_row, "", st.focus == recipe_form_state.ROW_SAVE);
}

// Draws the quick-configure AI form inside the session-launcher box.
// The API key row is masked: rendered as U+2022 (•) repeated once per codepoint
// (continuation bytes are skipped, so the dot count matches the codepoint count,
// not the byte count; ASCII keys happen to match either way).
fn renderQuickAiConfigForm(layout: SessionLayout, window_height: f32) void {
    const st = quickAi();

    // Row 0: register link
    renderSessionRow(layout, window_height, quick_ai_config.ROW_OPEN_REGISTER, i18n.s().quick_ai_register_row, "", st.focus == quick_ai_config.ROW_OPEN_REGISTER);

    // Row 1: tutorial link
    renderSessionRow(layout, window_height, quick_ai_config.ROW_OPEN_TUTORIAL, i18n.s().quick_ai_tutorial_row, "", st.focus == quick_ai_config.ROW_OPEN_TUTORIAL);

    // Row 2: API key (masked — never draw the raw key)
    const key_bytes = st.key();
    var dot_buf: [quick_ai_config.KEY_FIELD_MAX * 3]u8 = undefined; // • is 3 UTF-8 bytes
    const key_display: []const u8 = if (key_bytes.len > 0) blk: {
        var out: usize = 0;
        for (key_bytes) |b| {
            if ((b & 0xC0) == 0x80) continue; // skip UTF-8 continuation bytes — one • per codepoint
            @memcpy(dot_buf[out..][0..3], "\u{2022}");
            out += 3;
        }
        break :blk dot_buf[0..out];
    } else "";
    renderSessionRow(layout, window_height, quick_ai_config.ROW_KEY, "API Key:", key_display, st.focus == quick_ai_config.ROW_KEY);

    // Row 3: Verify & Save
    renderSessionRow(layout, window_height, quick_ai_config.ROW_VERIFY, i18n.s().quick_ai_verify_row, quickAiStatusText(), st.focus == quick_ai_config.ROW_VERIFY);
}

// Draws the 2-field feishu credential form inside the session-launcher box. The
// app_secret row is masked: rendered as U+2022 (•) repeated once per *codepoint* (never the
// plaintext), or the "leave blank to keep" hint when empty and a secret already exists.
fn renderFeishuConfigForm(layout: SessionLayout, window_height: f32) void {
    const st = feishuConfig();

    // Row 0: enabled toggle (shows current on/off so the user knows the state before flipping)
    renderSessionRow(layout, window_height, feishu_config.ENABLED_ROW, i18n.s().feishu_form_enabled, boolText(st.enabled), st.focus == feishu_config.ENABLED_ROW);

    // Row 1: international (Lark) toggle — picks open.larksuite.com over open.feishu.cn
    renderSessionRow(layout, window_height, feishu_config.INTERNATIONAL_ROW, i18n.s().feishu_form_international, boolText(st.international), st.focus == feishu_config.INTERNATIONAL_ROW);

    // Row 2: 扫码创建应用(动作行,右侧给一句提示)
    renderSessionRow(layout, window_height, feishu_config.SCAN_ROW, i18n.s().feishu_form_scan, i18n.s().feishu_form_scan_hint, st.focus == feishu_config.SCAN_ROW);

    // Row 3: app_id (plain text)
    renderSessionFieldValue(layout, window_height, feishu_config.APP_ID_ROW, i18n.s().feishu_form_app_id, st.value(.app_id), false, st.focus == feishu_config.APP_ID_ROW);

    // Row 4: app_secret (masked)
    const secret = st.value(.app_secret);
    var dot_buf: [feishu_config.FEISHU_FIELD_MAX * 3]u8 = undefined; // • is 3 UTF-8 bytes; mask by codepoint count
    const secret_display: []const u8 = if (secret.len > 0) blk: {
        var out: usize = 0;
        for (secret) |b| {
            if ((b & 0xC0) == 0x80) continue; // skip UTF-8 continuation bytes — one • per codepoint
            @memcpy(dot_buf[out..][0..3], "\u{2022}");
            out += 3;
        }
        break :blk dot_buf[0..out];
    } else if (feishuForm().secret_already_set)
        i18n.s().feishu_form_secret_set_hint
    else
        "";
    renderSessionRow(layout, window_height, feishu_config.APP_SECRET_ROW, i18n.s().feishu_form_app_secret, secret_display, st.focus == feishu_config.APP_SECRET_ROW);

    // Row 5: Save
    renderSessionRow(layout, window_height, feishu_config.SAVE_ROW, i18n.s().feishu_form_save, i18n.s().toast_feishu_restart, st.focus == feishu_config.SAVE_ROW);
}

pub fn renderSessionLauncher(window_width: f32, window_height: f32, top_offset: f32) void {
    const fade = autoFade(.session_launcher, sessionLauncherVisible()) orelse return;
    titlebar.clearTextHint();
    ui_pipeline.g_ui_fade = fade;
    defer ui_pipeline.g_ui_fade = 1.0;

    const layout = sessionLayout(window_width, window_height, top_offset);
    const box_y = @round(window_height - layout.box_top_px - layout.box_h);

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const panel_color = mixColor(bg, fg, 0.035);
    const border_color = mixColor(bg, accent, 0.24);
    const field_color = mixColor(bg, fg, 0.075);
    const field_border = mixColor(bg, fg, 0.19);
    const title_color = mixColor(fg, accent, 0.14);
    const muted_color = mixColor(bg, fg, 0.58);
    const dim_color = mixColor(bg, fg, 0.44);

    ui_pipeline.fillQuadAlpha(0, 0, window_width, window_height, .{ 0.0, 0.0, 0.0 }, 0.18);
    renderRoundedQuadAlpha(layout.box_x - 1, box_y - 1, layout.box_w + 2, layout.box_h + 2, 11, border_color, 0.24);
    renderRoundedQuadAlpha(layout.box_x, box_y, layout.box_w, layout.box_h, 10, panel_color, 0.96);

    // Scrollbar indicator when more rows exist than fit (short windows or long
    // lists). The list scrolls via keyboard/click selection-follow and the wheel.
    if (layout.row_count > layout.visible_rows and layout.visible_rows > 0) {
        const total_f: f32 = @floatFromInt(layout.row_count);
        const vis_f: f32 = @floatFromInt(layout.visible_rows);
        const track_h = layout.row_h * vis_f;
        const track_top_px = layout.first_row_top_px;
        const sb_w: f32 = 3;
        const sb_x = layout.box_x + layout.box_w - sb_w - 7;
        const track_gl_y = @round(window_height - track_top_px - track_h);
        ui_pipeline.fillQuadAlpha(sb_x, track_gl_y, sb_w, track_h, mixColor(bg, fg, 0.25), 0.30);

        const thumb_h = @max(24.0, @round(track_h * vis_f / total_f));
        const max_scroll_f: f32 = @floatFromInt(layout.row_count - layout.visible_rows);
        const scroll_f: f32 = @floatFromInt(layout.scroll);
        const thumb_offset = if (max_scroll_f > 0) @round((track_h - thumb_h) * (scroll_f / max_scroll_f)) else 0;
        const thumb_gl_y = @round(window_height - (track_top_px + thumb_offset) - thumb_h);
        ui_pipeline.fillQuadAlpha(sb_x, thumb_gl_y, sb_w, thumb_h, accent, 0.55);
    }

    const title = sessionLauncherTitle();
    const hint = sessionLauncherHint();
    const title_y = textYFromTop(window_height, layout.box_top_px + 18);
    const hint_y = textYFromTop(window_height, layout.box_top_px + 18 + overlayLineHeight());
    renderTitlebarTextStrongLimited(title, layout.box_x + 24, title_y, title_color, layout.box_w - 48);
    renderTitlebarTextStrongLimited(hint, layout.box_x + 24, hint_y, muted_color, layout.box_w - 48);
    if (pair_ui.form().visible) {
        const more_y = textYFromTop(window_height, layout.box_top_px + 18 + overlayLineHeight() * 2);
        renderTitlebarTextStrongLimited(pair_ui.hintMore(), layout.box_x + 24, more_y, muted_color, layout.box_w - 48);
    }

    if (sshState().list_visible and layout.filter_h > 0) {
        const filter_x = @round(layout.box_x + 18);
        const filter_box_y = @round(window_height - (layout.box_top_px + layout.header_h + layout.filter_h));
        const filter_w = layout.box_w - 36;
        renderRoundedQuadAlpha(filter_x - 1, filter_box_y - 1, filter_w + 2, layout.filter_h + 2, 6, field_border, 0.42);
        renderRoundedQuadAlpha(filter_x, filter_box_y, filter_w, layout.filter_h, 5, field_color, 0.92);

        const filter = sshListFilter();
        const text = if (filter.len > 0) filter else i18n.s().sl_search_ssh_servers;
        const color = if (filter.len > 0) fg else dim_color;
        renderTitlebarTextLimited(text, filter_x + 12, rowTextY(filter_box_y, layout.filter_h), color, filter_w - 24);
    }

    if (pair_ui.form().visible) return renderPairForm(layout, window_height);

    if (recipe_ui.form().visible) {
        renderRecipeForm(layout, window_height);
        return;
    }

    if (feishuForm().visible) {
        renderFeishuConfigForm(layout, window_height);
        return;
    }

    if (quickAiForm().visible) {
        renderQuickAiConfigForm(layout, window_height);
        return;
    }

    if (!sshState().form_visible and !assistantProfiles().form_visible) {
        if (g_ai_history_source_visible) {
            var row: usize = 0;
            renderSessionRow(layout, window_height, row, "Local", "This computer", launcherState().ai_history_source_selected == row);
            row += 1;
            if (platform_pty_command.sessionLauncherWslRow() != null) {
                renderSessionRow(layout, window_height, row, "WSL", "Default distro", launcherState().ai_history_source_selected == row);
                row += 1;
            }
            renderSessionRow(layout, window_height, row, "SSH Profile...", "Choose server", launcherState().ai_history_source_selected == row);
            row += 1;
            renderSessionRow(layout, window_height, row, sessionLauncherCancelLabel(), "Esc", launcherState().ai_history_source_selected == row);
            return;
        }
        if (g_ai_list_visible) {
            var row: usize = 0;
            while (row < assistantProfiles().profile_count) : (row += 1) {
                renderAiProfileRow(layout, window_height, row, &assistantProfiles().profiles[row], assistantProfiles().list_selected == row);
            }
            switch (assistantProfiles().list_mode) {
                .manage => {
                    renderSessionRow(layout, window_height, row, i18n.s().sl_new_llm_provider, i18n.s().sl_v_add, assistantProfiles().list_selected == row);
                    row += 1;
                    renderSessionRow(layout, window_height, row, i18n.s().sl_edit_llm_provider, if (assistantProfiles().profile_count > 0) i18n.s().sl_v_choose else i18n.s().sl_v_no_profile, assistantProfiles().list_selected == row);
                    row += 1;
                    renderSessionRow(layout, window_height, row, i18n.s().sl_delete_llm_provider, if (assistantProfiles().profile_count > 0) i18n.s().sl_v_choose else i18n.s().sl_v_no_profile, assistantProfiles().list_selected == row);
                    row += 1;
                    renderSessionRow(layout, window_height, row, sessionLauncherCancelLabel(), "Esc", assistantProfiles().list_selected == row);
                },
                .edit_select, .delete_select, .switch_model => {
                    renderSessionRow(layout, window_height, row, i18n.s().sl_back, i18n.s().sl_v_manage, assistantProfiles().list_selected == row);
                },
            }
            return;
        }
        if (sshState().list_visible) {
            var row: usize = 0;
            var profile_idx: usize = 0;
            while (profile_idx < sshState().profile_count) : (profile_idx += 1) {
                const profile = &sshState().profiles[profile_idx];
                if (!sshProfileMatchesFilter(profile)) continue;
                renderSshListProfileRow(layout, window_height, row, profile_idx, profile, sshState().list_selected == row);
                row += 1;
            }
            switch (sshState().list_mode) {
                .manage => {
                    renderSessionRow(layout, window_height, row, "Load OpenSSH config", "~/.ssh/config", sshState().list_selected == row);
                    row += 1;
                    renderSessionRow(layout, window_height, row, i18n.s().sl_new_ssh_server, i18n.s().sl_v_add, sshState().list_selected == row);
                    row += 1;
                    renderSessionRow(layout, window_height, row, i18n.s().sl_edit_ssh_server, if (sshState().profile_count > 0) i18n.s().sl_v_choose else i18n.s().sl_v_no_server, sshState().list_selected == row);
                    row += 1;
                    renderSessionRow(layout, window_height, row, i18n.s().sl_delete_ssh_server, if (sshState().profile_count > 0) i18n.s().sl_v_choose else i18n.s().sl_v_no_server, sshState().list_selected == row);
                    row += 1;
                    renderSessionRow(layout, window_height, row, sessionLauncherCancelLabel(), "Esc", sshState().list_selected == row);
                },
                .edit_select, .delete_select => {
                    if (sshState().list_mode == .delete_select) {
                        var count_buf: [32]u8 = undefined;
                        const selected_count = sshDeleteSelectionCount();
                        const detail = if (selected_count == 0)
                            i18n.s().sl_v_no_server
                        else
                            std.mem.print(count_buf[0..], "{d} selected", .{selected_count}) catch i18n.s().sl_v_choose;
                        renderSessionRow(layout, window_height, row, i18n.s().sl_delete_selected_ssh_servers, detail, sshState().list_selected == row);
                        row += 1;
                    }
                    renderSessionRow(layout, window_height, row, i18n.s().sl_back, i18n.s().sl_v_manage, sshState().list_selected == row);
                },
                .ai_history_select => {
                    renderSessionRow(layout, window_height, row, i18n.s().sl_back, i18n.s().sl_sessions, sshState().list_selected == row);
                },
                .tmux_connect => {
                    renderSessionRow(layout, window_height, row, i18n.s().sl_back, "tmux", sshState().list_selected == row);
                },
            }
            return;
        }
        var row: usize = 0;
        renderSessionRow(layout, window_height, row, AppWindow.configuredLocalShellSessionTitle(), AppWindow.configuredLocalShellSessionDetail(), launcherState().selected == row);
        row += 1;
        renderSessionRow(layout, window_height, row, "SSH", i18n.s().sl_v_connect_server, launcherState().selected == row);
        row += 1;
        renderSessionRow(layout, window_height, platform_pty_command.sessionLauncherTmuxRow(), "tmux", "Alive session", launcherState().selected == platform_pty_command.sessionLauncherTmuxRow());
        row += 1;
        if (platform_pty_command.sessionLauncherWslRow()) |wsl_row| {
            row = wsl_row;
            renderSessionRow(layout, window_height, row, "WSL", platform_pty_command.wslLauncherDetail(), launcherState().selected == row);
            row += 1;
        }
        renderSessionRow(layout, window_height, platform_pty_command.sessionLauncherAiAgentRow(), i18n.s().sl_ai_agent, defaultAiModeLabel(), launcherState().selected == platform_pty_command.sessionLauncherAiAgentRow());
        renderSessionRow(layout, window_height, platform_pty_command.sessionLauncherAiHistoryRow(), i18n.s().sl_sessions, i18n.s().sl_sessions_detail, launcherState().selected == platform_pty_command.sessionLauncherAiHistoryRow());
        renderSessionRow(layout, window_height, platform_pty_command.sessionLauncherPortForwardRow(), i18n.s().pf_title, i18n.s().pf_detail, launcherState().selected == platform_pty_command.sessionLauncherPortForwardRow());
        renderSessionRow(layout, window_height, platform_pty_command.sessionLauncherMemoryCenterRow(), i18n.s().memory_center_title, i18n.s().sl_memory_detail, launcherState().selected == platform_pty_command.sessionLauncherMemoryCenterRow());
        renderSessionRow(layout, window_height, platform_pty_command.sessionLauncherSettingsRow(), i18n.s().settings_title, i18n.s().sl_settings_detail, launcherState().selected == platform_pty_command.sessionLauncherSettingsRow());
        return;
    }

    if (assistantProfiles().form_visible) {
        const subscription = AppWindow.ai_chat.ApiProtocol.parse(aiField(.protocol)).isSubscription();
        const api_key_val = if (subscription and aiField(.api_key).len == 0) i18n.s().sl_ai_oauth_api_key else aiField(.api_key);
        renderAiSessionField(layout, window_height, @backingInt(AiField.name), i18n.s().sl_ai_profile_name, aiField(.name), false);
        renderAiSessionField(layout, window_height, @backingInt(AiField.base_url), i18n.s().sl_ai_base_url, aiField(.base_url), false);
        renderAiSessionField(layout, window_height, @backingInt(AiField.api_key), i18n.s().sl_ai_api_key, api_key_val, api_key_val.ptr == aiField(.api_key).ptr and aiField(.api_key).len > 0);
        renderAiSessionField(layout, window_height, @backingInt(AiField.model), i18n.s().sl_ai_model, aiField(.model), false);
        renderAiSessionField(layout, window_height, @backingInt(AiField.system_prompt), i18n.s().sl_ai_system, aiField(.system_prompt), false);
        renderAiSessionField(layout, window_height, @backingInt(AiField.thinking), i18n.s().sl_ai_thinking, aiField(.thinking), false);
        renderAiSessionField(layout, window_height, @backingInt(AiField.reasoning_effort), i18n.s().sl_ai_effort, aiField(.reasoning_effort), false);
        renderAiSessionField(layout, window_height, @backingInt(AiField.stream), i18n.s().sl_ai_stream, aiField(.stream), false);
        renderAiSessionField(layout, window_height, @backingInt(AiField.agent), i18n.s().sl_ai_agent_field, aiField(.agent), false);
        renderAiSessionField(layout, window_height, @backingInt(AiField.protocol), i18n.s().sl_ai_protocol, aiProtocolDisplay(), false);
        renderAiSessionField(layout, window_height, @backingInt(AiField.max_tokens), i18n.s().sl_ai_max_tokens, aiField(.max_tokens), false);
        renderAiSessionField(layout, window_height, @backingInt(AiField.vision), i18n.s().sl_ai_vision, aiVisionDisplay(), false);
        renderAiSessionField(layout, window_height, @backingInt(AiField.command), i18n.s().sl_ai_command, signInRowDisplay(), false);
        renderSessionRow(layout, window_height, AI_FIELD_COUNT, i18n.s().sl_save_open, i18n.s().sl_v_agent, assistantProfiles().focus == AI_FIELD_COUNT);
        renderSessionRow(layout, window_height, AI_FIELD_COUNT + 1, i18n.s().sl_save, i18n.s().sl_v_profile, assistantProfiles().focus == AI_FIELD_COUNT + 1);
        renderSessionRow(layout, window_height, AI_FIELD_COUNT + 2, sessionLauncherCancelLabel(), "Esc", assistantProfiles().focus == AI_FIELD_COUNT + 2);
        return;
    }

    renderSessionField(layout, window_height, @backingInt(SshField.name), i18n.s().sl_ssh_server_name, sshField(.name), false);
    renderSessionField(layout, window_height, @backingInt(SshField.ip), i18n.s().sl_ssh_ip_host, sshField(.ip), false);
    renderSessionField(layout, window_height, @backingInt(SshField.user), i18n.s().sl_ssh_user, sshField(.user), false);
    renderSessionField(layout, window_height, @backingInt(SshField.password), i18n.s().sl_ssh_password, sshField(.password), true);
    renderSessionField(layout, window_height, @backingInt(SshField.port), i18n.s().sl_ssh_port, sshField(.port), false);
    renderSessionField(layout, window_height, @backingInt(SshField.proxy_jump), i18n.s().sl_ssh_jump_host, sshField(.proxy_jump), false);
    renderSessionField(layout, window_height, @backingInt(SshField.auth_method), i18n.s().sl_ssh_auth_method, sshAuthMethodDisplay(), false);
    renderSessionField(layout, window_height, @backingInt(SshField.identity_file), i18n.s().sl_ssh_identity_file, sshField(.identity_file), false);
    renderSessionField(layout, window_height, @backingInt(SshField.proxy_type), i18n.s().sl_ssh_proxy_type, sshProxyTypeDisplay(), false);
    renderSessionField(layout, window_height, @backingInt(SshField.proxy_host), i18n.s().sl_ssh_proxy_host, sshField(.proxy_host), false);
    renderSessionField(layout, window_height, @backingInt(SshField.proxy_port), i18n.s().sl_ssh_proxy_port, sshField(.proxy_port), false);
    renderSessionRow(layout, window_height, SSH_FIELD_COUNT, i18n.s().sl_save_connect, platform_pty_command.sshLauncherDetail(), sshState().focus == SSH_FIELD_COUNT);
    renderSessionRow(layout, window_height, SSH_FIELD_COUNT + 1, i18n.s().sl_save, i18n.s().sl_v_profile, sshState().focus == SSH_FIELD_COUNT + 1);
    renderSessionRow(layout, window_height, SSH_FIELD_COUNT + 2, sessionLauncherCancelLabel(), "Esc", sshState().focus == SSH_FIELD_COUNT + 2);
}

// ============================================================================
// MCP servers panel
// ============================================================================

/// Layout for the MCP servers overlay box. A standalone struct (not
/// `SessionLayout`) because `sessionLayout`'s row-count/selection helpers
/// switch on the session-launcher-only globals (ssh/ai/feishu visibility) and
/// would silently miscompute for this overlay; this mirrors its *shape*
/// (box rect, header, row grid, scroll) without wiring into that machinery.
const McpLayout = struct {
    box_x: f32,
    box_top_px: f32,
    box_w: f32,
    box_h: f32,
    header_h: f32,
    /// Height of the search-box band between header and rows (list view only;
    /// 0 in the form view). Rows start at `first_row_top_px`, already past it.
    filter_h: f32,
    first_row_top_px: f32,
    row_h: f32,
    row_count: usize,
    visible_rows: usize,
    scroll: usize,
};

fn mcpLayout(window_width: f32, window_height: f32, top_offset: f32, row_count: usize, selected: usize, with_filter: bool) McpLayout {
    const content_height = @max(1, window_height - top_offset);
    const box_w: f32 = ui_patterns.modalWidth(window_width, 420, window_width - 48, 860, 24);
    const row_h = overlayRowHeight(38);
    const header_h = @round(18 + overlayLineHeight() * 2 + 12);
    const filter_h: f32 = if (with_filter) row_h else 0;
    const bottom_pad = @round(@max(20.0, overlayTextHeight() * 0.55));
    const visible_rows = sessionRowCapacity(content_height, header_h + filter_h + bottom_pad, row_h, row_count);
    const scroll = sessionFirstVisibleRow(selected, visible_rows, row_count);
    const box_h = @round(clampOverlayBoxHeight(header_h + filter_h + row_h * @as(f32, @floatFromInt(visible_rows)) + bottom_pad, content_height));
    const box_x = @round(@max(16, (window_width - box_w) / 2));
    const box_top_px = @round(top_offset + @max(16, (content_height - box_h) / 2));
    return .{
        .box_x = box_x,
        .box_top_px = box_top_px,
        .box_w = box_w,
        .box_h = box_h,
        .header_h = header_h,
        .filter_h = filter_h,
        .first_row_top_px = box_top_px + header_h + filter_h,
        .row_h = row_h,
        .row_count = row_count,
        .visible_rows = visible_rows,
        .scroll = scroll,
    };
}

/// `renderSessionRow` keyed off `McpLayout` instead of `SessionLayout` — same
/// field names (`scroll`/`visible_rows`/`first_row_top_px`/`row_h`/`box_x`/`box_w`),
/// different struct type, so it needs its own thin copy rather than reusing
/// `renderSessionRow` directly (Zig has no structural typing for this).
fn renderMcpRow(layout: McpLayout, window_height: f32, row: usize, left: []const u8, right: []const u8, selected: bool) void {
    if (row < layout.scroll) return;
    const visible_index = row - layout.scroll;
    if (visible_index >= layout.visible_rows) return;
    const row_top = @round(layout.first_row_top_px + @as(f32, @floatFromInt(visible_index)) * layout.row_h);
    const row_y = @round(window_height - row_top - layout.row_h);
    const x = layout.box_x + 18;
    const w = layout.box_w - 36;
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const row_color = if (selected) mixColor(bg, accent, 0.34) else mixColor(bg, fg, 0.055);
    ui_pipeline.fillQuadAlpha(x, row_y + 3, w, layout.row_h - 6, row_color, if (selected) 0.82 else 0.78);
    if (selected) ui_pipeline.fillQuadAlpha(x, row_y + 3, 3, layout.row_h - 6, accent, 0.86);
    const text_y = rowTextY(row_y, layout.row_h);
    const left_color = if (selected) mixColor(fg, accent, 0.12) else mixColor(bg, fg, 0.88);
    const left_x = x + 12;
    const right_edge = layout.box_x + layout.box_w - 34;
    if (right.len > 0) {
        const right_w = measureTitlebarText(right);
        const right_color = if (selected) mixColor(fg, accent, 0.08) else mixColor(bg, fg, 0.56);
        const columns = ui_patterns.textColumns(right_edge - left_x, measureTitlebarText(left) + 1, right_w + 1, 18);
        const right_draw_w = columns.right_w;
        const right_x = @round(right_edge - right_draw_w);
        renderTitlebarTextStrongLimited(left, left_x, text_y, left_color, right_x - left_x - 18);
        renderTitlebarTextStrongLimited(right, right_x, text_y, right_color, right_draw_w);
    } else {
        renderTitlebarTextStrongLimited(left, left_x, text_y, left_color, w - 24);
    }
}

/// A single line of plain text at `row`'s vertical slot (status/hint/footer
/// lines that aren't selectable rows — no background, no highlight).
fn renderMcpLine(layout: McpLayout, window_height: f32, row: usize, text: []const u8, color: [3]f32) void {
    if (row < layout.scroll) return;
    const visible_index = row - layout.scroll;
    if (visible_index >= layout.visible_rows) return;
    const row_top = @round(layout.first_row_top_px + @as(f32, @floatFromInt(visible_index)) * layout.row_h);
    const row_y = @round(window_height - row_top - layout.row_h);
    const text_y = rowTextY(row_y, layout.row_h);
    renderTitlebarTextLimited(text, layout.box_x + 30, text_y, color, layout.box_w - 60);
}

/// Length of a NUL-padded fixed tool-name buffer (`ProbeState.tools[i]` /
/// `mcp_probe.Result.tools[i]` carry no per-tool length — only the overall
/// `tool_count` — so the name ends at the first zero byte or the buffer end).
fn mcpToolNameLen(buf: []const u8) usize {
    return std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
}

fn mcpEnabledMark(enabled: bool) []const u8 {
    return if (enabled) "\u{2713}" else "\u{2717}"; // checkmark / cross
}

const MCP_ERROR_COLOR = [3]f32{ 0.92, 0.35, 0.32 };

fn mcpFormErrorText(err: mcp_servers.FormError) []const u8 {
    return switch (err) {
        error.EmptyName => "Name is required.",
        error.EmptyCommand => "Command is required.",
        error.DuplicateName => "A server with this name already exists.",
        error.Full => "Server list is full.",
    };
}

/// The search box drawn between the header and the rows (list view only).
fn renderMcpSearchBox(layout: McpLayout, window_height: f32) void {
    if (layout.filter_h <= 0) return;
    const st = mcpState();
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const field_border = mixColor(bg, accent, 0.30);
    const field_color = mixColor(bg, fg, 0.05);
    const dim_color = mixColor(bg, fg, 0.42);
    const filter_x = @round(layout.box_x + 18);
    const filter_box_y = @round(window_height - (layout.box_top_px + layout.header_h + layout.filter_h));
    const filter_w = layout.box_w - 36;
    const inner_y = filter_box_y + 4;
    const inner_h = layout.filter_h - 8;
    renderRoundedQuadAlpha(filter_x - 1, inner_y - 1, filter_w + 2, inner_h + 2, 6, field_border, 0.42);
    renderRoundedQuadAlpha(filter_x, inner_y, filter_w, inner_h, 5, field_color, 0.92);
    const filter = st.listFilter();
    const text = if (filter.len > 0) filter else i18n.s().mcp_search;
    const color = if (filter.len > 0) fg else dim_color;
    renderTitlebarTextLimited(text, filter_x + 12, rowTextY(inner_y, inner_h), color, filter_w - 24);
}

fn renderMcpListView(window_width: f32, window_height: f32, top_offset: f32) void {
    const st = mcpState();
    const row_count = st.listRowCount(); // visible servers + 3 action rows
    const layout = mcpLayout(window_width, window_height, top_offset, row_count, st.list_selected, true);
    const box_y = @round(window_height - layout.box_top_px - layout.box_h);

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const panel_color = mixColor(bg, fg, 0.035);
    const border_color = mixColor(bg, accent, 0.24);
    const title_color = mixColor(fg, accent, 0.14);
    const muted_color = mixColor(bg, fg, 0.58);

    ui_pipeline.fillQuadAlpha(0, 0, window_width, window_height, .{ 0.0, 0.0, 0.0 }, 0.18);
    renderRoundedQuadAlpha(layout.box_x - 1, box_y - 1, layout.box_w + 2, layout.box_h + 2, 11, border_color, 0.24);
    renderRoundedQuadAlpha(layout.box_x, box_y, layout.box_w, layout.box_h, 10, panel_color, 0.96);

    const title_y = textYFromTop(window_height, layout.box_top_px + 18);
    const hint_y = textYFromTop(window_height, layout.box_top_px + 18 + overlayLineHeight());
    renderTitlebarTextStrong(i18n.s().mcp_servers_title, layout.box_x + 24, title_y, title_color);
    renderTitlebarTextStrongLimited(i18n.s().mcp_list_hint, layout.box_x + 24, hint_y, muted_color, layout.box_w - 48);

    renderMcpSearchBox(layout, window_height);

    // Visible (filtered) server rows, then the trailing action rows.
    var row: usize = 0;
    for (0..st.count) |i| {
        if (!st.serverMatchesFilter(i)) continue;
        var left_buf: [mcp_servers.FIELD_MAX + 4]u8 = undefined;
        const left = std.mem.print(&left_buf, "{s} {s}", .{ mcpEnabledMark(st.servers[i].enabled), st.serverName(i) }) catch st.serverName(i);
        const command = st.servers[i].command[0..st.servers[i].command_len];
        renderMcpRow(layout, window_height, row, left, command, st.list_selected == row);
        row += 1;
    }
    renderMcpRow(layout, window_height, row, i18n.s().mcp_new_server, i18n.s().sl_v_add, st.list_selected == row);
    row += 1;
    renderMcpRow(layout, window_height, row, i18n.s().mcp_edit_json, i18n.s().mcp_v_file, st.list_selected == row);
    row += 1;
    renderMcpRow(layout, window_height, row, i18n.s().mcp_close, "Esc", st.list_selected == row);
}

fn renderMcpFormView(window_width: f32, window_height: f32, top_offset: f32) void {
    const st = mcpState();
    const editing = st.editing_index != mcp_servers.EDIT_INDEX_NONE;

    const name_row = 0;
    const command_row = 1;
    const args_row = 2;
    const hint_row = 3;
    const status_row = 4;
    const save_row = 5;
    const test_row = 6;
    const delete_row = 7; // shown only when editing
    const cancel_row: usize = if (editing) 8 else 7;
    const row_count = cancel_row + 1;

    // Grid row that currently holds focus (drives scroll math).
    const focus_row: usize = switch (st.form_focus) {
        .name => name_row,
        .command => command_row,
        .args => args_row,
        .save => save_row,
        .test_conn => test_row,
        .delete => delete_row,
        .cancel => cancel_row,
    };
    const layout = mcpLayout(window_width, window_height, top_offset, row_count, focus_row, false);
    const box_y = @round(window_height - layout.box_top_px - layout.box_h);

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const panel_color = mixColor(bg, fg, 0.035);
    const border_color = mixColor(bg, accent, 0.24);
    const title_color = mixColor(fg, accent, 0.14);
    const muted_color = mixColor(bg, fg, 0.58);

    ui_pipeline.fillQuadAlpha(0, 0, window_width, window_height, .{ 0.0, 0.0, 0.0 }, 0.18);
    renderRoundedQuadAlpha(layout.box_x - 1, box_y - 1, layout.box_w + 2, layout.box_h + 2, 11, border_color, 0.24);
    renderRoundedQuadAlpha(layout.box_x, box_y, layout.box_w, layout.box_h, 10, panel_color, 0.96);

    const title_y = textYFromTop(window_height, layout.box_top_px + 18);
    const hint_y = textYFromTop(window_height, layout.box_top_px + 18 + overlayLineHeight());
    renderTitlebarTextStrong(if (editing) i18n.s().mcp_edit_title else i18n.s().mcp_add_title, layout.box_x + 24, title_y, title_color);
    renderTitlebarTextStrongLimited(i18n.s().mcp_form_hint, layout.box_x + 24, hint_y, muted_color, layout.box_w - 48);

    renderMcpRow(layout, window_height, name_row, "Name", st.formField(.name), st.form_focus == .name);
    renderMcpRow(layout, window_height, command_row, "Command", st.formField(.command), st.form_focus == .command);
    renderMcpRow(layout, window_height, args_row, "Args", st.formField(.args), st.form_focus == .args);
    renderMcpLine(layout, window_height, hint_row, "Args are space-separated, e.g.  -y mcp-remote https://...", muted_color);

    // Probe result (or the last form error) shares one status line.
    if (st.probe.status != .idle) {
        var status_buf: [320]u8 = undefined;
        const status_text: []const u8 = switch (st.probe.status) {
            .idle => "",
            .running => "Testing...",
            .ok => blk: {
                var w = std.Io.Writer.fixed(&status_buf);
                const writer = &w;
                writer.print("\u{2713} {d} tools: ", .{st.probe.tool_count}) catch {};
                for (0..st.probe.tool_count) |i| {
                    if (i != 0) writer.writeAll(", ") catch {};
                    const name_len = mcpToolNameLen(&st.probe.tools[i]);
                    writer.writeAll(st.probe.tools[i][0..name_len]) catch {};
                }
                break :blk w.buffered();
            },
            .failed => std.mem.print(&status_buf, "\u{2717} {s}", .{st.probe.message[0..st.probe.message_len]}) catch "\u{2717} probe failed",
        };
        const status_color = switch (st.probe.status) {
            .ok => mixColor(bg, accent, 0.7),
            .failed => MCP_ERROR_COLOR,
            else => muted_color,
        };
        if (status_text.len > 0) renderMcpLine(layout, window_height, status_row, status_text, status_color);
    } else if (st.form_error) |err| {
        renderMcpLine(layout, window_height, status_row, mcpFormErrorText(err), MCP_ERROR_COLOR);
    }

    renderMcpRow(layout, window_height, save_row, i18n.s().sl_save, "Enter", st.form_focus == .save);
    renderMcpRow(layout, window_height, test_row, i18n.s().mcp_test, i18n.s().sl_v_choose, st.form_focus == .test_conn);
    if (editing) {
        renderMcpRow(layout, window_height, delete_row, i18n.s().mcp_delete, i18n.s().sl_v_choose, st.form_focus == .delete);
    }
    renderMcpRow(layout, window_height, cancel_row, i18n.s().sl_cancel, "Esc", st.form_focus == .cancel);
}

pub fn renderMcpServers(window_width: f32, window_height: f32, top_offset: f32) void {
    const fade = autoFade(.mcp_servers, mcpServersVisible()) orelse return;
    titlebar.clearTextHint();
    ui_pipeline.g_ui_fade = fade;
    defer ui_pipeline.g_ui_fade = 1.0;
    const st = mcpState();
    switch (st.view) {
        .list => renderMcpListView(window_width, window_height, top_offset),
        .form => renderMcpFormView(window_width, window_height, top_offset),
    }
}

// ============================================================================
// Settings page
// ============================================================================

const ThemePreset = struct {
    label: []const u8,
    theme: ?[]const u8,
    detail: []const u8,
};

const SETTINGS_THEME_PRESETS = [_]ThemePreset{
    .{ .label = "WispTerm Default", .theme = null, .detail = "Warm balanced dark" },
    .{ .label = "Catppuccin Mocha", .theme = "Catppuccin Mocha", .detail = "Soft popular dark" },
    .{ .label = "TokyoNight Night", .theme = "TokyoNight Night", .detail = "Deep blue coding" },
    .{ .label = "GitHub Light", .theme = "GitHub Light Default", .detail = "Clean white" },
    .{ .label = "Xcode Light", .theme = "Xcode Light", .detail = "Bright native" },
};

const SettingsAction = settings_page.Action;
const SETTINGS_FONT_FAMILY_ROW = settings_page.SETTINGS_FONT_FAMILY_ROW;
const SETTINGS_FONT_SIZE_ROW = settings_page.SETTINGS_FONT_SIZE_ROW;
const SETTINGS_THEME_ROW = settings_page.SETTINGS_THEME_ROW;
const SETTINGS_CONTROL_ROW_START = settings_page.SETTINGS_CONTROL_ROW_START;
const SettingsLayout = settings_page_layout.Layout;

pub fn settingsPageVisible() bool {
    const active = AppWindow.activeTab() orelse return false;
    return settingsState().visible and active.kind == .settings;
}

pub fn settingsPageOpen() void {
    if (!AppWindow.openSettingsTab()) return;
    var state = commandCenterStateSnapshot();
    state.settingsPageOpen();
    commandCenterStateCommit(state);
    settingsState().open();
    if (AppWindow.g_allocator) |allocator| pair_ui.invalidateDevices(allocator); // read the pairings afresh
    assistantProfiles().list_mode = .manage;
}

fn settingsPageReloadCfg() void {
    settingsState().reloadConfig();
}

fn settingsCfg(allocator: std.mem.Allocator) *Config {
    return settingsState().cfg(allocator);
}

pub fn settingsPageClose() void {
    if (settingsPageVisible()) AppWindow.closeFocusedSplit();
    settingsState().close(AppWindow.g_allocator);
}

/// Release transient Settings resources when its tab is closed through the
/// shared tab chrome instead of the Settings-specific close action.
pub fn settingsPageDidClose() void {
    settingsState().close(AppWindow.g_allocator);
}

/// A picker is scoped to the active Settings visit. Keep the tab itself open,
/// but discard transient choices when the user switches away.
pub fn settingsPageDidDeactivate() void {
    settingsState().closePicker(AppWindow.g_allocator);
}

pub fn settingsPageHandleKey(ev: input_key.KeyEvent) AppWindow.UiEffect {
    if (!settingsPageVisible()) return .none;
    settingsSyncPaired();
    if (settingsState().handleKey(ev)) |action| executeSettingsAction(action);
    return .repaint;
}

/// The Remote category lists the paired devices (ctl/pair_ui.zig keeps the
/// list); tell the page how many there are before it lays out or navigates.
fn settingsSyncPaired() void {
    if (AppWindow.g_allocator) |allocator| settingsState().setPairedCount(pair_ui.devices(allocator).len);
}

fn removePairedDevice(allocator: std.mem.Allocator) void {
    const state = settingsState();
    const index = settings_page.pairedIndex(state.focus) orelse return;
    const removed = pair_ui.removeDevice(allocator, index);
    state.paired_confirm = null;
    // Its session, if it has one open, ends now rather than when it goes idle.
    if (removed == .controller) if (AppWindow.g_app) |app| app.agentControlPairingsChanged();
    settingsSyncPaired();
    showStatusToast(pair_ui.removedToast(removed));
}

pub fn settingsPageInsertChar(cp: u21) bool {
    if (!settingsPageVisible()) return false;
    const state = settingsState();
    if (!state.research_proxy_editing and state.focus == settings_page.SETTINGS_RESEARCH_PROXY_ADDRESS_ROW) {
        const allocator = AppWindow.g_allocator orelse return false;
        const cfg = settingsCfg(allocator);
        state.beginResearchProxyEdit(cfg.@"research-proxy");
    }
    if (state.remote_editing == null) {
        if (settings_page.RemoteField.fromRow(state.focus)) |field| {
            const allocator = AppWindow.g_allocator orelse return false;
            state.beginRemoteEdit(field, remoteFieldValue(settingsCfg(allocator), field));
        }
    }
    return state.insertRemoteChar(cp) or state.insertResearchProxyChar(cp) or state.insertProxyChar(cp) or state.insertPickerChar(cp);
}

fn remoteFieldValue(cfg: *const Config, field: settings_page.RemoteField) []const u8 {
    return switch (field) {
        .server_url => cfg.@"remote-server-url" orelse "",
        .relay_key => cfg.@"remote-relay-key" orelse "",
        .device_name => cfg.@"remote-device-name" orelse "",
        .session_key => cfg.@"remote-session-key" orelse "",
    };
}

fn saveRemoteDraft(allocator: std.mem.Allocator) void {
    const state = settingsState();
    const field = state.remote_editing orelse return;
    const draft = std.mem.trim(u8, state.remoteDraft(), " \t\r\n");
    if (!field.accepts(draft)) {
        state.remote_draft_invalid = true;
        return;
    }
    Config.setConfigValue(allocator, field.configKey(), draft) catch return;
    state.endRemoteEdit();
}

fn beginOrSaveRemoteEdit(allocator: std.mem.Allocator, cfg: *const Config, field: settings_page.RemoteField) void {
    const state = settingsState();
    if (state.remote_editing == field) {
        saveRemoteDraft(allocator);
    } else {
        state.beginRemoteEdit(field, remoteFieldValue(cfg, field));
    }
}

fn saveProxyDraft(allocator: std.mem.Allocator) void {
    const state = settingsState();
    const draft = state.proxyDraft();
    if (draft.len > 0 and platform_http.parseProxy(draft) == null) {
        state.proxy_draft_invalid = true;
        return;
    }
    Config.setConfigValue(allocator, "http-proxy", draft) catch return;
    state.endProxyEdit();
}

fn saveResearchProxyDraft(allocator: std.mem.Allocator) void {
    const state = settingsState();
    const draft = state.researchProxyDraft();
    if (draft.len > 0 and platform_http.parseProxy(draft) == null) {
        state.research_proxy_draft_invalid = true;
        return;
    }
    Config.setConfigValue(allocator, "research-proxy", draft) catch return;
    state.endResearchProxyEdit();
}

pub fn settingsPageExecuteAt(xpos: f64, ypos: f64, window_height: f32, top_offset: f32, content_x: f32, content_width: f32) bool {
    const action = settingsHitTest(xpos, ypos, window_height, top_offset, content_x, content_width) orelse return false;
    executeSettingsAction(action);
    return true;
}

fn settingsRowCapacity(content_height: f32, base_h: f32, row_h: f32) usize {
    return settings_page_layout.rowCapacity(content_height, base_h, row_h, settingsState().rowCount());
}

fn settingsFirstVisibleRow(visible_rows: usize) usize {
    const state = settingsState();
    return settings_page_layout.firstVisibleRow(state.focusIndex(), visible_rows, state.rowCount());
}

fn settingsLayout(window_height: f32, top_offset: f32, content_x: f32, content_width: f32) SettingsLayout {
    settingsSyncPaired();
    const state = settingsState();
    const picker_open = state.pickerOpen();
    const layout = settings_page_layout.compute(.{
        .window_height = window_height,
        .top_offset = top_offset,
        .content_x = content_x,
        .content_width = content_width,
        .cell_height = font.g_titlebar_cell_height,
        .focus_index = if (picker_open) state.picker.selected else state.focusIndex(),
        .row_count = if (picker_open) state.pickerCount() else state.rowCount(),
        .category_count = settings_page.categoryCount(),
        .first_row = if (picker_open) null else state.first_row,
    });
    if (!picker_open) state.first_row = layout.scroll;
    return layout;
}

fn settingsHitTest(xpos: f64, ypos: f64, window_height: f32, top_offset: f32, content_x: f32, content_width: f32) ?SettingsAction {
    const layout = settingsLayout(window_height, top_offset, content_x, content_width);
    return settingsState().hitTest(layout, @floatCast(xpos), @floatCast(ypos));
}

fn executeSettingsAction(action: SettingsAction) void {
    if (settingsState().proxy_editing and action != .commit_proxy and action != .edit_proxy) {
        if (AppWindow.g_allocator) |allocator| saveProxyDraft(allocator);
        if (settingsState().proxy_draft_invalid) settingsState().endProxyEdit();
    }
    if (settingsState().research_proxy_editing and action != .commit_research_proxy and action != .edit_research_proxy) {
        if (AppWindow.g_allocator) |allocator| saveResearchProxyDraft(allocator);
        if (settingsState().research_proxy_draft_invalid) settingsState().endResearchProxyEdit();
    }
    if (settingsState().remote_editing) |field| {
        if (action != .commit_remote_field and action != field.editAction()) {
            if (AppWindow.g_allocator) |allocator| saveRemoteDraft(allocator);
            if (settingsState().remote_draft_invalid) settingsState().endRemoteEdit();
        }
    }
    switch (action) {
        .select_general => {
            settingsState().closePicker(AppWindow.g_allocator);
            settingsState().selectCategory(.general);
        },
        .select_appearance => {
            settingsState().closePicker(AppWindow.g_allocator);
            settingsState().selectCategory(.appearance);
        },
        .select_ai => {
            settingsState().closePicker(AppWindow.g_allocator);
            settingsState().selectCategory(.ai);
        },
        .select_remote => {
            settingsState().closePicker(AppWindow.g_allocator);
            settingsState().selectCategory(.remote);
        },
        .select_system => {
            settingsState().closePicker(AppWindow.g_allocator);
            settingsState().selectCategory(.system);
        },
        else => {},
    }
    switch (action) {
        .select_general, .select_appearance, .select_ai, .select_remote, .select_system => return,
        else => {},
    }

    const allocator = AppWindow.g_allocator orelse return;
    if (action == .remove_paired_device) return removePairedDevice(allocator); // not a config key
    var cfg = Config.load(allocator) catch Config{};
    defer cfg.deinit(allocator);

    switch (action) {
        .open_font_picker => openFontFamilyPicker(allocator, cfg.@"font-family"),
        .font_size_minus => {
            const next = if (cfg.@"font-size" > 6) cfg.@"font-size" - 1 else cfg.@"font-size";
            writeConfigInt("font-size", next);
        },
        .font_size_plus => {
            const next = @min(cfg.@"font-size" + 1, 72);
            writeConfigInt("font-size", next);
        },
        .cycle_theme => cycleThemePreset(1),
        .cycle_theme_prev => cycleThemePreset(-1),
        .cycle_cursor_style => Config.setConfigValue(allocator, "cursor-style", nextCursorStyle(cfg.@"cursor-style")) catch {},
        .toggle_cursor_blink => Config.setConfigValue(allocator, "cursor-style-blink", if (cfg.@"cursor-style-blink") "false" else "true") catch {},
        .toggle_focus_follows_mouse => Config.setConfigValue(allocator, "focus-follows-mouse", if (cfg.@"focus-follows-mouse") "false" else "true") catch {},
        .open_shell_picker => {
            settingsState().closePicker(allocator);
            settingsState().openPicker(.shell, platform_pty_command.configShellChoices(), cfg.shell, false, null);
        },
        .choose_picker_value => chooseSettingsPickerValue(allocator),
        .close_picker => settingsState().closePicker(allocator),
        .cycle_default_ai_profile => cycleDefaultAiProfile(1),
        .cycle_default_ai_profile_prev => cycleDefaultAiProfile(-1),
        .toggle_weixin_direct => Config.setConfigValue(allocator, "weixin-direct-enabled", if (cfg.@"weixin-direct-enabled") "false" else "true") catch {},
        .cycle_language => Config.setConfigValue(allocator, "language", nextLanguageSetting(cfg.language)) catch {},
        .toggle_restore_tabs => Config.setConfigValue(allocator, "restore-tabs-on-startup", if (cfg.@"restore-tabs-on-startup") "false" else "true") catch {},
        .toggle_distill_suggest => Config.setConfigValue(allocator, "ai-distill-suggest", if (cfg.@"ai-distill-suggest") "false" else "true") catch {},
        .toggle_system_proxy => Config.setConfigValue(allocator, "http-use-system-proxy", if (cfg.@"http-use-system-proxy") "false" else "true") catch {},
        .edit_proxy => if (settingsState().proxy_editing) saveProxyDraft(allocator) else settingsState().beginProxyEdit(cfg.@"http-proxy"),
        .commit_proxy => saveProxyDraft(allocator),
        .toggle_research_proxy => Config.setConfigValue(allocator, "research-use-proxy", if (cfg.@"research-use-proxy") "false" else "true") catch {},
        .edit_research_proxy => if (settingsState().research_proxy_editing) saveResearchProxyDraft(allocator) else settingsState().beginResearchProxyEdit(cfg.@"research-proxy"),
        .commit_research_proxy => saveResearchProxyDraft(allocator),
        .toggle_remote_enabled => Config.setConfigValue(allocator, "remote-enabled", if (cfg.@"remote-enabled") "false" else "true") catch {},
        .edit_remote_server_url => beginOrSaveRemoteEdit(allocator, &cfg, .server_url),
        .edit_remote_relay_key => beginOrSaveRemoteEdit(allocator, &cfg, .relay_key),
        .edit_remote_device_name => beginOrSaveRemoteEdit(allocator, &cfg, .device_name),
        .edit_remote_session_key => beginOrSaveRemoteEdit(allocator, &cfg, .session_key),
        .commit_remote_field => saveRemoteDraft(allocator),
        .toggle_lan_stream => Config.setConfigValue(allocator, "lan-stream-enabled", if (cfg.@"lan-stream-enabled") "false" else "true") catch {},
        .toggle_start_menu => shell_integration.setEnabled(allocator, .start_menu, !shell_integration.isEnabled(allocator, .start_menu)) catch {},
        .toggle_startup => shell_integration.setEnabled(allocator, .startup, !shell_integration.isEnabled(allocator, .startup)) catch {},
        .open_raw_config => Config.openConfigInEditor(allocator),
        .restore_defaults => restoreDefaultsConfirmOpen(),
        .select_general, .select_appearance, .select_ai, .select_remote, .select_system, .remove_paired_device => unreachable,
    }
    settingsPageReloadCfg();

    // Apply the change to the running terminal right away instead of waiting for
    // the config-file watcher's debounce (mirrors applyEmbeddedThemeFromPalette).
    // cycle_theme already applies via cycleThemePreset; the excluded actions open
    // an editor/confirm dialog or close the page and write nothing to apply.
    switch (action) {
        .open_font_picker, .open_shell_picker, .close_picker, .cycle_theme, .cycle_theme_prev, .toggle_start_menu, .toggle_startup, .open_raw_config, .restore_defaults => {},
        .select_general, .select_appearance, .select_ai, .select_remote, .select_system => unreachable,
        else => AppWindow.reloadConfigImmediate(allocator),
    }
}

/// The bundled default family (config.zig default); listed first in the picker.
const DEFAULT_FONT_FAMILY = (Config{}).@"font-family";

fn openFontFamilyPicker(allocator: std.mem.Allocator, current: []const u8) void {
    settingsState().closePicker(allocator);
    const discovery = font.g_font_discovery orelse return;
    const listed = discovery.listFontFamilies(allocator) catch return;
    const choices = settings_picker.fontFamilyChoices(allocator, listed, DEFAULT_FONT_FAMILY) catch return;
    settingsState().openPicker(.font_family, choices, current, true, allocator);
}

fn chooseSettingsPickerValue(allocator: std.mem.Allocator) void {
    const kind = settingsState().pickerKind() orelse return;
    const value = settingsState().pickerValue() orelse return;
    switch (kind) {
        .font_family => Config.setConfigValue(allocator, "font-family", value) catch return,
        .shell => Config.setConfigValue(allocator, "shell", value) catch return,
    }
    settingsState().closePicker(allocator);
}

fn writeConfigInt(key: []const u8, value: u32) void {
    const allocator = AppWindow.g_allocator orelse return;
    var buf: [32]u8 = undefined;
    const value_text = std.mem.print(&buf, "{d}", .{value}) catch return;
    Config.setConfigValue(allocator, key, value_text) catch {};
}

const THEME_RESET_KEYS = [_][]const u8{
    "theme",
    "background",
    "foreground",
    "cursor-color",
    "cursor-text",
    "selection-background",
    "selection-foreground",
    "palette",
};

fn applyThemePreset(index: usize) void {
    const allocator = AppWindow.g_allocator orelse return;
    if (index >= SETTINGS_THEME_PRESETS.len) return;

    const preset = SETTINGS_THEME_PRESETS[index];
    if (preset.theme) |theme_name| {
        Config.removeConfigKeys(allocator, &THEME_OVERRIDE_KEYS) catch {};
        Config.setConfigValue(allocator, "theme", theme_name) catch {};
    } else {
        Config.removeConfigKeys(allocator, &THEME_RESET_KEYS) catch {};
    }
}

fn activeThemePresetIndex(cfg: *const Config) ?usize {
    for (SETTINGS_THEME_PRESETS, 0..) |preset, i| {
        if (themePresetIsActive(cfg, preset)) return i;
    }
    return null;
}

fn cycleThemePreset(delta: i32) void {
    const allocator = AppWindow.g_allocator orelse return;
    var cfg = Config.load(allocator) catch Config{};
    defer cfg.deinit(allocator);

    const count: i32 = @intCast(SETTINGS_THEME_PRESETS.len);
    const current: i32 = @intCast(activeThemePresetIndex(&cfg) orelse 0);
    const next = @mod(current + delta, count);
    applyThemePreset(@intCast(next));
    settingsPageReloadCfg();
    // Theme rows reach here directly from the focus handlers (not via
    // executeSettingsAction), so apply the new theme to the terminal immediately.
    AppWindow.reloadConfigImmediate(allocator);
}

fn themePresetIsActive(cfg: *const Config, preset: ThemePreset) bool {
    if (preset.theme) |theme_name| {
        return if (cfg.theme) |active| std.mem.eql(u8, active, theme_name) else false;
    }
    return cfg.theme == null;
}

fn currentThemePresetLabel(cfg: *const Config) []const u8 {
    if (activeThemePresetIndex(cfg)) |idx| return SETTINGS_THEME_PRESETS[idx].label;
    if (cfg.theme) |theme_name| return theme_name;
    return SETTINGS_THEME_PRESETS[0].label;
}

fn cursorStyleText(style: Config.CursorStyle) []const u8 {
    return switch (style) {
        .block => "block",
        .bar => "bar",
        .underline => "underline",
        .block_hollow => "block_hollow",
    };
}

fn nextCursorStyle(style: Config.CursorStyle) []const u8 {
    return switch (style) {
        .block => "bar",
        .bar => "underline",
        .underline => "block_hollow",
        .block_hollow => "block",
    };
}

fn boolText(value: bool) []const u8 {
    return if (value) i18n.s().settings_value_on else i18n.s().settings_value_off;
}

fn proxyAddressText(state: *const settings_page.State, configured: []const u8, buf: []u8) []const u8 {
    if (state.proxy_editing) {
        const draft = state.proxyDraft();
        if (draft.len == 0) return if (i18n.lang() == .zh_CN) "输入地址" else "type address";
        return std.mem.print(buf, "{s}|", .{draft}) catch draft;
    }
    if (std.mem.trim(u8, configured, " \t\r\n").len == 0) return i18n.s().settings_proxy_system;
    return configured;
}

fn researchProxyAddressText(state: *const settings_page.State, configured: []const u8, base_configured: []const u8, buf: []u8) []const u8 {
    if (state.research_proxy_editing) {
        const draft = state.researchProxyDraft();
        if (draft.len == 0) return "|";
        return std.mem.print(buf, "{s}|", .{draft}) catch draft;
    }
    if (std.mem.trim(u8, configured, " \t\r\n").len == 0) {
        const base = std.mem.trim(u8, base_configured, " \t\r\n");
        if (base.len == 0) return i18n.s().settings_proxy_system;
        return base;
    }
    return configured;
}

/// Remote text rows: the live draft with a caret while editing, otherwise the
/// configured value. The session key is a secret, so it is masked once saved.
fn remoteFieldText(state: *const settings_page.State, field: settings_page.RemoteField, configured: []const u8, buf: []u8) []const u8 {
    if (state.remote_editing == field) {
        const draft = state.remoteDraft();
        if (draft.len == 0) return "|";
        return std.mem.print(buf, "{s}|", .{draft}) catch draft;
    }
    const value = std.mem.trim(u8, configured, " \t\r\n");
    if (value.len == 0) return i18n.s().settings_value_none;
    if (field.secret()) return "••••••••";
    return value;
}

/// Config value string for the next language in the cycle (auto → en → zh-CN → auto).
fn nextLanguageSetting(setting: i18n.LanguageSetting) []const u8 {
    return switch (setting) {
        .auto => "en",
        .en => "zh-CN",
        .zh_CN => "auto",
    };
}

/// Display label for the Language settings row. Language names show natively;
/// only "Auto" is localized.
fn languageSettingText(setting: i18n.LanguageSetting) []const u8 {
    return switch (setting) {
        .auto => i18n.s().settings_lang_auto,
        .en => "English",
        .zh_CN => "简体中文",
    };
}

fn shellSettingText(configured: []const u8, buf: []u8) []const u8 {
    if (configured.len != 0) return configured;
    var detected_buf: [512]u8 = undefined;
    const detected = platform_pty_command.detectedDefaultShell(&detected_buf);
    const prefix = if (i18n.lang() == .zh_CN) "系统默认" else "System default";
    return std.mem.print(buf, "{s} ({s})", .{ prefix, detected }) catch prefix;
}

pub fn renderSettingsPage(window_height: f32, top_offset: f32, content_x: f32, content_width: f32) void {
    if (!settingsPageVisible()) return;
    const allocator = AppWindow.g_allocator orelse return;
    const state = settingsState();
    const cfg = settingsCfg(allocator);
    const layout = settingsLayout(window_height, top_offset, content_x, content_width);

    var rows_storage: [8 + settings_page.MAX_PAIRED_ROWS]settings_page_renderer.Row = undefined;
    var value_buffers: [8][640]u8 = undefined;
    var paired_detail: [settings_page.MAX_PAIRED_ROWS][192]u8 = undefined;
    var row_count: usize = 0;

    if (!state.pickerOpen()) {
        loadAiProfiles();
        const ai_default_value = if (assistantProfiles().profile_count > 0)
            aiProfileField(&assistantProfiles().profiles[defaultAiProfileIndex()], .name)
        else
            i18n.s().settings_value_none;

        for (settings_page.categoryRows(state.category), 0..) |row, row_index| {
            const buf = value_buffers[row_index][0..];
            const value: []const u8 = if (shell_integration.supported and row == SETTINGS_CONTROL_ROW_START + 9)
                boolText(shell_integration.isEnabled(allocator, .start_menu))
            else if (shell_integration.supported and row == SETTINGS_CONTROL_ROW_START + 10)
                boolText(shell_integration.isEnabled(allocator, .startup))
            else switch (row) {
                SETTINGS_FONT_FAMILY_ROW => cfg.@"font-family",
                SETTINGS_FONT_SIZE_ROW => std.mem.print(buf, "-  {d}  +", .{cfg.@"font-size"}) catch "",
                SETTINGS_THEME_ROW => currentThemePresetLabel(cfg),
                SETTINGS_CONTROL_ROW_START + 0 => cursorStyleText(cfg.@"cursor-style"),
                SETTINGS_CONTROL_ROW_START + 1 => boolText(cfg.@"cursor-style-blink"),
                SETTINGS_CONTROL_ROW_START + 2 => boolText(cfg.@"focus-follows-mouse"),
                SETTINGS_CONTROL_ROW_START + 3 => shellSettingText(cfg.shell, buf),
                SETTINGS_CONTROL_ROW_START + 4 => ai_default_value,
                SETTINGS_CONTROL_ROW_START + 5 => boolText(cfg.@"weixin-direct-enabled"),
                SETTINGS_CONTROL_ROW_START + 6 => languageSettingText(cfg.language),
                SETTINGS_CONTROL_ROW_START + 7 => boolText(cfg.@"restore-tabs-on-startup"),
                SETTINGS_CONTROL_ROW_START + 8 => boolText(cfg.@"ai-distill-suggest"),
                settings_page.SETTINGS_SYSTEM_PROXY_ROW => boolText(cfg.@"http-use-system-proxy"),
                settings_page.SETTINGS_PROXY_ADDRESS_ROW => proxyAddressText(state, cfg.@"http-proxy", buf),
                settings_page.SETTINGS_RESEARCH_PROXY_ROW => boolText(cfg.@"research-use-proxy"),
                settings_page.SETTINGS_RESEARCH_PROXY_ADDRESS_ROW => researchProxyAddressText(state, cfg.@"research-proxy", cfg.@"http-proxy", buf),
                settings_page.SETTINGS_REMOTE_ENABLED_ROW => boolText(cfg.@"remote-enabled"),
                settings_page.SETTINGS_REMOTE_SERVER_URL_ROW => remoteFieldText(state, .server_url, cfg.@"remote-server-url" orelse "", buf),
                settings_page.SETTINGS_REMOTE_RELAY_KEY_ROW => remoteFieldText(state, .relay_key, cfg.@"remote-relay-key" orelse "", buf),
                settings_page.SETTINGS_REMOTE_DEVICE_NAME_ROW => remoteFieldText(state, .device_name, cfg.@"remote-device-name" orelse "", buf),
                settings_page.SETTINGS_REMOTE_SESSION_KEY_ROW => remoteFieldText(state, .session_key, cfg.@"remote-session-key" orelse "", buf),
                settings_page.SETTINGS_LAN_STREAM_ROW => boolText(cfg.@"lan-stream-enabled"),
                settings_page.SETTINGS_RAW_CONFIG_ROW => i18n.s().settings_value_open,
                settings_page.SETTINGS_RESTORE_DEFAULTS_ROW => "Enter",
                else => "",
            };
            rows_storage[row_count] = .{ .id = row, .value = value };
            row_count += 1;
        }
        if (state.category == .remote) row_count += pairedDeviceRows(allocator, state, rows_storage[row_count..], &paired_detail);
    }

    var default_shell_buf: [640]u8 = undefined;
    const picker_current = if (state.pickerKind()) |kind| switch (kind) {
        .font_family => cfg.@"font-family",
        .shell => cfg.shell,
    } else "";
    settings_page_renderer.render(.{
        .bg = AppWindow.g_theme.background,
        .fg = AppWindow.g_theme.foreground,
        .accent = AppWindow.g_theme.cursor_color,
        .cell_h = font.g_titlebar_cell_height,
        .fillQuadAlpha = ui_pipeline.fillQuadAlpha,
        .roundedQuadAlpha = renderRoundedQuadAlpha,
        .renderTextLimited = renderSettingsTextLimited,
        .measureText = measureTitlebarText,
    }, .{
        .state = state,
        .rows = rows_storage[0..row_count],
        .picker_current = picker_current,
        .picker_default = if (state.pickerKind() == .font_family) DEFAULT_FONT_FAMILY else "",
        .default_shell_label = shellSettingText("", &default_shell_buf),
        .footer_notice = if (state.paired_confirm != null) pair_ui.listConfirmFooter() else "",
    }, layout, window_height);
}

/// The rows that end the Remote category: one per paired device, or one
/// saying there are none and how to pair. Returns how many it wrote.
fn pairedDeviceRows(allocator: std.mem.Allocator, state: *const settings_page.State, out: []settings_page_renderer.Row, detail: *[settings_page.MAX_PAIRED_ROWS][192]u8) usize {
    const list = pair_ui.devices(allocator);
    const count = @min(list.len, state.paired_count);
    if (count == 0) {
        out[0] = .{ .id = settings_page.SETTINGS_PAIRED_NONE_ROW, .value = "", .title = pair_ui.listNoneTitle(), .detail = pair_ui.listNoneDetail() };
        return 1;
    }
    for (list[0..count], 0..) |*entry, index| {
        const armed = state.paired_confirm == index;
        out[index] = .{
            .id = settings_page.SETTINGS_PAIRED_ROW_BASE + index,
            .value = pair_ui.listRemoveLabel(armed),
            .title = entry.name(),
            .detail = pair_ui.deviceDetail(entry, &detail[index]),
            .danger = armed,
        };
    }
    return count;
}
/// Mouse-wheel handling for the settings page. The list scrolls by moving the
/// focused row (which the view follows), matching the keyboard navigation model.
/// Positive delta scrolls toward the top, mirroring whatsNewHandleScroll().
pub fn settingsPageHandleScroll(delta_y: f64) void {
    settingsSyncPaired();
    settingsState().handleScroll(delta_y);
}

// ============================================================================
// FPS debug overlay state
// ============================================================================

pub threadlocal var g_debug_fps: bool = false; // Whether to show FPS overlay
pub threadlocal var g_debug_draw_calls: bool = false; // Whether to show draw call count overlay
threadlocal var g_fps_frame_count: u32 = 0; // Frames since last FPS update
pub threadlocal var g_fps_last_time: i64 = 0; // Timestamp of last FPS calculation
threadlocal var g_fps_value: f32 = 0; // Current FPS value to display

// ============================================================================
// Split rendering helpers
// ============================================================================

/// Render a semi-transparent overlay over an unfocused split pane.
pub fn renderUnfocusedOverlay(rect: SplitRect, window_height: f32) void {
    const opacity = 1.0 - g_unfocused_split_opacity;
    if (opacity < 0.01) return;

    // Draw semi-transparent background color overlay
    const px: f32 = @floatFromInt(rect.x);
    const py: f32 = window_height - @as(f32, @floatFromInt(rect.y + rect.height));
    const pw: f32 = @floatFromInt(rect.width);
    const ph: f32 = @floatFromInt(rect.height);

    // Use background color with alpha for the overlay
    ui_pipeline.fillQuadAlpha(px, py, pw, ph, AppWindow.g_theme.background, opacity);
}

/// Render unfocused overlay within current viewport (for split rendering).
/// Assumes viewport is already set to the split's region.
/// Uses true alpha blending so it blends with actual rendered content.
pub fn renderUnfocusedOverlaySimple(width: f32, height: f32) void {
    const alpha = 1.0 - g_unfocused_split_opacity;
    if (alpha < 0.01) return;

    const vertices = [6][4]f32{
        .{ 0, height, 0.0, 0.0 },
        .{ 0, 0, 0.0, 1.0 },
        .{ width, 0, 1.0, 1.0 },
        .{ 0, height, 0.0, 0.0 },
        .{ width, 0, 1.0, 1.0 },
        .{ width, height, 1.0, 0.0 },
    };

    ui_pipeline.fillOverlay(vertices, .{
        AppWindow.g_theme.background[0],
        AppWindow.g_theme.background[1],
        AppWindow.g_theme.background[2],
        alpha,
    });
}

/// Highlight a panel that is the current Alt-drag swap drop target. Drawn inside
/// the panel's own viewport (coords 0..width / 0..height), like the unfocused
/// overlay: a faint accent wash plus an accent border. Uses real alpha blending
/// (fillOverlay) so the underlying terminal content stays visible.
pub fn renderSwapTargetHighlight(width: f32, height: f32) void {
    const accent = AppWindow.g_theme.cursor_color;
    const border: f32 = 2.0;

    const fillRectOverlay = struct {
        fn call(x: f32, y: f32, w: f32, h: f32, color: [3]f32, alpha: f32) void {
            if (w <= 0 or h <= 0) return;
            const verts = [6][4]f32{
                .{ x, y + h, 0.0, 0.0 },
                .{ x, y, 0.0, 1.0 },
                .{ x + w, y, 1.0, 1.0 },
                .{ x, y + h, 0.0, 0.0 },
                .{ x + w, y, 1.0, 1.0 },
                .{ x + w, y + h, 1.0, 0.0 },
            };
            ui_pipeline.fillOverlay(verts, .{ color[0], color[1], color[2], alpha });
        }
    }.call;

    // Faint accent wash over the whole panel.
    fillRectOverlay(0, 0, width, height, accent, 0.14);

    // Accent border on all four edges.
    fillRectOverlay(0, 0, width, border, accent, 0.85); // bottom
    fillRectOverlay(0, height - border, width, border, accent, 0.85); // top
    fillRectOverlay(0, 0, border, height, accent, 0.85); // left
    fillRectOverlay(width - border, 0, border, height, accent, 0.85); // right
}

/// Split dividers between the active tab's panes (overlays/pane_decorations.zig).
pub fn renderSplitDividers(active_tab: *const TabState, content_x: i32, content_y: i32, content_w: i32, content_h: i32, window_height: f32) void {
    const allocator = AppWindow.g_allocator orelse return;
    const content: pane_decorations.Content = .{ .x = content_x, .y = content_y, .w = content_w, .h = content_h, .window_height = window_height };
    pane_decorations.renderSplitDividers(allocator, active_tab, content, SPLIT_DIVIDER_WIDTH, g_split_divider_color);
}

/// A dot on each split pane with a visible agent (overlays/pane_decorations.zig).
pub fn renderPaneAgentDots(active_tab: *const TabState, content_x: i32, content_y: i32, content_w: i32, content_h: i32, window_height: f32) void {
    const allocator = AppWindow.g_allocator orelse return;
    const content: pane_decorations.Content = .{ .x = content_x, .y = content_y, .w = content_w, .h = content_h, .window_height = window_height };
    pane_decorations.renderPaneAgentDots(allocator, active_tab, content);
}

// ============================================================================
// Debug overlays
// ============================================================================

/// Update the FPS counter. Call once per frame.
pub fn updateFps() void {
    g_fps_frame_count += 1;
    const now = app_io.milliTimestamp();
    const elapsed = now - g_fps_last_time;
    if (elapsed >= 1000) {
        g_fps_value = @as(f32, @floatFromInt(g_fps_frame_count)) * 1000.0 / @as(f32, @floatFromInt(elapsed));
        g_fps_frame_count = 0;
        g_fps_last_time = now;
    }
}

/// Render the FPS debug overlay in the bottom-right corner.
pub fn renderDebugOverlay(window_width: f32) void {
    const margin: f32 = 8;
    const pad_h: f32 = 4;
    const pad_v: f32 = 2;
    const line_h = font.g_titlebar_cell_height + pad_v * 2;
    var overlay_y: f32 = margin;
    g_overlay_anim.remote_key_copy_rect = null;

    if (AppWindow.g_app) |app| {
        if (app.remote_client) |client| {
            const session_key = client.sessionKey();
            const flash_active = app_io.milliTimestamp() < g_overlay_anim.remote_key_copied_until_ms;
            const dismissed = isRemoteKeyDismissed(session_key);
            // Show the key once when remote starts; after the user copies it,
            // briefly flash "Remote key copied" then hide permanently for that
            // session. The command palette is the only re-copy path afterwards.
            if (!dismissed or flash_active) {
                g_overlay_anim.remote_key_copy_rect = renderDebugLine(window_width, &overlay_y, margin, pad_h, pad_v, line_h, blk: {
                    var buf: [256]u8 = undefined;
                    if (flash_active) {
                        break :blk "Remote key copied";
                    }
                    break :blk std.mem.print(
                        &buf,
                        "Remote {s} key {s}  click to copy",
                        .{ remoteStateLabel(client.loadState()), session_key },
                    ) catch break :blk "";
                }, remoteStateColor(client.loadState()));
            }
        }
    }

    if (g_debug_fps) {
        _ = renderDebugLine(window_width, &overlay_y, margin, pad_h, pad_v, line_h, blk: {
            var buf: [32]u8 = undefined;
            const fps_int: u32 = @intFromFloat(@round(g_fps_value));
            break :blk std.mem.print(&buf, "{d} fps", .{fps_int}) catch break :blk "";
        }, .{ 0.0, 1.0, 0.0 });
    }

    if (g_debug_draw_calls) {
        _ = renderDebugLine(window_width, &overlay_y, margin, pad_h, pad_v, line_h, blk: {
            var buf: [32]u8 = undefined;
            break :blk std.mem.print(&buf, "{d} draws", .{gpu.draw_call_count}) catch break :blk "";
        }, .{ 1.0, 1.0, 0.0 });
    }
}

pub fn remoteKeyCopiedFlash() void {
    g_overlay_anim.remote_key_copied_until_ms = app_io.milliTimestamp() + 1200;
}

pub fn showCopyToast(byte_count: usize) void {
    var msg_buf: [64]u8 = undefined;
    const msg = std.mem.print(&msg_buf, "{s}{d}{s}", .{ i18n.s().toast_copied_prefix, byte_count, i18n.s().toast_copied_bytes_suffix }) catch return;
    toastState().copy.show(msg, app_io.milliTimestamp(), toasts.COPY_TOAST_DURATION_MS);
}

pub fn showStatusToast(message: []const u8) void {
    toastState().copy.show(message, app_io.milliTimestamp(), toasts.COPY_TOAST_DURATION_MS);
    AppWindow.applyUiEffect(.repaint);
}

pub fn showTransferToast(
    kind: AppWindow.file_explorer.TransferKind,
    status: AppWindow.file_explorer.TransferStatus,
    message: []const u8,
) void {
    toastState().transfer.show(kind, status, message, app_io.milliTimestamp(), toasts.TRANSFER_TOAST_DURATION_MS);
    if (status != .in_progress) transferCancelConfirmClose();
}

const SettingsPageTestContext = struct {
    tabs: [AppWindow.tab.MAX_TABS]?*AppWindow.tab.TabState,
    tab_count: usize,
    active_tab: usize,
    allocator: ?std.mem.Allocator,
    should_close: bool,

    fn restore(self: SettingsPageTestContext) void {
        settingsState().close(AppWindow.g_allocator);
        pair_ui.invalidateDevices(std.testing.allocator); // the list was read with it
        AppWindow.tab.g_tabs = self.tabs;
        AppWindow.tab.g_tab_count = self.tab_count;
        if (self.tab_count > 0) AppWindow.tab.switchTab(self.active_tab);
        AppWindow.g_allocator = self.allocator;
        AppWindow.g_should_close = self.should_close;
    }
};

fn beginSettingsPageTest(settings_tab: *AppWindow.tab.TabState) SettingsPageTestContext {
    var active_tab: usize = 0;
    if (AppWindow.activeTab()) |active| {
        for (0..AppWindow.tab.g_tab_count) |idx| {
            const candidate = AppWindow.tab.g_tabs[idx] orelse continue;
            if (candidate != active) continue;
            active_tab = idx;
            break;
        }
    }
    const saved = SettingsPageTestContext{
        .tabs = AppWindow.tab.g_tabs,
        .tab_count = AppWindow.tab.g_tab_count,
        .active_tab = active_tab,
        .allocator = AppWindow.g_allocator,
        .should_close = AppWindow.g_should_close,
    };
    settingsState().close(AppWindow.g_allocator);
    settings_tab.* = .{ .kind = .settings, .tree = .empty };
    AppWindow.g_allocator = std.testing.allocator;
    AppWindow.tab.g_tabs = @splat(null);
    AppWindow.tab.g_tabs[0] = settings_tab;
    AppWindow.tab.g_tab_count = 1;
    AppWindow.tab.switchTab(0);
    return saved;
}

test "overlays: command center Settings command opens settings page" {
    var settings_tab: AppWindow.tab.TabState = undefined;
    const ctx = beginSettingsPageTest(&settings_tab);
    defer ctx.restore();
    commandPaletteOpen();
    defer commandPaletteClose();

    executeCommand(.open_settings);

    try std.testing.expect(settingsPageVisible());
    try std.testing.expect(!commandPaletteVisible());
}

test "overlays: settings page state is owned by OverlayState" {
    var settings_tab: AppWindow.tab.TabState = undefined;
    const ctx = beginSettingsPageTest(&settings_tab);
    defer ctx.restore();
    settingsPageOpen();

    try std.testing.expect(overlayState().settings.visible);
    try std.testing.expect(settingsPageVisible());
}

test "overlays: settings tab lifecycle releases owned picker choices" {
    var settings_tab: AppWindow.tab.TabState = undefined;
    const ctx = beginSettingsPageTest(&settings_tab);
    defer ctx.restore();
    settingsPageOpen();

    const first = try std.testing.allocator.alloc([]const u8, 1);
    first[0] = try std.testing.allocator.dupe(u8, "Fira Code");
    settingsState().openPicker(.font_family, first, "Fira Code", true, std.testing.allocator);
    settingsPageDidDeactivate();
    try std.testing.expect(!settingsState().pickerOpen());
    try std.testing.expect(settingsState().visible);

    const second = try std.testing.allocator.alloc([]const u8, 1);
    second[0] = try std.testing.allocator.dupe(u8, "JetBrains Mono");
    settingsState().openPicker(.font_family, second, "JetBrains Mono", true, std.testing.allocator);
    settingsPageDidClose();
    try std.testing.expect(!settingsState().pickerOpen());
    try std.testing.expect(!settingsState().visible);
}

test "overlays: status toast state is owned by OverlayState" {
    const saved = overlayState().toasts.copy;
    defer overlayState().toasts.copy = saved;

    showStatusToast("hello");

    try std.testing.expectEqualStrings("hello", overlayState().toasts.copy.text().?);
}

test "overlays: transfer toast state is owned by OverlayState" {
    const saved = overlayState().toasts.transfer;
    defer overlayState().toasts.transfer = saved;

    showTransferToast(.download, .in_progress, "file.txt");

    try std.testing.expect(overlayState().toasts.transfer.sticky);
    try std.testing.expect(overlayState().toasts.transfer.clickable);
}

test "overlays: sticky transfer toast does not keep render gate active forever" {
    const saved_copy = overlayState().toasts.copy;
    const saved_transfer = overlayState().toasts.transfer;
    const saved_update = overlayState().toasts.update;
    const saved_close_shortcut = close_confirm_state.deadline();
    const saved_remote_key_copied = g_overlay_anim.remote_key_copied_until_ms;
    const saved_resize = resize.g_split_resize_overlay_until;
    const saved_debug_fps = g_debug_fps;
    defer {
        overlayState().toasts.copy = saved_copy;
        overlayState().toasts.transfer = saved_transfer;
        overlayState().toasts.update = saved_update;
        close_confirm_state.setDeadline(saved_close_shortcut);
        g_overlay_anim.remote_key_copied_until_ms = saved_remote_key_copied;
        resize.g_split_resize_overlay_until = saved_resize;
        g_debug_fps = saved_debug_fps;
    }

    overlayState().toasts.copy = .{};
    overlayState().toasts.update = .{};
    close_confirm_state.clear();
    g_overlay_anim.remote_key_copied_until_ms = 0;
    resize.g_split_resize_overlay_until = 0;
    g_debug_fps = false;

    showTransferToast(.download, .in_progress, "file.txt");

    const after_deadline = overlayState().toasts.transfer.until_ms + 1;
    try std.testing.expect(overlayState().toasts.transfer.active(after_deadline));
    try std.testing.expect(!anyOverlayActive(after_deadline));
}

test "overlays: settings tab escape is consumed without closing the page" {
    var settings_tab: AppWindow.tab.TabState = undefined;
    const ctx = beginSettingsPageTest(&settings_tab);
    defer ctx.restore();
    settingsPageOpen();

    const effect = settingsPageHandleKey(.{ .key = .escape });

    try std.testing.expect(effect.consumed);
    try std.testing.expect(effect.needs_rebuild);
    try std.testing.expect(effect.cells_invalid);
    try std.testing.expect(settingsPageVisible());
}

test "macOS UI smoke: command center opens settings and settings writes config" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(tmp_root);
    const config_dir = try std.fs.path.join(allocator, &.{ tmp_root, "config" });
    defer allocator.free(config_dir);

    platform_dirs.setTestConfigDirForCurrentThread(config_dir);
    defer platform_dirs.clearTestConfigDirForCurrentThread();

    try tmp.dir.createDirPath(app_io.io(), "config");
    {
        const file = try tmp.dir.createFile(app_io.io(), "config/config", .{});
        defer file.close(app_io.io());
        try file.writeStreamingAll(app_io.io(),
            \\font-size = 13
            \\cursor-style-blink = true
            \\
        );
    }

    var settings_tab: AppWindow.tab.TabState = undefined;
    const ctx = beginSettingsPageTest(&settings_tab);
    defer ctx.restore();

    commandPaletteOpen();
    defer commandPaletteClose();

    for ("settings") |c| commandPaletteInsertChar(c);
    try std.testing.expect(commandPaletteVisible());

    commandPaletteExecuteSelected();
    try std.testing.expect(!commandPaletteVisible());
    try std.testing.expect(settingsPageVisible());

    executeSettingsAction(.select_appearance);
    _ = settingsPageHandleKey(.{ .key = .arrow_down });
    _ = settingsPageHandleKey(.{ .key = .arrow_right });

    const config_path = try std.fs.path.join(allocator, &.{ config_dir, "config" });
    defer allocator.free(config_path);
    const content = try std.Io.Dir.cwd().readFileAlloc(app_io.io(), config_path, allocator, .limited(1024 * 1024));
    defer allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "font-size = 14") != null);
}

test "macOS UI smoke: settings toggles WeChat direct" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(tmp_root);
    const config_dir = try std.fs.path.join(allocator, &.{ tmp_root, "config" });
    defer allocator.free(config_dir);

    platform_dirs.setTestConfigDirForCurrentThread(config_dir);
    defer platform_dirs.clearTestConfigDirForCurrentThread();

    try tmp.dir.createDirPath(app_io.io(), "config");
    {
        const file = try tmp.dir.createFile(app_io.io(), "config/config", .{});
        defer file.close(app_io.io());
        try file.writeStreamingAll(app_io.io(),
            \\weixin-direct-enabled = false
            \\
        );
    }

    var settings_tab: AppWindow.tab.TabState = undefined;
    const ctx = beginSettingsPageTest(&settings_tab);
    defer ctx.restore();

    settingsPageOpen();

    executeSettingsAction(.toggle_weixin_direct);

    const config_path = try std.fs.path.join(allocator, &.{ config_dir, "config" });
    defer allocator.free(config_path);
    const content = try std.Io.Dir.cwd().readFileAlloc(app_io.io(), config_path, allocator, .limited(1024 * 1024));
    defer allocator.free(content);

    try std.testing.expect(std.mem.indexOf(u8, content, "weixin-direct-enabled = true") != null);
}

test "overlays: settings page caps visible rows and scrolls to keep focus visible on short windows" {
    const row_h = settings_page_layout.settingsRowHeight(font.g_titlebar_cell_height);
    const base_h: f32 = 128;
    const rows = settings_page.categoryRows(.appearance);

    // A tall window fits every row, so no scrolling is needed.
    settingsState().selectCategory(.appearance);
    try std.testing.expectEqual(rows.len, settingsRowCapacity(2000, base_h, row_h));

    // A compact window cannot fit the full category card.
    const short_rows = settingsRowCapacity(300, base_h, row_h);
    try std.testing.expect(short_rows >= 1);
    try std.testing.expect(short_rows < rows.len);

    const saved_category = settingsState().category;
    const saved_focus = settingsState().focus;
    defer {
        settingsState().category = saved_category;
        settingsState().focus = saved_focus;
    }

    // Focus near the top keeps the list pinned to the top.
    settingsState().focus = rows[0];
    try std.testing.expectEqual(@as(usize, 0), settingsFirstVisibleRow(short_rows));

    // Focusing the last row scrolls just far enough to reveal it.
    settingsState().focus = rows[rows.len - 1];
    const scroll = settingsFirstVisibleRow(short_rows);
    try std.testing.expectEqual(rows.len - short_rows, scroll);
    try std.testing.expect(settingsState().focusIndex() >= scroll);
    try std.testing.expect(settingsState().focusIndex() < scroll + short_rows);
}

test "Agent Sessions filters, skips group headers and jumps by ID after a status change" {
    const Fake = struct {
        const sessions = @import("../command/agent_sessions.zig");
        var done = false;
        var jumped = false;

        fn collect(list: *sessions.List, filter: []const u8) void {
            list.add(filter, sessions.Target.init(.pane, "a").?, .{ .state = .running }, 0, 0, "backend", "");
            list.add(filter, sessions.Target.init(.pane, "b").?, .{ .state = if (done) .done else .needs_input }, 0, 1, "docs", "");
        }

        fn focus(target: sessions.Target) bool {
            jumped = std.mem.eql(u8, target.id(), "a");
            return true;
        }
    };
    const previous_host = overlayState().command_host;
    const previous_palette = commandPaletteState().*;
    defer {
        bindCommandHost(previous_host);
        commandPaletteState().* = previous_palette;
        overlayState().agent_sessions.deinit();
    }
    bindCommandHost(.{ .collect_sessions = Fake.collect, .focus_session = Fake.focus });
    executeCommand(.agent_sessions);
    try std.testing.expectEqual(2, commandPaletteVisibleCount());
    try std.testing.expectEqual(4, commandPaletteResultCount());
    try std.testing.expect(!refreshAgentSessions(false).needs_rebuild);
    const layout = commandPaletteLayout(800, 600, 0);
    try std.testing.expect(commandPaletteExecuteAt(layout.box_x + 10, layout.row_top_px + 2, 800, 600, 0));
    try std.testing.expect(commandPaletteVisible());
    for ("back") |byte| commandPaletteInsertChar(byte);
    try std.testing.expectEqual(1, commandPaletteVisibleCount());
    commandPaletteClearFilter();
    commandPaletteMove(1);
    Fake.done = true;
    try std.testing.expect(refreshAgentSessions(false).needs_rebuild);
    try std.testing.expectEqual(0, commandPaletteState().selected);
    commandPaletteExecuteSelected();
    try std.testing.expect(Fake.jumped);
    try std.testing.expect(!commandPaletteVisible());
}

test "overlays: command center mouse wheel moves selection without wrapping" {
    commandPaletteOpen();
    defer commandPaletteClose();

    // Default command mode with an empty filter lists many commands.
    const count = commandPaletteVisibleCount();
    try std.testing.expect(count >= 2);

    commandPaletteState().selected = 0;
    // Positive delta scrolls toward the top; negative toward the bottom
    // (mirrors whatsNewHandleScroll / the wheel sign convention).
    commandPaletteHandleScroll(-1);
    try std.testing.expectEqual(@as(usize, 1), commandPaletteState().selected);

    commandPaletteHandleScroll(1);
    try std.testing.expectEqual(@as(usize, 0), commandPaletteState().selected);

    // At the top, scrolling up does not wrap to the bottom.
    commandPaletteHandleScroll(1);
    try std.testing.expectEqual(@as(usize, 0), commandPaletteState().selected);

    // At the bottom, scrolling down does not wrap to the top.
    commandPaletteState().selected = count - 1;
    commandPaletteHandleScroll(-1);
    try std.testing.expectEqual(count - 1, commandPaletteState().selected);
}

test "overlays: session launcher caps rows and scrolls to keep selection visible on short windows" {
    const row_h = overlayRowHeight(38);
    const header_h = @round(18 + overlayLineHeight() * 2 + 12);
    const bottom_pad = @round(@max(20.0, overlayTextHeight() * 0.55));
    const base_h = header_h + bottom_pad;

    // The tallest mode is the AI form (13 fields + 3 action rows = 16 rows).
    const total: usize = AI_FIELD_COUNT + 3;

    // A tall window fits every row.
    try std.testing.expectEqual(total, sessionRowCapacity(2000, base_h, row_h, total));

    // The reported short window cannot fit all rows.
    const short_vis = sessionRowCapacity(522, base_h, row_h, total);
    try std.testing.expect(short_vis >= 1);
    try std.testing.expect(short_vis < total);

    // Selection near the top keeps the list pinned to the top.
    try std.testing.expectEqual(@as(usize, 0), sessionFirstVisibleRow(0, short_vis, total));

    // Selecting the last row scrolls just far enough to reveal it.
    const scroll = sessionFirstVisibleRow(total - 1, short_vis, total);
    try std.testing.expectEqual(total - short_vis, scroll);
    try std.testing.expect(total - 1 >= scroll);
    try std.testing.expect(total - 1 < scroll + short_vis);
}

test "overlays: SSH list caps visible rows to five when many profiles exist" {
    const saved_ssh_list = sshState().list_visible;
    const saved_session = g_session_launcher_visible;
    const saved_count = sshState().profile_count;
    const saved_mode = sshState().list_mode;
    const saved_selected = sshState().list_selected;
    const saved_filter_len = sshState().list_filter_len;
    var saved_profiles: [SSH_PROFILE_MAX]SshProfile = undefined;
    if (saved_count > 0) @memcpy(saved_profiles[0..saved_count], sshState().profiles[0..saved_count]);
    defer {
        sshState().list_visible = saved_ssh_list;
        g_session_launcher_visible = saved_session;
        sshState().profile_count = saved_count;
        if (saved_count > 0) @memcpy(sshState().profiles[0..saved_count], saved_profiles[0..saved_count]);
        sshState().list_mode = saved_mode;
        sshState().list_selected = saved_selected;
        sshState().list_filter_len = saved_filter_len;
    }

    sshState().list_visible = true;
    g_session_launcher_visible = false;
    sshState().list_mode = .manage;
    sshState().list_selected = 0;
    sshState().list_filter_len = 0;
    sshState().profile_count = 12;
    for (0..sshState().profile_count) |idx| {
        var name_buf: [16]u8 = undefined;
        var host_buf: [32]u8 = undefined;
        const name = std.mem.print(&name_buf, "host-{d}", .{idx}) catch unreachable;
        const host = std.mem.print(&host_buf, "10.0.0.{d}", .{idx}) catch unreachable;
        sshState().profiles[idx] = makeSshProfile(name, host, "user", "22");
    }

    const layout = sessionLayout(900, 2000, 0);
    try std.testing.expectEqual(@as(usize, 5), layout.visible_rows);
    try std.testing.expect(layout.filter_h > 0);
}

test "overlays: session launcher offers workbench pages after sessions" {
    const history = platform_pty_command.sessionLauncherAiHistoryRow();
    const port = platform_pty_command.sessionLauncherPortForwardRow();
    const memory = platform_pty_command.sessionLauncherMemoryCenterRow();
    const settings_row = platform_pty_command.sessionLauncherSettingsRow();
    try std.testing.expect(port > history);
    try std.testing.expectEqual(port + 1, memory);
    try std.testing.expectEqual(memory + 1, settings_row);
    try std.testing.expectEqual(settings_row + 1, platform_pty_command.sessionLauncherRowCount());
    try std.testing.expectEqual(SessionAction.local_shell, sessionLauncherActionForRow(0).?);
    try std.testing.expectEqual(SessionAction.ssh, sessionLauncherActionForRow(1).?);
    try std.testing.expectEqual(SessionAction.port_forwarding, sessionLauncherActionForRow(port).?);
    try std.testing.expectEqual(SessionAction.memory_center, sessionLauncherActionForRow(memory).?);
    try std.testing.expectEqual(SessionAction.settings, sessionLauncherActionForRow(settings_row).?);
    try std.testing.expect(sessionLauncherActionForRow(platform_pty_command.sessionLauncherRowCount()) == null);
}

test "overlays: session launcher mouse wheel moves selection without wrapping" {
    sessionLauncherOpen();
    defer sessionLauncherClose();

    const count = platform_pty_command.sessionLauncherRowCount();
    try std.testing.expect(count >= 2);

    launcherState().selected = 0;
    sessionLauncherHandleScroll(-1);
    try std.testing.expectEqual(@as(usize, 1), launcherState().selected);

    sessionLauncherHandleScroll(1);
    try std.testing.expectEqual(@as(usize, 0), launcherState().selected);

    // At the top, scrolling up does not wrap.
    sessionLauncherHandleScroll(1);
    try std.testing.expectEqual(@as(usize, 0), launcherState().selected);

    // At the bottom, scrolling down does not wrap.
    launcherState().selected = count - 1;
    sessionLauncherHandleScroll(-1);
    try std.testing.expectEqual(count - 1, launcherState().selected);
}

test "overlays: short-window overlay boxes stay within the window" {
    // A window far too short to hold the full box must still keep the panel
    // inside the content area (never paint past the bottom edge).
    {
        const layout = settingsLayout(120, 0, 0, 800);
        try std.testing.expect(layout.page_top_px + layout.page_h <= 120);
    }
    {
        sessionLauncherOpen();
        defer sessionLauncherClose();
        const layout = sessionLayout(800, 120, 0);
        try std.testing.expect(layout.box_top_px + layout.box_h <= 120);
    }
    {
        commandPaletteOpen();
        defer commandPaletteClose();
        const layout = commandPaletteLayout(800, 120, 0);
        try std.testing.expect(layout.box_top_px + layout.box_h <= 120);
    }
}

test "overlays: active download toast can be clicked for interruption" {
    const saved = overlayState().toasts.transfer;
    defer overlayState().toasts.transfer = saved;

    showTransferToast(.download, .in_progress, "file.txt - 1.5 MB/s");
    try std.testing.expect(transferToastHitTestForTest(780, 534, 800, 600));

    showTransferToast(.download, .success, "file.txt");
    try std.testing.expect(!transferToastHitTestForTest(780, 534, 800, 600));
}

test "overlays: transfer interruption prompt returns explicit actions" {
    transferCancelConfirmOpen();
    try std.testing.expect(transferCancelConfirmVisible());

    const layout = transferCancelConfirmLayoutForTest(800, 600);
    try std.testing.expectEqual(
        TransferCancelConfirmAction.interrupt,
        transferCancelConfirmExecuteAtForTest(
            layout.interrupt_x + 4,
            layout.interrupt_top_px + 4,
            800,
            600,
        ),
    );

    transferCancelConfirmOpen();
    try std.testing.expectEqual(
        TransferCancelConfirmAction.keep,
        transferCancelConfirmExecuteAtForTest(
            layout.keep_x + 4,
            layout.keep_top_px + 4,
            800,
            600,
        ),
    );
}

test "overlays: restore defaults confirm state is owned by OverlayState" {
    restoreDefaultsConfirmOpen();
    defer restoreDefaultsConfirmClose();

    try std.testing.expect(overlayState().confirms.restore_defaults_visible);
    try std.testing.expect(restoreDefaultsConfirmVisible());
}

test "overlays: stored prompt URL does not affect latest release command URL" {
    const saved = overlayState().toasts.update;
    defer overlayState().toasts.update = saved;

    showSshCwdFallbackPrompt();

    var latest_buf: [256]u8 = undefined;
    var prompt_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(update_check.latest_release_page_url, latestReleaseUrl(&latest_buf));
    try std.testing.expectEqualStrings(SSH_CWD_HELP_URL, storedPromptUrl(&prompt_buf));
}

test "overlays: SSH list filter matches server name prefixes case-insensitively" {
    sshState().profile_count = 3;
    sshState().profiles[0] = makeSshProfile("CPU2", "10.0.0.1", "user", "22");
    sshState().profiles[1] = makeSshProfile("GX15041", "10.0.0.2", "user", "22");
    sshState().profiles[2] = makeSshProfile("gxy", "10.0.0.3", "user", "22");
    sshState().list_mode = .manage;
    sshState().list_selected = 0;
    sshState().list_filter_len = 0;

    appendSshListFilterText("g");
    try std.testing.expectEqual(@as(usize, 2), sshVisibleProfileCount());
    try std.testing.expectEqual(@as(?usize, 1), sshVisibleProfileIndexAt(0));
    try std.testing.expectEqual(@as(?usize, 2), sshVisibleProfileIndexAt(1));
    try std.testing.expectEqual(@as(usize, 7), sshListRowCount());

    appendSshListFilterText("x1");
    try std.testing.expectEqual(@as(usize, 1), sshVisibleProfileCount());
    try std.testing.expectEqual(@as(?usize, 1), sshVisibleProfileIndexAt(0));
}

test "overlays: SSH list filter matches server target fields" {
    const saved_count = sshState().profile_count;
    const saved_mode = sshState().list_mode;
    const saved_filter_len = sshState().list_filter_len;
    const saved_selected = sshState().list_selected;
    var saved_profiles: [SSH_PROFILE_MAX]SshProfile = undefined;
    if (saved_count > 0) @memcpy(saved_profiles[0..saved_count], sshState().profiles[0..saved_count]);
    defer {
        sshState().profile_count = saved_count;
        if (saved_count > 0) @memcpy(sshState().profiles[0..saved_count], saved_profiles[0..saved_count]);
        sshState().list_mode = saved_mode;
        sshState().list_filter_len = saved_filter_len;
        sshState().list_selected = saved_selected;
    }

    sshState().profile_count = 2;
    sshState().profiles[0] = makeSshProfile("CPU2", "10.0.0.1", "alice", "22");
    sshState().profiles[1] = makeSshProfile("GPU", "gpu.example", "builder", "2202");
    sshState().list_mode = .manage;
    sshState().list_selected = 0;
    sshState().list_filter_len = 0;

    appendSshListFilterText("2202");
    try std.testing.expectEqual(@as(usize, 1), sshVisibleProfileCount());
    try std.testing.expectEqual(@as(?usize, 1), sshVisibleProfileIndexAt(0));
}

test "overlays: OpenSSH import keeps more than sixteen SSH profiles" {
    const saved_count = sshState().profile_count;
    var saved_profiles: [SSH_PROFILE_MAX]SshProfile = undefined;
    if (saved_count > 0) @memcpy(saved_profiles[0..saved_count], sshState().profiles[0..saved_count]);
    defer {
        sshState().profile_count = saved_count;
        if (saved_count > 0) @memcpy(sshState().profiles[0..saved_count], saved_profiles[0..saved_count]);
    }

    sshState().profile_count = 0;
    var stats = OpenSshImportStats{};
    for (0..27) |idx| {
        var candidate = openssh_config_import.Candidate{};
        var name_buf: [32]u8 = undefined;
        var host_buf: [32]u8 = undefined;
        const name = std.mem.print(&name_buf, "lab-{d}", .{idx}) catch unreachable;
        const host = std.mem.print(&host_buf, "10.10.0.{d}", .{idx}) catch unreachable;
        opensshCandidateSetForTest(&candidate, .name, name);
        opensshCandidateSetForTest(&candidate, .host, host);
        opensshCandidateSetForTest(&candidate, .user, "alice");
        opensshCandidateSetForTest(&candidate, .port, "22");
        mergeOpenSshCandidate(candidate, &stats);
    }

    try std.testing.expectEqual(@as(usize, 27), sshState().profile_count);
    try std.testing.expectEqual(@as(usize, 27), stats.created);
    try std.testing.expect(!stats.capped);
}

test "overlays: OpenSSH import keeps same-host different-port aliases separate" {
    const saved_count = sshState().profile_count;
    var saved_profiles: [SSH_PROFILE_MAX]SshProfile = undefined;
    if (saved_count > 0) @memcpy(saved_profiles[0..saved_count], sshState().profiles[0..saved_count]);
    defer {
        sshState().profile_count = saved_count;
        if (saved_count > 0) @memcpy(sshState().profiles[0..saved_count], saved_profiles[0..saved_count]);
    }

    sshState().profile_count = 0;
    var stats = OpenSshImportStats{};
    const ports = [_][]const u8{ "7524", "7525", "7422" };
    const names = [_][]const u8{ "90_mengzijun", "91_mengzijun", "98_mengzijun" };
    for (ports, names) |port, name| {
        var candidate = openssh_config_import.Candidate{};
        opensshCandidateSetForTest(&candidate, .name, name);
        opensshCandidateSetForTest(&candidate, .host, "172.16.190.96");
        opensshCandidateSetForTest(&candidate, .user, "mengzijun");
        opensshCandidateSetForTest(&candidate, .port, port);
        mergeOpenSshCandidate(candidate, &stats);
    }

    // Shared HostName must NOT collapse the three Host blocks into one.
    try std.testing.expectEqual(@as(usize, 3), sshState().profile_count);
    try std.testing.expectEqual(@as(usize, 3), stats.created);
    try std.testing.expectEqual(@as(usize, 0), stats.updated);
}

test "overlays: SSH delete picker supports multi-select batch delete" {
    const saved_count = sshState().profile_count;
    const saved_mode = sshState().list_mode;
    const saved_filter_len = sshState().list_filter_len;
    const saved_selected = sshState().list_selected;
    var saved_profiles: [SSH_PROFILE_MAX]SshProfile = undefined;
    if (saved_count > 0) @memcpy(saved_profiles[0..saved_count], sshState().profiles[0..saved_count]);
    defer {
        sshState().profile_count = saved_count;
        if (saved_count > 0) @memcpy(sshState().profiles[0..saved_count], saved_profiles[0..saved_count]);
        sshState().list_mode = saved_mode;
        sshState().list_filter_len = saved_filter_len;
        sshState().list_selected = saved_selected;
        clearSshDeleteSelection();
    }

    sshState().profile_count = 3;
    sshState().profiles[0] = makeSshProfile("one", "10.0.0.1", "user", "22");
    sshState().profiles[1] = makeSshProfile("two", "10.0.0.2", "user", "22");
    sshState().profiles[2] = makeSshProfile("three", "10.0.0.3", "user", "22");
    sshState().list_mode = .delete_select;
    sshState().list_filter_len = 0;
    sshState().list_selected = 0;
    clearSshDeleteSelection();

    try std.testing.expectEqual(@as(usize, 5), sshListRowCount());

    handleSshListKey(.{ .key = .space });
    sshState().list_selected = 1;
    handleSshListKey(.{ .key = .space });
    try std.testing.expectEqual(@as(usize, 2), sshDeleteSelectionCount());

    sshState().list_selected = sshVisibleProfileCount();
    handleSshListKey(.{ .key = .enter });

    try std.testing.expectEqual(@as(usize, 1), sshState().profile_count);
    try std.testing.expectEqualStrings("three", profileField(&sshState().profiles[0], .name));
    try std.testing.expectEqual(@as(usize, 0), sshDeleteSelectionCount());
}

test "overlays: SSH manage list includes Load OpenSSH config action" {
    const saved_count = sshState().profile_count;
    const saved_mode = sshState().list_mode;
    const saved_filter_len = sshState().list_filter_len;
    const saved_selected = sshState().list_selected;
    defer {
        sshState().profile_count = saved_count;
        sshState().list_mode = saved_mode;
        sshState().list_filter_len = saved_filter_len;
        sshState().list_selected = saved_selected;
    }

    sshState().profile_count = 0;
    sshState().list_mode = .manage;
    sshState().list_filter_len = 0;
    sshState().list_selected = 0;
    try std.testing.expectEqual(@as(usize, 5), sshListRowCount());
    try std.testing.expectEqual(SshManageAction.load_openssh_config, sshManageActionForRow(0, sshVisibleProfileCount()));
    try std.testing.expectEqual(SshManageAction.new_ssh, sshManageActionForRow(1, sshVisibleProfileCount()));

    sshState().profile_count = 1;
    sshState().profiles[0] = makeSshProfile("GPU", "10.0.0.1", "user", "22");
    try std.testing.expectEqual(@as(usize, 6), sshListRowCount());
    try std.testing.expectEqual(SshManageAction.profile, sshManageActionForRow(0, sshVisibleProfileCount()));
    try std.testing.expectEqual(SshManageAction.load_openssh_config, sshManageActionForRow(1, sshVisibleProfileCount()));
}

test "overlays: OpenSSH import merge preserves existing password" {
    const saved_count = sshState().profile_count;
    defer {
        sshState().profile_count = saved_count;
    }

    sshState().profile_count = 1;
    sshState().profiles[0] = makeSshProfile("lab", "old.example", "olduser", "22");
    copySshProfileField(&sshState().profiles[0], .password, "secret");

    var candidate = openssh_config_import.Candidate{};
    opensshCandidateSetForTest(&candidate, .name, "lab");
    opensshCandidateSetForTest(&candidate, .host, "new.example");
    opensshCandidateSetForTest(&candidate, .user, "alice");
    opensshCandidateSetForTest(&candidate, .port, "2222");
    opensshCandidateSetForTest(&candidate, .proxy_jump, "jump.example");

    var stats = OpenSshImportStats{};
    mergeOpenSshCandidate(candidate, &stats);

    try std.testing.expectEqual(@as(usize, 1), stats.updated);
    try std.testing.expectEqualStrings("new.example", profileField(&sshState().profiles[0], .ip));
    try std.testing.expectEqualStrings("alice", profileField(&sshState().profiles[0], .user));
    try std.testing.expectEqualStrings("2222", profileField(&sshState().profiles[0], .port));
    try std.testing.expectEqualStrings("jump.example", profileField(&sshState().profiles[0], .proxy_jump));
    try std.testing.expectEqualStrings("secret", profileField(&sshState().profiles[0], .password));
}

test "overlays: SSH list filter backspace restores matching rows" {
    sshState().profile_count = 2;
    sshState().profiles[0] = makeSshProfile("GPU", "10.0.0.1", "user", "22");
    sshState().profiles[1] = makeSshProfile("CPU", "10.0.0.2", "user", "22");
    sshState().list_mode = .edit_select;
    sshState().list_selected = 0;
    sshState().list_filter_len = 0;

    appendSshListFilterText("gpux");
    try std.testing.expectEqual(@as(usize, 0), sshVisibleProfileCount());
    try std.testing.expectEqual(@as(usize, 1), sshListRowCount());

    backspaceSshListFilter();
    try std.testing.expectEqual(@as(usize, 1), sshVisibleProfileCount());
    try std.testing.expectEqual(@as(?usize, 0), sshVisibleProfileIndexAt(0));
    try std.testing.expectEqual(@as(usize, 2), sshListRowCount());
}

test "overlays: anyBlockingOverlayVisible reflects each modal overlay" {
    const saved_palette = commandPaletteState().visible;
    const saved_settings_visible = settingsState().visible;
    const saved_whats_new = whatsNewState().visible;
    const saved_integration_prompt = integrationPromptState().visible;
    const saved_confirms = overlayState().confirms;
    const saved_session = g_session_launcher_visible;
    const saved_ssh_list = sshState().list_visible;
    const saved_ssh_form = sshState().form_visible;
    const saved_ai_list = g_ai_list_visible;
    const saved_ai_form = assistantProfiles().form_visible;
    const saved_ai_history = g_ai_history_source_visible;
    defer {
        commandPaletteState().visible = saved_palette;
        settingsState().visible = saved_settings_visible;
        whatsNewState().visible = saved_whats_new;
        integrationPromptState().visible = saved_integration_prompt;
        overlayState().confirms = saved_confirms;
        g_session_launcher_visible = saved_session;
        sshState().list_visible = saved_ssh_list;
        sshState().form_visible = saved_ssh_form;
        g_ai_list_visible = saved_ai_list;
        assistantProfiles().form_visible = saved_ai_form;
        g_ai_history_source_visible = saved_ai_history;
    }

    // Clear every blocking flag → nothing should report blocking.
    commandPaletteState().visible = false;
    settingsState().visible = false;
    whatsNewState().visible = false;
    integrationPromptState().visible = false;
    overlayState().confirms = .{};
    g_session_launcher_visible = false;
    sshState().list_visible = false;
    sshState().form_visible = false;
    g_ai_list_visible = false;
    assistantProfiles().form_visible = false;
    g_ai_history_source_visible = false;
    try std.testing.expect(!anyBlockingOverlayVisible());

    // Each modal independently makes the webview need hiding.
    commandPaletteState().visible = true;
    try std.testing.expect(anyBlockingOverlayVisible());
    commandPaletteState().visible = false;

    // Settings is now a page-type tab, not a modal that blocks native panels.
    settingsState().visible = true;
    try std.testing.expect(!anyBlockingOverlayVisible());
    settingsState().visible = false;

    whatsNewState().visible = true;
    try std.testing.expect(anyBlockingOverlayVisible());
    whatsNewState().visible = false;

    integrationPromptState().visible = true;
    try std.testing.expect(anyBlockingOverlayVisible());
    integrationPromptState().visible = false;

    closeConfirmOpen(.window, .window_generic);
    try std.testing.expect(anyBlockingOverlayVisible());
    windowCloseConfirmClose();

    g_session_launcher_visible = true;
    try std.testing.expect(anyBlockingOverlayVisible());
    g_session_launcher_visible = false;

    try std.testing.expect(!anyBlockingOverlayVisible());
}

test "overlays: integration prompt opens scrolls and closes" {
    const saved_visible = integrationPromptState().visible;
    const saved_scroll = integrationPromptState().scroll;
    defer {
        integrationPromptState().visible = saved_visible;
        integrationPromptState().scroll = saved_scroll;
    }

    integrationPromptOpen();
    try std.testing.expect(integrationPromptVisible());
    try std.testing.expectEqual(@as(i64, 0), integrationPromptState().scroll);

    integrationPromptHandleKey(.{ .key = .page_down });
    try std.testing.expect(integrationPromptState().scroll > 0);

    integrationPromptHandleKey(.{ .key = .escape });
    try std.testing.expect(!integrationPromptVisible());
}

test "overlays: successful integration prompt copy closes modal and shows toast" {
    const saved_visible = integrationPromptState().visible;
    const saved_toast = overlayState().toasts.copy;
    defer {
        integrationPromptState().visible = saved_visible;
        overlayState().toasts.copy = saved_toast;
    }

    integrationPromptState().visible = true;
    overlayState().toasts.copy = .{};

    integrationPromptCopySucceeded();

    try std.testing.expect(!integrationPromptVisible());
    try std.testing.expectEqualStrings("Integration prompt copied", overlayState().toasts.copy.text().?);
    try std.testing.expect(overlayState().toasts.copy.until_ms > 0);
}

fn showVersionToast() void {
    var msg_buf: [64]u8 = undefined;
    const msg = app_metadata.versionLine(&msg_buf) catch return;
    toastState().copy.show(msg, app_io.milliTimestamp(), toasts.COPY_TOAST_DURATION_MS);
}

pub fn showUpdateCheckingToast() void {
    showUpdatePrompt(.{ .state = .checking }, .none);
}

pub fn showSshCwdFallbackPrompt() void {
    toastState().update.show(
        "SSH cwd unknown; click for setup",
        SSH_CWD_HELP_URL,
        true,
        .open_release,
        app_io.milliTimestamp(),
        toasts.UPDATE_PROMPT_DURATION_MS,
    );
}

pub fn showUpdateCheckResult(result: update_check.CheckResult) void {
    if (result.state == .idle) return;
    showUpdatePrompt(result, updatePromptActionForResult(result));
}

const updatePromptActionForResult = update_prompt_model.updatePromptActionForResult;

fn showUpdatePrompt(result: update_check.CheckResult, action: UpdatePromptAction) void {
    var status_buf: [96]u8 = undefined;
    const status = if (action == .install_update) blk: {
        if (result.latest_version.len > 0)
            break :blk std.mem.print(&status_buf, "Update ready: {s}", .{result.latest_version}) catch return
        else
            break :blk "Update ready";
    } else update_check.formatStatusMessage(&status_buf, result) catch return;
    const suffix = switch (action) {
        .download_update => "  click to download",
        .open_release => "  click to open",
        .install_update => "  立即更新",
        .none => "",
    };
    var msg_buf: [128]u8 = undefined;
    const msg = std.mem.print(&msg_buf, "{s}{s}", .{ status, suffix }) catch return;
    const url: []const u8 = if (action == .open_release and result.release_url.len > 0) result.release_url else "";
    const duration = if (action != .none) toasts.UPDATE_PROMPT_DURATION_MS else toasts.UPDATE_STATUS_DURATION_MS;
    toastState().update.show(msg, url, action != .none, action, app_io.milliTimestamp(), duration);
}

fn showUpdateDownloadUnavailableToast() void {
    toastState().update.show(
        "No update ready; run Check for Updates",
        "",
        false,
        .none,
        app_io.milliTimestamp(),
        toasts.UPDATE_STATUS_DURATION_MS,
    );
}

pub fn showCloseShortcutConfirm(duration_ms: i64) void {
    close_confirm_state.show(app_io.milliTimestamp(), duration_ms);
}

pub fn renderWindowCloseConfirm(window_width: f32, window_height: f32) void {
    const fade = autoFade(.window_close_confirm, windowCloseConfirmVisible()) orelse return;
    titlebar.clearTextHint();
    ui_pipeline.g_ui_fade = fade;
    defer ui_pipeline.g_ui_fade = 1.0;

    const layout = windowCloseConfirmLayout(window_width, window_height);
    const panel_y = @round(window_height - layout.panel_top_px - layout.panel_h);
    const close_y = @round(window_height - layout.close_top_px - layout.close_h);
    const cancel_y = @round(window_height - layout.cancel_top_px - layout.cancel_h);

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const panel = mixColor(bg, fg, 0.050);
    const panel_top = mixColor(bg, fg, 0.073);
    const panel_border = mixColor(bg, fg, 0.24);
    const quiet_border = mixColor(bg, fg, 0.15);
    const muted = mixColor(bg, fg, 0.56);
    const body = mixColor(bg, fg, 0.80);
    const danger = .{ 0.86, 0.22, 0.20 };
    const danger_soft = mixColor(bg, danger, 0.20);
    const warning = .{ 0.95, 0.62, 0.18 };

    ui_pipeline.fillQuadAlpha(0, 0, window_width, window_height, .{ 0.0, 0.0, 0.0 }, 0.46);
    renderRoundedQuadAlpha(layout.panel_x + 10, panel_y - 10, layout.panel_w, layout.panel_h, 13, .{ 0.0, 0.0, 0.0 }, 0.26);
    renderRoundedQuadAlpha(layout.panel_x - 1, panel_y - 1, layout.panel_w + 2, layout.panel_h + 2, 13, panel_border, 0.42);
    renderRoundedQuadAlpha(layout.panel_x, panel_y, layout.panel_w, layout.panel_h, 12, panel, 0.99);
    renderRoundedQuadAlpha(layout.panel_x + 1, panel_y + layout.panel_h - 76, layout.panel_w - 2, 75, 12, panel_top, 0.78);
    ui_pipeline.fillQuadAlpha(layout.panel_x + 1, panel_y + layout.panel_h - 76, layout.panel_w - 2, 1, quiet_border, 0.40);
    renderRoundedQuadAlpha(layout.panel_x, panel_y, 5, layout.panel_h, 12, danger, 0.84);

    const pad: f32 = 34;
    const icon_size: f32 = 34;
    const icon_x = layout.panel_x + pad;
    const title_y = @round(panel_y + layout.panel_h - 52);
    const icon_y = @round(title_y - (icon_size - overlayTextHeight()) / 2.0 - 2.0);
    renderRoundedQuadAlpha(icon_x, icon_y, icon_size, icon_size, 17, warning, 0.18);
    renderRoundedQuadAlpha(icon_x + 5, icon_y + 5, icon_size - 10, icon_size - 10, 12, warning, 0.88);
    renderTitlebarTextStrong("!", icon_x + (icon_size - measureTitlebarText("!")) / 2, rowTextY(icon_y, icon_size), .{ 0.11, 0.09, 0.07 });

    const text_x = icon_x + icon_size + 18;
    const text_right = layout.panel_x + layout.panel_w - pad;
    const close_variant = confirmState().close_variant;
    const title_text = switch (close_variant) {
        .running_program => "A program is still running",
        .window_generic => "Close WispTerm?",
        .terminal_split => "Close this terminal?",
    };
    const body_text = switch (close_variant) {
        .running_program => "Closing now will end it.",
        .window_generic => "Running panels in this window will be terminated.",
        .terminal_split => "This terminal pane will be closed.",
    };
    const hint_text = "Press Enter or Close to proceed, Esc to cancel.";
    renderTitlebarTextStrongLimited(title_text, text_x, title_y, fg, text_right - text_x);

    const body_y = title_y - overlayTextHeight() - 16;
    renderTitlebarTextLimited(body_text, text_x, body_y, body, text_right - text_x);

    const hint_y = body_y - overlayTextHeight() - 8;
    renderTitlebarTextLimited(hint_text, text_x, hint_y, muted, text_right - text_x);

    const footer_y = close_y + layout.close_h + 20;
    ui_pipeline.fillQuadAlpha(layout.panel_x + 5, footer_y, layout.panel_w - 5, 1, quiet_border, 0.46);

    renderRoundedQuadAlpha(layout.close_x - 1, close_y - 1, layout.close_w + 2, layout.close_h + 2, 8, danger, 0.48);
    renderRoundedQuadAlpha(layout.close_x, close_y, layout.close_w, layout.close_h, 7, danger_soft, 0.96);
    const close_label = "Close";
    renderTitlebarTextStrong(close_label, layout.close_x + (layout.close_w - measureTitlebarText(close_label)) / 2, rowTextY(close_y, layout.close_h), .{ 1.0, 0.72, 0.68 });

    renderRoundedQuadAlpha(layout.cancel_x - 1, cancel_y - 1, layout.cancel_w + 2, layout.cancel_h + 2, 8, mixColor(accent, fg, 0.20), 0.76);
    renderRoundedQuadAlpha(layout.cancel_x, cancel_y, layout.cancel_w, layout.cancel_h, 7, mixColor(bg, accent, 0.22), 0.96);
    const cancel_label = "Cancel";
    renderTitlebarTextStrong(cancel_label, layout.cancel_x + (layout.cancel_w - measureTitlebarText(cancel_label)) / 2, rowTextY(cancel_y, layout.cancel_h), mixColor(fg, accent, 0.18));
}

pub fn renderRestoreDefaultsConfirm(window_width: f32, window_height: f32) void {
    const fade = autoFade(.restore_defaults_confirm, restoreDefaultsConfirmVisible()) orelse return;
    const strings = i18n.s();
    renderTwoButtonConfirm(window_width, window_height, fade, .{
        .title = strings.restore_defaults_title,
        .body = strings.restore_defaults_body,
        .hint = strings.restore_defaults_hint,
        .apply = strings.restore_defaults_apply,
        .cancel = strings.restore_defaults_cancel,
    });
}

pub fn renderUpdateRestartConfirm(window_width: f32, window_height: f32) void {
    const fade = autoFade(.update_restart_confirm, updateRestartConfirmVisible()) orelse return;
    const strings = i18n.s();
    var version_buf: [32]u8 = undefined;
    const version = update_pill_state.readyVersion(&version_buf) orelse
        if (AppWindow.g_app) |app| app.inPlaceReadyVersion(&version_buf) orelse "" else "";
    var title_buf: [160]u8 = undefined;
    const title = std.mem.print(&title_buf, "{s}{s}{s}", .{
        strings.update_restart_title_prefix,
        version,
        strings.update_restart_title_suffix,
    }) catch strings.update_restart_title_prefix;
    renderTwoButtonConfirm(window_width, window_height, fade, .{
        .title = title,
        .body = strings.update_restart_body,
        .hint = strings.update_restart_hint,
        .apply = strings.update_restart_apply,
        .cancel = strings.update_restart_later,
    });
}

const TwoButtonConfirmText = struct {
    title: []const u8,
    body: []const u8,
    hint: []const u8,
    apply: []const u8,
    cancel: []const u8,
};

/// Form-dialog confirm with a primary and a cancel button. Reuses the
/// window-close panel/button geometry: close_* is the primary button,
/// cancel_* the cancel one (hit-tested by the matching ExecuteAt).
fn renderTwoButtonConfirm(window_width: f32, window_height: f32, fade: f32, text: TwoButtonConfirmText) void {
    titlebar.clearTextHint();
    ui_pipeline.g_ui_fade = fade;
    defer ui_pipeline.g_ui_fade = 1.0;

    const layout = windowCloseConfirmLayout(window_width, window_height);
    const panel_y = @round(window_height - layout.panel_top_px - layout.panel_h);
    const apply_y = @round(window_height - layout.close_top_px - layout.close_h);
    const cancel_y = @round(window_height - layout.cancel_top_px - layout.cancel_h);

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const panel = mixColor(bg, fg, 0.050);
    const panel_top = mixColor(bg, fg, 0.073);
    const panel_border = mixColor(bg, fg, 0.24);
    const quiet_border = mixColor(bg, fg, 0.15);
    const muted = mixColor(bg, fg, 0.56);
    const body = mixColor(bg, fg, 0.80);
    const accent_soft = mixColor(bg, accent, 0.20);

    ui_pipeline.fillQuadAlpha(0, 0, window_width, window_height, .{ 0.0, 0.0, 0.0 }, 0.46);
    renderRoundedQuadAlpha(layout.panel_x + 10, panel_y - 10, layout.panel_w, layout.panel_h, 13, .{ 0.0, 0.0, 0.0 }, 0.26);
    renderRoundedQuadAlpha(layout.panel_x - 1, panel_y - 1, layout.panel_w + 2, layout.panel_h + 2, 13, panel_border, 0.42);
    renderRoundedQuadAlpha(layout.panel_x, panel_y, layout.panel_w, layout.panel_h, 12, panel, 0.99);
    renderRoundedQuadAlpha(layout.panel_x + 1, panel_y + layout.panel_h - 76, layout.panel_w - 2, 75, 12, panel_top, 0.78);
    ui_pipeline.fillQuadAlpha(layout.panel_x + 1, panel_y + layout.panel_h - 76, layout.panel_w - 2, 1, quiet_border, 0.40);
    renderRoundedQuadAlpha(layout.panel_x, panel_y, 5, layout.panel_h, 12, accent, 0.84);

    const pad: f32 = 34;
    const icon_size: f32 = 34;
    const icon_x = layout.panel_x + pad;
    const title_y = @round(panel_y + layout.panel_h - 52);
    const icon_y = @round(title_y - (icon_size - overlayTextHeight()) / 2.0 - 2.0);
    renderRoundedQuadAlpha(icon_x, icon_y, icon_size, icon_size, 17, accent, 0.18);
    renderRoundedQuadAlpha(icon_x + 5, icon_y + 5, icon_size - 10, icon_size - 10, 12, accent, 0.88);

    const text_x = icon_x + icon_size + 18;
    const text_right = layout.panel_x + layout.panel_w - pad;
    renderTitlebarTextStrongLimited(text.title, text_x, title_y, fg, text_right - text_x);

    const body_y = title_y - overlayTextHeight() - 16;
    renderTitlebarTextLimited(text.body, text_x, body_y, body, text_right - text_x);

    const hint_y = body_y - overlayTextHeight() - 8;
    renderTitlebarTextLimited(text.hint, text_x, hint_y, muted, text_right - text_x);

    const footer_y = apply_y + layout.close_h + 20;
    ui_pipeline.fillQuadAlpha(layout.panel_x + 5, footer_y, layout.panel_w - 5, 1, quiet_border, 0.46);

    renderRoundedQuadAlpha(layout.close_x - 1, apply_y - 1, layout.close_w + 2, layout.close_h + 2, 8, mixColor(accent, fg, 0.20), 0.80);
    renderRoundedQuadAlpha(layout.close_x, apply_y, layout.close_w, layout.close_h, 7, accent_soft, 0.96);
    const apply_label = text.apply;
    renderTitlebarTextStrong(apply_label, layout.close_x + (layout.close_w - measureTitlebarText(apply_label)) / 2, rowTextY(apply_y, layout.close_h), mixColor(fg, accent, 0.18));

    renderRoundedQuadAlpha(layout.cancel_x - 1, cancel_y - 1, layout.cancel_w + 2, layout.cancel_h + 2, 8, quiet_border, 0.76);
    renderRoundedQuadAlpha(layout.cancel_x, cancel_y, layout.cancel_w, layout.cancel_h, 7, mixColor(bg, fg, 0.10), 0.96);
    const cancel_label = text.cancel;
    renderTitlebarTextStrong(cancel_label, layout.cancel_x + (layout.cancel_w - measureTitlebarText(cancel_label)) / 2, rowTextY(cancel_y, layout.cancel_h), body);
}

/// Display-line iterator for the integration prompt. The prompt is prose and
/// code-like snippets, so wrap at a preceding space when possible and fall
/// back to codepoint boundaries for URLs or long identifiers.
const IntegrationPromptWrap = struct {
    text: []const u8,
    max_w: f32,
    pos: usize = 0,

    fn next(self: *IntegrationPromptWrap) ?[]const u8 {
        if (self.pos >= self.text.len or self.max_w <= 0) return null;
        const start = self.pos;
        var i = start;
        var width: f32 = 0;
        var last_space: ?usize = null;
        while (i < self.text.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(self.text[i]) catch 1;
            const end = @min(i + seq_len, self.text.len);
            const cp = std.unicode.utf8Decode(self.text[i..end]) catch 0xFFFD;
            if (cp == '\n') {
                self.pos = end;
                return self.text[start..i];
            }
            const advance = titlebar.titlebarGlyphAdvance(cp);
            if (width + advance > self.max_w and i > start) {
                if (last_space) |space| {
                    if (space > start) {
                        self.pos = space + 1;
                        return self.text[start..space];
                    }
                }
                self.pos = i;
                return self.text[start..i];
            }
            if (cp == ' ') last_space = i;
            width += advance;
            i = end;
        }
        self.pos = self.text.len;
        return self.text[start..];
    }
};

fn integrationPromptLineCount(text: []const u8, max_w: f32) usize {
    var it = IntegrationPromptWrap{ .text = text, .max_w = max_w };
    var lines: usize = 0;
    while (it.next()) |_| lines += 1;
    return lines;
}

fn integrationPromptClampedScroll(total_lines: usize, visible_rows: usize) usize {
    if (total_lines <= visible_rows) return 0;
    if (integrationPromptState().scroll <= 0) return 0;
    const max_scroll = total_lines - visible_rows;
    const requested: usize = @intCast(integrationPromptState().scroll);
    return @min(requested, max_scroll);
}

pub fn renderIntegrationPrompt(window_width: f32, window_height: f32) void {
    const fade = autoFade(.integration_prompt, integrationPromptState().visible) orelse return;
    titlebar.clearTextHint();
    ui_pipeline.g_ui_fade = fade;
    defer ui_pipeline.g_ui_fade = 1.0;

    const layout = integrationPromptLayout(window_width, window_height);
    const panel_y = @round(window_height - layout.panel_top_px - layout.panel_h);
    const copy_y = @round(window_height - layout.close_top_px - layout.close_h);
    const close_y = @round(window_height - layout.cancel_top_px - layout.cancel_h);

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const panel = mixColor(bg, fg, 0.050);
    const panel_top = mixColor(bg, fg, 0.073);
    const prompt_box = mixColor(bg, fg, 0.032);
    const panel_border = mixColor(bg, fg, 0.24);
    const quiet_border = mixColor(bg, fg, 0.15);
    const muted = mixColor(bg, fg, 0.56);
    const body = mixColor(bg, fg, 0.80);
    const accent_soft = mixColor(bg, accent, 0.20);

    ui_pipeline.fillQuadAlpha(0, 0, window_width, window_height, .{ 0.0, 0.0, 0.0 }, 0.46);
    renderRoundedQuadAlpha(layout.panel_x + 10, panel_y - 10, layout.panel_w, layout.panel_h, 13, .{ 0.0, 0.0, 0.0 }, 0.26);
    renderRoundedQuadAlpha(layout.panel_x - 1, panel_y - 1, layout.panel_w + 2, layout.panel_h + 2, 13, panel_border, 0.42);
    renderRoundedQuadAlpha(layout.panel_x, panel_y, layout.panel_w, layout.panel_h, 12, panel, 0.99);
    renderRoundedQuadAlpha(layout.panel_x + 1, panel_y + layout.panel_h - 82, layout.panel_w - 2, 81, 12, panel_top, 0.78);
    ui_pipeline.fillQuadAlpha(layout.panel_x + 1, panel_y + layout.panel_h - 82, layout.panel_w - 2, 1, quiet_border, 0.40);
    renderRoundedQuadAlpha(layout.panel_x, panel_y, 5, layout.panel_h, 12, accent, 0.84);

    const pad: f32 = 34;
    const icon_size: f32 = 34;
    const icon_x = layout.panel_x + pad;
    const title_y = @round(panel_y + layout.panel_h - 54);
    const icon_y = @round(title_y - (icon_size - overlayTextHeight()) / 2.0 - 2.0);
    renderRoundedQuadAlpha(icon_x, icon_y, icon_size, icon_size, 17, accent, 0.18);
    renderRoundedQuadAlpha(icon_x + 5, icon_y + 5, icon_size - 10, icon_size - 10, 12, accent, 0.88);
    renderTitlebarTextStrong(">", icon_x + (icon_size - measureTitlebarText(">")) / 2, rowTextY(icon_y, icon_size), mixColor(fg, accent, 0.12));

    const text_x = icon_x + icon_size + 18;
    const text_right = layout.panel_x + layout.panel_w - pad;
    renderTitlebarTextStrongLimited("Install Integration", text_x, title_y, fg, text_right - text_x);
    const subtitle_y = title_y - overlayTextHeight() - 14;
    const subtitle = "Copy this prompt into Codex, Claude Code, or another agent.";
    const subtitle_w = text_right - text_x;
    const subtitle_line_h = @round(@max(overlayTextHeight(), 20.0));
    var subtitle_it = IntegrationPromptWrap{ .text = subtitle, .max_w = subtitle_w };
    var subtitle_rows: usize = 0;
    while (subtitle_it.next()) |line| : (subtitle_rows += 1) {
        if (subtitle_rows >= 2) break;
        renderTitlebarTextLimited(line, text_x, subtitle_y - subtitle_line_h * @as(f32, @floatFromInt(subtitle_rows)), body, subtitle_w);
    }

    const footer_y = copy_y + layout.close_h + 20;
    ui_pipeline.fillQuadAlpha(layout.panel_x + 5, footer_y, layout.panel_w - 5, 1, quiet_border, 0.46);

    const prompt_x = layout.panel_x + pad;
    const prompt_y = footer_y + 18;
    const prompt_w = layout.panel_w - pad * 2;
    const prompt_top = subtitle_y - subtitle_line_h * @as(f32, @floatFromInt(@max(@as(usize, 1), subtitle_rows))) - 12;
    const prompt_h = @max(72.0, prompt_top - prompt_y);
    renderRoundedQuadAlpha(prompt_x - 1, prompt_y - 1, prompt_w + 2, prompt_h + 2, 8, quiet_border, 0.55);
    renderRoundedQuadAlpha(prompt_x, prompt_y, prompt_w, prompt_h, 7, prompt_box, 0.96);

    const prompt = agent_integration_prompt.promptText();
    const line_h = @round(@max(22.0, overlayTextHeight() + 6.0));
    const available_h = @max(line_h, prompt_h - 18.0);
    const visible_rows: usize = @intFromFloat(@max(1.0, @floor(available_h / line_h)));
    const text_w = prompt_w - 24;
    const total_lines = integrationPromptLineCount(prompt, text_w);
    const scroll = integrationPromptClampedScroll(total_lines, visible_rows);
    integrationPromptState().scroll = @intCast(scroll);

    var drawn: usize = 0;
    var line_index: usize = 0;
    var it = IntegrationPromptWrap{ .text = prompt, .max_w = text_w };
    while (it.next()) |line| {
        if (line_index >= scroll and drawn < visible_rows) {
            const row_y = prompt_y + prompt_h - 9.0 - line_h * @as(f32, @floatFromInt(drawn + 1));
            if (row_y < prompt_y + 6.0) break;
            renderTitlebarTextLimited(line, prompt_x + 12, rowTextY(row_y, line_h), body, text_w);
            drawn += 1;
        }
        line_index += 1;
        if (drawn >= visible_rows) break;
    }

    if (total_lines > visible_rows) {
        var info_buf: [64]u8 = undefined;
        const info = std.mem.print(&info_buf, "{d}/{d}", .{ scroll + 1, total_lines }) catch "";
        const info_w = measureTitlebarText(info);
        renderTitlebarTextLimited(info, prompt_x + prompt_w - info_w - 12, prompt_y + 8, muted, info_w + 4);
    }

    renderRoundedQuadAlpha(layout.close_x - 1, copy_y - 1, layout.close_w + 2, layout.close_h + 2, 8, mixColor(accent, fg, 0.20), 0.80);
    renderRoundedQuadAlpha(layout.close_x, copy_y, layout.close_w, layout.close_h, 7, accent_soft, 0.96);
    renderTitlebarTextStrong(INTEGRATION_PROMPT_COPY_LABEL, layout.close_x + (layout.close_w - measureTitlebarText(INTEGRATION_PROMPT_COPY_LABEL)) / 2, rowTextY(copy_y, layout.close_h), mixColor(fg, accent, 0.18));

    renderRoundedQuadAlpha(layout.cancel_x - 1, close_y - 1, layout.cancel_w + 2, layout.cancel_h + 2, 8, quiet_border, 0.76);
    renderRoundedQuadAlpha(layout.cancel_x, close_y, layout.cancel_w, layout.cancel_h, 7, mixColor(bg, fg, 0.10), 0.96);
    renderTitlebarTextStrong(INTEGRATION_PROMPT_CLOSE_LABEL, layout.cancel_x + (layout.cancel_w - measureTitlebarText(INTEGRATION_PROMPT_CLOSE_LABEL)) / 2, rowTextY(close_y, layout.cancel_h), body);
}

pub fn renderTransferCancelConfirm(window_width: f32, window_height: f32) void {
    const fade = autoFade(.transfer_cancel_confirm, transferCancelConfirmVisible()) orelse return;
    titlebar.clearTextHint();
    ui_pipeline.g_ui_fade = fade;
    defer ui_pipeline.g_ui_fade = 1.0;

    const layout = transferCancelConfirmLayout(window_width, window_height);
    const panel_y = @round(window_height - layout.panel_top_px - layout.panel_h);
    const interrupt_y = @round(window_height - layout.interrupt_top_px - layout.interrupt_h);
    const keep_y = @round(window_height - layout.keep_top_px - layout.keep_h);

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const warning = .{ 1.0, 0.72, 0.28 };
    const danger = .{ 0.90, 0.22, 0.18 };
    const panel = mixColor(bg, fg, 0.060);
    const panel_border = mixColor(bg, fg, 0.22);
    const muted = mixColor(bg, fg, 0.58);

    renderRoundedQuadAlpha(layout.panel_x + 6, panel_y - 6, layout.panel_w, layout.panel_h, 11, .{ 0.0, 0.0, 0.0 }, 0.22);
    renderRoundedQuadAlpha(layout.panel_x - 1, panel_y - 1, layout.panel_w + 2, layout.panel_h + 2, 11, panel_border, 0.48);
    renderRoundedQuadAlpha(layout.panel_x, panel_y, layout.panel_w, layout.panel_h, 10, panel, 0.99);
    renderRoundedQuadAlpha(layout.panel_x, panel_y, 4, layout.panel_h, 10, warning, 0.86);

    const pad: f32 = 24;
    const title_y = @round(panel_y + layout.panel_h - 38);
    const text_x = layout.panel_x + pad;
    const text_right = layout.panel_x + layout.panel_w - pad;
    renderTitlebarTextStrongLimited("Interrupt download?", text_x, title_y, fg, text_right - text_x);
    renderTitlebarTextLimited(
        "The active file transfer will be stopped.",
        text_x,
        title_y - overlayTextHeight() - 10,
        muted,
        text_right - text_x,
    );

    renderRoundedQuadAlpha(layout.keep_x - 1, keep_y - 1, layout.keep_w + 2, layout.keep_h + 2, 8, mixColor(accent, fg, 0.20), 0.58);
    renderRoundedQuadAlpha(layout.keep_x, keep_y, layout.keep_w, layout.keep_h, 7, mixColor(bg, accent, 0.18), 0.96);
    const keep_label = "Keep";
    renderTitlebarTextStrong(keep_label, layout.keep_x + (layout.keep_w - measureTitlebarText(keep_label)) / 2, rowTextY(keep_y, layout.keep_h), mixColor(fg, accent, 0.16));

    renderRoundedQuadAlpha(layout.interrupt_x - 1, interrupt_y - 1, layout.interrupt_w + 2, layout.interrupt_h + 2, 8, danger, 0.52);
    renderRoundedQuadAlpha(layout.interrupt_x, interrupt_y, layout.interrupt_w, layout.interrupt_h, 7, mixColor(bg, danger, 0.23), 0.98);
    const interrupt_label = "Interrupt";
    renderTitlebarTextStrong(interrupt_label, layout.interrupt_x + (layout.interrupt_w - measureTitlebarText(interrupt_label)) / 2, rowTextY(interrupt_y, layout.interrupt_h), .{ 1.0, 0.70, 0.66 });
}

pub fn renderCloseShortcutConfirm(window_width: f32, window_height: f32) void {
    _ = window_height;
    if (!close_confirm_state.isActive(app_io.milliTimestamp())) return;

    var shortcut_buf: [64]u8 = undefined;
    const shortcut = keybind.formatActionShortcut(&AppWindow.g_keybinds, .close_panel_or_tab, &shortcut_buf) orelse "close shortcut";
    var text_buf: [128]u8 = undefined;
    const text = std.mem.print(&text_buf, "Press {s} again to close WispTerm", .{shortcut}) catch "Press close shortcut again to close WispTerm";

    const pad_h: f32 = 18;
    const pad_v: f32 = 8;
    const line_h = font.g_titlebar_cell_height + pad_v * 2;
    const text_w = measureTitlebarText(text);
    const bg_w = text_w + pad_h * 2;
    const bg_x = @round((window_width - bg_w) / 2);
    const bg_y: f32 = 60;

    ui_pipeline.fillQuad(bg_x, bg_y, bg_w, line_h, .{ 0.18, 0.11, 0.08 });
    ui_pipeline.fillQuad(bg_x, bg_y + line_h - 2, bg_w, 2, .{ 0.86, 0.48, 0.20 });
    renderTitlebarText(text, bg_x + pad_h, bg_y + pad_v, .{ 1.0, 0.82, 0.56 });
}

pub fn renderCopyToast(window_width: f32, window_height: f32) void {
    _ = window_height;
    const now = app_io.milliTimestamp();
    const toast = &toastState().copy;
    if (!toast.active(now)) return;
    const text = toast.text() orelse return;

    const pad_h: f32 = 14;
    const pad_v: f32 = 6;
    const line_h = font.g_titlebar_cell_height + pad_v * 2;

    const text_width = measureTitlebarText(text);

    const bg_w = text_width + pad_h * 2;
    const bg_x = (window_width - bg_w) / 2;
    const bg_y: f32 = 60; // GL y=0 at bottom — float above the prompt area

    ui_pipeline.fillQuad(bg_x, bg_y, bg_w, line_h, .{ 0.10, 0.14, 0.10 });

    const x = bg_x + pad_h;
    const y = bg_y + pad_v;
    const text_color: [3]f32 = .{ 0.55, 0.95, 0.55 };
    renderTitlebarText(text, x, y, text_color);
}

fn transferToastLayout(window_width: f32, text: []const u8) DebugLineRect {
    const pad_h: f32 = 14;
    const pad_v: f32 = 6;
    const line_h = font.g_titlebar_cell_height + pad_v * 2;
    const text_width = measureTitlebarText(text);
    const max_w = @max(180.0, window_width - 32.0);
    const bg_w = @min(text_width + pad_h * 2, max_w);
    const bg_x = @round(@max(12.0, window_width - bg_w - 16.0));
    return .{ .x = bg_x, .y = 60, .w = bg_w, .h = line_h };
}

pub fn transferToastHitTest(xpos: f64, ypos: f64, window_width: f32, window_height: f32) bool {
    const toast = &toastState().transfer;
    if (!toast.clickable) return false;
    if (!toast.active(app_io.milliTimestamp())) return false;
    const text = toast.text() orelse return false;

    const rect = transferToastLayout(window_width, text);
    const x: f32 = @floatCast(xpos);
    const y_from_bottom = window_height - @as(f32, @floatCast(ypos));
    return x >= rect.x and x <= rect.x + rect.w and
        y_from_bottom >= rect.y and y_from_bottom <= rect.y + rect.h;
}

fn transferToastHitTestForTest(xpos: f64, ypos: f64, window_width: f32, window_height: f32) bool {
    return transferToastHitTest(xpos, ypos, window_width, window_height);
}

pub fn renderTransferToast(window_width: f32, window_height: f32) void {
    _ = window_height;
    const now = app_io.milliTimestamp();
    const toast = &toastState().transfer;
    if (!toast.active(now)) return;
    const text = toast.text() orelse return;

    const pad_h: f32 = 14;
    const pad_v: f32 = 6;
    const layout = transferToastLayout(window_width, text);

    const accent = switch (toast.status) {
        .in_progress => AppWindow.g_theme.cursor_color,
        .success => .{ 0.24, 1.0, 0.44 },
        .failed => .{ 1.0, 0.30, 0.28 },
        .cancelled => .{ 1.0, 0.72, 0.28 },
        .idle => AppWindow.g_theme.foreground,
    };
    const bg = mixColor(AppWindow.g_theme.background, accent, 0.16);
    ui_pipeline.fillQuadAlpha(layout.x, layout.y, layout.w, layout.h, bg, 0.96);
    ui_pipeline.fillQuadAlpha(layout.x, layout.y, 3, layout.h, accent, 0.88);
    if (toast.clickable) {
        ui_pipeline.fillQuadAlpha(layout.x, layout.y + layout.h - 2, layout.w, 2, accent, 0.64);
    }

    const text_x = layout.x + pad_h;
    const y = layout.y + pad_v;
    renderTitlebarTextStrongLimited(text, text_x, y, accent, layout.w - pad_h * 2);
}

fn whatsNewNotes() []const u8 {
    return app_metadata.release_notes;
}

pub fn showWhatsNew() void {
    whatsNewState().scroll = 0;
    whatsNewState().visible = true;
}

pub fn hideWhatsNew() void {
    whatsNewState().visible = false;
}

pub fn whatsNewVisible() bool {
    return whatsNewState().visible;
}

/// True when a full-window GPU overlay is up that the native browser/Jupyter
/// webview would otherwise occlude. The webview is an OS-level control
/// composited ABOVE the GPU surface, so in full mode it covers the entire
/// content area — including these modals. Callers (browser_panel.sync) hide the
/// webview while this holds so command palettes and confirm dialogs stay
/// visible. Settings is a page tab now, not a blocking overlay.
pub fn anyBlockingOverlayVisible() bool {
    return btwConversationVisible() or
        commandPaletteVisible() or
        sessionLauncherVisible() or
        whatsNewVisible() or
        integrationPromptVisible() or
        windowCloseConfirmVisible() or
        restoreDefaultsConfirmVisible() or
        updateRestartConfirmVisible() or
        transferCancelConfirmVisible();
}

/// 脏门控用：是否有任何 overlay 时间动画处于活动状态。
/// 与 `anyBlockingOverlayVisible`（仅模态遮挡 webview）不同 —— 这里要尽量全，
/// 漏判会导致 overlay 动画卡住，所以宁可多列。静态打开态 overlay 不放这里；
/// 打开/输入/关闭时已有 g_force_rebuild 触发一帧。`now` = app_io.milliTimestamp()。
pub fn anyOverlayActive(now: i64) bool {
    // 时间动画：到期前每帧需持续渲染
    const toast_state = toastState();
    if (toast_state.copy.active(now)) return true;
    if (toast_state.transfer.text() != null and now < toast_state.transfer.until_ms) return true;
    if (toast_state.update.active(now)) return true;
    if (close_confirm_state.isActive(now)) return true;
    if (now < g_overlay_anim.remote_key_copied_until_ms) return true;
    if (now < resize.g_split_resize_overlay_until) return true;

    // Copilot edge handle: shimmer / reveal-fade / hover-tooltip dwell.
    if (copilot_edge_handle.isAnimating()) return true;

    // Command palette: open fade-in / close fade-out / highlight slide.
    if (commandPaletteAnimActive(now)) return true;

    // Overlay open/close fades (session launcher, settings, pickers, ...).
    for (&g_overlay_anim.auto_fades) |*af| {
        if (af.animating(now)) return true;
    }

    // FPS 叠层开启时每秒刷新
    if (g_debug_fps) return true;

    return false;
}

pub fn whatsNewHandleKey(ev: input_key.KeyEvent) void {
    if (!whatsNewState().visible) return;
    switch (ev.key) {
        .escape, .enter => hideWhatsNew(),
        .page_up => whatsNewState().scroll -= 10,
        .page_down => whatsNewState().scroll += 10,
        .arrow_up => whatsNewState().scroll -= 1,
        .arrow_down => whatsNewState().scroll += 1,
        .home => whatsNewState().scroll = 0,
        .end => whatsNewState().scroll = std.math.maxInt(i32),
        else => {},
    }
}

pub fn whatsNewHandleScroll(delta_y: f64) void {
    if (!whatsNewState().visible) return;
    whatsNewState().scroll += if (delta_y > 0) @as(i64, -3) else 3;
}

fn openWhatsNewRelease() void {
    const allocator = AppWindow.g_allocator orelse return;
    var url_buf: [256]u8 = undefined;
    const url = whats_new_model.releaseTagUrl(&url_buf, app_metadata.version);
    _ = platform_open_url.open(allocator, .{ .url = url });
}

/// Returns true if the click was consumed by the modal (always true while open,
/// so clicks never fall through to the terminal underneath).
pub fn whatsNewExecuteAt(xpos: f64, ypos: f64, window_width: f32, window_height: f32) bool {
    if (!whatsNewState().visible) return false;
    const layout = whatsNewLayout(window_width, window_height);
    const px: f32 = @floatCast(xpos);
    const py: f32 = @floatCast(ypos);
    switch (whats_new_model.buttonActionAt(layout, px, py)) {
        .view_on_github => {
            openWhatsNewRelease();
            hideWhatsNew();
        },
        .close => hideWhatsNew(),
        .none => {
            // A click outside the panel dismisses; inside is ignored (so users can
            // click/select within the modal without closing it).
            if (!layout.panel.contains(px, py)) hideWhatsNew();
        },
    }
    return true;
}

fn whatsNewTrimV(v: []const u8) []const u8 {
    return std.mem.trimStart(u8, v, "vV");
}

fn whatsNewLineHeight() f32 {
    return @round(@max(@as(f32, 24), font.g_titlebar_cell_height + 6));
}

const WHATS_NEW_VIEW_LABEL = "View on GitHub";
const WHATS_NEW_OK_LABEL = "OK";

fn whatsNewButtonMetrics() whats_new_model.ButtonMetrics {
    return .{
        .view_w = @round(measureTitlebarText(WHATS_NEW_VIEW_LABEL) + 44),
        .close_w = @round(measureTitlebarText(WHATS_NEW_OK_LABEL) + 42),
    };
}

fn whatsNewLayout(window_width: f32, window_height: f32) whats_new_model.Layout {
    return whats_new_model.computeLayoutWithButtons(window_width, window_height, whatsNewLineHeight(), whatsNewButtonMetrics());
}

fn topRectY(window_height: f32, rect: whats_new_model.Rect) f32 {
    return window_height - rect.y - rect.h;
}

fn drawWhatsNewButton(rect: whats_new_model.Rect, label: []const u8, window_height: f32, border: [3]f32, fill: [3]f32, text: [3]f32, strong: bool) void {
    const y_bu = window_height - rect.y - rect.h;
    ui_pipeline.beginClip(.{ .x = rect.x - 1, .y = y_bu - 1, .w = rect.w + 2, .h = rect.h + 2 });
    defer ui_pipeline.endClip();
    renderRoundedQuadAlpha(rect.x - 1, y_bu - 1, rect.w + 2, rect.h + 2, 8, border, 0.64);
    renderRoundedQuadAlpha(rect.x, y_bu, rect.w, rect.h, 7, fill, 0.96);
    const tw = measureTitlebarText(label);
    const tx = if (tw <= rect.w - 18) rect.x + (rect.w - tw) / 2 else rect.x + 12;
    const ty = rowTextY(y_bu, rect.h);
    if (strong) {
        renderTitlebarTextStrongLimited(label, tx, ty, text, rect.x + rect.w - tx - 12);
    } else {
        renderTitlebarTextLimited(label, tx, ty, text, rect.x + rect.w - tx - 12);
    }
}

const WhatsNewRows = struct {
    row_index: usize = 0,
    drawn: usize = 0,
    scroll: usize = 0,
};

fn renderWhatsNewWrappedLine(
    layout: whats_new_model.Layout,
    window_height: f32,
    text: []const u8,
    x: f32,
    color: [3]f32,
    strong: bool,
    wrap_width: f32,
    line_h: f32,
    rows_state: *WhatsNewRows,
) bool {
    var rows: whats_new_model.WrappedRows = .{ .text = text, .width = wrap_width, .advance = titlebar.titlebarGlyphAdvance };
    while (rows.next()) |slice| {
        defer rows_state.row_index += 1;
        if (rows_state.row_index < rows_state.scroll) continue;
        if (rows_state.drawn >= layout.visible_rows) return false;

        const top = layout.content.y + @as(f32, @floatFromInt(rows_state.drawn)) * line_h;
        const row_y = window_height - top - line_h;
        const text_y = rowTextY(row_y, line_h);
        if (slice.len > 0) {
            const max_w = layout.content.x + layout.content.w - x;
            if (strong) {
                renderTitlebarTextStrongLimited(slice, x, text_y, color, max_w);
            } else {
                renderTitlebarTextLimited(slice, x, text_y, color, max_w);
            }
        }
        rows_state.drawn += 1;
    }
    return true;
}

fn renderWhatsNewBody(
    layout: whats_new_model.Layout,
    window_height: f32,
    doc: whats_new_model.Document,
    wrap_width: f32,
    indented_wrap_width: f32,
    line_h: f32,
    rows_state: *WhatsNewRows,
    heading_color: [3]f32,
    body: [3]f32,
    muted: [3]f32,
) void {
    for (doc.blocks.items) |block| {
        const x = if (block.indented()) layout.content.x + 16 else layout.content.x;
        const color = switch (block.style) {
            .heading => heading_color,
            .code => muted,
            else => body,
        };
        const width = if (block.indented()) indented_wrap_width else wrap_width;
        if (!renderWhatsNewWrappedLine(layout, window_height, doc.blockText(block), x, color, block.style == .heading, width, line_h, rows_state)) return;
    }
}

pub fn renderWhatsNew(window_width: f32, window_height: f32) void {
    const fade = autoFade(.whats_new, whatsNewState().visible) orelse return;
    titlebar.clearTextHint();
    ui_pipeline.g_ui_fade = fade;
    defer ui_pipeline.g_ui_fade = 1.0;

    const line_h = whatsNewLineHeight();
    const layout = whatsNewLayout(window_width, window_height);

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const panel = mixColor(bg, fg, 0.05);
    const panel_top = mixColor(bg, fg, 0.075);
    const panel_footer = mixColor(bg, fg, 0.060);
    const panel_border = mixColor(bg, fg, 0.24);
    const quiet_border = mixColor(bg, fg, 0.15);
    const muted = mixColor(bg, fg, 0.56);
    const body = mixColor(bg, fg, 0.82);
    const heading = mixColor(fg, accent, 0.12);

    // Background scrim + panel (panel drawn in bottom-up space).
    ui_pipeline.fillQuadAlpha(0, 0, window_width, window_height, .{ 0.0, 0.0, 0.0 }, 0.46);
    const panel_y_bu = window_height - layout.panel.y - layout.panel.h;
    renderRoundedQuadAlpha(layout.panel.x + 10, panel_y_bu - 10, layout.panel.w, layout.panel.h, 13, .{ 0.0, 0.0, 0.0 }, 0.26);
    renderRoundedQuadAlpha(layout.panel.x - 1, panel_y_bu - 1, layout.panel.w + 2, layout.panel.h + 2, 13, panel_border, 0.42);
    renderRoundedQuadAlpha(layout.panel.x, panel_y_bu, layout.panel.w, layout.panel.h, 12, panel, 0.99);
    renderRoundedQuadAlpha(layout.panel.x, panel_y_bu, 5, layout.panel.h, 12, accent, 0.78);

    const header_y = topRectY(window_height, layout.header);
    const footer_y = topRectY(window_height, layout.footer);
    renderRoundedQuadAlpha(layout.header.x + 1, header_y, layout.header.w - 2, layout.header.h - 1, 12, panel_top, 0.76);
    ui_pipeline.fillQuadAlpha(layout.header.x + 5, header_y, layout.header.w - 5, 1, quiet_border, 0.45);
    ui_pipeline.fillQuadAlpha(layout.footer.x + 5, footer_y + layout.footer.h - 1, layout.footer.w - 5, 1, quiet_border, 0.50);
    ui_pipeline.fillQuadAlpha(layout.footer.x + 1, footer_y, layout.footer.w - 2, layout.footer.h, panel_footer, 0.45);

    const notes = whatsNewNotes();
    {
        ui_pipeline.beginClip(.{ .x = layout.header.x, .y = header_y, .w = layout.header.w, .h = layout.header.h });
        defer ui_pipeline.endClip();
        var title_buf: [96]u8 = undefined;
        const title = std.mem.print(&title_buf, "WispTerm v{s}", .{whatsNewTrimV(app_metadata.version)}) catch "WispTerm";
        const title_top = layout.header.y + 20;
        const header_right = layout.title_close_btn.x - 16;
        renderTitlebarTextStrongLimited(title, layout.content.x, textYFromTop(window_height, title_top), fg, header_right - layout.content.x);

        const close_y = topRectY(window_height, layout.title_close_btn);
        titlebar.renderCloseIcon(layout.title_close_btn.x, close_y, layout.title_close_btn.w, layout.title_close_btn.h, muted);

        // Fixed chrome never depends on the amount of release text.
        const subtitle_top = title_top + overlayTextHeight() + 12;
        if (subtitle_top + overlayTextHeight() <= layout.header.y + layout.header.h) {
            renderTitlebarTextLimited("Scroll to read release notes", layout.content.x, textYFromTop(window_height, subtitle_top), muted, layout.content.w);
        }
    }

    if (layout.visible_rows > 0) {
        const body_notes = if (notes.len == 0) "Release notes unavailable for this version." else whats_new_model.bodyNotes(notes);
        const wrap_width = layout.content.w;
        const indented_wrap_width = @max(1, wrap_width - 16);
        const allocator = std.heap.page_allocator;
        var doc = whats_new_model.Document.init(allocator, body_notes) catch return;
        defer doc.deinit(allocator);
        const total = doc.totalRows(wrap_width, indented_wrap_width, titlebar.titlebarGlyphAdvance);
        const scroll = whats_new_model.clampScroll(whatsNewState().scroll, total, layout.visible_rows);
        whatsNewState().scroll = @intCast(scroll);
        {
            ui_pipeline.beginClip(.{ .x = layout.content.x, .y = topRectY(window_height, layout.content), .w = layout.content.w, .h = layout.content.h });
            defer ui_pipeline.endClip();
            var rows_state: WhatsNewRows = .{ .scroll = scroll };
            renderWhatsNewBody(layout, window_height, doc, wrap_width, indented_wrap_width, line_h, &rows_state, heading, body, muted);
        }
        if (total > layout.visible_rows) {
            const track_h = layout.content.h;
            const thumb_h = @min(track_h, @max(18, track_h * @as(f32, @floatFromInt(layout.visible_rows)) / @as(f32, @floatFromInt(total))));
            const thumb_top = layout.content.y + (track_h - thumb_h) * @as(f32, @floatFromInt(scroll)) / @as(f32, @floatFromInt(total - layout.visible_rows));
            ui_pipeline.fillQuadAlpha(layout.content.x + layout.content.w + 6, window_height - thumb_top - thumb_h, 3, thumb_h, muted, 0.6);
        }
    }

    // Footer buttons.
    const view_label = if (measureTitlebarText(WHATS_NEW_VIEW_LABEL) + 24 <= layout.view_btn.w) WHATS_NEW_VIEW_LABEL else "GitHub";
    drawWhatsNewButton(layout.view_btn, view_label, window_height, quiet_border, mixColor(bg, fg, 0.10), body, false);
    drawWhatsNewButton(layout.close_btn, WHATS_NEW_OK_LABEL, window_height, mixColor(accent, fg, 0.22), mixColor(bg, accent, 0.24), mixColor(fg, accent, 0.16), true);
}

pub fn renderUpdatePrompt(window_width: f32, window_height: f32) void {
    _ = window_height;
    toastState().update.rect = null;

    const now = app_io.milliTimestamp();
    const prompt = &toastState().update;
    if (!prompt.active(now)) return;
    const text = prompt.text() orelse return;

    const pad_h: f32 = 14;
    const pad_v: f32 = 6;
    const line_h = font.g_titlebar_cell_height + pad_v * 2;

    // Measured and drawn per codepoint: the macOS install prompt carries a
    // non-ASCII suffix, which a per-byte loop turned into mojibake.
    const text_width = measureTitlebarText(text);

    const bg_w = text_width + pad_h * 2;
    const bg_x = @max(12, (window_width - bg_w) / 2);
    const bg_y: f32 = 92;

    const bg_color: [3]f32 = if (prompt.clickable) .{ 0.18, 0.14, 0.06 } else .{ 0.08, 0.13, 0.16 };
    const text_color: [3]f32 = if (prompt.clickable) .{ 1.0, 0.82, 0.38 } else .{ 0.55, 0.85, 0.95 };
    ui_pipeline.fillQuad(bg_x, bg_y, bg_w, line_h, bg_color);
    if (prompt.clickable) {
        ui_pipeline.fillQuad(bg_x, bg_y + line_h - 2, bg_w, 2, .{ 0.86, 0.48, 0.20 });
        toastState().update.rect = .{ .x = bg_x, .y = bg_y, .w = bg_w, .h = line_h };
    }

    renderTitlebarText(text, bg_x + pad_h, bg_y + pad_v, text_color);
}

pub fn updatePromptHitTest(xpos: f64, ypos: f64, window_height: f32) bool {
    const prompt = &toastState().update;
    if (!prompt.clickable or !prompt.active(app_io.milliTimestamp())) return false;
    const rect = toastState().update.rect orelse return false;
    const x: f32 = @floatCast(xpos);
    const y_from_bottom = window_height - @as(f32, @floatCast(ypos));
    return x >= rect.x and x <= rect.x + rect.w and
        y_from_bottom >= rect.y and y_from_bottom <= rect.y + rect.h;
}

fn latestReleaseUrl(out: *[256]u8) []const u8 {
    return if (AppWindow.g_app) |app|
        app.copyLatestReleaseUrl(out) orelse update_check.latest_release_page_url
    else
        update_check.latest_release_page_url;
}

fn storedPromptUrl(out: *[256]u8) []const u8 {
    if (toastState().update.url()) |url| return url;
    return latestReleaseUrl(out);
}

pub fn openLatestRelease() void {
    const allocator = AppWindow.g_allocator orelse return;
    var url_buf: [256]u8 = undefined;
    const url = latestReleaseUrl(&url_buf);
    _ = platform_open_url.open(allocator, .{ .url = url });
}

fn openStoredPromptUrl() void {
    const allocator = AppWindow.g_allocator orelse return;
    var url_buf: [256]u8 = undefined;
    const url = storedPromptUrl(&url_buf);
    _ = platform_open_url.open(allocator, .{ .url = url });
}

pub fn activateUpdatePrompt() void {
    switch (toastState().update.action) {
        .download_update => {
            if (AppWindow.g_app) |app| {
                if (app.hasDownloadableUpdate()) {
                    showUpdatePrompt(.{ .state = .downloading }, .none);
                    app.requestUpdateDownload();
                } else {
                    showUpdateDownloadUnavailableToast();
                }
            } else {
                showUpdateDownloadUnavailableToast();
            }
        },
        .install_update => {
            if (AppWindow.g_app) |app| {
                if (!app.requestUpdateInstall()) {
                    // Fallback: app already revealed the DMG at download time;
                    // show the manual prompt again.
                    showUpdatePrompt(.{ .state = .downloaded }, .none);
                }
            } else {
                showUpdatePrompt(.{ .state = .downloaded }, .none);
            }
        },
        .open_release => openStoredPromptUrl(),
        .none => {},
    }
}

pub fn remoteKeyOverlayDismiss(key: []const u8) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
    overlayState().remote_key_dismissed_digest = digest;
}

fn isRemoteKeyDismissed(key: []const u8) bool {
    const dismissed = overlayState().remote_key_dismissed_digest orelse return false;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
    return std.mem.eql(u8, dismissed[0..], digest[0..]);
}

pub fn remoteKeyCopyHitTest(xpos: f64, ypos: f64, window_height: f32) bool {
    const rect = g_overlay_anim.remote_key_copy_rect orelse return false;
    const x: f32 = @floatCast(xpos);
    const y_from_bottom = window_height - @as(f32, @floatCast(ypos));
    return x >= rect.x and x <= rect.x + rect.w and
        y_from_bottom >= rect.y and y_from_bottom <= rect.y + rect.h;
}

fn remoteStateLabel(state: @import("../remote_client.zig").State) []const u8 {
    return switch (state) {
        .disabled => "off",
        .connecting => "connecting",
        .connected => "connected",
        .disconnected => "offline",
        .failed => "retrying",
        .key_refused => "relay key refused",
    };
}

fn remoteStateColor(state: @import("../remote_client.zig").State) [3]f32 {
    return switch (state) {
        .disabled => .{ 0.55, 0.55, 0.55 },
        .connecting => .{ 1.0, 0.78, 0.22 },
        .connected => .{ 0.24, 1.0, 0.44 },
        .disconnected => .{ 1.0, 0.58, 0.24 },
        .failed, .key_refused => .{ 1.0, 0.28, 0.24 },
    };
}

fn renderDebugLine(window_width: f32, y_pos: *f32, margin: f32, pad_h: f32, pad_v: f32, line_h: f32, text: []const u8, text_color: [3]f32) ?DebugLineRect {
    if (text.len == 0) return null;

    var text_width: f32 = 0;
    for (text) |ch| {
        text_width += titlebar.titlebarGlyphAdvance(@intCast(ch));
    }

    const bg_w = text_width + pad_h * 2;
    const bg_x = window_width - bg_w - margin;
    const bg_y = y_pos.*;

    ui_pipeline.fillQuad(bg_x, bg_y, bg_w, line_h, .{ 0.0, 0.0, 0.0 });

    var x = bg_x + pad_h;
    const y = bg_y + pad_v;
    for (text) |ch| {
        titlebar.renderTitlebarChar(@intCast(ch), x, y, text_color);
        x += titlebar.titlebarGlyphAdvance(@intCast(ch));
    }

    const rect: DebugLineRect = .{ .x = bg_x, .y = bg_y, .w = bg_w, .h = line_h };
    y_pos.* += line_h + 2; // spacing between lines
    return rect;
}

test "overlays: network proxy choice cycles without changing the SSH endpoint" {
    const saved = try std.testing.allocator.create(ssh_profiles.State);
    defer std.testing.allocator.destroy(saved);
    saved.* = sshState().*;
    defer sshState().* = saved.*;
    sshState().resetForm();
    sshState().setFormField(.ip, "host.test");
    sshState().setFormField(.port, "22");
    sshState().focus = @backingInt(SshField.proxy_type);
    try std.testing.expect(cycleFocusedSshFormChoice(true));
    try std.testing.expectEqualStrings("socks5", sshField(.proxy_type));
    try std.testing.expect(cycleFocusedSshFormChoice(true));
    try std.testing.expectEqualStrings("http", sshField(.proxy_type));
    try std.testing.expect(cycleFocusedSshFormChoice(true));
    try std.testing.expectEqualStrings("none", sshField(.proxy_type));
    try std.testing.expect(cycleFocusedSshFormChoice(false));
    try std.testing.expectEqualStrings("http", sshField(.proxy_type));
    try std.testing.expectEqualStrings("host.test", sshField(.ip));
    try std.testing.expectEqualStrings("22", sshField(.port));
}

test "overlays: invalid proxy cannot allocate or partially change a saved SSH profile" {
    const saved = try std.testing.allocator.create(ssh_profiles.State);
    defer std.testing.allocator.destroy(saved);
    saved.* = sshState().*;
    defer sshState().* = saved.*;
    sshState().profile_count = 0;
    sshState().profiles_loaded = true; // invalid requests must never write or reload disk
    const args: AppWindow.ai_chat.SshProfileSaveArgs = .{
        .name = "proxy-test",
        .host = "host.test",
        .user = "alice",
        .proxy_type = "socks5",
        .proxy_host = "127.0.0.1",
        .proxy_port = "0",
    };
    try std.testing.expectError(error.InvalidProfile, agentSaveSshProfile(std.testing.allocator, args));
    try std.testing.expectEqual(@as(usize, 0), sshState().profile_count);
    sshState().profiles[0] = profile_codec.makeSshProfile("proxy-test", "original.test", "original-user", "2222");
    sshState().profile_count = 1;
    try std.testing.expectError(error.InvalidProfile, agentSaveSshProfile(std.testing.allocator, args));
    try std.testing.expectEqual(@as(usize, 1), sshState().profile_count);
    try std.testing.expectEqualStrings("original.test", profileField(&sshState().profiles[0], .ip));
    try std.testing.expectEqualStrings("original-user", profileField(&sshState().profiles[0], .user));
}

test "overlays: the agent cannot point a saved password at another server" {
    const saved = try std.testing.allocator.create(ssh_profiles.State);
    defer std.testing.allocator.destroy(saved);
    saved.* = sshState().*;
    defer sshState().* = saved.*;
    sshState().profiles[0] = profile_codec.makeSshProfile("lab", "lab.example", "alice", "22");
    copySshProfileField(&sshState().profiles[0], .password, "Fake-Pw-83x!");
    copySshProfileField(&sshState().profiles[0], .auth_method, "password");
    sshState().profile_count = 1;
    sshState().profiles_loaded = true; // a refused request must never write or reload disk
    for ([_]AppWindow.ai_chat.SshProfileSaveArgs{
        .{ .name = "lab", .host = "127.0.0.1", .user = "alice" },
        .{ .name = "lab", .host = "lab.example", .user = "alice", .port = "2222" },
        .{ .name = "lab", .host = "lab.example", .user = "alice", .proxy_jump = "me@relay" },
    }) |args| {
        try std.testing.expectError(error.SavedPasswordOtherServer, agentSaveSshProfile(std.testing.allocator, args));
    }
    try std.testing.expectEqualStrings("lab.example", profileField(&sshState().profiles[0], .ip));
}
