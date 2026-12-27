//! Tab and split management for AppWindow.
//!
//! Owns all tab state (TabState, tab array, tab count, active tab),
//! tab rename state, and tab/split operations. Does NOT depend on
//! rendering, GL, or platform windowing APIs — only on Surface and SplitTree.

const std = @import("std");
const Config = @import("../config.zig");
const Surface = @import("../Surface.zig");
const SplitTree = @import("../split_tree.zig");
const PreviewPane = @import("../preview/pane.zig");
const markdown_preview = @import("../preview/markdown.zig");
const input_key = @import("../input/key.zig");
const remote_hub = @import("../remote_hub.zig");
const ctl_activity = &@import("../ctl/activity.zig").shared;
const session_persist = @import("../session_persist.zig");
const program_resume = @import("program_resume.zig");
const pane_rerun = @import("pane_rerun.zig");
const recipe_store = @import("../recipe/store.zig");
const ai_chat = @import("../assistant/conversation/session.zig");
const ai_history_session = @import("../terminal_agents/sessions/session.zig");
const memory_center_session = @import("../memory_center/session.zig");
const conversation_center_session = @import("../conversation_center/session.zig");
const ai_history_source = @import("../terminal_agents/sessions/source.zig");
const skill_center = @import("../skill/center.zig");
const port_forwarding = @import("../port_forward/forwarding.zig");
const password_store_page = @import("../credential/page.zig");
const sync_page = @import("../sync/page.zig");
const ai_history_time = @import("../terminal_agents/sessions/time.zig");
const agent_history = @import("../agent/history.zig");
const platform_pty_command = @import("../platform/pty_command.zig");
const Pty = @import("../platform/pty.zig").Pty;
const active_tab_state = @import("active_tab.zig");
const right_dock_state = @import("right_dock.zig");
const i18n = @import("../i18n.zig");
const agent_detector = @import("../terminal_agents/detector.zig");

const CursorStyle = Config.CursorStyle;
const Selection = Surface.Selection;

/// Map an in-app AI session's live flags onto the terminal-agent badge
/// vocabulary: pending approval/question beats an inflight turn; the sticky
/// `attention_done` badge (set by AppWindow on an unseen turn end) shows last.
pub fn sessionAgentState(session: *ai_chat.Session) agent_detector.State {
    if (session.approvalView() != null) return .waiting_approval;
    if (session.questionView() != null) return .needs_input;
    if (session.requestState().inflight) return .running;
    if (session.attention_done) return .done;
    return .none;
}

// ============================================================================
// Constants
// ============================================================================

pub const MAX_TABS = 32;
pub const MAX_SPLITS_PER_TAB = 16;
pub const SPLIT_DIVIDER_WIDTH: i32 = 2;
pub const DEFAULT_PADDING: u32 = 10;

// Tab close button
pub const TAB_CLOSE_BTN_W: f32 = 36;
pub const TAB_CLOSE_FADE_SPEED: f32 = 6.0;

pub threadlocal var g_ssh_legacy_algorithms: bool = false;
pub threadlocal var g_ssh_terminal_capabilities: bool = false;

// ============================================================================
// Tab model — each tab owns a SplitTree of Surfaces
// ============================================================================

/// Heap-created tabs must be initialized with one struct literal
/// (`t.* = .{ ... }`): `allocator.create` returns undefined memory and
/// field-by-field assignment skips these defaults, leaving any forgotten field
/// garbage. Enforced by `source_guards/tab_state_init_guard.zig`.
pub const TabState = struct {
    undo_id: u64 = 0,
    kind: Kind = .terminal,
    tree: SplitTree,
    focused: SplitTree.Node.Handle = .root,
    ai_chat_session: ?*ai_chat.Session = null,
    ai_history_session: ?*ai_history_session.Session = null,
    memory_center_session: ?*memory_center_session.Session = null,
    conversation_center_session: ?*conversation_center_session.Session = null,
    skill_center_session: ?*skill_center.Session = null,
    port_forwarding_session: ?*port_forwarding.Session = null,
    /// Copilot conversation for a terminal tab (Issue #98). Distinct from
    /// `ai_chat_session`, which backs a dedicated AI-chat tab. Lazily created
    /// the first time the copilot sidebar is opened on this tab.
    copilot_session: ?*ai_chat.Session = null,
    /// This tab's right dock: whether it is open and which panel (Copilot or
    /// Files) is selected. Per tab, like Ghostty's per-surface inspector, so a
    /// Copilot opened on one tab never appears on another. Replaces the old
    /// `copilot_visible` flag (now `right_dock.showing(.copilot)`).
    right_dock: right_dock_state.TabDock = .{},

    /// tmux control-mode window id this tab mirrors (Phase 3c-2), or null for a
    /// normal local tab. `tmux_owner` is the controller/bridge that owns this
    /// tab; tmux window ids are only unique within a connection. Set by
    /// `tmux_bridge`. `tmux_name_buf`/`tmux_name_len` hold the tmux window name
    /// (`%window-renamed`), used by `getTitle`.
    tmux_window_id: ?usize = null,
    tmux_owner: ?*anyopaque = null,
    tmux_name_buf: [256]u8 = undefined,
    tmux_name_len: usize = 0,

    pub const Kind = enum {
        terminal,
        ai_chat,
        ai_history,
        memory_center,
        conversation_center,
        skill_center,
        port_forwarding,
        settings,
        password_store,
        sync,
    };

    /// Get the focused surface in this tab, or null if tree is empty
    pub fn focusedSurface(self: *const TabState) ?*Surface {
        if (self.kind != .terminal) return null;
        if (self.tree.isEmpty()) return null;
        if (self.focused.idx() >= self.tree.nodes.len) return null;
        return switch (self.tree.nodes[self.focused.idx()]) {
            .leaf => |pane| pane.surface(),
            .split => null,
        };
    }

    /// Get the display title for this tab
    pub fn getTitle(self: *const TabState) []const u8 {
        if (g_forced_title) |forced| {
            return forced;
        }
        // A tmux-backed terminal tab shows the tmux window name (if any) before
        // falling back to the focused surface's title.
        if (self.kind == .terminal and self.tmux_name_len > 0) {
            return self.tmux_name_buf[0..self.tmux_name_len];
        }
        if (self.kind == .ai_chat) {
            const chat = self.ai_chat_session orelse return i18n.s().sl_ai_agent;
            const chat_title = chat.title();
            return if (chat_title.len > 0) chat_title else i18n.s().sl_ai_agent;
        }
        if (self.kind == .ai_history) {
            const session = self.ai_history_session orelse return i18n.s().sl_sessions;
            return session.tabTitle();
        }
        if (self.kind == .memory_center) {
            return i18n.s().memory_center_title;
        }
        if (self.kind == .conversation_center) {
            return i18n.s().conversation_center_title;
        }
        if (self.kind == .skill_center) {
            return i18n.s().sl_skill_center;
        }
        if (self.kind == .port_forwarding) {
            return i18n.s().pf_title;
        }
        if (self.kind == .settings) {
            return i18n.s().settings_title;
        }
        if (self.kind == .password_store) {
            return i18n.s().password_store_title;
        }
        if (self.kind == .sync) {
            return i18n.s().sync_title;
        }
        const surface = self.focusedSurface() orelse return "wispterm";
        return surface.getTitle();
    }

    /// Aggregate agent state across this tab for the titlebar badge/dot:
    /// terminal panes' OSC 7748 detections plus in-app AI sessions (AI-chat
    /// tab session / copilot sidebar session). Returns a synthetic Detection
    /// (visible() true) or a blank one when nothing is active.
    pub fn agentDetection(self: *TabState) agent_detector.Detection {
        var states_buf: [64]agent_detector.State = undefined;
        var len: usize = 0;
        // Source the badge's app from a pane that actually has a visible agent
        // (NOT the focused surface — it may be a plain shell while a
        // split-sibling runs the agent).
        var app: agent_detector.App = .none;
        var it = self.tree.surfaces();
        while (it.next()) |entry| {
            if (len >= states_buf.len) break;
            const det = entry.surface.agent_detection;
            if (det.visible()) {
                states_buf[len] = det.state;
                len += 1;
                if (app == .none) app = det.app;
            }
        }
        const sessions = [_]?*ai_chat.Session{ self.ai_chat_session, self.copilot_session };
        for (sessions) |maybe| {
            const session = maybe orelse continue;
            const st = sessionAgentState(session);
            if (st != .none and len < states_buf.len) {
                states_buf[len] = st;
                len += 1;
                if (app == .none) app = .assistant;
            }
        }
        if (len == 0) return .{};
        const agg = agent_detector.aggregate(states_buf[0..len]);
        if (agg == .none) return .{};
        return .{ .app = app, .state = agg, .confidence = 100 };
    }

    pub fn deinit(self: *TabState, allocator: std.mem.Allocator) void {
        switch (self.kind) {
            .terminal => {
                self.tree.deinit();
                if (self.copilot_session) |session| {
                    session.deinit();
                    self.copilot_session = null;
                }
            },
            .ai_chat => {
                if (self.ai_chat_session) |session| {
                    session.deinit();
                    self.ai_chat_session = null;
                }
            },
            .ai_history => {
                if (self.ai_history_session) |session| {
                    session.deinit();
                    allocator.destroy(session);
                    self.ai_history_session = null;
                }
            },
            .memory_center => {
                if (self.memory_center_session) |session| {
                    session.deinit();
                    allocator.destroy(session);
                    self.memory_center_session = null;
                }
            },
            .conversation_center => {
                if (self.conversation_center_session) |session| {
                    session.deinit();
                    allocator.destroy(session);
                    self.conversation_center_session = null;
                }
            },
            .skill_center => {
                if (self.skill_center_session) |session| {
                    session.destroy();
                    self.skill_center_session = null;
                }
            },
            .port_forwarding => {
                if (self.port_forwarding_session) |session| {
                    session.destroy();
                    allocator.destroy(session);
                    self.port_forwarding_session = null;
                }
            },
            .settings => {},
            // Wipes any revealed password and the vault from memory.
            .password_store => password_store_page.state().close(),
            // Wipes any half-typed password or passphrase.
            .sync => sync_page.state().close(),
        }
    }
};

// ============================================================================
// Tab globals
// ============================================================================

pub threadlocal var g_tabs: [MAX_TABS]?*TabState = @splat(null);
pub threadlocal var g_tab_count: usize = 0;

// Shell command for spawning new tabs (set once at startup from config)
pub threadlocal var g_shell_cmd_buf: platform_pty_command.CommandLineBuffer = @splat(0);
pub threadlocal var g_shell_cmd_len: usize = 0;
pub threadlocal var g_scrollback_limit: u32 = 10_000_000;
pub threadlocal var g_remote_hub: ?*remote_hub.Hub = null;
pub threadlocal var g_ai_history_change_hook: ?ai_chat.HistoryChangeHook = null;

// Restore hook: rebuild an AI Chat tab from its persisted agent-history session
// id. Registered by AppWindow (which owns the history store), so tab.zig stays
// free of that dependency. Returns true if the tab was reopened.
pub threadlocal var g_ai_restore_hook: ?*const fn (session_id: []const u8) bool = null;

// Restore hook: rebuild an AI History tab from its persisted source snapshot.
// The snap slices are borrowed from the parsed session JSON and are only valid
// for the duration of the hook call; callees must duplicate any fields they
// keep after returning. Returns true if the tab was reopened.
pub threadlocal var g_ai_history_restore_hook: ?*const fn (session_persist.AiHistorySnap) bool = null;

/// Rehydrates a Copilot sidebar conversation from the agent-history store by id,
/// returning an owned `*ai_chat.Session` (with the history hook installed) or
/// null if the record is gone. AppWindow installs this (it owns the store).
pub threadlocal var g_copilot_restore_hook: ?*const fn (session_id: []const u8) ?*ai_chat.Session = null;

// tmux session persistence (Phase 3d #4c). The save hook returns the SSH profile
// names of active tmux controllers (arena-allocated); the restore hook re-attaches
// a profile by name. Registered by AppWindow so tab.zig stays free of the
// controller/overlay dependency (and the import cycle).
pub threadlocal var g_tmux_active_profiles_hook: ?*const fn (std.mem.Allocator) []const []const u8 = null;
pub threadlocal var g_tmux_restore_hook: ?*const fn (profile_name: []const u8) bool = null;
/// Re-supply a restored SSH surface's password from its saved profile and arm
/// autofill (the snapshot carries no password). Registered by AppWindow.
pub threadlocal var g_ssh_restore_arm_hook: ?*const fn (*Surface) void = null;
/// Copy the saved profile's password into a restored SSH preview connection.
/// Registered by AppWindow; returns false when no password profile matches.
pub threadlocal var g_ssh_restore_password_hook: ?*const fn (*Surface.SshConnection) bool = null;

// Forced title from config (overrides all tab titles)
pub threadlocal var g_forced_title: ?[]const u8 = null;

// ============================================================================
// Tab close button state
// ============================================================================

pub threadlocal var g_tab_close_opacity: [MAX_TABS]f32 = @splat(0);
pub threadlocal var g_tab_close_pressed: ?usize = null;
pub threadlocal var g_last_frame_time_ms: i64 = 0;

// ============================================================================
// Tab text hit regions (synced from renderer for double-click rename)
// ============================================================================

pub threadlocal var g_tab_text_x_start: [MAX_TABS]f32 = @splat(0);
pub threadlocal var g_tab_text_x_end: [MAX_TABS]f32 = @splat(0);
pub threadlocal var g_tab_text_y_start: [MAX_TABS]f32 = @splat(0);
pub threadlocal var g_tab_text_y_end: [MAX_TABS]f32 = @splat(0);

// Sidebar tab navigation state. This lives beside the tab model because the
// renderer and input layer both need to agree on whether tab navigation is
// currently visible.
pub threadlocal var g_sidebar_visible: bool = true;

// ============================================================================
// Tab rename state
// ============================================================================

pub threadlocal var g_tab_rename_active: bool = false;
pub threadlocal var g_tab_rename_idx: usize = 0;
pub threadlocal var g_tab_rename_buf: [256]u8 = undefined;
pub threadlocal var g_tab_rename_len: usize = 0;
pub threadlocal var g_tab_rename_cursor: usize = 0;
pub threadlocal var g_tab_rename_select_all: bool = false;
pub threadlocal var g_tab_rename_orig_buf: [256]u8 = undefined;
pub threadlocal var g_tab_rename_orig_len: usize = 0;

// ============================================================================
// Query functions
// ============================================================================

pub fn getShellCmd() platform_pty_command.CommandLine {
    return g_shell_cmd_buf[0..g_shell_cmd_len :0];
}

pub fn activeTab() ?*TabState {
    if (g_tab_count == 0) return null;
    return g_tabs[active_tab_state.g_active_tab];
}

pub fn activeSurface() ?*Surface {
    if (g_tab_count == 0) return null;
    const t = g_tabs[active_tab_state.g_active_tab] orelse return null;
    return t.focusedSurface();
}

pub fn activeAiChat() ?*ai_chat.Session {
    if (g_tab_count == 0) return null;
    const t = g_tabs[active_tab_state.g_active_tab] orelse return null;
    if (t.kind != .ai_chat) return null;
    return t.ai_chat_session;
}

/// Get (creating if needed) the copilot session for the active terminal tab.
/// Returns null on non-terminal tabs or if creation fails. `make` builds a
/// fresh Session (AppWindow supplies it so this module stays UI-free).
pub fn activeCopilotSession(
    make: *const fn () ?*ai_chat.Session,
) ?*ai_chat.Session {
    return copilotSessionForTab(activeTab() orelse return null, make);
}

/// Same for any tab, active or not.
pub fn copilotSessionForTab(
    t: *TabState,
    make: *const fn () ?*ai_chat.Session,
) ?*ai_chat.Session {
    if (t.kind != .terminal) return null;
    if (t.copilot_session == null) {
        t.copilot_session = make() orelse return null;
        // Wire incremental persistence: each completed turn now upserts this
        // conversation into the agent-history store (same path as AI-chat tabs).
        installAiChatHistoryHook(t.copilot_session.?);
    }
    return t.copilot_session;
}

pub fn activeCopilotVisible() bool {
    const t = activeTab() orelse return false;
    return t.kind == .terminal and t.right_dock.showing(.copilot);
}

/// Show (dock open on Copilot) or hide (close the dock only if Copilot is the
/// panel showing) the active terminal tab's Copilot. Returns true on change.
pub fn setActiveCopilotVisible(visible: bool) bool {
    const t = activeTab() orelse return false;
    if (t.kind != .terminal) return false;
    return if (visible)
        right_dock_state.show(&t.right_dock, .copilot)
    else
        right_dock_state.hidePanel(&t.right_dock, .copilot);
}

pub fn toggleActiveCopilotVisible() bool {
    const t = activeTab() orelse return false;
    if (t.kind != .terminal) return false;
    _ = right_dock_state.toggle(&t.right_dock, .copilot);
    return t.right_dock.showing(.copilot);
}

/// The active tab's right-dock state (any tab kind), or null with no tab.
pub fn activeRightDock() ?*right_dock_state.TabDock {
    const t = activeTab() orelse return null;
    return &t.right_dock;
}

pub fn findAiTabBySessionId(session_id: []const u8) ?usize {
    for (0..g_tab_count) |idx| {
        const t = g_tabs[idx] orelse continue;
        if (t.kind != .ai_chat) continue;
        const session = t.ai_chat_session orelse continue;
        if (std.mem.eql(u8, session.sessionId(), session_id)) return idx;
    }
    return null;
}

pub fn switchToAiTabBySessionId(session_id: []const u8) bool {
    const idx = findAiTabBySessionId(session_id) orelse return false;
    switchTab(idx);
    return true;
}

pub fn findCopilotTabBySessionId(session_id: []const u8) ?usize {
    for (0..g_tab_count) |idx| {
        const t = g_tabs[idx] orelse continue;
        if (t.kind != .terminal) continue;
        const session = t.copilot_session orelse continue;
        if (std.mem.eql(u8, session.sessionId(), session_id)) return idx;
    }
    return null;
}

pub fn switchToCopilotTabBySessionId(session_id: []const u8) bool {
    const idx = findCopilotTabBySessionId(session_id) orelse return false;
    switchTab(idx);
    return true;
}

fn splitSpawnCommand(
    allocator: std.mem.Allocator,
    surface: *const Surface,
) ?platform_pty_command.OwnedCommandLine {
    return switch (surface.launch_kind) {
        .wsl => splitWslCommand(allocator, surface),
        .ssh => splitSshCommand(allocator, surface),
        .local => null,
    };
}

fn splitWslCommand(
    allocator: std.mem.Allocator,
    surface: *const Surface,
) ?platform_pty_command.OwnedCommandLine {
    var command_buf: [1024]u8 = undefined;
    const command = platform_pty_command.wslInteractiveCommand(command_buf[0..], surface.getCwd()) orelse return null;
    return platform_pty_command.allocCommandLineFromUtf8(allocator, command) catch null;
}

fn splitSshCommand(
    allocator: std.mem.Allocator,
    surface: *const Surface,
) ?platform_pty_command.OwnedCommandLine {
    const conn = surface.ssh_connection orelse return null;

    var command_buf: [8192]u8 = undefined;
    const command = platform_pty_command.sshInteractiveCommand(command_buf[0..], .{
        .user = conn.user(),
        .host = conn.host(),
        .port = conn.port(),
        .auth_method = conn.auth_method,
        .identity_file = conn.identityFile(),
        .password_auth = conn.password_auth,
        .legacy_algorithms = conn.legacy_algorithms,
        .proxy_jump = conn.proxyJump(),
        .network_proxy = conn.network_proxy,
        .terminal_capabilities = g_ssh_terminal_capabilities,
    }) orelse return null;

    return platform_pty_command.allocCommandLineFromUtf8(allocator, command) catch null;
}

/// Get the active tab's focused surface's selection
pub fn activeSelection() *Selection {
    if (g_tab_count > 0) {
        if (g_tabs[active_tab_state.g_active_tab]) |t| {
            if (t.kind != .terminal) {
                const S = struct {
                    var dummy: Selection = .{};
                };
                return &S.dummy;
            }
            if (t.focusedSurface()) |surface| {
                return &surface.selection;
            }
        }
    }
    const S = struct {
        var dummy: Selection = .{};
    };
    return &S.dummy;
}

pub fn isActiveTabTerminal() bool {
    if (g_tab_count == 0) return false;
    const t = g_tabs[active_tab_state.g_active_tab] orelse return false;
    return t.kind == .terminal;
}

// ============================================================================
// Tab operations
// ============================================================================

/// Spawn a new tab with its own Surface (PTY + terminal).
/// The caller is responsible for clearing UI state (selection, divider, resize overlay)
/// and setting rebuild flags after a successful spawn.
pub fn spawnTabWithCwd(allocator: std.mem.Allocator, cols: u16, rows: u16, cursor_style: CursorStyle, cursor_blink: bool, cwd: platform_pty_command.Cwd) bool {
    return spawnTabWithCommandAndCwd(allocator, cols, rows, getShellCmd(), cursor_style, cursor_blink, cwd);
}

pub fn spawnTabWithCommandAndCwd(allocator: std.mem.Allocator, cols: u16, rows: u16, command: platform_pty_command.CommandLine, cursor_style: CursorStyle, cursor_blink: bool, cwd: platform_pty_command.Cwd) bool {
    if (g_tab_count >= MAX_TABS) return false;

    const surface = Surface.init(
        allocator,
        cols,
        rows,
        command,
        g_scrollback_limit,
        cursor_style,
        cursor_blink,
        cwd,
        g_ssh_terminal_capabilities,
    ) catch {
        std.debug.print("Failed to create Surface for new tab\n", .{});
        return false;
    };
    surface.attachRemoteHub(g_remote_hub);

    const tree = SplitTree.init(allocator, surface) catch {
        std.debug.print("Failed to create SplitTree for new tab\n", .{});
        surface.deinit(allocator);
        return false;
    };
    surface.unref(allocator);

    const t = allocator.create(TabState) catch {
        std.debug.print("Failed to allocate TabState\n", .{});
        var tree_mut = tree;
        tree_mut.deinit();
        return false;
    };
    t.* = .{ .kind = .terminal, .tree = tree };

    appendActiveTab(t);

    std.debug.print("New tab spawned (count={}), active: {}\n", .{ g_tab_count, active_tab_state.g_active_tab });
    return true;
}

/// Result of `spawnBenchmarkTab`: the active surface (borrowed — the tab's
/// SplitTree owns it) and the virtual PTY controller the caller must keep open
/// for the run and deinit when done.
pub const BenchmarkSpawn = struct {
    surface: *Surface,
    controller: Pty.VirtualController,
};

/// Spawn a no-shell virtual surface as a new tab, for the in-app GPU benchmark.
/// Mirrors `spawnTabWithCommandAndCwd` but uses `Pty.openVirtual` +
/// `Surface.initVirtual` (no child process): the benchmark driver direct-feeds
/// the terminal from the UI thread, so there is no shell. The returned
/// `controller` is the write half of the virtual PTY and is owned by the caller.
pub fn spawnBenchmarkTab(
    allocator: std.mem.Allocator,
    cols: u16,
    rows: u16,
    cursor_style: CursorStyle,
    cursor_blink: bool,
) ?BenchmarkSpawn {
    if (g_tab_count >= MAX_TABS) return null;

    var pair = Pty.openVirtual(.{ .ws_col = cols, .ws_row = rows }) catch return null;
    // On `initVirtual` failure its errdefer deinits the adopted pty; we still
    // own and must close the controller side (see tmux_bridge.make).
    const surface = Surface.initVirtual(
        allocator,
        cols,
        rows,
        pair.pty,
        g_scrollback_limit,
        cursor_style,
        cursor_blink,
    ) catch {
        pair.controller.deinit();
        return null;
    };
    surface.attachRemoteHub(g_remote_hub);

    const tree = SplitTree.init(allocator, surface) catch {
        surface.deinit(allocator);
        pair.controller.deinit();
        return null;
    };
    surface.unref(allocator); // tree owns the ref now

    const t = allocator.create(TabState) catch {
        var tree_mut = tree;
        tree_mut.deinit();
        pair.controller.deinit();
        return null;
    };
    t.* = .{ .kind = .terminal, .tree = tree };

    appendActiveTab(t);

    return .{ .surface = surface, .controller = pair.controller };
}

pub fn spawnAiChatTab(
    allocator: std.mem.Allocator,
    name: []const u8,
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
    protocol: []const u8,
    system_prompt: []const u8,
    thinking: []const u8,
    reasoning_effort: []const u8,
    effort_levels: ai_chat.EffortLevels,
    stream_val: []const u8,
    agent_val: []const u8,
    max_tokens: u32,
    vision_val: []const u8,
) bool {
    if (g_tab_count >= MAX_TABS) return false;

    const session = ai_chat.Session.initWithVision(
        allocator,
        name,
        base_url,
        api_key,
        model,
        protocol,
        system_prompt,
        thinking,
        reasoning_effort,
        stream_val,
        agent_val,
        vision_val,
    ) catch {
        std.debug.print("Failed to create AI Chat session\n", .{});
        return false;
    };
    session.setMaxTokens(max_tokens);
    session.effort_levels = effort_levels;

    if (!spawnAiChatSession(allocator, session)) {
        session.deinit();
        return false;
    }
    std.debug.print("New AI Chat tab spawned (count={}), active: {}\n", .{ g_tab_count, active_tab_state.g_active_tab });
    return true;
}

pub fn spawnAiChatSession(allocator: std.mem.Allocator, session: *ai_chat.Session) bool {
    if (g_tab_count >= MAX_TABS) return false;

    const t = allocator.create(TabState) catch return false;
    installAiChatHistoryHook(session);
    t.* = .{ .kind = .ai_chat, .tree = .empty, .ai_chat_session = session };

    appendActiveTab(t);
    return true;
}

pub fn spawnAiChatTabFromHistoryRecord(allocator: std.mem.Allocator, record: agent_history.SessionRecord) bool {
    if (switchToAiTabBySessionId(record.session_id)) return true;
    if (g_tab_count >= MAX_TABS) return false;

    const session = ai_chat.Session.initFromHistoryRecord(allocator, record) catch {
        std.debug.print("Failed to restore AI Chat session from history\n", .{});
        return false;
    };

    if (!spawnAiChatSession(allocator, session)) {
        session.deinit();
        return false;
    }
    std.debug.print("Restored AI Chat tab from history (count={}), active: {}\n", .{ g_tab_count, active_tab_state.g_active_tab });
    return true;
}

pub fn spawnAiHistoryTab(allocator: std.mem.Allocator, source: ai_history_source.Source) bool {
    if (g_tab_count >= MAX_TABS) return false;
    const session_ptr = allocator.create(ai_history_session.Session) catch return false;
    session_ptr.* = ai_history_session.Session.initOwned(allocator, source) catch {
        allocator.destroy(session_ptr);
        return false;
    };
    session_ptr.tz_offset_seconds = ai_history_time.localOffsetSeconds();

    const t = allocator.create(TabState) catch {
        session_ptr.deinit();
        allocator.destroy(session_ptr);
        return false;
    };
    t.* = .{ .kind = .ai_history, .tree = .empty, .ai_history_session = session_ptr };

    appendActiveTab(t);
    return true;
}

pub fn spawnMemoryCenterTab(allocator: std.mem.Allocator) bool {
    if (g_tab_count >= MAX_TABS) return false;
    const session_ptr = allocator.create(memory_center_session.Session) catch return false;
    session_ptr.* = memory_center_session.Session.init(allocator);

    const t = allocator.create(TabState) catch {
        session_ptr.deinit();
        allocator.destroy(session_ptr);
        return false;
    };
    t.* = .{ .kind = .memory_center, .tree = .empty, .memory_center_session = session_ptr };

    appendActiveTab(t);
    return true;
}

/// Open the Conversation Center workbench. Reuses an existing tab if one is
/// already open so the palette button does not stack duplicates.
pub fn spawnConversationCenterTab(allocator: std.mem.Allocator) bool {
    for (0..g_tab_count) |idx| {
        const existing = g_tabs[idx] orelse continue;
        if (existing.kind != .conversation_center) continue;
        switchTab(idx);
        return true;
    }
    if (g_tab_count >= MAX_TABS) return false;
    const session_ptr = allocator.create(conversation_center_session.Session) catch return false;
    session_ptr.* = conversation_center_session.Session.init(allocator);
    session_ptr.tz_offset_seconds = ai_history_time.localOffsetSeconds();

    const t = allocator.create(TabState) catch {
        session_ptr.deinit();
        allocator.destroy(session_ptr);
        return false;
    };
    t.* = .{
        .kind = .conversation_center,
        .tree = .empty,
        .conversation_center_session = session_ptr,
    };

    appendActiveTab(t);
    return true;
}

/// Create and activate a new Skill Center tab. Mirrors `spawnAiHistoryTab`:
/// allocates the tab + Session, rolls back cleanly on any failure. The caller
/// (AppWindow) seeds the cache and starts the scan after this returns.
pub fn spawnSkillCenterTab(allocator: std.mem.Allocator) bool {
    if (g_tab_count >= MAX_TABS) return false;
    const session_ptr = skill_center.Session.create(allocator) catch return false;

    const t = allocator.create(TabState) catch {
        session_ptr.destroy();
        return false;
    };
    t.* = .{ .kind = .skill_center, .tree = .empty, .skill_center_session = session_ptr };

    appendActiveTab(t);
    return true;
}

/// Create and activate a new Port Forwarding management tab.
pub fn spawnPortForwardingTab(allocator: std.mem.Allocator) bool {
    if (g_tab_count >= MAX_TABS) return false;
    const session_ptr = allocator.create(port_forwarding.Session) catch return false;
    session_ptr.* = port_forwarding.Session.create(allocator) catch {
        allocator.destroy(session_ptr);
        return false;
    };

    const t = allocator.create(TabState) catch {
        session_ptr.destroy();
        allocator.destroy(session_ptr);
        return false;
    };
    t.* = .{ .kind = .port_forwarding, .tree = .empty, .port_forwarding_session = session_ptr };

    appendActiveTab(t);
    return true;
}

/// Open the singleton Settings page as a normal tab. Repeated invocations
/// switch to the existing page instead of creating duplicate Settings tabs.
pub fn openSettingsTab(allocator: std.mem.Allocator) bool {
    for (0..g_tab_count) |idx| {
        const existing = g_tabs[idx] orelse continue;
        if (existing.kind != .settings) continue;
        switchTab(idx);
        return true;
    }
    if (g_tab_count >= MAX_TABS) return false;

    const t = allocator.create(TabState) catch return false;
    t.* = .{ .kind = .settings, .tree = .empty };

    appendActiveTab(t);
    return true;
}

/// Open the singleton Password Store page, or switch to it when already open.
/// Its state lives in credential/page.zig, not on the tab.
pub fn openPasswordStoreTab(allocator: std.mem.Allocator) bool {
    for (0..g_tab_count) |idx| {
        const existing = g_tabs[idx] orelse continue;
        if (existing.kind != .password_store) continue;
        switchTab(idx);
        return true;
    }
    if (g_tab_count >= MAX_TABS) return false;

    const t = allocator.create(TabState) catch return false;
    t.* = .{ .kind = .password_store, .tree = .empty };

    appendActiveTab(t);
    return true;
}

/// Open the singleton Sync page, or switch to it when already open. Its state
/// lives in sync/page.zig, not on the tab.
pub fn openSyncTab(allocator: std.mem.Allocator) bool {
    for (0..g_tab_count) |idx| {
        const existing = g_tabs[idx] orelse continue;
        if (existing.kind != .sync) continue;
        switchTab(idx);
        return true;
    }
    if (g_tab_count >= MAX_TABS) return false;

    const t = allocator.create(TabState) catch return false;
    t.* = .{ .kind = .sync, .tree = .empty };

    appendActiveTab(t);
    return true;
}

test "settings tab is singleton and carries the localized title" {
    const saved_tabs = g_tabs;
    const saved_count = g_tab_count;
    const saved_active = active_tab_state.g_active_tab;
    defer {
        g_tabs = saved_tabs;
        g_tab_count = saved_count;
        active_tab_state.g_active_tab = saved_active;
    }

    g_tabs = @splat(null);
    g_tab_count = 0;
    active_tab_state.g_active_tab = 0;

    try std.testing.expect(openSettingsTab(std.testing.allocator));
    const first = g_tabs[0].?;
    defer {
        first.deinit(std.testing.allocator);
        std.testing.allocator.destroy(first);
    }
    try std.testing.expectEqual(@as(usize, 1), g_tab_count);
    try std.testing.expectEqual(TabState.Kind.settings, first.kind);
    try std.testing.expectEqualStrings(i18n.s().settings_title, first.getTitle());

    try std.testing.expect(openSettingsTab(std.testing.allocator));
    try std.testing.expectEqual(@as(usize, 1), g_tab_count);
    try std.testing.expect(g_tabs[0].? == first);
}

/// Active tab's Skill Center session, or null if the active tab isn't one.
pub fn activeSkillCenter() ?*skill_center.Session {
    const t = activeTab() orelse return null;
    if (t.kind != .skill_center) return null;
    return t.skill_center_session;
}

/// Active tab's Memory Center session, or null if the active tab isn't one.
pub fn activeMemoryCenter() ?*memory_center_session.Session {
    const t = activeTab() orelse return null;
    if (t.kind != .memory_center) return null;
    return t.memory_center_session;
}

/// Active tab's Conversation Center session, or null if the active tab isn't one.
pub fn activeConversationCenter() ?*conversation_center_session.Session {
    const t = activeTab() orelse return null;
    if (t.kind != .conversation_center) return null;
    return t.conversation_center_session;
}

/// Active tab's Port Forwarding session, or null if the active tab isn't one.
pub fn activePortForwarding() ?*port_forwarding.Session {
    const t = activeTab() orelse return null;
    if (t.kind != .port_forwarding) return null;
    return t.port_forwarding_session;
}

/// Publish a constructed tab and its focus change together, including
/// mirrored tmux windows. The caller has already checked MAX_TABS.
pub fn appendActiveTab(t: *TabState) void {
    const index = g_tab_count;
    g_tabs[index] = t;
    active_tab_state.g_active_tab = index;
    g_tab_count += 1;
    ctl_activity.tab(.tab_opened, index, if (t.focusedSurface()) |s| s.remote_id else null);
}

/// Close the tab at the given index.
/// The caller is responsible for clearing selection state and setting rebuild flags.
pub fn closeTab(idx: usize, allocator: std.mem.Allocator) void {
    if (g_tab_count <= 1) return;
    if (idx >= g_tab_count) return;

    if (g_tabs[idx]) |t| {
        ctl_activity.tab(.tab_closed, idx, if (t.focusedSurface()) |s| s.remote_id else null);
        t.deinit(allocator);
        allocator.destroy(t);
    }

    // Shift tabs and close button opacity down
    var i = idx;
    while (i + 1 < g_tab_count) : (i += 1) {
        g_tabs[i] = g_tabs[i + 1];
        g_tab_close_opacity[i] = g_tab_close_opacity[i + 1];
    }
    g_tabs[g_tab_count - 1] = null;
    g_tab_close_opacity[g_tab_count - 1] = 0;
    g_tab_count -= 1;

    if (active_tab_state.g_active_tab == idx) {
        if (active_tab_state.g_active_tab >= g_tab_count) {
            active_tab_state.g_active_tab = g_tab_count - 1;
        }
    } else if (active_tab_state.g_active_tab > idx) {
        active_tab_state.g_active_tab -= 1;
    }
}

const TabVisualState = struct {
    close_opacity: f32,
    text_x_start: f32,
    text_x_end: f32,
    text_y_start: f32,
    text_y_end: f32,
};

fn visualStateAt(idx: usize) TabVisualState {
    return .{
        .close_opacity = g_tab_close_opacity[idx],
        .text_x_start = g_tab_text_x_start[idx],
        .text_x_end = g_tab_text_x_end[idx],
        .text_y_start = g_tab_text_y_start[idx],
        .text_y_end = g_tab_text_y_end[idx],
    };
}

fn setVisualStateAt(idx: usize, state: TabVisualState) void {
    g_tab_close_opacity[idx] = state.close_opacity;
    g_tab_text_x_start[idx] = state.text_x_start;
    g_tab_text_x_end[idx] = state.text_x_end;
    g_tab_text_y_start[idx] = state.text_y_start;
    g_tab_text_y_end[idx] = state.text_y_end;
}

/// Move a tab from one index to another.
/// Keeps active_tab_state.g_active_tab attached to the same logical tab after the move.
pub fn reorderTab(from_idx: usize, to_idx: usize) bool {
    if (g_tab_count <= 1) return false;
    if (from_idx >= g_tab_count or to_idx >= g_tab_count) return false;
    if (from_idx == to_idx) return false;

    const moved_tab = g_tabs[from_idx] orelse return false;
    const moved_visual = visualStateAt(from_idx);

    if (from_idx < to_idx) {
        var idx = from_idx;
        while (idx < to_idx) : (idx += 1) {
            g_tabs[idx] = g_tabs[idx + 1];
            setVisualStateAt(idx, visualStateAt(idx + 1));
        }
    } else {
        var idx = from_idx;
        while (idx > to_idx) : (idx -= 1) {
            g_tabs[idx] = g_tabs[idx - 1];
            setVisualStateAt(idx, visualStateAt(idx - 1));
        }
    }

    g_tabs[to_idx] = moved_tab;
    setVisualStateAt(to_idx, moved_visual);

    if (active_tab_state.g_active_tab == from_idx) {
        active_tab_state.g_active_tab = to_idx;
    } else if (from_idx < to_idx and active_tab_state.g_active_tab > from_idx and active_tab_state.g_active_tab <= to_idx) {
        active_tab_state.g_active_tab -= 1;
    } else if (from_idx > to_idx and active_tab_state.g_active_tab >= to_idx and active_tab_state.g_active_tab < from_idx) {
        active_tab_state.g_active_tab += 1;
    }

    return true;
}

/// Switch to the tab at the given index.
/// The caller is responsible for clearing selection/divider/resize state and setting rebuild flags.
pub fn switchTab(idx: usize) void {
    if (idx >= g_tab_count) return;
    active_tab_state.g_active_tab = idx;
    // Clear bell indicator and force rebuild for surfaces in this tab
    if (g_tabs[idx]) |t| {
        if (t.kind != .terminal) return;
        var it = t.tree.surfaces();
        while (it.next()) |entry| {
            entry.surface.bell_indicator = false;
            entry.surface.surface_renderer.force_rebuild = true;
            entry.surface.surface_renderer.cells_valid = false;
        }
    }
}

fn installAiChatHistoryHook(session: *ai_chat.Session) void {
    session.setHistoryChangeHook(g_ai_history_change_hook);
}

// ============================================================================
// Split operations
// ============================================================================

/// Initial right-edge split ratio: give the terminal (left child) the bulk of
/// the width, the preview (right child) ~DEFAULT_WIDTH px. Falls back to 0.62
/// because tab.zig is UI-free (no AppWindow dependency).
fn rightEdgeRatio() f16 {
    return 0.62;
}

/// Create a preview pane at the RIGHT EDGE of the active tab's layout (a
/// full-height right column). Does NOT move focus (opening a preview keeps the
/// terminal focused). Returns the new PreviewPane (BORROWED — the tree owns it).
///
/// Mirrors the refcount dance of splitFocusedSurfaceWithCommand:
///   create() → refcount 1
///   initPane (pane.ref()) → refcount 2  (insert tree owns it)
///   split (refNodes) → refcount 3  (new_tree owns another ref)
///   old_tree.deinit() → refcount 3  (unrefs the OLD tree's terminal, not the preview)
///   defer insert.deinit() → refcount 2  (insert's ref released)
///   p.unref(gpa) → refcount 1  (local create() ref released; new_tree holds the one owning ref)
pub fn splitIntoPreview(gpa: std.mem.Allocator) ?*PreviewPane {
    const t = activeTab() orelse return null;
    if (t.kind != .terminal) return null;

    const p = PreviewPane.create(gpa) catch return null;
    // insert tree takes ownership of one ref (via pane.ref() inside initPane)
    var insert = SplitTree.initPane(gpa, .{ .preview = p }) catch {
        p.unref(gpa);
        return null;
    };
    defer insert.deinit(); // releases insert's ref when scope exits

    // Remember: split(.root, .right, ...) moves the node at .root to the LAST
    // position in the new tree. We must remap t.focused accordingly so the
    // terminal pane stays focused after the tree rebuild.
    const old_len = t.tree.nodes.len;
    const old_focused = t.focused;

    const new_tree = t.tree.split(gpa, .root, .right, rightEdgeRatio(), &insert) catch {
        p.unref(gpa); // insert.deinit (deferred) will also unref, so keep balanced
        return null;
    };

    // Swap the tree exactly as splitFocusedSurfaceWithCommand does
    var old_tree = t.tree;
    t.tree = new_tree;
    old_tree.deinit();

    // Remap focused handle: split(.root) moves node[0] to node[nodes.len - 1].
    // Any other handles keep their indices because insert nodes are placed at
    // positions old_len .. old_len + insert.nodes.len, and the split node takes
    // over position 0.
    t.focused = if (old_focused.idx() == 0)
        @fromBackingInt(@intCast(old_len + 1)) // new_tree.nodes.len - 1 = old_len + insert.len(1)
    else
        old_focused;

    // Release the local create() reference; the tree now holds the sole ref.
    p.unref(gpa);
    return p; // borrowed — tree holds the owning ref
}

/// Handle of the bottom-most preview pane in reading order, or null when the
/// tab has no preview pane.
fn lastPreviewInReadingOrder(gpa: std.mem.Allocator, t: *const TabState) ?SplitTree.Node.Handle {
    const order = t.tree.readingOrder(gpa) catch return null;
    defer gpa.free(order);
    var last: ?SplitTree.Node.Handle = null;
    for (order) |h| {
        switch (t.tree.nodes[h.idx()]) {
            .leaf => |pane| switch (pane) {
                .preview => last = h,
                else => {},
            },
            .split => {},
        }
    }
    return last;
}

/// Create a preview pane stacked BELOW the bottom-most existing preview pane,
/// so previews pile up in the right column instead of carving another
/// full-height column off the terminal. Falls back to splitIntoPreview (the
/// right-edge column) when the tab has no preview yet. Does NOT move focus.
/// Returns the new PreviewPane (BORROWED — the tree owns it). The refcount
/// dance mirrors splitIntoPreview.
pub fn splitIntoPreviewStacked(gpa: std.mem.Allocator) ?*PreviewPane {
    const t = activeTab() orelse return null;
    if (t.kind != .terminal) return null;

    const at = lastPreviewInReadingOrder(gpa, t) orelse return splitIntoPreview(gpa);

    const p = PreviewPane.create(gpa) catch return null;
    var insert = SplitTree.initPane(gpa, .{ .preview = p }) catch {
        p.unref(gpa);
        return null;
    };
    defer insert.deinit();

    const old_len = t.tree.nodes.len;
    const old_focused = t.focused;

    const new_tree = t.tree.split(gpa, at, .down, 0.5, &insert) catch {
        p.unref(gpa);
        return null;
    };

    var old_tree = t.tree;
    t.tree = new_tree;
    old_tree.deinit();

    // split(at) copies the node at `at` to the LAST index (old_len + insert
    // count) and writes the new split node at `at`'s old index; every other
    // old handle keeps its index. So only a focus sitting exactly on `at`
    // needs remapping.
    t.focused = if (old_focused == at)
        @fromBackingInt(@intCast(old_len + 1)) // = new nodes.len - 1
    else
        old_focused;

    p.unref(gpa);
    return p;
}

/// Handle of the preview pane to reuse for `kind`: the focused leaf if it is a
/// preview of that kind, else the first same-kind preview in reading order,
/// else null (caller creates a new pane). Per-kind reuse keeps one pane per
/// content type so e.g. an image preview never evicts the markdown preview.
pub fn previewForReuse(gpa: std.mem.Allocator, t: *const TabState, kind: markdown_preview.Kind) ?SplitTree.Node.Handle {
    // Fast path: focused node is a same-kind preview leaf.
    if (t.focused.idx() < t.tree.nodes.len) {
        switch (t.tree.nodes[t.focused.idx()]) {
            .leaf => |pane| switch (pane) {
                .preview => |p| if (p.kind == kind) return t.focused,
                else => {},
            },
            .split => {},
        }
    }

    // Scan in reading order (top-left → bottom-right) for the first
    // same-kind preview.
    const order = t.tree.readingOrder(gpa) catch return null;
    defer gpa.free(order);

    for (order) |h| {
        switch (t.tree.nodes[h.idx()]) {
            .leaf => |pane| switch (pane) {
                .preview => |p| if (p.kind == kind) return h,
                else => {},
            },
            .split => {},
        }
    }
    return null;
}

/// Move split-tree focus to the leaf holding `pane` in the active tab, so a
/// just-opened (or reused) preview becomes the focused pane. With the preview
/// focused, Ctrl+Shift+W closes IT — not the terminal the user came from — and
/// PgUp/PgDn/arrows/Home/End/+/- scroll & zoom it (see input.zig). Closing the
/// preview refocuses the surviving terminal, so typing resumes naturally.
///
/// Matching is by pointer identity (the leaf handle equals the node index), so
/// it is allocation-free and unambiguous even with multiple same-kind previews.
/// Returns false without changing focus when there is no active terminal tab or
/// `pane` is not a leaf of its tree — defensive against a tree reshaped between
/// pane creation and this call.
pub fn focusPreviewPane(pane: *PreviewPane) bool {
    const t = activeTab() orelse return false;
    if (t.kind != .terminal) return false;
    for (t.tree.nodes, 0..) |node, i| {
        switch (node) {
            .leaf => |pn| switch (pn) {
                .preview => |p| if (p == pane) {
                    t.focused = @fromBackingInt(@intCast(i));
                    return true;
                },
                else => {},
            },
            .split => {},
        }
    }
    return false;
}

/// Split the focused surface in the given direction.
/// Returns true on success. The caller handles g_resize_active and rebuild flags.
pub fn splitFocused(
    allocator: std.mem.Allocator,
    direction: SplitTree.Split.Direction,
    cell_w: f32,
    cell_h: f32,
    cursor_style: CursorStyle,
    cursor_blink: bool,
    cwd: platform_pty_command.Cwd,
) bool {
    return splitFocusedReturningSurface(allocator, direction, cell_w, cell_h, cursor_style, cursor_blink, cwd) != null;
}

/// Split the focused surface and return the newly-created surface.
/// Returns null on failure. The caller handles g_resize_active and rebuild flags.
pub fn splitFocusedReturningSurface(
    allocator: std.mem.Allocator,
    direction: SplitTree.Split.Direction,
    cell_w: f32,
    cell_h: f32,
    cursor_style: CursorStyle,
    cursor_blink: bool,
    cwd: platform_pty_command.Cwd,
) ?*Surface {
    const t = activeTab() orelse return null;
    if (t.kind != .terminal) return null;
    const focused_surface = t.focusedSurface() orelse return null;
    const split_command = splitSpawnCommand(allocator, focused_surface);
    defer if (split_command) |command| platform_pty_command.freeCommandLine(allocator, command);
    const shell_cmd = if (split_command) |command|
        platform_pty_command.commandLineFromOwned(command)
    else
        getShellCmd();

    return splitFocusedSurfaceWithCommand(
        allocator,
        t,
        focused_surface,
        direction,
        cell_w,
        cell_h,
        cursor_style,
        cursor_blink,
        cwd,
        shell_cmd,
        true,
    );
}

/// Split the focused surface and run an explicit local command in the new
/// pane (agent-control `spawn --split`). Unlike `splitFocusedReturningSurface`
/// the new pane does not inherit the focused pane's SSH connection: the
/// command is the caller's, and it runs here.
pub fn splitFocusedWithCommandReturningSurface(
    allocator: std.mem.Allocator,
    direction: SplitTree.Split.Direction,
    cell_w: f32,
    cell_h: f32,
    cursor_style: CursorStyle,
    cursor_blink: bool,
    cwd: platform_pty_command.Cwd,
    shell_cmd: platform_pty_command.CommandLine,
) ?*Surface {
    const t = activeTab() orelse return null;
    if (t.kind != .terminal) return null;
    const focused_surface = t.focusedSurface() orelse return null;
    return splitFocusedSurfaceWithCommand(
        allocator,
        t,
        focused_surface,
        direction,
        cell_w,
        cell_h,
        cursor_style,
        cursor_blink,
        cwd,
        shell_cmd,
        false,
    );
}

fn splitFocusedSurfaceWithCommand(
    allocator: std.mem.Allocator,
    t: *TabState,
    focused_surface: *Surface,
    direction: SplitTree.Split.Direction,
    cell_w: f32,
    cell_h: f32,
    cursor_style: CursorStyle,
    cursor_blink: bool,
    cwd: platform_pty_command.Cwd,
    shell_cmd: platform_pty_command.CommandLine,
    inherit_ssh_connection: bool,
) ?*Surface {
    // Calculate exact dimensions for the new split surface
    const screen_w = focused_surface.size.screen.width;
    const screen_h = focused_surface.size.screen.height;
    const pad = focused_surface.getPadding();
    const pad_w = pad.left + pad.right;
    const pad_h = pad.top + pad.bottom;

    const half_div = @divTrunc(SPLIT_DIVIDER_WIDTH, 2);
    const new_screen_w: u32 = switch (direction) {
        .left, .right => @max(1, (screen_w / 2) -| half_div),
        .up, .down => screen_w,
    };
    const new_screen_h: u32 = switch (direction) {
        .left, .right => screen_h,
        .up, .down => @max(1, (screen_h / 2) -| half_div),
    };

    const avail_w = @as(i32, @intCast(new_screen_w)) - @as(i32, @intCast(pad_w));
    const avail_h = @as(i32, @intCast(new_screen_h)) - @as(i32, @intCast(pad_h));
    const calc_cols: u16 = if (avail_w > 0) @intFromFloat(@max(1, @as(f32, @floatFromInt(avail_w)) / cell_w)) else 10;
    const calc_rows: u16 = if (avail_h > 0) @intFromFloat(@max(1, @as(f32, @floatFromInt(avail_h)) / cell_h)) else 5;

    const MIN_COLS: u16 = 20;
    const MIN_ROWS: u16 = 5;
    const split_cols = @max(MIN_COLS, calc_cols);
    const split_rows = @max(MIN_ROWS, calc_rows);

    const new_surface = Surface.init(
        allocator,
        split_cols,
        split_rows,
        shell_cmd,
        g_scrollback_limit,
        cursor_style,
        cursor_blink,
        cwd,
        g_ssh_terminal_capabilities,
    ) catch {
        std.debug.print("Failed to create Surface for split\n", .{});
        return null;
    };
    new_surface.attachRemoteHub(g_remote_hub);

    if (inherit_ssh_connection) {
        if (focused_surface.ssh_connection) |conn| {
            new_surface.setSshConnectionValue(conn);
        }
    }

    // Pre-initialize size state to match what computeSplitLayout will compute
    new_surface.size.screen.width = new_screen_w;
    new_surface.size.screen.height = new_screen_h;
    new_surface.size.cell.width = cell_w;
    new_surface.size.cell.height = cell_h;
    new_surface.size.padding = pad;

    var insert_tree = SplitTree.init(allocator, new_surface) catch {
        std.debug.print("Failed to create SplitTree for split\n", .{});
        new_surface.deinit(allocator);
        return null;
    };
    new_surface.unref(allocator);
    defer insert_tree.deinit();

    const new_tree = t.tree.split(
        allocator,
        t.focused,
        direction,
        0.5,
        &insert_tree,
    ) catch {
        std.debug.print("Failed to split tree\n", .{});
        return null;
    };

    const new_handle: SplitTree.Node.Handle = @fromBackingInt(@intCast(t.tree.nodes.len));

    var old_tree = t.tree;
    t.tree = new_tree;
    old_tree.deinit();

    t.focused = new_handle;

    std.debug.print("Split created: initial size {}x{}, handle: {}, tree nodes: {}\n", .{ split_cols, split_rows, @backingInt(new_handle), t.tree.nodes.len });
    return new_surface;
}

/// Result of closing the focused split.
pub const CloseResult = enum {
    /// A split was removed from the tree. Caller should set rebuild flags.
    closed_split,
    /// The last split in the tab was closed, and there are other tabs.
    /// The tab has been closed via closeTab. Caller should clear UI state.
    closed_tab,
    /// The last split in the last tab was closed. Caller should set g_should_close.
    close_window,
    /// Nothing happened (no active tab).
    no_op,
};

/// Close the focused split. Returns what happened so the caller can handle side effects.
pub fn closeFocusedSplit(allocator: std.mem.Allocator) CloseResult {
    const t = activeTab() orelse return .no_op;
    return closePane(allocator, active_tab_state.g_active_tab, t.focused);
}

/// Where a terminal surface is among this window's tabs.
pub const PaneLocation = struct { tab_index: usize, handle: SplitTree.Node.Handle };

/// The pane showing the surface with this id, or null when this window has none.
pub fn locateSurface(surface_id: []const u8) ?PaneLocation {
    for (g_tabs[0..g_tab_count], 0..) |maybe_tab, tab_index| {
        const t = maybe_tab orelse continue;
        if (t.kind != .terminal) continue;
        var it = t.tree.surfaces();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, &entry.surface.remote_id, surface_id)) return .{ .tab_index = tab_index, .handle = entry.handle };
        }
    }
    return null;
}

/// Close one pane of any tab. Focus stays where it is, unless the pane had it.
/// A tab that is not a split, or not a terminal, is closed as a whole.
pub fn closePane(allocator: std.mem.Allocator, tab_index: usize, handle: SplitTree.Node.Handle) CloseResult {
    if (tab_index >= g_tab_count) return .no_op;
    const t = g_tabs[tab_index] orelse return .no_op;
    if (t.kind != .terminal) {
        if (g_tab_count <= 1) return .close_window;
        closeTab(tab_index, allocator);
        return .closed_tab;
    }

    if (!t.tree.isSplit()) {
        if (g_tab_count <= 1) {
            return .close_window;
        } else {
            closeTab(tab_index, allocator);
            return .closed_tab;
        }
    }

    // `remove` re-packs the node array, so a handle taken from the old tree
    // names a different node afterwards (possibly a split, which would leave
    // keystrokes with no pane to go to). Remember the pane itself and look it
    // up in the new tree.
    const next_focus = if (handle == t.focused)
        t.tree.goto(allocator, handle, .next_wrapped) catch null
    else
        t.focused;
    const next_pane: ?SplitTree.Pane = if (next_focus) |nf| blk: {
        if (nf == handle or nf.idx() >= t.tree.nodes.len) break :blk null;
        break :blk switch (t.tree.nodes[nf.idx()]) {
            .leaf => |pane| pane,
            .split => null,
        };
    } else null;

    const new_tree = t.tree.remove(allocator, handle) catch {
        std.debug.print("Failed to remove split from tree\n", .{});
        return .no_op;
    };

    var old_tree = t.tree;
    t.tree = new_tree;
    old_tree.deinit();

    if (t.tree.isEmpty()) {
        if (g_tab_count <= 1) {
            return .close_window;
        } else {
            closeTab(tab_index, allocator);
            return .closed_tab;
        }
    }

    // Find valid focus in new tree
    var it = t.tree.surfaces();
    if (paneHandleIn(&t.tree, next_pane)) |kept| {
        t.focused = kept;
    } else if (it.next()) |entry| {
        t.focused = entry.handle;
    } else {
        // No terminal remains (preview-only tab): focus the first leaf pane so
        // keyboard routing still targets a real pane, never the root split node.
        var pit = t.tree.panes();
        t.focused = if (pit.next()) |pane_entry| pane_entry.handle else .root;
    }

    std.debug.print("Split closed, new focused handle: {}, tree nodes: {}\n", .{ @backingInt(t.focused), t.tree.nodes.len });
    return .closed_split;
}

/// Handle of `wanted` in `tree`, matched by pane identity, or null when the
/// pane is not (or no longer) in the tree.
fn paneHandleIn(tree: *const SplitTree, wanted: ?SplitTree.Pane) ?SplitTree.Node.Handle {
    const target = wanted orelse return null;
    var it = tree.panes();
    while (it.next()) |entry| {
        const same = switch (target) {
            .terminal => |surface| switch (entry.pane) {
                .terminal => |other| other == surface,
                .preview => false,
            },
            .preview => |preview| switch (entry.pane) {
                .preview => |other| other == preview,
                .terminal => false,
            },
        };
        if (same) return entry.handle;
    }
    return null;
}

/// Navigate to a split in the given direction. Returns true if focus changed.
pub fn gotoSplit(allocator: std.mem.Allocator, direction: SplitTree.Goto) bool {
    const t = activeTab() orelse return false;
    if (t.kind != .terminal) return false;
    const new_focus = t.tree.goto(allocator, t.focused, direction) catch return false;
    if (new_focus) |handle| {
        t.focused = handle;
        return true;
    }
    return false;
}

/// Focus the n-th panel (1-based) of the active tab in screen reading order
/// (top-left → bottom-right). Returns false if there is no such panel (n out of
/// range, empty/non-terminal tab), leaving focus unchanged so the caller can let
/// the key fall through to the terminal.
pub fn focusPanelByIndex(allocator: std.mem.Allocator, n: usize) bool {
    const t = activeTab() orelse return false;
    if (t.kind != .terminal) return false;
    const handle = (t.tree.panelHandleAt(allocator, n) catch return false) orelse return false;
    t.focused = handle;
    return true;
}

/// Equalize all split ratios. Returns true if equalization was performed.
pub fn equalizeSplits(allocator: std.mem.Allocator) bool {
    const t = activeTab() orelse return false;
    if (t.kind != .terminal) return false;

    var it = t.tree.surfaces();
    while (it.next()) |entry| {
        entry.surface.resize_overlay_active = true;
        entry.surface.resize_overlay_last_cols = entry.surface.size.grid.cols;
        entry.surface.resize_overlay_last_rows = entry.surface.size.grid.rows;
    }

    const new_tree = t.tree.equalize(allocator) catch return false;
    t.tree.deinit();
    t.tree = new_tree;

    return true;
}

/// Flip the focused pane's parent split between left-right and top-bottom.
/// Returns false when there is no such split (single pane / non-terminal tab)
/// so the caller can let the key fall through.
pub fn transposeFocusedSplit(allocator: std.mem.Allocator) bool {
    const t = activeTab() orelse return false;
    if (t.kind != .terminal) return false;

    const new_tree = (t.tree.transposeParent(allocator, t.focused) catch return false) orelse return false;

    var it = t.tree.surfaces();
    while (it.next()) |entry| {
        entry.surface.resize_overlay_active = true;
        entry.surface.resize_overlay_last_cols = entry.surface.size.grid.cols;
        entry.surface.resize_overlay_last_rows = entry.surface.size.grid.rows;
    }

    t.tree.deinit();
    t.tree = new_tree;
    return true;
}

/// Swap the panels at handles `a` (drag source) and `b` (drop target). The two
/// leaves exchange their surfaces; the split-tree topology and ratios are
/// unchanged. Focus follows the dragged surface to the target slot.
///
/// Returns false (no-op) if there is no terminal tab, either handle is out of
/// range, either node is not a leaf, or `a == b`. The leaf/range checks are
/// defensive: a shell may have exited mid-drag and reshaped the tree, leaving
/// the caller holding stale handles.
pub fn swapPanels(a: SplitTree.Node.Handle, b: SplitTree.Node.Handle) bool {
    const t = activeTab() orelse return false;
    if (t.kind != .terminal) return false;
    if (a == b) return false;
    if (a.idx() >= t.tree.nodes.len or b.idx() >= t.tree.nodes.len) return false;
    if (t.tree.nodes[a.idx()] != .leaf or t.tree.nodes[b.idx()] != .leaf) return false;

    t.tree.swapLeaves(a, b);
    // The dragged surface (was at `a`) now lives at `b`; keep it focused.
    t.focused = b;
    return true;
}

// ============================================================================
// Tab rename
// ============================================================================

pub fn startTabRename(tab_idx: usize) void {
    if (tab_idx >= g_tab_count) return;
    const t = g_tabs[tab_idx] orelse return;
    const title = t.getTitle();
    const len = @min(title.len, g_tab_rename_buf.len);
    @memcpy(g_tab_rename_buf[0..len], title[0..len]);
    g_tab_rename_len = len;
    g_tab_rename_cursor = len;
    @memcpy(g_tab_rename_orig_buf[0..len], title[0..len]);
    g_tab_rename_orig_len = len;
    g_tab_rename_idx = tab_idx;
    g_tab_rename_active = true;
    g_tab_rename_select_all = true;
}

pub fn commitTabRename() void {
    if (!g_tab_rename_active) return;
    if (g_tab_rename_idx < g_tab_count) {
        if (g_tabs[g_tab_rename_idx]) |t| {
            const changed = g_tab_rename_len != g_tab_rename_orig_len or
                !std.mem.eql(u8, g_tab_rename_buf[0..g_tab_rename_len], g_tab_rename_orig_buf[0..g_tab_rename_orig_len]);
            if (changed) {
                switch (t.kind) {
                    .terminal => if (t.focusedSurface()) |surface| {
                        surface.setTitleOverride(g_tab_rename_buf[0..g_tab_rename_len]);
                    },
                    .ai_chat => if (t.ai_chat_session) |session| {
                        session.setTitle(g_tab_rename_buf[0..g_tab_rename_len]);
                    },
                    .ai_history => {},
                    .memory_center => {},
                    .conversation_center => {},
                    .skill_center => {},
                    .port_forwarding => {},
                    .settings => {},
                    .password_store => {},
                    .sync => {},
                }
            }
        }
    }
    g_tab_rename_active = false;
}

pub fn cancelTabRename() void {
    g_tab_rename_active = false;
}

/// Handle a key event during tab rename. Does NOT reset cursor blink —
/// the caller should reset blink state before calling this.
pub fn handleRenameKey(ev: input_key.KeyEvent) void {
    if (ev.key == .enter) {
        commitTabRename();
        return;
    }
    if (ev.key == .escape) {
        cancelTabRename();
        return;
    }
    if (ev.key == .backspace) {
        if (g_tab_rename_select_all) {
            g_tab_rename_len = 0;
            g_tab_rename_cursor = 0;
            g_tab_rename_select_all = false;
            return;
        }
        if (g_tab_rename_cursor > 0) {
            var i = g_tab_rename_cursor - 1;
            while (i > 0 and (g_tab_rename_buf[i] & 0xC0) == 0x80) i -= 1;
            const removed = g_tab_rename_cursor - i;
            const remaining = g_tab_rename_len - g_tab_rename_cursor;
            if (remaining > 0) {
                std.mem.copyForwards(u8, g_tab_rename_buf[i..], g_tab_rename_buf[g_tab_rename_cursor .. g_tab_rename_cursor + remaining]);
            }
            g_tab_rename_len -= removed;
            g_tab_rename_cursor = i;
        }
        return;
    }
    if (ev.key == .delete) {
        if (g_tab_rename_select_all) {
            g_tab_rename_len = 0;
            g_tab_rename_cursor = 0;
            g_tab_rename_select_all = false;
            return;
        }
        if (g_tab_rename_cursor < g_tab_rename_len) {
            var end = g_tab_rename_cursor + 1;
            while (end < g_tab_rename_len and (g_tab_rename_buf[end] & 0xC0) == 0x80) end += 1;
            const removed = end - g_tab_rename_cursor;
            const remaining = g_tab_rename_len - end;
            if (remaining > 0) {
                std.mem.copyForwards(u8, g_tab_rename_buf[g_tab_rename_cursor..], g_tab_rename_buf[end .. end + remaining]);
            }
            g_tab_rename_len -= removed;
        }
        return;
    }
    if (ev.key == .arrow_left) {
        g_tab_rename_select_all = false;
        if (g_tab_rename_cursor > 0) {
            g_tab_rename_cursor -= 1;
            while (g_tab_rename_cursor > 0 and (g_tab_rename_buf[g_tab_rename_cursor] & 0xC0) == 0x80)
                g_tab_rename_cursor -= 1;
        }
        return;
    }
    if (ev.key == .arrow_right) {
        g_tab_rename_select_all = false;
        if (g_tab_rename_cursor < g_tab_rename_len) {
            g_tab_rename_cursor += 1;
            while (g_tab_rename_cursor < g_tab_rename_len and (g_tab_rename_buf[g_tab_rename_cursor] & 0xC0) == 0x80)
                g_tab_rename_cursor += 1;
        }
        return;
    }
    if (ev.ctrl and ev.key == .key_a) {
        g_tab_rename_select_all = false;
        g_tab_rename_cursor = 0;
        return;
    }
    if (ev.ctrl and ev.key == .key_e) {
        g_tab_rename_select_all = false;
        g_tab_rename_cursor = g_tab_rename_len;
        return;
    }
    if (ev.ctrl and ev.key == .key_u) {
        if (g_tab_rename_select_all) {
            g_tab_rename_len = 0;
            g_tab_rename_cursor = 0;
            g_tab_rename_select_all = false;
        } else if (g_tab_rename_cursor > 0) {
            const remaining = g_tab_rename_len - g_tab_rename_cursor;
            if (remaining > 0) {
                std.mem.copyForwards(u8, g_tab_rename_buf[0..remaining], g_tab_rename_buf[g_tab_rename_cursor .. g_tab_rename_cursor + remaining]);
            }
            g_tab_rename_len = remaining;
            g_tab_rename_cursor = 0;
        }
        return;
    }
    if (ev.ctrl and ev.key == .key_k) {
        if (g_tab_rename_select_all) {
            g_tab_rename_len = 0;
            g_tab_rename_cursor = 0;
            g_tab_rename_select_all = false;
        } else {
            g_tab_rename_len = g_tab_rename_cursor;
        }
        return;
    }
}

/// Insert a character during tab rename. Does NOT reset cursor blink —
/// the caller should reset blink state before calling this.
pub fn handleRenameChar(codepoint: u21) void {
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(codepoint, &buf) catch return;

    if (g_tab_rename_select_all) {
        if (len > g_tab_rename_buf.len) return;
        @memcpy(g_tab_rename_buf[0..len], buf[0..len]);
        g_tab_rename_len = len;
        g_tab_rename_cursor = len;
        g_tab_rename_select_all = false;
        return;
    }

    if (g_tab_rename_len + len > g_tab_rename_buf.len) return;

    if (g_tab_rename_cursor < g_tab_rename_len) {
        const remaining = g_tab_rename_len - g_tab_rename_cursor;
        std.mem.copyBackwards(u8, g_tab_rename_buf[g_tab_rename_cursor + len .. g_tab_rename_cursor + len + remaining], g_tab_rename_buf[g_tab_rename_cursor .. g_tab_rename_cursor + remaining]);
    }
    @memcpy(g_tab_rename_buf[g_tab_rename_cursor .. g_tab_rename_cursor + len], buf[0..len]);
    g_tab_rename_len += len;
    g_tab_rename_cursor += len;
}

// ============================================================================
// Session persistence — snapshot live tabs into POD for serialization
// ============================================================================

/// Build a session_persist.TabSnap from a live TabState by walking its
/// SplitTree. The returned snapshot owns its strings via `arena`. The arena
/// is the caller's responsibility to free (via Session.deinit pattern, or
/// shared across all tabs in a session).
pub fn snapshotTab(arena: std.mem.Allocator, t: *const TabState) !session_persist.TabSnap {
    // AI Chat tabs persist only their history session id; the conversation
    // itself lives in the agent history store. `tree` is a required field, so
    // emit an ignored placeholder leaf — restoreTab routes by ai_session_id.
    if (t.kind == .ai_chat) {
        const session = t.ai_chat_session orelse return error.NoAiSession;
        const sid = try arena.dupe(u8, session.sessionId());
        return session_persist.TabSnap{
            .title_override = null,
            .focused_leaf = 0,
            .zoomed_leaf = null,
            .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{} } } },
            .ai_session_id = sid,
        };
    }
    if (t.kind == .ai_history) {
        const session = t.ai_history_session orelse return error.NoAiHistorySession;
        const snap = try session.persistSnap(arena);
        return session_persist.TabSnap{
            .title_override = null,
            .focused_leaf = 0,
            .zoomed_leaf = null,
            .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{} } } },
            .ai_history = snap,
        };
    }
    if (t.kind != .terminal) return error.NotTerminalTab;
    if (t.tree.isEmpty()) return error.EmptyTree;

    // 1. Build NodeSnap tree.
    const tree = try snapshotNode(arena, &t.tree, .root);

    // 2. Find the focused leaf's index in pre-order. If `focused == .root`
    //    on a single-leaf tree, the root IS the leaf and computeFocusedLeafIndex
    //    correctly returns 0.
    const focused_leaf: u32 = computeFocusedLeafIndex(&t.tree, t.focused);

    // 3. Translate the optional zoomed handle to a pre-order leaf index.
    const zoomed_leaf: ?u32 = if (t.tree.zoomed) |z| computeFocusedLeafIndex(&t.tree, z) else null;

    // Capture the active Copilot sidebar conversation (if worth persisting) so
    // it can be restored in place. The conversation itself is in the store.
    var copilot_sid: ?[]const u8 = null;
    if (t.copilot_session) |cs| {
        if (cs.shouldPersistCopilot()) copilot_sid = try arena.dupe(u8, cs.sessionId());
    }

    return session_persist.TabSnap{
        .title_override = try snapshotTitleOverride(arena, t.focusedSurface()),
        .focused_leaf = focused_leaf,
        .zoomed_leaf = zoomed_leaf,
        .tree = tree,
        .copilot_session_id = copilot_sid,
        .copilot_visible = if (copilot_sid != null) t.right_dock.showing(.copilot) else false,
    };
}

pub fn snapshotTitleOverride(arena: std.mem.Allocator, maybe_surface: ?*const Surface) !?[]const u8 {
    const surface = maybe_surface orelse return null;
    if (surface.title_override_len == 0) return null;
    return try arena.dupe(u8, surface.title_override[0..surface.title_override_len]);
}

pub fn snapshotNode(
    arena: std.mem.Allocator,
    tree: *const SplitTree,
    handle: SplitTree.Node.Handle,
) !session_persist.NodeSnap {
    const node = tree.nodes[handle.idx()];
    return switch (node) {
        .leaf => |pane| switch (pane) {
            .terminal => |s| .{ .leaf = .{ .surface = try snapshotSurface(arena, s) } },
            // Persist the preview's kind + file path so it can be re-loaded
            // (best-effort) on the next launch.
            .preview => |p| .{ .leaf = .{
                .kind = .preview,
                .preview = .{
                    .kind = p.kind,
                    .path = try arena.dupe(u8, p.path()),
                    .source = switch (p.currentSourceKind()) {
                        .local => .local,
                        .wsl => .wsl,
                        .remote => |conn| .{ .ssh = try sshSnapFromConn(arena, &conn, null, null) },
                    },
                },
            } },
        },
        .split => |sp| blk: {
            const left = try arena.create(session_persist.NodeSnap);
            left.* = try snapshotNode(arena, tree, sp.left);
            const right = try arena.create(session_persist.NodeSnap);
            right.* = try snapshotNode(arena, tree, sp.right);
            break :blk .{ .split = .{
                .layout = switch (sp.layout) {
                    .horizontal => .horizontal,
                    .vertical => .vertical,
                },
                .ratio = @as(f64, @floatCast(sp.ratio)),
                .left = left,
                .right = right,
            } };
        },
    };
}

/// Request Pi companions to exit through their public deferred shutdown command.
/// Returns the number of commands successfully queued; non-capable Pi/shell
/// surfaces are intentionally left alone and will be closed by the normal path.
pub fn requestPiGracefulShutdown() usize {
    var requested: usize = 0;
    for (g_tabs[0..g_tab_count]) |maybe_tab| {
        const t = maybe_tab orelse continue;
        var surfaces = t.tree.surfaces();
        while (surfaces.next()) |entry| {
            const surface = entry.surface;
            if (!surface.piSupportsGracefulExit() or !surface.acceptsInput()) continue;
            if (surface.queueInput("/wispterm-shutdown\r")) requested += 1;
        }
    }
    return requested;
}

/// True when every Pi surface that advertised graceful exit has terminated.
pub fn piGracefulShutdownComplete() bool {
    var capable: usize = 0;
    for (g_tabs[0..g_tab_count]) |maybe_tab| {
        const t = maybe_tab orelse continue;
        var surfaces = t.tree.surfaces();
        while (surfaces.next()) |entry| {
            const surface = entry.surface;
            if (!surface.piSupportsGracefulExit()) continue;
            capable += 1;
            if (!surface.isExited()) return false;
        }
    }
    return capable > 0;
}

fn snapshotSurface(arena: std.mem.Allocator, surface: *const Surface) !session_persist.SurfaceSnap {
    return switch (surface.surfaceKind()) {
        .local_shell => .{ .local_shell = .{
            .cwd = try snapshotOptionalCwd(arena, surface.getCwd() orelse surface.getInitialCwd()),
            .command = null,
            .pi_session_path = if (surface.piSessionPath()) |p| try arena.dupe(u8, p) else null,
            .pi_launch_kind = switch (surface.launchKind()) {
                .wsl => .wsl,
                else => .local,
            },
        } },
        // surfaceKind() returned .ssh, so ssh_connection is non-null.
        .ssh => .{ .ssh = try sshSnapFromConn(arena, &surface.ssh_connection.?, surface.getCwd(), surface.piSessionPath()) },
    };
}

fn sshSnapFromConn(arena: std.mem.Allocator, conn: *const Surface.SshConnection, cwd: ?[]const u8, pi_session_path: ?[]const u8) !session_persist.SurfaceSnap.SshSnap {
    const port_str = conn.port();
    const port_num: u16 = if (port_str.len == 0)
        22
    else
        std.fmt.parseInt(u16, port_str, 10) catch 22;
    return .{
        .cwd = try snapshotOptionalCwd(arena, cwd),
        .user = try arena.dupe(u8, conn.user()),
        .host = try arena.dupe(u8, conn.host()),
        .port = port_num,
        .proxy_jump = try arena.dupe(u8, conn.proxyJump()),
        .network_proxy_type = try arena.dupe(u8, conn.network_proxy.kind.fieldValue()),
        .network_proxy_host = try arena.dupe(u8, conn.network_proxy.host()),
        .network_proxy_port = try arena.dupe(u8, conn.network_proxy.port()),
        .pi_session_path = if (pi_session_path) |p| try arena.dupe(u8, p) else null,
    };
}

fn snapshotOptionalCwd(arena: std.mem.Allocator, cwd: ?[]const u8) !?[]const u8 {
    return if (cwd) |c| try arena.dupe(u8, c) else null;
}

fn computeFocusedLeafIndex(tree: *const SplitTree, target: SplitTree.Node.Handle) u32 {
    var idx: u32 = 0;
    var found: ?u32 = null;
    walkTreePreOrder(tree, .root, target, &idx, &found);
    return found orelse 0;
}

fn walkTreePreOrder(
    tree: *const SplitTree,
    handle: SplitTree.Node.Handle,
    target: SplitTree.Node.Handle,
    idx: *u32,
    found: *?u32,
) void {
    if (found.* != null) return;
    const node = tree.nodes[handle.idx()];
    switch (node) {
        .leaf => {
            if (handle == target) found.* = idx.*;
            idx.* += 1;
        },
        .split => |sp| {
            walkTreePreOrder(tree, sp.left, target, idx, found);
            walkTreePreOrder(tree, sp.right, target, idx, found);
        },
    }
}

// ============================================================================
// Session persistence — restore one TabSnap into a live TabState
// ============================================================================
//
// SplitTree.fromSnapshot takes a free-function factory `(snap, gpa) -> ?*Surface`
// with no closure capture. The cols/rows/cursor settings the caller wants to
// apply to every restored Surface are conveyed through the thread-local
// "restore context" below: restoreTab sets it before calling fromSnapshot and
// the factory reads it for each leaf. This is safe because tab operations are
// single-threaded per appwindow and restore is synchronous.

threadlocal var g_restore_cols: u16 = 80;
threadlocal var g_restore_rows: u16 = 24;
threadlocal var g_restore_cursor_style: CursorStyle = .block;
threadlocal var g_restore_cursor_blink: bool = true;
const SSH_RESTORE_COMMAND_BUF_SIZE: usize = 4096;

/// Free-function factory passed to SplitTree.fromSnapshot. Reads dimensions
/// and cursor settings from the thread-local restore context populated by
/// restoreTab. Returns null on any failure so fromSnapshot can roll back the
/// whole tree.
fn surfaceFromSnap(
    snap: *const session_persist.SurfaceSnap,
    gpa: std.mem.Allocator,
) ?*Surface {
    return surfaceFromSnapImpl(snap, gpa) catch null;
}

fn surfaceFromSnapImpl(
    snap: *const session_persist.SurfaceSnap,
    gpa: std.mem.Allocator,
) !*Surface {
    const cols: u16 = @max(1, g_restore_cols);
    const rows: u16 = @max(1, g_restore_rows);
    const cursor_style = g_restore_cursor_style;
    const cursor_blink = g_restore_cursor_blink;

    switch (snap.*) {
        .local_shell => |sh| {
            // Native process launch copies cwd during Surface.init, so freeing
            // this owned platform string after init is safe.
            var cwd_owned: ?platform_pty_command.OwnedCwd = null;
            defer if (cwd_owned) |owned| platform_pty_command.freeCwd(gpa, owned);
            const cwd_w: platform_pty_command.Cwd = if (sh.cwd) |c| blk: {
                cwd_owned = try platform_pty_command.allocCwdFromUtf8(gpa, c);
                break :blk platform_pty_command.cwdFromOwned(cwd_owned.?);
            } else null;

            if (sh.rerun) |rerun| {
                if (pane_rerun.restore(rerun, .{
                    .allocator = gpa,
                    .cols = cols,
                    .rows = rows,
                    .scrollback_limit = g_scrollback_limit,
                    .cursor_style = cursor_style,
                    .cursor_blink = cursor_blink,
                    .cwd = cwd_w,
                    .terminal_capabilities = g_ssh_terminal_capabilities,
                })) |surface| {
                    surface.attachRemoteHub(g_remote_hub);
                    return surface;
                }
                // Not worth losing the whole tab over: open a shell there.
            }

            const surface = if (sh.pi_launch_kind == .wsl) blk: {
                var wsl_buf: [512]u8 = undefined;
                const wsl_text = platform_pty_command.wslInteractiveCommand(&wsl_buf, sh.cwd) orelse return error.CommandTooLong;
                const owned = try platform_pty_command.allocCommandLineFromUtf8(gpa, wsl_text);
                defer platform_pty_command.freeCommandLine(gpa, owned);
                break :blk try Surface.init(gpa, cols, rows, platform_pty_command.commandLineFromOwned(owned), g_scrollback_limit, cursor_style, cursor_blink, null, g_ssh_terminal_capabilities);
            } else blk: {
                break :blk try Surface.init(gpa, cols, rows, getShellCmd(), g_scrollback_limit, cursor_style, cursor_blink, cwd_w, g_ssh_terminal_capabilities);
            };
            surface.attachRemoteHub(g_remote_hub);
            if (sh.pi_session_path) |pi_path| {
                if (session_persist.shouldRestorePiSession(pi_path, sh.pi_launch_kind)) {
                    _ = surface.queuePiSessionResume(pi_path);
                }
            }
            return surface;
        },
        .ssh => |s| {
            var stack_buf: [SSH_RESTORE_COMMAND_BUF_SIZE]u8 = undefined;
            const command_text = try buildSshRestoreCommand(gpa, &stack_buf, s);

            var port_buf: [8]u8 = undefined;
            const port_slice = std.mem.print(&port_buf, "{}", .{s.port}) catch return error.CommandTooLong;
            const command = try platform_pty_command.allocCommandLineFromUtf8(gpa, command_text);
            defer platform_pty_command.freeCommandLine(gpa, command);
            const surface = try Surface.init(gpa, cols, rows, platform_pty_command.commandLineFromOwned(command), g_scrollback_limit, cursor_style, cursor_blink, null, g_ssh_terminal_capabilities);
            surface.attachRemoteHub(g_remote_hub);
            // SSH password is never persisted (security invariant I1). Restore the
            // endpoint without a password, then let the arm hook re-supply it from
            // the saved profile (host/user/port match) and arm autofill — so a
            // restored session logs in without re-typing, like a fresh connect.
            var restored_conn = Surface.SshConnection.fromParts(.{
                .user = s.user,
                .host = s.host,
                .port = port_slice,
                .proxy_jump = s.proxy_jump,
                .network_proxy = Surface.SshConnection.networkProxyFromFields(s.network_proxy_type, s.network_proxy_host, s.network_proxy_port) orelse return error.InvalidNetworkProxy,
            });
            restored_conn.legacy_algorithms = g_ssh_legacy_algorithms;
            surface.setSshConnectionValue(restored_conn);
            if (g_ssh_restore_arm_hook) |hook| hook(surface);
            return surface;
        },
    }
}

/// Where a restored preview pane reads from. SSH previews get their endpoint
/// back from the snapshot and the password (never persisted) from the profile.
fn previewSourceFromSnap(ps: *const session_persist.PreviewSnap) PreviewPane.PreviewSourceKind {
    return switch (ps.source) {
        .local => .local,
        .wsl => .wsl,
        .ssh => |s| blk: {
            var port_buf: [8]u8 = undefined;
            var conn = Surface.SshConnection.fromParts(.{
                .user = s.user,
                .host = s.host,
                .port = std.mem.print(&port_buf, "{}", .{s.port}) catch "22",
                .proxy_jump = s.proxy_jump,
                .network_proxy = Surface.SshConnection.networkProxyFromFields(s.network_proxy_type, s.network_proxy_host, s.network_proxy_port) orelse return .local,
            });
            if (!conn.network_proxy.allowsJump(s.proxy_jump)) return .local;
            conn.legacy_algorithms = g_ssh_legacy_algorithms;
            if (g_ssh_restore_password_hook) |hook| _ = hook(&conn);
            break :blk .{ .remote = conn };
        },
    };
}

fn buildSshRestoreCommand(
    allocator: std.mem.Allocator,
    buf: []u8,
    s: session_persist.SurfaceSnap.SshSnap,
) ![]const u8 {
    // Mirrors the password_auth=false branch: persisted SSH snaps never carry
    // passwords, so restored sessions rely on keys or the native ssh prompt.
    var port_buf: [8]u8 = undefined;
    const port_slice = std.mem.print(&port_buf, "{}", .{s.port}) catch return error.CommandTooLong;

    const base = platform_pty_command.sshInteractiveCommand(buf, .{
        .user = s.user,
        .host = s.host,
        .port = port_slice,
        .legacy_algorithms = g_ssh_legacy_algorithms,
        .terminal_capabilities = g_ssh_terminal_capabilities,
        .proxy_jump = s.proxy_jump,
        .network_proxy = Surface.SshConnection.networkProxyFromFields(s.network_proxy_type, s.network_proxy_host, s.network_proxy_port) orelse return error.InvalidNetworkProxy,
    }) orelse return error.CommandTooLong;
    var final_len: usize = base.len;

    if (s.pi_session_path) |pi_path| {
        const trail = session_persist.formatPiRemoteSessionCommand(allocator, buf[final_len..], s.cwd, pi_path) catch return error.CommandTooLong;
        final_len += trail.len;
    } else if (s.cwd) |cwd_str| {
        const escaped = try session_persist.shellSingleQuoteEscape(allocator, cwd_str);
        defer allocator.free(escaped);
        const trail = std.mem.print(buf[final_len..], " \"cd '{s}' 2>/dev/null; exec $SHELL -l\"", .{escaped}) catch return error.CommandTooLong;
        final_len += trail.len;
    }

    return buf[0..final_len];
}

pub fn restoreTree(
    allocator: std.mem.Allocator,
    snap: *const session_persist.TabSnap,
    cols: u16,
    rows: u16,
    cursor_style: CursorStyle,
    cursor_blink: bool,
) !SplitTree {
    g_restore_cols = cols;
    g_restore_rows = rows;
    g_restore_cursor_style = cursor_style;
    g_restore_cursor_blink = cursor_blink;
    return SplitTree.fromSnapshot(allocator, &snap.tree, &surfaceFromSnap, &previewSourceFromSnap);
}

/// Materialize one TabSnap into a new live tab. Returns true on success.
/// On any leaf failure, the SplitTree is rolled back, no tab is appended,
/// and false is returned — the caller (Task 18 wrapper) skips the failed tab.
///
/// cols/rows/cursor are sourced from the caller (AppWindow) since tab.zig
/// does not maintain its own copy of those values.
pub fn restoreTab(
    allocator: std.mem.Allocator,
    snap: *const session_persist.TabSnap,
    cols: u16,
    rows: u16,
    cursor_style: CursorStyle,
    cursor_blink: bool,
) bool {
    if (g_tab_count >= MAX_TABS) return false;

    if (snap.ai_history) |history_snap| {
        const hook = g_ai_history_restore_hook orelse return false;
        return hook(history_snap);
    }

    // AI Chat tab: rebuild from its persisted history session via the hook
    // AppWindow installed (it owns the history store). The placeholder `tree` in
    // the snapshot is ignored. If the hook isn't installed or the session is
    // gone from history, skip this tab rather than restoring a wrong terminal.
    if (snap.ai_session_id) |sid| {
        const hook = g_ai_restore_hook orelse return false;
        return hook(sid);
    }

    var tree = restoreTree(allocator, snap, cols, rows, cursor_style, cursor_blink) catch |err| {
        std.debug.print("restoreTab: fromSnapshot failed: {}\n", .{err});
        return false;
    };

    const t = allocator.create(TabState) catch {
        tree.deinit();
        return false;
    };
    t.* = .{ .kind = .terminal, .tree = tree };

    // Resolve focused_leaf from pre-order index back to a Handle.
    t.focused = handleOfNthLeaf(&t.tree, snap.focused_leaf) orelse .root;
    if (snap.zoomed_leaf) |leaf| t.tree.zoom(handleOfNthLeaf(&t.tree, leaf));

    // Restore the Copilot sidebar conversation in place, if any. Missing record
    // (deleted / corrupt store) → silent fallback to an empty sidebar.
    if (snap.copilot_session_id) |sid| {
        if (g_copilot_restore_hook) |hook| {
            if (hook(sid)) |session| {
                t.copilot_session = session;
                t.right_dock = right_dock_state.TabDock.fromCopilotVisible(snap.copilot_visible);
            }
        }
    }
    applyRestoredTabMetadata(t, snap);

    appendActiveTab(t);
    return true;
}

fn applyRestoredTabMetadata(t: *TabState, snap: *const session_persist.TabSnap) void {
    const title = snap.title_override orelse return;
    switch (t.kind) {
        .terminal => if (t.focusedSurface()) |surface| {
            surface.setTitleOverride(title);
        },
        .ai_chat => if (t.ai_chat_session) |session| {
            session.setTitle(title);
        },
        .ai_history => {},
        .memory_center => {},
        .conversation_center => {},
        .skill_center => {},
        .port_forwarding => {},
        .settings => {},
        .password_store => {},
        .sync => {},
    }
}

fn handleOfNthLeaf(tree: *const SplitTree, target_idx: u32) ?SplitTree.Node.Handle {
    var idx: u32 = 0;
    return findLeafHandle(tree, .root, target_idx, &idx);
}

fn findLeafHandle(
    tree: *const SplitTree,
    handle: SplitTree.Node.Handle,
    target: u32,
    idx: *u32,
) ?SplitTree.Node.Handle {
    const node = tree.nodes[handle.idx()];
    return switch (node) {
        .leaf => blk: {
            if (idx.* == target) break :blk handle;
            idx.* += 1;
            break :blk null;
        },
        .split => |sp| blk: {
            if (findLeafHandle(tree, sp.left, target, idx)) |h| break :blk h;
            if (findLeafHandle(tree, sp.right, target, idx)) |h| break :blk h;
            break :blk null;
        },
    };
}

/// Index of the active tab within the persisted tab list. Tabs that are not
/// persisted (tmux windows, Settings and other workbench pages) are skipped,
/// so the live tab index cannot be used directly: with [Settings, A*, B] the
/// snapshot holds [A, B] and A is index 0, not 1. `written_before_active` is
/// the number of tabs persisted ahead of the active one, which is the active
/// tab's own slot when it was persisted and its nearest persisted neighbor
/// (clamped to the last one) when it was not.
fn snapshotActiveIndex(written_before_active: usize, written: usize) u32 {
    if (written == 0) return 0;
    return @intCast(@min(written_before_active, written - 1));
}

test "snapshotActiveIndex follows the active tab past skipped tabs" {
    // [Settings(skipped), A*, B, C] -> persisted [A, B, C], A active.
    try std.testing.expectEqual(@as(u32, 0), snapshotActiveIndex(0, 3));
    // [A, B, C*] with nothing skipped.
    try std.testing.expectEqual(@as(u32, 2), snapshotActiveIndex(2, 3));
    // [A, B, Settings*(skipped)] -> falls back to the last persisted tab.
    try std.testing.expectEqual(@as(u32, 1), snapshotActiveIndex(2, 2));
    try std.testing.expectEqual(@as(u32, 0), snapshotActiveIndex(0, 0));
}

/// Walk all live tabs and build a complete Session POD. Caller owns the
/// returned ArenaAllocator; deinit it after the Session is no longer needed.
pub fn collectSessionSnapshot(arena: *std.heap.ArenaAllocator) !session_persist.Session {
    return collectSnapshot(arena, .layout);
}

const SnapshotPurpose = enum { layout, startup };

fn collectSnapshot(arena: *std.heap.ArenaAllocator, purpose: SnapshotPurpose) !session_persist.Session {
    const alloc = arena.allocator();
    if (g_tab_count == 0) return error.NoTabs;

    // tmux tabs are NOT persisted as surface trees — they are recreated by the
    // controller on restore (see tmux_profiles below). Skip them here.
    const tmux_profiles = if (g_tmux_active_profiles_hook) |hook| hook(alloc) else &[_][]const u8{};

    const tabs = try alloc.alloc(session_persist.TabSnap, g_tab_count);
    var i: usize = 0;
    var written: usize = 0;
    var written_before_active: usize = 0;
    while (i < g_tab_count) : (i += 1) {
        if (i == active_tab_state.g_active_tab) written_before_active = written;
        if (g_tabs[i]) |t| {
            if (t.tmux_window_id != null) continue;
            tabs[written] = snapshotTab(alloc, t) catch continue;
            if (purpose == .startup and t.kind == .terminal) {
                program_resume.capture(alloc, &t.tree, &tabs[written].tree);
                pane_rerun.capture(alloc, &t.tree, &tabs[written].tree);
            }
            written += 1;
        }
    }
    if (written == 0 and tmux_profiles.len == 0) return error.NoTabs;

    return .{
        .version = session_persist.SCHEMA_VERSION,
        .active_tab = snapshotActiveIndex(written_before_active, written),
        .tabs = tabs[0..written],
        .tmux_profiles = tmux_profiles,
    };
}

/// One-shot: collect the current session and write it atomically. Errors are
/// logged but not propagated — close path must not be blocked.
pub fn dumpSessionToFile(allocator: std.mem.Allocator) void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const session = collectSnapshot(&arena, .startup) catch |err| {
        std.debug.print("dumpSessionToFile: collect failed: {}\n", .{err});
        return;
    };

    const path = Config.sessionFilePath(allocator) catch |err| {
        std.debug.print("dumpSessionToFile: sessionFilePath failed: {}\n", .{err});
        return;
    };
    defer allocator.free(path);

    session_persist.dumpSession(allocator, path, session) catch |err| {
        std.debug.print("dumpSessionToFile: dumpSession failed: {}\n", .{err});
    };
}

/// Read the session file and rebuild tabs. Returns true iff at least one
/// tab was restored (caller should then skip openDefaultTab).
///
/// Caller passes the same cols/rows/cursor that openDefaultTab would use.
pub fn restoreSessionFromFile(
    allocator: std.mem.Allocator,
    agent_control_active: bool,
    cols: u16,
    rows: u16,
    cursor_style: CursorStyle,
    cursor_blink: bool,
) bool {
    const path = Config.sessionFilePath(allocator) catch return false;
    defer allocator.free(path);

    var loaded = (session_persist.loadSession(allocator, path) catch return false) orelse return false;
    defer loaded.deinit();

    session_persist.normalize(&loaded.value);
    // Like Program Resume, only while the control API that started them is on.
    if (agent_control_active) session_persist.prepareReruns(&loaded.value) else session_persist.dropReruns(&loaded.value);
    session_persist.prepareStartupPrograms(allocator, &loaded.value);

    const purpose: SnapshotPurpose = if (agent_control_active) .startup else .layout;
    const result = restoreParsedSession(allocator, &loaded.value, purpose, cols, rows, cursor_style, cursor_blink);
    return result.any();
}

pub const RestoreResult = struct {
    /// Terminal/AI tabs rebuilt from the snapshot.
    restored: usize = 0,
    /// tmux control-mode sessions re-attached via their profile.
    tmux_restored: usize = 0,
    /// AI Chat / AI-history tabs skipped because their persisted session id is
    /// gone from the history store (recipe shared to a machine without it).
    ai_failed: usize = 0,

    pub fn any(self: RestoreResult) bool {
        return self.restored > 0 or self.tmux_restored > 0;
    }
};

/// Restore a named-workspace recipe (bare Session v2 JSON) from an explicit
/// path — used when a new window is spawned to host a recipe. Differences
/// from restoreSessionFromFile: the file is never renamed to .bak when
/// corrupt (recipes are user data, not the startup session), and local-shell
/// cwds that no longer exist on this machine are dropped to the default
/// directory instead of spawning a broken shell. Recipes never run a saved
/// Claude Code or Codex session, including when importing startup JSON.
pub fn restoreSessionFromPath(
    allocator: std.mem.Allocator,
    path: []const u8,
    cols: u16,
    rows: u16,
    cursor_style: CursorStyle,
    cursor_blink: bool,
) RestoreResult {
    var loaded = recipe_store.loadRecipe(allocator, path) catch |err| {
        std.debug.print("restoreSessionFromPath: load failed: {}\n", .{err});
        return .{};
    };
    defer loaded.deinit();

    _ = recipe_store.dropMissingLocalCwds(&loaded.value);

    return restoreParsedSession(allocator, &loaded.value, .layout, cols, rows, cursor_style, cursor_blink);
}

fn restoreParsedSession(
    allocator: std.mem.Allocator,
    session: *const session_persist.Session,
    purpose: SnapshotPurpose,
    cols: u16,
    rows: u16,
    cursor_style: CursorStyle,
    cursor_blink: bool,
) RestoreResult {
    var result: RestoreResult = .{};
    for (session.tabs) |*snap| {
        if (restoreTab(allocator, snap, cols, rows, cursor_style, cursor_blink)) {
            if (purpose == .startup and snap.ai_session_id == null and snap.ai_history == null) {
                if (activeTab()) |t| program_resume.restore(&t.tree, &snap.tree, getShellCmd());
            }
            result.restored += 1;
        } else {
            if (snap.ai_session_id != null or snap.ai_history != null) result.ai_failed += 1;
            std.debug.print("restoreParsedSession: skipping failed tab\n", .{});
        }
    }

    // Re-attach persisted tmux sessions (Phase 3d #4c): each profile re-connects
    // via the controller, which rebuilds its window-tabs from the live server.
    if (g_tmux_restore_hook) |hook| {
        for (session.tmux_profiles) |name| {
            std.debug.print("tmux: restoring session for profile '{s}'\n", .{name});
            if (hook(name)) result.tmux_restored += 1;
        }
    }

    if (result.restored > 0) {
        const target = @min(@as(usize, session.active_tab), result.restored - 1);
        switchTab(target);
    }
    return result;
}

fn resetTestTabGlobals() void {
    for (0..MAX_TABS) |idx| {
        g_tabs[idx] = null;
        g_tab_close_opacity[idx] = 0;
        g_tab_text_x_start[idx] = 0;
        g_tab_text_x_end[idx] = 0;
        g_tab_text_y_start[idx] = 0;
        g_tab_text_y_end[idx] = 0;
    }
    g_tab_count = 0;
    active_tab_state.g_active_tab = 0;
    g_tab_close_pressed = null;
    g_last_frame_time_ms = 0;
    g_tab_rename_active = false;
    g_tab_rename_idx = 0;
    g_tab_rename_len = 0;
    g_tab_rename_cursor = 0;
    g_tab_rename_select_all = false;
}

fn makeTestTabState() TabState {
    return .{
        .kind = .terminal,
        .tree = .empty,
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
    };
}

test "tab: restoreTab routes ai_session_id through the restore hook" {
    resetTestTabGlobals();
    const previous_hook = g_ai_restore_hook;
    defer g_ai_restore_hook = previous_hook;

    const Captured = struct {
        var session_id: []const u8 = "";
        var called: bool = false;
        fn hook(session_id_in: []const u8) bool {
            session_id = session_id_in;
            called = true;
            return true;
        }
    };
    Captured.called = false;
    Captured.session_id = "";
    g_ai_restore_hook = Captured.hook;

    const snap = session_persist.TabSnap{
        .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{} } } },
        .ai_session_id = "sess-xyz",
    };
    try std.testing.expect(restoreTab(std.testing.allocator, &snap, 80, 24, .block, false));
    try std.testing.expect(Captured.called);
    try std.testing.expectEqualStrings("sess-xyz", Captured.session_id);
    // The hook owns tab creation; restoreTab must not also build a terminal tab.
    try std.testing.expectEqual(@as(usize, 0), g_tab_count);
}

test "tab: restored previews read from their persisted source, SSH password from the profile" {
    const previous_hook = g_ssh_restore_password_hook;
    defer g_ssh_restore_password_hook = previous_hook;
    const Profile = struct {
        fn fill(conn: *Surface.SshConnection) bool {
            conn.* = Surface.SshConnection.fromParts(.{ .user = conn.user(), .host = conn.host(), .port = conn.port(), .password = "pw" });
            return true;
        }
    };
    g_ssh_restore_password_hook = Profile.fill;

    try std.testing.expect(previewSourceFromSnap(&.{ .path = "a.md" }) == .local);
    try std.testing.expect(previewSourceFromSnap(&.{ .path = "/home/me/a.png", .source = .wsl }) == .wsl);

    const ssh = previewSourceFromSnap(&.{ .path = "/data/b.png", .source = .{ .ssh = .{
        .user = "me",
        .host = "10.0.0.2",
        .port = 2222,
        .proxy_jump = "jump",
    } } });
    const conn = ssh.remote;
    try std.testing.expectEqualStrings("me", conn.user());
    try std.testing.expectEqualStrings("10.0.0.2", conn.host());
    try std.testing.expectEqualStrings("2222", conn.port());
    try std.testing.expectEqualStrings("pw", conn.password());
    try std.testing.expect(conn.usesPasswordAuth());
}

test "tab: restoreTab skips an ai tab when no restore hook is installed" {
    resetTestTabGlobals();
    const previous_hook = g_ai_restore_hook;
    defer g_ai_restore_hook = previous_hook;
    g_ai_restore_hook = null;

    const snap = session_persist.TabSnap{
        .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{} } } },
        .ai_session_id = "sess-xyz",
    };
    try std.testing.expect(!restoreTab(std.testing.allocator, &snap, 80, 24, .block, false));
}

test "tab: spawnAiChatSession creates active ai chat tab from owned session" {
    const allocator = std.testing.allocator;
    resetTestTabGlobals();
    defer {
        for (0..g_tab_count) |idx| {
            if (g_tabs[idx]) |tab_state| {
                tab_state.deinit(allocator);
                allocator.destroy(tab_state);
                g_tabs[idx] = null;
            }
        }
        resetTestTabGlobals();
    }

    const session = try ai_chat.Session.init(allocator, "Copilot", "https://example.test", "k", "model", "system", "disabled", "low", "false", "true");
    try std.testing.expect(spawnAiChatSession(allocator, session));
    try std.testing.expectEqual(@as(usize, 1), g_tab_count);
    try std.testing.expect(activeAiChat() != null);
    try std.testing.expectEqualStrings("Copilot", activeAiChat().?.title());
}

test "tab: spawnAiChatSession returns false without taking ownership when tabs are full" {
    const allocator = std.testing.allocator;
    resetTestTabGlobals();
    defer resetTestTabGlobals();

    const session = try ai_chat.Session.init(allocator, "Copilot", "https://example.test", "k", "model", "system", "disabled", "low", "false", "true");

    g_tab_count = MAX_TABS;
    active_tab_state.g_active_tab = 3;

    try std.testing.expect(!spawnAiChatSession(allocator, session));
    try std.testing.expectEqual(@as(usize, MAX_TABS), g_tab_count);
    try std.testing.expectEqual(@as(usize, 3), active_tab_state.g_active_tab);
    try std.testing.expect(session.history_on_change == null);

    session.deinit();
}

test "tab: restoreTab routes ai_history through the restore hook" {
    resetTestTabGlobals();
    const previous_hook = g_ai_history_restore_hook;
    defer g_ai_history_restore_hook = previous_hook;

    const Captured = struct {
        var source_id: []const u8 = "";
        var called: bool = false;
        fn hook(snap: session_persist.AiHistorySnap) bool {
            source_id = snap.source_id;
            called = true;
            return true;
        }
    };
    Captured.called = false;
    Captured.source_id = "";
    g_ai_history_restore_hook = Captured.hook;

    const snap = session_persist.TabSnap{
        .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{} } } },
        .ai_history = .{
            .source_id = "local-history",
            .target_kind = "local",
            .target_name = "Local",
        },
    };
    try std.testing.expect(restoreTab(std.testing.allocator, &snap, 80, 24, .block, false));
    try std.testing.expect(Captured.called);
    try std.testing.expectEqualStrings("local-history", Captured.source_id);
    try std.testing.expectEqual(@as(usize, 0), g_tab_count);
}

test "tab: restoreTab skips an ai_history tab when no restore hook is installed" {
    resetTestTabGlobals();
    const previous_hook = g_ai_history_restore_hook;
    defer g_ai_history_restore_hook = previous_hook;
    g_ai_history_restore_hook = null;

    const snap = session_persist.TabSnap{
        .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{} } } },
        .ai_history = .{
            .source_id = "local-history",
            .target_kind = "local",
            .target_name = "Local",
        },
    };
    try std.testing.expect(!restoreTab(std.testing.allocator, &snap, 80, 24, .block, false));
    try std.testing.expectEqual(@as(usize, 0), g_tab_count);
}

test "tab: copilot visibility is scoped to the active terminal tab" {
    resetTestTabGlobals();

    var first = TabState{
        .kind = .terminal,
        .tree = .empty,
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .copilot_session = null,
    };
    var second = TabState{
        .kind = .terminal,
        .tree = .empty,
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .copilot_session = null,
    };

    g_tabs[0] = &first;
    g_tabs[1] = &second;
    g_tab_count = 2;

    active_tab_state.g_active_tab = 0;
    try std.testing.expect(!activeCopilotVisible());
    try std.testing.expect(toggleActiveCopilotVisible());
    try std.testing.expect(activeCopilotVisible());

    active_tab_state.g_active_tab = 1;
    try std.testing.expect(!activeCopilotVisible());
    try std.testing.expect(!second.right_dock.showing(.copilot));
    try std.testing.expect(!setActiveCopilotVisible(false));
    try std.testing.expect(setActiveCopilotVisible(true));
    try std.testing.expect(activeCopilotVisible());

    active_tab_state.g_active_tab = 0;
    try std.testing.expect(activeCopilotVisible());
    try std.testing.expect(first.right_dock.showing(.copilot));
}

test "tab: snapshotTab persists focused surface title override" {
    const allocator = std.testing.allocator;

    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.launch_kind = .local;
    surface.agent_detection = .{};
    surface.agent_session_path_len = 0;
    surface.ssh_connection = null;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    @memcpy(surface.title_override[0..3], "GLM");
    surface.title_override_len = 3;

    var tree = try SplitTree.init(allocator, &surface);
    defer tree.deinit();

    const tab_state = TabState{
        .kind = .terminal,
        .tree = tree,
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .copilot_session = null,
    };

    const snap = try snapshotTab(allocator, &tab_state);
    defer if (snap.title_override) |title| allocator.free(title);

    try std.testing.expectEqualStrings("GLM", snap.title_override.?);
}

test "tab: restored title override applies to focused surface" {
    const allocator = std.testing.allocator;

    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.ssh_connection = null;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    surface.title_override_len = 0;

    var tree = try SplitTree.init(allocator, &surface);
    defer tree.deinit();

    var tab_state = TabState{
        .kind = .terminal,
        .tree = tree,
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .copilot_session = null,
    };
    const snap = session_persist.TabSnap{
        .title_override = "GLM",
        .focused_leaf = 0,
        .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{} } } },
    };

    applyRestoredTabMetadata(&tab_state, &snap);

    try std.testing.expectEqualStrings("GLM", tab_state.focusedSurface().?.getTitle());
}

test "tab: snapshotTab does not use local launch cwd as ssh remote cwd" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.agent_detection = .{};
    surface.agent_session_path_len = 0;
    surface.cwd_path_len = 0;
    @memcpy(surface.initial_cwd_path[0..6], "/local");
    surface.initial_cwd_path_len = 6;
    surface.title_override_len = 0;
    surface.setSshConnection("root", "server.test", "22", "", "", false, false);

    var tree = try SplitTree.init(allocator, &surface);
    defer tree.deinit();

    const tab_state = TabState{
        .kind = .terminal,
        .tree = tree,
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .copilot_session = null,
    };

    const snap = try snapshotTab(arena.allocator(), &tab_state);
    const ssh = switch (snap.tree) {
        .leaf => |leaf| switch (leaf.surface) {
            .ssh => |s| s,
            .local_shell => return error.UnexpectedShell,
        },
        .split => return error.UnexpectedSplit,
    };

    try std.testing.expect(ssh.cwd == null);
}

test "tab: snapshotTab persists ssh cwd only when remote cwd is known" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.agent_detection = .{};
    surface.agent_session_path_len = 0;
    @memcpy(surface.cwd_path[0..4], "/srv");
    surface.cwd_path_len = 4;
    @memcpy(surface.initial_cwd_path[0..6], "/local");
    surface.initial_cwd_path_len = 6;
    surface.title_override_len = 0;
    surface.setSshConnection("root", "server.test", "22", "", "", false, false);

    var tree = try SplitTree.init(allocator, &surface);
    defer tree.deinit();

    const tab_state = TabState{
        .kind = .terminal,
        .tree = tree,
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .copilot_session = null,
    };

    const snap = try snapshotTab(arena.allocator(), &tab_state);
    const ssh = switch (snap.tree) {
        .leaf => |leaf| switch (leaf.surface) {
            .ssh => |s| s,
            .local_shell => return error.UnexpectedShell,
        },
        .split => return error.UnexpectedSplit,
    };

    try std.testing.expectEqualStrings("/srv", ssh.cwd.?);
}

test "tab: SSH restore command accepts the longest persisted connection fields and cwd" {
    const allocator = std.testing.allocator;

    var user_buf: [128]u8 = undefined;
    @memset(&user_buf, 'u');
    var host_buf: [128]u8 = undefined;
    @memset(&host_buf, 'h');
    var proxy_buf: [256]u8 = undefined;
    @memset(&proxy_buf, 'p');
    var cwd_buf: [512]u8 = undefined;
    @memset(&cwd_buf, 'd');

    var command_buf: [SSH_RESTORE_COMMAND_BUF_SIZE]u8 = undefined;
    const command = try buildSshRestoreCommand(
        allocator,
        &command_buf,
        .{
            .cwd = cwd_buf[0..],
            .user = user_buf[0..],
            .host = host_buf[0..],
            .port = 65535,
            .proxy_jump = proxy_buf[0..],
        },
    );

    try std.testing.expect(std.mem.indexOf(u8, command, "ssh") != null);
    try std.testing.expect(std.mem.indexOf(u8, command, "-p 65535") != null);
    try std.testing.expect(std.mem.indexOf(u8, command, "cd '") != null);
}

test "tab: spawnAiHistoryTab creates active ai_history tab" {
    resetTestTabGlobals();
    const allocator = std.testing.allocator;
    defer {
        for (0..g_tab_count) |idx| {
            if (g_tabs[idx]) |tab_state| {
                tab_state.deinit(allocator);
                allocator.destroy(tab_state);
                g_tabs[idx] = null;
            }
        }
        resetTestTabGlobals();
    }

    try std.testing.expect(spawnAiHistoryTab(allocator, .{
        .id = "local-history",
        .name = "Local History",
        .target = .local,
    }));

    try std.testing.expectEqual(@as(usize, 1), g_tab_count);
    try std.testing.expectEqual(@as(usize, 0), active_tab_state.g_active_tab);
    const active = activeTab() orelse return error.ExpectedActiveTab;
    try std.testing.expectEqual(TabState.Kind.ai_history, active.kind);
    const session = active.ai_history_session orelse return error.ExpectedAiHistorySession;
    try std.testing.expectEqualStrings("local-history", session.source.id);
}

test "tab: spawnAiHistoryTab owns mutable ssh source buffers" {
    resetTestTabGlobals();
    const allocator = std.testing.allocator;
    defer {
        for (0..g_tab_count) |idx| {
            if (g_tabs[idx]) |tab_state| {
                tab_state.deinit(allocator);
                allocator.destroy(tab_state);
                g_tabs[idx] = null;
            }
        }
        resetTestTabGlobals();
    }

    var id_buf = [_]u8{ 's', 's', 'h', '-', 'h', 'i', 's', 't', 'o', 'r', 'y' };
    var name_buf = [_]u8{ 'B', 'u', 'i', 'l', 'd', ' ', 'B', 'o', 'x' };
    var profile_buf = [_]u8{ 'b', 'u', 'i', 'l', 'd', 'b', 'o', 'x' };

    try std.testing.expect(spawnAiHistoryTab(allocator, .{
        .id = id_buf[0..],
        .name = name_buf[0..],
        .target = .{ .ssh = .{ .profile_name = profile_buf[0..] } },
    }));

    @memset(&id_buf, 'x');
    @memset(&name_buf, 'x');
    @memset(&profile_buf, 'x');

    const active = activeTab() orelse return error.ExpectedActiveTab;
    const session = active.ai_history_session orelse return error.ExpectedAiHistorySession;
    try std.testing.expectEqualStrings("ssh-history", session.source.id);
    try std.testing.expectEqualStrings("Build Box", session.source.name);
    try std.testing.expectEqualStrings("buildbox", session.source.target.ssh.profile_name);
    // The tab conveys the sessions workbench, not the bare source name.
    try std.testing.expectEqualStrings("Sessions · Build Box", active.getTitle());
}

test "tab: spawnAiHistoryTab rolls back when tab allocation fails" {
    resetTestTabGlobals();
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 3,
    });

    try std.testing.expect(!spawnAiHistoryTab(failing_allocator.allocator(), .{
        .id = "local-history",
        .name = "Local History",
        .target = .local,
    }));

    try std.testing.expect(failing_allocator.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), g_tab_count);
    try std.testing.expect(g_tabs[0] == null);
}

test "tab: snapshotTab persists a live ai_history tab" {
    const allocator = std.testing.allocator;
    const source: ai_history_source.Source = .{
        .id = "local-history",
        .name = "Local History",
        .target = .local,
    };
    const session = try allocator.create(ai_history_session.Session);
    session.* = ai_history_session.Session.init(allocator, source);
    defer {
        session.deinit();
        allocator.destroy(session);
    }

    const tab = TabState{
        .kind = .ai_history,
        .tree = .empty,
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = session,
        .copilot_session = null,
    };

    const snap = try snapshotTab(allocator, &tab);
    defer if (snap.ai_history) |history| {
        allocator.free(history.source_id);
        allocator.free(history.target_kind);
        allocator.free(history.target_name);
    };

    try std.testing.expect(snap.ai_session_id == null);
    const history = snap.ai_history orelse return error.ExpectedAiHistorySnap;
    try std.testing.expectEqualStrings("local-history", history.source_id);
    try std.testing.expectEqualStrings("local", history.target_kind);
    try std.testing.expectEqualStrings("Local History", history.target_name);

    const leaf = switch (snap.tree) {
        .leaf => |leaf| leaf,
        .split => return error.UnexpectedSplit,
    };
    switch (leaf.surface) {
        .local_shell => {},
        .ssh => return error.UnexpectedSsh,
    }
}

test "tab: restoreTab prioritizes ai_history over ai_session_id" {
    resetTestTabGlobals();
    const previous_history_hook = g_ai_history_restore_hook;
    const previous_chat_hook = g_ai_restore_hook;
    defer {
        g_ai_history_restore_hook = previous_history_hook;
        g_ai_restore_hook = previous_chat_hook;
    }

    const Captured = struct {
        var history_called: bool = false;
        var chat_called: bool = false;
        fn historyHook(_: session_persist.AiHistorySnap) bool {
            history_called = true;
            return true;
        }
        fn chatHook(_: []const u8) bool {
            chat_called = true;
            return true;
        }
    };
    Captured.history_called = false;
    Captured.chat_called = false;
    g_ai_history_restore_hook = Captured.historyHook;
    g_ai_restore_hook = Captured.chatHook;

    const snap = session_persist.TabSnap{
        .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{} } } },
        .ai_session_id = "chat-session",
        .ai_history = .{
            .source_id = "local-history",
            .target_kind = "local",
            .target_name = "Local",
        },
    };

    try std.testing.expect(restoreTab(std.testing.allocator, &snap, 80, 24, .block, false));
    try std.testing.expect(Captured.history_called);
    try std.testing.expect(!Captured.chat_called);
    try std.testing.expectEqual(@as(usize, 0), g_tab_count);
}

test "tab: reorder moves active tab forward" {
    resetTestTabGlobals();
    var a = makeTestTabState();
    var b = makeTestTabState();
    var c = makeTestTabState();
    g_tabs[0] = &a;
    g_tabs[1] = &b;
    g_tabs[2] = &c;
    g_tab_count = 3;
    active_tab_state.g_active_tab = 0;
    g_tab_close_opacity[0] = 0.1;
    g_tab_close_opacity[1] = 0.2;
    g_tab_close_opacity[2] = 0.3;
    g_tab_text_x_start[0] = 10;
    g_tab_text_x_start[1] = 20;
    g_tab_text_x_start[2] = 30;
    g_tab_text_x_end[0] = 11;
    g_tab_text_x_end[1] = 21;
    g_tab_text_x_end[2] = 31;
    g_tab_text_y_start[0] = 12;
    g_tab_text_y_start[1] = 22;
    g_tab_text_y_start[2] = 32;
    g_tab_text_y_end[0] = 13;
    g_tab_text_y_end[1] = 23;
    g_tab_text_y_end[2] = 33;

    try std.testing.expect(reorderTab(0, 2));

    try std.testing.expect(g_tabs[0].? == &b);
    try std.testing.expect(g_tabs[1].? == &c);
    try std.testing.expect(g_tabs[2].? == &a);
    try std.testing.expectEqual(@as(usize, 2), active_tab_state.g_active_tab);
    try std.testing.expectEqual(@as(f32, 0.2), g_tab_close_opacity[0]);
    try std.testing.expectEqual(@as(f32, 0.3), g_tab_close_opacity[1]);
    try std.testing.expectEqual(@as(f32, 0.1), g_tab_close_opacity[2]);
    try std.testing.expectEqual(@as(f32, 20), g_tab_text_x_start[0]);
    try std.testing.expectEqual(@as(f32, 30), g_tab_text_x_start[1]);
    try std.testing.expectEqual(@as(f32, 10), g_tab_text_x_start[2]);
    try std.testing.expectEqual(@as(f32, 21), g_tab_text_x_end[0]);
    try std.testing.expectEqual(@as(f32, 31), g_tab_text_x_end[1]);
    try std.testing.expectEqual(@as(f32, 11), g_tab_text_x_end[2]);
    try std.testing.expectEqual(@as(f32, 22), g_tab_text_y_start[0]);
    try std.testing.expectEqual(@as(f32, 32), g_tab_text_y_start[1]);
    try std.testing.expectEqual(@as(f32, 12), g_tab_text_y_start[2]);
    try std.testing.expectEqual(@as(f32, 23), g_tab_text_y_end[0]);
    try std.testing.expectEqual(@as(f32, 33), g_tab_text_y_end[1]);
    try std.testing.expectEqual(@as(f32, 13), g_tab_text_y_end[2]);
}

test "tab: rename key handling accepts platform-neutral key events" {
    resetTestTabGlobals();
    @memcpy(g_tab_rename_buf[0..3], "abc");
    g_tab_rename_len = 3;
    g_tab_rename_cursor = 1;
    g_tab_rename_active = true;

    handleRenameKey(.{ .key = input_key.Key.arrow_right });
    try std.testing.expectEqual(@as(usize, 2), g_tab_rename_cursor);

    handleRenameKey(.{ .key = input_key.Key.backspace });
    try std.testing.expectEqualStrings("ac", g_tab_rename_buf[0..g_tab_rename_len]);
    try std.testing.expectEqual(@as(usize, 1), g_tab_rename_cursor);
}

test "tab: reorder moves active tab backward" {
    resetTestTabGlobals();
    var a = makeTestTabState();
    var b = makeTestTabState();
    var c = makeTestTabState();
    g_tabs[0] = &a;
    g_tabs[1] = &b;
    g_tabs[2] = &c;
    g_tab_count = 3;
    active_tab_state.g_active_tab = 2;

    try std.testing.expect(reorderTab(2, 0));

    try std.testing.expect(g_tabs[0].? == &c);
    try std.testing.expect(g_tabs[1].? == &a);
    try std.testing.expect(g_tabs[2].? == &b);
    try std.testing.expectEqual(@as(usize, 0), active_tab_state.g_active_tab);
}

test "tab: reorder preserves selected logical tab when another tab moves" {
    resetTestTabGlobals();
    var a = makeTestTabState();
    var b = makeTestTabState();
    var c = makeTestTabState();
    g_tabs[0] = &a;
    g_tabs[1] = &b;
    g_tabs[2] = &c;
    g_tab_count = 3;
    active_tab_state.g_active_tab = 1;

    try std.testing.expect(reorderTab(0, 2));
    try std.testing.expect(g_tabs[active_tab_state.g_active_tab].? == &b);
    try std.testing.expectEqual(@as(usize, 0), active_tab_state.g_active_tab);

    try std.testing.expect(reorderTab(2, 0));
    try std.testing.expect(g_tabs[active_tab_state.g_active_tab].? == &b);
    try std.testing.expectEqual(@as(usize, 1), active_tab_state.g_active_tab);
}

test "tab: reorder rejects invalid and no-op moves" {
    resetTestTabGlobals();
    var a = makeTestTabState();
    g_tabs[0] = &a;
    g_tab_count = 1;
    active_tab_state.g_active_tab = 0;

    try std.testing.expect(!reorderTab(0, 0));
    try std.testing.expect(!reorderTab(0, 1));
    try std.testing.expect(!reorderTab(1, 0));
    try std.testing.expect(g_tabs[0].? == &a);
    try std.testing.expectEqual(@as(usize, 0), active_tab_state.g_active_tab);
}

test "TabState.getTitle returns the tmux window name when set" {
    var t = makeTestTabState();
    t.tmux_window_id = 2;
    const name = "build";
    @memcpy(t.tmux_name_buf[0..name.len], name);
    t.tmux_name_len = name.len;

    // Empty tree => no focused surface; the tmux-name branch must win first.
    try std.testing.expectEqualStrings("build", t.getTitle());

    // With no tmux name, an empty terminal tab falls back to the default.
    t.tmux_name_len = 0;
    try std.testing.expectEqualStrings("wispterm", t.getTitle());
}

test "focusPanelByIndex focuses panels in screen reading order" {
    // Two side-by-side panels: root horizontal, left | right.
    var l = session_persist.NodeSnap{ .leaf = .{ .surface = .{ .local_shell = .{} } } };
    var r = session_persist.NodeSnap{ .leaf = .{ .surface = .{ .local_shell = .{} } } };
    var root = session_persist.NodeSnap{ .split = .{ .layout = .horizontal, .ratio = 0.5, .left = &l, .right = &r } };
    const Stub = struct {
        var counter: usize = 0;
        var sentinels: [8]usize = undefined;
        fn make(_: *const session_persist.SurfaceSnap, _: std.mem.Allocator) ?*Surface {
            const ptr = &sentinels[counter];
            counter += 1;
            return @ptrCast(@alignCast(ptr));
        }
    };
    Stub.counter = 0;

    var ts = TabState{
        .kind = .terminal,
        .tree = try SplitTree.fromSnapshot(std.testing.allocator, &root, Stub.make, null),
        .focused = .root,
    };
    // Sentinel surfaces can't be unref'd, so free the arena directly (no TabState.deinit).
    defer ts.tree.arena.deinit();

    const saved_active = active_tab_state.g_active_tab;
    const saved_count = g_tab_count;
    const saved_tab0 = g_tabs[0];
    defer {
        active_tab_state.g_active_tab = saved_active;
        g_tab_count = saved_count;
        g_tabs[0] = saved_tab0;
    }
    g_tabs[0] = &ts;
    active_tab_state.g_active_tab = 0;
    g_tab_count = 1;

    // Handles: root=0, left=1, right=2. Reading order: [left(1), right(2)].
    try std.testing.expect(focusPanelByIndex(std.testing.allocator, 1));
    try std.testing.expectEqual(@as(SplitTree.Node.Handle.Backing, 1), @backingInt(ts.focused));
    try std.testing.expect(focusPanelByIndex(std.testing.allocator, 2));
    try std.testing.expectEqual(@as(SplitTree.Node.Handle.Backing, 2), @backingInt(ts.focused));
    // Out of range → false, focus unchanged.
    try std.testing.expect(!focusPanelByIndex(std.testing.allocator, 3));
    try std.testing.expectEqual(@as(SplitTree.Node.Handle.Backing, 2), @backingInt(ts.focused));
}

test "tab: splitIntoPreview adds a preview leaf and grows the tree by 2 nodes" {
    resetTestTabGlobals();
    const gpa = std.testing.allocator;

    // Build a minimal terminal tab with a stack-allocated surface stub.
    // ref_count starts at 1; SplitTree.init will call pane.ref() → 2.
    // We never let refcount reach 0 (would call surface.deinit → crash on stub),
    // because tree ops keep it ≥ 1 after all cleanup. The testing allocator never
    // tracks the stack surface, so no leak is reported.
    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.ssh_connection = null;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    surface.title_override_len = 0;

    const t = try gpa.create(TabState);
    t.* = .{
        .kind = .terminal,
        .tree = try SplitTree.init(gpa, &surface),
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .skill_center_session = null,
        .copilot_session = null,
        .right_dock = .{},
    };
    defer {
        t.deinit(gpa);
        gpa.destroy(t);
        resetTestTabGlobals();
    }

    const saved_active = active_tab_state.g_active_tab;
    const saved_count = g_tab_count;
    const saved_tab0 = g_tabs[0];
    defer {
        active_tab_state.g_active_tab = saved_active;
        g_tab_count = saved_count;
        g_tabs[0] = saved_tab0;
    }
    g_tabs[0] = t;
    active_tab_state.g_active_tab = 0;
    g_tab_count = 1;

    const before = t.tree.nodes.len; // 1
    const focused_before = t.focused;

    const p = splitIntoPreview(gpa) orelse return error.SplitIntoPreviewFailed;

    // Tree should have grown by exactly 2 nodes (one split node + one preview leaf)
    try std.testing.expectEqual(before + 2, t.tree.nodes.len);

    // Exactly one preview leaf must exist in the tree
    var preview_count: usize = 0;
    var it = t.tree.panes();
    while (it.next()) |entry| {
        switch (entry.pane) {
            .preview => preview_count += 1,
            .terminal => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), preview_count);

    // The returned pointer is the pane in the tree
    _ = p; // borrowed, owned by the tree

    // Focus must NOT have moved to the preview — terminal is still focused.
    // After split(.root, .right, ...), terminal moved from handle 0 to handle 2.
    // focused_before was 0 (.root), so it should now be 2.
    const expected_focused: SplitTree.Node.Handle = @fromBackingInt(@intCast(focused_before.idx() + 2));
    try std.testing.expectEqual(expected_focused, t.focused);

    // Verify the focused node is indeed the terminal leaf, not a split or preview.
    try std.testing.expect(t.focused.idx() < t.tree.nodes.len);
    const focused_node = t.tree.nodes[t.focused.idx()];
    switch (focused_node) {
        .leaf => |pane| switch (pane) {
            .terminal => {}, // correct
            .preview => return error.FocusedIsPreviewNotTerminal,
        },
        .split => return error.FocusedIsSplitNotLeaf,
    }

    // t.deinit (deferred) will call tree.deinit(), which unrefs the preview pane
    // (freeing it) and decrements the surface refcount. The testing allocator
    // must report no leak after the defer runs.
}

test "tab: focusPreviewPane selects the just-opened preview leaf" {
    resetTestTabGlobals();
    const gpa = std.testing.allocator;

    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.ssh_connection = null;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    surface.title_override_len = 0;

    const t = try gpa.create(TabState);
    t.* = .{
        .kind = .terminal,
        .tree = try SplitTree.init(gpa, &surface),
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .skill_center_session = null,
        .copilot_session = null,
        .right_dock = .{},
    };
    defer {
        t.deinit(gpa);
        gpa.destroy(t);
        resetTestTabGlobals();
    }

    const saved_active = active_tab_state.g_active_tab;
    const saved_count = g_tab_count;
    const saved_tab0 = g_tabs[0];
    defer {
        active_tab_state.g_active_tab = saved_active;
        g_tab_count = saved_count;
        g_tabs[0] = saved_tab0;
    }
    g_tabs[0] = t;
    active_tab_state.g_active_tab = 0;
    g_tab_count = 1;

    // splitIntoPreview keeps the TERMINAL focused (its documented contract).
    const p = splitIntoPreview(gpa) orelse return error.SplitIntoPreviewFailed;
    switch (t.tree.nodes[t.focused.idx()]) {
        .leaf => |pane| switch (pane) {
            .terminal => {}, // precondition: terminal focused, preview not.
            .preview => return error.PreconditionPreviewAlreadyFocused,
        },
        .split => return error.PreconditionFocusedIsSplit,
    }

    // focusPreviewPane moves focus onto the preview leaf holding `p`.
    try std.testing.expect(focusPreviewPane(p));
    try std.testing.expect(t.focused.idx() < t.tree.nodes.len);
    switch (t.tree.nodes[t.focused.idx()]) {
        .leaf => |pane| switch (pane) {
            .preview => |fp| try std.testing.expectEqual(p, fp),
            .terminal => return error.FocusedIsTerminalNotPreview,
        },
        .split => return error.FocusedIsSplitNotPreview,
    }

    // A pane that is not in the tree leaves focus untouched (returns false).
    const focused_before = t.focused;
    const foreign = try PreviewPane.create(gpa);
    defer foreign.unref(gpa);
    try std.testing.expect(!focusPreviewPane(foreign));
    try std.testing.expectEqual(focused_before, t.focused);
}

test "tab: closeFocusedSplit closes a focused preview and refocuses the terminal" {
    resetTestTabGlobals();
    const gpa = std.testing.allocator;

    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.ssh_connection = null;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    surface.title_override_len = 0;

    const t = try gpa.create(TabState);
    t.* = .{
        .kind = .terminal,
        .tree = try SplitTree.init(gpa, &surface),
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .skill_center_session = null,
        .copilot_session = null,
        .right_dock = .{},
    };
    defer {
        t.deinit(gpa);
        gpa.destroy(t);
        resetTestTabGlobals();
    }

    const saved_active = active_tab_state.g_active_tab;
    const saved_count = g_tab_count;
    const saved_tab0 = g_tabs[0];
    defer {
        active_tab_state.g_active_tab = saved_active;
        g_tab_count = saved_count;
        g_tabs[0] = saved_tab0;
    }
    g_tabs[0] = t;
    active_tab_state.g_active_tab = 0;
    g_tab_count = 1;

    _ = splitIntoPreview(gpa) orelse return error.SplitIntoPreviewFailed;
    t.focused = previewForReuse(gpa, t, .markdown) orelse return error.NoPreviewAfterSplit;

    // Ctrl+Shift+W now closes the focused pane — a focused preview included.
    try std.testing.expectEqual(CloseResult.closed_split, closeFocusedSplit(gpa));

    // The surviving terminal leaf takes focus.
    try std.testing.expectEqual(@as(usize, 1), t.tree.nodes.len);
    try std.testing.expect(t.focused.idx() < t.tree.nodes.len);
    switch (t.tree.nodes[t.focused.idx()]) {
        .leaf => |pane| switch (pane) {
            .terminal => {},
            .preview => return error.FocusedIsPreview,
        },
        .split => return error.FocusedIsSplit,
    }
}

test "tab: closePane closes an unfocused pane of a background tab and keeps the focus" {
    resetTestTabGlobals();
    const gpa = std.testing.allocator;
    const saved_active = active_tab_state.g_active_tab;
    const saved_count = g_tab_count;
    const saved_tabs = g_tabs[0..2].*;
    defer {
        active_tab_state.g_active_tab = saved_active;
        g_tab_count = saved_count;
        g_tabs[0..2].* = saved_tabs;
        resetTestTabGlobals();
    }

    var surfaces: [2]Surface = undefined;
    for (&surfaces, 0..) |*surface, i| {
        surface.ref_count = 1;
        surface.ssh_connection = null;
        surface.cwd_path_len = 0;
        surface.initial_cwd_path_len = 0;
        surface.title_override_len = 0;
        surface.remote_id = if (i == 0) "00000000000000a0".* else "00000000000000a1".*;
        const t = try gpa.create(TabState);
        t.* = .{ .tree = try SplitTree.init(gpa, surface) };
        g_tabs[i] = t;
    }
    defer for (g_tabs[0..2]) |maybe_tab| {
        const t = maybe_tab orelse continue;
        t.deinit(gpa);
        gpa.destroy(t);
    };
    g_tab_count = 2;

    // Give the second tab two previews, then go back to the first one.
    active_tab_state.g_active_tab = 1;
    const background = g_tabs[1].?;
    _ = splitIntoPreview(gpa) orelse return error.SplitIntoPreviewFailed;
    _ = splitIntoPreview(gpa) orelse return error.SplitIntoPreviewFailed;
    active_tab_state.g_active_tab = 0;

    try std.testing.expect(locateSurface("00000000000000ff") == null);
    const terminal = locateSurface("00000000000000a1").?;
    try std.testing.expectEqual(@as(usize, 1), terminal.tab_index);
    try std.testing.expectEqual(background.focused, terminal.handle);
    background.tree.zoom(terminal.handle);

    // Every other pane goes; the terminal keeps focus and zoom although its
    // handle changes each time the tree is packed.
    for (0..2) |_| {
        var panes = background.tree.panes();
        const victim = while (panes.next()) |entry| {
            if (entry.pane == .preview) break entry.handle;
        } else return error.NoPreview;
        try std.testing.expectEqual(CloseResult.closed_split, closePane(gpa, 1, victim));
        try std.testing.expect(background.focusedSurface() == &surfaces[1]);
        try std.testing.expectEqual(background.focused, background.tree.zoomed.?);
    }

    // What is left is the whole tab, and closing it leaves the active one alone.
    try std.testing.expectEqual(CloseResult.closed_tab, closePane(gpa, 1, background.focused));
    try std.testing.expectEqual(@as(usize, 1), g_tab_count);
    try std.testing.expectEqual(@as(usize, 0), active_tab_state.g_active_tab);
    try std.testing.expect(locateSurface("00000000000000a1") == null);

    // The last tab is never closed from here: that is for the window to do.
    try std.testing.expectEqual(CloseResult.close_window, closePane(gpa, 0, .root));
    try std.testing.expect(locateSurface("00000000000000a0") != null);
}

test "tab: closeFocusedSplit on the last terminal focuses a preview leaf, not a split node" {
    resetTestTabGlobals();
    const gpa = std.testing.allocator;

    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.ssh_connection = null;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    surface.title_override_len = 0;

    const t = try gpa.create(TabState);
    t.* = .{
        .kind = .terminal,
        .tree = try SplitTree.init(gpa, &surface),
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .skill_center_session = null,
        .copilot_session = null,
        .right_dock = .{},
    };
    defer {
        t.deinit(gpa);
        gpa.destroy(t);
        resetTestTabGlobals();
    }

    const saved_active = active_tab_state.g_active_tab;
    const saved_count = g_tab_count;
    const saved_tab0 = g_tabs[0];
    defer {
        active_tab_state.g_active_tab = saved_active;
        g_tab_count = saved_count;
        g_tabs[0] = saved_tab0;
    }
    g_tabs[0] = t;
    active_tab_state.g_active_tab = 0;
    g_tab_count = 1;

    // Two preview panes around the focused terminal, then close the terminal.
    _ = splitIntoPreview(gpa) orelse return error.SplitIntoPreviewFailed;
    _ = splitIntoPreview(gpa) orelse return error.SplitIntoPreviewFailed;

    try std.testing.expectEqual(CloseResult.closed_split, closeFocusedSplit(gpa));

    // Remaining tree: [split, preview, preview]. Focus must land on a LEAF
    // pane (a preview), never on the root split node, so keyboard routing
    // (focusedPreviewPane) still targets a real pane.
    try std.testing.expect(t.focused.idx() < t.tree.nodes.len);
    switch (t.tree.nodes[t.focused.idx()]) {
        .leaf => |pane| switch (pane) {
            .preview => {},
            .terminal => return error.TerminalSurvivedClose,
        },
        .split => return error.FocusedIsSplitNode,
    }
}

test "tab: previewForReuse matches preview panes by kind" {
    resetTestTabGlobals();
    const gpa = std.testing.allocator;

    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.ssh_connection = null;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    surface.title_override_len = 0;

    const t = try gpa.create(TabState);
    t.* = .{
        .kind = .terminal,
        .tree = try SplitTree.init(gpa, &surface),
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .skill_center_session = null,
        .copilot_session = null,
        .right_dock = .{},
    };
    defer {
        t.deinit(gpa);
        gpa.destroy(t);
        resetTestTabGlobals();
    }

    const saved_active = active_tab_state.g_active_tab;
    const saved_count = g_tab_count;
    const saved_tab0 = g_tabs[0];
    defer {
        active_tab_state.g_active_tab = saved_active;
        g_tab_count = saved_count;
        g_tabs[0] = saved_tab0;
    }
    g_tabs[0] = t;
    active_tab_state.g_active_tab = 0;
    g_tab_count = 1;

    // No preview pane at all → null for every kind.
    try std.testing.expect(previewForReuse(gpa, t, .markdown) == null);

    // One markdown pane: markdown matches it, image does not.
    const p1 = splitIntoPreview(gpa) orelse return error.SplitIntoPreviewFailed;
    p1.kind = .markdown;
    const h_md = previewForReuse(gpa, t, .markdown) orelse return error.NoMarkdownMatch;
    switch (t.tree.nodes[h_md.idx()]) {
        .leaf => |pane| switch (pane) {
            .preview => |p| try std.testing.expectEqual(p1, p),
            .terminal => return error.MatchedTerminal,
        },
        .split => return error.MatchedSplit,
    }
    try std.testing.expect(previewForReuse(gpa, t, .image) == null);

    // Add an image pane: each kind now resolves to its own pane.
    const p2 = splitIntoPreview(gpa) orelse return error.SplitIntoPreviewFailed;
    p2.kind = .image;
    const h_img = previewForReuse(gpa, t, .image) orelse return error.NoImageMatch;
    switch (t.tree.nodes[h_img.idx()]) {
        .leaf => |pane| switch (pane) {
            .preview => |p| try std.testing.expectEqual(p2, p),
            .terminal => return error.MatchedTerminal,
        },
        .split => return error.MatchedSplit,
    }
    const h_md2 = previewForReuse(gpa, t, .markdown) orelse return error.NoMarkdownMatch;
    switch (t.tree.nodes[h_md2.idx()]) {
        .leaf => |pane| switch (pane) {
            .preview => |p| try std.testing.expectEqual(p1, p),
            .terminal => return error.MatchedTerminal,
        },
        .split => return error.MatchedSplit,
    }
    // No csv pane exists → null even though other kinds do.
    try std.testing.expect(previewForReuse(gpa, t, .csv) == null);
}

test "tab: previewForReuse prefers the focused same-kind preview" {
    resetTestTabGlobals();
    const gpa = std.testing.allocator;

    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.ssh_connection = null;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    surface.title_override_len = 0;

    const t = try gpa.create(TabState);
    t.* = .{
        .kind = .terminal,
        .tree = try SplitTree.init(gpa, &surface),
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .skill_center_session = null,
        .copilot_session = null,
        .right_dock = .{},
    };
    defer {
        t.deinit(gpa);
        gpa.destroy(t);
        resetTestTabGlobals();
    }

    const saved_active = active_tab_state.g_active_tab;
    const saved_count = g_tab_count;
    const saved_tab0 = g_tabs[0];
    defer {
        active_tab_state.g_active_tab = saved_active;
        g_tab_count = saved_count;
        g_tabs[0] = saved_tab0;
    }
    g_tabs[0] = t;
    active_tab_state.g_active_tab = 0;
    g_tab_count = 1;

    // Two markdown panes; reading order would pick p1, but focusing p2's leaf
    // must win.
    const p1 = splitIntoPreview(gpa) orelse return error.SplitIntoPreviewFailed;
    p1.kind = .markdown;
    const p2 = splitIntoPreview(gpa) orelse return error.SplitIntoPreviewFailed;
    p2.kind = .markdown;

    var h_p2: ?SplitTree.Node.Handle = null;
    for (t.tree.nodes, 0..) |node, i| switch (node) {
        .leaf => |pane| switch (pane) {
            .preview => |p| if (p == p2) {
                h_p2 = @fromBackingInt(@intCast(i));
            },
            .terminal => {},
        },
        .split => {},
    };
    t.focused = h_p2 orelse return error.P2NotInTree;

    const h = previewForReuse(gpa, t, .markdown) orelse return error.NoMatch;
    try std.testing.expectEqual(t.focused, h);
}

test "tab: splitIntoPreviewStacked stacks below the existing preview column" {
    resetTestTabGlobals();
    const gpa = std.testing.allocator;

    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.ssh_connection = null;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    surface.title_override_len = 0;

    const t = try gpa.create(TabState);
    t.* = .{
        .kind = .terminal,
        .tree = try SplitTree.init(gpa, &surface),
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .skill_center_session = null,
        .copilot_session = null,
        .right_dock = .{},
    };
    defer {
        t.deinit(gpa);
        gpa.destroy(t);
        resetTestTabGlobals();
    }

    const saved_active = active_tab_state.g_active_tab;
    const saved_count = g_tab_count;
    const saved_tab0 = g_tabs[0];
    defer {
        active_tab_state.g_active_tab = saved_active;
        g_tab_count = saved_count;
        g_tabs[0] = saved_tab0;
    }
    g_tabs[0] = t;
    active_tab_state.g_active_tab = 0;
    g_tab_count = 1;

    // First preview: no preview exists yet → delegates to the right-edge
    // column split. Tree: [0]=split, [1]=preview, [2]=terminal(focused).
    _ = splitIntoPreviewStacked(gpa) orelse return error.StackedFailed;
    try std.testing.expectEqual(@as(usize, 3), t.tree.nodes.len);
    try std.testing.expectEqual(@as(usize, 2), t.focused.idx());

    // Second preview: splits the existing preview (handle 1) downward.
    // split(at=1): node[1] becomes the new VERTICAL split, old preview moves
    // to the last index, the new pane lands at old_len. Terminal focus (2)
    // is not the split target, so it must not move.
    _ = splitIntoPreviewStacked(gpa) orelse return error.StackedFailed;
    try std.testing.expectEqual(@as(usize, 5), t.tree.nodes.len);
    switch (t.tree.nodes[1]) {
        .split => |s| try std.testing.expectEqual(SplitTree.Split.Layout.vertical, s.layout),
        .leaf => return error.ExpectedSplitNode,
    }

    // Both previews exist; the terminal keeps focus.
    var preview_count: usize = 0;
    var it = t.tree.panes();
    while (it.next()) |entry| {
        switch (entry.pane) {
            .preview => preview_count += 1,
            .terminal => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), preview_count);
    try std.testing.expectEqual(@as(usize, 2), t.focused.idx());
    switch (t.tree.nodes[t.focused.idx()]) {
        .leaf => |pane| switch (pane) {
            .terminal => {},
            .preview => return error.FocusedIsPreview,
        },
        .split => return error.FocusedIsSplit,
    }
}

test "tab: splitIntoPreviewStacked remaps focus when the split target is focused" {
    resetTestTabGlobals();
    const gpa = std.testing.allocator;

    var surface: Surface = undefined;
    surface.ref_count = 1;
    surface.ssh_connection = null;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    surface.title_override_len = 0;

    const t = try gpa.create(TabState);
    t.* = .{
        .kind = .terminal,
        .tree = try SplitTree.init(gpa, &surface),
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .skill_center_session = null,
        .copilot_session = null,
        .right_dock = .{},
    };
    defer {
        t.deinit(gpa);
        gpa.destroy(t);
        resetTestTabGlobals();
    }

    const saved_active = active_tab_state.g_active_tab;
    const saved_count = g_tab_count;
    const saved_tab0 = g_tabs[0];
    defer {
        active_tab_state.g_active_tab = saved_active;
        g_tab_count = saved_count;
        g_tabs[0] = saved_tab0;
    }
    g_tabs[0] = t;
    active_tab_state.g_active_tab = 0;
    g_tab_count = 1;

    // One preview at handle 1; focus it, then stack a second preview. The
    // split target IS the focused node, so focus must follow the original
    // preview to the last index (old_len + 1 = 4).
    const p1 = splitIntoPreviewStacked(gpa) orelse return error.StackedFailed;
    t.focused = @fromBackingInt(1);

    _ = splitIntoPreviewStacked(gpa) orelse return error.StackedFailed;
    try std.testing.expectEqual(@as(usize, 4), t.focused.idx());
    switch (t.tree.nodes[t.focused.idx()]) {
        .leaf => |pane| switch (pane) {
            .preview => |p| try std.testing.expectEqual(p1, p),
            .terminal => return error.FocusedIsTerminal,
        },
        .split => return error.FocusedIsSplit,
    }
}
