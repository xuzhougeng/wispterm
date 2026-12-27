//! What the config file says about this WispTerm as a device to be
//! controlled, and the changes `wisptermctl host` makes to it. Pure: text in,
//! text out.
//! Spec: docs/protocols/device-control.md
const std = @import("std");
const protocol = @import("protocol.zig");
const config_text = @import("../config_text.zig");
const remote_endpoint = @import("../remote_endpoint.zig");

/// The settings device control depends on, as slices of the config text.
pub const Settings = struct {
    /// `remote-enabled`
    enabled: bool,
    /// `remote-server-url`; "" when there is none.
    relay: []const u8,
    /// `remote-session-key`; "" when there is none.
    session_key: []const u8,
    /// `remote-relay-key`; "" when there is none.
    relay_key: []const u8,
    /// `remote-device-name`
    device_name: ?[]const u8,
    /// `agent-control-remote`; null when it is off.
    access: ?protocol.Access,

    pub fn read(content: []const u8) Settings {
        return .{
            .enabled = std.mem.eql(u8, config_text.getValue(content, "remote-enabled") orelse "", "true"),
            .relay = trimmed(content, "remote-server-url"),
            .session_key = trimmed(content, "remote-session-key"),
            .relay_key = trimmed(content, "remote-relay-key"),
            .device_name = config_text.getValue(content, "remote-device-name"),
            .access = protocol.Access.parse(config_text.getValue(content, "agent-control-remote") orelse ""),
        };
    }

    fn trimmed(content: []const u8, key: []const u8) []const u8 {
        return std.mem.trim(u8, config_text.getValue(content, key) orelse "", " \t\r\n");
    }

    /// The session of this WispTerm on its relay.
    pub fn address(self: Settings) remote_endpoint.Address {
        return .{ .server_url = self.relay, .session_key = self.session_key, .relay_key = self.relay_key };
    }

    /// What still keeps paired devices out, or null.
    pub fn missing(self: Settings) ?[]const u8 {
        if (!self.enabled) return "remote-enabled is not true";
        if (self.relay.len == 0) return "remote-server-url is not set";
        if (self.session_key.len == 0) return "remote-session-key is not set";
        if (self.access == null) return "agent-control-remote is off";
        return null;
    }
};

pub const Error = error{ OutOfMemory, NoRelay, InvalidRelay };

/// What `host enable` is asked for. Null keeps what the config has.
pub const Wanted = struct {
    relay: ?[]const u8 = null,
    /// "" takes the key away.
    relay_key: ?[]const u8 = null,
    access: ?protocol.Access = null,
};

/// What `host enable` is to arrive at. Every field is a slice of what it was
/// worked out from.
pub const Plan = struct {
    relay: []const u8,
    relay_key: []const u8,
    session_key: []const u8,
    access: protocol.Access,

    /// What is asked for goes first, then what the config has already.
    /// `new_key` is used when it has no session key; one that is there is
    /// kept, since browsers and paired devices rely on it.
    pub fn make(now: Settings, wanted: Wanted, new_key: []const u8) Error!Plan {
        const url = std.mem.trim(u8, wanted.relay orelse now.relay, " \t\r\n");
        if (url.len == 0) return error.NoRelay;
        if (!validRelay(url)) return error.InvalidRelay;
        return .{
            .relay = url,
            // The key of one relay is no business of another.
            .relay_key = wanted.relay_key orelse if (now.relay.len == 0 or sameRelay(now.relay, url)) now.relay_key else "",
            .session_key = if (now.session_key.len != 0) now.session_key else new_key,
            // The least there is, unless told otherwise.
            .access = wanted.access orelse now.access orelse .read,
        };
    }

    pub fn address(self: Plan) remote_endpoint.Address {
        return .{ .server_url = self.relay, .session_key = self.session_key, .relay_key = self.relay_key };
    }

    /// The config text with the plan carried out. Settings that already are
    /// as planned are not touched. Caller frees.
    pub fn apply(self: Plan, allocator: std.mem.Allocator, content: []const u8) Error![]u8 {
        return change(allocator, content, &.{
            .{ .key = "remote-enabled", .value = "true" },
            .{ .key = "remote-server-url", .value = self.relay },
            .{ .key = "remote-relay-key", .value = self.relay_key },
            .{ .key = "remote-session-key", .value = self.session_key },
            .{ .key = "agent-control-remote", .value = self.access.label() },
        });
    }

    /// Whether `content` amounts to the plan.
    pub fn holds(self: Plan, content: []const u8) bool {
        const now = Settings.read(content);
        return now.enabled and now.access == self.access and
            std.mem.eql(u8, now.relay, self.relay) and std.mem.eql(u8, now.relay_key, self.relay_key) and
            std.mem.eql(u8, now.session_key, self.session_key);
    }
};

/// The config text with device control off. The relay connection stays: the
/// browser console may be using it. Caller frees.
pub fn disable(allocator: std.mem.Allocator, content: []const u8) Error![]u8 {
    return change(allocator, content, &.{.{ .key = "agent-control-remote", .value = "off" }});
}

fn change(allocator: std.mem.Allocator, content: []const u8, wanted: []const config_text.Setting) Error![]u8 {
    var text = try allocator.dupe(u8, content);
    for (wanted) |setting| {
        if (std.mem.eql(u8, config_text.getValue(text, setting.key) orelse "", setting.value)) continue;
        errdefer allocator.free(text);
        const next = try config_text.setValue(allocator, text, setting.key, setting.value);
        allocator.free(text);
        text = next;
    }
    return text;
}

/// A relay address that can be dialled and that survives a config line.
fn validRelay(url: []const u8) bool {
    for (url) |ch| if (ch <= ' ' or ch == 0x7f or ch == '"') return false;
    var buf: [2048]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    _ = remote_endpoint.build(fixed.allocator(), .{ .server_url = url, .session_key = "" }, .controller, null) catch return false;
    return true;
}

/// Whether two addresses, written differently perhaps, reach the same server
/// in the same way.
fn sameRelay(a: []const u8, b: []const u8) bool {
    var buf: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    const x = remote_endpoint.build(fixed.allocator(), .{ .server_url = a, .session_key = "" }, .controller, null) catch return false;
    const y = remote_endpoint.build(fixed.allocator(), .{ .server_url = b, .session_key = "" }, .controller, null) catch return false;
    return x.secure == y.secure and x.port == y.port and std.ascii.eqlIgnoreCase(x.host, y.host) and
        std.mem.eql(u8, x.object_name, y.object_name);
}

// ---- tests ----
const t = std.testing;

test "enabling fills in what is missing and leaves the rest alone" {
    const content = "# mine\nfont-size = 14\n# remote-enabled = false\n";
    const plan = try Plan.make(Settings.read(content), .{ .relay = "https://relay.test" }, "fresh");
    const out = try plan.apply(t.allocator, content);
    defer t.allocator.free(out);
    try t.expectEqualStrings(
        "# mine\nfont-size = 14\n# remote-enabled = false\n" ++
            "remote-enabled = true\nremote-server-url = https://relay.test\n" ++
            "remote-session-key = fresh\nagent-control-remote = read\n",
        out,
    );
    try t.expect(plan.holds(out));
    try t.expect(!plan.holds(content));
    try t.expect(Settings.read(out).missing() == null);
}

test "enabling again keeps the session key, the relay and the access there are" {
    const content = "remote-enabled = true\nremote-server-url = https://relay.test\nremote-session-key = \"old key\"\nagent-control-remote = write\n";
    const plan = try Plan.make(Settings.read(content), .{}, "fresh");
    try t.expectEqualStrings("old key", plan.session_key);
    const same = try plan.apply(t.allocator, content);
    defer t.allocator.free(same);
    try t.expectEqualStrings(content, same);

    const lowered = try (try Plan.make(Settings.read(content), .{ .access = .read }, "fresh")).apply(t.allocator, content);
    defer t.allocator.free(lowered);
    try t.expectEqual(protocol.Access.read, Settings.read(lowered).access.?);
    try t.expectEqualStrings("old key", Settings.read(lowered).session_key);
}

test "a relay key is set, kept, taken away, and not shown to another relay" {
    const content = "remote-server-url = https://relay.test\nremote-session-key = k\n";
    const set = try (try Plan.make(Settings.read(content), .{ .relay_key = "relay#key" }, "fresh")).apply(t.allocator, content);
    defer t.allocator.free(set);
    const now = Settings.read(set);
    try t.expectEqualStrings("relay#key", now.relay_key);

    try t.expectEqualStrings("relay#key", (try Plan.make(now, .{ .access = .write }, "")).relay_key);
    try t.expectEqualStrings("relay#key", (try Plan.make(now, .{ .relay = "https://RELAY.test:443/" }, "")).relay_key);
    for ([_][]const u8{ "https://other.test", "http://relay.test", "https://relay.test:8443", "https://relay.test/base" }) |other| {
        try t.expectEqualStrings("", (try Plan.make(now, .{ .relay = other }, "")).relay_key);
    }

    const without = try Plan.make(now, .{ .relay_key = "" }, "");
    try t.expect(!without.holds(set));
    const removed = try without.apply(t.allocator, set);
    defer t.allocator.free(removed);
    try t.expect(without.holds(removed));

    // A key written by hand before there was a relay is meant for it.
    try t.expectEqualStrings("mine", (try Plan.make(Settings.read("remote-relay-key = mine\n"), .{ .relay = "https://relay.test" }, "")).relay_key);
}

test "a relay that cannot be dialled or written to the config is refused" {
    const none = Settings.read("");
    try t.expectError(error.NoRelay, Plan.make(none, .{}, "k"));
    for ([_][]const u8{ "relay.test", "ftp://relay.test", "https://", "https://relay.test\nshell = sh", "https://a b", "https://relay.test/\"" }) |url| {
        try t.expectError(error.InvalidRelay, Plan.make(none, .{ .relay = url }, "k"));
    }
    _ = try Plan.make(none, .{ .relay = "http://127.0.0.1:8787/base" }, "k");
}

test "disabling turns device control off and nothing else" {
    const out = try disable(t.allocator, "remote-enabled = true\nagent-control-remote = write\n");
    defer t.allocator.free(out);
    try t.expectEqualStrings("remote-enabled = true\nagent-control-remote = off\n", out);
}
