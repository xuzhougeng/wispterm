//! What one conversation knows about the software the user already had: where
//! it was noted, and which changes the user has decided about or was told of.
//! Owned by the conversation and used only by the thread that runs its tools.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const HostKind = enum { local, ssh, wsl };

pub const Host = struct {
    kind: HostKind,
    /// The terminal; empty for this computer.
    surface_id: []const u8 = "",
};

pub const State = struct {
    hosts: std.ArrayListUnmanaged(Host) = .empty,
    /// Changes that need no more words, see `settle`.
    settled: std.ArrayListUnmanaged([]u8) = .empty,
    /// Programs whose new default the user did not want.
    refused: std.ArrayListUnmanaged([]u8) = .empty,
    /// Work since the last complete comparison may have changed software.
    unchecked: bool = false,
    /// The user has read that this work could not be compared yet.
    told: bool = false,

    pub fn deinit(self: *State, allocator: Allocator) void {
        for (self.hosts.items) |host| allocator.free(host.surface_id);
        self.hosts.deinit(allocator);
        for (self.settled.items) |text| allocator.free(text);
        self.settled.deinit(allocator);
        for (self.refused.items) |text| allocator.free(text);
        self.refused.deinit(allocator);
        self.* = .{};
    }

    pub fn isNoted(self: *const State, host: Host) bool {
        for (self.hosts.items) |noted| {
            if (noted.kind == host.kind and std.mem.eql(u8, noted.surface_id, host.surface_id)) return true;
        }
        return false;
    }

    pub fn note(self: *State, allocator: Allocator, host: Host) !void {
        if (self.isNoted(host)) return;
        const id = try allocator.dupe(u8, host.surface_id);
        errdefer allocator.free(id);
        try self.hosts.append(allocator, .{ .kind = host.kind, .surface_id = id });
    }

    /// A command that may change software is about to run on a noted machine.
    pub fn expectChange(self: *State) void {
        self.unchecked = true;
        self.told = false;
    }

    pub fn compared(self: *State) void {
        self.unchecked = false;
        self.told = false;
    }

    pub fn settle(self: *State, allocator: Allocator, change: []const u8) !void {
        try add(&self.settled, allocator, change);
    }

    pub fn isSettled(self: *const State, change: []const u8) bool {
        return has(self.settled.items, change);
    }

    pub fn refuse(self: *State, allocator: Allocator, program: []const u8) !void {
        try add(&self.refused, allocator, program);
    }

    pub fn isRefused(self: *const State, program: []const u8) bool {
        return has(self.refused.items, program);
    }

    fn add(list: *std.ArrayListUnmanaged([]u8), allocator: Allocator, text: []const u8) !void {
        if (has(list.items, text)) return;
        const copy = try allocator.dupe(u8, text);
        errdefer allocator.free(copy);
        try list.append(allocator, copy);
    }

    fn has(list: []const []u8, text: []const u8) bool {
        for (list) |item| if (std.mem.eql(u8, item, text)) return true;
        return false;
    }
};

test "software state: work stays unchecked until every machine was compared" {
    var state = State{};
    state.expectChange();
    state.told = true;
    // More work: the user has not read about this one.
    state.expectChange();
    try std.testing.expect(state.unchecked and !state.told);
    state.compared();
    try std.testing.expect(!state.unchecked);
}

test "software state: terminals and decisions are kept once" {
    const a = std.testing.allocator;
    var state = State{};
    defer state.deinit(a);
    try std.testing.expect(!state.isNoted(.{ .kind = .ssh, .surface_id = "1" }));
    for (0..2) |_| {
        try state.note(a, .{ .kind = .ssh, .surface_id = "1" });
        try state.settle(a, "default nextflow /new/nextflow");
        try state.refuse(a, "nextflow");
    }
    try std.testing.expect(state.isNoted(.{ .kind = .ssh, .surface_id = "1" }));
    try std.testing.expect(!state.isNoted(.{ .kind = .local }));
    try std.testing.expect(state.isSettled("default nextflow /new/nextflow"));
    try std.testing.expect(!state.isSettled("default nextflow /other/nextflow"));
    try std.testing.expect(state.isRefused("nextflow"));
    try std.testing.expectEqual(@as(usize, 1), state.hosts.items.len);
    try std.testing.expectEqual(@as(usize, 1), state.settled.items.len);
}
