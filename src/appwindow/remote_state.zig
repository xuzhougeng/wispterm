const std = @import("std");

pub const MAX_REMOTE_AI_SINKS: usize = 32;

/// Which conversation of a tab remote input is for.
pub const AiInputTarget = enum { chat, copilot };

pub const AiInputSink = struct {
    native_handle_bits: usize = 0,
    tab_index: usize = 0,
    target: AiInputTarget = .chat,
    registered: bool = false,
};

pub const State = struct {
    layout_last_ms: i64 = 0,
    /// A layout was asked for and not sent yet, because the interval had not
    /// passed. The main loop owes it one trailing send.
    layout_pending: bool = false,
    ai_sinks: [MAX_REMOTE_AI_SINKS]AiInputSink = @splat(.{}),
    /// Separate from `ai_sinks`: the hub keeps a pointer to each sink, and a
    /// tab index can change from an AI Chat tab to a terminal tab.
    copilot_sinks: [MAX_REMOTE_AI_SINKS]AiInputSink = @splat(.{}),
    last_transfer_notification_seq: u64 = 0,

    pub fn shouldSendLayout(self: *State, now_ms: i64, interval_ms: i64) bool {
        if (self.layoutWaitMs(now_ms, interval_ms) > 0) {
            self.layout_pending = true;
            return false;
        }
        self.layout_last_ms = now_ms;
        self.layout_pending = false;
        return true;
    }

    /// Milliseconds until the next layout may go out; 0 when it may go now.
    pub fn layoutWaitMs(self: *const State, now_ms: i64, interval_ms: i64) i64 {
        if (self.layout_last_ms == 0) return 0;
        const elapsed = now_ms - self.layout_last_ms;
        // The wall clock may step back; never hold a layout for that long.
        if (elapsed < 0) return 0;
        return @max(0, interval_ms - elapsed);
    }

    pub fn forceNextLayout(self: *State) void {
        self.layout_last_ms = 0;
    }

    pub fn recordAiSink(self: *State, tab_index: usize, native_handle_bits: usize) ?*AiInputSink {
        if (tab_index >= self.ai_sinks.len) return null;
        self.ai_sinks[tab_index] = .{ .native_handle_bits = native_handle_bits, .tab_index = tab_index, .registered = true };
        return &self.ai_sinks[tab_index];
    }

    pub fn recordCopilotSink(self: *State, tab_index: usize, native_handle_bits: usize) ?*AiInputSink {
        if (tab_index >= self.copilot_sinks.len) return null;
        self.copilot_sinks[tab_index] = .{
            .native_handle_bits = native_handle_bits,
            .tab_index = tab_index,
            .target = .copilot,
            .registered = true,
        };
        return &self.copilot_sinks[tab_index];
    }

    pub fn aiSink(self: *State, tab_index: usize) ?*AiInputSink {
        if (tab_index >= self.ai_sinks.len) return null;
        if (!self.ai_sinks[tab_index].registered) return null;
        return &self.ai_sinks[tab_index];
    }

    pub fn acceptTransferNotification(self: *State, seq: u64) bool {
        if (seq == self.last_transfer_notification_seq) return false;
        self.last_transfer_notification_seq = seq;
        return true;
    }
};

test "remote state throttles layout sends and can force the next layout" {
    var state = State{};

    try std.testing.expect(state.shouldSendLayout(1_000, 250));
    try std.testing.expect(!state.shouldSendLayout(1_100, 250));

    state.forceNextLayout();
    try std.testing.expect(state.shouldSendLayout(1_101, 250));
}

test "remote state: a throttled layout is owed once, after the interval" {
    var state = State{};

    try std.testing.expect(state.shouldSendLayout(1_000, 250));
    try std.testing.expect(!state.layout_pending);

    // Two changes inside the interval: both dropped, one trailing send owed.
    try std.testing.expect(!state.shouldSendLayout(1_100, 250));
    try std.testing.expect(!state.shouldSendLayout(1_200, 250));
    try std.testing.expect(state.layout_pending);
    try std.testing.expectEqual(@as(i64, 50), state.layoutWaitMs(1_200, 250));

    try std.testing.expectEqual(@as(i64, 0), state.layoutWaitMs(1_250, 250));
    try std.testing.expect(state.shouldSendLayout(1_250, 250));
    try std.testing.expect(!state.layout_pending);
}

test "remote state: a clock that steps back does not hold the layout" {
    var state = State{};
    try std.testing.expect(state.shouldSendLayout(100_000, 250));
    try std.testing.expectEqual(@as(i64, 0), state.layoutWaitMs(5_000, 250));
    try std.testing.expect(state.shouldSendLayout(5_000, 250));
}

test "remote state records ai input sinks by index" {
    var state = State{};

    const sink = state.recordAiSink(2, 0x1234).?;
    try std.testing.expectEqual(@as(usize, 2), sink.tab_index);
    try std.testing.expectEqual(@as(usize, 0x1234), sink.native_handle_bits);
    try std.testing.expect(sink.registered);

    try std.testing.expectEqual(sink, state.aiSink(2).?);
    try std.testing.expectEqual(@as(?*AiInputSink, null), state.recordAiSink(MAX_REMOTE_AI_SINKS, 1));
}

test "remote state keeps the copilot sink of a tab apart from its chat sink" {
    var state = State{};
    const chat = state.recordAiSink(1, 0x10).?;
    const copilot = state.recordCopilotSink(1, 0x10).?;
    try std.testing.expect(chat != copilot);
    try std.testing.expectEqual(AiInputTarget.chat, chat.target);
    try std.testing.expectEqual(AiInputTarget.copilot, copilot.target);
    try std.testing.expectEqual(@as(?*AiInputSink, null), state.recordCopilotSink(MAX_REMOTE_AI_SINKS, 1));
}

test "remote state dedupes transfer notifications by sequence" {
    var state = State{};

    try std.testing.expect(state.acceptTransferNotification(10));
    try std.testing.expect(!state.acceptTransferNotification(10));
    try std.testing.expect(state.acceptTransferNotification(11));
}
