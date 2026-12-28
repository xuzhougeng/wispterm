//! WispTerm Remote layout publishing and remote AI control callbacks.

const app_io = @import("../runtime.zig");
const std = @import("std");
const ghostty_vt = @import("ghostty-vt");
const Surface = @import("../Surface.zig");
const SplitTree = @import("../split_tree.zig");
const ai_chat = @import("../assistant/conversation/session.zig");
const ai_history_session = @import("../terminal_agents/sessions/session.zig");
const appwindow_state = @import("state.zig");
const active_tab_state = @import("active_tab.zig");
const remote = @import("../remote_hub.zig");
const right_dock = @import("right_dock.zig");
const remote_snapshot = @import("../remote_snapshot.zig");
const renderer = @import("../renderer.zig");
const surface_snapshots = @import("surface_snapshots.zig");
const live_transcript = @import("../terminal_agents/live_transcript.zig");
const tab = @import("tab.zig");
const thread_message = @import("thread_message.zig");
const window_backend = @import("../platform/window_backend.zig");

pub const AiAgentOpenStatus = remote.AiAgentOpenStatus;

pub const Host = struct {
    hub: ?*remote.Hub,
    window: ?*window_backend.Window,
    state: *appwindow_state.State,
    allocator: ?std.mem.Allocator = null,
    markUiDirty: *const fn () void,
    openDefaultAiAgentForRemote: *const fn () remote.AiAgentOpenStatus,
    /// Open the Copilot sidebar of a terminal tab and return its session.
    /// Null when no usable profile is configured.
    openCopilotForRemote: *const fn (*tab.TabState) ?*ai_chat.Session,
};

pub const RemoteAiInputRequest = struct {
    tab_index: usize,
    target: appwindow_state.RemoteAiInputTarget = .chat,
    data: []u8,
};

pub const RemoteAiAgentOpenRequest = struct {
    request_id: []const u8,
};

const LAYOUT_INTERVAL_MS: i64 = 250;

/// Send the layout, at most once per `LAYOUT_INTERVAL_MS`. A call inside the
/// interval is not lost: `flushLayout` sends the latest state afterwards. While
/// nobody watches, none is built: it holds the text of every terminal.
pub fn syncLayout(host: Host, allocator: std.mem.Allocator) void {
    syncLayoutAt(host, allocator, app_io.milliTimestamp());
}

fn syncLayoutAt(host: Host, allocator: std.mem.Allocator, now_ms: i64) void {
    const hub = host.hub orelse return;
    if (!hub.wantsLayout()) {
        host.state.remote.layout_pending = true;
        return;
    }
    if (!host.state.remote.shouldSendLayout(now_ms, LAYOUT_INTERVAL_MS)) return;

    for (tab.g_tabs[0..tab.g_tab_count]) |maybe_tab| {
        if (chatTabSession(maybe_tab)) |session| session.clearLayoutDirty();
    }
    const layout = buildLayoutJson(host, allocator) catch {
        host.state.remote.layout_pending = true;
        return;
    };
    defer allocator.free(layout);
    hub.sendLayout(layout);
}

/// Main loop, in every iteration that draws no frame: send the layout when one
/// is owed, because `syncLayout` came too soon, an AI Chat session changed in a
/// tab that is not on screen, or somebody started watching. Returns the milliseconds until an owed layout
/// may go out, to bound the idle wait; null when nothing is owed.
///
/// Does nothing while nobody watches. The debt is kept, so whoever comes later
/// gets the current state.
pub fn flushLayout(host: Host, allocator: std.mem.Allocator) ?i64 {
    return flushLayoutAt(host, allocator, app_io.milliTimestamp());
}

fn flushLayoutAt(host: Host, allocator: std.mem.Allocator, now_ms: i64) ?i64 {
    const hub = host.hub orelse return null;
    if (!host.state.remote.layout_pending and !anyChatLayoutDirty() and !hub.layoutOwed()) return null;
    if (hub.transportCount() == 0 or !hub.wantsLayout()) return null;

    const wait_ms = host.state.remote.layoutWaitMs(now_ms, LAYOUT_INTERVAL_MS);
    if (wait_ms > 0) return wait_ms;
    syncLayoutAt(host, allocator, now_ms);
    return null;
}

fn anyChatLayoutDirty() bool {
    for (tab.g_tabs[0..tab.g_tab_count]) |maybe_tab| {
        if (chatTabSession(maybe_tab)) |session| {
            if (session.layoutDirty()) return true;
        }
    }
    return false;
}

/// The session a layout carries for this tab: an AI Chat tab's conversation, or
/// a terminal tab's Copilot sidebar once it has been opened.
fn chatTabSession(maybe_tab: ?*tab.TabState) ?*ai_chat.Session {
    const tab_state = maybe_tab orelse return null;
    return switch (tab_state.kind) {
        .ai_chat => tab_state.ai_chat_session,
        .terminal => tab_state.copilot_session,
        else => null,
    };
}

pub fn buildLayoutJson(host: Host, allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendLayoutJson(host, allocator, &out);
    return out.toOwnedSlice(allocator);
}

fn appendLayoutJson(host: Host, allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8)) !void {
    try out.appendSlice(allocator, "{\"type\":\"layout\",\"activeTab\":");
    try out.print(allocator, "{d}", .{active_tab_state.g_active_tab});
    try out.appendSlice(allocator, ",\"tabs\":[");

    var wrote_tab = false;
    for (0..tab.g_tab_count) |tab_index| {
        const tab_state = tab.g_tabs[tab_index] orelse continue;
        if (wrote_tab) try out.append(allocator, ',');
        wrote_tab = true;

        if (tab_state.kind == .ai_chat) {
            try appendRemoteAiChatTabJson(host, allocator, out, tab_state, tab_index);
            continue;
        }
        if (tab_state.kind == .ai_history) {
            try appendRemoteAiHistoryTabJson(allocator, out, tab_state, tab_index);
            continue;
        }

        try out.appendSlice(allocator, "{\"index\":");
        try out.print(allocator, "{d}", .{tab_index});
        try out.appendSlice(allocator, ",\"title\":\"");
        try remote.appendJsonString(out, allocator, tab_state.getTitle());
        try out.appendSlice(allocator, "\",\"focusedSurfaceId\":\"");
        var focused_surface: ?*Surface = null;
        if (tab_state.focusedSurface()) |focused| {
            focused_surface = focused;
            try remote.appendJsonString(out, allocator, focused.remote_id[0..]);
        }
        try out.append(allocator, '"');
        try surface_snapshots.appendAgentDetectionJson(allocator, out, focused_surface);
        try out.appendSlice(allocator, ",\"surfaces\":[");

        var spatial = tab_state.tree.spatial(allocator) catch null;
        defer if (spatial) |*sp| sp.deinit(allocator);

        var wrote_surface = false;
        var it = tab_state.tree.surfaces();
        while (it.next()) |entry| {
            if (wrote_surface) try out.append(allocator, ',');
            wrote_surface = true;

            try out.appendSlice(allocator, "{\"id\":\"");
            try remote.appendJsonString(out, allocator, entry.surface.remote_id[0..]);
            try out.appendSlice(allocator, "\",\"title\":\"");
            try remote.appendJsonString(out, allocator, entry.surface.getTitle());
            try out.appendSlice(allocator, "\",\"focused\":");
            try out.appendSlice(allocator, if (entry.handle == tab_state.focused) "true" else "false");
            try surface_snapshots.appendAgentDetectionJson(allocator, out, entry.surface);
            try appendAgentTranscriptJson(allocator, out, entry.surface);
            try out.appendSlice(allocator, ",\"cols\":");
            try out.print(allocator, "{d}", .{entry.surface.size.grid.cols});
            try out.appendSlice(allocator, ",\"rows\":");
            try out.print(allocator, "{d}", .{entry.surface.size.grid.rows});
            var cursor_x: usize = 0;
            var cursor_y: usize = 0;
            {
                entry.surface.render_state.mutex.lock();
                defer entry.surface.render_state.mutex.unlock();
                cursor_x = entry.surface.terminal.screens.active.cursor.x;
                cursor_y = entry.surface.terminal.screens.active.cursor.y;
            }
            try out.appendSlice(allocator, ",\"cursorX\":");
            try out.print(allocator, "{d}", .{cursor_x});
            try out.appendSlice(allocator, ",\"cursorY\":");
            try out.print(allocator, "{d}", .{cursor_y});
            try out.appendSlice(allocator, ",\"snapshot\":\"");
            const snapshot = surface_snapshots.buildRemoteSurfaceSnapshotWithModes(allocator, entry.surface, remote_snapshot.default_max_history_rows) catch null;
            defer if (snapshot) |text| allocator.free(text);
            if (snapshot) |text| try remote.appendJsonString(out, allocator, text);
            try out.append(allocator, '"');

            if (spatial) |sp| {
                const slot = sp.slots[entry.handle.idx()];
                try out.appendSlice(allocator, ",\"x\":");
                try out.print(allocator, "{d:.5}", .{@as(f64, @floatCast(slot.x))});
                try out.appendSlice(allocator, ",\"y\":");
                try out.print(allocator, "{d:.5}", .{@as(f64, @floatCast(slot.y))});
                try out.appendSlice(allocator, ",\"w\":");
                try out.print(allocator, "{d:.5}", .{@as(f64, @floatCast(slot.width))});
                try out.appendSlice(allocator, ",\"h\":");
                try out.print(allocator, "{d:.5}", .{@as(f64, @floatCast(slot.height))});
            } else {
                try out.appendSlice(allocator, ",\"x\":0,\"y\":0,\"w\":1,\"h\":1");
            }

            try out.append(allocator, '}');
        }

        try out.append(allocator, ']');
        try appendRemoteCopilotJson(host, allocator, out, tab_state, tab_index);
        try out.append(allocator, '}');
    }

    try out.appendSlice(allocator, "]}");
}

/// `,"copilot":{…}` on a terminal tab. It is a field of the tab, not one more
/// entry in `surfaces`, so clients that do not know it keep their pane layout.
/// The id is there before the sidebar is opened: input to it opens the sidebar.
fn appendRemoteCopilotJson(
    host: Host,
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    tab_state: *tab.TabState,
    tab_index: usize,
) !void {
    registerRemoteAiInputSink(host, tab_index, .copilot);
    try out.appendSlice(allocator, ",\"copilot\":{\"id\":\"");
    try remote.appendJsonString(out, allocator, remoteCopilotSurfaceId(tab_index)[0..]);
    try out.appendSlice(allocator, "\",\"kind\":\"ai_chat\",\"visible\":");
    try out.appendSlice(allocator, if (tab_state.right_dock.showing(.copilot)) "true" else "false");
    try appendSessionSnapshotJson(allocator, out, tab_state.copilot_session);
    try out.append(allocator, '}');
}

/// `,"snapshot":"…","requestInflight":…,"requestStopping":…`
fn appendSessionSnapshotJson(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    maybe_session: ?*ai_chat.Session,
) !void {
    try out.appendSlice(allocator, ",\"snapshot\":\"");
    var request_state: ai_chat.Session.RequestState = .{ .inflight = false, .stopping = false };
    if (maybe_session) |session| {
        request_state = session.requestState();
        const snapshot = session.allocRemoteSnapshot(allocator) catch null;
        defer if (snapshot) |text| allocator.free(text);
        if (snapshot) |text| try remote.appendJsonString(out, allocator, text);
    }
    try out.appendSlice(allocator, "\",\"requestInflight\":");
    try out.appendSlice(allocator, if (request_state.inflight) "true" else "false");
    try out.appendSlice(allocator, ",\"requestStopping\":");
    try out.appendSlice(allocator, if (request_state.stopping) "true" else "false");
}

/// Claude Code / Codex panes additionally carry their session-log tail
/// (`agentTranscript`) and, while waiting on the user, the approval menu parsed
/// from the screen (`agentPrompt`), so phones can render them as a conversation.
fn appendAgentTranscriptJson(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), surface: *Surface) !void {
    const det = surface.agent_detection;
    if (det.app != .claude_code and det.app != .codex) return;
    const cwd = surface.getCwd() orelse surface.getInitialCwd();
    if (surface.agent_transcript.refresh(allocator, det.app, cwd)) |json| {
        try out.appendSlice(allocator, ",\"agentTranscript\":");
        try out.appendSlice(allocator, json);
    }
    if (det.state != .waiting_approval and det.state != .needs_input) return;
    const screen = surface_snapshots.buildRemoteSurfaceSnapshot(allocator, surface, remote_snapshot.agent_max_history_rows) catch return;
    defer allocator.free(screen);
    const prompt = live_transcript.allocPromptJson(allocator, screen) catch null;
    defer if (prompt) |p| allocator.free(p);
    if (prompt) |p| {
        try out.appendSlice(allocator, ",\"agentPrompt\":");
        try out.appendSlice(allocator, p);
    }
}

pub fn remoteAiSurfaceId(tab_index: usize) [16]u8 {
    var id: [16]u8 = undefined;
    _ = std.mem.print(&id, "aichat{d:0>10}", .{tab_index}) catch unreachable;
    return id;
}

pub fn remoteCopilotSurfaceId(tab_index: usize) [16]u8 {
    var id: [16]u8 = undefined;
    _ = std.mem.print(&id, "aidock{d:0>10}", .{tab_index}) catch unreachable;
    return id;
}

pub fn remoteAiHistorySurfaceId(tab_index: usize) [16]u8 {
    var id: [16]u8 = undefined;
    _ = std.mem.print(&id, "aihist{d:0>10}", .{tab_index}) catch unreachable;
    return id;
}

fn registerRemoteAiInputSink(host: Host, tab_index: usize, target: appwindow_state.RemoteAiInputTarget) void {
    const hub = host.hub orelse return;
    const window = host.window orelse return;

    const handle_bits = window_backend.nativeHandleBits(window);
    switch (target) {
        .chat => {
            const sink = host.state.remote.recordAiSink(tab_index, handle_bits) orelse return;
            hub.registerSurface(remoteAiSurfaceId(tab_index), sink, writeAiInput);
        },
        .copilot => {
            const sink = host.state.remote.recordCopilotSink(tab_index, handle_bits) orelse return;
            hub.registerSurface(remoteCopilotSurfaceId(tab_index), sink, writeAiInput);
        },
    }
}

pub fn writeAiInput(ctx: *anyopaque, data: []const u8) void {
    const sink: *appwindow_state.RemoteAiInputSink = @ptrCast(@alignCast(ctx));
    const native_handle = window_backend.nativeHandleFromBits(sink.native_handle_bits) orelse return;
    const request = std.heap.page_allocator.create(RemoteAiInputRequest) catch return;
    request.* = .{
        .tab_index = sink.tab_index,
        .target = sink.target,
        .data = std.heap.page_allocator.dupe(u8, data) catch {
            std.heap.page_allocator.destroy(request);
            return;
        },
    };

    const ok = thread_message.postPointer(native_handle, .remote_ai_input, @intFromPtr(request));
    if (!ok) {
        std.heap.page_allocator.free(request.data);
        std.heap.page_allocator.destroy(request);
    }
}

fn appendRemoteAiChatTabJson(
    host: Host,
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    tab_state: *tab.TabState,
    tab_index: usize,
) !void {
    registerRemoteAiInputSink(host, tab_index, .chat);
    const surface_id = remoteAiSurfaceId(tab_index);
    const title_text = tab_state.getTitle();

    try out.appendSlice(allocator, "{\"index\":");
    try out.print(allocator, "{d}", .{tab_index});
    try out.appendSlice(allocator, ",\"title\":\"");
    try remote.appendJsonString(out, allocator, title_text);
    try out.appendSlice(allocator, "\",\"focusedSurfaceId\":\"");
    try remote.appendJsonString(out, allocator, surface_id[0..]);
    try out.append(allocator, '"');
    try surface_snapshots.appendAgentDetectionJson(allocator, out, null);
    try out.appendSlice(allocator, ",\"surfaces\":[{\"id\":\"");
    try remote.appendJsonString(out, allocator, surface_id[0..]);
    try out.appendSlice(allocator, "\",\"title\":\"");
    try remote.appendJsonString(out, allocator, title_text);
    try out.appendSlice(allocator, "\",\"focused\":true");
    try surface_snapshots.appendAgentDetectionJson(allocator, out, null);
    try out.appendSlice(allocator, ",\"kind\":\"ai_chat\",\"readOnly\":false,\"cols\":120,\"rows\":30,\"cursorX\":0,\"cursorY\":0");
    try appendSessionSnapshotJson(allocator, out, tab_state.ai_chat_session);
    try out.appendSlice(allocator, ",\"x\":0,\"y\":0,\"w\":1,\"h\":1}]}");
}

fn appendRemoteAiHistoryTabJson(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    tab_state: *tab.TabState,
    tab_index: usize,
) !void {
    const surface_id = remoteAiHistorySurfaceId(tab_index);
    const title_text = tab_state.getTitle();

    try out.appendSlice(allocator, "{\"index\":");
    try out.print(allocator, "{d}", .{tab_index});
    try out.appendSlice(allocator, ",\"title\":\"");
    try remote.appendJsonString(out, allocator, title_text);
    try out.appendSlice(allocator, "\",\"focusedSurfaceId\":\"");
    try remote.appendJsonString(out, allocator, surface_id[0..]);
    try out.append(allocator, '"');
    try surface_snapshots.appendAgentDetectionJson(allocator, out, null);
    try out.appendSlice(allocator, ",\"surfaces\":[{\"id\":\"");
    try remote.appendJsonString(out, allocator, surface_id[0..]);
    try out.appendSlice(allocator, "\",\"title\":\"");
    try remote.appendJsonString(out, allocator, title_text);
    try out.appendSlice(allocator, "\",\"focused\":true");
    try surface_snapshots.appendAgentDetectionJson(allocator, out, null);
    // AI History is read-only in remote layouts. Keep it terminal-style so the
    // remote client does not show AI Chat composer/input affordances.
    try out.appendSlice(allocator, ",\"kind\":\"terminal\",\"readOnly\":true,\"cols\":120,\"rows\":30,\"cursorX\":0,\"cursorY\":0,\"snapshot\":\"Sessions\\n");
    try remote.appendJsonString(out, allocator, title_text);
    try out.appendSlice(allocator, "\",\"x\":0,\"y\":0,\"w\":1,\"h\":1}]}");
}

pub fn handleAiInputRequest(request: *RemoteAiInputRequest, host: Host) void {
    defer {
        std.heap.page_allocator.free(request.data);
        std.heap.page_allocator.destroy(request);
    }
    if (request.tab_index >= tab.g_tab_count) return;
    const tab_state = tab.g_tabs[request.tab_index] orelse return;
    const session = switch (request.target) {
        .chat => if (tab_state.kind == .ai_chat) tab_state.ai_chat_session else null,
        .copilot => if (tab_state.kind == .terminal) host.openCopilotForRemote(tab_state) else null,
    } orelse return;
    session.applyRemoteInput(request.data);
    host.markUiDirty();
}

pub fn handleAiAgentOpenRequest(request: *RemoteAiAgentOpenRequest, host: Host) void {
    const hub = host.hub orelse return;

    const status = host.openDefaultAiAgentForRemote();
    hub.sendAiAgentOpenResult(request.request_id, status);

    if (status == .opened) {
        host.state.remote.forceNextLayout();
        if (host.allocator) |alloc| syncLayout(host, alloc);
    }
}

fn noopMarkUiDirty() void {}

fn failOpenDefaultAiAgentForRemote() remote.AiAgentOpenStatus {
    return .failed;
}

fn failOpenCopilotForRemote(_: *tab.TabState) ?*ai_chat.Session {
    return null;
}

fn testHost(state: *appwindow_state.State, allocator: std.mem.Allocator) Host {
    return .{
        .hub = null,
        .window = null,
        .state = state,
        .allocator = allocator,
        .markUiDirty = noopMarkUiDirty,
        .openDefaultAiAgentForRemote = failOpenDefaultAiAgentForRemote,
        .openCopilotForRemote = failOpenCopilotForRemote,
    };
}

fn resetTestTabs() void {
    for (0..tab.MAX_TABS) |idx| tab.g_tabs[idx] = null;
    tab.g_tab_count = 0;
    active_tab_state.g_active_tab = 0;
}

test "remote sync: layout serializes ai_history as non-terminal surface" {
    const allocator = std.testing.allocator;
    resetTestTabs();
    defer resetTestTabs();
    var state = appwindow_state.State{};

    var session = ai_history_session.Session.init(allocator, .{
        .id = "local-history",
        .name = "Local History",
        .target = .local,
    });
    defer session.deinit();
    var tab_state = tab.TabState{
        .kind = .ai_history,
        .tree = .empty,
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = &session,
        .copilot_session = null,
    };
    tab.g_tabs[0] = &tab_state;
    tab.g_tab_count = 1;

    const json = try buildLayoutJson(testHost(&state, allocator), allocator);
    defer allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"terminal\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"ai_chat\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"readOnly\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"surfaces\":[]") == null);
}

test "remote sync: build layout json includes agent metadata from terminal snapshots" {
    const allocator = std.testing.allocator;
    resetTestTabs();
    defer resetTestTabs();
    var state = appwindow_state.State{};

    var surface: Surface = undefined;
    surface.terminal = try ghostty_vt.Terminal.init(std.testing.io, allocator, .{
        .cols = 12,
        .rows = 4,
        .max_scrollback_bytes = 16,
        .default_modes = .{ .grapheme_cluster = true },
    });
    defer surface.terminal.deinit(allocator);
    surface.render_state = renderer.State.init(&surface.terminal);
    surface.size = .{};
    surface.size.grid.cols = 12;
    surface.size.grid.rows = 4;
    surface.ref_count = 1;
    surface.title_override_len = 0;
    surface.osc7_title_len = 0;
    surface.window_title_len = 0;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    surface.agent_transcript = .{};
    surface.agent_detection = .{
        .app = .codex,
        .state = .waiting_approval,
        .confidence = 88,
    };
    @memcpy(surface.remote_id[0..], "term000000000001");

    var tab_state = tab.TabState{
        .kind = .terminal,
        .tree = try SplitTree.init(allocator, &surface),
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .copilot_session = null,
    };
    defer tab_state.tree.deinit();
    tab.g_tabs[0] = &tab_state;
    tab.g_tab_count = 1;

    const json = try buildLayoutJson(testHost(&state, allocator), allocator);
    defer allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"agentApp\":\"codex\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"agentState\":\"waiting_approval\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"agentBadge\":\"ask\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"agentConfidence\":88") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"id\":\"term000000000001\"") != null);
}

const LayoutRecorder = struct {
    count: usize = 0,
    last: [4096]u8 = undefined,
    last_len: usize = 0,

    fn send(ctx: *anyopaque, message: []const u8) void {
        const self: *LayoutRecorder = @ptrCast(@alignCast(ctx));
        self.count += 1;
        self.last_len = @min(message.len, self.last.len);
        @memcpy(self.last[0..self.last_len], message[0..self.last_len]);
    }

    fn contains(self: *const LayoutRecorder, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.last[0..self.last_len], needle) != null;
    }
};

fn testChatTab(session: *ai_chat.Session) tab.TabState {
    return .{
        .kind = .ai_chat,
        .tree = .empty,
        .focused = .root,
        .ai_chat_session = session,
        .ai_history_session = null,
        .copilot_session = null,
    };
}

/// What the request thread does when a tool blocks in `requestApproval`.
fn testRaiseApproval(session: *ai_chat.Session) void {
    session.approval_mutex.lock();
    const tool = "write_file";
    @memcpy(session.approval_tool_buf[0..tool.len], tool);
    session.approval_tool_len = tool.len;
    session.approval_pending = true;
    session.approval_mutex.unlock();
    testSetStatus(session, "Approval needed");
}

fn testSetStatus(session: *ai_chat.Session, status: []const u8) void {
    session.mutex.lock();
    defer session.mutex.unlock();
    session.setStatusLocked(status);
}

test "remote sync: an approval in a tab that is not painted reaches the transport once" {
    const allocator = std.testing.allocator;
    resetTestTabs();
    defer resetTestTabs();
    var state = appwindow_state.State{};
    var hub = remote.Hub.init(allocator);
    defer hub.deinit();
    var recorder = LayoutRecorder{};
    hub.addTransport(&recorder, LayoutRecorder.send);

    var session = ai_chat.Session{ .allocator = allocator };
    var tab_state = testChatTab(&session);
    tab.g_tabs[0] = &tab_state;
    tab.g_tab_count = 1;

    var host = testHost(&state, allocator);
    host.hub = &hub;

    // A frame sends the layout while the tool is still running.
    testSetStatus(&session, "Running tools...");
    syncLayoutAt(host, allocator, 1_000);
    try std.testing.expectEqual(@as(usize, 1), recorder.count);
    try std.testing.expect(recorder.contains("Running tools..."));
    try std.testing.expectEqual(@as(?i64, null), flushLayoutAt(host, allocator, 1_010));

    // The tool blocks on approval. No frame follows.
    testRaiseApproval(&session);
    try std.testing.expectEqual(@as(?i64, 150), flushLayoutAt(host, allocator, 1_100));
    try std.testing.expectEqual(@as(usize, 1), recorder.count);
    try std.testing.expectEqual(@as(?i64, null), flushLayoutAt(host, allocator, 1_250));
    try std.testing.expectEqual(@as(usize, 2), recorder.count);
    try std.testing.expect(recorder.contains("Approval needed"));
    try std.testing.expect(recorder.contains("write_file"));

    // Nothing changed since: no layout is built again, however long we wait.
    const sent_ms = state.remote.layout_last_ms;
    try std.testing.expectEqual(@as(?i64, null), flushLayoutAt(host, allocator, 9_000));
    try std.testing.expectEqual(sent_ms, state.remote.layout_last_ms);
    try std.testing.expectEqual(@as(usize, 2), recorder.count);
}

test "remote sync: without a transport a change waits for the next client" {
    const allocator = std.testing.allocator;
    resetTestTabs();
    defer resetTestTabs();
    var state = appwindow_state.State{};
    var hub = remote.Hub.init(allocator);
    defer hub.deinit();

    var session = ai_chat.Session{ .allocator = allocator };
    var tab_state = testChatTab(&session);
    tab.g_tabs[0] = &tab_state;
    tab.g_tab_count = 1;

    var host = testHost(&state, allocator);
    host.hub = &hub;

    testRaiseApproval(&session);
    try std.testing.expectEqual(@as(?i64, null), flushLayoutAt(host, allocator, 1_000));
    try std.testing.expectEqual(@as(i64, 0), state.remote.layout_last_ms);

    var recorder = LayoutRecorder{};
    hub.addTransport(&recorder, LayoutRecorder.send);
    try std.testing.expectEqual(@as(?i64, null), flushLayoutAt(host, allocator, 2_000));
    try std.testing.expectEqual(@as(usize, 1), recorder.count);
    try std.testing.expect(recorder.contains("Approval needed"));
}

test "remote sync: nothing is built while nobody watches, and a viewer gets a layout without a frame" {
    const allocator = std.testing.allocator;
    resetTestTabs();
    defer resetTestTabs();
    var state = appwindow_state.State{};
    var hub = remote.Hub.init(allocator);
    defer hub.deinit();
    var recorder = LayoutRecorder{};
    hub.addTransport(&recorder, LayoutRecorder.send);

    var session = ai_chat.Session{ .allocator = allocator };
    var tab_state = testChatTab(&session);
    tab.g_tabs[0] = &tab_state;
    tab.g_tab_count = 1;
    var host = testHost(&state, allocator);
    host.hub = &hub;
    syncLayoutAt(host, allocator, 1_000);
    try std.testing.expectEqual(@as(usize, 1), recorder.count);

    _ = hub.setWatched(&recorder, false);
    testSetStatus(&session, "Running tools...");
    syncLayoutAt(host, allocator, 5_000);
    try std.testing.expectEqual(@as(?i64, null), flushLayoutAt(host, allocator, 6_000));
    try std.testing.expectEqual(@as(usize, 1), recorder.count);
    try std.testing.expectEqual(@as(i64, 1_000), state.remote.layout_last_ms);

    // Somebody opens the web console, and nothing on screen changes.
    _ = hub.setWatched(&recorder, true);
    try std.testing.expectEqual(@as(?i64, null), flushLayoutAt(host, allocator, 7_000));
    try std.testing.expectEqual(@as(usize, 2), recorder.count);
    try std.testing.expect(recorder.contains("\"resync\":true"));
    try std.testing.expect(recorder.contains("Running tools..."));
    try std.testing.expectEqual(@as(?i64, null), flushLayoutAt(host, allocator, 8_000));
    try std.testing.expectEqual(@as(usize, 2), recorder.count);

    // Again, with nothing at all changed in between.
    _ = hub.setWatched(&recorder, false);
    _ = hub.setWatched(&recorder, true);
    try std.testing.expectEqual(@as(?i64, null), flushLayoutAt(host, allocator, 9_000));
    try std.testing.expectEqual(@as(usize, 3), recorder.count);
}

fn testOpenCopilot(tab_state: *tab.TabState) ?*ai_chat.Session {
    _ = right_dock.show(&tab_state.right_dock, .copilot);
    return tab_state.copilot_session;
}

fn testInput(tab_index: usize, target: appwindow_state.RemoteAiInputTarget, text: []const u8) !*RemoteAiInputRequest {
    const request = try std.heap.page_allocator.create(RemoteAiInputRequest);
    request.* = .{ .tab_index = tab_index, .target = target, .data = try std.heap.page_allocator.dupe(u8, text) };
    return request;
}

test "remote sync: a terminal tab carries its copilot sidebar and takes input for it" {
    const allocator = std.testing.allocator;
    resetTestTabs();
    defer resetTestTabs();
    var state = appwindow_state.State{};

    var session = ai_chat.Session{ .allocator = allocator };
    var tab_state = tab.TabState{
        .kind = .terminal,
        .tree = .empty,
        .focused = .root,
        .ai_chat_session = null,
        .ai_history_session = null,
        .copilot_session = null,
    };
    tab.g_tabs[0] = &tab_state;
    tab.g_tab_count = 1;
    var host = testHost(&state, allocator);
    host.openCopilotForRemote = testOpenCopilot;

    // Before the sidebar is opened: an id to write to, and nothing to show.
    {
        const json = try buildLayoutJson(host, allocator);
        defer allocator.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        const tab_json = parsed.value.object.get("tabs").?.array.items[0].object;
        try std.testing.expectEqual(@as(usize, 0), tab_json.get("surfaces").?.array.items.len);
        const copilot = tab_json.get("copilot").?.object;
        try std.testing.expectEqualStrings("aidock0000000000", copilot.get("id").?.string);
        try std.testing.expect(!copilot.get("visible").?.bool);
        try std.testing.expectEqualStrings("", copilot.get("snapshot").?.string);
    }

    // Input for the chat of a terminal tab goes nowhere; input for the copilot
    // opens the sidebar and reaches its session.
    tab_state.copilot_session = &session;
    handleAiInputRequest(try testInput(0, .chat, "lost"), host);
    try std.testing.expect(!tab_state.right_dock.showing(.copilot));
    handleAiInputRequest(try testInput(0, .copilot, "install it"), host);
    try std.testing.expect(tab_state.right_dock.showing(.copilot));
    try std.testing.expectEqualStrings("install it", session.input());

    testRaiseApproval(&session);
    try std.testing.expect(anyChatLayoutDirty());
    const json = try buildLayoutJson(host, allocator);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"visible\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "Approval needed") != null);
}
