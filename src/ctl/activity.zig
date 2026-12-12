//! Process-local terminal jobs and a bounded, replayable event queue.
//! No borrowed UI pointers. The PTY reader, UI, and control connections
//! touch only these value snapshots under one lock. Never perform I/O in it.
const std = @import("std");
const runtime = @import("../runtime.zig");
const detector = @import("../terminal_agents/detector.zig");
const protocol = @import("protocol.zig");
const Allocator = std.mem.Allocator;

pub var shared: Activity = .{};

// Only the UI thread servicing this spawn sees the reservation. The
// constructor consumes it before the PTY reader can publish output or exit.
threadlocal var opening_label: Label = .{};

pub fn withSpawnLabel(label: Label, handler: anytype, request: anytype) @TypeOf(handler(request)) {
    const previous = opening_label;
    opening_label = label;
    defer opening_label = previous;
    return handler(request);
}
pub const Id = [16]u8;
pub const Label = protocol.Label;
const Job = struct {
    id: Id,
    launch_id: ?[32]u8 = null,
    session: ?protocol.Session = null,
    ambiguous: bool = false,
    label: Label = .{},
    state: enum { running, exited, unknown } = .running,
    code: ?u32 = null,
    detection: detector.Detection = .{},

    pub fn json(self: Job, a: Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(a, .{
            .id = @as([]const u8, &self.id),
            .label = self.label.slice(),
            .state = @tagName(self.state),
            .exitCode = self.code,
        }, .{});
    }
};

pub const Event = struct {
    pub const Type = enum {
        pane_opened,
        pane_closed,
        pane_labeled,
        tab_opened,
        tab_closed,
        process_started,
        process_exited,
        agent_state_changed,
        overflow,
    };

    seq: u64 = 0,
    kind: Type,
    id: ?Id = null,
    label: Label = .{},
    index: ?usize = null,
    detection: ?detector.Detection = null,
    code: ?u32 = null,
    dropped: ?u64 = null,

    pub fn json(self: Event, a: Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(a, .{
            .seq = self.seq,
            .type = @tagName(self.kind),
            .payload = .{
                .id = if (self.id) |*id| @as([]const u8, id) else null,
                .label = if (self.label.len > 0) self.label.slice() else null,
                .tabIndex = self.index,
                .agentApp = if (self.detection) |d| d.appLabel() else null,
                .agentState = if (self.detection) |d| d.stateLabel() else null,
                .exitCode = self.code,
                .dropped = self.dropped,
            },
        }, .{ .emit_null_optional_fields = false });
    }
};

const event_capacity = 256;
pub const Activity = struct {
    mutex: runtime.Mutex = .{},
    changed: std.Io.Condition = .init,
    // Match surface_registry's maximum. Pending labels cannot collide with
    // live jobs or another spawn while the UI is still servicing a ticket.
    live: [1024]Job = undefined,
    count: usize = 0,
    pending: [64]Label = @splat(.{}),
    closed: [64]?Job = @splat(null),
    next_closed: usize = 0,
    events: [event_capacity]Event = undefined,
    seq: u64 = 0,

    fn byId(self: *Activity, id: []const u8) ?*Job {
        for (self.live[0..self.count]) |*job| {
            if (std.mem.eql(u8, &job.id, id)) return job;
        }
        return null;
    }

    fn labelTaken(self: *Activity, label: []const u8) bool {
        for (self.live[0..self.count]) |*job| if (std.mem.eql(u8, job.label.slice(), label)) return true;
        for (&self.pending) |*p| if (std.mem.eql(u8, p.slice(), label)) return true;
        return false;
    }

    pub fn reserve(self: *Activity, label: Label) bool {
        if (label.len == 0) return true;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.labelTaken(label.slice())) return false;
        for (&self.pending) |*slot| {
            if (slot.len != 0) continue;
            slot.* = label;
            return true;
        }
        return false;
    }

    pub fn finishSpawn(self: *Activity, label: Label, id: ?Id) void {
        if (label.len == 0) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.pending) |*slot| {
            if (!std.mem.eql(u8, slot.slice(), label.slice())) continue;
            slot.* = .{};
            if (id) |key| {
                if (self.byId(&key)) |job| {
                    if (job.label.len == 0) self.setLabel(job, label);
                }
            }
            return;
        }
    }

    fn setLabel(self: *Activity, job: *Job, label: Label) void {
        job.label = label;
        self.emit(.{ .kind = .pane_labeled, .id = job.id, .label = label });
    }

    pub fn rename(self: *Activity, id: []const u8, label: Label) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const job = self.byId(id) orelse return error.NotFound;
        if (std.mem.eql(u8, job.label.slice(), label.slice())) return;
        if (self.labelTaken(label.slice())) return error.DuplicateLabel;
        self.setLabel(job, label);
    }

    pub fn lookup(self: *Activity, target: []const u8, include_closed: bool) ?Job {
        if (target.len == 0) return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.live[0..self.count]) |*job| {
            if (std.mem.eql(u8, target, &job.id) or std.mem.eql(u8, target, job.label.slice())) return job.*;
        }
        if (include_closed) {
            for (0..self.closed.len) |offset| {
                const index = (self.next_closed + self.closed.len - 1 - offset) % self.closed.len;
                const job = self.closed[index] orelse continue;
                if (std.mem.eql(u8, target, &job.id) or std.mem.eql(u8, target, job.label.slice())) return job;
            }
        }
        return null;
    }

    pub fn updateSession(self: *Activity, id: []const u8, launch: []const u8, session: protocol.Session, starting: bool) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const job = self.byId(id) orelse return false;
        const current = job.launch_id orelse return false;
        if (job.state != .running or !std.mem.eql(u8, &current, launch)) return false;
        if (job.session) |active| {
            if (!std.meta.eql(active, session)) {
                if (starting) {
                    job.session = null;
                    job.ambiguous = true;
                }
                return true;
            }
        }
        if (!job.ambiguous) job.session = if (starting) session else null;
        return true;
    }

    pub fn clearSession(self: *Activity, id: Id) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const job = self.byId(&id) orelse return;
        job.session = null;
        job.ambiguous = false;
    }

    pub fn open(self: *Activity, id: Id, launch_id: ?[32]u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.count == self.live.len) return false;
        const label = opening_label;
        opening_label = .{};
        self.live[self.count] = .{ .id = id, .label = label, .launch_id = launch_id };
        self.count += 1;
        self.emit(.{ .kind = .pane_opened, .id = id, .label = label });
        return true;
    }

    pub fn close(self: *Activity, id: Id) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const job = self.byId(&id) orelse return;
        if (job.state == .running) job.state = .unknown;
        job.session = null;
        job.launch_id = null;
        self.closed[self.next_closed] = job.*;
        self.next_closed = (self.next_closed + 1) % self.closed.len;
        self.emit(.{ .kind = .pane_closed, .id = id, .label = job.label, .code = job.code });
        self.count -= 1;
        job.* = self.live[self.count];
    }

    pub fn restarted(self: *Activity, id: Id, launch_id: ?[32]u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const job = self.byId(&id) orelse return;
        job.state = .running;
        job.launch_id = launch_id;
        job.session = null;
        job.ambiguous = false;
        job.code = null;
        self.emit(.{ .kind = .process_started, .id = id, .label = job.label });
    }

    pub fn exited(self: *Activity, id: Id, code: ?u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const job = self.byId(&id) orelse return;
        if (job.state != .running) return;
        job.code = code;
        job.state = if (code == null) .unknown else .exited;
        job.session = null;
        job.launch_id = null;
        self.emit(.{ .kind = .process_exited, .id = id, .label = job.label, .code = code });
    }

    pub fn agent(self: *Activity, id: Id, det: detector.Detection) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const job = self.byId(&id) orelse return;
        if (job.detection.state == det.state and job.detection.app == det.app) return;
        job.detection = det;
        self.emit(.{ .kind = .agent_state_changed, .id = id, .label = job.label, .detection = det });
    }

    pub fn tab(self: *Activity, kind: Event.Type, index: usize, id: ?Id) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const job = if (id) |key| self.byId(&key) else null;
        self.emit(.{ .kind = kind, .index = index, .id = id, .label = if (job) |j| j.label else .{} });
    }

    fn emit(self: *Activity, event: Event) void {
        const i = self.seq % event_capacity;
        self.seq += 1;
        self.events[i] = event;
        self.events[i].seq = self.seq;
        self.changed.broadcast(runtime.io());
    }

    pub fn cursor(self: *Activity) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.seq;
    }

    /// Each subscription owns its cursor. Slow readers never stall the PTY
    /// and get an explicit gap notice when older events have been overwritten.
    pub fn next(self: *Activity, after: *u64) std.Io.Cancelable!?Event {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (after.* == self.seq) {
            self.changed.waitTimeout(runtime.io(), &self.mutex.inner, .{
                .duration = .{ .raw = .fromSeconds(2), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => return null,
                error.Canceled => return error.Canceled,
            };
        }
        if (self.seq - after.* > event_capacity) {
            const missed = self.seq - after.* - event_capacity;
            after.* += missed;
            return .{ .seq = after.*, .kind = .overflow, .dropped = missed };
        }
        const event = self.events[after.* % event_capacity];
        after.* = event.seq;
        return event;
    }
};

test "labels are exclusive while spawning, released on failure, and reusable after close" {
    var act: Activity = .{};
    const label = Label.parse("tests").?;
    const id = "0000000000000001".*;
    const another = "0000000000000002".*;
    try std.testing.expect(act.reserve(label));
    try std.testing.expect(!act.reserve(label));
    act.finishSpawn(label, null);
    try std.testing.expect(act.reserve(label));
    try std.testing.expect(act.open(id, null) and act.open(another, null));
    act.finishSpawn(label, id);
    try std.testing.expectError(error.DuplicateLabel, act.rename(&another, label));
    act.exited(id, 37);
    act.close(id);
    try std.testing.expect(act.lookup("tests", false) == null);
    try std.testing.expectEqual(37, act.lookup("tests", true).?.code.?);
    try act.rename(&another, label);
    try std.testing.expectEqual(another, act.lookup("tests", true).?.id);
    try std.testing.expectEqual(37, act.lookup(&id, true).?.code.?);
}

test "event stream preserves short transitions and reports gaps to slow subscribers" {
    var act: Activity = .{};
    const id = "0000000000000001".*;
    try std.testing.expect(act.open(id, null));
    var pos = act.cursor();
    act.agent(id, .{ .app = .program, .state = .running });
    act.agent(id, .{ .app = .program, .state = .running });
    act.agent(id, .{ .app = .program, .state = .done });
    try std.testing.expectEqual(.running, (try act.next(&pos)).?.detection.?.state);
    try std.testing.expectEqual(.done, (try act.next(&pos)).?.detection.?.state);
    for (0..event_capacity + 5) |_| act.tab(.tab_closed, 0, id);
    try std.testing.expectEqual(5, (try act.next(&pos)).?.dropped.?);
    try std.testing.expectEqual(.tab_closed, (try act.next(&pos)).?.kind);
}

test "session identity follows only the current pane launch and an unambiguous session" {
    var activity: Activity = .{};
    const id = "0000000000000001".*;
    const launch = "00000000000000000000000000000001".*;
    const next = "00000000000000000000000000000002".*;
    const codex = protocol.Session.parse("codex", "abc-123").?;
    const claude = protocol.Session.parse("claude_code", "abc-123").?;
    try std.testing.expect(activity.open(id, launch));
    try std.testing.expect(!activity.updateSession(&id, &next, codex, true));
    try std.testing.expect(activity.updateSession(&id, &launch, codex, true));
    try std.testing.expect(activity.updateSession(&id, &launch, codex, true));
    try std.testing.expect(activity.updateSession(&id, &launch, claude, false));
    try std.testing.expectEqual(codex, activity.lookup(&id, false).?.session.?);
    try std.testing.expect(activity.updateSession(&id, &launch, claude, true));
    try std.testing.expect(activity.updateSession(&id, &launch, codex, true));
    try std.testing.expect(activity.lookup(&id, false).?.session == null);
    activity.clearSession(id);
    try std.testing.expect(activity.updateSession(&id, &launch, claude, true));
    try std.testing.expectEqual(claude, activity.lookup(&id, false).?.session.?);
    activity.exited(id, 0);
    try std.testing.expect(activity.lookup(&id, false).?.session == null);
    activity.restarted(id, next);
    try std.testing.expect(!activity.updateSession(&id, &launch, codex, true));
    try std.testing.expect(activity.updateSession(&id, &next, codex, true));
    activity.close(id);
    try std.testing.expect(activity.lookup(&id, true).?.session == null);
}
