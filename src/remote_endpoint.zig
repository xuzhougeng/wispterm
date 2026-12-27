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
    /// Value of the `Authorization` header; empty when the relay has no key.
    authorization: []u8,

    pub fn deinit(self: *Endpoint, allocator: std.mem.Allocator) void {
        allocator.free(self.host);
        allocator.free(self.object_name);
        std.crypto.secureZero(u8, self.authorization);
        allocator.free(self.authorization);
    }
};

/// A session on a relay, and what the relay wants to see before it lets
/// anybody at one.
pub const Address = struct {
    /// `http(s)://` or `ws(s)://`, optionally with a base path.
    server_url: []const u8,
    session_key: []const u8,
    /// `RELAY_KEY` of the relay; empty when it has none.
    relay_key: []const u8 = "",
};

/// Matches `RELAY_KEY_MAX_LEN` in `remote/src/server/relay_key.ts`.
pub const max_relay_key_len: usize = 256;

/// Whether `key` can be a relay key: something that fits on a config line and
/// in an HTTP header. How long it has to be is up to the relay.
pub fn validRelayKey(key: []const u8) bool {
    if (key.len == 0 or key.len > max_relay_key_len) return false;
    for (key) |ch| if (ch <= ' ' or ch >= 0x7f or ch == '"') return false;
    return true;
}

pub const BuildError = error{ OutOfMemory, InvalidUrl, MissingHost, UnsupportedScheme, InvalidRelayKey };

/// The endpoint of `role` for the session at `address`. Caller owns the
/// result.
pub fn build(
    allocator: std.mem.Allocator,
    address: Address,
    role: Role,
    device_name: ?[]const u8,
) BuildError!Endpoint {
    if (address.relay_key.len != 0 and !validRelayKey(address.relay_key)) return error.InvalidRelayKey;
    const uri = std.Uri.parse(address.server_url) catch return error.InvalidUrl;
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
    try appendQueryEscaped(&object, allocator, address.session_key);
    if (device_name) |device| {
        if (device.len > 0) {
            try object.appendSlice(allocator, "&device=");
            try appendQueryEscaped(&object, allocator, device);
        }
    }

    // In a header, not in the query: proxies log addresses.
    const authorization = if (address.relay_key.len == 0)
        try allocator.alloc(u8, 0)
    else
        try std.mem.concat(allocator, u8, &.{ "Bearer ", address.relay_key });
    errdefer allocator.free(authorization);

    return .{
        .secure = secure,
        .host = owned_host,
        .port = port,
        .object_name = try object.toOwnedSlice(allocator),
        .authorization = authorization,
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

    var endpoint = try build(t.allocator, .{ .server_url = "https://remote.example.com", .session_key = key }, .wispterm, "workstation");
    defer endpoint.deinit(t.allocator);

    try t.expect(endpoint.secure);
    try t.expectEqualStrings("remote.example.com", endpoint.host);
    try t.expectEqual(@as(u16, 443), endpoint.port);
    try t.expectEqualStrings("/ws/wispterm?session=0123456789abcdef0123456789abcdef&device=workstation", endpoint.object_name);
}

test "build gives a controller its own route and escapes what goes into the query" {
    var endpoint = try build(t.allocator, .{ .server_url = "http://127.0.0.1:8787/relay/", .session_key = "Work Station&x=1" }, .controller, "laptop b");
    defer endpoint.deinit(t.allocator);

    try t.expect(!endpoint.secure);
    try t.expectEqualStrings("127.0.0.1", endpoint.host);
    try t.expectEqual(@as(u16, 8787), endpoint.port);
    try t.expectEqualStrings("/relay/ws/controller?session=Work%20Station%26x%3D1&device=laptop%20b", endpoint.object_name);
}

test "build leaves the device out when there is none" {
    var endpoint = try build(t.allocator, .{ .server_url = "ws://relay.test", .session_key = "k" }, .controller, null);
    defer endpoint.deinit(t.allocator);
    try t.expectEqual(@as(u16, 80), endpoint.port);
    try t.expectEqualStrings("/ws/controller?session=k", endpoint.object_name);

    var empty = try build(t.allocator, .{ .server_url = "wss://relay.test", .session_key = "k" }, .controller, "");
    defer empty.deinit(t.allocator);
    try t.expectEqual(@as(u16, 443), empty.port);
    try t.expectEqualStrings("/ws/controller?session=k", empty.object_name);
}

test "build refuses a URL it cannot dial" {
    try t.expectError(error.UnsupportedScheme, build(t.allocator, .{ .server_url = "ftp://relay.test", .session_key = "k" }, .controller, null));
    try t.expectError(error.MissingHost, build(t.allocator, .{ .server_url = "https:relay.test", .session_key = "k" }, .controller, null));
    try t.expectError(error.InvalidUrl, build(t.allocator, .{ .server_url = "not a url", .session_key = "k" }, .controller, null));
}

test "the relay key goes into the header, and nowhere else" {
    var endpoint = try build(t.allocator, .{ .server_url = "https://relay.test", .session_key = "k", .relay_key = "s3cret#key" }, .controller, null);
    defer endpoint.deinit(t.allocator);
    try t.expectEqualStrings("Bearer s3cret#key", endpoint.authorization);
    try t.expectEqualStrings("/ws/controller?session=k", endpoint.object_name);

    var open = try build(t.allocator, .{ .server_url = "https://relay.test", .session_key = "k" }, .controller, null);
    defer open.deinit(t.allocator);
    try t.expectEqualStrings("", open.authorization);

    // One that would end the header line, above all.
    for ([_][]const u8{ "a\r\nX-Other: b", "two words", "quo\"te", "口令", &@as([max_relay_key_len + 1]u8, @splat('k')) }) |bad| {
        try t.expectError(error.InvalidRelayKey, build(t.allocator, .{ .server_url = "https://relay.test", .session_key = "k", .relay_key = bad }, .controller, null));
    }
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
