//! The relay WebSocket on the Zig standard library alone: no WinHTTP, no
//! Foundation. Same API as the native backends of `remote_transport.zig`.
//!
//! `wisptermctl` uses it on every platform. It is one small program that is
//! cross-compiled for all of them from a single machine, so it cannot link a
//! platform's own HTTP stack.
//!
//! It connects directly: a proxy set up in the operating system or in the
//! environment is not used.
const std = @import("std");
const app_io = @import("../runtime.zig");

pub const io_chunk_size = 16 * 1024;

pub const Endpoint = struct {
    secure: bool,
    host: []const u8,
    port: u16,
    object_name: []const u8,
    /// Value of the `Authorization` header; empty to send none.
    authorization: []const u8 = "",
};

pub const BufferType = enum { utf8_message, utf8_fragment, close, other };

pub const ReceiveResult = struct {
    bytes_read: usize,
    buffer_type: BufferType,
};

pub const WebSocketHandle = *WebSocket;

pub const Handles = struct {
    websocket: ?WebSocketHandle = null,
    torn_down: bool = false,

    /// Called twice, like the macOS backend's: the first call ends a
    /// `receive` in progress on another thread, the second releases the
    /// connection once that thread is done with it.
    pub fn close(self: *Handles) void {
        const websocket = self.websocket orelse return;
        if (!self.torn_down) {
            self.torn_down = true;
            websocket.shutdown();
        } else {
            websocket.destroy();
            self.websocket = null;
        }
    }
};

/// Connecting, TLS and the upgrade together may take this long.
const connect_timeout_ms: u64 = 10_000;

/// What belongs to a connection attempt outlives the caller when the attempt
/// is given up on, so it does not use the caller's allocator.
const gpa = std.heap.smp_allocator;

const websocket_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const max_control_payload = 125;
const max_header_line = 8 * 1024;
const max_header_lines = 200;

const Opcode = struct {
    const continuation: u4 = 0x0;
    const text: u4 = 0x1;
    const close: u4 = 0x8;
    const ping: u4 = 0x9;
    const pong: u4 = 0xa;
};

pub const WebSocket = struct {
    client: std.http.Client,
    conn: *std.http.Client.Connection,
    /// Sends come from the thread that uses the connection, pongs from the
    /// one that receives.
    send_mutex: app_io.Mutex = .{},
    frames: FrameReader = .{},

    fn shutdown(self: *WebSocket) void {
        // Say goodbye if nobody is in the middle of a message; closing the
        // socket says the same, only less politely.
        if (self.send_mutex.tryLock()) {
            defer self.send_mutex.unlock();
            self.writeLocked(Opcode.close, "") catch {};
        }
        const stream = self.conn.stream_reader.stream;
        stream.shutdown(app_io.io(), .both) catch {};
    }

    fn destroy(self: *WebSocket) void {
        self.conn.closing = true;
        self.client.connection_pool.release(self.conn, app_io.io());
        self.client.deinit();
        gpa.destroy(self);
    }

    fn write(self: *WebSocket, opcode: u4, payload: []const u8) !void {
        self.send_mutex.lock();
        defer self.send_mutex.unlock();
        try self.writeLocked(opcode, payload);
    }

    fn writeLocked(self: *WebSocket, opcode: u4, payload: []const u8) !void {
        var mask: [4]u8 = undefined;
        app_io.io().random(&mask);
        try writeFrame(self.conn.writer(), opcode, mask, payload);
        try self.conn.flush();
    }
};

pub fn connect(allocator: std.mem.Allocator, endpoint: Endpoint) !Handles {
    var http_status: u16 = 0;
    return connectReportingStatus(allocator, endpoint, &http_status);
}

/// `connect`; on failure `http_status.*` is the HTTP status the server
/// answered the upgrade with, or 0 when it gave no HTTP answer.
pub fn connectReportingStatus(_: std.mem.Allocator, endpoint: Endpoint, http_status: *u16) !Handles {
    return connectWithin(endpoint, http_status, connect_timeout_ms);
}

fn connectWithin(endpoint: Endpoint, http_status: *u16, timeout_ms: u64) !Handles {
    http_status.* = 0;
    const attempt = try Attempt.create(endpoint);
    const thread = std.Thread.spawn(.{}, Attempt.main, .{attempt}) catch |err| {
        attempt.destroy();
        return err;
    };
    thread.detach();

    const start_ns = app_io.monotonicNanos();
    const timeout_ns = timeout_ms * std.time.ns_per_ms;
    attempt.mutex.lock();
    while (!attempt.finished) {
        const elapsed_ns = app_io.monotonicNanos() -| start_ns;
        if (elapsed_ns >= timeout_ns) {
            // The thread is stuck in the system's connect or read. It cleans
            // up after itself whenever that returns.
            attempt.abandoned = true;
            attempt.mutex.unlock();
            return error.RemoteTransportTimedOut;
        }
        attempt.changed.timedWait(&attempt.mutex, timeout_ns - elapsed_ns) catch {};
    }
    attempt.mutex.unlock();
    defer attempt.destroy();
    http_status.* = attempt.http_status;
    return .{ .websocket = try attempt.result };
}

/// One attempt to connect, on a thread of its own so that it can be given up.
const Attempt = struct {
    secure: bool,
    host: []u8,
    port: u16,
    object_name: []u8,
    authorization: []u8 = &.{},

    /// Written by the thread before `finished`, read after it.
    result: anyerror!*WebSocket = error.RemoteTransportConnectFailed,
    http_status: u16 = 0,

    mutex: app_io.Mutex = .{},
    changed: app_io.Condition = .{},
    finished: bool = false,
    abandoned: bool = false,

    fn create(endpoint: Endpoint) !*Attempt {
        const self = try gpa.create(Attempt);
        errdefer gpa.destroy(self);
        const host = try gpa.dupe(u8, endpoint.host);
        errdefer gpa.free(host);
        const object_name = try gpa.dupe(u8, endpoint.object_name);
        errdefer gpa.free(object_name);
        const authorization = try gpa.dupe(u8, endpoint.authorization);
        self.* = .{
            .secure = endpoint.secure,
            .host = host,
            .port = endpoint.port,
            .object_name = object_name,
            .authorization = authorization,
        };
        return self;
    }

    fn destroy(self: *Attempt) void {
        gpa.free(self.host);
        gpa.free(self.object_name);
        std.crypto.secureZero(u8, self.authorization);
        gpa.free(self.authorization);
        gpa.destroy(self);
    }

    fn main(self: *Attempt) void {
        self.result = self.open();
        self.mutex.lock();
        if (self.abandoned) {
            self.mutex.unlock();
            if (self.result) |websocket| websocket.destroy() else |_| {}
            self.destroy();
            return;
        }
        // Still locked when it is told: `connectWithin` frees this next.
        self.finished = true;
        self.changed.signal();
        self.mutex.unlock();
    }

    fn open(self: *Attempt) !*WebSocket {
        const io = app_io.io();
        const name = try std.Io.net.HostName.init(self.host);

        const websocket = try gpa.create(WebSocket);
        errdefer gpa.destroy(websocket);
        websocket.* = .{ .client = .{ .io = io, .allocator = gpa }, .conn = undefined };
        errdefer websocket.client.deinit();
        if (self.secure) {
            // `connect` leaves both to its caller: the certificates to trust
            // and the time to judge the server's by.
            websocket.client.now = .now(io, .real);
            try websocket.client.ca_bundle.rescan(gpa, io, websocket.client.now.?);
        }

        const conn = try websocket.client.connect(name, self.port, if (self.secure) .tls else .plain);
        errdefer {
            conn.closing = true;
            websocket.client.connection_pool.release(conn, io);
        }
        websocket.conn = conn;

        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &nonce);
        try writeUpgrade(conn.writer(), self.*, &key);
        try conn.flush();
        try readUpgrade(conn.reader(), &key, &self.http_status);
        return websocket;
    }
};

fn writeUpgrade(w: *std.Io.Writer, attempt: Attempt, key: *const [24]u8) !void {
    try w.print("GET {s} HTTP/1.1\r\nHost: {s}", .{ attempt.object_name, attempt.host });
    if (attempt.port != @as(u16, if (attempt.secure) 443 else 80)) try w.print(":{d}", .{attempt.port});
    if (attempt.authorization.len != 0) try w.print("\r\nAuthorization: {s}", .{attempt.authorization});
    try w.print("\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {s}\r\n\r\n", .{key});
}

/// Read the answer to the upgrade. Only a 101 that proves the server read our
/// key opens the connection.
fn readUpgrade(r: *std.Io.Reader, key: *const [24]u8, http_status: *u16) !void {
    var line_buf: [max_header_line]u8 = undefined;
    const status = parseStatusLine(try readLine(r, &line_buf)) orelse return error.InvalidHttpAnswer;
    http_status.* = status;
    if (status != 101) return error.UpgradeRefused;

    const expected = acceptValue(key);
    var accepted = false;
    for (0..max_header_lines) |_| {
        const line = try readLine(r, &line_buf);
        if (line.len == 0) return if (accepted) {} else error.InvalidWebSocketAccept;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], "sec-websocket-accept")) continue;
        accepted = std.mem.eql(u8, std.mem.trim(u8, line[colon + 1 ..], " \t"), &expected);
    }
    return error.InvalidHttpAnswer;
}

/// One line without its line ending.
fn readLine(r: *std.Io.Reader, buf: []u8) ![]u8 {
    var len: usize = 0;
    while (true) {
        const byte = try r.takeByte();
        if (byte == '\n') break;
        if (len == buf.len) return error.InvalidHttpAnswer;
        buf[len] = byte;
        len += 1;
    }
    if (len != 0 and buf[len - 1] == '\r') len -= 1;
    return buf[0..len];
}

fn parseStatusLine(line: []const u8) ?u16 {
    if (!std.mem.startsWith(u8, line, "HTTP/1.")) return null;
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    _ = words.next();
    const status = std.fmt.parseInt(u16, words.next() orelse return null, 10) catch return null;
    return if (status >= 100 and status <= 599) status else null;
}

fn acceptValue(key: *const [24]u8) [28]u8 {
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(key);
    hasher.update(websocket_guid);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    hasher.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

pub fn sendUtf8(websocket: WebSocketHandle, message: []const u8) bool {
    websocket.write(Opcode.text, message) catch return false;
    return true;
}

/// The next piece of a message, at most `buffer.len` bytes. Pings are
/// answered on the way.
pub fn receive(websocket: WebSocketHandle, buffer: []u8) !ReceiveResult {
    while (true) {
        switch (try websocket.frames.next(websocket.conn.reader(), buffer)) {
            .data => |result| return result,
            .ping => |*payload| try websocket.write(Opcode.pong, payload.slice()),
        }
    }
}

const ControlPayload = struct {
    buf: [max_control_payload]u8 = undefined,
    len: u8 = 0,

    fn slice(self: *const ControlPayload) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Where the receive side is in the stream of frames.
const FrameReader = struct {
    in_frame: bool = false,
    /// The frame being read closes its message.
    final: bool = false,
    text: bool = false,
    remaining: u64 = 0,

    const Event = union(enum) {
        data: ReceiveResult,
        ping: ControlPayload,
    };

    fn next(self: *FrameReader, r: *std.Io.Reader, buffer: []u8) !Event {
        while (!self.in_frame) {
            const head = try r.takeArray(2);
            const final = head[0] & 0x80 != 0;
            const opcode: u4 = @truncate(head[0]);
            // No extension was asked for, and a server never masks.
            if (head[0] & 0x70 != 0 or head[1] & 0x80 != 0) return error.InvalidWebSocketFrame;
            const short_len: u7 = @truncate(head[1]);

            if (opcode >= Opcode.close) {
                if (!final or short_len > max_control_payload) return error.InvalidWebSocketFrame;
                var payload: ControlPayload = .{ .len = short_len };
                try r.readSliceAll(payload.buf[0..short_len]);
                switch (opcode) {
                    Opcode.close => return .{ .data = .{ .bytes_read = 0, .buffer_type = .close } },
                    Opcode.ping => return .{ .ping = payload },
                    Opcode.pong => continue,
                    else => return error.InvalidWebSocketFrame,
                }
            }
            if (opcode != Opcode.continuation) self.text = opcode == Opcode.text;
            self.final = final;
            self.remaining = switch (short_len) {
                126 => try r.takeInt(u16, .big),
                127 => try r.takeInt(u64, .big),
                else => short_len,
            };
            self.in_frame = true;
        }

        const len: usize = @intCast(@min(self.remaining, buffer.len));
        try r.readSliceAll(buffer[0..len]);
        self.remaining -= len;
        const whole = self.remaining == 0;
        if (whole) self.in_frame = false;
        return .{ .data = .{
            .bytes_read = len,
            .buffer_type = if (!self.text) .other else if (whole and self.final) .utf8_message else .utf8_fragment,
        } };
    }
};

fn writeFrame(w: *std.Io.Writer, opcode: u4, mask: [4]u8, payload: []const u8) !void {
    try w.writeByte(0x80 | @as(u8, opcode));
    if (payload.len < 126) {
        try w.writeByte(0x80 | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= std.math.maxInt(u16)) {
        try w.writeByte(0x80 | 126);
        try w.writeInt(u16, @intCast(payload.len), .big);
    } else {
        try w.writeByte(0x80 | 127);
        try w.writeInt(u64, payload.len, .big);
    }
    try w.writeAll(&mask);
    var chunk: [4096]u8 = undefined;
    var done: usize = 0;
    while (done < payload.len) {
        const n = @min(chunk.len, payload.len - done);
        for (chunk[0..n], payload[done..][0..n], done..) |*out, byte, i| out.* = byte ^ mask[i % 4];
        try w.writeAll(chunk[0..n]);
        done += n;
    }
}

// ---- tests ----
const t = std.testing;

test "the accept value is the one RFC 6455 gives as its example" {
    try t.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptValue("dGhlIHNhbXBsZSBub25jZQ=="));
}

test "an upgrade is accepted only with a 101 and the right accept value" {
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    const cases = [_]struct { answer: []const u8, status: u16, expected: anyerror!void }{
        .{ .answer = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nsec-websocket-accept:  s3pPLMBiTxaQ9kYGzzhZRbK+xOo= \r\n\r\n", .status = 101, .expected = {} },
        .{ .answer = "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: AAAA\r\n\r\n", .status = 101, .expected = error.InvalidWebSocketAccept },
        .{ .answer = "HTTP/1.1 101 Switching Protocols\r\n\r\n", .status = 101, .expected = error.InvalidWebSocketAccept },
        .{ .answer = "HTTP/1.1 429 too many controllers\r\n\r\n", .status = 429, .expected = error.UpgradeRefused },
        .{ .answer = "HTTP/1.1 200 OK\r\n\r\n<html>", .status = 200, .expected = error.UpgradeRefused },
        .{ .answer = "SSH-2.0-OpenSSH_9.9\r\n", .status = 0, .expected = error.InvalidHttpAnswer },
        .{ .answer = "", .status = 0, .expected = error.EndOfStream },
    };
    for (cases) |case| {
        var r = std.Io.Reader.fixed(case.answer);
        var status: u16 = 0;
        try t.expectEqual(case.expected, readUpgrade(&r, key, &status));
        try t.expectEqual(case.status, status);
    }
}

test "the upgrade request names a port only when it is not the usual one" {
    var buf: [1024]u8 = undefined;
    var attempt: Attempt = .{ .secure = true, .host = @constCast("relay.test"), .port = 443, .object_name = @constCast("/ws/controller?session=k") };
    var w = std.Io.Writer.fixed(&buf);
    try writeUpgrade(&w, attempt, "dGhlIHNhbXBsZSBub25jZQ==");
    try t.expect(std.mem.startsWith(u8, w.buffered(), "GET /ws/controller?session=k HTTP/1.1\r\nHost: relay.test\r\n"));
    attempt.port = 8787;
    w = std.Io.Writer.fixed(&buf);
    try writeUpgrade(&w, attempt, "dGhlIHNhbXBsZSBub25jZQ==");
    try t.expect(std.mem.indexOf(u8, w.buffered(), "Host: relay.test:8787\r\n") != null);
}

test "the upgrade request carries the authorization there is, and no empty one" {
    var buf: [1024]u8 = undefined;
    var attempt: Attempt = .{ .secure = true, .host = @constCast("relay.test"), .port = 443, .object_name = @constCast("/") };
    var w = std.Io.Writer.fixed(&buf);
    try writeUpgrade(&w, attempt, "dGhlIHNhbXBsZSBub25jZQ==");
    try t.expect(std.mem.indexOf(u8, w.buffered(), "Authorization") == null);
    attempt.authorization = @constCast("Bearer k");
    w = std.Io.Writer.fixed(&buf);
    try writeUpgrade(&w, attempt, "dGhlIHNhbXBsZSBub25jZQ==");
    try t.expect(std.mem.indexOf(u8, w.buffered(), "\r\nAuthorization: Bearer k\r\n") != null);
    try t.expect(std.mem.endsWith(u8, w.buffered(), "\r\n\r\n"));
}

test "messages are read across frames, buffers and control frames" {
    // "hel" + ping "hi" + "lo", then a binary frame, then a close.
    const stream = "\x01\x03hel" ++ "\x89\x02hi" ++ "\x80\x02lo" ++ "\x82\x01x" ++ "\x8a\x00" ++ "\x88\x02\x03\xe8";
    var r = std.Io.Reader.fixed(stream);
    var frames: FrameReader = .{};
    var buf: [2]u8 = undefined;

    const Expected = struct { bytes: []const u8, kind: BufferType };
    for ([_]Expected{ .{ .bytes = "he", .kind = .utf8_fragment }, .{ .bytes = "l", .kind = .utf8_fragment } }) |want| {
        const got = (try frames.next(&r, &buf)).data;
        try t.expectEqualStrings(want.bytes, buf[0..got.bytes_read]);
        try t.expectEqual(want.kind, got.buffer_type);
    }
    const ping = (try frames.next(&r, &buf)).ping;
    try t.expectEqualStrings("hi", ping.slice());
    const last = (try frames.next(&r, &buf)).data;
    try t.expectEqualStrings("lo", buf[0..last.bytes_read]);
    try t.expectEqual(BufferType.utf8_message, last.buffer_type);
    try t.expectEqual(BufferType.other, (try frames.next(&r, &buf)).data.buffer_type);
    try t.expectEqual(BufferType.close, (try frames.next(&r, &buf)).data.buffer_type);
}

test "frames a server must not send are refused" {
    var buf: [8]u8 = undefined;
    for ([_][]const u8{
        "\xc1\x01x", // a reserved bit
        "\x81\x81\x00\x00\x00\x00x", // masked
        "\x09\x00", // a ping in pieces
        "\x89\x7e\x00\x80", // a ping that is too long
        "\x8b\x00", // an unknown control frame
    }) |bytes| {
        var r = std.Io.Reader.fixed(bytes);
        var frames: FrameReader = .{};
        try t.expectError(error.InvalidWebSocketFrame, frames.next(&r, &buf));
    }
}

test "a written frame is masked and has the shortest length form" {
    var out: [70_100]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try writeFrame(&w, Opcode.text, .{ 1, 2, 3, 4 }, "hello");
    try t.expectEqualSlices(u8, &.{ 0x81, 0x85, 1, 2, 3, 4, 'h' ^ 1, 'e' ^ 2, 'l' ^ 3, 'l' ^ 4, 'o' ^ 1 }, w.buffered());

    const payload: [70_000]u8 = @splat('a');
    w = std.Io.Writer.fixed(&out);
    try writeFrame(&w, Opcode.text, @splat(0), payload[0..126]);
    try t.expectEqualSlices(u8, &.{ 0x81, 0xfe, 0, 126 }, w.buffered()[0..4]);
    w = std.Io.Writer.fixed(&out);
    try writeFrame(&w, Opcode.text, .{ 9, 9, 9, 9 }, &payload);
    try t.expectEqualSlices(u8, &.{ 0x81, 0xff, 0, 0, 0, 0, 0, 1, 0x11, 0x70 }, w.buffered()[0..10]);
    try t.expectEqual(@as(usize, 14 + payload.len), w.buffered().len);
    for (w.buffered()[14..]) |byte| try t.expectEqual(@as(u8, 'a' ^ 9), byte);
}

const TestServer = struct {
    server: std.Io.net.Server,
    thread: std.Thread = undefined,

    /// Says nothing after accepting, like a port something else listens on.
    fn silent(self: *TestServer) void {
        const stream = self.server.accept(app_io.io()) catch return;
        defer stream.close(app_io.io());
        var buf: [64]u8 = undefined;
        var r = stream.reader(app_io.io(), &buf);
        // Until the other side gives up.
        while (true) _ = r.interface.takeByte() catch return;
    }

    /// Upgrades, sends one message back in upper case, then waits for the end.
    fn echo(self: *TestServer) void {
        self.echoFallible() catch {};
    }

    fn echoFallible(self: *TestServer) !void {
        const io = app_io.io();
        const stream = try self.server.accept(io);
        defer stream.close(io);
        var read_buf: [1024]u8 = undefined;
        var write_buf: [1024]u8 = undefined;
        var r = stream.reader(io, &read_buf);
        var w = stream.writer(io, &write_buf);
        var line_buf: [512]u8 = undefined;
        var key: [24]u8 = undefined;
        while (true) {
            const line = try readLine(&r.interface, &line_buf);
            if (line.len == 0) break;
            const prefix = "Sec-WebSocket-Key: ";
            if (std.mem.startsWith(u8, line, prefix)) @memcpy(&key, line[prefix.len..][0..24]);
        }
        try w.interface.print("HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{&acceptValue(&key)});
        try w.interface.flush();

        const head = (try r.interface.takeArray(6)).*;
        const len = head[1] & 0x7f;
        var body: [125]u8 = undefined;
        try r.interface.readSliceAll(body[0..len]);
        for (body[0..len], 0..) |*byte, i| byte.* = std.ascii.toUpper(byte.* ^ head[2 + i % 4]);
        try w.interface.writeAll(&.{ 0x81, len });
        try w.interface.writeAll(body[0..len]);
        try w.interface.flush();
        while (true) _ = r.interface.takeByte() catch return;
    }

    fn start(self: *TestServer, comptime role: fn (*TestServer) void) !Endpoint {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try addr.listen(app_io.io(), .{});
        self.thread = try std.Thread.spawn(.{}, role, .{self});
        return .{ .secure = false, .host = "127.0.0.1", .port = self.server.socket.address.getPort(), .object_name = "/ws/controller?session=k" };
    }

    fn stop(self: *TestServer) void {
        self.thread.join();
        self.server.deinit(app_io.io());
    }
};

test "a message goes out and one comes back; closing ends a receive in progress" {
    var server: TestServer = .{ .server = undefined };
    const endpoint = try server.start(TestServer.echo);
    defer server.stop();

    var status: u16 = 99;
    var handles = try connectReportingStatus(t.allocator, endpoint, &status);
    try t.expectEqual(@as(u16, 101), status);
    try t.expect(sendUtf8(handles.websocket.?, "hello"));
    var buf: [64]u8 = undefined;
    const got = try receive(handles.websocket.?, &buf);
    try t.expectEqualStrings("HELLO", buf[0..got.bytes_read]);
    try t.expectEqual(BufferType.utf8_message, got.buffer_type);

    const Waiting = struct {
        ended: bool = false,
        fn run(self: *@This(), websocket: WebSocketHandle) void {
            var scratch: [64]u8 = undefined;
            const result = receive(websocket, &scratch) catch {
                self.ended = true;
                return;
            };
            self.ended = result.buffer_type == .close;
        }
    };
    var waiting: Waiting = .{};
    const thread = try std.Thread.spawn(.{}, Waiting.run, .{ &waiting, handles.websocket.? });
    app_io.sleep(20 * std.time.ns_per_ms);
    handles.close();
    thread.join();
    handles.close();
    try t.expect(waiting.ended);
    try t.expect(handles.websocket == null);
}

test "a server that never answers is given up on" {
    var server: TestServer = .{ .server = undefined };
    const endpoint = try server.start(TestServer.silent);
    var status: u16 = 99;
    try t.expectError(error.RemoteTransportTimedOut, connectWithin(endpoint, &status, 50));
    try t.expectEqual(@as(u16, 0), status);
    // The abandoned attempt still holds its connection. It ends with the
    // server's side of it, which a test cannot wait for: leave both be.
    server.thread.detach();
}

test "nobody listening is an error without an HTTP status" {
    var status: u16 = 99;
    try t.expect(std.meta.isError(connectReportingStatus(t.allocator, .{ .secure = false, .host = "127.0.0.1", .port = 1, .object_name = "/" }, &status)));
    try t.expectEqual(@as(u16, 0), status);
}
