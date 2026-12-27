//! Agent terminal control (wisptermctl) API and UI-published caches.

const app_io = @import("../runtime.zig");
const std = @import("std");
const Surface = @import("../Surface.zig");
const remote = @import("../remote_hub.zig");
const remote_snapshot = @import("../remote_snapshot.zig");
const ctl_control = @import("../ctl/control.zig");
const ctl_protocol = @import("../ctl/protocol.zig");
const activity = &@import("../ctl/activity.zig").shared;
const ctl_key_encode = @import("ctl_key_encode.zig");
const surface_registry = @import("../surface_registry.zig");
const window_backend = @import("../platform/window_backend.zig");
const active_tab_state = @import("active_tab.zig");
const tab = @import("tab.zig");
const surface_snapshots = @import("surface_snapshots.zig");

var g_agent_control_enabled = std.atomic.Value(bool).init(false);
var g_ctl_ctx: u8 = 0;
var g_ctl_panes_mutex: app_io.Mutex = .{};
var g_ctl_panes_json: []u8 = &.{}; // page_allocator-owned latest panes JSON
// Atomic: syncPanes runs from every window's render thread (the panes cache
// is process-global, last-writer-wins - acceptable, matching the relay layout
// sync). The timestamp must be touched atomically to avoid a data race.
var g_ctl_panes_last_ms = std.atomic.Value(i64).init(0);

// Overlay semantic state for `ui-state`, published the same way as panes: the UI
// thread serializes the threadlocal command-center globals on the render tick,
// the ctl server thread only ever reads this buffer under the mutex.
var g_ctl_ui_state_mutex: app_io.Mutex = .{};
var g_ctl_ui_state_json: []u8 = &.{}; // page_allocator-owned latest ui-state JSON
var g_ctl_ui_state_last_ms = std.atomic.Value(i64).init(0);

/// This window drew a frame whose panes or ui-state the throttle held back.
/// Frames are drawn on demand, so there may be no later one to publish them:
/// `flushPublished` does, from the idle branch of the loop.
threadlocal var g_publish_owed = false;
const publish_interval_ms: i64 = 200;

const ctl_default_rows: u32 = 1000;

pub const BuildUiStateJsonFn = *const fn (allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8)) anyerror!void;
var g_build_ui_state_json: ?BuildUiStateJsonFn = null;

pub fn setUiStateBuilder(builder: BuildUiStateJsonFn) void {
    g_build_ui_state_json = builder;
}

// --- spawn (new-tab) queue: server thread enqueues, UI thread drains ---
// Tab creation touches threadlocal tab state + GPU resources, so it can't run on
// the ctl server thread. The server copies cwd+command into this queue and wakes
// the UI loop; drainSpawnQueue() (render tick) does the actual spawn and records
// the new surface id against the request's ticket for `spawn-result`.
pub const SpawnRequest = struct {
    cwd: []const u8,
    command: []const u8,
    /// Agent kind label ("" = none): the handler seeds the new surface's
    /// screen-detection identity with it.
    kind: []const u8,
    split: ctl_protocol.SpawnSplit,
};
/// UI-thread spawn handler: returns the new surface (null on failure).
pub const SpawnFn = *const fn (req: SpawnRequest) ?*Surface;
var g_spawn_handler: ?SpawnFn = null;
/// `restore-tabs-on-startup`, as last seen by a window. Read by the server thread.
var g_restores_panes = std.atomic.Value(bool).init(false);
var g_spawn_mutex: app_io.Mutex = .{};
const SpawnItem = struct { ticket: u32, cwd: []u8, command: []u8, kind: []u8, split: ctl_protocol.SpawnSplit, label: ctl_protocol.Label, persist: bool }; // page_allocator-owned
var g_spawn_queue: std.ArrayListUnmanaged(SpawnItem) = .empty;
// The UI thread owns this batch while it creates terminals without the
// mutex. Keep the tickets visible to spawn-result until outcomes are ready.
var g_spawn_in_flight: []const SpawnItem = &.{};
var g_spawn_next_ticket: u32 = 1;
// ponytail: bounded so a wedged UI thread can't grow this without limit; 32
// queued tab spawns is far past any real burst. Raise if it ever bites.
const MAX_SPAWN_QUEUE = 32;

// --- close queue ---
// Like spawn, and with tickets from the same counter. But a pane can only be
// closed on the thread of the window that has it, so every window looks through
// the queue and takes just its own; an entry stays until its outcome is known.
pub const CloseOutcome = enum {
    closed,
    /// The pane is all that is left in its window, and was left open.
    last_pane,
    /// The calling window has no such pane.
    not_here,
};
/// UI-thread close handler, called once per window until one has the pane.
pub const CloseFn = *const fn (surface_id: []const u8) CloseOutcome;
var g_close_handler: ?CloseFn = null;
const CloseItem = struct { ticket: u32, surface_id: [16]u8 };
const MAX_CLOSE_QUEUE = 32;
var g_close_queue: [MAX_CLOSE_QUEUE]CloseItem = undefined; // under g_spawn_mutex
var g_close_count: usize = 0;

/// Outcome of a drained spawn or close, kept in a small ring so `spawn-result`
/// can be polled after the fact. Written by the UI thread, read by the server
/// thread, both under g_spawn_mutex.
const SpawnOutcome = struct {
    ticket: u32,
    surface_id: [16]u8,
    result: enum { opened, not_opened, closed, last_pane },
};
const MAX_SPAWN_OUTCOMES = 64;
var g_spawn_outcomes: [MAX_SPAWN_OUTCOMES]SpawnOutcome = undefined;
var g_spawn_outcome_count: usize = 0;
var g_spawn_outcome_next: usize = 0;

pub fn setSpawnHandler(h: SpawnFn) void {
    g_spawn_handler = h;
}

/// UI thread, every frame: whether a restart restores panes, which
/// `run --persist` depends on.
pub fn setRestoresPanes(on: bool) void {
    g_restores_panes.store(on, .monotonic);
}

fn ctlCanPersist(ctx: *anyopaque) bool {
    _ = ctx;
    return g_restores_panes.load(.monotonic);
}

pub fn setCloseHandler(h: CloseFn) void {
    g_close_handler = h;
}

pub fn enable() void {
    g_agent_control_enabled.store(true, .release);
}

fn ctlListPanes(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!?[]u8 {
    _ = ctx;
    g_ctl_panes_mutex.lock();
    defer g_ctl_panes_mutex.unlock();
    if (g_ctl_panes_json.len == 0) return null;
    return try allocator.dupe(u8, g_ctl_panes_json);
}

fn ctlGetText(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, recent: ?u32) anyerror!?[]u8 {
    _ = ctx;
    // Cross-platform + UAF-safe: the registry blocks Surface.deinit for the
    // duration of the snapshot, and the id match rejects a reused pointer.
    const ptr = surface_registry.acquireById(id) orelse return null;
    defer surface_registry.release();
    const surface: *Surface = @ptrCast(@alignCast(ptr));
    const want: usize = if (recent) |r| r else ctl_default_rows;
    const rows = @min(want, remote_snapshot.default_max_history_rows);
    return try surface_snapshots.buildRemoteSurfaceSnapshot(allocator, surface, rows);
}

fn ctlSendText(ctx: *anyopaque, id: []const u8, data: []const u8) bool {
    _ = ctx;
    const ptr = surface_registry.acquireById(id) orelse return false;
    defer surface_registry.release();
    const surface: *Surface = @ptrCast(@alignCast(ptr));
    surface.queuePtyWrite(data) catch |err| {
        std.log.scoped(.control).warn(
            "dropped control write ({d} bytes): {s}",
            .{ data.len, @errorName(err) },
        );
        return false;
    };
    return true;
}

/// `send-keys`: encode with the surface's live key encoder state and queue
/// the whole sequence as one PTY write, so a chord cannot be split by the
/// agent's own output between keys.
fn ctlSendKeys(ctx: *anyopaque, id: []const u8, keys: []const ctl_control.key_names.Spec) ctl_control.SendKeysResult {
    _ = ctx;
    const ptr = surface_registry.acquireById(id) orelse return .surface_not_found;
    defer surface_registry.release();
    const surface: *Surface = @ptrCast(@alignCast(ptr));
    // The IO thread mutates terminal modes under render_state.mutex.
    const opts = blk: {
        surface.render_state.mutex.lock();
        defer surface.render_state.mutex.unlock();
        break :blk ctl_key_encode.optionsForTerminal(&surface.terminal);
    };
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.heap.page_allocator);
    ctl_key_encode.encodeAll(std.heap.page_allocator, opts, keys, &bytes) catch |err| switch (err) {
        error.UnencodableKey => return .unencodable_key,
        error.OutOfMemory => return .surface_not_found,
    };
    surface.queuePtyWrite(bytes.items) catch |err| {
        std.log.scoped(.control).warn(
            "dropped control key write ({d} bytes): {s}",
            .{ bytes.items.len, @errorName(err) },
        );
        return .surface_not_found;
    };
    return .ok;
}

fn ctlUiState(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!?[]u8 {
    _ = ctx;
    g_ctl_ui_state_mutex.lock();
    defer g_ctl_ui_state_mutex.unlock();
    if (g_ctl_ui_state_json.len == 0) return null;
    return try allocator.dupe(u8, g_ctl_ui_state_json);
}

/// Server thread: queue a new-terminal request for the UI thread, then wake it.
/// Returns the ticket to poll with `spawn-result`, or null if no handler is
/// wired up or the queue is full.
fn ctlSpawn(ctx: *anyopaque, cwd: []const u8, command: []const u8, opts: ctl_control.SpawnOptions) ?u32 {
    _ = ctx;
    if (g_spawn_handler == null) return null;
    const ticket = enqueueSpawn(cwd, command, opts) orelse return null;
    window_backend.postWakeup();
    return ticket;
}

fn enqueueSpawn(cwd: []const u8, command: []const u8, opts: ctl_control.SpawnOptions) ?u32 {
    const a = std.heap.page_allocator;
    g_spawn_mutex.lock();
    defer g_spawn_mutex.unlock();
    if (g_spawn_queue.items.len >= MAX_SPAWN_QUEUE) return null;
    // Explicit frees: this function returns an optional, not an error union,
    // so `errdefer` would never run on these `return null` paths.
    const cwd_owned = a.dupe(u8, cwd) catch return null;
    const cmd_owned = a.dupe(u8, command) catch {
        a.free(cwd_owned);
        return null;
    };
    const kind_owned = a.dupe(u8, opts.kind) catch {
        a.free(cmd_owned);
        a.free(cwd_owned);
        return null;
    };
    g_spawn_queue.append(a, .{ .ticket = g_spawn_next_ticket, .cwd = cwd_owned, .command = cmd_owned, .kind = kind_owned, .split = opts.split, .label = opts.label, .persist = opts.persist }) catch {
        a.free(kind_owned);
        a.free(cmd_owned);
        a.free(cwd_owned);
        return null;
    };
    return takeTicketLocked();
}

fn takeTicketLocked() u32 {
    const ticket = g_spawn_next_ticket;
    g_spawn_next_ticket +%= 1;
    if (g_spawn_next_ticket == 0) g_spawn_next_ticket = 1;
    return ticket;
}

fn recordSpawnOutcome(ticket: u32, surface: ?*Surface) void {
    g_spawn_mutex.lock();
    defer g_spawn_mutex.unlock();
    recordOutcomeLocked(.{
        .ticket = ticket,
        .surface_id = if (surface) |s| s.remote_id else @splat(0),
        .result = if (surface != null) .opened else .not_opened,
    });
}

fn recordOutcomeLocked(outcome: SpawnOutcome) void {
    g_spawn_outcomes[g_spawn_outcome_next] = outcome;
    g_spawn_outcome_next = (g_spawn_outcome_next + 1) % MAX_SPAWN_OUTCOMES;
    if (g_spawn_outcome_count < MAX_SPAWN_OUTCOMES) g_spawn_outcome_count += 1;
}

/// Server thread: JSON for a spawn ticket (see `Control.VTable.spawn_result`).
fn ctlSpawnResult(ctx: *anyopaque, allocator: std.mem.Allocator, ticket: u32) anyerror!?[]u8 {
    _ = ctx;
    g_spawn_mutex.lock();
    defer g_spawn_mutex.unlock();
    for (g_spawn_outcomes[0..g_spawn_outcome_count]) |o| {
        if (o.ticket != ticket) continue;
        switch (o.result) {
            .opened, .closed => {},
            .not_opened => return try allocator.dupe(u8, "{\"failed\":true}"),
            .last_pane => return try allocator.dupe(u8, "{\"failed\":true,\"error\":\"not closed: it is the last pane of its window\"}"),
        }
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, if (o.result == .closed) "{\"closed\":true,\"surfaceId\":\"" else "{\"surfaceId\":\"");
        try remote.appendJsonString(&out, allocator, o.surface_id[0..]);
        try out.appendSlice(allocator, "\"}");
        return try out.toOwnedSlice(allocator);
    }
    for (g_spawn_queue.items) |item| {
        if (item.ticket == ticket) return try allocator.dupe(u8, "{\"pending\":true}");
    }
    for (g_spawn_in_flight) |*item| {
        if (item.ticket == ticket) return try allocator.dupe(u8, "{\"pending\":true}");
    }
    for (g_close_queue[0..g_close_count]) |item| {
        if (item.ticket == ticket) return try allocator.dupe(u8, "{\"pending\":true}");
    }
    return null;
}

/// Server thread: queue a pane to be closed, then wake the windows.
fn ctlClose(ctx: *anyopaque, id: []const u8) ctl_control.CloseResult {
    _ = ctx;
    if (g_close_handler == null) return .unavailable;
    if (!surfaceIsLive(id)) return .surface_not_found;
    const ticket = enqueueClose(id) orelse return .unavailable;
    window_backend.postWakeup();
    return .{ .ticket = ticket };
}

fn surfaceIsLive(id: []const u8) bool {
    if (surface_registry.acquireById(id) == null) return false;
    surface_registry.release();
    return true;
}

fn enqueueClose(id: []const u8) ?u32 {
    if (id.len != 16) return null;
    g_spawn_mutex.lock();
    defer g_spawn_mutex.unlock();
    if (g_close_count == MAX_CLOSE_QUEUE) return null;
    const ticket = takeTicketLocked();
    g_close_queue[g_close_count] = .{ .ticket = ticket, .surface_id = id[0..16].* };
    g_close_count += 1;
    return ticket;
}

/// UI thread: close the queued panes this window has. Called from the render
/// loop of every window.
pub fn drainCloseQueue() void {
    const handler = g_close_handler orelse return;
    // Closing takes locks of its own and can take a while, so work on a copy.
    var items: [MAX_CLOSE_QUEUE]CloseItem = undefined;
    g_spawn_mutex.lock();
    const count = g_close_count;
    @memcpy(items[0..count], g_close_queue[0..count]);
    g_spawn_mutex.unlock();

    for (items[0..count]) |item| {
        switch (handler(&item.surface_id)) {
            .closed => finishClose(item, .closed),
            .last_pane => finishClose(item, .last_pane),
            // Another window's, unless it went away by itself in the meantime.
            .not_here => if (!surfaceIsLive(&item.surface_id)) finishClose(item, .closed),
        }
    }
}

fn finishClose(item: CloseItem, result: @FieldType(SpawnOutcome, "result")) void {
    g_spawn_mutex.lock();
    defer g_spawn_mutex.unlock();
    // The window that has the pane and one that sees it gone can both get
    // here; the first settles it.
    for (g_close_queue[0..g_close_count], 0..) |queued, i| {
        if (queued.ticket != item.ticket) continue;
        g_close_count -= 1;
        g_close_queue[i] = g_close_queue[g_close_count];
        return recordOutcomeLocked(.{ .ticket = item.ticket, .surface_id = item.surface_id, .result = result });
    }
}

/// UI thread: spawn every queued terminal. Called from the render loop. No-op
/// when the queue is empty or no handler is registered.
pub fn drainSpawnQueue() void {
    const handler = g_spawn_handler orelse return;
    const a = std.heap.page_allocator;
    g_spawn_mutex.lock();
    // Every window can drain. Only one may own a batch at a time.
    if (g_spawn_queue.items.len == 0 or g_spawn_in_flight.len != 0) {
        g_spawn_mutex.unlock();
        return;
    }
    var items = g_spawn_queue; // move ownership out; process unlocked
    g_spawn_queue = .empty;
    g_spawn_in_flight = items.items;
    g_spawn_mutex.unlock();
    defer {
        g_spawn_mutex.lock();
        g_spawn_in_flight = &.{};
        g_spawn_mutex.unlock();
        items.deinit(a);
    }
    for (items.items) |item| {
        const surface = @import("../ctl/activity.zig").withSpawnLabel(item.label, handler, SpawnRequest{
            .cwd = item.cwd,
            .command = item.command,
            .kind = item.kind,
            .split = item.split,
        });
        if (item.persist) if (surface) |s| {
            s.persist = true;
        };
        activity.finishSpawn(item.label, if (surface) |s| s.remote_id else null);
        recordSpawnOutcome(item.ticket, surface);
        a.free(item.cwd);
        a.free(item.command);
        a.free(item.kind);
    }
}

pub fn clearSpawnQueue() void {
    const a = std.heap.page_allocator;
    g_spawn_mutex.lock();
    defer g_spawn_mutex.unlock();
    for (g_spawn_queue.items) |item| {
        activity.finishSpawn(item.label, null);
        a.free(item.cwd);
        a.free(item.command);
        a.free(item.kind);
    }
    g_spawn_queue.deinit(a);
    g_spawn_queue = .empty;
}

/// Server thread: the surface's published agent detection as JSON. Reads the
/// cross-thread mirror, so no UI-thread state is touched.
fn ctlAgentState(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) anyerror!?[]u8 {
    _ = ctx;
    const ptr = surface_registry.acquireById(id) orelse return null;
    defer surface_registry.release();
    const surface: *Surface = @ptrCast(@alignCast(ptr));
    surface.render_state.mutex.lock();
    defer surface.render_state.mutex.unlock();
    const det = surface.agentDetectionShared();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"id\":\"");
    try remote.appendJsonString(&out, allocator, id);
    try out.append(allocator, '"');
    try surface_snapshots.appendAgentDetectionValuesJson(allocator, &out, det);
    if (activity.lookup(id, false)) |job| {
        if (job.session) |session| {
            try out.print(allocator, ",\"agentSession\":{{\"app\":\"{s}\",\"id\":\"{s}\"}}", .{ @tagName(session.provider), session.idSlice() });
        }
    }
    if (try surface.program_statuses.primaryJson(allocator)) |json| {
        defer allocator.free(json);
        try out.appendSlice(allocator, ",\"programStatus\":");
        try out.appendSlice(allocator, json);
    }
    try out.append(allocator, '}');
    return try out.toOwnedSlice(allocator);
}

const ctl_vtable = ctl_control.Control.VTable{
    .list_panes = ctlListPanes,
    .get_text = ctlGetText,
    .send_text = ctlSendText,
    .send_keys = ctlSendKeys,
    .ui_state = ctlUiState,
    .spawn = ctlSpawn,
    .agent_state = ctlAgentState,
    .spawn_result = ctlSpawnResult,
    .close = ctlClose,
    .can_persist = ctlCanPersist,
};

/// The Control the agent-control server drives. Backed by process-global state,
/// so the dummy ctx is unused.
pub fn control() ctl_control.Control {
    return .{ .ctx = &g_ctl_ctx, .vtable = &ctl_vtable, .activity = activity };
}

pub fn clearPanesCache() void {
    g_ctl_panes_mutex.lock();
    defer g_ctl_panes_mutex.unlock();
    if (g_ctl_panes_json.len != 0) std.heap.page_allocator.free(g_ctl_panes_json);
    g_ctl_panes_json = &.{};
}

/// UI-thread: publish a fresh panes JSON snapshot (throttled). Called from the
/// render loop next to syncRemoteLayout. No-op unless ctl is enabled.
pub fn syncPanes(allocator: std.mem.Allocator) void {
    if (!g_agent_control_enabled.load(.acquire)) return;
    const now = app_io.milliTimestamp();
    if (now - g_ctl_panes_last_ms.load(.monotonic) < publish_interval_ms) {
        g_publish_owed = true;
        return;
    }
    g_ctl_panes_last_ms.store(now, .monotonic);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    appendPanesJson(allocator, &out) catch return;

    const owned = std.heap.page_allocator.dupe(u8, out.items) catch return;
    g_ctl_panes_mutex.lock();
    defer g_ctl_panes_mutex.unlock();
    if (g_ctl_panes_json.len != 0) std.heap.page_allocator.free(g_ctl_panes_json);
    g_ctl_panes_json = owned;
}

/// UI-thread: publish what a throttled frame left unpublished, once the
/// throttle allows it. Called whenever the loop is about to wait.
pub fn flushPublished(allocator: std.mem.Allocator) void {
    if (!g_publish_owed) return;
    g_publish_owed = false; // set again by whichever is still too early
    syncPanes(allocator);
    syncUiState(allocator);
}

pub fn clearUiStateCache() void {
    g_ctl_ui_state_mutex.lock();
    defer g_ctl_ui_state_mutex.unlock();
    if (g_ctl_ui_state_json.len != 0) std.heap.page_allocator.free(g_ctl_ui_state_json);
    g_ctl_ui_state_json = &.{};
}

/// UI-thread: publish a fresh overlay ui-state JSON snapshot (throttled). Called
/// from the render loop next to syncPanes. No-op unless ctl is enabled.
pub fn syncUiState(allocator: std.mem.Allocator) void {
    if (!g_agent_control_enabled.load(.acquire)) return;
    const build_ui_state_json = g_build_ui_state_json orelse return;
    const now = app_io.milliTimestamp();
    if (now - g_ctl_ui_state_last_ms.load(.monotonic) < publish_interval_ms) {
        g_publish_owed = true;
        return;
    }
    g_ctl_ui_state_last_ms.store(now, .monotonic);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    build_ui_state_json(allocator, &out) catch return;

    const owned = std.heap.page_allocator.dupe(u8, out.items) catch return;
    g_ctl_ui_state_mutex.lock();
    defer g_ctl_ui_state_mutex.unlock();
    if (g_ctl_ui_state_json.len != 0) std.heap.page_allocator.free(g_ctl_ui_state_json);
    g_ctl_ui_state_json = owned;
}

/// Lightweight panes listing for the agent-control API. Mirrors
/// buildRemoteLayoutJson's terminal branch but omits the heavy per-surface
/// scrollback snapshot (that is get-text's job) and adds the surface cwd.
/// Non-terminal tabs (AI chat / history / etc.) appear as a minimal entry so
/// the listing is complete. UI-thread only (reads threadlocal tab state).
fn appendPanesJson(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8)) !void {
    try out.appendSlice(allocator, "{\"activeTab\":");
    try out.print(allocator, "{d}", .{active_tab_state.g_active_tab});
    try out.appendSlice(allocator, ",\"tabs\":[");

    var wrote_tab = false;
    for (0..tab.g_tab_count) |tab_index| {
        const tab_state = tab.g_tabs[tab_index] orelse continue;
        if (wrote_tab) try out.append(allocator, ',');
        wrote_tab = true;

        if (tab_state.kind != .terminal) {
            try out.appendSlice(allocator, "{\"index\":");
            try out.print(allocator, "{d}", .{tab_index});
            try out.appendSlice(allocator, ",\"title\":\"");
            try remote.appendJsonString(out, allocator, tab_state.getTitle());
            try out.appendSlice(allocator, "\",\"kind\":\"");
            try remote.appendJsonString(out, allocator, @tagName(tab_state.kind));
            try out.appendSlice(allocator, "\",\"surfaces\":[]}");
            continue;
        }

        try out.appendSlice(allocator, "{\"index\":");
        try out.print(allocator, "{d}", .{tab_index});
        try out.appendSlice(allocator, ",\"title\":\"");
        try remote.appendJsonString(out, allocator, tab_state.getTitle());
        try out.appendSlice(allocator, "\",\"kind\":\"terminal\",\"focusedSurfaceId\":\"");
        if (tab_state.focusedSurface()) |focused|
            try remote.appendJsonString(out, allocator, focused.remote_id[0..]);
        try out.appendSlice(allocator, "\",\"surfaces\":[");

        var spatial = tab_state.tree.spatial(allocator) catch null;
        defer if (spatial) |*sp| sp.deinit(allocator);

        var wrote_surface = false;
        var it = tab_state.tree.surfaces();
        while (it.next()) |entry| {
            if (wrote_surface) try out.append(allocator, ',');
            wrote_surface = true;

            try out.appendSlice(allocator, "{\"id\":\"");
            try remote.appendJsonString(out, allocator, entry.surface.remote_id[0..]);
            if (activity.lookup(&entry.surface.remote_id, false)) |job| {
                if (job.label.len != 0) {
                    try out.appendSlice(allocator, "\",\"label\":\"");
                    try remote.appendJsonString(out, allocator, job.label.slice());
                }
            }
            try out.appendSlice(allocator, "\",\"title\":\"");
            try remote.appendJsonString(out, allocator, entry.surface.getTitle());
            try out.appendSlice(allocator, "\",\"focused\":");
            try out.appendSlice(allocator, if (entry.handle == tab_state.focused) "true" else "false");
            if (entry.surface.persist) try out.appendSlice(allocator, ",\"persist\":true");
            try surface_snapshots.appendAgentDetectionJson(allocator, out, entry.surface);
            try out.appendSlice(allocator, ",\"cols\":");
            try out.print(allocator, "{d}", .{entry.surface.size.grid.cols});
            try out.appendSlice(allocator, ",\"rows\":");
            try out.print(allocator, "{d}", .{entry.surface.size.grid.rows});
            var cx: usize = 0;
            var cy: usize = 0;
            {
                entry.surface.render_state.mutex.lock();
                defer entry.surface.render_state.mutex.unlock();
                cx = entry.surface.terminal.screens.active.cursor.x;
                cy = entry.surface.terminal.screens.active.cursor.y;
            }
            try out.appendSlice(allocator, ",\"cursorX\":");
            try out.print(allocator, "{d}", .{cx});
            try out.appendSlice(allocator, ",\"cursorY\":");
            try out.print(allocator, "{d}", .{cy});
            try out.appendSlice(allocator, ",\"cwd\":\"");
            if (entry.surface.getCwd()) |cwd| try remote.appendJsonString(out, allocator, cwd);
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

        try out.appendSlice(allocator, "]}");
    }

    try out.appendSlice(allocator, "]}");
}

test "control api panes json includes empty tab topology" {
    const saved_active = active_tab_state.g_active_tab;
    const saved_count = tab.g_tab_count;
    defer {
        active_tab_state.g_active_tab = saved_active;
        tab.g_tab_count = saved_count;
    }
    active_tab_state.g_active_tab = 0;
    tab.g_tab_count = 0;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try appendPanesJson(std.testing.allocator, &out);

    try std.testing.expectEqualStrings("{\"activeTab\":0,\"tabs\":[]}", out.items);
}

test "a pane listing held back by the throttle is published later without a frame" {
    const saved_count = tab.g_tab_count;
    const saved_builder = g_build_ui_state_json;
    defer {
        tab.g_tab_count = saved_count;
        g_build_ui_state_json = saved_builder;
        g_agent_control_enabled.store(false, .release);
        g_ctl_panes_last_ms.store(0, .monotonic);
        g_publish_owed = false;
        clearPanesCache();
    }
    tab.g_tab_count = 0;
    g_build_ui_state_json = null;
    enable();

    // Another listing was published a moment ago.
    g_ctl_panes_last_ms.store(app_io.milliTimestamp() + 60_000, .monotonic);
    syncPanes(std.testing.allocator);
    flushPublished(std.testing.allocator);
    try std.testing.expect(g_publish_owed);
    try std.testing.expectEqual(@as(usize, 0), g_ctl_panes_json.len);

    g_ctl_panes_last_ms.store(0, .monotonic);
    flushPublished(std.testing.allocator);
    try std.testing.expect(!g_publish_owed);
    try std.testing.expect(g_ctl_panes_json.len != 0);
}

test "ctl surface callbacks reject an unregistered id without dereferencing" {
    const c = control();
    try std.testing.expect((try c.getText(std.testing.allocator, "missing", null)) == null);
    try std.testing.expect(!c.sendText("missing", "x"));
    const esc = [_]ctl_control.key_names.Spec{.{ .key = .escape }};
    try std.testing.expectEqual(ctl_control.SendKeysResult.surface_not_found, c.sendKeys("missing", &esc));
}

var g_test_spawn_log: std.ArrayListUnmanaged(u8) = .empty;

test "spawn-result stays pending while the UI handler creates the terminal" {
    const Handler = struct {
        var ticket: u32 = 0;
        var saw_pending = false;
        fn spawn(_: SpawnRequest) ?*Surface {
            const a = std.testing.allocator;
            const result = (ctlSpawnResult(&g_ctl_ctx, a, ticket) catch unreachable) orelse return null;
            defer a.free(result);
            saw_pending = std.mem.eql(u8, result, "{\"pending\":true}");
            return null;
        }
    };
    defer {
        g_spawn_handler = null;
        clearSpawnQueue();
    }
    setSpawnHandler(Handler.spawn);
    Handler.ticket = enqueueSpawn("", "", .{}).?;
    drainSpawnQueue();
    try std.testing.expect(Handler.saw_pending);
}

fn testSpawnHandler(req: SpawnRequest) ?*Surface {
    g_test_spawn_log.appendSlice(std.testing.allocator, req.cwd) catch {};
    g_test_spawn_log.append(std.testing.allocator, '|') catch {};
    g_test_spawn_log.appendSlice(std.testing.allocator, req.command) catch {};
    g_test_spawn_log.append(std.testing.allocator, '|') catch {};
    g_test_spawn_log.appendSlice(std.testing.allocator, req.kind) catch {};
    g_test_spawn_log.append(std.testing.allocator, '|') catch {};
    g_test_spawn_log.appendSlice(std.testing.allocator, req.split.label()) catch {};
    g_test_spawn_log.append(std.testing.allocator, ';') catch {};
    return null; // no real surface in a unit test → recorded as failed
}

test "spawn queue enqueues and drains in order to the handler" {
    defer {
        g_test_spawn_log.deinit(std.testing.allocator);
        g_test_spawn_log = .empty;
        g_spawn_handler = null;
        clearSpawnQueue();
    }
    // No handler → reject (don't accumulate undrained work).
    g_spawn_handler = null;
    try std.testing.expect(ctlSpawn(&g_ctl_ctx, "/a", "bash", .{}) == null);

    setSpawnHandler(testSpawnHandler);
    const t1 = enqueueSpawn("/a", "bash", .{}).?;
    const t2 = enqueueSpawn("", "codex -m x", .{ .kind = "codex", .split = .right }).?;
    try std.testing.expect(t2 != t1);
    // Queued but not yet drained: pending.
    const pending = (try ctlSpawnResult(&g_ctl_ctx, std.testing.allocator, t1)).?;
    defer std.testing.allocator.free(pending);
    try std.testing.expectEqualStrings("{\"pending\":true}", pending);

    drainSpawnQueue();
    try std.testing.expectEqualStrings("/a|bash||;|codex -m x|codex|right;", g_test_spawn_log.items);

    // Drained: the handler returned no surface, so the ticket reports failure;
    // a ticket never issued is unknown.
    const failed = (try ctlSpawnResult(&g_ctl_ctx, std.testing.allocator, t2)).?;
    defer std.testing.allocator.free(failed);
    try std.testing.expectEqualStrings("{\"failed\":true}", failed);
    try std.testing.expect((try ctlSpawnResult(&g_ctl_ctx, std.testing.allocator, t2 + 1000)) == null);

    g_spawn_mutex.lock();
    defer g_spawn_mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), g_spawn_queue.items.len);
}

test "a queued close is settled by the window that has the pane" {
    const a = std.testing.allocator;
    const Window = struct {
        var has: []const u8 = "";
        var outcome: CloseOutcome = .closed;
        var calls: u32 = 0;
        fn close(id: []const u8) CloseOutcome {
            calls += 1;
            return if (std.mem.eql(u8, id, has)) outcome else .not_here;
        }
        fn expectResult(ticket: u32, expected: []const u8) !void {
            const result = (try ctlSpawnResult(&g_ctl_ctx, a, ticket)).?;
            defer a.free(result);
            try std.testing.expectEqualStrings(expected, result);
        }
    };
    var targets: [3]u8 = undefined; // registry keys only, never dereferenced
    const ids = [_][]const u8{ "00000000000000d0", "00000000000000d1", "00000000000000d2" };
    for (&targets, ids) |*target, id| surface_registry.register(target, id);
    defer for (&targets) |*target| surface_registry.unregister(target);
    defer g_close_handler = null;

    const c = control();
    g_close_handler = null;
    try std.testing.expectEqual(ctl_control.CloseResult.unavailable, c.close(ids[0]));
    setCloseHandler(Window.close);
    try std.testing.expectEqual(ctl_control.CloseResult.surface_not_found, c.close("00000000000000df"));

    const first = enqueueClose(ids[0]).?;
    const second = enqueueClose(ids[1]).?;
    const third = enqueueClose(ids[2]).?;

    // A window without any of them leaves them for the others.
    drainCloseQueue();
    try std.testing.expectEqual(@as(u32, 3), Window.calls);
    for ([_]u32{ first, second, third }) |ticket| try Window.expectResult(ticket, "{\"pending\":true}");

    Window.has = ids[0];
    drainCloseQueue();
    try Window.expectResult(first, "{\"closed\":true,\"surfaceId\":\"00000000000000d0\"}");
    try Window.expectResult(second, "{\"pending\":true}");

    Window.has = ids[1];
    Window.outcome = .last_pane;
    drainCloseQueue();
    try Window.expectResult(second, "{\"failed\":true,\"error\":\"not closed: it is the last pane of its window\"}");

    // Closed by hand before any window got to it: gone is what was asked for.
    surface_registry.unregister(&targets[2]);
    drainCloseQueue();
    try Window.expectResult(third, "{\"closed\":true,\"surfaceId\":\"00000000000000d2\"}");
    try std.testing.expectEqual(@as(usize, 0), g_close_count);

    // The queue is bounded.
    for (0..MAX_CLOSE_QUEUE) |_| _ = enqueueClose(ids[0]).?;
    try std.testing.expect(enqueueClose(ids[0]) == null);
    g_close_count = 0;
}
