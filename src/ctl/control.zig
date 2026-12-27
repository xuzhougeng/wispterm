//! Boundary between the ctl server thread and the live WispTerm surfaces.
//! The real vtable is supplied by AppWindow (cross-platform: get_text/send_text
//! pin the surface through surface_registry; list_panes reads a UI-published
//! JSON buffer). Tests supply a fake. Mirrors chatops/control.zig.
const std = @import("std");
const protocol = @import("protocol.zig");
pub const key_names = @import("key_names.zig");

pub const SpawnOptions = struct {
    /// Agent kind label ("" = plain command); seeds the new surface's identity.
    kind: []const u8 = "",
    split: protocol.SpawnSplit = .none,
    label: protocol.Label = .{},
    /// Start the command again after a restart; see `Control.canPersist`.
    persist: bool = false,
};

/// Outcome of `send_keys`.
pub const SendKeysResult = enum {
    ok,
    surface_not_found,
    /// A key the surface's encoder produced no bytes for (e.g. a chord the
    /// legacy encoding cannot express); nothing was sent.
    unencodable_key,
};

/// Outcome of asking for a pane to be closed. Closing happens later, on the
/// thread of the window that has the pane.
pub const CloseResult = union(enum) {
    /// Queued; poll `spawn_result` with it.
    ticket: u32,
    surface_not_found,
    /// No window takes such requests, or too many are waiting.
    unavailable,
};

pub const Control = struct {
    activity: ?*@import("activity.zig").Activity = null,
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Allocator-owned panes JSON object, or null if not yet published.
        list_panes: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!?[]u8,
        /// Allocator-owned snapshot text for `id`, or null if no live surface.
        get_text: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8, recent: ?u32) anyerror!?[]u8,
        /// Queue raw bytes to surface `id`. Returns false if no live surface.
        send_text: *const fn (ctx: *anyopaque, id: []const u8, data: []const u8) bool,
        /// Encode `keys` with surface `id`'s live key encoder (Kitty flags,
        /// DECCKM, …) and queue the bytes as one write.
        send_keys: *const fn (ctx: *anyopaque, id: []const u8, keys: []const key_names.Spec) SendKeysResult,
        /// Allocator-owned overlay/UI semantic-state JSON object, or null if not
        /// yet published. Complements list_panes (topology) with the overlay layer.
        ui_state: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!?[]u8,
        /// Queue a new terminal (UI thread spawns it). `command`/`cwd` empty =
        /// default shell / active tab's cwd. Returns a ticket to poll with
        /// `spawn_result`, or null if it could not be queued (e.g. the spawn
        /// handler isn't wired up, or the queue is full).
        spawn: *const fn (ctx: *anyopaque, cwd: []const u8, command: []const u8, opts: SpawnOptions) ?u32,
        /// Allocator-owned agent-state JSON object for surface `id`
        /// (agentApp/agentState/agentBadge/agentConfidence), or null if no live
        /// surface. Safe from any thread: reads the surface's published mirror.
        agent_state: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) anyerror!?[]u8,
        /// Allocator-owned JSON for a spawn ticket: `{"pending":true}` while the
        /// UI thread has not run it, `{"surfaceId":"..."}` once it has, or
        /// `{"failed":true}`. Null for an unknown ticket.
        /// For a `close` ticket: `{"closed":true,"surfaceId":"..."}`, or
        /// `{"failed":true,"error":"..."}` when the pane was left open.
        spawn_result: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, ticket: u32) anyerror!?[]u8,
        /// Queue surface `id` to be closed, ending whatever runs in it.
        close: *const fn (ctx: *anyopaque, id: []const u8) CloseResult = closeUnavailable,
        /// Whether panes are restored after a restart at all, without which
        /// `SpawnOptions.persist` would be a promise nobody keeps.
        can_persist: *const fn (ctx: *anyopaque) bool = neverPersists,
    };

    fn neverPersists(_: *anyopaque) bool {
        return false;
    }

    fn closeUnavailable(_: *anyopaque, _: []const u8) CloseResult {
        return .unavailable;
    }

    /// `target` as a surface id: the pane a label names right now, or `target`
    /// itself. `buf` backs the result.
    pub fn resolveTarget(self: Control, target: []const u8, buf: *[16]u8) []const u8 {
        const activity = self.activity orelse return target;
        const job = activity.lookup(target, false) orelse return target;
        buf.* = job.id;
        return buf;
    }

    pub fn listPanes(self: Control, allocator: std.mem.Allocator) anyerror!?[]u8 {
        return self.vtable.list_panes(self.ctx, allocator);
    }
    pub fn getText(self: Control, allocator: std.mem.Allocator, id: []const u8, recent: ?u32) anyerror!?[]u8 {
        return self.vtable.get_text(self.ctx, allocator, id, recent);
    }
    pub fn sendText(self: Control, id: []const u8, data: []const u8) bool {
        return self.vtable.send_text(self.ctx, id, data);
    }
    pub fn sendKeys(self: Control, id: []const u8, keys: []const key_names.Spec) SendKeysResult {
        return self.vtable.send_keys(self.ctx, id, keys);
    }
    pub fn uiState(self: Control, allocator: std.mem.Allocator) anyerror!?[]u8 {
        return self.vtable.ui_state(self.ctx, allocator);
    }
    pub fn spawn(self: Control, cwd: []const u8, command: []const u8, opts: SpawnOptions) ?u32 {
        return self.vtable.spawn(self.ctx, cwd, command, opts);
    }
    pub fn close(self: Control, id: []const u8) CloseResult {
        return self.vtable.close(self.ctx, id);
    }
    pub fn canPersist(self: Control) bool {
        return self.vtable.can_persist(self.ctx);
    }
    pub fn agentState(self: Control, allocator: std.mem.Allocator, id: []const u8) anyerror!?[]u8 {
        return self.vtable.agent_state(self.ctx, allocator, id);
    }
    pub fn spawnResult(self: Control, allocator: std.mem.Allocator, ticket: u32) anyerror!?[]u8 {
        return self.vtable.spawn_result(self.ctx, allocator, ticket);
    }
};

const t = std.testing;

test "Control forwards to the vtable" {
    const Fake = struct {
        fn list_panes(_: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
            return try a.dupe(u8, "{\"tabs\":[]}");
        }
        fn get_text(_: *anyopaque, a: std.mem.Allocator, id: []const u8, _: ?u32) anyerror!?[]u8 {
            if (std.mem.eql(u8, id, "live")) return try a.dupe(u8, "hello");
            return null;
        }
        fn send_text(_: *anyopaque, id: []const u8, _: []const u8) bool {
            return std.mem.eql(u8, id, "live");
        }
        fn send_keys(_: *anyopaque, id: []const u8, keys: []const key_names.Spec) SendKeysResult {
            if (!std.mem.eql(u8, id, "live")) return .surface_not_found;
            return if (keys.len == 0) .unencodable_key else .ok;
        }
        fn ui_state(_: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
            return try a.dupe(u8, "{\"activeOverlay\":\"none\"}");
        }
        fn spawn(_: *anyopaque, cwd: []const u8, _: []const u8, opts: SpawnOptions) ?u32 {
            if (!std.mem.eql(u8, cwd, "/ok")) return null;
            return if (opts.split == .right) 2 else 1;
        }
        fn agent_state(_: *anyopaque, a: std.mem.Allocator, id: []const u8) anyerror!?[]u8 {
            if (std.mem.eql(u8, id, "live")) return try a.dupe(u8, "{\"agentState\":\"idle\"}");
            return null;
        }
        fn spawn_result(_: *anyopaque, a: std.mem.Allocator, ticket: u32) anyerror!?[]u8 {
            if (ticket == 1) return try a.dupe(u8, "{\"surfaceId\":\"s9\"}");
            return null;
        }
        var dummy: u8 = 0;
        fn iface() Control {
            return .{ .ctx = &dummy, .vtable = &.{
                .list_panes = list_panes,
                .get_text = get_text,
                .send_text = send_text,
                .send_keys = send_keys,
                .ui_state = ui_state,
                .spawn = spawn,
                .agent_state = agent_state,
                .spawn_result = spawn_result,
            } };
        }
    };
    const c = Fake.iface();
    const esc = [_]key_names.Spec{.{ .key = .escape }};
    try t.expectEqual(SendKeysResult.ok, c.sendKeys("live", &esc));
    try t.expectEqual(SendKeysResult.surface_not_found, c.sendKeys("gone", &esc));
    try t.expectEqual(SendKeysResult.unencodable_key, c.sendKeys("live", &.{}));
    const panes = (try c.listPanes(t.allocator)).?;
    defer t.allocator.free(panes);
    try t.expectEqualStrings("{\"tabs\":[]}", panes);
    const ui = (try c.uiState(t.allocator)).?;
    defer t.allocator.free(ui);
    try t.expectEqualStrings("{\"activeOverlay\":\"none\"}", ui);
    const text = (try c.getText(t.allocator, "live", null)).?;
    defer t.allocator.free(text);
    try t.expectEqualStrings("hello", text);
    try t.expect((try c.getText(t.allocator, "gone", null)) == null);
    try t.expect(c.sendText("live", "x"));
    try t.expect(!c.sendText("gone", "x"));
    try t.expectEqual(@as(?u32, 1), c.spawn("/ok", "bash", .{}));
    try t.expectEqual(@as(?u32, 2), c.spawn("/ok", "bash", .{ .split = .right }));
    try t.expect(c.spawn("/nope", "bash", .{}) == null);
    const st = (try c.agentState(t.allocator, "live")).?;
    defer t.allocator.free(st);
    try t.expectEqualStrings("{\"agentState\":\"idle\"}", st);
    try t.expect((try c.agentState(t.allocator, "gone")) == null);
    const sr = (try c.spawnResult(t.allocator, 1)).?;
    defer t.allocator.free(sr);
    try t.expectEqualStrings("{\"surfaceId\":\"s9\"}", sr);
    try t.expect((try c.spawnResult(t.allocator, 5)) == null);
}
