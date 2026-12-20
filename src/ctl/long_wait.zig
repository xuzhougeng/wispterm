//! What a held request waits for, and one look at whether it is there yet.
//! Spec: docs/protocols/device-control.md
//!
//! `wait-for`, `wait-agent`, `prompt --wait` and `spawn --wait-ready` poll.
//! Through the relay every poll is a sealed round trip, so there the request
//! itself carries the condition (`waitMs` plus `until` / `pattern`) and the
//! controlled device holds it: remote_host.zig keeps it in a table and looks
//! every `poll_interval_ms` with the functions here, answering once, when the
//! condition holds or the time is up.
//!
//! Pure: what is looked at comes through `Control`, and the matching is the
//! client's own (`client.zig`), so a wait held here stops on exactly what the
//! same wait polled from `wisptermctl` would stop on. The answer always
//! carries what was looked at, never a later reading: the client checks the
//! condition against it once more, and a state that only flashed by (an agent
//! that was `running` for a moment) must still be in it.
const std = @import("std");
const protocol = @import("protocol.zig");
const control_mod = @import("control.zig");
const client = @import("client.zig");
const agent_detector = @import("../terminal_agents/detector.zig");
const screen_regex = @import("../terminal_agents/screen_regex.zig");

/// How often a held request is looked at.
pub const poll_interval_ms: i64 = 100;

pub const Condition = union(enum) {
    agent: Agent,
    /// `pattern` / `regex` / `lines`, read from the request itself.
    text,

    pub const Agent = struct {
        until: client.UntilSet,
        app: ?client.AgentApp,
    };

    /// What `req` asks to be held for. Null when it asks for nothing, or for
    /// something this build cannot check (a state or an agent it does not
    /// know, a pattern that is not a regex): such a request is answered at
    /// once like any other, and the client falls back to polling.
    pub fn of(allocator: std.mem.Allocator, req: protocol.Request) ?Condition {
        if (!req.isWait()) return null;
        switch (req.cmd) {
            .agent_state => {
                const until = client.UntilSet.fromLabels(req.until) orelse return null;
                var app: ?client.AgentApp = null;
                if (req.app.len != 0) app = agent_detector.appFromLabel(req.app) orelse return null;
                return .{ .agent = .{ .until = until, .app = app } };
            },
            .get_text => {
                if (req.regex) {
                    var re = screen_regex.Regex.compile(allocator, req.pattern) catch return null;
                    re.deinit();
                }
                return .text;
            },
            else => return null,
        }
    }
};

pub const Look = union(enum) {
    /// There is nothing to look at (the surface is gone, or cannot be read):
    /// the request is answered the way it would be without a wait.
    gone,
    seen: Seen,

    pub const Seen = struct {
        matched: bool,
        /// What was looked at: the surface's text, or its agent-state JSON.
        /// Owned.
        data: []u8,
    };

    pub fn deinit(self: Look, allocator: std.mem.Allocator) void {
        switch (self) {
            .gone => {},
            .seen => |seen| allocator.free(seen.data),
        }
    }
};

/// Read what `req` is about and check `condition` against it.
pub fn look(
    allocator: std.mem.Allocator,
    control: control_mod.Control,
    req: protocol.Request,
    condition: Condition,
) error{OutOfMemory}!Look {
    var id_buf: [16]u8 = undefined;
    const id = control.resolveTarget(req.id, &id_buf);
    switch (condition) {
        .agent => |want| {
            const json = (control.agentState(allocator, id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .gone,
            }) orelse return .gone;
            errdefer allocator.free(json);
            const reading = client.parseAgentReading(allocator, json) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Nothing in it to wait on; it is passed on when the time is up.
                else => return .{ .seen = .{ .matched = false, .data = json } },
            };
            return .{ .seen = .{ .matched = reading.satisfies(want.until, want.app), .data = json } };
        },
        .text => {
            const text = (control.getText(allocator, id, req.recent) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .gone,
            }) orelse return .gone;
            errdefer allocator.free(text);
            const matched = client.waitMatchText(allocator, text, req.pattern, req.regex, req.lines) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // `Condition.of` compiled the pattern once already.
                else => false,
            };
            return .{ .seen = .{ .matched = matched, .data = text } };
        },
    }
}

/// The reply line of a held request: what was seen, and whether it matched.
pub fn reply(allocator: std.mem.Allocator, req: protocol.Request, seen: Look.Seen) error{OutOfMemory}![]u8 {
    return switch (req.cmd) {
        .get_text => protocol.encodeOkTextMatched(allocator, seen.data, seen.matched),
        else => protocol.encodeOkRawJsonMatched(allocator, seen.data, seen.matched),
    } catch error.OutOfMemory;
}

// ---- tests ----
const t = std.testing;
const key_names = @import("key_names.zig");

/// A surface "s1" whose text and agent state the test sets.
const FakeControl = struct {
    text: []const u8 = "",
    agent: []const u8 = "{\"agentApp\":\"none\",\"agentState\":\"none\"}",
    fail: bool = false,
    reads: u32 = 0,
    last_recent: ?u32 = null,

    fn from(ctx: *anyopaque) *FakeControl {
        return @ptrCast(@alignCast(ctx));
    }
    fn none(_: *anyopaque, _: std.mem.Allocator) anyerror!?[]u8 {
        return null;
    }
    fn get_text(ctx: *anyopaque, a: std.mem.Allocator, id: []const u8, recent: ?u32) anyerror!?[]u8 {
        const self = from(ctx);
        self.reads += 1;
        self.last_recent = recent;
        if (self.fail) return error.Unexpected;
        if (!std.mem.eql(u8, id, "s1")) return null;
        return try a.dupe(u8, self.text);
    }
    fn agent_state(ctx: *anyopaque, a: std.mem.Allocator, id: []const u8) anyerror!?[]u8 {
        const self = from(ctx);
        self.reads += 1;
        if (self.fail) return error.Unexpected;
        if (!std.mem.eql(u8, id, "s1")) return null;
        return try a.dupe(u8, self.agent);
    }
    fn spawn_result(_: *anyopaque, _: std.mem.Allocator, _: u32) anyerror!?[]u8 {
        return null;
    }
    fn send_text(_: *anyopaque, _: []const u8, _: []const u8) bool {
        return false;
    }
    fn send_keys(_: *anyopaque, _: []const u8, _: []const key_names.Spec) control_mod.SendKeysResult {
        return .surface_not_found;
    }
    fn spawn(_: *anyopaque, _: []const u8, _: []const u8, _: control_mod.SpawnOptions) ?u32 {
        return null;
    }
    fn iface(self: *FakeControl) control_mod.Control {
        return .{ .ctx = self, .vtable = &.{
            .list_panes = none,
            .get_text = get_text,
            .send_text = send_text,
            .send_keys = send_keys,
            .ui_state = none,
            .spawn = spawn,
            .agent_state = agent_state,
            .spawn_result = spawn_result,
        } };
    }
};

fn expectLook(fc: *FakeControl, req: protocol.Request, matched: bool) !void {
    const condition = Condition.of(t.allocator, req) orelse return error.TestUnexpectedResult;
    const seen = try look(t.allocator, fc.iface(), req, condition);
    defer seen.deinit(t.allocator);
    try t.expect(seen == .seen);
    try t.expectEqual(matched, seen.seen.matched);
}

test "a request that asks for no wait has no condition" {
    try t.expect(Condition.of(t.allocator, .{ .cmd = .agent_state, .id = "s1" }) == null);
    try t.expect(Condition.of(t.allocator, .{ .cmd = .agent_state, .id = "s1", .until = &.{"idle"} }) == null);
    try t.expect(Condition.of(t.allocator, .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000 }) == null);
    try t.expect(Condition.of(t.allocator, .{ .cmd = .send_text, .id = "s1", .wait_ms = 1000, .pattern = "x", .until = &.{"idle"} }) == null);
}

test "a condition this build cannot check is no condition" {
    try t.expect(Condition.of(t.allocator, .{ .cmd = .agent_state, .id = "s1", .wait_ms = 1000, .until = &.{ "idle", "pondering" } }) == null);
    try t.expect(Condition.of(t.allocator, .{ .cmd = .agent_state, .id = "s1", .wait_ms = 1000, .until = &.{"idle"}, .app = "hal9000" }) == null);
    try t.expect(Condition.of(t.allocator, .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000, .pattern = "(unclosed", .regex = true }) == null);
    // The same text is fine as a plain substring.
    try t.expect(Condition.of(t.allocator, .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000, .pattern = "(unclosed" }) != null);
}

test "an agent wait matches on the states asked for" {
    var fc = FakeControl{ .agent = "{\"agentApp\":\"codex\",\"agentState\":\"running\"}" };
    const ready: protocol.Request = .{ .cmd = .agent_state, .id = "s1", .wait_ms = 1000, .until = &.{ "idle", "done", "waiting_approval", "needs_input" } };
    try expectLook(&fc, ready, false);
    try expectLook(&fc, .{ .cmd = .agent_state, .id = "s1", .wait_ms = 1000, .until = &.{"running"} }, true);

    fc.agent = "{\"agentApp\":\"codex\",\"agentState\":\"waiting_approval\"}";
    try expectLook(&fc, ready, true);
    fc.agent = "{\"agentApp\":\"codex\",\"agentState\":\"failed\"}";
    try expectLook(&fc, ready, false);
}

test "an agent wait that names the agent does not match another one in the same state" {
    var fc = FakeControl{ .agent = "{\"agentApp\":\"none\",\"agentState\":\"idle\"}" };
    const req: protocol.Request = .{ .cmd = .agent_state, .id = "s1", .wait_ms = 1000, .until = &.{"idle"}, .app = "codex" };
    try expectLook(&fc, req, false);
    fc.agent = "{\"agentApp\":\"claude\",\"agentState\":\"idle\"}";
    try expectLook(&fc, req, false);
    fc.agent = "{\"agentApp\":\"codex\",\"agentState\":\"running\"}";
    try expectLook(&fc, req, false);
    fc.agent = "{\"agentApp\":\"codex\",\"agentState\":\"idle\"}";
    try expectLook(&fc, req, true);
    // The label the CLI sends for Claude Code is understood.
    fc.agent = "{\"agentApp\":\"claude\",\"agentState\":\"idle\"}";
    try expectLook(&fc, .{ .cmd = .agent_state, .id = "s1", .wait_ms = 1000, .until = &.{"idle"}, .app = client.AgentApp.claude_code.label() }, true);
}

test "what an agent wait saw is handed on unchanged, even when it cannot be read" {
    var fc = FakeControl{ .agent = "{\"agentApp\":\"codex\",\"agentState\":\"idle\",\"agentBadge\":\"idle\"}" };
    const req: protocol.Request = .{ .cmd = .agent_state, .id = "s1", .wait_ms = 1000, .until = &.{"idle"} };
    const condition = Condition.of(t.allocator, req).?;
    const seen = try look(t.allocator, fc.iface(), req, condition);
    defer seen.deinit(t.allocator);
    try t.expectEqualStrings(fc.agent, seen.seen.data);

    fc.agent = "[]";
    const odd = try look(t.allocator, fc.iface(), req, condition);
    defer odd.deinit(t.allocator);
    try t.expect(!odd.seen.matched);
    try t.expectEqualStrings("[]", odd.seen.data);
}

test "a text wait matches like wait-for: substring, regex per line, last lines only" {
    var fc = FakeControl{ .text = "building...\n" };
    const plain: protocol.Request = .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000, .pattern = "BUILD OK" };
    try expectLook(&fc, plain, false);
    fc.text = "building...\nBUILD OK\n$ ";
    try expectLook(&fc, plain, true);

    const regex: protocol.Request = .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000, .pattern = "^BUILD (OK|FAILED)$", .regex = true };
    try expectLook(&fc, regex, true);
    fc.text = "the BUILD OK line is not alone\n";
    try expectLook(&fc, regex, false);
    try expectLook(&fc, plain, true);

    // Only the last line counts with `lines = 1`.
    fc.text = "BUILD OK\n$ ";
    try expectLook(&fc, .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000, .pattern = "BUILD OK", .lines = 1 }, false);
    try expectLook(&fc, .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000, .pattern = "BUILD OK", .lines = 2 }, true);
}

test "a text wait reads as much scrollback as the request asked for" {
    var fc = FakeControl{ .text = "x" };
    try expectLook(&fc, .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000, .pattern = "x", .recent = 40 }, true);
    try t.expectEqual(@as(?u32, 40), fc.last_recent);
    try expectLook(&fc, .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000, .pattern = "x" }, true);
    try t.expectEqual(@as(?u32, null), fc.last_recent);
}

test "a surface that is not there, or cannot be read, is gone" {
    var fc = FakeControl{ .text = "x" };
    const text: protocol.Request = .{ .cmd = .get_text, .id = "ghost", .wait_ms = 1000, .pattern = "x" };
    const agent: protocol.Request = .{ .cmd = .agent_state, .id = "ghost", .wait_ms = 1000, .until = &.{"idle"} };
    for ([_]protocol.Request{ text, agent }) |req| {
        const seen = try look(t.allocator, fc.iface(), req, Condition.of(t.allocator, req).?);
        defer seen.deinit(t.allocator);
        try t.expect(seen == .gone);
    }

    fc.fail = true;
    for ([_]protocol.Request{
        .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000, .pattern = "x" },
        .{ .cmd = .agent_state, .id = "s1", .wait_ms = 1000, .until = &.{"idle"} },
    }) |req| {
        const seen = try look(t.allocator, fc.iface(), req, Condition.of(t.allocator, req).?);
        defer seen.deinit(t.allocator);
        try t.expect(seen == .gone);
    }
}

test "the reply carries what was seen and the verdict, in the command's own shape" {
    const text_req: protocol.Request = .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000, .pattern = "x" };
    const text = try reply(t.allocator, text_req, .{ .matched = true, .data = @constCast("a \"b\"\n") });
    defer t.allocator.free(text);
    var rt = try protocol.parseResponse(t.allocator, text);
    defer rt.deinit();
    try t.expect(rt.ok);
    try t.expectEqualStrings("a \"b\"\n", rt.result_text.?);
    try t.expectEqual(@as(?bool, true), rt.matched);

    const late = try reply(t.allocator, text_req, .{ .matched = false, .data = @constCast("still building\n") });
    defer t.allocator.free(late);
    try t.expectEqualStrings("{\"ok\":true,\"result\":\"still building\\n\",\"matched\":false}\n", late);

    const agent_req: protocol.Request = .{ .cmd = .agent_state, .id = "s1", .wait_ms = 1000, .until = &.{"idle"} };
    const agent = try reply(t.allocator, agent_req, .{ .matched = false, .data = @constCast("{\"agentState\":\"running\"}") });
    defer t.allocator.free(agent);
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"agentState\":\"running\"},\"matched\":false}\n", agent);
}

test "a look frees what it read when it runs out of memory" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var fc = FakeControl{
                .text = "one\ntwo\nBUILD OK\n",
                .agent = "{\"agentApp\":\"codex\",\"agentState\":\"idle\"}",
            };
            const text: protocol.Request = .{ .cmd = .get_text, .id = "s1", .wait_ms = 1000, .pattern = "^BUILD", .regex = true };
            const agent: protocol.Request = .{ .cmd = .agent_state, .id = "s1", .wait_ms = 1000, .until = &.{"idle"} };
            for ([_]struct { req: protocol.Request, condition: Condition }{
                .{ .req = text, .condition = .text },
                .{ .req = agent, .condition = .{ .agent = .{ .until = client.UntilSet.ready, .app = null } } },
            }) |case| {
                const seen = try look(allocator, fc.iface(), case.req, case.condition);
                defer seen.deinit(allocator);
                const line = try reply(allocator, case.req, seen.seen);
                allocator.free(line);
            }
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Probe.run, .{});
}
