//! The WebSocket under a device-control link: one outbound connection to the
//! relay in the `controller` role (`/ws/controller`). remote_link.zig drives
//! it through its `Wire` interface and knows nothing of sockets.
//! Spec: docs/protocols/device-control.md
//!
//! The platform transport blocks in `receive`, so every open connection has a
//! thread that does nothing but receive and queue; the link's thread takes
//! messages off the queue with a timeout.
//!
//! Which transport is a parameter: see `Dialer` and `StdDialer`.
//!
//! Shares only `platform/remote_transport` and `remote_endpoint.zig` with the
//! relay client (remote_client.zig), which serves the other role.
const std = @import("std");
const app_io = @import("../runtime.zig");
const remote_link = @import("remote_link.zig");
const remote_frame = @import("remote_frame.zig");
const remote_endpoint = @import("../remote_endpoint.zig");

/// The app's connection: the platform's own HTTP stack.
pub const Dialer = Using(@import("../platform/remote_transport.zig")).WsDialer;
/// `wisptermctl`'s: the same on every platform, and nothing to link.
pub const StdDialer = Using(@import("../platform/remote_transport_std.zig")).WsDialer;

/// One message of ours never exceeds a frame; a little more is allowed for
/// what the relay itself says.
const max_message_bytes: usize = remote_frame.max_frame_bytes + 4096;
/// Messages waiting for the link. The largest response is 43 fragments; a
/// relay that sends more than this without being asked is not listened to.
const max_inbox: usize = 256;
/// The relay's limit on the `device` label.
const max_device_len: usize = 64;

/// The wires over one platform transport.
fn Using(comptime remote_transport: type) type {
    return struct {
        /// What every wire of this instance has in common.
        pub const WsDialer = struct {
            device_buf: [max_device_len]u8 = undefined,
            device_len: u8 = 0,
            /// Do not say why a connection was refused: for whoever tries
            /// again and again, and has said it once.
            quiet: bool = false,

            /// `device_name` is the label this instance gives the relay. It is for
            /// the relay's own bookkeeping, not an identity: the controlled device
            /// knows who is calling by the pairing key.
            pub fn init(device_name: []const u8) WsDialer {
                var self: WsDialer = .{};
                // The relay refuses a label with control characters or one that is
                // too long, and a refusal would read as "relay does not support
                // device control".
                var view = std.unicode.Utf8View.init(device_name) catch return self;
                var it = view.iterator();
                while (it.nextCodepointSlice()) |piece| {
                    if (piece.len == 1 and (piece[0] < 0x20 or piece[0] == 0x7f)) continue;
                    if (self.device_len + piece.len > self.device_buf.len) break;
                    @memcpy(self.device_buf[self.device_len..][0..piece.len], piece);
                    self.device_len += @intCast(piece.len);
                }
                return self;
            }

            pub fn deviceName(self: *const WsDialer) []const u8 {
                return self.device_buf[0..self.device_len];
            }

            /// The dialer must outlive every wire made through the factory.
            pub fn factory(self: *WsDialer) remote_link.WireFactory {
                return .{ .ctx = self, .create_fn = createWire };
            }

            fn createWire(ctx: ?*anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}!remote_link.Wire {
                const self: *WsDialer = @ptrCast(@alignCast(ctx.?));
                const wire = try allocator.create(WsWire);
                wire.* = .{ .allocator = allocator, .dialer = self };
                return wire.wire();
            }
        };

        const WsWire = struct {
            allocator: std.mem.Allocator,
            dialer: *const WsDialer,

            /// Touched by `connect`, `send`, `close` and `destroy`, which the link
            /// never runs two of at a time. `receive` only asks whether there is a
            /// connection, and is never run while one is made or closed.
            handles: ?remote_transport.Handles = null,
            thread: ?std.Thread = null,

            /// Guards everything below.
            mutex: app_io.Mutex = .{},
            arrived: app_io.Condition = .{},
            inbox: std.ArrayListUnmanaged([]u8) = .empty,
            /// The receive thread has ended: nothing more will arrive.
            ended: bool = false,
            interrupted: bool = false,

            fn wire(self: *WsWire) remote_link.Wire {
                return .{ .ctx = self, .vtable = &.{
                    .connect = connect,
                    .send = send,
                    .receive = receive,
                    .close = close,
                    .interrupt = interrupt,
                    .destroy = destroy,
                } };
            }

            fn from(ctx: *anyopaque) *WsWire {
                return @ptrCast(@alignCast(ctx));
            }

            fn connect(ctx: *anyopaque, address: remote_endpoint.Address) remote_link.ConnectError!void {
                const self = from(ctx);
                closeConnection(self);
                {
                    self.mutex.lock();
                    defer self.mutex.unlock();
                    if (self.interrupted) return error.Unreachable;
                    self.ended = false;
                }

                var endpoint = remote_endpoint.build(self.allocator, address, .controller, self.dialer.deviceName()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidRelayKey => return error.KeyRefused,
                    else => return error.BadUrl,
                };
                defer endpoint.deinit(self.allocator);

                var http_status: u16 = 0;
                var handles = remote_transport.connectReportingStatus(self.allocator, .{
                    .secure = endpoint.secure,
                    .host = endpoint.host,
                    .port = endpoint.port,
                    .object_name = endpoint.object_name,
                    .authorization = endpoint.authorization,
                }, &http_status) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    // The host only: the path carries the device's session key.
                    if (!self.dialer.quiet) std.debug.print("agent-control: relay {s}:{d} did not open a controller connection: {s} (HTTP {d})\n", .{
                        endpoint.host, endpoint.port, @errorName(err), http_status,
                    });
                    return refusal(http_status);
                };
                const websocket = handles.websocket orelse {
                    handles.close();
                    return error.Unreachable;
                };
                self.handles = handles;
                self.thread = std.Thread.spawn(.{}, receiveMain, .{ self, websocket }) catch {
                    closeConnection(self);
                    return error.OutOfMemory;
                };
            }

            fn send(ctx: *anyopaque, message: []const u8) bool {
                const self = from(ctx);
                const handles = self.handles orelse return false;
                const websocket = handles.websocket orelse return false;
                return remote_transport.sendUtf8(websocket, message);
            }

            fn receive(ctx: *anyopaque, timeout_ms: u32) remote_link.Received {
                const self = from(ctx);
                if (self.handles == null) return .closed;

                const start_ns = app_io.monotonicNanos();
                const timeout_ns = @as(u64, timeout_ms) * std.time.ns_per_ms;
                self.mutex.lock();
                defer self.mutex.unlock();
                while (true) {
                    if (self.interrupted) return .closed;
                    if (self.inbox.items.len != 0) return .{ .message = self.inbox.orderedRemove(0) };
                    if (self.ended) return .closed;
                    const elapsed_ns = app_io.monotonicNanos() -| start_ns;
                    if (elapsed_ns >= timeout_ns) return .timeout;
                    self.arrived.timedWait(&self.mutex, timeout_ns - elapsed_ns) catch {};
                }
            }

            fn close(ctx: *anyopaque) void {
                closeConnection(from(ctx));
            }

            fn closeConnection(self: *WsWire) void {
                if (self.handles) |*handles| {
                    // The first close unblocks the receive thread; the transport is
                    // only released once that thread can no longer touch it.
                    handles.close();
                    if (self.thread) |thread| thread.join();
                    handles.close();
                }
                self.handles = null;
                self.thread = null;

                self.mutex.lock();
                defer self.mutex.unlock();
                for (self.inbox.items) |message| self.allocator.free(message);
                self.inbox.clearRetainingCapacity();
            }

            fn interrupt(ctx: *anyopaque) void {
                const self = from(ctx);
                self.mutex.lock();
                defer self.mutex.unlock();
                self.interrupted = true;
                self.arrived.broadcast();
            }

            fn destroy(ctx: *anyopaque) void {
                const self = from(ctx);
                closeConnection(self);
                self.inbox.deinit(self.allocator);
                self.allocator.destroy(self);
            }

            fn receiveMain(self: *WsWire, websocket: remote_transport.WebSocketHandle) void {
                var buf: [remote_transport.io_chunk_size]u8 = undefined;
                var assembler: remote_endpoint.MessageAssembler = .{ .limit = max_message_bytes };
                defer assembler.deinit(self.allocator);

                while (true) {
                    const received = remote_transport.receive(websocket, &buf) catch break;
                    if (received.buffer_type == .close) break;
                    if (received.bytes_read == 0) continue;
                    if (received.buffer_type != .utf8_message and received.buffer_type != .utf8_fragment) continue;

                    const whole = assembler.push(
                        self.allocator,
                        buf[0..received.bytes_read],
                        received.buffer_type == .utf8_message,
                    ) catch continue;
                    const message = whole orelse continue;

                    self.mutex.lock();
                    defer self.mutex.unlock();
                    if (self.inbox.items.len >= max_inbox) {
                        self.allocator.free(message);
                        break;
                    }
                    self.inbox.append(self.allocator, message) catch {
                        self.allocator.free(message);
                        break;
                    };
                    self.arrived.signal();
                }

                self.mutex.lock();
                defer self.mutex.unlock();
                self.ended = true;
                self.arrived.broadcast();
            }
        };
    };
}

/// What a refused connection means, from the HTTP status of the refusal.
fn refusal(http_status: u16) remote_link.ConnectError {
    return switch (http_status) {
        // No answer, or an answer from something in front of the relay that
        // says the relay is not there.
        0, 101, 500...599 => error.Unreachable,
        401 => error.KeyRefused,
        429 => error.Full,
        // An old Node relay answers 404; an old Worker serves its web page.
        else => error.NotSupported,
    };
}

// ---- tests ----
const t = std.testing;

test "a refused connection is read from its HTTP status" {
    try t.expectEqual(@as(remote_link.ConnectError, error.Unreachable), refusal(0));
    try t.expectEqual(@as(remote_link.ConnectError, error.Unreachable), refusal(502));
    try t.expectEqual(@as(remote_link.ConnectError, error.Full), refusal(429));
    try t.expectEqual(@as(remote_link.ConnectError, error.KeyRefused), refusal(401));
    try t.expectEqual(@as(remote_link.ConnectError, error.NotSupported), refusal(404));
    try t.expectEqual(@as(remote_link.ConnectError, error.NotSupported), refusal(200));
    try t.expectEqual(@as(remote_link.ConnectError, error.NotSupported), refusal(400));
}

test "the device label is made acceptable to the relay" {
    const plain = Dialer.init("laptop-b");
    try t.expectEqualStrings("laptop-b", plain.deviceName());
    const cleaned = Dialer.init("my\t lap\x7ftop\n");
    try t.expectEqualStrings("my laptop", cleaned.deviceName());
    const none = Dialer.init("");
    try t.expectEqualStrings("", none.deviceName());
    // Not valid UTF-8: no label rather than a mangled one.
    const invalid = Dialer.init("\xff\xfe");
    try t.expectEqualStrings("", invalid.deviceName());

    // Cut at the limit, never inside a character.
    var long_buf: [90]u8 = undefined;
    for (0..30) |i| @memcpy(long_buf[i * 3 ..][0..3], "工");
    const long: []const u8 = &long_buf;
    const dialer = Dialer.init(long);
    const cut = dialer.deviceName();
    try t.expect(cut.len <= max_device_len);
    try t.expectEqual(@as(usize, 0), cut.len % 3);
    try t.expect(std.unicode.utf8ValidateSlice(cut));
    try t.expect(std.mem.startsWith(u8, long, cut));
}

test "a wire over the standard-library transport refuses what it cannot dial" {
    var dialer = StdDialer.init("a");
    const factory = dialer.factory();
    const wire = try factory.create_fn(factory.ctx, t.allocator);
    defer wire.vtable.destroy(wire.ctx);
    try t.expectError(error.BadUrl, wire.vtable.connect(wire.ctx, .{ .server_url = "not a url", .session_key = "k" }));
    try t.expectError(error.Unreachable, wire.vtable.connect(wire.ctx, .{ .server_url = "http://127.0.0.1:1", .session_key = "k" }));
    try t.expect(!wire.vtable.send(wire.ctx, "{}"));
}
