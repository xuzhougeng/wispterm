//! What the relay's WebSocket clients share, whichever role they connect as:
//! turning a relay URL into the endpoint to dial, and putting a message that
//! arrived in several WebSocket fragments back together.
//!
//! Two clients use it: `remote_client.zig` (role `wispterm`, the instance the
//! browser console watches) and `ctl/remote_wire.zig` (role `controller`,
//! which drives the terminals of another machine).
//!
//! Pure: std only.

const std = @import("std");

/// The route a client connects on (`/ws/<role>`).
pub const Role = enum {
    wispterm,
    controller,

    fn route(self: Role) []const u8 {
        return switch (self) {
            .wispterm => "/ws/wispterm",
            .controller => "/ws/controller",
        };
    }
};

pub const Endpoint = struct {
    secure: bool,
    host: []u8,
    port: u16,
    /// Path and query of the WebSocket request.
    object_name: []u8,

    pub fn deinit(self: *Endpoint, allocator: std.mem.Allocator) void {
        allocator.free(self.host);
        allocator.free(self.object_name);
    }
};

pub const BuildError = error{ OutOfMemory, InvalidUrl, MissingHost, UnsupportedScheme };

/// The endpoint of `role` for the session `session_key` on the relay at
/// `server_url` (`http(s)://` or `ws(s)://`, optionally with a base path).
/// Caller owns the result.
pub fn build(
    allocator: std.mem.Allocator,
    server_url: []const u8,
    role: Role,
    session_key: []const u8,
    device_name: ?[]const u8,
) BuildError!Endpoint {
    const uri = std.Uri.parse(server_url) catch return error.InvalidUrl;
    const host_component = uri.host orelse return error.MissingHost;
    const host = host_component.percent_encoded;
    if (host.len == 0) return error.MissingHost;

    const secure = if (std.ascii.eqlIgnoreCase(uri.scheme, "https") or std.ascii.eqlIgnoreCase(uri.scheme, "wss"))
        true
    else if (std.ascii.eqlIgnoreCase(uri.scheme, "http") or std.ascii.eqlIgnoreCase(uri.scheme, "ws"))
        false
    else
        return error.UnsupportedScheme;

    const port: u16 = uri.port orelse if (secure) 443 else 80;
    const owned_host = try allocator.dupe(u8, host);
    errdefer allocator.free(owned_host);

    var object: std.ArrayListUnmanaged(u8) = .empty;
    errdefer object.deinit(allocator);

    const base_path = uri.path.percent_encoded;
    if (base_path.len > 1 and !std.mem.eql(u8, base_path, "/")) {
        try object.appendSlice(allocator, base_path);
        if (object.items[object.items.len - 1] == '/') {
            _ = object.pop();
        }
    }
    try object.appendSlice(allocator, role.route());
    try object.appendSlice(allocator, "?session=");
    try appendQueryEscaped(&object, allocator, session_key);
    if (device_name) |device| {
        if (device.len > 0) {
            try object.appendSlice(allocator, "&device=");
            try appendQueryEscaped(&object, allocator, device);
        }
    }

    return .{
        .secure = secure,
        .host = owned_host,
        .port = port,
        .object_name = try object.toOwnedSlice(allocator),
    };
}

fn appendQueryEscaped(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, value: []const u8) error{OutOfMemory}!void {
    const hex = "0123456789ABCDEF";
    for (value) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') {
            try out.append(allocator, ch);
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hex[ch >> 4]);
            try out.append(allocator, hex[ch & 0x0f]);
        }
    }
}

/// Collects the fragments of one WebSocket text message. The platform
/// transports hand a long message over in pieces of their own buffer size.
pub const MessageAssembler = struct {
    pending: std.ArrayListUnmanaged(u8) = .empty,
    /// A message longer than this is dropped whole.
    limit: usize,

    pub fn deinit(self: *MessageAssembler, allocator: std.mem.Allocator) void {
        self.pending.deinit(allocator);
    }

    /// Add one piece. Returns the whole message (caller frees) when `final`
    /// closes it, null while more is to come.
    pub fn push(
        self: *MessageAssembler,
        allocator: std.mem.Allocator,
        chunk: []const u8,
        final: bool,
    ) error{ OutOfMemory, MessageTooLarge }!?[]u8 {
        if (!final) {
            try self.append(allocator, chunk);
            return null;
        }
        if (self.pending.items.len == 0) {
            if (chunk.len > self.limit) return error.MessageTooLarge;
            return try allocator.dupe(u8, chunk);
        }
        try self.append(allocator, chunk);
        return try self.pending.toOwnedSlice(allocator);
    }

    fn append(self: *MessageAssembler, allocator: std.mem.Allocator, chunk: []const u8) error{ OutOfMemory, MessageTooLarge }!void {
        if (self.pending.items.len + chunk.len > self.limit) {
            self.pending.clearRetainingCapacity();
            return error.MessageTooLarge;
        }
        try self.pending.appendSlice(allocator, chunk);
    }
};

// ---- tests ----
const t = std.testing;

test "build maps a relay URL to the WispTerm websocket route" {
    const key = "0123456789abcdef0123456789abcdef";

    var endpoint = try build(t.allocator, "https://remote.example.com", .wispterm, key, "workstation");
    defer endpoint.deinit(t.allocator);

    try t.expect(endpoint.secure);
    try t.expectEqualStrings("remote.example.com", endpoint.host);
    try t.expectEqual(@as(u16, 443), endpoint.port);
    try t.expectEqualStrings("/ws/wispterm?session=0123456789abcdef0123456789abcdef&device=workstation", endpoint.object_name);
}

test "build gives a controller its own route and escapes what goes into the query" {
    var endpoint = try build(t.allocator, "http://127.0.0.1:8787/relay/", .controller, "Work Station&x=1", "laptop b");
    defer endpoint.deinit(t.allocator);

    try t.expect(!endpoint.secure);
    try t.expectEqualStrings("127.0.0.1", endpoint.host);
    try t.expectEqual(@as(u16, 8787), endpoint.port);
    try t.expectEqualStrings("/relay/ws/controller?session=Work%20Station%26x%3D1&device=laptop%20b", endpoint.object_name);
}

test "build leaves the device out when there is none" {
    var endpoint = try build(t.allocator, "ws://relay.test", .controller, "k", null);
    defer endpoint.deinit(t.allocator);
    try t.expectEqual(@as(u16, 80), endpoint.port);
    try t.expectEqualStrings("/ws/controller?session=k", endpoint.object_name);

    var empty = try build(t.allocator, "wss://relay.test", .controller, "k", "");
    defer empty.deinit(t.allocator);
    try t.expectEqual(@as(u16, 443), empty.port);
    try t.expectEqualStrings("/ws/controller?session=k", empty.object_name);
}

test "build refuses a URL it cannot dial" {
    try t.expectError(error.UnsupportedScheme, build(t.allocator, "ftp://relay.test", .controller, "k", null));
    try t.expectError(error.MissingHost, build(t.allocator, "https:relay.test", .controller, "k", null));
    try t.expectError(error.InvalidUrl, build(t.allocator, "not a url", .controller, "k", null));
}

test "fragments are reassembled into one message" {
    var assembler: MessageAssembler = .{ .limit = 1024 };
    defer assembler.deinit(t.allocator);

    const prefix = "{\"type\":\"input-bytes\",\"surfaceId\":\"aichat0000000000\",\"encoding\":\"hex\",\"data\":\"";
    const suffix = "68656c6c6f0d\"}";

    try t.expect((try assembler.push(t.allocator, prefix, false)) == null);
    const whole = (try assembler.push(t.allocator, suffix, true)).?;
    defer t.allocator.free(whole);
    try t.expectEqualStrings(prefix ++ suffix, whole);

    // The assembler is empty again: the next message stands alone.
    const next = (try assembler.push(t.allocator, "{}", true)).?;
    defer t.allocator.free(next);
    try t.expectEqualStrings("{}", next);
}

test "a message over the limit is dropped whole, and the next one is intact" {
    var assembler: MessageAssembler = .{ .limit = 8 };
    defer assembler.deinit(t.allocator);

    try t.expect((try assembler.push(t.allocator, "12345", false)) == null);
    try t.expectError(error.MessageTooLarge, assembler.push(t.allocator, "6789", false));
    // What was collected is gone, so the tail of the long message cannot be
    // mistaken for a message of its own prefix.
    const tail = (try assembler.push(t.allocator, "ab", true)).?;
    defer t.allocator.free(tail);
    try t.expectEqualStrings("ab", tail);

    try t.expectError(error.MessageTooLarge, assembler.push(t.allocator, "123456789", true));
}
