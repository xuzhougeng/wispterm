//! Paired devices for ctl-over-relay: who may control this WispTerm
//! (`accept`) and which WispTerms this one can control (`targets`), with the
//! pairing key of each. Kept in `<config-dir>/agent-control-peers.json` with
//! owner-only (0600) permissions, like the loopback discovery file.
//! Spec: docs/protocols/device-control.md
//!
//! A pairing string carries one pairing from the host that created it to the
//! controller: `wispctl1.<base64url(JSON)>`. It contains the pairing key, so
//! it is a password and must travel over a channel the user trusts.
//!
//! The file is strict: one malformed entry fails the whole read. A pairing
//! file that only half loads must not be written back over the original.
const std = @import("std");
const builtin = @import("builtin");
const app_io = @import("../runtime.zig");
const protocol = @import("protocol.zig");
const remote_crypto = @import("remote_crypto.zig");
const platform_dirs = @import("../platform/dirs.zig");
const platform_atomic_file = @import("../platform/atomic_file.zig");

pub const basename = "agent-control-peers.json";
pub const FILE_VERSION: u32 = 1;
pub const pairing_prefix = "wispctl1.";

pub const max_name_len: usize = 64;
const MAX_FILE_BYTES = 256 * 1024;
const MAX_PAIRING_BYTES = 4096;

const Key = remote_crypto.Key;

/// A device allowed to control this WispTerm.
pub const Accept = struct {
    name: []const u8,
    key: Key,
    /// What this device may do. The global `agent-control-remote` setting caps
    /// it (`protocol.Access.min`).
    access: protocol.Access,
};

/// A device this WispTerm can control.
pub const Target = struct {
    name: []const u8,
    /// Relay base URL, as in `remote-server-url`.
    server_url: []const u8,
    /// The target's effective `remote-session-key`.
    session_key: []const u8,
    /// The relay's own key (`remote-relay-key`); "" for a relay without one.
    relay_key: []const u8 = "",
    key: Key,
};

pub const Error = error{
    OutOfMemory,
    /// Not the JSON shape this module writes.
    InvalidPeers,
    /// Written by a newer WispTerm.
    UnsupportedVersion,
    InvalidName,
};

/// The pairing file in memory. Strings are owned by `arena`; `deinit` wipes
/// the keys before it frees them.
pub const Peers = struct {
    arena: std.heap.ArenaAllocator,
    accept: std.ArrayListUnmanaged(Accept) = .empty,
    targets: std.ArrayListUnmanaged(Target) = .empty,

    pub fn init(allocator: std.mem.Allocator) Peers {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Peers) void {
        for (self.accept.items) |*entry| remote_crypto.wipe(&entry.key);
        for (self.targets.items) |*entry| remote_crypto.wipe(&entry.key);
        self.arena.deinit();
    }

    /// The paired controller whose key has this id (the `keyId` of `ctl-open`).
    pub fn findAccept(self: *const Peers, key_id: remote_crypto.KeyId) ?*const Accept {
        for (self.accept.items) |*entry| {
            if (std.mem.eql(u8, &remote_crypto.keyId(entry.key), &key_id)) return entry;
        }
        return null;
    }

    /// The target called `name` (`wisptermctl --remote <name>`).
    pub fn findTarget(self: *const Peers, name: []const u8) ?*const Target {
        for (self.targets.items) |*entry| {
            if (nameEql(entry.name, name)) return entry;
        }
        return null;
    }

    /// Add a controller, replacing one of the same name (a re-pairing).
    pub fn putAccept(self: *Peers, entry: Accept) Error!void {
        if (!validName(entry.name)) return error.InvalidName;
        const a = self.arena.allocator();
        const owned: Accept = .{ .name = try a.dupe(u8, entry.name), .key = entry.key, .access = entry.access };
        for (self.accept.items) |*existing| {
            if (nameEql(existing.name, entry.name)) {
                remote_crypto.wipe(&existing.key);
                existing.* = owned;
                return;
            }
        }
        try self.accept.append(a, owned);
    }

    /// Add a target, replacing one of the same name.
    pub fn putTarget(self: *Peers, entry: Target) Error!void {
        if (!validName(entry.name)) return error.InvalidName;
        if (entry.server_url.len == 0 or entry.session_key.len == 0) return error.InvalidPeers;
        const a = self.arena.allocator();
        const owned: Target = .{
            .name = try a.dupe(u8, entry.name),
            .server_url = try a.dupe(u8, entry.server_url),
            .session_key = try a.dupe(u8, entry.session_key),
            .relay_key = try a.dupe(u8, entry.relay_key),
            .key = entry.key,
        };
        for (self.targets.items) |*existing| {
            if (nameEql(existing.name, entry.name)) {
                remote_crypto.wipe(&existing.key);
                existing.* = owned;
                return;
            }
        }
        try self.targets.append(a, owned);
    }

    /// Unpair a controller. Returns false if there was none of that name.
    pub fn removeAccept(self: *Peers, name: []const u8) bool {
        for (self.accept.items, 0..) |*entry, i| {
            if (!nameEql(entry.name, name)) continue;
            remote_crypto.wipe(&entry.key);
            _ = self.accept.orderedRemove(i);
            return true;
        }
        return false;
    }

    pub fn removeTarget(self: *Peers, name: []const u8) bool {
        for (self.targets.items, 0..) |*entry, i| {
            if (!nameEql(entry.name, name)) continue;
            remote_crypto.wipe(&entry.key);
            _ = self.targets.orderedRemove(i);
            return true;
        }
        return false;
    }
};

/// A device name: what the user types after `--remote` and sees in Settings.
/// Any text of 1..64 bytes without control characters.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_len) return false;
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |c| {
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

/// Names match without regard to ASCII case, so `--remote WS-A` finds `ws-a`.
fn nameEql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

// ---- file format -----------------------------------------------------------

/// A test that did not point the config directory at a temp dir has no pairing
/// file, so it can never open the developer's own.
fn withoutFileInTest() bool {
    return builtin.is_test and !platform_dirs.hasTestConfigDirOverride();
}

pub fn filePath(allocator: std.mem.Allocator) ![]const u8 {
    if (withoutFileInTest()) return error.NoConfigPath;
    return platform_dirs.pathInConfigDir(allocator, basename);
}

/// Serialize, one entry per line so the file can be read and edited by hand.
/// `keyId` is written for the reader's benefit only: `parse` derives it from
/// `key`. Caller frees (and should wipe: it contains the keys).
pub fn encode(allocator: std.mem.Allocator, peers: *const Peers) error{OutOfMemory}![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{{\n  \"version\": {d},\n  \"accept\": [", .{FILE_VERSION});
    for (peers.accept.items, 0..) |entry, i| {
        try out.appendSlice(allocator, if (i == 0) "\n    {\"name\": " else ",\n    {\"name\": ");
        try appendJsonString(allocator, &out, entry.name);
        try out.print(allocator, ", \"keyId\": \"{s}\", \"key\": \"", .{remote_crypto.keyId(entry.key)});
        try appendKey(allocator, &out, entry.key);
        try out.print(allocator, "\", \"access\": \"{s}\"}}", .{entry.access.label()});
    }
    try out.appendSlice(allocator, if (peers.accept.items.len == 0) "],\n  \"targets\": [" else "\n  ],\n  \"targets\": [");
    for (peers.targets.items, 0..) |entry, i| {
        try out.appendSlice(allocator, if (i == 0) "\n    {\"name\": " else ",\n    {\"name\": ");
        try appendJsonString(allocator, &out, entry.name);
        try out.appendSlice(allocator, ", \"serverUrl\": ");
        try appendJsonString(allocator, &out, entry.server_url);
        try out.appendSlice(allocator, ", \"sessionKey\": ");
        try appendJsonString(allocator, &out, entry.session_key);
        if (entry.relay_key.len != 0) {
            try out.appendSlice(allocator, ", \"relayKey\": ");
            try appendJsonString(allocator, &out, entry.relay_key);
        }
        try out.appendSlice(allocator, ", \"key\": \"");
        try appendKey(allocator, &out, entry.key);
        try out.appendSlice(allocator, "\"}");
    }
    try out.appendSlice(allocator, if (peers.targets.items.len == 0) "]\n}\n" else "\n  ]\n}\n");
    return out.toOwnedSlice(allocator);
}

/// Parse file content. Caller owns the result (`deinit`).
pub fn parse(allocator: std.mem.Allocator, content: []const u8) Error!Peers {
    var peers = Peers.init(allocator);
    errdefer peers.deinit();

    // The JSON tree is scratch, freed on return: only validated entries are
    // copied into `peers`.
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), content, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPeers,
    };
    if (value != .object) return error.InvalidPeers;
    const root = value.object;

    const version = root.get("version") orelse return error.InvalidPeers;
    if (version != .integer) return error.InvalidPeers;
    if (version.integer != FILE_VERSION) return error.UnsupportedVersion;

    if (root.get("accept")) |list| {
        if (list != .array) return error.InvalidPeers;
        for (list.array.items) |item| {
            if (item != .object) return error.InvalidPeers;
            const obj = item.object;
            const access = protocol.Access.parse(stringField(obj, "access") orelse return error.InvalidPeers) orelse
                return error.InvalidPeers;
            const name = stringField(obj, "name") orelse return error.InvalidPeers;
            if (findByName(Accept, peers.accept.items, name)) return error.InvalidPeers;
            peers.putAccept(.{ .name = name, .key = try keyField(obj), .access = access }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidPeers,
            };
        }
    }
    if (root.get("targets")) |list| {
        if (list != .array) return error.InvalidPeers;
        for (list.array.items) |item| {
            if (item != .object) return error.InvalidPeers;
            const obj = item.object;
            const name = stringField(obj, "name") orelse return error.InvalidPeers;
            if (findByName(Target, peers.targets.items, name)) return error.InvalidPeers;
            peers.putTarget(.{
                .name = name,
                .server_url = stringField(obj, "serverUrl") orelse return error.InvalidPeers,
                .session_key = stringField(obj, "sessionKey") orelse return error.InvalidPeers,
                .relay_key = stringField(obj, "relayKey") orelse "",
                .key = try keyField(obj),
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidPeers,
            };
        }
    }
    return peers;
}

fn findByName(comptime T: type, items: []const T, name: []const u8) bool {
    for (items) |entry| {
        if (nameEql(entry.name, name)) return true;
    }
    return false;
}

/// Read the pairing file. An absent file is an empty pairing list.
pub fn read(allocator: std.mem.Allocator) !Peers {
    if (withoutFileInTest()) return Peers.init(allocator);
    const path = try filePath(allocator);
    defer allocator.free(path);
    const content = std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, allocator, .limited(MAX_FILE_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return Peers.init(allocator),
        else => return err,
    };
    defer {
        std.crypto.secureZero(u8, content);
        allocator.free(content);
    }
    return parse(allocator, content);
}

/// Replace the pairing file (owner-only permissions; the previous file stays
/// intact if the write fails part-way).
pub fn write(allocator: std.mem.Allocator, peers: *const Peers) !void {
    const path = try filePath(allocator);
    defer allocator.free(path);
    const body = try encode(allocator, peers);
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    try platform_atomic_file.writeFileReplaceSafeWithOptions(path, body, .{
        .mode = 0o600,
    });
}

// ---- pairing string --------------------------------------------------------

/// What a host hands to a controller.
pub const Pairing = struct {
    server_url: []const u8,
    session_key: []const u8,
    /// The relay's own key; "" for a relay without one.
    relay_key: []const u8 = "",
    key: Key,
    /// The host's own device name: the default name of the new target.
    device_name: []const u8,
};

pub const PairingError = error{
    OutOfMemory,
    /// Does not start with `wispctl1.`: something else was pasted.
    NotPairingString,
    /// Has the prefix but does not decode to a pairing.
    InvalidPairing,
};

/// Build the pairing string. Caller frees (and should wipe: it contains the
/// key).
pub fn encodePairing(allocator: std.mem.Allocator, pairing: Pairing) PairingError![]u8 {
    if (pairing.server_url.len == 0 or pairing.session_key.len == 0 or !validName(pairing.device_name))
        return error.InvalidPairing;

    var json: std.ArrayListUnmanaged(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, json.allocatedSlice());
        json.deinit(allocator);
    }
    try json.appendSlice(allocator, "{\"u\":");
    try appendJsonString(allocator, &json, pairing.server_url);
    try json.appendSlice(allocator, ",\"s\":");
    try appendJsonString(allocator, &json, pairing.session_key);
    if (pairing.relay_key.len != 0) {
        // Skipped by a version that does not know it.
        try json.appendSlice(allocator, ",\"r\":");
        try appendJsonString(allocator, &json, pairing.relay_key);
    }
    try json.appendSlice(allocator, ",\"k\":\"");
    try appendKey(allocator, &json, pairing.key);
    try json.appendSlice(allocator, "\",\"n\":");
    try appendJsonString(allocator, &json, pairing.device_name);
    try json.append(allocator, '}');

    const encoder = std.base64.url_safe_no_pad.Encoder;
    const out = try allocator.alloc(u8, pairing_prefix.len + encoder.calcSize(json.items.len));
    @memcpy(out[0..pairing_prefix.len], pairing_prefix);
    _ = encoder.encode(out[pairing_prefix.len..], json.items);
    return out;
}

/// A decoded pairing string. Strings live in `arena`; `deinit` wipes the key.
pub const ParsedPairing = struct {
    arena: std.heap.ArenaAllocator,
    value: Pairing,

    pub fn deinit(self: *ParsedPairing) void {
        remote_crypto.wipe(&self.value.key);
        self.arena.deinit();
    }
};

/// Decode a pasted pairing string (surrounding whitespace is ignored).
pub fn parsePairing(allocator: std.mem.Allocator, text: []const u8) PairingError!ParsedPairing {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, pairing_prefix)) return error.NotPairingString;
    const body = trimmed[pairing_prefix.len..];
    if (body.len == 0 or body.len > MAX_PAIRING_BYTES) return error.InvalidPairing;

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const decoder = std.base64.url_safe_no_pad.Decoder;
    const json_len = decoder.calcSizeForSlice(body) catch return error.InvalidPairing;
    const json = try allocator.alloc(u8, json_len);
    defer {
        std.crypto.secureZero(u8, json);
        allocator.free(json);
    }
    decoder.decode(json, body) catch return error.InvalidPairing;

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPairing,
    };
    if (value != .object) return error.InvalidPairing;
    const obj = value.object;

    const server_url = stringField(obj, "u") orelse return error.InvalidPairing;
    const session_key = stringField(obj, "s") orelse return error.InvalidPairing;
    const device_name = stringField(obj, "n") orelse return error.InvalidPairing;
    if (server_url.len == 0 or session_key.len == 0 or !validName(device_name)) return error.InvalidPairing;
    const key = decodeKey(stringField(obj, "k") orelse return error.InvalidPairing) orelse return error.InvalidPairing;

    // Built before the arena is copied into the result: a copy taken first
    // would not own what is allocated after it.
    const pairing: Pairing = .{
        .server_url = try a.dupe(u8, server_url),
        .session_key = try a.dupe(u8, session_key),
        .relay_key = try a.dupe(u8, stringField(obj, "r") orelse ""),
        .key = key,
        .device_name = try a.dupe(u8, device_name),
    };
    return .{ .arena = arena, .value = pairing };
}

// ---- helpers ---------------------------------------------------------------

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn keyField(obj: std.json.ObjectMap) Error!Key {
    return decodeKey(stringField(obj, "key") orelse return error.InvalidPeers) orelse error.InvalidPeers;
}

/// Standard base64 of exactly 32 bytes.
fn decodeKey(text: []const u8) ?Key {
    const decoder = std.base64.standard.Decoder;
    const len = decoder.calcSizeForSlice(text) catch return null;
    if (len != remote_crypto.KEY_LEN) return null;
    var key: Key = undefined;
    decoder.decode(&key, text) catch return null;
    return key;
}

fn appendKey(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), key: Key) error{OutOfMemory}!void {
    const encoder = std.base64.standard.Encoder;
    var buf: [encoder.calcSize(remote_crypto.KEY_LEN)]u8 = undefined;
    try out.appendSlice(allocator, encoder.encode(&buf, &key));
    std.crypto.secureZero(u8, &buf);
}

fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) error{OutOfMemory}!void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .string = s }, .{});
    defer allocator.free(encoded);
    try out.appendSlice(allocator, encoded);
}

// ---- tests ----
const t = std.testing;

fn testKey(seed: u8) Key {
    var key: Key = undefined;
    for (&key, 0..) |*b, i| b.* = seed +% @as(u8, @intCast(i));
    return key;
}

test "encode then parse keeps both lists" {
    var peers = Peers.init(t.allocator);
    defer peers.deinit();
    try peers.putAccept(.{ .name = "laptop-b", .key = testKey(1), .access = .write });
    try peers.putAccept(.{ .name = "平板 \"quoted\"", .key = testKey(2), .access = .read });
    try peers.putTarget(.{ .name = "ws-a", .server_url = "https://remote.example.com", .session_key = "Workstation", .relay_key = "relay-key", .key = testKey(3) });

    const body = try encode(t.allocator, &peers);
    defer t.allocator.free(body);

    var got = try parse(t.allocator, body);
    defer got.deinit();
    try t.expectEqual(@as(usize, 2), got.accept.items.len);
    try t.expectEqualStrings("laptop-b", got.accept.items[0].name);
    try t.expectEqualSlices(u8, &testKey(1), &got.accept.items[0].key);
    try t.expectEqual(protocol.Access.write, got.accept.items[0].access);
    try t.expectEqualStrings("平板 \"quoted\"", got.accept.items[1].name);
    try t.expectEqual(protocol.Access.read, got.accept.items[1].access);
    try t.expectEqual(@as(usize, 1), got.targets.items.len);
    try t.expectEqualStrings("ws-a", got.targets.items[0].name);
    try t.expectEqualStrings("https://remote.example.com", got.targets.items[0].server_url);
    try t.expectEqualStrings("relay-key", got.targets.items[0].relay_key);
    try t.expectEqualStrings("Workstation", got.targets.items[0].session_key);
    try t.expectEqualSlices(u8, &testKey(3), &got.targets.items[0].key);
}

test "an empty pairing list encodes to a small valid file" {
    var peers = Peers.init(t.allocator);
    defer peers.deinit();
    const body = try encode(t.allocator, &peers);
    defer t.allocator.free(body);
    try t.expectEqualStrings("{\n  \"version\": 1,\n  \"accept\": [],\n  \"targets\": []\n}\n", body);
    var got = try parse(t.allocator, body);
    defer got.deinit();
    try t.expectEqual(@as(usize, 0), got.accept.items.len);
    try t.expectEqual(@as(usize, 0), got.targets.items.len);
}

test "a hand-written file parses; keyId is derived from the key, not trusted" {
    const body =
        \\{ "version": 1,
        \\  "targets": [ { "name": "ws-a", "serverUrl": "http://127.0.0.1:8787",
        \\                 "sessionKey": "dev", "key": "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=" } ],
        \\  "accept": [ { "name": "b", "keyId": "ffffffffffffffff", "access": "read",
        \\               "key": "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=" } ] }
    ;
    var peers = try parse(t.allocator, body);
    defer peers.deinit();
    try t.expectEqualSlices(u8, &testKey(0), &peers.targets.items[0].key);
    // Looked up by the real id of the key ...
    try t.expect(peers.findAccept(remote_crypto.keyId(testKey(0))) != null);
    // ... not by the stale one in the file.
    try t.expect(peers.findAccept("ffffffffffffffff".*) == null);
}

test "find, replace and remove go by name without regard to ASCII case" {
    var peers = Peers.init(t.allocator);
    defer peers.deinit();
    try peers.putAccept(.{ .name = "Laptop", .key = testKey(1), .access = .read });
    try peers.putTarget(.{ .name = "WS-A", .server_url = "https://r", .session_key = "k", .key = testKey(2) });

    try t.expectEqualStrings("WS-A", peers.findTarget("ws-a").?.name);
    try t.expect(peers.findTarget("ws-b") == null);
    try t.expectEqualStrings("Laptop", peers.findAccept(remote_crypto.keyId(testKey(1))).?.name);
    try t.expect(peers.findAccept(remote_crypto.keyId(testKey(9))) == null);

    // Re-pairing under the same name replaces the key and the grant.
    try peers.putAccept(.{ .name = "laptop", .key = testKey(5), .access = .write });
    try t.expectEqual(@as(usize, 1), peers.accept.items.len);
    try t.expect(peers.findAccept(remote_crypto.keyId(testKey(1))) == null);
    try t.expectEqual(protocol.Access.write, peers.findAccept(remote_crypto.keyId(testKey(5))).?.access);
    try peers.putTarget(.{ .name = "ws-a", .server_url = "https://r2", .session_key = "k2", .key = testKey(6) });
    try t.expectEqual(@as(usize, 1), peers.targets.items.len);
    try t.expectEqualStrings("https://r2", peers.findTarget("WS-A").?.server_url);

    try t.expect(peers.removeAccept("LAPTOP"));
    try t.expect(!peers.removeAccept("laptop"));
    try t.expect(peers.removeTarget("ws-a"));
    try t.expect(!peers.removeTarget("ws-a"));
    try t.expectEqual(@as(usize, 0), peers.accept.items.len);
    try t.expectEqual(@as(usize, 0), peers.targets.items.len);
}

test "names: 1..64 bytes of text without control characters" {
    try t.expect(validName("ws-a"));
    try t.expect(validName("办公室 工作站"));
    try t.expect(validName(&@as([max_name_len]u8, @splat('a'))));
    try t.expect(!validName(""));
    try t.expect(!validName(&@as([max_name_len + 1]u8, @splat('a'))));
    try t.expect(!validName("two\nlines"));
    try t.expect(!validName("tab\there"));
    try t.expect(!validName("\xff\xfe"));

    var peers = Peers.init(t.allocator);
    defer peers.deinit();
    try t.expectError(error.InvalidName, peers.putAccept(.{ .name = "", .key = testKey(1), .access = .read }));
    try t.expectError(error.InvalidName, peers.putTarget(.{ .name = "a\x00b", .server_url = "https://r", .session_key = "k", .key = testKey(1) }));
    try t.expectError(error.InvalidPeers, peers.putTarget(.{ .name = "a", .server_url = "", .session_key = "k", .key = testKey(1) }));
    try t.expectError(error.InvalidPeers, peers.putTarget(.{ .name = "a", .server_url = "https://r", .session_key = "", .key = testKey(1) }));
}

test "parse is strict: one bad entry fails the whole file" {
    const key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=";
    const bad = [_][]const u8{
        "",
        "[]",
        "{}",
        "{\"version\":\"1\"}",
        "{\"version\":1,\"accept\":{}}",
        "{\"version\":1,\"targets\":[7]}",
        // accept: missing / unknown access, short key, bad name, duplicate name
        "{\"version\":1,\"accept\":[{\"name\":\"b\",\"key\":\"" ++ key ++ "\"}]}",
        "{\"version\":1,\"accept\":[{\"name\":\"b\",\"key\":\"" ++ key ++ "\",\"access\":\"admin\"}]}",
        "{\"version\":1,\"accept\":[{\"name\":\"b\",\"key\":\"AAEC\",\"access\":\"read\"}]}",
        "{\"version\":1,\"accept\":[{\"name\":\"b\",\"key\":\"not base64!\",\"access\":\"read\"}]}",
        "{\"version\":1,\"accept\":[{\"name\":\"\",\"key\":\"" ++ key ++ "\",\"access\":\"read\"}]}",
        "{\"version\":1,\"accept\":[{\"key\":\"" ++ key ++ "\",\"access\":\"read\"}]}",
        "{\"version\":1,\"accept\":[{\"name\":\"b\",\"key\":\"" ++ key ++ "\",\"access\":\"read\"},{\"name\":\"B\",\"key\":\"" ++ key ++ "\",\"access\":\"write\"}]}",
        // targets: missing url / session key / key
        "{\"version\":1,\"targets\":[{\"name\":\"a\",\"sessionKey\":\"k\",\"key\":\"" ++ key ++ "\"}]}",
        "{\"version\":1,\"targets\":[{\"name\":\"a\",\"serverUrl\":\"https://r\",\"key\":\"" ++ key ++ "\"}]}",
        "{\"version\":1,\"targets\":[{\"name\":\"a\",\"serverUrl\":\"https://r\",\"sessionKey\":\"k\"}]}",
        "{\"version\":1,\"targets\":[{\"name\":\"a\",\"serverUrl\":\"\",\"sessionKey\":\"k\",\"key\":\"" ++ key ++ "\"}]}",
    };
    for (bad) |content| {
        if (parse(t.allocator, content)) |parsed| {
            var p = parsed;
            p.deinit();
            std.debug.print("accepted: {s}\n", .{content});
            return error.TestUnexpectedResult;
        } else |err| {
            try t.expectEqual(Error.InvalidPeers, err);
        }
    }
    try t.expectError(error.UnsupportedVersion, parse(t.allocator, "{\"version\":2,\"accept\":[],\"targets\":[]}"));
}

test "pairing string round-trips and tolerates surrounding whitespace" {
    const text = try encodePairing(t.allocator, .{
        .server_url = "https://remote.example.com/base",
        .session_key = "Work station_1",
        .key = testKey(7),
        .device_name = "工作站 A",
    });
    defer t.allocator.free(text);
    try t.expect(std.mem.startsWith(u8, text, pairing_prefix));
    // One token: safe to paste anywhere.
    for (text) |c| try t.expect(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_');

    const pasted = try t.allocator.print("  {s}\r\n", .{text});
    defer t.allocator.free(pasted);
    var parsed = try parsePairing(t.allocator, pasted);
    defer parsed.deinit();
    try t.expectEqualStrings("https://remote.example.com/base", parsed.value.server_url);
    try t.expectEqualStrings("Work station_1", parsed.value.session_key);
    try t.expectEqualSlices(u8, &testKey(7), &parsed.value.key);
    try t.expectEqualStrings("工作站 A", parsed.value.device_name);
}

test "parsePairing tells a stray paste from a damaged pairing string" {
    try t.expectError(error.NotPairingString, parsePairing(t.allocator, ""));
    try t.expectError(error.NotPairingString, parsePairing(t.allocator, "https://remote.example.com"));
    try t.expectError(error.NotPairingString, parsePairing(t.allocator, "wispctl2.abcd"));

    const encoder = std.base64.url_safe_no_pad.Encoder;
    const bodies = [_][]const u8{
        "[]",
        "{}",
        "{\"u\":\"https://r\",\"s\":\"k\",\"n\":\"a\"}",
        "{\"u\":\"https://r\",\"s\":\"k\",\"k\":\"AAEC\",\"n\":\"a\"}",
        "{\"u\":\"\",\"s\":\"k\",\"k\":\"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=\",\"n\":\"a\"}",
        "{\"u\":\"https://r\",\"s\":\"\",\"k\":\"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=\",\"n\":\"a\"}",
        "{\"u\":\"https://r\",\"s\":\"k\",\"k\":\"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=\",\"n\":\"\"}",
    };
    for (bodies) |body| {
        var buf: [256]u8 = undefined;
        const text = try t.allocator.print("{s}{s}", .{ pairing_prefix, encoder.encode(&buf, body) });
        defer t.allocator.free(text);
        try t.expectError(error.InvalidPairing, parsePairing(t.allocator, text));
    }
    try t.expectError(error.InvalidPairing, parsePairing(t.allocator, "wispctl1."));
    try t.expectError(error.InvalidPairing, parsePairing(t.allocator, "wispctl1.not*base64"));
    try t.expectError(error.InvalidPairing, encodePairing(t.allocator, .{ .server_url = "", .session_key = "k", .key = testKey(1), .device_name = "a" }));
    try t.expectError(error.InvalidPairing, encodePairing(t.allocator, .{ .server_url = "https://r", .session_key = "k", .key = testKey(1), .device_name = "" }));
}

test "a pairing becomes a target on the controller and an accept entry on the host" {
    const key = remote_crypto.randomKey();

    // Host side.
    var host = Peers.init(t.allocator);
    defer host.deinit();
    try host.putAccept(.{ .name = "laptop-b", .key = key, .access = .read });
    const text = try encodePairing(t.allocator, .{ .server_url = "https://r", .session_key = "Workstation", .key = key, .device_name = "ws-a" });
    defer t.allocator.free(text);

    // Controller side.
    var pairing = try parsePairing(t.allocator, text);
    defer pairing.deinit();
    var controller = Peers.init(t.allocator);
    defer controller.deinit();
    try controller.putTarget(.{
        .name = pairing.value.device_name,
        .server_url = pairing.value.server_url,
        .session_key = pairing.value.session_key,
        .key = pairing.value.key,
    });

    // The controller's `ctl-open` names a key the host knows.
    const target = controller.findTarget("ws-a").?;
    const accepted = host.findAccept(remote_crypto.keyId(target.key)).?;
    try t.expectEqualStrings("laptop-b", accepted.name);
    try t.expectEqualSlices(u8, &target.key, &accepted.key);
}

test "without a redirected config dir a test has no pairing file" {
    try t.expectError(error.NoConfigPath, filePath(t.allocator));
    var none = try read(t.allocator);
    defer none.deinit();
    try t.expectEqual(@as(usize, 0), none.accept.items.len + none.targets.items.len);
}

test "write then read round-trips via a redirected config dir; an absent file is empty" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(app_io.io(), ".", t.allocator);
    defer t.allocator.free(dir_path);
    platform_dirs.setTestConfigDirForCurrentThread(dir_path);
    defer platform_dirs.clearTestConfigDirForCurrentThread();

    {
        var none = try read(t.allocator);
        defer none.deinit();
        try t.expectEqual(@as(usize, 0), none.accept.items.len);
        try t.expectEqual(@as(usize, 0), none.targets.items.len);
    }

    var peers = Peers.init(t.allocator);
    defer peers.deinit();
    try peers.putAccept(.{ .name = "laptop-b", .key = testKey(1), .access = .write });
    try peers.putTarget(.{ .name = "ws-a", .server_url = "https://r", .session_key = "k", .key = testKey(2) });
    try write(t.allocator, &peers);

    // Rewriting replaces the file rather than appending to it.
    try t.expect(peers.removeAccept("laptop-b"));
    try write(t.allocator, &peers);

    var got = try read(t.allocator);
    defer got.deinit();
    try t.expectEqual(@as(usize, 0), got.accept.items.len);
    try t.expectEqualStrings("ws-a", got.findTarget("ws-a").?.name);
    try t.expectEqualSlices(u8, &testKey(2), &got.targets.items[0].key);

    if (builtin.os.tag != .windows) {
        const path = try filePath(t.allocator);
        defer t.allocator.free(path);
        const stat = try std.Io.Dir.cwd().statFile(app_io.io(), path, .{});
        try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }
}
