//! Outbound WispTerm Remote relay client shared by one WispTerm instance.
//!
//! One transport on the message hub (`remote_hub.zig`): it ships every hub
//! message to the relay over a WebSocket and feeds relay commands back into
//! the hub. Surfaces never talk to it directly.
//!
//! It is also the hub's only transport for device control (`ctl-*` frames):
//! those have their own lane in the send queue (`remote_send_queue.zig`) and
//! are handed to the hub's control handler instead of the viewer path.

const app_io = @import("runtime.zig");
const std = @import("std");
const remote_endpoint = @import("remote_endpoint.zig");
const remote_hub = @import("remote_hub.zig");
const remote_send_queue = @import("remote_send_queue.zig");
const remote_transport = @import("platform/remote_transport.zig");
const session_lock = @import("platform/session_lock.zig");

const RETRY_DELAY_NS = 2 * std.time.ns_per_s;
const MAX_INCOMING_MESSAGE_BYTES = 1024 * 1024;
const HEARTBEAT_INTERVAL_MS: i64 = 25 * 1000;
const PING_MESSAGE = "{\"type\":\"ping\"}";
const PONG_MESSAGE = "{\"type\":\"pong\"}";
const MAX_FIXED_SESSION_KEY_ATTEMPTS = 256;

pub const State = enum(u8) {
    disabled,
    connecting,
    connected,
    disconnected,
    failed,
    /// The relay wants a relay key, and `remote-relay-key` is not it.
    key_refused,
};

pub const Options = struct {
    server_url: []const u8,
    device_name: ?[]const u8 = null,
    session_key: ?[]const u8 = null,
    relay_key: []const u8 = "",
};

pub const AiAgentOpenStatus = remote_hub.AiAgentOpenStatus;
pub const appendJsonString = remote_hub.appendJsonString;
pub const nextSurfaceId = remote_hub.nextSurfaceId;

const Endpoint = remote_endpoint.Endpoint;

const SessionKeyReservation = struct {
    lock: ?session_lock.Reservation = null,

    fn deinit(self: *SessionKeyReservation) void {
        if (self.lock) |*lock| {
            lock.deinit();
            self.lock = null;
        }
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    hub: *remote_hub.Hub,
    endpoint: Endpoint,
    device_name: ?[]u8,
    session_key: []u8,
    session_key_reservation: SessionKeyReservation = .{},

    mutex: app_io.Mutex = .{},
    condition: app_io.Condition = .{},
    queue: remote_send_queue.SendQueue = .{},
    /// True while a relay connection is up. Control frames are only queued
    /// then: one left over from a dead connection would reach a controller
    /// whose session ended with it.
    link_up: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    state: std.atomic.Value(State) = std.atomic.Value(State).init(.disconnected),
    thread: ?std.Thread = null,

    pub fn create(allocator: std.mem.Allocator, hub: *remote_hub.Hub, options: Options) !*Client {
        const client = try allocator.create(Client);
        errdefer allocator.destroy(client);

        var session_key_reservation: SessionKeyReservation = .{};
        errdefer session_key_reservation.deinit();

        const key = try sessionKeyAlloc(allocator, options.session_key, &session_key_reservation);
        errdefer allocator.free(key);

        var endpoint = try remote_endpoint.build(allocator, .{
            .server_url = options.server_url,
            .session_key = key,
            .relay_key = options.relay_key,
        }, .wispterm, options.device_name);
        errdefer endpoint.deinit(allocator);

        const device_name = if (options.device_name) |name| try allocator.dupe(u8, name) else null;
        errdefer if (device_name) |name| allocator.free(name);

        client.* = .{
            .allocator = allocator,
            .hub = hub,
            .endpoint = endpoint,
            .device_name = device_name,
            .session_key = key,
            .session_key_reservation = session_key_reservation,
        };

        hub.addCtlTransport(client, transportSend, transportSendCtl);
        errdefer hub.removeTransport(client);
        client.thread = try std.Thread.spawn(.{}, threadMain, .{client});
        return client;
    }

    pub fn deinit(self: *Client) void {
        self.hub.removeTransport(self);
        self.stop_requested.store(true, .release);
        self.condition.broadcast();
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }

        self.mutex.lock();
        self.queue.deinit(self.allocator);
        self.mutex.unlock();

        self.endpoint.deinit(self.allocator);
        if (self.device_name) |name| self.allocator.free(name);
        self.session_key_reservation.deinit();
        self.allocator.free(self.session_key);
    }

    pub fn destroy(self: *Client) void {
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }

    pub fn sessionKey(self: *const Client) []const u8 {
        return self.session_key;
    }

    /// True when the session key is the configured `remote-session-key`
    /// (possibly with an instance suffix) rather than a random one that
    /// changes on every start.
    pub fn hasFixedSessionKey(self: *const Client) bool {
        return self.session_key_reservation.lock != null;
    }

    pub fn loadState(self: *const Client) State {
        return self.state.load(.acquire);
    }

    /// Hub transport callback: copy the message onto the send queue.
    fn transportSend(ctx: *anyopaque, message: []const u8) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        if (self.stop_requested.load(.acquire)) return;
        const copy = self.allocator.dupe(u8, message) catch return;
        self.enqueueOwnedMessage(copy);
    }

    fn enqueueOwnedMessage(self: *Client, message: []u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.enqueueOwnedMessageLocked(message);
    }

    fn enqueueOwnedMessageLocked(self: *Client, message: []u8) void {
        self.queue.pushStream(self.allocator, message);
        self.condition.signal();
    }

    /// Hub control-transport callback: queue one device-control frame ahead
    /// of terminal output. False when it cannot be sent (no connection, or
    /// the control lane is full).
    fn transportSendCtl(ctx: *anyopaque, message: []const u8) bool {
        const self: *Client = @ptrCast(@alignCast(ctx));
        if (self.stop_requested.load(.acquire)) return false;
        const copy = self.allocator.dupe(u8, message) catch return false;

        self.mutex.lock();
        defer self.mutex.unlock();
        // Checked under the lock: `endLink` clears the lane under it, so a
        // frame cannot slip in behind the clear.
        if (!self.link_up.load(.acquire) or !self.queue.pushCtl(self.allocator, copy)) {
            self.allocator.free(copy);
            return false;
        }
        self.condition.signal();
        return true;
    }

    /// The relay connection is gone and its receive thread has exited: drop
    /// what was queued for the controllers and tell the control handler that
    /// their sessions are over.
    fn endLink(self: *Client) void {
        self.mutex.lock();
        self.link_up.store(false, .release);
        self.queue.clearCtl(self.allocator);
        self.mutex.unlock();
        self.hub.ctlLinkDown();
    }

    /// A new relay connection. Somebody watches until the relay says
    /// otherwise, which a relay of an older version never does.
    fn beginStream(self: *Client) void {
        if (self.hub.setWatched(self, true)) return;
        const layout = self.hub.lastLayoutAlloc(self.allocator) orelse return;
        self.enqueueOwnedMessage(layout);
    }

    /// The relay says whether anyone is looking.
    fn setWatched(self: *Client, watched: bool) void {
        _ = self.hub.setWatched(self, watched);
        if (watched) return;
        // The hub adds nothing to the lane any more; what waits there would
        // only be thrown away by the relay.
        self.mutex.lock();
        defer self.mutex.unlock();
        self.queue.clearStream(self.allocator);
    }

    fn popMessage(self: *Client) ?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.queue.pop();
    }

    fn waitForMessageOrStop(self: *Client, connection_alive: *std.atomic.Value(bool)) bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (self.queue.isEmpty() and
            !self.stop_requested.load(.acquire) and
            connection_alive.load(.acquire))
        {
            self.condition.timedWait(&self.mutex, std.time.ns_per_s) catch {};
        }
        return !self.stop_requested.load(.acquire) and connection_alive.load(.acquire);
    }
};

fn threadMain(client: *Client) void {
    while (!client.stop_requested.load(.acquire)) {
        client.state.store(.connecting, .release);
        var http_status: u16 = 0;
        var handles = remote_transport.connectReportingStatus(client.allocator, .{
            .secure = client.endpoint.secure,
            .host = client.endpoint.host,
            .port = client.endpoint.port,
            .object_name = client.endpoint.object_name,
            .authorization = client.endpoint.authorization,
        }, &http_status) catch |err| {
            client.state.store(if (http_status == 401) .key_refused else .failed, .release);
            std.debug.print("Remote client connect failed: {} (HTTP {d}){s}\n", .{
                err,
                http_status,
                if (http_status == 401) ": the relay does not accept remote-relay-key" else "",
            });
            sleepUntilRetryOrStop(client);
            continue;
        };
        defer handles.close();

        var connection_alive = std.atomic.Value(bool).init(true);
        // Before the receive thread exists: the answer to the first control
        // frame it delivers must find the link up.
        client.link_up.store(true, .release);
        // Likewise: the relay may say at once that nobody is watching.
        client.beginStream();
        const receive_thread = if (handles.websocket) |websocket|
            std.Thread.spawn(.{}, receiveThreadMain, .{ client, websocket, &connection_alive }) catch null
        else
            null;

        client.state.store(.connected, .release);
        std.debug.print("Remote client connected\n", .{});

        var next_heartbeat_ms = app_io.milliTimestamp() + HEARTBEAT_INTERVAL_MS;
        while (!client.stop_requested.load(.acquire) and connection_alive.load(.acquire)) {
            const websocket = handles.websocket orelse break;
            const message = client.popMessage() orelse {
                const now = app_io.milliTimestamp();
                if (now >= next_heartbeat_ms) {
                    if (!remote_transport.sendUtf8(websocket, PING_MESSAGE)) {
                        connection_alive.store(false, .release);
                        client.state.store(.disconnected, .release);
                        break;
                    }
                    next_heartbeat_ms = now + HEARTBEAT_INTERVAL_MS;
                    continue;
                }

                if (!client.waitForMessageOrStop(&connection_alive)) break;
                continue;
            };
            defer client.allocator.free(message);

            if (!remote_transport.sendUtf8(websocket, message)) {
                connection_alive.store(false, .release);
                client.state.store(.disconnected, .release);
                break;
            }
            next_heartbeat_ms = app_io.milliTimestamp() + HEARTBEAT_INTERVAL_MS;
        }

        handles.close();
        if (receive_thread) |thread| {
            thread.join();
        }
        // After the join: no frame of this connection can arrive behind the
        // notice that it is gone.
        client.endLink();
        if (!client.stop_requested.load(.acquire)) {
            client.state.store(.disconnected, .release);
            sleepUntilRetryOrStop(client);
        }
    }

    client.state.store(.disabled, .release);
}

fn receiveThreadMain(client: *Client, websocket: remote_transport.WebSocketHandle, connection_alive: *std.atomic.Value(bool)) void {
    var buf: [remote_transport.io_chunk_size]u8 = undefined;
    var incoming: remote_endpoint.MessageAssembler = .{ .limit = MAX_INCOMING_MESSAGE_BYTES };
    defer incoming.deinit(client.allocator);

    while (!client.stop_requested.load(.acquire)) {
        const received = remote_transport.receive(websocket, &buf) catch {
            connection_alive.store(false, .release);
            client.condition.broadcast();
            return;
        };
        if (received.buffer_type == .close) {
            connection_alive.store(false, .release);
            client.condition.broadcast();
            return;
        }
        if (received.bytes_read == 0) continue;

        if (received.buffer_type == .utf8_message or received.buffer_type == .utf8_fragment) {
            const maybe_message = incoming.push(
                client.allocator,
                buf[0..received.bytes_read],
                received.buffer_type == .utf8_message,
            ) catch continue;
            const message = maybe_message orelse continue;
            defer client.allocator.free(message);

            if (remote_hub.isJsonMessageType(message, "ping")) {
                _ = remote_transport.sendUtf8(websocket, PONG_MESSAGE);
                continue;
            }
            if (remote_hub.isJsonMessageType(message, "pong")) continue;

            if (remote_hub.parseViewersMessage(message)) |watched| {
                client.setWatched(watched);
                continue;
            }

            if (client.hub.routeCtlMessage(message)) continue;
            client.hub.handleIncomingMessage(message);
        }
    }
}

fn sleepUntilRetryOrStop(client: *Client) void {
    const step_ns = 100 * std.time.ns_per_ms;
    var elapsed: u64 = 0;
    while (elapsed < RETRY_DELAY_NS and !client.stop_requested.load(.acquire)) : (elapsed += step_ns) {
        app_io.sleep(step_ns);
    }
}

fn fillSessionKey(out: *[32]u8) void {
    var random: [16]u8 = undefined;
    app_io.io().random(&random);
    const hex = "0123456789abcdef";
    for (random, 0..) |byte, i| {
        out[i * 2] = hex[byte >> 4];
        out[i * 2 + 1] = hex[byte & 0x0f];
    }
}

fn sessionKeyAlloc(allocator: std.mem.Allocator, configured_key: ?[]const u8, reservation: *SessionKeyReservation) ![]u8 {
    if (configured_key) |raw| {
        const base = std.mem.trim(u8, raw, " \t\r\n");
        if (base.len > 0) {
            return try reserveFixedSessionKey(allocator, base, reservation);
        }
    }

    var generated: [32]u8 = undefined;
    fillSessionKey(&generated);
    return allocator.dupe(u8, generated[0..]);
}

fn reserveFixedSessionKey(allocator: std.mem.Allocator, base: []const u8, reservation: *SessionKeyReservation) ![]u8 {
    for (0..MAX_FIXED_SESSION_KEY_ATTEMPTS) |idx| {
        const candidate = try fixedSessionKeyCandidate(allocator, base, idx);
        errdefer allocator.free(candidate);

        if (try session_lock.reserveSessionKey(allocator, candidate)) |lock| {
            reservation.lock = lock;
            return candidate;
        }

        allocator.free(candidate);
    }

    return error.NoAvailableFixedSessionKey;
}

fn fixedSessionKeyCandidate(allocator: std.mem.Allocator, base: []const u8, index: usize) ![]u8 {
    if (index == 0) return allocator.dupe(u8, base);
    return allocator.print("{s}_{d}", .{ base, index });
}

test "fixed session key candidates append numeric suffixes after first instance" {
    const allocator = std.testing.allocator;

    const first = try fixedSessionKeyCandidate(allocator, "fixed-password", 0);
    defer allocator.free(first);
    try std.testing.expectEqualStrings("fixed-password", first);

    const second = try fixedSessionKeyCandidate(allocator, "fixed-password", 1);
    defer allocator.free(second);
    try std.testing.expectEqualStrings("fixed-password_1", second);

    const fourth = try fixedSessionKeyCandidate(allocator, "fixed-password", 3);
    defer allocator.free(fourth);
    try std.testing.expectEqualStrings("fixed-password_3", fourth);
}
