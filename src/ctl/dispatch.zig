//! Runs one already-authenticated control request against the live surfaces
//! and builds the reply line. Shared by every transport of the control API —
//! the loopback server (server.zig) and, for ctl-over-relay, the remote host —
//! so a command means exactly the same thing whichever way it arrived.
//!
//! Authentication is the transport's job and happens before this is called:
//! the loopback server checks its token, the remote host opens the sealed
//! frame. `req.token` and `req.remote` are not looked at here.
const std = @import("std");
const protocol = @import("protocol.zig");
const control_mod = @import("control.zig");
const key_names = @import("key_names.zig");

/// Upper bound on keys per `send-keys` request (stack-allocated specs).
pub const max_send_keys: usize = 64;

/// The reply to a command the caller's grant does not cover.
pub const forbidden_read_only = "forbidden: remote access is read-only";

/// The reply to a command that cannot be run on a paired device
/// (`protocol.localOnly`).
pub const local_only = "this command is not available on a paired device";

/// `execute` for a caller holding `granted`: a command beyond the grant is
/// answered with `forbidden_read_only` and never reaches the Control.
pub fn executeAs(
    allocator: std.mem.Allocator,
    control: control_mod.Control,
    req: protocol.Request,
    granted: protocol.Access,
) ![]u8 {
    if (!granted.permits(req.cmd)) return protocol.encodeError(allocator, forbidden_read_only);
    return execute(allocator, control, req);
}

/// Act on `req` with full access. Returns an owned, newline-terminated reply;
/// a request the Control cannot serve is an error *reply*, not a Zig error.
/// Wherever a surface id is taken, so is the label of a live pane.
pub fn execute(allocator: std.mem.Allocator, control: control_mod.Control, request: protocol.Request) ![]u8 {
    var req = request;
    var id_buf: [16]u8 = undefined;
    // job-status looks its target up itself: it also knows closed panes.
    if (req.id.len != 0 and req.cmd != .job_status) req.id = control.resolveTarget(req.id, &id_buf);

    switch (req.cmd) {
        .job_status => {
            const activity = control.activity orelse return protocol.encodeError(allocator, "jobs unavailable");
            const job = activity.lookup(req.id, true) orelse return protocol.encodeError(allocator, "job not found");
            const json = try job.json(allocator);
            defer allocator.free(json);
            return protocol.encodeOkRawJson(allocator, json);
        },
        .label => {
            const activity = control.activity orelse return protocol.encodeError(allocator, "labels unavailable");
            if (req.label.len == 0) return protocol.encodeError(allocator, "missing label");
            activity.rename(req.id, req.label) catch |err| return protocol.encodeError(allocator, switch (err) {
                error.NotFound => "surface not found",
                error.DuplicateLabel => "label already in use",
            });
            return protocol.encodeOk(allocator);
        },
        .panes => {
            const json = (try control.listPanes(allocator)) orelse
                return protocol.encodeError(allocator, "panes not available");
            defer allocator.free(json);
            return protocol.encodeOkRawJson(allocator, json);
        },
        .ui_state => {
            const json = (try control.uiState(allocator)) orelse
                return protocol.encodeError(allocator, "ui-state not available");
            defer allocator.free(json);
            return protocol.encodeOkRawJson(allocator, json);
        },
        .get_text => {
            if (req.id.len == 0) return protocol.encodeError(allocator, "missing id");
            const text = (try control.getText(allocator, req.id, req.recent)) orelse
                return protocol.encodeError(allocator, "surface not found");
            defer allocator.free(text);
            return protocol.encodeOkText(allocator, text);
        },
        .send_text => {
            if (req.id.len == 0) return protocol.encodeError(allocator, "missing id");
            if (!control.sendText(req.id, req.data))
                return protocol.encodeError(allocator, "surface not found");
            return protocol.encodeOk(allocator);
        },
        .send_keys => {
            if (req.id.len == 0) return protocol.encodeError(allocator, "missing id");
            if (req.keys.len == 0) return protocol.encodeError(allocator, "missing keys");
            if (req.keys.len > max_send_keys) return protocol.encodeError(allocator, "too many keys");
            var specs: [max_send_keys]key_names.Spec = undefined;
            for (req.keys, 0..) |name, i| {
                specs[i] = key_names.parse(name) orelse {
                    const msg = try allocator.print("unknown key: {s}", .{name});
                    defer allocator.free(msg);
                    return protocol.encodeError(allocator, msg);
                };
            }
            return switch (control.sendKeys(req.id, specs[0..req.keys.len])) {
                .ok => protocol.encodeOk(allocator),
                .surface_not_found => protocol.encodeError(allocator, "surface not found"),
                .unencodable_key => protocol.encodeError(allocator, "key has no encoding in this terminal mode"),
            };
        },
        .spawn, .run => {
            if (req.cmd == .run and req.data.len == 0)
                return protocol.encodeError(allocator, "missing command");
            if (req.persist) {
                // Checked before anything starts, so a refusal has no effect.
                if (req.data.len == 0) return protocol.encodeError(allocator, "missing command");
                if (!control.canPersist()) return protocol.encodeError(allocator, "not started: --persist needs restore-tabs-on-startup = true in the WispTerm config");
            }
            if (req.label.len != 0) {
                const activity = control.activity orelse return protocol.encodeError(allocator, "labels unavailable");
                if (!activity.reserve(req.label)) return protocol.encodeError(allocator, "label already in use");
            }
            // Queued for the UI thread (tab creation is not thread-safe here);
            // the ticket is polled with spawn-result for the new surface id.
            const ticket = control.spawn(req.cwd, req.data, .{ .kind = req.kind, .split = req.split, .label = req.label, .persist = req.persist }) orelse {
                if (control.activity) |activity| activity.finishSpawn(req.label, null);
                return protocol.encodeError(allocator, "spawn queue full or unavailable");
            };
            var raw: [64]u8 = undefined;
            // "persist" is echoed because a WispTerm from before it ignores
            // the field: its absence tells the client nothing was promised.
            const json = std.mem.print(&raw, "{{\"ticket\":{d}{s}}}", .{ ticket, if (req.persist) ",\"persist\":true" else "" }) catch unreachable;
            return protocol.encodeOkRawJson(allocator, json);
        },
        .close => {
            if (req.id.len == 0) return protocol.encodeError(allocator, "missing id");
            const ticket = switch (control.close(req.id)) {
                .ticket => |ticket| ticket,
                .surface_not_found => return protocol.encodeError(allocator, "surface not found"),
                .unavailable => return protocol.encodeError(allocator, "close queue full or unavailable"),
            };
            var raw: [48]u8 = undefined;
            const json = std.mem.print(&raw, "{{\"ticket\":{d}}}", .{ticket}) catch unreachable;
            return protocol.encodeOkRawJson(allocator, json);
        },
        .agent_state => {
            if (req.id.len == 0) return protocol.encodeError(allocator, "missing id");
            const json = (try control.agentState(allocator, req.id)) orelse
                return protocol.encodeError(allocator, "surface not found");
            defer allocator.free(json);
            return protocol.encodeOkRawJson(allocator, json);
        },
        .spawn_result => {
            const ticket = req.ticket orelse return protocol.encodeError(allocator, "missing ticket");
            const json = (try control.spawnResult(allocator, ticket)) orelse
                return protocol.encodeError(allocator, "unknown ticket");
            defer allocator.free(json);
            return protocol.encodeOkRawJson(allocator, json);
        },
        // The loopback server answers these before a request gets here, so one
        // that does came from a paired device.
        .remotes, .events, .session_start, .session_end => return protocol.encodeError(allocator, local_only),
    }
}

// ---- tests ----
// Command semantics are covered through the loopback server's tests
// (server.zig), which run every command through `execute`. These cover what
// is specific to this module: the access gate.
const t = std.testing;
const Activity = @import("activity.zig").Activity;

/// Counts what reaches the Control, so a refused command can be shown to have
/// touched nothing.
const CountingControl = struct {
    restores: bool = false,
    persisted: bool = false,
    reads: u32 = 0,
    writes: u32 = 0,

    fn list_panes(ctx: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
        self(ctx).reads += 1;
        return try a.dupe(u8, "{\"tabs\":[]}");
    }
    fn ui_state(ctx: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
        self(ctx).reads += 1;
        return try a.dupe(u8, "{}");
    }
    fn get_text(ctx: *anyopaque, a: std.mem.Allocator, _: []const u8, _: ?u32) anyerror!?[]u8 {
        self(ctx).reads += 1;
        return try a.dupe(u8, "screen");
    }
    fn agent_state(ctx: *anyopaque, a: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
        self(ctx).reads += 1;
        return try a.dupe(u8, "{\"agentState\":\"idle\"}");
    }
    fn spawn_result(ctx: *anyopaque, a: std.mem.Allocator, _: u32) anyerror!?[]u8 {
        self(ctx).reads += 1;
        return try a.dupe(u8, "{\"pending\":true}");
    }
    fn send_text(ctx: *anyopaque, _: []const u8, _: []const u8) bool {
        self(ctx).writes += 1;
        return true;
    }
    fn send_keys(ctx: *anyopaque, _: []const u8, _: []const key_names.Spec) control_mod.SendKeysResult {
        self(ctx).writes += 1;
        return .ok;
    }
    fn spawn(ctx: *anyopaque, _: []const u8, _: []const u8, opts: control_mod.SpawnOptions) ?u32 {
        self(ctx).writes += 1;
        self(ctx).persisted = opts.persist;
        return 1;
    }
    fn can_persist(ctx: *anyopaque) bool {
        return self(ctx).restores;
    }
    fn close(ctx: *anyopaque, id: []const u8) control_mod.CloseResult {
        if (!std.mem.eql(u8, id, "s1")) return .surface_not_found;
        self(ctx).writes += 1;
        return .{ .ticket = 7 };
    }
    fn self(ctx: *anyopaque) *CountingControl {
        return @ptrCast(@alignCast(ctx));
    }
    fn iface(cc: *CountingControl) control_mod.Control {
        return .{ .ctx = cc, .vtable = &.{
            .list_panes = list_panes,
            .get_text = get_text,
            .send_text = send_text,
            .send_keys = send_keys,
            .ui_state = ui_state,
            .spawn = spawn,
            .agent_state = agent_state,
            .spawn_result = spawn_result,
            .close = close,
            .can_persist = can_persist,
        } };
    }
};

const read_requests = [_]protocol.Request{
    .{ .cmd = .panes },
    .{ .cmd = .ui_state },
    .{ .cmd = .get_text, .id = "s1" },
    .{ .cmd = .agent_state, .id = "s1" },
    .{ .cmd = .spawn_result, .ticket = 1 },
};
const local_only_commands = [_]protocol.Cmd{ .remotes, .events, .session_start, .session_end };
const write_requests = [_]protocol.Request{
    .{ .cmd = .send_text, .id = "s1", .data = "ls\n" },
    .{ .cmd = .send_keys, .id = "s1", .keys = &.{"enter"} },
    .{ .cmd = .spawn, .data = "bash" },
    .{ .cmd = .run, .data = "make" },
    .{ .cmd = .close, .id = "s1" },
};

test "persist is refused before launch unless the pane will come back, and is echoed" {
    var cc = CountingControl{};
    for ([_]struct { req: protocol.Request, restores: bool, reply: []const u8, writes: u32 }{
        .{ .req = .{ .cmd = .run, .data = "make", .persist = true }, .restores = false, .reply = "restore-tabs-on-startup = true", .writes = 0 },
        .{ .req = .{ .cmd = .spawn, .persist = true }, .restores = true, .reply = "missing command", .writes = 0 },
        .{ .req = .{ .cmd = .run, .data = "make", .persist = true }, .restores = true, .reply = "{\"ticket\":1,\"persist\":true}", .writes = 1 },
        .{ .req = .{ .cmd = .run, .data = "make" }, .restores = true, .reply = "{\"ticket\":1}", .writes = 2 },
    }) |case| {
        cc.restores = case.restores;
        const reply = try executeAs(t.allocator, cc.iface(), case.req, .write);
        defer t.allocator.free(reply);
        try t.expect(std.mem.indexOf(u8, reply, case.reply) != null);
        try t.expectEqual(case.writes, cc.writes);
        if (case.writes != 0) try t.expectEqual(case.req.persist, cc.persisted);
    }
}

test "a read grant serves every observing command" {
    var cc = CountingControl{};
    for (read_requests) |req| {
        const reply = try executeAs(t.allocator, cc.iface(), req, .read);
        defer t.allocator.free(reply);
        try t.expect(std.mem.indexOf(u8, reply, "\"ok\":true") != null);
    }
    try t.expectEqual(@as(u32, read_requests.len), cc.reads);
    try t.expectEqual(@as(u32, 0), cc.writes);
}

test "a read grant refuses send-text, send-keys and spawn before they reach a terminal" {
    var cc = CountingControl{};
    for (write_requests) |req| {
        const reply = try executeAs(t.allocator, cc.iface(), req, .read);
        defer t.allocator.free(reply);
        var parsed = try protocol.parseResponse(t.allocator, reply);
        defer parsed.deinit();
        try t.expect(!parsed.ok);
        try t.expectEqualStrings(forbidden_read_only, parsed.error_msg);
    }
    try t.expectEqual(@as(u32, 0), cc.writes);
    try t.expectEqual(@as(u32, 0), cc.reads);
}

test "a write grant serves every command, exactly as execute does" {
    var cc = CountingControl{};
    for (read_requests ++ write_requests) |req| {
        const granted = try executeAs(t.allocator, cc.iface(), req, .write);
        defer t.allocator.free(granted);
        const direct = try execute(t.allocator, cc.iface(), req);
        defer t.allocator.free(direct);
        try t.expectEqualStrings(direct, granted);
        try t.expect(std.mem.indexOf(u8, granted, "\"ok\":true") != null);
    }
    try t.expectEqual(@as(u32, 2 * read_requests.len), cc.reads);
    try t.expectEqual(@as(u32, 2 * write_requests.len), cc.writes);
}

test "the lists above, jobs and labels are every command there is" {
    // job-status and label are about panes by name, tested below.
    try t.expectEqual(@typeInfo(protocol.Cmd).@"enum".field_names.len, read_requests.len + write_requests.len + local_only_commands.len + 2);
}

test "a command that only makes sense locally is not run for a paired device, whatever the grant" {
    var cc = CountingControl{};
    var activity: Activity = .{};
    const id = "0000000000000001";
    const launch = "0123456789abcdef0123456789abcdef";
    try t.expect(activity.open(id.*, launch.*));
    var control = cc.iface();
    control.activity = &activity;
    for (local_only_commands) |cmd| {
        try t.expect(protocol.localOnly(cmd));
        const reply = try executeAs(t.allocator, control, .{
            .cmd = cmd,
            .id = id,
            .launch_id = launch,
            .kind = "codex",
            .session_id = "test-123",
        }, .write);
        defer t.allocator.free(reply);
        var parsed = try protocol.parseResponse(t.allocator, reply);
        defer parsed.deinit();
        try t.expect(!parsed.ok);
        try t.expectEqualStrings(local_only, parsed.error_msg);
    }
    try t.expect(activity.lookup(id, false).?.session == null);
    try t.expectEqual(@as(u32, 0), cc.reads + cc.writes);
}

test "a read grant reads a job by its label but cannot name or start one" {
    var cc = CountingControl{};
    var activity: Activity = .{};
    const id = "0000000000000001";
    try t.expect(activity.open(id.*, null));
    var control = cc.iface();
    control.activity = &activity;

    const rename: protocol.Request = .{ .cmd = .label, .id = id, .label = protocol.Label.parse("tests").? };
    const refused = try executeAs(t.allocator, control, rename, .read);
    defer t.allocator.free(refused);
    try t.expect(std.mem.indexOf(u8, refused, forbidden_read_only) != null);
    try t.expect(activity.lookup("tests", false) == null);

    const named = try executeAs(t.allocator, control, rename, .write);
    defer t.allocator.free(named);
    try t.expect(std.mem.indexOf(u8, named, "\"ok\":true") != null);

    const job = try executeAs(t.allocator, control, .{ .cmd = .job_status, .id = "tests" }, .read);
    defer t.allocator.free(job);
    try t.expect(std.mem.indexOf(u8, job, id) != null);
    try t.expect(std.mem.indexOf(u8, job, "\"running\"") != null);

    // A label in use is refused before anything is started.
    const twice = try executeAs(t.allocator, control, .{ .cmd = .run, .data = "make", .label = protocol.Label.parse("tests").? }, .write);
    defer t.allocator.free(twice);
    try t.expect(std.mem.indexOf(u8, twice, "label already in use") != null);
    try t.expectEqual(@as(u32, 0), cc.writes);
}

test "close answers with a ticket, or says why nothing was queued" {
    var cc = CountingControl{};
    const Case = struct { id: []const u8, reply: []const u8 };
    for ([_]Case{
        .{ .id = "s1", .reply = "{\"ok\":true,\"result\":{\"ticket\":7}}\n" },
        .{ .id = "gone", .reply = "{\"ok\":false,\"error\":\"surface not found\"}\n" },
        .{ .id = "", .reply = "{\"ok\":false,\"error\":\"missing id\"}\n" },
    }) |case| {
        const reply = try execute(t.allocator, cc.iface(), .{ .cmd = .close, .id = case.id });
        defer t.allocator.free(reply);
        try t.expectEqualStrings(case.reply, reply);
    }
    try t.expectEqual(@as(u32, 1), cc.writes);
}

test "close takes the label of a live pane, and not that of a closed one" {
    const Seen = struct {
        var id: [16]u8 = undefined;
        fn close(_: *anyopaque, target: []const u8) control_mod.CloseResult {
            if (target.len != 16) return .surface_not_found;
            @memcpy(&id, target);
            return .{ .ticket = 1 };
        }
    };
    var activity: Activity = .{};
    const id = "00000000000000c1".*;
    const label = protocol.Label.parse("tests").?;
    try t.expect(activity.open(id, null));
    try activity.rename(&id, label);
    var cc = CountingControl{};
    var control = cc.iface();
    var vtable = control.vtable.*;
    vtable.close = Seen.close;
    control.vtable = &vtable;
    control.activity = &activity;

    const queued = try execute(t.allocator, control, .{ .cmd = .close, .id = "tests" });
    defer t.allocator.free(queued);
    try t.expect(std.mem.indexOf(u8, queued, "\"ticket\":1") != null);
    try t.expectEqualStrings(&id, &Seen.id);

    activity.close(id);
    const gone = try execute(t.allocator, control, .{ .cmd = .close, .id = "tests" });
    defer t.allocator.free(gone);
    try t.expect(std.mem.indexOf(u8, gone, "surface not found") != null);
}
