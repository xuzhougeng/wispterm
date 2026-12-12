const std = @import("std");
const detector = @import("../terminal_agents/detector.zig");
const i18n = @import("../i18n.zig");

pub const Group = enum {
    waiting,
    working,
    done,
    idle,

    fn from(state: detector.State) Group {
        return switch (state) {
            .waiting_approval, .needs_input, .failed, .halted => .waiting,
            .running => .working,
            .done => .done,
            .idle, .none => .idle,
        };
    }

    pub fn title(self: Group) []const u8 {
        return i18n.s().session_groups[@backingInt(self)];
    }
};

pub const Target = struct {
    kind: enum { pane, chat, copilot },
    bytes: [128]u8 = undefined,
    len: usize = 0,

    pub fn id(self: *const Target) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn init(kind: @FieldType(Target, "kind"), value: []const u8) ?Target {
        var target = Target{ .kind = kind };
        if (value.len == 0 or value.len > target.bytes.len) return null;
        @memcpy(target.bytes[0..value.len], value);
        target.len = value.len;
        return target;
    }
};

pub const Row = struct {
    target: Target,
    state: detector.State,
    text: [384]u8 = undefined,
    len: usize = 0,

    pub fn label(self: *const Row) []const u8 {
        return self.text[0..self.len];
    }

    pub fn status(self: *const Row) []const u8 {
        const labels = i18n.s().session_states;
        return labels[@backingInt(self.state)];
    }

    fn write(self: *Row, text: []const u8) void {
        if (text.len == 0) return;
        var length = @min(text.len, self.text.len - self.len);
        while (length > 0 and length < text.len and text[length] & 0xc0 == 0x80) length -= 1;
        for (self.text[self.len..][0..length], text[0..length]) |*dest, byte| {
            dest.* = if (std.ascii.isControl(byte)) ' ' else byte;
        }
        self.len += length;
    }
};

pub const Item = union(enum) {
    header: struct { group: Group, count: usize },
    session: struct { index: usize, row: *const Row },
};

const groups = std.enums.values(Group);

pub const List = struct {
    buckets: [groups.len]std.ArrayListUnmanaged(Row) = @splat(.empty),
    len: usize = 0,
    item_count: usize = 0,

    pub fn deinit(self: *List) void {
        for (&self.buckets) |*bucket| bucket.deinit(std.heap.page_allocator);
        self.* = .{};
    }

    pub fn fingerprint(self: *const List) u64 {
        var hash = std.hash.Wyhash.init(0);
        for (self.buckets) |bucket| {
            for (bucket.items) |*row| {
                hash.update(&.{ @backingInt(row.state), @backingInt(row.target.kind) });
                hash.update(row.target.id());
                hash.update(row.label());
            }
        }
        return hash.final();
    }

    pub fn clear(self: *List) void {
        for (&self.buckets) |*bucket| bucket.clearRetainingCapacity();
        self.len = 0;
        self.item_count = 0;
    }

    pub fn add(self: *List, filter: []const u8, target: Target, det: detector.Detection, tab: usize, pane: usize, title: []const u8, message: []const u8) void {
        var row = Row{ .target = target, .state = det.state };
        var number: [32]u8 = undefined;
        row.write(det.app.displayName());
        row.write(std.mem.print(&number, "   {d}.{d}   ", .{ tab + 1, pane + 1 }) catch "   ");
        row.write(title);
        if (message.len > 0) {
            row.write("   ·   ");
            row.write(message);
        }
        const group = Group.from(det.state);
        if (filter.len > 0 and std.ascii.findIgnoreCase(row.label(), filter) == null and
            std.ascii.findIgnoreCase(row.status(), filter) == null and std.ascii.findIgnoreCase(group.title(), filter) == null) return;
        const bucket = &self.buckets[@backingInt(group)];
        bucket.append(std.heap.page_allocator, row) catch return;
        self.len += 1;
        self.item_count += if (bucket.items.len == 1) @as(usize, 2) else 1;
    }

    pub fn item(self: *const List, item_index: usize) ?Item {
        var index: usize = 0;
        var offset = item_index;
        for (self.buckets, groups) |bucket, group| {
            if (bucket.items.len == 0) continue;
            if (offset == 0) return .{ .header = .{ .group = group, .count = bucket.items.len } };
            offset -= 1;
            if (offset < bucket.items.len) return .{ .session = .{ .index = index + offset, .row = &bucket.items[offset] } };
            offset -= bucket.items.len;
            index += bucket.items.len;
        }
        return null;
    }

    pub fn position(self: *const List, selection: usize) usize {
        var index: usize = 0;
        var headers: usize = 0;
        for (self.buckets) |bucket| {
            if (bucket.items.len == 0) continue;
            headers += 1;
            index += bucket.items.len;
            if (selection < index) return selection + headers;
        }
        return 0;
    }

    pub fn selected(self: *const List, index: usize) ?Target {
        const entry = self.item(self.position(index)) orelse return null;
        return switch (entry) {
            .session => |session| session.row.target,
            .header => null,
        };
    }

    pub fn find(self: *const List, target: Target) ?usize {
        var index: usize = 0;
        for (self.buckets) |bucket| {
            for (bucket.items) |*row| {
                if (target.kind == row.target.kind and std.mem.eql(u8, target.id(), row.target.id())) return index;
                index += 1;
            }
        }
        return null;
    }
};

test "sessions group by attention, skip headers and preserve pane identity on reorder" {
    var list: List = .{};
    defer list.deinit();
    const first = Target.init(.pane, "a").?;
    const second = Target.init(.pane, "b").?;
    list.add("", first, .{ .app = .codex, .state = .running }, 1, 0, "backend", "tests");
    list.add("", second, .{ .app = .claude_code, .state = .needs_input }, 1, 1, "docs", "");
    try std.testing.expectEqual(4, list.item_count);
    try std.testing.expectEqual(Group.waiting, list.item(0).?.header.group);
    try std.testing.expectEqual(3, list.position(1));
    try std.testing.expectEqual(1, list.item(3).?.session.index);
    const target = list.selected(0).?;
    try std.testing.expectEqualStrings("b", target.id());
    list.clear();
    list.add("", first, .{ .app = .codex, .state = .running }, 1, 0, "backend", "");
    list.add("", second, .{ .app = .claude_code, .state = .done }, 1, 1, "docs", "");
    try std.testing.expectEqual(1, list.find(target).?);
    list.clear();
    list.add("TEST", first, .{ .app = .codex, .state = .running }, 1, 0, "backend", "running\ntests");
    list.add("TEST", second, .{ .app = .claude_code, .state = .done }, 1, 1, "docs", "");
    try std.testing.expectEqual(1, list.len);
    try std.testing.expectEqual(null, list.find(target));
    try std.testing.expectEqual(null, list.selected(1));
    try std.testing.expect(std.mem.endsWith(u8, list.item(1).?.session.row.label(), "running tests"));
}
