//! Real-loopback round-trip tests for the agent-control server + transport.
//!
//! These exercise the actual TCP path (Server accept thread ↔ client socket via
//! ctl/transport.zig), not just the pure dispatch layer. They live in their own
//! file — pure std + sockets, no libc-specific or GUI deps — so the same tests
//! run on EVERY host, Windows included, via the `test-ctl` build step. That is
//! the regression guard the v1.30.0 "malformed response" bug slipped through:
//! the round-trip previously ran only on non-Windows hosts (test_posix.zig), and
//! the deprecated Stream.read it used is broken only on Windows overlapped
//! sockets — so the bug was never exercised where it bit. See transport.zig.
const app_io = @import("../runtime.zig");
const std = @import("std");
const ctl_server = @import("server.zig");
const protocol = @import("protocol.zig");
const control_mod = @import("control.zig");
const transport = @import("transport.zig");

test "ctl server answers a real loopback request and stops cleanly" {
    // get-text for id "big" returns a payload larger than one recv chunk so the
    // round-trip exercises sendAll's partial-write loop and multi-recv reassembly
    // (not just a one-shot small reply).
    const big_len = 200_000;
    const C = struct {
        fn list_panes(_: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
            return try a.dupe(u8, "{\"activeTab\":0,\"tabs\":[]}");
        }
        fn get_text(_: *anyopaque, a: std.mem.Allocator, id: []const u8, _: ?u32) anyerror!?[]u8 {
            if (!std.mem.eql(u8, id, "big")) return null;
            const out = try a.alloc(u8, big_len);
            @memset(out, 'x');
            return out;
        }
        fn send_keys(_: *anyopaque, _: []const u8, _: []const control_mod.key_names.Spec) control_mod.SendKeysResult {
            return .ok;
        }
        fn send_text(_: *anyopaque, _: []const u8, _: []const u8) bool {
            return false;
        }
        fn ui_state(_: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
            return try a.dupe(u8, "{\"activeOverlay\":\"none\"}");
        }
        fn spawn(_: *anyopaque, cwd: []const u8, _: []const u8, _: control_mod.SpawnOptions) ?u32 {
            return if (std.mem.eql(u8, cwd, "/work")) 1 else null; // accept only the expected request
        }
        fn agent_state(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
            return null;
        }
        fn spawn_result(_: *anyopaque, _: std.mem.Allocator, _: u32) anyerror!?[]u8 {
            return null;
        }
        var dummy: u8 = 0;
        fn iface() control_mod.Control {
            return .{ .ctx = &dummy, .vtable = &.{ .list_panes = list_panes, .get_text = get_text, .send_text = send_text, .send_keys = send_keys, .ui_state = ui_state, .spawn = spawn, .agent_state = agent_state, .spawn_result = spawn_result } };
        }
    };

    var activity: @import("activity.zig").Activity = .{};
    var control = C.iface();
    control.activity = &activity;
    const srv = try ctl_server.Server.create(std.testing.allocator, control, "tok", 0);
    defer srv.destroy(); // exercises stop()+join even on the success path
    try srv.start();
    try std.testing.expect(srv.port != 0);

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", srv.port);

    // Drive the client side through ctl/transport — the same code path
    // wisptermctl uses — so this round-trip guards the transport the Windows
    // v1.30.0 bug lived in, not just the protocol layer.
    const roundtrip = struct {
        fn run(a: std.mem.Allocator, ad: std.Io.net.IpAddress, req: protocol.Request, sink: *std.ArrayListUnmanaged(u8)) !void {
            var stream = try ad.connect(app_io.io(), .{ .mode = .stream });
            defer stream.close(app_io.io());
            const line = try protocol.encodeRequest(a, req);
            defer a.free(line);
            try transport.sendAll(stream.socket.handle, line);
            var chunk: [4096]u8 = undefined;
            while (true) {
                const n = transport.recv(stream.socket.handle, &chunk) catch break;
                if (n == 0) break;
                try sink.appendSlice(a, chunk[0..n]);
                if (std.mem.indexOfScalar(u8, sink.items, '\n') != null) break;
            }
        }
    }.run;

    const alloc = std.testing.allocator;

    var panes: std.ArrayListUnmanaged(u8) = .empty;
    defer panes.deinit(alloc);
    try roundtrip(alloc, addr, .{ .token = "tok", .cmd = .panes }, &panes);
    try std.testing.expect(std.mem.indexOf(u8, panes.items, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, panes.items, "activeTab") != null);

    // ui-state round-trips over the same socket protocol as panes.
    var ui: std.ArrayListUnmanaged(u8) = .empty;
    defer ui.deinit(alloc);
    try roundtrip(alloc, addr, .{ .token = "tok", .cmd = .ui_state }, &ui);
    try std.testing.expect(std.mem.indexOf(u8, ui.items, "activeOverlay") != null);

    // spawn round-trips its cwd+command over the wire and replies ok.
    var sp: std.ArrayListUnmanaged(u8) = .empty;
    defer sp.deinit(alloc);
    try roundtrip(alloc, addr, .{ .token = "tok", .cmd = .spawn, .data = "claude -r abc", .cwd = "/work" }, &sp);
    try std.testing.expect(std.mem.indexOf(u8, sp.items, "\"ok\":true") != null);

    // A large get-text reply round-trips intact: this is what a multi-write
    // server response + multi-read client looks like, and proves no bytes are
    // dropped or truncated by the transport.
    var big: std.ArrayListUnmanaged(u8) = .empty;
    defer big.deinit(alloc);
    try roundtrip(alloc, addr, .{ .token = "tok", .cmd = .get_text, .id = "big" }, &big);
    var big_resp = try protocol.parseResponse(alloc, big.items);
    defer big_resp.deinit();
    try std.testing.expect(big_resp.ok);
    try std.testing.expectEqual(@as(usize, big_len), big_resp.result_text.?.len);

    // A bad token is rejected over the wire too.
    var bad: std.ArrayListUnmanaged(u8) = .empty;
    defer bad.deinit(alloc);
    try roundtrip(alloc, addr, .{ .token = "nope", .cmd = .panes }, &bad);
    try std.testing.expect(std.mem.indexOf(u8, bad.items, "unauthorized") != null);
    bad.clearRetainingCapacity();
    try roundtrip(alloc, addr, .{ .token = "nope", .cmd = .events }, &bad);
    try std.testing.expect(std.mem.indexOf(u8, bad.items, "unauthorized") != null);

    // A subscription must not monopolize the accept thread. Exercise the
    // actual TCP stream, including stop while waiting for the next event.
    const subscriber = try addr.connect(app_io.io(), .{ .mode = .stream });
    defer subscriber.close(app_io.io());
    try transport.sendAll(subscriber.socket.handle, "{\"token\":\"tok\",\"cmd\":\"events\"}\n");
    const readEvent = struct {
        fn line(stream: std.Io.net.Stream, buf: []u8) ![]const u8 {
            var filled: usize = 0;
            while (filled < buf.len) {
                const n = try @import("../platform/socket_io.zig").read(stream.socket.handle, buf[filled..], 3000);
                if (n == 0) return error.EndOfStream;
                filled += n;
                if (std.mem.indexOfScalar(u8, buf[0..filled], '\n')) |i| return buf[0..i];
            }
            return error.LineTooLong;
        }
    }.line;
    var event_buf: [2048]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try readEvent(subscriber, &event_buf), "\"ready\"") != null);
    const id = "0000000000000001";
    const launch = "0123456789abcdef0123456789abcdef";
    try std.testing.expect(activity.open(id.*, launch.*));
    try std.testing.expect(std.mem.indexOf(u8, try readEvent(subscriber, &event_buf), "\"pane_opened\"") != null);
    var hook: protocol.Request = .{ .cmd = .session_start, .kind = "codex", .session_id = "test-123", .cwd = "/work/one", .id = id, .launch_id = launch, .token = "bad" };
    var reply: std.ArrayListUnmanaged(u8) = .empty;
    defer reply.deinit(alloc);
    try roundtrip(alloc, addr, hook, &reply);
    try std.testing.expect(activity.lookup(id, false).?.session == null);
    hook.token = "tok";
    reply.clearRetainingCapacity();
    try roundtrip(alloc, addr, hook, &reply);
    try std.testing.expectEqualStrings("test-123", activity.lookup(id, false).?.session.?.idSlice());
    const binding = activity.resumeBinding(alloc, id.*, launch.*).?;
    defer alloc.free(binding.cwd);
    hook.cmd = .session_end;
    reply.clearRetainingCapacity();
    try roundtrip(alloc, addr, hook, &reply);
    try std.testing.expect(activity.lookup(id, false).?.session == null);
    try std.testing.expectEqualStrings("/work/one", binding.cwd);
    try std.testing.expect(activity.resumeBinding(alloc, id.*, launch.*) == null);
    panes.clearRetainingCapacity();
    try roundtrip(alloc, addr, .{ .token = "tok", .cmd = .panes }, &panes);
    try std.testing.expect(std.mem.indexOf(u8, panes.items, "activeTab") != null);
    srv.stop();
    try std.testing.expectEqual(0, srv.subscribers.load(.acquire));
}

test "ctl server shutdown does not hang on a stalled (newline-less) connection" {
    const C = struct {
        fn list_panes(_: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
            return try a.dupe(u8, "{}");
        }
        fn get_text(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: ?u32) anyerror!?[]u8 {
            return null;
        }
        fn send_keys(_: *anyopaque, _: []const u8, _: []const control_mod.key_names.Spec) control_mod.SendKeysResult {
            return .ok;
        }
        fn send_text(_: *anyopaque, _: []const u8, _: []const u8) bool {
            return false;
        }
        fn ui_state(_: *anyopaque, _: std.mem.Allocator) anyerror!?[]u8 {
            return null;
        }
        fn spawn(_: *anyopaque, _: []const u8, _: []const u8, _: control_mod.SpawnOptions) ?u32 {
            return null;
        }
        fn agent_state(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
            return null;
        }
        fn spawn_result(_: *anyopaque, _: std.mem.Allocator, _: u32) anyerror!?[]u8 {
            return null;
        }
        var dummy: u8 = 0;
        fn iface() control_mod.Control {
            return .{ .ctx = &dummy, .vtable = &.{ .list_panes = list_panes, .get_text = get_text, .send_text = send_text, .send_keys = send_keys, .ui_state = ui_state, .spawn = spawn, .agent_state = agent_state, .spawn_result = spawn_result } };
        }
    };

    const srv = try ctl_server.Server.create(std.testing.allocator, C.iface(), "tok", 0);
    errdefer srv.destroy();
    try srv.start();

    // Open a connection and send a partial request with NO trailing newline,
    // then never read/close it until after shutdown — the worst case for the
    // serial accept loop.
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", srv.port);
    var stalled = try addr.connect(app_io.io(), .{ .mode = .stream });
    defer stalled.close(app_io.io());
    try transport.sendAll(stalled.socket.handle, "{\"token\":\"tok\",\"cmd\":\"pa");
    app_io.sleep(50 * std.time.ns_per_ms); // let the accept loop block in read()

    // If the recv-timeout + stop-flag fix regressed, destroy() -> join() would
    // block forever and this test would hang (a visible failure). With the fix
    // it returns within the recv timeout.
    srv.destroy();
}

const StubControl = struct {
    fn list_panes(_: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
        return try a.dupe(u8, "{\"local\":true}");
    }
    fn get_text(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: ?u32) anyerror!?[]u8 {
        return null;
    }
    fn send_keys(_: *anyopaque, _: []const u8, _: []const control_mod.key_names.Spec) control_mod.SendKeysResult {
        return .ok;
    }
    fn send_text(_: *anyopaque, _: []const u8, _: []const u8) bool {
        return false;
    }
    fn ui_state(_: *anyopaque, _: std.mem.Allocator) anyerror!?[]u8 {
        return null;
    }
    fn spawn(_: *anyopaque, _: []const u8, _: []const u8, _: control_mod.SpawnOptions) ?u32 {
        return null;
    }
    fn agent_state(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
        return null;
    }
    fn spawn_result(_: *anyopaque, _: std.mem.Allocator, _: u32) anyerror!?[]u8 {
        return null;
    }
    var dummy: u8 = 0;
    fn iface() control_mod.Control {
        return .{ .ctx = &dummy, .vtable = &.{ .list_panes = list_panes, .get_text = get_text, .send_text = send_text, .send_keys = send_keys, .ui_state = ui_state, .spawn = spawn, .agent_state = agent_state, .spawn_result = spawn_result } };
    }
};

// A device that does not answer until the gate opens.
const Gate = struct {
    mutex: app_io.Mutex = .{},
    changed: app_io.Condition = .{},
    waiting: u32 = 0,
    open: bool = false,

    fn forward(ctx: *anyopaque, a: std.mem.Allocator, remote: []const u8, _: []const u8) error{OutOfMemory}![]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.waiting += 1;
            self.changed.broadcast();
            while (!self.open) self.changed.wait(&self.mutex);
        }
        return a.print("{{\"ok\":true,\"result\":\"from {s}\"}}\n", .{remote});
    }
    fn list(_: *anyopaque, _: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        return null;
    }
    fn waitFor(self: *@This(), n: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.waiting < n) self.changed.wait(&self.mutex);
    }
    fn release(self: *@This()) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.open = true;
        self.changed.broadcast();
    }
};

const TestClient = struct {
    fn send(a: std.mem.Allocator, ad: std.Io.net.IpAddress, req: protocol.Request) !std.Io.net.Stream {
        const stream = try ad.connect(app_io.io(), .{ .mode = .stream });
        errdefer stream.close(app_io.io());
        const line = try protocol.encodeRequest(a, req);
        defer a.free(line);
        try transport.sendAll(stream.socket.handle, line);
        return stream;
    }
    fn readReply(a: std.mem.Allocator, stream: std.Io.net.Stream) ![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(a);
        var chunk: [4096]u8 = undefined;
        while (std.mem.indexOfScalar(u8, out.items, '\n') == null) {
            const n = transport.recv(stream.socket.handle, &chunk) catch break;
            if (n == 0) break;
            try out.appendSlice(a, chunk[0..n]);
        }
        return out.toOwnedSlice(a);
    }
};

test "requests for a paired device wait on worker threads; local requests are not held up, and one too many is told busy" {
    const alloc = std.testing.allocator;

    var gate: Gate = .{};

    const srv = try ctl_server.Server.create(alloc, StubControl.iface(), "tok", 0);
    defer srv.destroy();
    srv.forwarder = .{ .ctx = &gate, .vtable = &.{ .forward = Gate.forward, .list = Gate.list } };
    try srv.start();
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", srv.port);

    // As many requests for the device as there are workers, all waiting on it.
    var waiting: [ctl_server.max_remote_requests]std.Io.net.Stream = undefined;
    for (&waiting) |*stream| stream.* = try TestClient.send(alloc, addr, .{ .token = "tok", .cmd = .panes, .remote = "ws-a" });
    var open_streams: usize = waiting.len;
    defer for (waiting[0..open_streams]) |stream| stream.close(app_io.io());
    gate.waitFor(ctl_server.max_remote_requests);

    // One more is refused at once rather than queued behind them.
    {
        const stream = try TestClient.send(alloc, addr, .{ .token = "tok", .cmd = .panes, .remote = "ws-a" });
        defer stream.close(app_io.io());
        const reply = try TestClient.readReply(alloc, stream);
        defer alloc.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "busy") != null);
    }

    // A request for this instance is answered while they wait.
    {
        const stream = try TestClient.send(alloc, addr, .{ .token = "tok", .cmd = .panes });
        defer stream.close(app_io.io());
        const reply = try TestClient.readReply(alloc, stream);
        defer alloc.free(reply);
        try std.testing.expectEqualStrings("{\"ok\":true,\"result\":{\"local\":true}}\n", reply);
    }

    gate.release();
    while (open_streams > 0) {
        const stream = waiting[open_streams - 1];
        const reply = try TestClient.readReply(alloc, stream);
        defer alloc.free(reply);
        try std.testing.expectEqualStrings("{\"ok\":true,\"result\":\"from ws-a\"}\n", reply);
        stream.close(app_io.io());
        open_streams -= 1;
    }

    // With the workers free again, the device can be reached once more.
    {
        const stream = try TestClient.send(alloc, addr, .{ .token = "tok", .cmd = .panes, .remote = "ws-a" });
        defer stream.close(app_io.io());
        const reply = try TestClient.readReply(alloc, stream);
        defer alloc.free(reply);
        try std.testing.expectEqualStrings("{\"ok\":true,\"result\":\"from ws-a\"}\n", reply);
    }
}

test "stopping the server waits for a request that is still out on a device" {
    const alloc = std.testing.allocator;
    var gate: Gate = .{};

    const srv = try ctl_server.Server.create(alloc, StubControl.iface(), "tok", 0);
    defer srv.destroy();
    srv.forwarder = .{ .ctx = &gate, .vtable = &.{ .forward = Gate.forward, .list = Gate.list } };
    try srv.start();
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", srv.port);

    const stream = try TestClient.send(alloc, addr, .{ .token = "tok", .cmd = .panes, .remote = "ws-a" });
    defer stream.close(app_io.io());
    gate.waitFor(1);

    const Stopper = struct {
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This(), server: *ctl_server.Server) void {
            server.stop();
            self.done.store(true, .release);
        }
    };
    var stopper: Stopper = .{};
    const thread = try std.Thread.spawn(.{}, Stopper.run, .{ &stopper, srv });

    // The worker still holds the server and its forwarder: neither may be
    // freed under it, so stop must not return yet.
    app_io.sleep(150 * std.time.ns_per_ms);
    try std.testing.expect(!stopper.done.load(.acquire));

    gate.release();
    thread.join();
    try std.testing.expect(stopper.done.load(.acquire));

    // And the request it waited for was answered.
    const reply = try TestClient.readReply(alloc, stream);
    defer alloc.free(reply);
    try std.testing.expectEqualStrings("{\"ok\":true,\"result\":\"from ws-a\"}\n", reply);
}
