const std = @import("std");
const persist = @import("../session_persist.zig");

pub const Split = struct {
    horizontal: bool,
    before: bool,
    ratio: f16,
    path: u32 = 1,
    remaining_nodes: usize,
    zoomed: bool,
};

pub const Entry = struct {
    arena: std.heap.ArenaAllocator,
    snapshot: persist.TabSnap,
    index: usize,
    owner: u64,
    split: ?Split = null,

    pub fn deinit(self: *Entry) void {
        self.arena.deinit();
    }
};

pub const History = struct {
    const capacity = 16;
    entries: [capacity]Entry = undefined,
    len: usize = 0,
    next_id: u64 = 1,

    pub fn deinit(self: *History) void {
        while (self.len > 0) self.pop();
    }

    pub fn push(self: *History, entry: Entry) void {
        if (self.len == capacity) {
            self.entries[0].deinit();
            @memmove(self.entries[0 .. capacity - 1], self.entries[1..]);
            self.len -= 1;
        }
        self.entries[self.len] = entry;
        self.len += 1;
    }

    pub fn peek(self: *History) ?*const Entry {
        if (self.len == 0) return null;
        return &self.entries[self.len - 1];
    }

    pub fn pop(self: *History) void {
        self.len -= 1;
        self.entries[self.len].deinit();
    }
};

test "undo history owns snapshots, evicts oldest and only pops after success" {
    var history: History = .{};
    defer history.deinit();
    for (0..History.capacity + 2) |index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        const title = try arena.allocator().dupe(u8, "closed");
        history.push(.{
            .arena = arena,
            .snapshot = .{ .title_override = title, .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{} } } } },
            .index = index,
            .owner = index,
        });
    }
    try std.testing.expectEqual(History.capacity, history.len);
    try std.testing.expectEqual(History.capacity + 1, history.peek().?.index);
    for (0..History.capacity) |offset| {
        try std.testing.expectEqual(History.capacity + 1 - offset, history.peek().?.index);
        try std.testing.expectEqualStrings("closed", history.peek().?.snapshot.title_override.?);
        history.pop();
    }
    try std.testing.expect(history.peek() == null);
}
