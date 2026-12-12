//! Per-PTY records for the Program Status Protocol (OSC 7501).
//! https://www.superlogical.com/rex/docs/build/program-status
//! libghostty-vt validates the wire input, answers queries and emits clear on
//! RIS. Its slices expire on the next parser call. Keep only owned records.
//! The render-state lock protects the records. UI readers use the atomic mirror.
const std = @import("std");
const status = @import("ghostty-vt").osc.program_status;
const detector = @import("detector.zig");
const Allocator = std.mem.Allocator;
pub const Report = status.Report;
pub const max_records = 64;

const Record = struct {
    report: Report,
    id: []const u8,
    app: ?[]const u8,

    fn init(a: Allocator, input: Report) !Record {
        const owned: Report = .{ .state = input.state, .data = try a.dupe(u8, input.data) };
        return .{ .report = owned, .id = owned.readOption(.id) orelse "", .app = owned.readOption(.app) };
    }

    fn state(self: Record) detector.State {
        return switch (self.report.state) {
            .idle => .idle,
            .working => .running,
            .done => .done,
            .@"error" => .failed,
            .blocked => if (self.report.readOption(.kind) == .permission) .waiting_approval else .needs_input,
            .clear => unreachable,
        };
    }
};

pub const Store = struct {
    // Oldest first. Replacement refreshes recency, including at capacity.
    entries: std.ArrayListUnmanaged(Record) = .empty,
    selected: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn deinit(self: *Store, a: Allocator) void {
        for (self.entries.items) |entry| a.free(entry.report.data);
        self.entries.deinit(a);
    }

    fn remove(self: *Store, a: Allocator, i: usize) void {
        a.free(self.entries.orderedRemove(i).report.data);
    }

    pub fn apply(self: *Store, a: Allocator, input: Report) !void {
        const id = input.readOption(.id) orelse "";
        if (input.state == .clear) {
            var i = self.entries.items.len;
            while (i > 0) {
                i -= 1;
                const key = self.entries.items[i].id;
                if (id.len == 0 or std.mem.eql(u8, id, key) or
                    (key.len > id.len and key[id.len] == '/' and std.mem.startsWith(u8, key, id)))
                    self.remove(a, i);
            }
        } else {
            const next = try Record.init(a, input);
            errdefer a.free(next.report.data);
            if (self.find(id)) |i| {
                self.remove(a, i);
            } else if (self.entries.items.len == max_records) {
                self.remove(a, 0);
            }
            try self.entries.append(a, next);
        }
        self.publish();
    }

    /// Reaching a shell prompt or process exit ends transient work. Keep
    /// results available after exit, including records whose parent expired.
    pub fn endCommand(self: *Store, a: Allocator) void {
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            switch (self.entries.items[i].report.state) {
                .done, .@"error" => {},
                else => self.remove(a, i),
            }
        }
        self.publish();
    }

    fn find(self: *const Store, id: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, i| {
            if (std.mem.eql(u8, id, entry.id)) return i;
        }
        return null;
    }

    fn inheritedApp(self: *const Store, entry: Record) ?[]const u8 {
        if (entry.app) |app| return app;
        var id = entry.id;
        while (id.len > 0) {
            id = id[0 .. std.mem.lastIndexOfScalar(u8, id, '/') orelse 0];
            if (self.find(id)) |i| {
                if (self.entries.items[i].app) |app| return app;
            }
        }
        return null;
    }

    fn primary(self: *const Store) ?Record {
        var best: ?Record = null;
        for (self.entries.items) |entry| {
            if (best == null or detector.rank(entry.state()) >= detector.rank(best.?.state())) best = entry;
        }
        return best;
    }

    pub fn primaryMessage(self: *const Store, buffer: []u8) []const u8 {
        const entry = self.primary() orelse return "";
        var writer: std.Io.Writer = .fixed(buffer);
        entry.report.writeText(.msg, &writer) catch return "";
        return writer.buffered();
    }

    fn publish(self: *Store) void {
        const entry = self.primary() orelse return self.selected.store(0, .release);
        const name = self.inheritedApp(entry) orelse "";
        const app = detector.appFromLabel(name) orelse detector.appFromProcessName(name);
        const det: detector.Detection = .{
            .app = if (app.isTerminalAgent()) app else .program,
            .state = entry.state(),
            .confidence = 100,
        };
        self.selected.store(det.pack(), .release);
    }

    pub fn detection(self: *const Store) ?detector.Detection {
        const packed_value = self.selected.load(.acquire);
        return if (packed_value == 0) null else detector.Detection.unpack(packed_value);
    }

    /// Owned JSON for the controlling client only. Never echo record contents
    /// to the PTY, parse the message as a command, or use it as a session path.
    pub fn primaryJson(self: *const Store, a: Allocator) !?[]u8 {
        const entry = self.primary() orelse return null;
        var title_buf: [status.max_title_bytes]u8 = undefined;
        var msg_buf: [status.max_msg_bytes]u8 = undefined;
        var title: std.Io.Writer = .fixed(&title_buf);
        var msg: std.Io.Writer = .fixed(&msg_buf);
        try entry.report.writeText(.title, &title);
        try entry.report.writeText(.msg, &msg);
        return try std.json.Stringify.valueAlloc(a, .{
            .id = entry.id,
            .state = @tagName(entry.report.state),
            .app = self.inheritedApp(entry),
            .kind = if (entry.report.readOption(.kind)) |k| @tagName(k) else null,
            .progress = entry.report.readOption(.progress),
            .title = title.buffered(),
            .msg = msg.buffered(),
        }, .{});
    }
};

test "status replacement, inherited app, sibling prefix, eviction and recency" {
    const a = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(a);
    try store.apply(a, .{ .state = .working, .data = "app=claude-code" });
    try store.apply(a, .{ .state = .idle, .data = "id=a:app=codex" });
    try store.apply(a, .{ .state = .blocked, .data = "id=a/b:kind=permission:progress=14" });
    try std.testing.expectEqual(.codex, store.detection().?.app);
    try std.testing.expectEqual(.waiting_approval, store.detection().?.state);
    try store.apply(a, .{ .state = .idle, .data = "id=a" });
    try std.testing.expectEqual(.claude_code, store.detection().?.app);
    try store.apply(a, .{ .state = .done, .data = "id=ab" });
    try store.apply(a, .{ .state = .clear, .data = "id=a" });
    try std.testing.expectEqual(2, store.entries.items.len);
    store.endCommand(a);
    try std.testing.expectEqual(.done, store.detection().?.state);
    try store.apply(a, .{ .state = .clear });
    for (0..max_records) |i| {
        var buf: [24]u8 = undefined;
        try store.apply(a, .{ .state = .idle, .data = try std.mem.print(&buf, "id={d}", .{i}) });
    }
    try store.apply(a, .{ .state = .working, .data = "id=0" });
    try store.apply(a, .{ .state = .done, .data = "id=next" });
    try std.testing.expectEqual(max_records, store.entries.items.len);
    try std.testing.expect(store.find("0") != null and store.find("1") == null);
}
