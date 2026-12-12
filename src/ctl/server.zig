//! In-process localhost TCP control server for wisptermctl. Platform-neutral
//! (no GUI deps): binds 127.0.0.1, accepts one JSON-lines request per
//! connection, authenticates the token, dispatches through a Control, replies,
//! and closes. Reads/writes of surfaces are cross-platform — the Control impl
//! pins surfaces via surface_registry rather than Win32 SendMessage (a no-op on
//! Linux). Lifecycle mirrors weixin/controller.zig: created by App with a live
//! Control, owns its accept thread.
const app_io = @import("../runtime.zig");
const std = @import("std");
const socket_io = @import("../platform/socket_io.zig");
const protocol = @import("protocol.zig");
const control_mod = @import("control.zig");
const key_names = @import("key_names.zig");
const transport = @import("transport.zig");

/// Upper bound on keys per `send-keys` request (stack-allocated specs).
pub const max_send_keys: usize = 64;

const MAX_REQUEST_BYTES = protocol.max_request_bytes;
pub const default_rows: u32 = 1000;

/// Per-recv timeout on an accepted connection. Bounds how long a stalled or
/// misbehaving local client can occupy the (serial) accept loop, and — together
/// with the stop-flag check in the read loop — caps shutdown latency so
/// destroy()/join() can never hang on a half-open connection.
const READ_TIMEOUT_MS: u32 = 3000;

pub const Server = struct {
    allocator: std.mem.Allocator,
    control: control_mod.Control,
    token: []u8, // owned
    listener: std.Io.net.Server,
    port: u16,
    thread: ?std.Thread = null,
    subscriptions: std.Io.Group = .init,
    subscribers: std.atomic.Value(u32) = .init(0),
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Binds 127.0.0.1:`port` (0 = OS-assigned). Dupes `token`. Caller owns.
    pub fn create(allocator: std.mem.Allocator, control: control_mod.Control, token: []const u8, port: u16) !*Server {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
        var listener = try address.listen(app_io.io(), .{ .reuse_address = true });
        errdefer listener.deinit(app_io.io());
        const owned_token = try allocator.dupe(u8, token);
        errdefer allocator.free(owned_token);
        const self = try allocator.create(Server);
        self.* = .{
            .allocator = allocator,
            .control = control,
            .token = owned_token,
            .listener = listener,
            .port = listener.socket.address.getPort(),
        };
        return self;
    }

    pub fn start(self: *Server) !void {
        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    /// Signals the accept loop to exit and joins it. Idempotent.
    pub fn stop(self: *Server) void {
        if (self.thread == null) return;
        self.stop_flag.store(true, .release);
        // Unblock the blocking accept() with a throwaway self-connection.
        if (std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port)) |addr| {
            if (addr.connect(app_io.io(), .{ .mode = .stream })) |s| s.close(app_io.io()) else |_| {}
        } else |_| {}
        self.thread.?.join();
        self.subscriptions.cancel(app_io.io());
        self.thread = null;
    }

    pub fn destroy(self: *Server) void {
        self.stop();
        self.listener.deinit(app_io.io());
        self.allocator.free(self.token);
        self.allocator.destroy(self);
    }

    fn acceptLoop(self: *Server) void {
        while (!self.stop_flag.load(.acquire)) {
            const conn = self.listener.accept(app_io.io()) catch {
                // A persistent accept error (e.g. EMFILE/ENFILE) must not spin
                // the loop at 100% CPU; back off briefly and re-check stop.
                if (self.stop_flag.load(.acquire)) return;
                app_io.sleep(10 * std.time.ns_per_ms);
                continue;
            };
            if (self.stop_flag.load(.acquire)) {
                conn.close(app_io.io());
                return;
            }
            const transferred = self.handleConnection(conn) catch false;
            if (!transferred) conn.close(app_io.io());
        }
    }

    /// True only when an authenticated subscription took ownership.
    fn handleConnection(self: *Server, stream: std.Io.net.Stream) !bool {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.allocator);
        var chunk: [4096]u8 = undefined;
        while (buf.items.len < MAX_REQUEST_BYTES) {
            if (self.stop_flag.load(.acquire)) return false;
            const n = socket_io.read(stream.socket.handle, &chunk, READ_TIMEOUT_MS) catch return false;
            if (n == 0) break;
            try buf.appendSlice(self.allocator, chunk[0..n]);
            if (std.mem.indexOfScalar(u8, buf.items, '\n') != null) break;
        }
        const nl = std.mem.indexOfScalar(u8, buf.items, '\n') orelse buf.items.len;
        if (nl >= MAX_REQUEST_BYTES) {
            const err = try protocol.encodeError(self.allocator, "request too large");
            defer self.allocator.free(err);
            transport.sendAll(stream.socket.handle, err) catch {};
            return false;
        }
        const reply = (try self.dispatchWithStream(buf.items[0..nl], stream)) orelse return true;
        defer self.allocator.free(reply);
        transport.sendAll(stream.socket.handle, reply) catch {};
        return false;
    }

    /// Parse + authenticate + act. Returns an owned, newline-terminated reply.
    fn dispatch(self: *Server, line: []const u8) ![]u8 {
        return (try self.dispatchWithStream(line, null)).?;
    }

    fn streamEvents(self: *Server, stream: std.Io.net.Stream, start_seq: u64) std.Io.Cancelable!void {
        defer _ = self.subscribers.fetchSub(1, .release);
        defer stream.close(app_io.io());
        const handle = stream.socket.handle;
        var cursor = start_seq;
        var buf: [80]u8 = undefined;
        const ready = std.mem.print(&buf, "{{\"type\":\"ready\",\"seq\":{d}}}\n", .{cursor}) catch unreachable;
        socket_io.writeAll(handle, ready) catch return;
        while (!self.stop_flag.load(.acquire)) {
            const event = (try self.control.activity.?.next(&cursor)) orelse {
                // Empty keepalive detects abandoned streams during idle periods.
                socket_io.writeAll(handle, "\n") catch return;
                continue;
            };
            const json = event.json(self.allocator) catch return;
            defer self.allocator.free(json);
            socket_io.writeAll(handle, json) catch return;
            socket_io.writeAll(handle, "\n") catch return;
        }
    }

    fn dispatchWithStream(self: *Server, line: []const u8, conn: ?std.Io.net.Stream) !?[]u8 {
        var parsed = protocol.parseRequest(self.allocator, line) catch
            return try protocol.encodeError(self.allocator, "invalid request");
        defer parsed.deinit();
        var req = parsed.value;

        if (!tokenEqual(self.token, req.token))
            return try protocol.encodeError(self.allocator, "unauthorized");

        var resolved_id: @import("activity.zig").Id = undefined;
        if (req.id.len != 0 and req.cmd != .job_status and req.cmd != .session_start and req.cmd != .session_end) {
            if (self.control.activity) |activity| {
                if (activity.lookup(req.id, false)) |job| {
                    resolved_id = job.id;
                    req.id = &resolved_id;
                }
            }
        }

        switch (req.cmd) {
            .session_start, .session_end => {
                const activity = self.control.activity orelse return try protocol.encodeError(self.allocator, "sessions unavailable");
                const session = protocol.Session.parse(req.kind, req.session_id) orelse return try protocol.encodeError(self.allocator, "invalid session");
                if (!protocol.validHexId(req.id, 16) or !protocol.validHexId(req.launch_id, 32) or
                    !activity.updateSession(req.id, req.launch_id, session, req.cmd == .session_start, req.cwd))
                    return try protocol.encodeError(self.allocator, "unknown pane launch");
                return try protocol.encodeOk(self.allocator);
            },
            .events => {
                const activity = self.control.activity orelse return try protocol.encodeError(self.allocator, "events unavailable");
                const stream = conn orelse return try protocol.encodeError(self.allocator, "missing event connection");
                if (self.subscribers.fetchAdd(1, .acq_rel) >= 16) {
                    _ = self.subscribers.fetchSub(1, .release);
                    return try protocol.encodeError(self.allocator, "too many event subscribers");
                }
                self.subscriptions.concurrent(app_io.io(), streamEvents, .{ self, stream, activity.cursor() }) catch {
                    _ = self.subscribers.fetchSub(1, .release);
                    return try protocol.encodeError(self.allocator, "event subscription unavailable");
                };
                return null;
            },
            .job_status => {
                const activity = self.control.activity orelse return try protocol.encodeError(self.allocator, "jobs unavailable");
                const job = activity.lookup(req.id, true) orelse return try protocol.encodeError(self.allocator, "job not found");
                const json = try job.json(self.allocator);
                defer self.allocator.free(json);
                return try protocol.encodeOkRawJson(self.allocator, json);
            },
            .label => {
                const activity = self.control.activity orelse return try protocol.encodeError(self.allocator, "labels unavailable");
                if (req.label.len == 0) return try protocol.encodeError(self.allocator, "missing label");
                activity.rename(req.id, req.label) catch |err| return try protocol.encodeError(self.allocator, switch (err) {
                    error.NotFound => "surface not found",
                    error.DuplicateLabel => "label already in use",
                });
                return try protocol.encodeOk(self.allocator);
            },
            .panes => {
                const json = (try self.control.listPanes(self.allocator)) orelse
                    return try protocol.encodeError(self.allocator, "panes not available");
                defer self.allocator.free(json);
                return try protocol.encodeOkRawJson(self.allocator, json);
            },
            .ui_state => {
                const json = (try self.control.uiState(self.allocator)) orelse
                    return try protocol.encodeError(self.allocator, "ui-state not available");
                defer self.allocator.free(json);
                return try protocol.encodeOkRawJson(self.allocator, json);
            },
            .get_text => {
                if (req.id.len == 0) return try protocol.encodeError(self.allocator, "missing id");
                const text = (try self.control.getText(self.allocator, req.id, req.recent)) orelse
                    return try protocol.encodeError(self.allocator, "surface not found");
                defer self.allocator.free(text);
                return try protocol.encodeOkText(self.allocator, text);
            },
            .send_text => {
                if (req.id.len == 0) return try protocol.encodeError(self.allocator, "missing id");
                if (!self.control.sendText(req.id, req.data))
                    return try protocol.encodeError(self.allocator, "surface not found");
                return try protocol.encodeOk(self.allocator);
            },
            .send_keys => {
                if (req.id.len == 0) return try protocol.encodeError(self.allocator, "missing id");
                if (req.keys.len == 0) return try protocol.encodeError(self.allocator, "missing keys");
                if (req.keys.len > max_send_keys) return try protocol.encodeError(self.allocator, "too many keys");
                var specs: [max_send_keys]key_names.Spec = undefined;
                for (req.keys, 0..) |name, i| {
                    specs[i] = key_names.parse(name) orelse {
                        const msg = try self.allocator.print("unknown key: {s}", .{name});
                        defer self.allocator.free(msg);
                        return try protocol.encodeError(self.allocator, msg);
                    };
                }
                return switch (self.control.sendKeys(req.id, specs[0..req.keys.len])) {
                    .ok => try protocol.encodeOk(self.allocator),
                    .surface_not_found => try protocol.encodeError(self.allocator, "surface not found"),
                    .unencodable_key => try protocol.encodeError(self.allocator, "key has no encoding in this terminal mode"),
                };
            },
            .spawn, .run => {
                if (req.cmd == .run and req.data.len == 0)
                    return try protocol.encodeError(self.allocator, "missing command");
                if (req.label.len != 0) {
                    const activity = self.control.activity orelse return try protocol.encodeError(self.allocator, "labels unavailable");
                    if (!activity.reserve(req.label)) return try protocol.encodeError(self.allocator, "label already in use");
                }
                // Queued for the UI thread (tab creation is not thread-safe here);
                // the ticket is polled with spawn-result for the new surface id.
                const ticket = self.control.spawn(req.cwd, req.data, .{ .kind = req.kind, .split = req.split, .label = req.label }) orelse {
                    if (self.control.activity) |activity| activity.finishSpawn(req.label, null);
                    return try protocol.encodeError(self.allocator, "spawn queue full or unavailable");
                };
                var raw: [48]u8 = undefined;
                const json = std.mem.print(&raw, "{{\"ticket\":{d}}}", .{ticket}) catch unreachable;
                return try protocol.encodeOkRawJson(self.allocator, json);
            },
            .agent_state => {
                if (req.id.len == 0) return try protocol.encodeError(self.allocator, "missing id");
                const json = (try self.control.agentState(self.allocator, req.id)) orelse
                    return try protocol.encodeError(self.allocator, "surface not found");
                defer self.allocator.free(json);
                return try protocol.encodeOkRawJson(self.allocator, json);
            },
            .spawn_result => {
                const ticket = req.ticket orelse return try protocol.encodeError(self.allocator, "missing ticket");
                const json = (try self.control.spawnResult(self.allocator, ticket)) orelse
                    return try protocol.encodeError(self.allocator, "unknown ticket");
                defer self.allocator.free(json);
                return try protocol.encodeOkRawJson(self.allocator, json);
            },
        }
    }
};

/// Constant-time token comparison. Empty tokens never match.
fn tokenEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len or a.len == 0) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

// ---- tests (pure dispatch; no sockets) ----
const t = std.testing;

const FakeControl = struct {
    sent: std.ArrayListUnmanaged(u8) = .empty,
    ui_published: bool = true,
    spawned_cwd: std.ArrayListUnmanaged(u8) = .empty,
    spawned_cmd: std.ArrayListUnmanaged(u8) = .empty,
    spawn_ok: bool = true,
    spawned_kind: std.ArrayListUnmanaged(u8) = .empty,
    spawned_split: protocol.SpawnSplit = .none,
    fn list_panes(ctx: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
        _ = ctx;
        return try a.dupe(u8, "{\"tabs\":[]}");
    }
    fn ui_state(ctx: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
        const self: *FakeControl = @ptrCast(@alignCast(ctx));
        if (!self.ui_published) return null;
        return try a.dupe(u8, "{\"activeOverlay\":\"command_palette\"}");
    }
    fn get_text(ctx: *anyopaque, a: std.mem.Allocator, id: []const u8, _: ?u32) anyerror!?[]u8 {
        _ = ctx;
        if (std.mem.eql(u8, id, "s1")) return try a.dupe(u8, "screen");
        return null;
    }
    fn send_text(ctx: *anyopaque, id: []const u8, data: []const u8) bool {
        const self: *FakeControl = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, id, "s1")) return false;
        self.sent.appendSlice(t.allocator, data) catch return false;
        return true;
    }
    /// Records keys as "<name>|" (with mods as c/a/s prefixes) so dispatch
    /// tests can see what reached the control boundary.
    fn send_keys(ctx: *anyopaque, id: []const u8, keys: []const key_names.Spec) control_mod.SendKeysResult {
        const self: *FakeControl = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, id, "s1")) return .surface_not_found;
        for (keys) |k| {
            if (k.key == .f12) return .unencodable_key;
            if (k.ctrl) self.sent.append(t.allocator, 'c') catch return .surface_not_found;
            if (k.alt) self.sent.append(t.allocator, 'a') catch return .surface_not_found;
            if (k.shift) self.sent.append(t.allocator, 's') catch return .surface_not_found;
            self.sent.appendSlice(t.allocator, @tagName(k.key)) catch return .surface_not_found;
            self.sent.append(t.allocator, '|') catch return .surface_not_found;
        }
        return .ok;
    }
    fn spawn(ctx: *anyopaque, cwd: []const u8, command: []const u8, opts: control_mod.SpawnOptions) ?u32 {
        const self: *FakeControl = @ptrCast(@alignCast(ctx));
        if (!self.spawn_ok) return null;
        self.spawned_cwd.appendSlice(t.allocator, cwd) catch return null;
        self.spawned_cmd.appendSlice(t.allocator, command) catch return null;
        self.spawned_kind.appendSlice(t.allocator, opts.kind) catch return null;
        self.spawned_split = opts.split;
        return 42;
    }
    fn agent_state(ctx: *anyopaque, a: std.mem.Allocator, id: []const u8) anyerror!?[]u8 {
        _ = ctx;
        if (std.mem.eql(u8, id, "s1")) return try a.dupe(u8, "{\"agentApp\":\"codex\",\"agentState\":\"running\"}");
        return null;
    }
    fn spawn_result(ctx: *anyopaque, a: std.mem.Allocator, ticket: u32) anyerror!?[]u8 {
        _ = ctx;
        if (ticket == 42) return try a.dupe(u8, "{\"surfaceId\":\"term000000000009\"}");
        return null;
    }
    fn iface(self: *FakeControl) control_mod.Control {
        return .{ .ctx = self, .vtable = &.{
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

fn fakeServer(fc: *FakeControl) Server {
    return .{ .allocator = t.allocator, .control = fc.iface(), .token = @constCast("secret"), .listener = undefined, .port = 0 };
}

test "tokenEqual is constant-time-ish and rejects empty/mismatched" {
    try t.expect(tokenEqual("abc", "abc"));
    try t.expect(!tokenEqual("abc", "abd"));
    try t.expect(!tokenEqual("abc", "ab"));
    try t.expect(!tokenEqual("", ""));
}

test "dispatch rejects bad token" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var srv = fakeServer(&fc);
    const line = try protocol.encodeRequest(t.allocator, .{ .token = "wrong", .cmd = .panes });
    defer t.allocator.free(line);
    const reply = try srv.dispatch(line);
    defer t.allocator.free(reply);
    try t.expect(std.mem.indexOf(u8, reply, "unauthorized") != null);
}

test "dispatch panes / get-text / send-text happy + missing paths" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var srv = fakeServer(&fc);

    const p = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .panes });
    defer t.allocator.free(p);
    const pr = try srv.dispatch(p);
    defer t.allocator.free(pr);
    try t.expect(std.mem.indexOf(u8, pr, "\"ok\":true") != null);
    try t.expect(std.mem.indexOf(u8, pr, "tabs") != null);

    const g = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .get_text, .id = "s1" });
    defer t.allocator.free(g);
    const gr = try srv.dispatch(g);
    defer t.allocator.free(gr);
    try t.expect(std.mem.indexOf(u8, gr, "screen") != null);

    const gmiss = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .get_text, .id = "ghost" });
    defer t.allocator.free(gmiss);
    const gmr = try srv.dispatch(gmiss);
    defer t.allocator.free(gmr);
    try t.expect(std.mem.indexOf(u8, gmr, "surface not found") != null);

    const s = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .send_text, .id = "s1", .data = "echo hi\n" });
    defer t.allocator.free(s);
    const sr = try srv.dispatch(s);
    defer t.allocator.free(sr);
    try t.expect(std.mem.indexOf(u8, sr, "\"ok\":true") != null);
    try t.expectEqualStrings("echo hi\n", fc.sent.items);
}

test "dispatch send-keys parses names, forwards specs in order, and reports each failure" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var srv = fakeServer(&fc);

    const ok = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .send_keys, .id = "s1", .keys = &.{ "esc", "ctrl+c", "shift+tab", "a" } });
    defer t.allocator.free(ok);
    const okr = try srv.dispatch(ok);
    defer t.allocator.free(okr);
    try t.expect(std.mem.indexOf(u8, okr, "\"ok\":true") != null);
    try t.expectEqualStrings("escape|cchar|stab|char|", fc.sent.items);

    const bad = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .send_keys, .id = "s1", .keys = &.{ "esc", "hyper+q" } });
    defer t.allocator.free(bad);
    const badr = try srv.dispatch(bad);
    defer t.allocator.free(badr);
    try t.expect(std.mem.indexOf(u8, badr, "unknown key: hyper+q") != null);
    try t.expectEqualStrings("escape|cchar|stab|char|", fc.sent.items); // nothing more was sent

    const gone = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .send_keys, .id = "ghost", .keys = &.{"esc"} });
    defer t.allocator.free(gone);
    const goner = try srv.dispatch(gone);
    defer t.allocator.free(goner);
    try t.expect(std.mem.indexOf(u8, goner, "surface not found") != null);

    const unenc = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .send_keys, .id = "s1", .keys = &.{"f12"} });
    defer t.allocator.free(unenc);
    const unencr = try srv.dispatch(unenc);
    defer t.allocator.free(unencr);
    try t.expect(std.mem.indexOf(u8, unencr, "no encoding") != null);

    const none = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .send_keys, .id = "s1" });
    defer t.allocator.free(none);
    const noner = try srv.dispatch(none);
    defer t.allocator.free(noner);
    try t.expect(std.mem.indexOf(u8, noner, "missing keys") != null);

    const noid = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .send_keys, .keys = &.{"esc"} });
    defer t.allocator.free(noid);
    const noidr = try srv.dispatch(noid);
    defer t.allocator.free(noidr);
    try t.expect(std.mem.indexOf(u8, noidr, "missing id") != null);
}

test "dispatch spawn forwards cwd+command+kind+split, returns a ticket, and reports queue-full" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    defer fc.spawned_cwd.deinit(t.allocator);
    defer fc.spawned_cmd.deinit(t.allocator);
    defer fc.spawned_kind.deinit(t.allocator);
    var srv = fakeServer(&fc);

    const s = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .spawn, .data = "claude -r abc", .cwd = "/work", .kind = "claude", .split = .down });
    defer t.allocator.free(s);
    const sr = try srv.dispatch(s);
    defer t.allocator.free(sr);
    try t.expect(std.mem.indexOf(u8, sr, "\"ok\":true") != null);
    try t.expect(std.mem.indexOf(u8, sr, "\"ticket\":42") != null);
    try t.expectEqualStrings("/work", fc.spawned_cwd.items);
    try t.expectEqualStrings("claude -r abc", fc.spawned_cmd.items);
    try t.expectEqualStrings("claude", fc.spawned_kind.items);
    try t.expectEqual(protocol.SpawnSplit.down, fc.spawned_split);

    fc.spawn_ok = false;
    const sr2 = try srv.dispatch(s);
    defer t.allocator.free(sr2);
    try t.expect(std.mem.indexOf(u8, sr2, "spawn queue full") != null);
}

test "dispatch spawn-result resolves a ticket and rejects unknown/missing ones" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var srv = fakeServer(&fc);

    const ok = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .spawn_result, .ticket = 42 });
    defer t.allocator.free(ok);
    const okr = try srv.dispatch(ok);
    defer t.allocator.free(okr);
    try t.expect(std.mem.indexOf(u8, okr, "term000000000009") != null);

    const unknown = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .spawn_result, .ticket = 1 });
    defer t.allocator.free(unknown);
    const ur = try srv.dispatch(unknown);
    defer t.allocator.free(ur);
    try t.expect(std.mem.indexOf(u8, ur, "unknown ticket") != null);

    const missing = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .spawn_result });
    defer t.allocator.free(missing);
    const mr = try srv.dispatch(missing);
    defer t.allocator.free(mr);
    try t.expect(std.mem.indexOf(u8, mr, "missing ticket") != null);
}

test "dispatch agent-state returns the surface's published state" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var srv = fakeServer(&fc);

    const a = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .agent_state, .id = "s1" });
    defer t.allocator.free(a);
    const ar = try srv.dispatch(a);
    defer t.allocator.free(ar);
    try t.expect(std.mem.indexOf(u8, ar, "\"agentState\":\"running\"") != null);

    const gone = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .agent_state, .id = "ghost" });
    defer t.allocator.free(gone);
    const gr = try srv.dispatch(gone);
    defer t.allocator.free(gr);
    try t.expect(std.mem.indexOf(u8, gr, "surface not found") != null);

    const noid = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .agent_state });
    defer t.allocator.free(noid);
    const nr = try srv.dispatch(noid);
    defer t.allocator.free(nr);
    try t.expect(std.mem.indexOf(u8, nr, "missing id") != null);
}

test "dispatch ui-state returns the published overlay JSON" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var srv = fakeServer(&fc);
    const u = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .ui_state });
    defer t.allocator.free(u);
    const ur = try srv.dispatch(u);
    defer t.allocator.free(ur);
    try t.expect(std.mem.indexOf(u8, ur, "\"ok\":true") != null);
    try t.expect(std.mem.indexOf(u8, ur, "activeOverlay") != null);
}

test "dispatch ui-state reports unavailable when nothing is published" {
    var fc = FakeControl{ .ui_published = false };
    defer fc.sent.deinit(t.allocator);
    var srv = fakeServer(&fc);
    const u = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .ui_state });
    defer t.allocator.free(u);
    const ur = try srv.dispatch(u);
    defer t.allocator.free(ur);
    try t.expect(std.mem.indexOf(u8, ur, "ui-state not available") != null);
}

test "dispatch surfaces a malformed line as an error reply" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var srv = fakeServer(&fc);
    const reply = try srv.dispatch("not json at all");
    defer t.allocator.free(reply);
    try t.expect(std.mem.indexOf(u8, reply, "invalid request") != null);
}
