//! In-process localhost TCP control server for wisptermctl. Platform-neutral
//! (no GUI deps): binds 127.0.0.1, accepts one JSON-lines request per
//! connection, authenticates the token, dispatches through a Control, replies,
//! and closes. Reads/writes of surfaces are cross-platform — the Control impl
//! pins surfaces via surface_registry rather than Win32 SendMessage (a no-op on
//! Linux). Lifecycle mirrors weixin/controller.zig: created by App with a live
//! Control, owns its accept thread.
//!
//! A request that names a paired device (`remote`) is not run here: it goes to
//! the Forwarder, on a worker thread of its own. It crosses the relay twice
//! and can wait many seconds for the other device, and the accept loop —
//! which serves local requests one at a time — must not wait with it.
const app_io = @import("../runtime.zig");
const std = @import("std");
const socket_io = @import("../platform/socket_io.zig");
const protocol = @import("protocol.zig");
const control_mod = @import("control.zig");
const dispatch_mod = @import("dispatch.zig");
const forwarder_mod = @import("forwarder.zig");
const key_names = @import("key_names.zig");
const transport = @import("transport.zig");

const MAX_REQUEST_BYTES = protocol.max_request_bytes;
pub const default_rows: u32 = 1000;

/// Per-recv timeout on an accepted connection. Bounds how long a stalled or
/// misbehaving local client can occupy the (serial) accept loop, and — together
/// with the stop-flag check in the read loop — caps shutdown latency so
/// destroy()/join() can never hang on a half-open connection.
const READ_TIMEOUT_MS: u32 = 3000;

/// Requests for paired devices in flight at once. One more is told `busy`.
/// Each is a thread that mostly waits: a wait held by a device takes one for
/// as long as it lasts, so this is also how many waits can run side by side
/// with room left for other commands.
pub const max_remote_requests: u32 = 32;

const remote_unavailable = "remote device control is not available";
const remote_busy = "busy: too many requests for remote devices in flight";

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
    /// Runs requests that name a paired device. Set before `start`; without
    /// one such a request is refused.
    forwarder: ?forwarder_mod.Forwarder = null,
    /// Worker threads serving a remote request right now.
    workers_mutex: app_io.Mutex = .{},
    workers_done: app_io.Condition = .{},
    workers: u32 = 0,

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

    /// Signals the accept loop to exit, joins it, and waits for the remote
    /// requests still in flight. Idempotent. The owner of the Forwarder cuts
    /// those short first (remote_link's `beginShutdown`), or this waits for
    /// their own timeouts.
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

        self.workers_mutex.lock();
        defer self.workers_mutex.unlock();
        while (self.workers != 0) self.workers_done.wait(&self.workers_mutex);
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

    /// True only when an authenticated subscription, or the worker serving a
    /// request for a paired device, took ownership.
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
        const req = parsed.value;

        if (!tokenEqual(self.token, req.token))
            return try protocol.encodeError(self.allocator, "unauthorized");

        if (req.remote.len != 0 or req.cmd == .remotes) {
            if (conn) |stream| if (self.forwardsToDevice(req)) {
                // No worker to be had (all taken, or none could be started).
                if (self.startWorker(stream, req) catch false) return null;
                return try protocol.encodeError(self.allocator, remote_busy);
            };
            return try self.answerForDevices(req);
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
            else => return try dispatch_mod.execute(self.allocator, self.control, req),
        }
    }

    /// Whether an authenticated request goes out to a paired device (and so
    /// to a worker thread) rather than being answered here.
    fn forwardsToDevice(self: *const Server, req: protocol.Request) bool {
        return req.remote.len != 0 and !protocol.localOnly(req.cmd) and self.forwarder != null;
    }

    /// Answer, on the calling thread, a request that names a paired device or
    /// asks for the list of them.
    fn answerForDevices(self: *Server, req: protocol.Request) ![]u8 {
        // The list is this instance's own; a paired device is not asked for
        // its.
        if (req.cmd == .remotes and req.remote.len != 0)
            return protocol.encodeError(self.allocator, "remotes lists the devices of this instance and takes no remote device");
        // A request that names another device must never run on this one: that
        // would send the caller's input to the wrong terminals.
        if (req.cmd != .remotes and protocol.localOnly(req.cmd))
            return protocol.encodeError(self.allocator, dispatch_mod.local_only);
        const forwarder = self.forwarder orelse
            return protocol.encodeError(self.allocator, remote_unavailable);

        if (req.cmd == .remotes) {
            const json = (try forwarder.list(self.allocator)) orelse
                return protocol.encodeError(self.allocator, "cannot read the device pairing file");
            defer self.allocator.free(json);
            return protocol.encodeOkRawJson(self.allocator, json);
        }
        const line = try forwardedLine(self.allocator, req);
        defer self.allocator.free(line);
        return forwarder.forward(self.allocator, req.remote, line);
    }

    const Job = struct {
        server: *Server,
        stream: std.Io.net.Stream,
        remote: []u8,
        line: []u8,

        fn deinit(self: *Job) void {
            const allocator = self.server.allocator;
            allocator.free(self.remote);
            allocator.free(self.line);
            allocator.destroy(self);
        }
    };

    /// Give `stream` and its request to a worker thread. False when the
    /// workers are all taken; the connection is then still the caller's.
    fn startWorker(self: *Server, stream: std.Io.net.Stream, req: protocol.Request) !bool {
        {
            self.workers_mutex.lock();
            defer self.workers_mutex.unlock();
            if (self.workers >= max_remote_requests) return false;
            self.workers += 1;
        }
        errdefer self.workerDone();

        const remote = try self.allocator.dupe(u8, req.remote);
        errdefer self.allocator.free(remote);
        const line = try forwardedLine(self.allocator, req);
        errdefer self.allocator.free(line);
        const job = try self.allocator.create(Job);
        errdefer self.allocator.destroy(job);
        job.* = .{ .server = self, .stream = stream, .remote = remote, .line = line };

        const thread = try std.Thread.spawn(.{}, workerMain, .{job});
        thread.detach();
        return true;
    }

    fn workerMain(job: *Job) void {
        const self = job.server;
        defer {
            job.stream.close(app_io.io());
            job.deinit();
            // Last: once the count is back at zero the server may be freed.
            self.workerDone();
        }
        const forwarder = self.forwarder orelse return;
        const reply = forwarder.forward(self.allocator, job.remote, job.line) catch return;
        defer self.allocator.free(reply);
        transport.sendAll(job.stream.socket.handle, reply) catch {};
    }

    fn workerDone(self: *Server) void {
        self.workers_mutex.lock();
        defer self.workers_mutex.unlock();
        self.workers -= 1;
        if (self.workers == 0) self.workers_done.broadcast();
    }
};

/// The request as the paired device gets it: without this server's token,
/// and without the device's own name, which it would take for a request to
/// pass on.
fn forwardedLine(allocator: std.mem.Allocator, req: protocol.Request) ![]u8 {
    var forwarded = req;
    forwarded.token = "";
    forwarded.remote = "";
    return protocol.encodeRequest(allocator, forwarded);
}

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

test "without a forwarder, a request addressed to another device is refused instead of run here" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var srv = fakeServer(&fc);

    const s = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .send_text, .id = "s1", .data = "rm -rf build\n", .remote = "ws-a" });
    defer t.allocator.free(s);
    const sr = try srv.dispatch(s);
    defer t.allocator.free(sr);
    try t.expect(std.mem.indexOf(u8, sr, "\"ok\":false") != null);
    try t.expect(std.mem.indexOf(u8, sr, "remote device control is not available") != null);
    try t.expectEqual(@as(usize, 0), fc.sent.items.len);

    // The token is still checked first: an unauthenticated caller learns nothing.
    const bad = try protocol.encodeRequest(t.allocator, .{ .token = "wrong", .cmd = .panes, .remote = "ws-a" });
    defer t.allocator.free(bad);
    const br = try srv.dispatch(bad);
    defer t.allocator.free(br);
    try t.expect(std.mem.indexOf(u8, br, "unauthorized") != null);

    const list = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .remotes });
    defer t.allocator.free(list);
    const lr = try srv.dispatch(list);
    defer t.allocator.free(lr);
    try t.expect(std.mem.indexOf(u8, lr, "remote device control is not available") != null);
}

/// Records what the server hands over for a paired device.
const FakeForwarder = struct {
    calls: usize = 0,
    remote: std.ArrayListUnmanaged(u8) = .empty,
    line: std.ArrayListUnmanaged(u8) = .empty,
    list_unreadable: bool = false,

    fn deinit(self: *FakeForwarder) void {
        self.remote.deinit(t.allocator);
        self.line.deinit(t.allocator);
    }

    fn forward(ctx: *anyopaque, a: std.mem.Allocator, remote: []const u8, line: []const u8) error{OutOfMemory}![]u8 {
        const self: *FakeForwarder = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.remote.clearRetainingCapacity();
        try self.remote.appendSlice(t.allocator, remote);
        self.line.clearRetainingCapacity();
        try self.line.appendSlice(t.allocator, line);
        return a.dupe(u8, "{\"ok\":true,\"result\":\"from the device\"}\n");
    }

    fn list(ctx: *anyopaque, a: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        const self: *FakeForwarder = @ptrCast(@alignCast(ctx));
        if (self.list_unreadable) return null;
        return try a.dupe(u8, "{\"remotes\":[{\"name\":\"ws-a\"}]}");
    }

    fn iface(self: *FakeForwarder) forwarder_mod.Forwarder {
        return .{ .ctx = self, .vtable = &.{ .forward = forward, .list = list } };
    }
};

test "a request that names a device goes to the forwarder, without the token and the name, and never runs here" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var ff = FakeForwarder{};
    defer ff.deinit();
    var srv = fakeServer(&fc);
    srv.forwarder = ff.iface();

    const s = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .send_text, .id = "s1", .data = "make\n", .remote = "ws-a" });
    defer t.allocator.free(s);
    try t.expect(srv.forwardsToDevice(.{ .cmd = .send_text, .remote = "ws-a" }));
    const sr = try srv.dispatch(s);
    defer t.allocator.free(sr);
    try t.expectEqualStrings("{\"ok\":true,\"result\":\"from the device\"}\n", sr);
    try t.expectEqual(@as(usize, 1), ff.calls);
    try t.expectEqualStrings("ws-a", ff.remote.items);
    // Nothing reached this instance's own terminals.
    try t.expectEqual(@as(usize, 0), fc.sent.items.len);

    // What the device gets is the same request, minus what was meant for us.
    try t.expect(std.mem.indexOf(u8, ff.line.items, "secret") == null);
    var forwarded = try protocol.parseRequest(t.allocator, ff.line.items);
    defer forwarded.deinit();
    try t.expectEqual(protocol.Cmd.send_text, forwarded.value.cmd);
    try t.expectEqualStrings("s1", forwarded.value.id);
    try t.expectEqualStrings("make\n", forwarded.value.data);
    try t.expectEqualStrings("", forwarded.value.token);
    try t.expectEqualStrings("", forwarded.value.remote);
}

test "a wrong token is refused before anything is forwarded" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var ff = FakeForwarder{};
    defer ff.deinit();
    var srv = fakeServer(&fc);
    srv.forwarder = ff.iface();

    for ([_]protocol.Request{
        .{ .token = "wrong", .cmd = .send_text, .id = "s1", .data = "x", .remote = "ws-a" },
        .{ .token = "", .cmd = .panes, .remote = "ws-a" },
        .{ .token = "wrong", .cmd = .remotes },
    }) |req| {
        const line = try protocol.encodeRequest(t.allocator, req);
        defer t.allocator.free(line);
        const reply = try srv.dispatch(line);
        defer t.allocator.free(reply);
        try t.expectEqualStrings("{\"ok\":false,\"error\":\"unauthorized\"}\n", reply);
    }
    try t.expectEqual(@as(usize, 0), ff.calls);
}

test "a request without a device still runs here when a forwarder is set" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var ff = FakeForwarder{};
    defer ff.deinit();
    var srv = fakeServer(&fc);
    srv.forwarder = ff.iface();

    const s = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .send_text, .id = "s1", .data = "local\n" });
    defer t.allocator.free(s);
    try t.expect(!srv.forwardsToDevice(.{ .cmd = .send_text }));
    const sr = try srv.dispatch(s);
    defer t.allocator.free(sr);
    try t.expectEqualStrings("{\"ok\":true}\n", sr);
    try t.expectEqualStrings("local\n", fc.sent.items);
    try t.expectEqual(@as(usize, 0), ff.calls);
}

test "remotes is answered from the forwarder's list and is never sent to a device" {
    var fc = FakeControl{};
    defer fc.sent.deinit(t.allocator);
    var ff = FakeForwarder{};
    defer ff.deinit();
    var srv = fakeServer(&fc);
    srv.forwarder = ff.iface();

    const list = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .remotes });
    defer t.allocator.free(list);
    const lr = try srv.dispatch(list);
    defer t.allocator.free(lr);
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"remotes\":[{\"name\":\"ws-a\"}]}}\n", lr);

    const sent = try protocol.encodeRequest(t.allocator, .{ .token = "secret", .cmd = .remotes, .remote = "ws-a" });
    defer t.allocator.free(sent);
    try t.expect(!srv.forwardsToDevice(.{ .cmd = .remotes, .remote = "ws-a" }));
    const sr = try srv.dispatch(sent);
    defer t.allocator.free(sr);
    try t.expect(std.mem.indexOf(u8, sr, "\"ok\":false") != null);
    try t.expect(std.mem.indexOf(u8, sr, "takes no remote device") != null);
    try t.expectEqual(@as(usize, 0), ff.calls);

    ff.list_unreadable = true;
    const ur = try srv.dispatch(list);
    defer t.allocator.free(ur);
    try t.expectEqualStrings("{\"ok\":false,\"error\":\"cannot read the device pairing file\"}\n", ur);
}
