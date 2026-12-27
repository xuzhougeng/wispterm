//! What the pairing forms and the Settings device list do to the pairing
//! file: pair a controller, add a device from a pairing string, unpair, and
//! list. No UI in here, and the file is behind a `Store` so all of it runs in
//! the fast tests.
//! Spec: docs/protocols/device-control.md
const std = @import("std");
const protocol = @import("protocol.zig");
const peers_mod = @import("peers.zig");
const remote_crypto = @import("remote_crypto.zig");

/// Where the pairings are kept. Tests replace the file.
pub const Store = struct {
    ctx: ?*anyopaque = null,
    load_fn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror!peers_mod.Peers,
    save_fn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, peers: *const peers_mod.Peers) anyerror!void,

    fn load(self: Store, allocator: std.mem.Allocator) Error!peers_mod.Peers {
        return self.load_fn(self.ctx, allocator) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StoreUnreadable,
        };
    }

    fn save(self: Store, allocator: std.mem.Allocator, peers: *const peers_mod.Peers) Error!void {
        return self.save_fn(self.ctx, allocator, peers) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StoreUnwritable,
        };
    }
};

/// `agent-control-peers.json` in the config directory.
pub const file_store: Store = .{ .load_fn = fileLoad, .save_fn = fileSave };

fn fileLoad(_: ?*anyopaque, allocator: std.mem.Allocator) anyerror!peers_mod.Peers {
    return peers_mod.read(allocator);
}

fn fileSave(_: ?*anyopaque, allocator: std.mem.Allocator, peers: *const peers_mod.Peers) anyerror!void {
    return peers_mod.write(allocator, peers);
}

pub const Error = error{
    OutOfMemory,
    /// Empty, longer than 64 bytes, or with control characters.
    InvalidName,
    /// This instance has no fixed place on a relay to be found at.
    NotReachable,
    /// What was pasted is not a pairing string at all.
    NotPairingString,
    /// It has the prefix but does not decode.
    InvalidPairing,
    /// The pairing file exists but cannot be read; it is left alone.
    StoreUnreadable,
    StoreUnwritable,
};

/// Where a controller finds this instance.
pub const Local = struct {
    /// `remote-server-url`.
    server_url: []const u8,
    /// The session key this instance is on the relay under right now. Only a
    /// fixed one will do: a generated key is gone after a restart.
    session_key: []const u8,
    /// `remote-relay-key`; "" when the relay has none.
    relay_key: []const u8 = "",
    /// The name the other side will know this device by.
    device_name: []const u8,

    pub fn reachable(self: Local) bool {
        return trimmed(self.server_url).len != 0 and trimmed(self.session_key).len != 0 and
            peers_mod.validName(trimmed(self.device_name));
    }
};

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

/// A device name as typed into a form.
pub fn cleanName(text: []const u8) Error![]const u8 {
    const name = trimmed(text);
    if (!peers_mod.validName(name)) return error.InvalidName;
    return name;
}

/// Let the device called `peer_name` control this one, with `access` at most.
/// Returns the pairing string to carry to that device. It holds the key: the
/// caller shows it once, then wipes and frees it. A device already paired
/// under that name is replaced, and its old key stops working.
pub fn pairController(
    allocator: std.mem.Allocator,
    store: Store,
    local: Local,
    peer_name: []const u8,
    access: protocol.Access,
) Error![]u8 {
    const name = try cleanName(peer_name);
    if (!local.reachable()) return error.NotReachable;

    var key = remote_crypto.randomKey();
    defer remote_crypto.wipe(&key);

    const text = peers_mod.encodePairing(allocator, .{
        .server_url = trimmed(local.server_url),
        .session_key = trimmed(local.session_key),
        .relay_key = trimmed(local.relay_key),
        .key = key,
        .device_name = trimmed(local.device_name),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotReachable,
    };
    errdefer {
        std.crypto.secureZero(u8, text);
        allocator.free(text);
    }

    var peers = try store.load(allocator);
    defer peers.deinit();
    peers.putAccept(.{ .name = name, .key = key, .access = access }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidName,
    };
    try store.save(allocator, &peers);
    return text;
}

/// Whether a controller is already paired under `peer_name`.
pub fn controllerExists(allocator: std.mem.Allocator, store: Store, peer_name: []const u8) Error!bool {
    const name = cleanName(peer_name) catch return false;
    var peers = try store.load(allocator);
    defer peers.deinit();
    for (peers.accept.items) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return true;
    }
    return false;
}

/// What a pairing string says, for the form to show before anything is
/// saved. Never the key.
pub const Preview = struct {
    name_buf: [peers_mod.max_name_len]u8 = undefined,
    name_len: u8 = 0,
    host_buf: [max_host_len]u8 = undefined,
    host_len: u8 = 0,

    pub const max_host_len = 96;

    /// The name the device gave itself: the default for the new entry.
    pub fn deviceName(self: *const Preview) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// The relay it is reached through, without scheme or path.
    pub fn relayHost(self: *const Preview) []const u8 {
        return self.host_buf[0..self.host_len];
    }
};

pub fn preview(allocator: std.mem.Allocator, pairing_text: []const u8) Error!Preview {
    var parsed = try parse(allocator, pairing_text);
    defer parsed.deinit();

    var out: Preview = .{};
    const name = parsed.value.device_name;
    @memcpy(out.name_buf[0..name.len], name);
    out.name_len = @intCast(name.len);

    const host = relayHost(parsed.value.server_url);
    const shown = host[0..@min(host.len, Preview.max_host_len)];
    @memcpy(out.host_buf[0..shown.len], shown);
    out.host_len = @intCast(shown.len);
    return out;
}

/// The host part of a relay URL, for display.
pub fn relayHost(server_url: []const u8) []const u8 {
    var rest = trimmed(server_url);
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    if (std.mem.indexOfAny(u8, rest, "/?#")) |i| rest = rest[0..i];
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |i| rest = rest[i + 1 ..];
    return rest;
}

fn parse(allocator: std.mem.Allocator, pairing_text: []const u8) Error!peers_mod.ParsedPairing {
    return peers_mod.parsePairing(allocator, pairing_text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotPairingString => error.NotPairingString,
        error.InvalidPairing => error.InvalidPairing,
    };
}

/// Add the device a pairing string describes to those this instance can
/// control. `name` is what it will be called here (`--remote <name>`); empty
/// takes the name the device gave itself. A device of that name is replaced.
pub fn addDevice(allocator: std.mem.Allocator, store: Store, pairing_text: []const u8, name: []const u8) Error!void {
    var parsed = try parse(allocator, pairing_text);
    defer parsed.deinit();

    const chosen = if (trimmed(name).len == 0) parsed.value.device_name else try cleanName(name);

    var peers = try store.load(allocator);
    defer peers.deinit();
    peers.putTarget(.{
        .name = chosen,
        .server_url = parsed.value.server_url,
        .session_key = parsed.value.session_key,
        .relay_key = parsed.value.relay_key,
        .key = parsed.value.key,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidName => return error.InvalidName,
        else => return error.InvalidPairing,
    };
    try store.save(allocator, &peers);
}

/// Whether a device is already listed under `name`.
pub fn deviceExists(allocator: std.mem.Allocator, store: Store, name: []const u8) Error!bool {
    const wanted = cleanName(name) catch return false;
    var peers = try store.load(allocator);
    defer peers.deinit();
    return peers.findTarget(wanted) != null;
}

pub const Side = enum {
    /// A device that may control this one (`accept`).
    controller,
    /// A device this one can control (`targets`).
    device,
};

/// Remove a pairing. False if there was none of that name. Removing a
/// controller does not by itself end a session it has open: the caller tells
/// the host to check its sessions against the file again.
pub fn unpair(allocator: std.mem.Allocator, store: Store, side: Side, name: []const u8) Error!bool {
    var peers = try store.load(allocator);
    defer peers.deinit();
    const removed = switch (side) {
        .controller => peers.removeAccept(name),
        .device => peers.removeTarget(name),
    };
    if (!removed) return false;
    try store.save(allocator, &peers);
    return true;
}

/// One paired device, as Settings lists it. No key, no session key.
pub const Entry = struct {
    side: Side,
    name_buf: [peers_mod.max_name_len]u8 = undefined,
    name_len: u8 = 0,
    /// Controllers: what the device was granted.
    access: protocol.Access = .read,
    /// Devices: the relay they are reached through.
    host_buf: [Preview.max_host_len]u8 = undefined,
    host_len: u8 = 0,

    pub fn name(self: *const Entry) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn relayHost(self: *const Entry) []const u8 {
        return self.host_buf[0..self.host_len];
    }
};

/// Every pairing, controllers first, each group in file order. Caller frees.
pub fn list(allocator: std.mem.Allocator, store: Store) Error![]Entry {
    var peers = try store.load(allocator);
    defer peers.deinit();

    const out = try allocator.alloc(Entry, peers.accept.items.len + peers.targets.items.len);
    errdefer allocator.free(out);
    var n: usize = 0;
    for (peers.accept.items) |entry| {
        out[n] = .{ .side = .controller, .access = entry.access, .name_len = @intCast(entry.name.len) };
        @memcpy(out[n].name_buf[0..entry.name.len], entry.name);
        n += 1;
    }
    for (peers.targets.items) |entry| {
        out[n] = .{ .side = .device, .name_len = @intCast(entry.name.len) };
        @memcpy(out[n].name_buf[0..entry.name.len], entry.name);
        const host = relayHost(entry.server_url);
        const shown = host[0..@min(host.len, Preview.max_host_len)];
        @memcpy(out[n].host_buf[0..shown.len], shown);
        out[n].host_len = @intCast(shown.len);
        n += 1;
    }
    return out;
}

// ---- tests ----
const t = std.testing;

/// A pairing file held in memory, as its encoded text. For tests, here and in
/// the modules built on this one.
pub const MemoryStore = struct {
    text: ?[]u8 = null,
    saves: usize = 0,
    unreadable: bool = false,
    unwritable: bool = false,

    pub fn store(self: *MemoryStore) Store {
        return .{ .ctx = self, .load_fn = load, .save_fn = save };
    }

    pub fn deinit(self: *MemoryStore) void {
        if (self.text) |text| t.allocator.free(text);
    }

    fn load(ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror!peers_mod.Peers {
        const self: *MemoryStore = @ptrCast(@alignCast(ctx.?));
        if (self.unreadable) return error.InvalidPeers;
        const text = self.text orelse return peers_mod.Peers.init(allocator);
        return peers_mod.parse(allocator, text);
    }

    fn save(ctx: ?*anyopaque, _: std.mem.Allocator, peers: *const peers_mod.Peers) anyerror!void {
        const self: *MemoryStore = @ptrCast(@alignCast(ctx.?));
        if (self.unwritable) return error.AccessDenied;
        const text = try peers_mod.encode(t.allocator, peers);
        if (self.text) |old| t.allocator.free(old);
        self.text = text;
        self.saves += 1;
    }

    pub fn read(self: *MemoryStore) !peers_mod.Peers {
        return load(self, t.allocator);
    }
};

const here: Local = .{ .server_url = "https://relay.example.com", .session_key = "Workstation", .relay_key = "relay-key", .device_name = "ws-a" };

fn freeSecret(text: []u8) void {
    std.crypto.secureZero(u8, text);
    t.allocator.free(text);
}

test "pairing a controller saves it and hands back a string the other side can use" {
    var a: MemoryStore = .{};
    defer a.deinit();
    var b: MemoryStore = .{};
    defer b.deinit();

    const text = try pairController(t.allocator, a.store(), here, "  laptop-b ", .write);
    defer freeSecret(text);
    try t.expect(std.mem.startsWith(u8, text, peers_mod.pairing_prefix));

    try addDevice(t.allocator, b.store(), text, "");

    var on_a = try a.read();
    defer on_a.deinit();
    var on_b = try b.read();
    defer on_b.deinit();
    try t.expectEqual(@as(usize, 1), on_a.accept.items.len);
    try t.expectEqualStrings("laptop-b", on_a.accept.items[0].name);
    try t.expectEqual(protocol.Access.write, on_a.accept.items[0].access);

    // B knows A by A's own name, where to find it, and holds the same key.
    try t.expectEqual(@as(usize, 1), on_b.targets.items.len);
    const target = on_b.targets.items[0];
    try t.expectEqualStrings("ws-a", target.name);
    try t.expectEqualStrings("https://relay.example.com", target.server_url);
    try t.expectEqualStrings("Workstation", target.session_key);
    try t.expectEqualStrings("relay-key", target.relay_key);
    try t.expectEqualSlices(u8, &on_a.accept.items[0].key, &target.key);
    // And nothing of B's is in A's list, or the other way round.
    try t.expectEqual(@as(usize, 0), on_a.targets.items.len);
    try t.expectEqual(@as(usize, 0), on_b.accept.items.len);
}

test "every pairing gets its own key; pairing a name again replaces the old key" {
    var a: MemoryStore = .{};
    defer a.deinit();

    const first = try pairController(t.allocator, a.store(), here, "laptop-b", .write);
    defer freeSecret(first);
    var before = try a.read();
    defer before.deinit();

    try t.expect(try controllerExists(t.allocator, a.store(), "LAPTOP-B"));
    try t.expect(!try controllerExists(t.allocator, a.store(), "tablet"));

    const second = try pairController(t.allocator, a.store(), here, "Laptop-B", .read);
    defer freeSecret(second);
    var after = try a.read();
    defer after.deinit();

    try t.expect(!std.mem.eql(u8, first, second));
    try t.expectEqual(@as(usize, 1), after.accept.items.len);
    try t.expectEqual(protocol.Access.read, after.accept.items[0].access);
    try t.expect(!std.mem.eql(u8, &before.accept.items[0].key, &after.accept.items[0].key));
    // The string handed out first no longer matches anything on A.
    var old = try peers_mod.parsePairing(t.allocator, first);
    defer old.deinit();
    try t.expect(after.findAccept(remote_crypto.keyId(old.value.key)) == null);
}

test "a controller is not paired under a bad name, or when this instance cannot be found" {
    var a: MemoryStore = .{};
    defer a.deinit();

    try t.expectError(error.InvalidName, pairController(t.allocator, a.store(), here, "   ", .write));
    try t.expectError(error.InvalidName, pairController(t.allocator, a.store(), here, "bad\x07name", .write));
    const long: [peers_mod.max_name_len + 1]u8 = @splat('n');
    try t.expectError(error.InvalidName, pairController(t.allocator, a.store(), here, &long, .write));

    var nowhere = here;
    nowhere.session_key = "  ";
    try t.expectError(error.NotReachable, pairController(t.allocator, a.store(), nowhere, "laptop-b", .write));
    nowhere = here;
    nowhere.server_url = "";
    try t.expectError(error.NotReachable, pairController(t.allocator, a.store(), nowhere, "laptop-b", .write));
    nowhere = here;
    nowhere.device_name = "";
    try t.expectError(error.NotReachable, pairController(t.allocator, a.store(), nowhere, "laptop-b", .write));

    // Nothing was written by any of them.
    try t.expectEqual(@as(usize, 0), a.saves);
}

test "a pairing file that cannot be read is never written over" {
    var a: MemoryStore = .{ .unreadable = true };
    defer a.deinit();

    try t.expectError(error.StoreUnreadable, pairController(t.allocator, a.store(), here, "laptop-b", .write));
    try t.expectError(error.StoreUnreadable, unpair(t.allocator, a.store(), .controller, "laptop-b"));
    try t.expectError(error.StoreUnreadable, list(t.allocator, a.store()));
    try t.expectEqual(@as(usize, 0), a.saves);

    var b: MemoryStore = .{ .unwritable = true };
    defer b.deinit();
    try t.expectError(error.StoreUnwritable, pairController(t.allocator, b.store(), here, "laptop-b", .write));
}

test "a pasted pairing string is previewed without its key, and garbage is told apart" {
    var a: MemoryStore = .{};
    defer a.deinit();
    const local: Local = .{ .server_url = "https://user@relay.example.com:8443/base?x=1", .session_key = "Workstation", .device_name = "工作站 A" };
    const text = try pairController(t.allocator, a.store(), local, "laptop-b", .read);
    defer freeSecret(text);

    const padded = try t.allocator.print("  {s}\n", .{text});
    defer freeSecret(padded);
    const seen = try preview(t.allocator, padded);
    try t.expectEqualStrings("工作站 A", seen.deviceName());
    try t.expectEqualStrings("relay.example.com:8443", seen.relayHost());

    try t.expectError(error.NotPairingString, preview(t.allocator, "ssh-ed25519 AAAA"));
    try t.expectError(error.NotPairingString, preview(t.allocator, ""));
    try t.expectError(error.InvalidPairing, preview(t.allocator, "wispctl1.not-base64!"));
    try t.expectError(error.InvalidPairing, preview(t.allocator, text[0 .. text.len - 7]));
}

test "a device is added under the name chosen for it; the same name again replaces it" {
    var a: MemoryStore = .{};
    defer a.deinit();
    var b: MemoryStore = .{};
    defer b.deinit();
    const text = try pairController(t.allocator, a.store(), here, "laptop-b", .write);
    defer freeSecret(text);

    try addDevice(t.allocator, b.store(), text, " lab ");
    try t.expect(try deviceExists(t.allocator, b.store(), "LAB"));
    try t.expect(!try deviceExists(t.allocator, b.store(), "ws-a"));

    // A second pairing from the same device, saved under the same name.
    const again = try pairController(t.allocator, a.store(), here, "laptop-b", .write);
    defer freeSecret(again);
    try addDevice(t.allocator, b.store(), again, "lab");

    var on_a = try a.read();
    defer on_a.deinit();
    var on_b = try b.read();
    defer on_b.deinit();
    try t.expectEqual(@as(usize, 1), on_b.targets.items.len);
    try t.expectEqualStrings("lab", on_b.targets.items[0].name);
    try t.expectEqualSlices(u8, &on_a.accept.items[0].key, &on_b.targets.items[0].key);

    try t.expectError(error.InvalidName, addDevice(t.allocator, b.store(), again, "bad\nname"));
    try t.expectError(error.NotPairingString, addDevice(t.allocator, b.store(), "hello", "x"));
    try t.expectEqual(@as(usize, 2), b.saves);
}

test "unpairing removes one side's entry and leaves the rest" {
    var s: MemoryStore = .{};
    defer s.deinit();
    const one = try pairController(t.allocator, s.store(), here, "laptop-b", .write);
    defer freeSecret(one);
    const two = try pairController(t.allocator, s.store(), here, "tablet", .read);
    defer freeSecret(two);
    // The same file also lists a device this instance controls, by chance
    // under a name a controller has too.
    try addDevice(t.allocator, s.store(), one, "tablet");

    try t.expect(try unpair(t.allocator, s.store(), .controller, "TABLET"));
    try t.expect(!try unpair(t.allocator, s.store(), .controller, "tablet"));
    const saves = s.saves;
    try t.expect(!try unpair(t.allocator, s.store(), .device, "nobody"));
    try t.expectEqual(saves, s.saves);

    const entries = try list(t.allocator, s.store());
    defer t.allocator.free(entries);
    try t.expectEqual(@as(usize, 2), entries.len);
    try t.expectEqual(Side.controller, entries[0].side);
    try t.expectEqualStrings("laptop-b", entries[0].name());
    try t.expectEqual(protocol.Access.write, entries[0].access);
    try t.expectEqual(Side.device, entries[1].side);
    try t.expectEqualStrings("tablet", entries[1].name());
    try t.expectEqualStrings("relay.example.com", entries[1].relayHost());

    try t.expect(try unpair(t.allocator, s.store(), .device, "tablet"));
    const left = try list(t.allocator, s.store());
    defer t.allocator.free(left);
    try t.expectEqual(@as(usize, 1), left.len);
}

test "relayHost shows the host of a relay address" {
    try t.expectEqualStrings("relay.example.com", relayHost("https://relay.example.com"));
    try t.expectEqualStrings("127.0.0.1:18787", relayHost(" http://127.0.0.1:18787/ "));
    try t.expectEqualStrings("relay.example.com", relayHost("relay.example.com/path"));
    try t.expectEqualStrings("", relayHost(""));
}
