//! wisptermctl — standalone CLI client for the WispTerm agent terminal control
//! API. Auto-discovers the running instance via <config-dir>/agent-control.json
//! (port + token), then speaks the JSON-lines protocol over loopback TCP.
//!
//! Commands:
//!   wisptermctl panes
//!   wisptermctl label -t <target> NAME
//!   wisptermctl run [--label NAME] [--split right|below] [--persist] -- program args...
//!   wisptermctl wait TARGET [--timeout SECONDS]
//!   wisptermctl close       -t <surface-id>
//!   wisptermctl events --json
//!   wisptermctl get-text    -t <surface-id> [--recent N]
//!   wisptermctl send-text   -t <surface-id> "<text with \n \t \xNN escapes>"
//!   wisptermctl send-keys   -t <surface-id> <key>... (esc, enter, ctrl+c, shift+tab, up, f5, …)
//!   wisptermctl wait-for    -t <surface-id> "<substring|regex>" [--regex] [--lines N] [--timeout SECONDS]
//!   wisptermctl spawn       [--cwd DIR] [--kind AGENT] [--split right|down] [--wait-ready] [-- program args...]
//!   wisptermctl agent-state -t <surface-id>
//!   wisptermctl wait-agent  -t <surface-id> [--until STATE]... [--timeout SECONDS]
//!   wisptermctl prompt      -t <surface-id> "<text>" [--wait] [--until STATE]... [--timeout SECONDS]
//!   wisptermctl host enable|disable|status, pair, add, unpair, remotes
//!   wisptermctl --version
//!
//! `--remote <device>` before or among a command's options runs it on a paired
//! device instead. The client reads the pairing file and connects to the relay
//! itself (ctl/remote_link.zig over platform/remote_transport_std.zig): the
//! machine it runs on needs no WispTerm.
//!
//! Lean by design: imports only ctl/* (+ the pure terminal_agents detector and
//! screen regex) and the parts of platform/ that need nothing linked, so it
//! builds without any GUI/SDL dependencies and for every platform from one.
const app_io = @import("runtime.zig");
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("ctl/protocol.zig");
const discovery = @import("ctl/discovery.zig");
const client = @import("ctl/client.zig");
const transport = @import("ctl/transport.zig");
const skill = @import("ctl/skill.zig");
const session_hook = @import("ctl/session_hook.zig");
const remote_link = @import("ctl/remote_link.zig");
const remote_wire = @import("ctl/remote_wire.zig");
const wait_retry = @import("ctl/wait_retry.zig");
const setup_args = @import("ctl/setup_args.zig");
const setup_cli = @import("ctl/setup_cli.zig");
const version = @import("ctl/version.zig");
const platform_device_name = @import("platform/device_name.zig");

const ResultKind = enum { raw, text, ok_only };

const WAIT_POLL_MS: u64 = 500;
/// Agent-state waits poll faster: the server answers from a published mirror,
/// so a round trip is cheap and the wait returns within ~100 ms of the edge.
const AGENT_POLL_MS: u64 = 100;
/// `spawn` on a paired device: how often to ask for the new surface's id.
const REMOTE_SPAWN_POLL_MS: u64 = 250;
/// After submitting a prompt, how long to wait for the agent to visibly react
/// (working or blocked) before reporting `prompt_stalled`.
const PROMPT_ACTIVITY_WINDOW_MS: i64 = 5000;
/// How long `spawn` waits for the UI thread to report the new surface id.
const SPAWN_RESOLVE_MS: i64 = 5000;

/// Exit codes beyond 0/1/2 (ok / request failed / timed out), mirroring the
/// herdr error names scripts key on.
const EXIT_TIMEOUT: u8 = 2;
const EXIT_AGENT_BLOCKED: u8 = 3;
const EXIT_PROMPT_STALLED: u8 = 4;
const EXIT_AGENT_NOT_READY: u8 = 5;
/// A wait on a paired device ended because it could not be reached (again).
/// How what was waited for went is not known.
const EXIT_CONTACT_LOST: u8 = 6;

/// Where requests go: to the running instance on this machine or, through the
/// relay, to a paired device.
const Link = struct {
    /// The instance on this machine. Unused with `devices`.
    port: u16 = 0,
    token: []const u8 = "",
    /// The paired device, and the connections to such devices.
    remote: []const u8 = "",
    devices: ?*remote_link.Manager = null,
    /// What makes those connections.
    dialer: ?*remote_wire.StdDialer = null,

    /// How waits are paced: polled here, held by a paired device.
    fn pacing(self: Link) client.WaitPacing {
        return .{ .remote = self.devices != null };
    }

    /// For a wait on the terminal `target`, a label or a surface id.
    fn retryFor(target: []const u8) wait_retry.Retry {
        return .{ .by_label = !protocol.validHexId(target, 16) };
    }

    /// For a wait on a terminal this command has already asked about.
    fn retryFollowing(self: Link) wait_retry.Retry {
        const devices = self.devices orelse return .following(null);
        return .following(devices.statusOf(self.remote).instance);
    }
};

pub fn main(context: std.process.Init) !void {
    app_io.init(context);
    const allocator = context.gpa;

    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const raw_args = try app_io.args().toSlice(args_arena.allocator());

    const split = client.splitRemote(args_arena.allocator(), raw_args[1..]) catch |err| {
        try stderrPrint(allocator, "wisptermctl: {s}\n\n", .{@errorName(err)});
        try stderrAll(USAGE);
        std.process.exit(2);
    };

    const action = client.parseArgs(split.rest) catch |err| {
        if (err == error.InvalidRelayKeySource) {
            try stderrAll("wisptermctl: `--relay-key` takes `clipboard`, `stdin` or `none`, not the key itself: arguments end up in shell histories\n");
            std.process.exit(2);
        }
        // Unknown command / bad flags: the reason, then usage, to stderr.
        try stderrPrint(allocator, "wisptermctl: {s}\n\n", .{@errorName(err)});
        try stderrAll(USAGE);
        std.process.exit(2);
    };
    if (action == .help) {
        try stdoutAll(USAGE); // explicit help: usage to stdout, exit 0
        return;
    }
    if (action == .version) {
        try stdoutAll("wisptermctl " ++ version.string ++ "\n");
        return;
    }
    if (split.remote.len != 0 and !client.takesRemote(action)) {
        try stderrPrint(allocator, "wisptermctl: {s} is for this machine only; it does not take --remote\n", .{@tagName(action)});
        std.process.exit(2);
    }
    if (action == .skill) {
        const result = skill.run(args_arena.allocator(), action.skill) catch |err| {
            try stderrPrint(allocator, "wisptermctl skill {s}: {s}\n", .{ @tagName(action.skill), @errorName(err) });
            std.process.exit(1);
        };
        return stdoutAll(result);
    }
    if (action == .skill_hook) {
        runSessionHook(args_arena.allocator(), action.skill_hook) catch {};
        return;
    }

    if (action == .setup or action == .remotes or split.remote.len != 0) {
        var name_buf: platform_device_name.Buffer = undefined;
        var dialer = remote_wire.StdDialer.init(setup_cli.deviceName(args_arena.allocator(), &name_buf));
        if (action == .setup) return runSetup(args_arena.allocator(), &dialer, action.setup);

        const devices = try remote_link.Manager.create(allocator, .{ .wires = dialer.factory() });
        defer devices.destroy();
        if (action == .remotes) {
            const json = (try devices.listJson(allocator)) orelse {
                try stderrAll("wisptermctl: cannot read the device pairing file\n");
                std.process.exit(1);
            };
            defer allocator.free(json);
            return stdoutPrint(allocator, "{s}\n", .{json});
        }
        // Heartbeats, for the pauses between the rounds of a long wait.
        try devices.start();
        return runAction(allocator, .{ .remote = split.remote, .devices = devices, .dialer = &dialer }, action);
    }

    const found = (try discovery.read(allocator)) orelse {
        try stderrAll("wisptermctl: agent control is not enabled. Set `agent-control-enabled = true` in your WispTerm config and restart.\n" ++
            "(To control another device instead: --remote <device>, see `wisptermctl remotes`.)\n");
        std.process.exit(1);
    };
    defer allocator.free(found.token);
    return runAction(allocator, .{ .port = found.port, .token = found.token }, action);
}

fn runSetup(arena: std.mem.Allocator, dialer: *remote_wire.StdDialer, command: setup_args.Command) !void {
    const io = app_io.io();
    var out = std.Io.File.stdout().writerStreaming(io, &.{});
    var err = std.Io.File.stderr().writerStreaming(io, &.{});
    const code = try setup_cli.run(arena, .{
        .wires = dialer.factory(),
        .out = &out.interface,
        .err = &err.interface,
    }, command);
    if (code != 0) std.process.exit(code);
}

fn runAction(allocator: std.mem.Allocator, info: Link, action: client.Action) !void {
    switch (action) {
        .skill, .skill_hook, .setup, .remotes, .version => unreachable, // done by `main`
        .panes => try runOnce(allocator, info, .{ .token = info.token, .cmd = .panes }, .raw),
        .ui_state => try runOnce(allocator, info, .{ .token = info.token, .cmd = .ui_state }, .raw),
        .get_text => |g| try runOnce(allocator, info, .{ .token = info.token, .cmd = .get_text, .id = g.id, .recent = g.recent }, .text),
        .send_text => |s| try sendText(allocator, info, s.id, s.data, s.submit),
        .label => |l| try runOnce(allocator, info, .{ .token = info.token, .cmd = .label, .id = l.id, .label = l.label }, .ok_only),
        .close => |c| try runClose(allocator, info, c.id),
        .wait => |w| try waitForExit(allocator, info, w.id, w.timeout_ms),
        .events => try streamEvents(allocator, info),
        .send_keys => |k| try runOnce(allocator, info, .{ .token = info.token, .cmd = .send_keys, .id = k.id, .keys = k.keys }, .ok_only),
        .spawn => |sp| try runSpawn(allocator, info, sp),
        .wait_for => |w| try runWaitFor(allocator, info, w),
        .agent_state => |a| try runOnce(allocator, info, .{ .token = info.token, .cmd = .agent_state, .id = a.id }, .raw),
        .wait_agent => |w| {
            var retry = Link.retryFor(w.id);
            const final = try waitAgentState(allocator, info, &retry, w.id, w.until, w.timeout_ms, null);
            try printAgentState(allocator, final);
        },
        .prompt => |p| try runPrompt(allocator, info, p),
        .help => try stdoutAll(USAGE),
    }
}

fn runSessionHook(arena: std.mem.Allocator, provider: protocol.Provider) !void {
    const env = app_io.environ();
    const surface = try env.getAlloc(arena, "WISPTERM_SURFACE_ID");
    const launch = try env.getAlloc(arena, "WISPTERM_LAUNCH_ID");
    const input = try app_io.readToEndAlloc(.stdin(), arena, protocol.max_request_bytes);
    var request = try session_hook.parse(arena, provider, surface, launch, input);
    const found = (try discovery.read(arena)) orelse return;
    const info: Link = .{ .port = found.port, .token = found.token };
    request.token = info.token;
    const reply = try requestOnce(arena, info, request);
    var response = try protocol.parseResponse(arena, reply);
    defer response.deinit();
    if (response.ok and request.cmd == .session_start) {
        try stdoutAll(try session_hook.context(arena, surface));
        try stdoutAll("\n");
    }
}

/// A surface's agent state as the server reports it.
const AgentSnapshot = struct {
    id: [16]u8,
    app: client.AgentApp,
    state: client.AgentState,
    confidence: u8,
    /// Owned JSON text of the `agent-state` result, for printing.
    json: []u8,

    fn deinit(self: AgentSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.json);
    }
};

/// What a wait asks a paired device to hold an `agent-state` request for.
const AgentHold = struct {
    until: client.UntilSet,
    app: ?client.AgentApp = null,
    /// 0 = not held: answered at once.
    ms: u32,
};

/// One `agent-state` round trip. Exits (1) when the surface is gone or the
/// server cannot be reached, like every other request. With `hold`, a paired
/// device answers when the state is one waited for, or when the time is up:
/// either way the answer is the state it saw, and the caller checks it.
fn fetchAgentState(allocator: std.mem.Allocator, info: Link, id: []const u8, hold: ?AgentHold) !AgentSnapshot {
    var labels: [client.UntilSet.max_labels][]const u8 = undefined;
    var resp = try requestChecked(allocator, info, agentStateRequest(info, id, hold, &labels));
    defer resp.deinit();
    return agentSnapshot(allocator, resp);
}

/// `labels` is what the request's `until` points into.
fn agentStateRequest(info: Link, id: []const u8, hold: ?AgentHold, labels: *[client.UntilSet.max_labels][]const u8) protocol.Request {
    var req: protocol.Request = .{ .token = info.token, .cmd = .agent_state, .id = id };
    if (hold) |h| {
        if (h.ms != 0) {
            req.wait_ms = h.ms;
            req.until = h.until.labels(labels);
            if (h.app) |app| req.app = app.label();
        }
    }
    return req;
}

fn agentSnapshot(allocator: std.mem.Allocator, resp: protocol.Response) !AgentSnapshot {
    const json = try allocator.dupe(u8, resp.result_raw);
    errdefer allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    const obj = if (parsed.value == .object) parsed.value.object else return error.MalformedResponse;
    const key = jsonString(obj, "id") orelse return error.MalformedResponse;
    if (key.len != 16) return error.MalformedResponse;
    const reading = try client.parseAgentReading(allocator, json);
    return .{
        .id = key[0..16].*,
        .app = reading.app,
        .state = reading.state,
        .confidence = reading.confidence,
        .json = json,
    };
}

fn jsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn printAgentState(allocator: std.mem.Allocator, snap: AgentSnapshot) !void {
    defer snap.deinit(allocator);
    try stdoutAll(snap.json);
    try stdoutAll("\n");
}

/// Poll `agent-state` until the state is in `until` (or, when `want_app` is
/// set, until that agent is identified AND in `until`). Returns the final
/// snapshot; exits 2 on timeout. On a paired device each round is held there
/// instead (see `client.WaitPacing`), and contact lost is made again.
fn waitAgentState(
    allocator: std.mem.Allocator,
    info: Link,
    retry: *wait_retry.Retry,
    id: []const u8,
    until: client.UntilSet,
    timeout_ms: u32,
    want_app: ?client.AgentApp,
) !AgentSnapshot {
    const pacing = info.pacing();
    const start = app_io.milliTimestamp();
    while (true) {
        const round_start = app_io.milliTimestamp();
        const remaining = @as(i64, timeout_ms) - (round_start - start);
        var labels: [client.UntilSet.max_labels][]const u8 = undefined;
        const hold: AgentHold = .{ .until = until, .app = want_app, .ms = pacing.holdMs(remaining) };
        var resp = try waitRound(allocator, info, retry, agentStateRequest(info, id, hold, &labels), .{ .start = start, .timeout_ms = timeout_ms }) orelse continue;
        defer resp.deinit();
        const snap = try agentSnapshot(allocator, resp);
        const app_ok = if (want_app) |app| snap.app == app else true;
        if (app_ok and until.contains(snap.state)) return snap;
        snap.deinit(allocator);
        if (app_io.milliTimestamp() - start >= @as(i64, @intCast(timeout_ms))) {
            try stderrPrint(allocator, "wisptermctl: timed out after {d}ms waiting for agent state\n", .{timeout_ms});
            std.process.exit(EXIT_TIMEOUT);
        }
        app_io.sleep(pacing.pauseMs(AGENT_POLL_MS, app_io.milliTimestamp() - round_start) * std.time.ns_per_ms);
    }
}

fn runSpawn(allocator: std.mem.Allocator, info: Link, sp: anytype) !void {
    // `--kind` prepends the agent's launcher to the argv tail.
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer parts.deinit(allocator);
    var kind_label: []const u8 = "";
    var want_app: ?client.AgentApp = null;
    if (sp.kind.len != 0) {
        const kind = client.resolveKind(sp.kind) orelse unreachable; // validated by parseArgs
        try parts.append(allocator, kind.executable);
        kind_label = kind.label;
        want_app = kind.app;
    }
    try parts.appendSlice(allocator, sp.command);
    const command = client.commandLine(allocator, parts.items, builtin.os.tag == .windows) catch |err| {
        try stderrPrint(allocator, "wisptermctl: {s}\n", .{@errorName(err)});
        std.process.exit(2);
    };
    defer allocator.free(command);

    var resp = try requestChecked(allocator, info, .{
        .token = info.token,
        .cmd = if (sp.run) .run else .spawn,
        .label = sp.label,
        .data = command,
        .cwd = sp.cwd,
        .kind = kind_label,
        .split = sp.split,
        .persist = sp.persist,
    });
    defer resp.deinit();
    const ticket = ticketFromResult(allocator, resp.result_raw) catch {
        try stderrAll("wisptermctl: malformed spawn reply from WispTerm\n");
        std.process.exit(1);
    };

    // The UI thread creates the terminal on its next tick; resolve its id.
    const surface_id = try resolveTicket(allocator, info, ticket, .{
        .failed = "spawn failed (WispTerm could not open the terminal)",
        .timed_out = "spawn accepted but no terminal appeared in time",
    });
    defer allocator.free(surface_id);
    if (sp.persist and !persistConfirmed(allocator, resp.result_raw))
        try stderrAll("wisptermctl: warning: this WispTerm is too old for --persist; the command runs now but will not start again after a restart\n");

    if (!sp.wait_ready) {
        try stdoutPrint(allocator, "{{\"surfaceId\":\"{s}\"}}\n", .{surface_id});
        return;
    }
    // Like herdr's `agent start`: return once the agent is identified and
    // accepts input; a blocked agent (e.g. a trust prompt) returns
    // agent_not_ready so the caller can look before typing.
    var retry = info.retryFollowing();
    const snap = try waitAgentState(allocator, info, &retry, surface_id, client.UntilSet.ready, sp.timeout_ms, want_app);
    defer snap.deinit(allocator);
    try stdoutPrint(allocator, "{{\"surfaceId\":\"{s}\",\"agentApp\":\"{s}\",\"agentState\":\"{s}\"}}\n", .{ surface_id, snap.app.label(), snap.state.label() });
    if (client.UntilSet.blocked.contains(snap.state)) {
        try stderrAll("wisptermctl: agent_not_ready (the agent is waiting for a decision)\n");
        std.process.exit(EXIT_AGENT_NOT_READY);
    }
}

fn ticketFromResult(allocator: std.mem.Allocator, raw: []const u8) !u32 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.MalformedResponse;
    const v = parsed.value.object.get("ticket") orelse return error.MalformedResponse;
    if (v != .integer or v.integer < 0) return error.MalformedResponse;
    return @intCast(@min(v.integer, std.math.maxInt(u32)));
}

/// Whether the reply to a `--persist` request says it was understood.
fn persistConfirmed(allocator: std.mem.Allocator, raw: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const v = parsed.value.object.get("persist") orelse return false;
    return v == .bool and v.bool;
}

/// Close one pane and wait until it is gone.
fn runClose(allocator: std.mem.Allocator, info: Link, id: []const u8) !void {
    var resp = try requestChecked(allocator, info, .{ .token = info.token, .cmd = .close, .id = id });
    defer resp.deinit();
    const ticket = ticketFromResult(allocator, resp.result_raw) catch {
        try stderrAll("wisptermctl: malformed close reply from WispTerm\n");
        std.process.exit(1);
    };
    const surface_id = try resolveTicket(allocator, info, ticket, .{
        .failed = "close failed",
        .timed_out = "close accepted but the pane was not closed in time",
    });
    allocator.free(surface_id);
}

/// What to say when a queued spawn or close comes to nothing.
const TicketMessages = struct {
    /// Used when WispTerm gives no reason of its own.
    failed: []const u8,
    timed_out: []const u8,
};

/// Poll `spawn-result` until the UI thread has opened or closed the terminal.
/// Returns its id, owned.
fn resolveTicket(allocator: std.mem.Allocator, info: Link, ticket: u32, messages: TicketMessages) ![]u8 {
    const start = app_io.milliTimestamp();
    while (true) {
        var resp = try requestChecked(allocator, info, .{ .token = info.token, .cmd = .spawn_result, .ticket = ticket });
        defer resp.deinit();
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, resp.result_raw, .{});
        defer parsed.deinit();
        if (parsed.value == .object) {
            const obj = parsed.value.object;
            if (jsonString(obj, "surfaceId")) |id| return try allocator.dupe(u8, id);
            if (obj.get("failed") != null) {
                try stderrPrint(allocator, "wisptermctl: {s}\n", .{jsonString(obj, "error") orelse messages.failed});
                std.process.exit(1);
            }
        }
        if (app_io.milliTimestamp() - start >= SPAWN_RESOLVE_MS) {
            try stderrPrint(allocator, "wisptermctl: {s}\n", .{messages.timed_out});
            std.process.exit(EXIT_TIMEOUT);
        }
        const poll_ms: u64 = if (info.devices != null) REMOTE_SPAWN_POLL_MS else AGENT_POLL_MS;
        app_io.sleep(poll_ms * std.time.ns_per_ms);
    }
}

/// One authenticated request and one mailbox item, even for a long prompt.
fn sendText(a: std.mem.Allocator, info: Link, id: []const u8, escaped: []const u8, submit: bool) !void {
    const data = try client.decodeEscapes(a, escaped);
    defer a.free(data);
    const payload = if (submit) try std.mem.concat(a, u8, &.{ data, "\r" }) else data;
    defer if (submit) a.free(payload);
    try runOnce(a, info, .{ .token = info.token, .cmd = .send_text, .id = id, .data = payload }, .ok_only);
}

fn waitForExit(a: std.mem.Allocator, info: Link, target: []const u8, timeout: ?u32) !void {
    const pacing = info.pacing();
    const start = app_io.milliTimestamp();
    // Resolve a label exactly once. Reassigning it must not retarget a wait.
    var fixed_id: [16]u8 = undefined;
    var id = target;
    var retry = Link.retryFor(target);
    while (true) {
        const round_start = app_io.milliTimestamp();
        // A WispTerm that does not name its run could have been restarted
        // while contact was lost, and the id be another terminal's: there the
        // label is asked about again.
        const by_label_again = retry.lost and retry.instance == null;
        if (by_label_again) id = target;
        var response = try waitRound(a, info, &retry, .{ .token = info.token, .cmd = .job_status, .id = id }, .{ .start = start, .timeout_ms = timeout }) orelse continue;
        defer response.deinit();
        const job = response.parsed.value.object.get("result") orelse return error.MalformedResponse;
        if (job != .object) return error.MalformedResponse;
        const key = jsonString(job.object, "id") orelse return error.MalformedResponse;
        if (key.len != fixed_id.len) return error.MalformedResponse;
        if (by_label_again and !std.mem.eql(u8, &fixed_id, key)) try exitReplaced();
        @memcpy(&fixed_id, key);
        id = &fixed_id;
        const state = jsonString(job.object, "state") orelse return error.MalformedResponse;
        if (std.mem.eql(u8, state, "exited")) {
            const value = job.object.get("exitCode") orelse return error.MalformedResponse;
            if (value != .integer) return error.MalformedResponse;
            const code = std.math.cast(u32, value.integer) orelse return error.MalformedResponse;
            if (builtin.os.tag == .windows) std.os.windows.ntdll.RtlExitUserProcess(code);
            std.process.exit(@truncate(code));
        }
        if (!std.mem.eql(u8, state, "running")) {
            try stderrAll("wisptermctl: no child exit status available\n");
            std.process.exit(1);
        }
        if (timeout) |ms| {
            if (app_io.milliTimestamp() - start >= ms) {
                try stderrAll("wisptermctl: wait timed out\n");
                std.process.exit(EXIT_TIMEOUT);
            }
        }
        app_io.sleep(pacing.pauseMs(AGENT_POLL_MS, app_io.milliTimestamp() - round_start) * std.time.ns_per_ms);
    }
}

/// One long-lived connection. Preserve JSON lines across arbitrary TCP
/// chunk boundaries and swallow idle keepalives.
fn streamEvents(a: std.mem.Allocator, info: Link) !void {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", info.port);
    const stream = try addr.connect(app_io.io(), .{ .mode = .stream });
    defer stream.close(app_io.io());
    const req = try protocol.encodeRequest(a, .{ .token = info.token, .cmd = .events });
    defer a.free(req);
    try transport.sendAll(stream.socket.handle, req);
    var input: [4096]u8 = undefined;
    var line: std.ArrayListUnmanaged(u8) = .empty;
    defer line.deinit(a);
    var ready = false;
    while (true) {
        const n = try transport.recv(stream.socket.handle, &input);
        if (n == 0) {
            try stderrAll("wisptermctl: event stream closed\n");
            std.process.exit(1);
        }
        var remaining = input[0..n];
        while (remaining.len != 0) {
            const end = std.mem.indexOfScalar(u8, remaining, '\n');
            const size = end orelse remaining.len;
            if (line.items.len + size > 65536) return error.MalformedResponse;
            try line.appendSlice(a, remaining[0..size]);
            if (end == null) break;
            remaining = remaining[size + 1 ..];
            if (line.items.len == 0) continue;
            if (!ready) {
                const parsed = try std.json.parseFromSlice(std.json.Value, a, line.items, .{});
                defer parsed.deinit();
                if (parsed.value != .object) return error.MalformedResponse;
                if (!std.mem.eql(u8, jsonString(parsed.value.object, "type") orelse "", "ready")) {
                    try stderrPrint(a, "wisptermctl: {s}\n", .{jsonString(parsed.value.object, "error") orelse "subscription failed"});
                    std.process.exit(1);
                }
                ready = true;
            }
            try line.append(a, '\n');
            try stdoutAll(line.items);
            line.clearRetainingCapacity();
        }
    }
}

fn runPrompt(allocator: std.mem.Allocator, info: Link, p: anytype) !void {
    // A blocked agent gets no input: the dialog must be answered first
    // (herdr's agent_blocked).
    const before = try fetchAgentState(allocator, info, p.id, null);
    defer before.deinit(allocator);
    if (client.UntilSet.blocked.contains(before.state)) {
        try stderrAll("wisptermctl: agent_blocked (the agent is waiting for a decision; answer it with send-text first)\n");
        std.process.exit(EXIT_AGENT_BLOCKED);
    }

    // A concurrent rename must never redirect the input after checking
    // a different pane for an outstanding approval.
    try sendText(allocator, info, &before.id, p.text, true);
    if (!p.wait) return;

    // Unless the agent was already working, it must visibly react within a
    // short window; otherwise the prompt may not have been taken (a quiet
    // idle→idle would otherwise satisfy the wait immediately).
    const started = app_io.milliTimestamp();
    if (before.state != .running) {
        const pacing = info.pacing();
        const reaction = client.UntilSet.blocked.with(.running);
        var reacted = false;
        while (app_io.milliTimestamp() - started < PROMPT_ACTIVITY_WINDOW_MS) {
            const round_start = app_io.milliTimestamp();
            const remaining = PROMPT_ACTIVITY_WINDOW_MS - (round_start - started);
            const snap = try fetchAgentState(allocator, info, &before.id, .{ .until = reaction, .ms = pacing.holdMs(remaining) });
            defer snap.deinit(allocator);
            if (reaction.contains(snap.state)) {
                reacted = true;
                break;
            }
            app_io.sleep(pacing.pauseMs(AGENT_POLL_MS, app_io.milliTimestamp() - round_start) * std.time.ns_per_ms);
        }
        if (!reacted) {
            try stderrAll("wisptermctl: prompt_stalled (no working or blocked state was observed after submitting; read the agent before retrying)\n");
            std.process.exit(EXIT_PROMPT_STALLED);
        }
    }
    const elapsed: u32 = @intCast(@min(app_io.milliTimestamp() - started, p.timeout_ms));
    var retry = info.retryFollowing();
    const final = try waitAgentState(allocator, info, &retry, &before.id, p.until, p.timeout_ms - elapsed, null);
    try printAgentState(allocator, final);
}

/// Since when a wait has been going on, and for how long it may.
const WaitLimit = struct {
    start: i64,
    /// Null: until it is over.
    timeout_ms: ?u32,

    fn remaining(self: WaitLimit) ?i64 {
        const timeout_ms = self.timeout_ms orelse return null;
        return @as(i64, timeout_ms) - (app_io.milliTimestamp() - self.start);
    }
};

/// One round of a wait, which only looks and so may be asked again. On this
/// machine that is `requestChecked`. When contact with a paired device is lost
/// this pauses and returns null: go round again. Exits (6) when there is no
/// use in that (see ctl/wait_retry.zig).
fn waitRound(
    allocator: std.mem.Allocator,
    info: Link,
    retry: *wait_retry.Retry,
    req: protocol.Request,
    limit: WaitLimit,
) !?protocol.Response {
    std.debug.assert(protocol.cmdAccess(req.cmd) == .read);
    const devices = info.devices orelse return try requestChecked(allocator, info, req);

    const reply = try requestOnce(allocator, info, req);
    defer allocator.free(reply);
    var resp = protocol.parseResponse(allocator, reply) catch {
        try stderrAll("wisptermctl: malformed response from WispTerm\n");
        std.process.exit(1);
    };
    var kept = false;
    defer if (!kept) resp.deinit();
    const status = devices.statusOf(info.remote);

    const failure = (if (resp.ok) null else status.last_failure) orelse {
        const was_lost = retry.lost;
        if (!retry.answered(status.instance)) try exitReplaced();
        if (was_lost) try stderrAll("wisptermctl: connected again\n");
        if (!resp.ok) {
            // A WispTerm that does not name its run, and has lost what was
            // waited on: it was closed or restarted meanwhile.
            if (was_lost and status.instance == null) {
                try stderrPrint(allocator, "wisptermctl: {s}\n", .{resp.error_msg});
                std.process.exit(EXIT_CONTACT_LOST);
            }
            try exitRequestFailed(allocator, &resp);
        }
        kept = true;
        return resp;
    };

    if (status.reached) retry.accepted(status.instance);
    // The link's own words for this one say to run the command again.
    const reason = if (failure == .session_reset) "device had ended the control session" else failure.message();
    const was_lost = retry.lost;
    const pause_ms = retry.failed(failure, limit.remaining()) orelse {
        if (retry.reached) {
            try stderrPrint(allocator, "wisptermctl: lost contact with {s}: {s}. What was waited for may still be running there\n", .{ info.remote, reason });
        } else {
            try stderrPrint(allocator, "wisptermctl: {s}\n", .{reason});
        }
        std.process.exit(EXIT_CONTACT_LOST);
    };
    if (!was_lost) {
        try stderrPrint(allocator, "wisptermctl: {s}; trying to reconnect\n", .{reason});
        if (info.dialer) |dialer| dialer.quiet = true;
    }
    app_io.sleep(@as(u64, pause_ms) * std.time.ns_per_ms);
    return null;
}

fn exitReplaced() !noreturn {
    try stderrAll("wisptermctl: the terminal that was waited on is gone: WispTerm was restarted there while contact was lost\n");
    std.process.exit(EXIT_CONTACT_LOST);
}

/// Send one request and return the parsed response; exits (1) on transport
/// failure, malformed reply, or a server-side error.
fn requestChecked(allocator: std.mem.Allocator, info: Link, req: protocol.Request) !protocol.Response {
    const reply = requestOnce(allocator, info, req) catch |err| {
        try stderrPrint(allocator, "wisptermctl: cannot reach WispTerm on 127.0.0.1:{d} ({s})\n", .{ info.port, @errorName(err) });
        std.process.exit(1);
    };
    defer allocator.free(reply);
    var resp = protocol.parseResponse(allocator, reply) catch {
        try stderrAll("wisptermctl: malformed response from WispTerm\n");
        std.process.exit(1);
    };
    errdefer resp.deinit();
    if (!resp.ok) {
        try exitRequestFailed(allocator, &resp);
    }
    return resp;
}

/// A failed request: print its error and exit 1, or 2 when what failed was
/// the wait for an answer (a paired device that did not reply in time).
fn exitRequestFailed(allocator: std.mem.Allocator, resp: *const protocol.Response) !noreturn {
    try stderrPrint(allocator, "wisptermctl: {s}\n", .{if (resp.error_msg.len != 0) resp.error_msg else "request failed"});
    std.process.exit(if (resp.error_code == .timeout) EXIT_TIMEOUT else 1);
}

/// Send one request and return the owned reply line. To this machine's
/// instance over a fresh loopback connection (read until newline or EOF — the
/// server replies then closes); to a paired device over the connection kept
/// for it, where what goes wrong on the way is an error reply.
fn requestOnce(allocator: std.mem.Allocator, info: Link, req: protocol.Request) ![]u8 {
    const line = try protocol.encodeRequest(allocator, req);
    defer allocator.free(line);
    if (line.len > protocol.max_request_bytes) {
        try stderrAll("wisptermctl: encoded request exceeds 64 KiB, nothing sent\n");
        std.process.exit(2);
    }
    if (info.devices) |devices| return devices.forward(allocator, info.remote, line);

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", info.port);
    var stream = try addr.connect(app_io.io(), .{ .mode = .stream });
    defer stream.close(app_io.io());
    try transport.sendAll(stream.socket.handle, line);

    const is_hook = req.cmd == .session_start or req.cmd == .session_end;
    const limit: usize = if (is_hook) 4096 else 16 * 1024 * 1024;
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (buf.items.len < limit) {
        const n = if (is_hook)
            try @import("platform/socket_io.zig").read(stream.socket.handle, &chunk, 750)
        else
            transport.recv(stream.socket.handle, &chunk) catch break;
        if (n == 0) break;
        try buf.appendSlice(allocator, chunk[0..n]);
        if (std.mem.indexOfScalar(u8, buf.items, '\n') != null) break;
    }
    return buf.toOwnedSlice(allocator);
}

fn runOnce(allocator: std.mem.Allocator, info: Link, req: protocol.Request, kind: ResultKind) !void {
    const reply = requestOnce(allocator, info, req) catch |err| {
        try stderrPrint(allocator, "wisptermctl: cannot reach WispTerm on 127.0.0.1:{d} ({s})\n", .{ info.port, @errorName(err) });
        std.process.exit(1);
    };
    defer allocator.free(reply);

    var resp = protocol.parseResponse(allocator, reply) catch {
        try stderrAll("wisptermctl: malformed response from WispTerm\n");
        std.process.exit(1);
    };
    defer resp.deinit();

    if (!resp.ok) {
        try exitRequestFailed(allocator, &resp);
    }

    switch (kind) {
        .raw => {
            try stdoutAll(resp.result_raw);
            try stdoutAll("\n");
        },
        .text => {
            if (resp.result_text) |txt| try stdoutAll(txt);
        },
        .ok_only => {},
    }
}

fn runWaitFor(allocator: std.mem.Allocator, info: Link, w: anytype) !void {
    const pacing = info.pacing();
    const start = app_io.milliTimestamp();
    var retry = Link.retryFor(w.id);
    while (true) {
        const round_start = app_io.milliTimestamp();
        // A paired device is asked to hold the request until the text is
        // there; what comes back is checked here all the same, so a device
        // that does not hold requests is simply polled.
        var req: protocol.Request = .{ .token = info.token, .cmd = .get_text, .id = w.id };
        const hold_ms = pacing.holdMs(@as(i64, w.timeout_ms) - (round_start - start));
        if (hold_ms != 0) {
            req.wait_ms = hold_ms;
            req.pattern = w.pattern;
            req.regex = w.regex;
            req.lines = w.lines;
        }
        var resp = try waitRound(allocator, info, &retry, req, .{ .start = start, .timeout_ms = w.timeout_ms }) orelse continue;
        defer resp.deinit();
        if (resp.result_text) |txt| {
            const matched = client.waitMatchText(allocator, txt, w.pattern, w.regex, w.lines) catch |err| {
                try stderrPrint(allocator, "wisptermctl: invalid --regex pattern ({s})\n", .{@errorName(err)});
                std.process.exit(1);
            };
            if (matched) return; // matched → exit 0
        }
        if (app_io.milliTimestamp() - start >= @as(i64, @intCast(w.timeout_ms))) {
            try stderrPrint(allocator, "wisptermctl: wait-for timed out after {d}ms\n", .{w.timeout_ms});
            std.process.exit(EXIT_TIMEOUT);
        }
        app_io.sleep(pacing.pauseMs(WAIT_POLL_MS, app_io.milliTimestamp() - round_start) * std.time.ns_per_ms);
    }
}

fn stdoutAll(s: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(app_io.io(), s);
}

fn stdoutPrint(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const msg = try allocator.print(fmt, args);
    defer allocator.free(msg);
    try stdoutAll(msg);
}

fn stderrAll(s: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(app_io.io(), s);
}

fn stderrPrint(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const msg = try allocator.print(fmt, args);
    defer allocator.free(msg);
    try stderrAll(msg);
}

const USAGE =
    \\wisptermctl — control WispTerm terminals from external agents/scripts
    \\
    \\Usage:
    \\  wisptermctl skill setup|status|remove|print
    \\      Install, inspect or remove Claude Code and Codex skills and session
    \\      hooks, or print the bundled SKILL.md. No running WispTerm required.
    \\  wisptermctl panes
    \\      List tabs/panes as JSON (id, title, cwd, cols/rows, cursor, focus, geometry).
    \\  wisptermctl ui-state
    \\      Print overlay UI state as JSON (active overlay, command-palette
    \\      selection/filter/mode, session launcher, settings visibility).
    \\  wisptermctl get-text -t <surface-id> [--recent N]
    \\      Print a surface's terminal text. --recent N prepends N scrollback rows.
    \\  wisptermctl label -t TARGET NAME
    \\      Assign a unique label. All -t targets accept a surface id or label.
    \\  wisptermctl run [--label NAME] [--cwd DIR] [--split right|below] [--persist] -- program args...
    \\      Run a child in a new terminal and print its surfaceId. --persist (also
    \\      for spawn with a command) starts it again, from the beginning, each
    \\      time WispTerm restarts, until you close the pane. It needs
    \\      restore-tabs-on-startup = true.
    \\  wisptermctl wait TARGET [--timeout SECONDS]
    \\      Return the child's exit code. Timeout exits 2 and leaves it running.
    \\      With --remote it reconnects when contact is lost, see below.
    \\  wisptermctl close -t TARGET
    \\      Close one pane and end whatever runs in it, without asking. The last
    \\      pane of a split tab closes the tab. Exits 1, leaving the pane open,
    \\      if it is all that is left in its window.
    \\  wisptermctl events --json
    \\      Stream one JSON object per line until disconnected.
    \\  wisptermctl send-text -t TARGET [--submit] "<text>"
    \\      --submit appends Enter to the same PTY write.
    \\      Send input to a surface. Escapes: \n \r \t \0 \\ \xNN (e.g. "ls\n").
    \\  wisptermctl send-keys -t <surface-id> <key>...
    \\      Press named keys in order, encoded exactly as a keypress in that pane
    \\      would be (Kitty keyboard protocol, application cursor keys). Keys:
    \\      a single character, enter, tab, esc, backspace, space, delete,
    \\      insert, home, end, pageup, pagedown, up/down/left/right, f1-f12,
    \\      named punctuation (minus, plus, backtick, ...), and chords such as
    \\      ctrl+c, alt+x, shift+tab, ctrl+shift+s (C-c / M-x also work).
    \\  wisptermctl wait-for -t <surface-id> "<pattern>" [--regex] [--lines N] [--timeout SECONDS]
    \\      Poll get-text until the output contains <pattern> (default 60s).
    \\      --regex matches the pattern against each line; --lines N searches
    \\      only the last N lines. Exit 0 on match, 2 on timeout.
    \\  wisptermctl spawn [--label NAME] [--cwd DIR] [--kind AGENT] [--split right|down] [--wait-ready]
    \\                    [--persist] [--timeout SECONDS] [-- program args...]
    \\      Open a new tab (or split the focused pane) in the running instance and
    \\      print {"surfaceId":...}. --cwd sets the working directory (default:
    \\      the active tab's cwd). --kind runs that agent's launcher (claude,
    \\      codex, gemini, copilot, cursor, kimi, opencode, pi, qwen, ...) with the
    \\      args after `--`; --wait-ready then blocks until the agent is at its
    \\      prompt (exit 5 if it stopped on a decision first). Examples:
    \\        wisptermctl spawn --cwd "F:\proj" -- claude -r 1b42b2ea
    \\        wisptermctl spawn --kind codex --split right --wait-ready -- -m gpt-5.4
    \\  wisptermctl agent-state -t <surface-id>
    \\      Print the surface's agent and state (idle/running/waiting_approval/
    \\      needs_input/done/none) as JSON.
    \\  wisptermctl wait-agent -t <surface-id> [--until STATE]... [--timeout SECONDS]
    \\      Wait until the agent's state is one of the --until values (default:
    \\      ready = idle, done, waiting_approval, needs_input). STATE also accepts
    \\      ready, blocked, run. Exit 0 and print the state, 2 on timeout.
    \\  wisptermctl prompt -t TARGET "<text>" [--submit] [--wait] [--until STATE]... [--timeout SECONDS]
    \\      Type <text> into the agent and press Enter. Exit 3 (agent_blocked)
    \\      without sending when the agent is waiting for a decision. --wait then
    \\      waits like wait-agent; exit 4 (prompt_stalled) if the agent never
    \\      started working.
    \\
    \\Control another device (it runs WispTerm; this one needs only wisptermctl):
    \\  wisptermctl host enable --relay URL [--relay-key clipboard|stdin|none]
    \\                          [--access read|write]
    \\      On the device to be controlled: let paired devices read its terminals
    \\      (read, the default) or also type into them (write), through the
    \\      WispTerm Remote relay at URL. Edits the WispTerm config; restart
    \\      WispTerm when told to. Run it again with --access to change that.
    \\      --relay-key says where to read the key of a relay that has one
    \\      (its RELAY_KEY). It is a secret, so it is not taken as an argument.
    \\  wisptermctl host disable
    \\      Let nobody in any more. Applies at once and keeps the pairings.
    \\  wisptermctl host status
    \\      Print as JSON whether this device can be controlled, by whom, and what
    \\      is missing if not.
    \\  wisptermctl pair NAME [--access read|write] [--print] [--replace]
    \\      On the device to be controlled: put a pairing code for the device NAME
    \\      on the clipboard. The code is a secret; --print shows it instead.
    \\      host, pair: --config FILE names a config file in an unusual place.
    \\  wisptermctl add [NAME] [--clipboard] [--replace]
    \\      On the controlling device: take the pairing code from the clipboard, or
    \\      from standard input, and call the device it is from NAME.
    \\  wisptermctl unpair NAME [--controller|--device]
    \\      End a pairing: NAME can no longer control this device, or no longer be
    \\      controlled from it.
    \\  wisptermctl remotes
    \\      List the devices that can be controlled from here, as JSON.
    \\
    \\Options:
    \\  --remote <device>
    \\      Run the command on a paired device instead of this instance; <device>
    \\      is a name from `wisptermctl remotes`. Works with every command but
    \\      events, skill and the ones that set devices up; surface ids and labels are that device's
    \\      (`--remote <device> panes`). A wait (wait-for, wait-agent, prompt
    \\      --wait, spawn --wait-ready) is held by the device, which looks every
    \\      100 ms and answers when it is over; `wait` asks once a second. A
    \\      wait that loses contact with the device reconnects and goes on until
    \\      its timeout. It exits 6 if it cannot, or if WispTerm was restarted
    \\      there: what was waited for may still be running. Any other
    \\      command that got no answer in time exits 2: it may or may not have
    \\      run there. Arguments after `--` are quoted for this machine's shell,
    \\      so keep them plain when the other device runs another OS.
    \\      Like every option it is read only before a literal `--`.
    \\  --version
    \\      Print the version of wisptermctl. It is not WispTerm's.
    \\
    \\To control the WispTerm on this machine, set in its config:
    \\  agent-control-enabled = true
    \\Surface ids come from `wisptermctl panes`.
    \\
;
