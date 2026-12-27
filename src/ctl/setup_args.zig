//! The arguments of the `wisptermctl` commands that set device control up:
//! `host`, `pair`, `add` and `unpair`.
//!
//! Stricter than the rest of the command line (client.zig): an argument that
//! is not understood is an error, never skipped. A mistyped `--access` must
//! not quietly grant something else.
const std = @import("std");
const protocol = @import("protocol.zig");
const pairing = @import("pairing.zig");

/// Where `host enable` takes the relay key from. Never the command line:
/// arguments end up in shell histories and in the transcripts of agents.
pub const KeySource = enum { clipboard, stdin, none };

pub const Command = union(enum) {
    /// Let paired devices control the WispTerm on this machine.
    host_enable: struct {
        /// Null keeps what the config has.
        relay: ?[]const u8 = null,
        /// `none` takes the key away.
        relay_key: ?KeySource = null,
        access: ?protocol.Access = null,
        config: ?[]const u8 = null,
    },
    host_disable: struct { config: ?[]const u8 = null },
    host_status: struct { config: ?[]const u8 = null },
    /// Make a pairing code for the device called `name`.
    pair: struct {
        name: []const u8 = "",
        /// Null grants what the config allows.
        access: ?protocol.Access = null,
        /// Print the code instead of copying it.
        print: bool = false,
        replace: bool = false,
        config: ?[]const u8 = null,
    },
    /// Take a pairing code: the device it came from can be controlled from
    /// here.
    add: struct {
        /// Empty takes the name the device gave itself.
        name: []const u8 = "",
        /// Read the code from the clipboard instead of standard input.
        clipboard: bool = false,
        replace: bool = false,
    },
    unpair: struct {
        name: []const u8 = "",
        /// Null when the name says which.
        side: ?pairing.Side = null,
    },
};

pub const Error = error{
    ExpectedHostAction,
    UnknownOption,
    MissingFlagValue,
    MissingName,
    UnexpectedArgument,
    InvalidAccess,
    /// `--relay-key` was given something else than a `KeySource`; most likely
    /// the key itself.
    InvalidRelayKeySource,
};

/// The command in `args`, or null when it is not one of these.
pub fn parse(args: []const []const u8) Error!?Command {
    if (args.len == 0) return null;
    if (std.mem.eql(u8, args[0], "host")) {
        const action = if (args.len > 1) args[1] else return error.ExpectedHostAction;
        if (std.mem.eql(u8, action, "enable")) return .{ .host_enable = try options(@FieldType(Command, "host_enable"), args[2..]) };
        if (std.mem.eql(u8, action, "disable")) return .{ .host_disable = try options(@FieldType(Command, "host_disable"), args[2..]) };
        if (std.mem.eql(u8, action, "status")) return .{ .host_status = try options(@FieldType(Command, "host_status"), args[2..]) };
        return error.ExpectedHostAction;
    }
    if (std.mem.eql(u8, args[0], "pair")) {
        const out = try options(@FieldType(Command, "pair"), args[1..]);
        return if (out.name.len == 0) error.MissingName else .{ .pair = out };
    }
    if (std.mem.eql(u8, args[0], "add")) return .{ .add = try options(@FieldType(Command, "add"), args[1..]) };
    if (std.mem.eql(u8, args[0], "unpair")) {
        const out = try options(@FieldType(Command, "unpair"), args[1..]);
        return if (out.name.len == 0) error.MissingName else .{ .unpair = out };
    }
    return null;
}

/// Fill `T` from its options: each field is the option of that name, and
/// `name` is the one argument that is not an option.
fn options(comptime T: type, args: []const []const u8) Error!T {
    var out: T = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (!@hasField(T, "name")) return error.UnexpectedArgument;
            if (out.name.len != 0 or arg.len == 0) return error.UnexpectedArgument;
            out.name = arg;
            continue;
        }
        if (@hasField(T, "print") and std.mem.eql(u8, arg, "--print")) {
            out.print = true;
        } else if (@hasField(T, "replace") and std.mem.eql(u8, arg, "--replace")) {
            out.replace = true;
        } else if (@hasField(T, "clipboard") and std.mem.eql(u8, arg, "--clipboard")) {
            out.clipboard = true;
        } else if (@hasField(T, "side") and std.mem.eql(u8, arg, "--controller")) {
            out.side = .controller;
        } else if (@hasField(T, "side") and std.mem.eql(u8, arg, "--device")) {
            out.side = .device;
        } else if (@hasField(T, "relay") and matches(arg, "--relay")) {
            out.relay = try value(args, &i);
        } else if (@hasField(T, "relay_key") and matches(arg, "--relay-key")) {
            out.relay_key = std.meta.stringToEnum(KeySource, try value(args, &i)) orelse return error.InvalidRelayKeySource;
        } else if (@hasField(T, "config") and matches(arg, "--config")) {
            out.config = try value(args, &i);
        } else if (@hasField(T, "access") and matches(arg, "--access")) {
            out.access = protocol.Access.parse(try value(args, &i)) orelse return error.InvalidAccess;
        } else return error.UnknownOption;
    }
    return out;
}

/// `--flag` or `--flag=value`.
fn matches(arg: []const u8, flag: []const u8) bool {
    return std.mem.startsWith(u8, arg, flag) and (arg.len == flag.len or arg[flag.len] == '=');
}

fn value(args: []const []const u8, i: *usize) Error![]const u8 {
    const text = if (std.mem.indexOfScalar(u8, args[i.*], '=')) |eq| args[i.*][eq + 1 ..] else next: {
        if (i.* + 1 >= args.len or std.mem.startsWith(u8, args[i.* + 1], "--")) return error.MissingFlagValue;
        i.* += 1;
        break :next args[i.*];
    };
    return if (text.len == 0) error.MissingFlagValue else text;
}

// ---- tests ----
const t = std.testing;

test "each command takes its own options, in any order" {
    const enable = (try parse(&.{ "host", "enable", "--access=write", "--relay", "https://relay.test" })).?.host_enable;
    try t.expectEqualStrings("https://relay.test", enable.relay.?);
    try t.expectEqual(protocol.Access.write, enable.access.?);
    try t.expect(enable.config == null);
    try t.expectEqual(null, (try parse(&.{ "host", "enable" })).?.host_enable.access);
    try t.expectEqual(null, enable.relay_key);
    const keyed = (try parse(&.{ "host", "enable", "--relay-key", "stdin", "--access", "read" })).?.host_enable;
    try t.expectEqual(KeySource.stdin, keyed.relay_key.?);
    try t.expectEqual(protocol.Access.read, keyed.access.?);
    try t.expect(keyed.relay == null);

    const pair = (try parse(&.{ "pair", "--print", "laptop", "--access", "read", "--replace" })).?.pair;
    try t.expectEqualStrings("laptop", pair.name);
    try t.expect(pair.print and pair.replace);
    try t.expectEqual(protocol.Access.read, pair.access.?);

    const add = (try parse(&.{ "add", "ws", "--clipboard" })).?.add;
    try t.expectEqualStrings("ws", add.name);
    try t.expect(add.clipboard and !add.replace);
    try t.expectEqualStrings("", (try parse(&.{"add"})).?.add.name);

    try t.expectEqual(pairing.Side.device, (try parse(&.{ "unpair", "ws", "--device" })).?.unpair.side.?);
    try t.expectEqualStrings("/tmp/c", (try parse(&.{ "host", "status", "--config", "/tmp/c" })).?.host_status.config.?);
}

test "what is not understood is refused, not skipped" {
    const cases = [_]struct { args: []const []const u8, expected: Error }{
        .{ .args = &.{"host"}, .expected = error.ExpectedHostAction },
        .{ .args = &.{ "host", "on" }, .expected = error.ExpectedHostAction },
        .{ .args = &.{ "host", "enable", "--acess", "read" }, .expected = error.UnknownOption },
        .{ .args = &.{ "host", "enable", "--access", "full" }, .expected = error.InvalidAccess },
        .{ .args = &.{ "host", "enable", "--relay", "--access=read" }, .expected = error.MissingFlagValue },
        .{ .args = &.{ "host", "enable", "--relay-key", "0123456789abcdef" }, .expected = error.InvalidRelayKeySource },
        .{ .args = &.{ "host", "enable", "--relay-key" }, .expected = error.MissingFlagValue },
        .{ .args = &.{ "host", "enable", "--relay=" }, .expected = error.MissingFlagValue },
        .{ .args = &.{ "host", "enable", "https://relay.test" }, .expected = error.UnexpectedArgument },
        .{ .args = &.{"pair"}, .expected = error.MissingName },
        .{ .args = &.{ "pair", "a", "b" }, .expected = error.UnexpectedArgument },
        .{ .args = &.{ "pair", "a", "--clipboard" }, .expected = error.UnknownOption },
        // A pasted code would be a second argument: it does not belong there.
        .{ .args = &.{ "add", "ws", "wispctl1.abc" }, .expected = error.UnexpectedArgument },
        .{ .args = &.{ "unpair", "--device" }, .expected = error.MissingName },
    };
    for (cases) |case| try t.expectError(case.expected, parse(case.args));
}

test "other commands are left to the client" {
    try t.expect(try parse(&.{}) == null);
    try t.expect(try parse(&.{ "panes", "--whatever" }) == null);
}
