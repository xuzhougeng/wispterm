//! Outbound message queue of the relay client (`remote_client.zig`), with two
//! lanes that fail in opposite ways when the relay is slower than the app.
//!
//! - The stream lane carries `layout` and `output-bytes`. It is a live view:
//!   when it is full the oldest message is dropped, because a browser would
//!   rather miss old output than fall behind.
//! - The ctl lane carries device-control frames (`ctl-*`, see
//!   `ctl/remote_frame.zig`). A response is several frames a controller
//!   reassembles, so losing an old one corrupts a reply that is already on its
//!   way. When this lane is full the new frame is refused instead, and the
//!   sender (the remote host) gives up on that session.
//!
//! `pop` serves the ctl lane first: a burst of terminal output must not delay,
//! let alone evict, the answer a controller is waiting for.
//!
//! Not thread-safe; the client holds its mutex around every call. Messages are
//! owned slices allocated with the allocator passed to each call.

const std = @import("std");

pub const stream_limit: usize = 512;

/// Enough for the largest response the remote host sends (4 MiB of plaintext
/// in 96 KiB fragments is 43 frames) from every controller at once.
pub const ctl_limit: usize = 256;

pub const SendQueue = struct {
    stream: std.ArrayListUnmanaged([]u8) = .empty,
    ctl: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn deinit(self: *SendQueue, allocator: std.mem.Allocator) void {
        freeAll(&self.stream, allocator);
        freeAll(&self.ctl, allocator);
        self.stream.deinit(allocator);
        self.ctl.deinit(allocator);
    }

    pub fn isEmpty(self: *const SendQueue) bool {
        return self.stream.items.len == 0 and self.ctl.items.len == 0;
    }

    /// Takes ownership of `message` whatever happens: the oldest stream
    /// message makes room for it, and it is freed if it cannot be stored.
    pub fn pushStream(self: *SendQueue, allocator: std.mem.Allocator, message: []u8) void {
        while (self.stream.items.len >= stream_limit) {
            allocator.free(self.stream.orderedRemove(0));
        }
        self.stream.append(allocator, message) catch allocator.free(message);
    }

    /// Takes ownership of `message` only when it returns true. False means the
    /// lane is full (or out of memory) and the caller still owns the frame.
    pub fn pushCtl(self: *SendQueue, allocator: std.mem.Allocator, message: []u8) bool {
        if (self.ctl.items.len >= ctl_limit) return false;
        self.ctl.append(allocator, message) catch return false;
        return true;
    }

    /// The next message to send; the caller owns it.
    pub fn pop(self: *SendQueue) ?[]u8 {
        if (self.ctl.items.len != 0) return self.ctl.orderedRemove(0);
        if (self.stream.items.len != 0) return self.stream.orderedRemove(0);
        return null;
    }

    /// Forget every pending ctl frame. Called when the relay connection is
    /// lost: the sessions those frames belong to end with it, so sending them
    /// on the next connection would only confuse the controllers.
    pub fn clearCtl(self: *SendQueue, allocator: std.mem.Allocator) void {
        freeAll(&self.ctl, allocator);
    }

    /// Forget what is queued of the live view. Called when nobody is watching
    /// any more; whoever comes next starts from a new layout.
    pub fn clearStream(self: *SendQueue, allocator: std.mem.Allocator) void {
        freeAll(&self.stream, allocator);
    }

    fn freeAll(list: *std.ArrayListUnmanaged([]u8), allocator: std.mem.Allocator) void {
        for (list.items) |message| allocator.free(message);
        list.clearRetainingCapacity();
    }
};

// ---- tests ----
const t = std.testing;

fn msg(text: []const u8) []u8 {
    return t.allocator.dupe(u8, text) catch @panic("oom");
}

fn expectPop(queue: *SendQueue, expected: []const u8) !void {
    const got = queue.pop() orelse return error.TestExpectedEqual;
    defer t.allocator.free(got);
    try t.expectEqualStrings(expected, got);
}

test "ctl frames are sent before stream messages, each lane in order" {
    var queue: SendQueue = .{};
    defer queue.deinit(t.allocator);

    queue.pushStream(t.allocator, msg("out-1"));
    queue.pushStream(t.allocator, msg("out-2"));
    try t.expect(queue.pushCtl(t.allocator, msg("ctl-1")));
    try t.expect(queue.pushCtl(t.allocator, msg("ctl-2")));

    try expectPop(&queue, "ctl-1");
    try expectPop(&queue, "ctl-2");
    try expectPop(&queue, "out-1");
    try expectPop(&queue, "out-2");
    try t.expect(queue.pop() == null);
    try t.expect(queue.isEmpty());
}

test "a full stream lane drops its oldest message and never touches ctl frames" {
    var queue: SendQueue = .{};
    defer queue.deinit(t.allocator);

    try t.expect(queue.pushCtl(t.allocator, msg("ctl-kept")));
    var buf: [16]u8 = undefined;
    for (0..stream_limit + 3) |i| {
        queue.pushStream(t.allocator, msg(try std.mem.print(&buf, "out-{d}", .{i})));
    }
    try t.expectEqual(stream_limit, queue.stream.items.len);

    try expectPop(&queue, "ctl-kept");
    // 0, 1 and 2 made room for the last three.
    try expectPop(&queue, "out-3");
}

test "a full ctl lane refuses the new frame and keeps the ones already queued" {
    var queue: SendQueue = .{};
    defer queue.deinit(t.allocator);

    var buf: [16]u8 = undefined;
    for (0..ctl_limit) |i| {
        try t.expect(queue.pushCtl(t.allocator, msg(try std.mem.print(&buf, "ctl-{d}", .{i}))));
    }
    const refused = msg("ctl-late");
    defer t.allocator.free(refused);
    try t.expect(!queue.pushCtl(t.allocator, refused));
    try t.expectEqual(ctl_limit, queue.ctl.items.len);
    try expectPop(&queue, "ctl-0");
}

test "clearStream forgets the live view and leaves the ctl lane alone" {
    var queue: SendQueue = .{};
    defer queue.deinit(t.allocator);

    queue.pushStream(t.allocator, msg("out-1"));
    try t.expect(queue.pushCtl(t.allocator, msg("ctl-1")));
    queue.clearStream(t.allocator);

    try expectPop(&queue, "ctl-1");
    try t.expect(queue.isEmpty());
}

test "clearCtl forgets pending ctl frames and leaves the stream lane alone" {
    var queue: SendQueue = .{};
    defer queue.deinit(t.allocator);

    queue.pushStream(t.allocator, msg("out-1"));
    try t.expect(queue.pushCtl(t.allocator, msg("ctl-1")));
    queue.clearCtl(t.allocator);

    try t.expect(!queue.isEmpty());
    try expectPop(&queue, "out-1");
    try t.expect(queue.pop() == null);
}
