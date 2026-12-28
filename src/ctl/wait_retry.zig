//! Whether a wait on a paired device goes on after contact was lost, and when
//! it asks again.
//!
//! The link never sends a request twice (remote_link.zig): one that typed or
//! started something might have run. A wait only looks, so `wisptermctl` may
//! repeat it. `Retry` decides that, without a clock or a network of its own.
//!
//! Two things make going on wrong:
//!
//!   * Surface ids are numbered from the start in every WispTerm process. If
//!     WispTerm was restarted meanwhile, the same id can be another terminal.
//!     The device names its process in the handshake (`Instance`); one that
//!     does not (WispTerm 1.52 and earlier) is only asked again about a label,
//!     which does not survive a restart.
//!   * A device ignores every handshake for a minute after five it does not
//!     accept, also those of other controllers. One that stays silent is asked
//!     less often, and fewer times than that.
const std = @import("std");
const remote_link = @import("remote_link.zig");
const protocol = @import("protocol.zig");

const Failure = remote_link.Failure;
const Instance = protocol.Instance;

pub const first_pause_ms: u32 = 1_000;
pub const longest_pause_ms: u32 = 15_000;
/// After a handshake nobody answered. The relay takes up to 50 seconds to
/// notice that a device is gone, and says "offline" only from then on.
pub const silence_pause_ms: u32 = 30_000;
/// Handshakes in a row that nobody answers before the wait ends.
pub const silence_limit: u8 = 4;

pub const Retry = struct {
    /// The wait names its terminal by label, not by surface id.
    by_label: bool,
    /// The device was there: what fails from here on was working before.
    reached: bool = false,
    /// The process that was there. Null before that, or if it does not say.
    instance: ?Instance = null,
    /// Contact is lost, since the last answer.
    lost: bool = false,
    pause_ms: u32 = first_pause_ms,
    silences: u8 = 0,

    /// For a wait on what an earlier request of the same command started.
    pub fn following(instance: ?Instance) Retry {
        return .{ .by_label = false, .reached = true, .instance = instance };
    }

    /// The device took the request, though its answer did not come: contact
    /// was lost in the first round, which can be long (the device holds it).
    pub fn accepted(self: *Retry, instance: ?Instance) void {
        if (self.reached) return;
        self.reached = true;
        self.instance = instance;
    }

    /// The device answered. False when it is not the process that answered
    /// before: what was waited for is gone.
    pub fn answered(self: *Retry, instance: ?Instance) bool {
        if (self.reached and !same(self.instance, instance)) return false;
        self.* = .{ .by_label = self.by_label, .reached = true, .instance = instance };
        return true;
    }

    /// A round got no answer, with `remaining_ms` of the wait left (null: it
    /// has no time limit). How long to pause before the next one, or null when
    /// there is to be none.
    pub fn failed(self: *Retry, failure: Failure, remaining_ms: ?i64) ?u32 {
        // Never worked: a wrong name or a device that is off should be
        // reported now, not after the whole timeout.
        if (!self.reached) return null;
        if (!self.by_label and self.instance == null) return null;
        const left = remaining_ms orelse std.math.maxInt(i64);
        if (left <= 0) return null;

        const pause = switch (failure) {
            .relay_unreachable,
            .relay_full,
            // Some other server's page, such as a captive portal's: the relay
            // did support this a moment ago.
            .relay_unsupported,
            .device_offline,
            .device_busy,
            .connection_lost,
            .session_reset,
            .timed_out,
            => pause: {
                self.silences = 0;
                const pause = self.pause_ms;
                self.pause_ms = @min(pause * 2, longest_pause_ms);
                break :pause pause;
            },
            .pairing_rejected => pause: {
                self.silences += 1;
                if (self.silences >= silence_limit) return null;
                break :pause silence_pause_ms;
            },
            .out_of_memory,
            .shutting_down,
            .pairing_unreadable,
            .too_many_links,
            .bad_relay_url,
            .relay_key_refused,
            .bad_handshake,
            .unsupported_version,
            .bad_response,
            .request_too_large,
            => return null,
        };
        self.lost = true;
        return @intCast(@min(pause, left));
    }

    fn same(a: ?Instance, b: ?Instance) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return std.mem.eql(u8, &x, &y);
    }
};

// ---- tests ----
const t = std.testing;
const remote_host = @import("remote_host.zig");
const one: Instance = "0123456789abcdef".*;
const two: Instance = "fedcba9876543210".*;

test "a wait that was working asks again, ever less often" {
    var retry: Retry = .{ .by_label = false };
    try t.expect(retry.answered(one));
    try t.expect(!retry.lost);
    for ([_]u32{ 1_000, 2_000, 4_000, 8_000, 15_000, 15_000 }) |pause| {
        try t.expectEqual(@as(?u32, pause), retry.failed(.relay_unreachable, null));
        try t.expect(retry.lost);
    }
    // Back, and lost again later: from the start.
    try t.expect(retry.answered(one));
    try t.expect(!retry.lost);
    try t.expectEqual(@as(?u32, 1_000), retry.failed(.connection_lost, null));
}

test "a device that never answered is not waited for" {
    var retry: Retry = .{ .by_label = true };
    try t.expectEqual(@as(?u32, null), retry.failed(.device_offline, null));
    // One that answered an earlier request of the command is.
    var after: Retry = .following(one);
    try t.expectEqual(@as(?u32, 1_000), after.failed(.device_offline, null));
}

test "contact lost in the first round of a wait is made again" {
    var retry: Retry = .{ .by_label = false };
    retry.accepted(one);
    try t.expectEqual(@as(?u32, 1_000), retry.failed(.connection_lost, null));
    // A session with another process that is lost in turn does not replace
    // the one that was waited on.
    retry.accepted(two);
    try t.expect(!retry.answered(two));
    try t.expect(retry.answered(one));
}

test "a pause never outlasts the wait, and with no time left there is none" {
    var retry: Retry = .following(one);
    try t.expectEqual(@as(?u32, 300), retry.failed(.connection_lost, 300));
    try t.expectEqual(@as(?u32, null), retry.failed(.connection_lost, 0));
    try t.expectEqual(@as(?u32, null), retry.failed(.connection_lost, -5));
}

test "another process is not taken for the one that was waited on" {
    var retry: Retry = .following(one);
    _ = retry.failed(.device_offline, null);
    try t.expect(!retry.answered(two));
    // Updated or downgraded: restarted either way.
    try t.expect(!retry.answered(null));
    var old: Retry = .following(null);
    try t.expect(!old.answered(one));
    try t.expect(old.answered(null));
}

test "a device that does not name its process is asked again about a label only" {
    var by_id: Retry = .{ .by_label = false };
    try t.expect(by_id.answered(null));
    try t.expectEqual(@as(?u32, null), by_id.failed(.connection_lost, null));
    var by_label: Retry = .{ .by_label = true };
    try t.expect(by_label.answered(null));
    try t.expectEqual(@as(?u32, 1_000), by_label.failed(.connection_lost, null));
}

test "silent handshakes end before the device shuts everyone out" {
    try t.expect(silence_limit < remote_host.open_failure_limit);
    var retry: Retry = .following(one);
    for (1..silence_limit) |_| try t.expectEqual(@as(?u32, silence_pause_ms), retry.failed(.pairing_rejected, null));
    try t.expectEqual(@as(?u32, null), retry.failed(.pairing_rejected, null));

    // In a row: once the relay says the device is offline, it was not refusing.
    retry = .following(one);
    for (1..silence_limit) |_| _ = retry.failed(.pairing_rejected, null);
    try t.expect(retry.failed(.device_offline, null) != null);
    try t.expectEqual(@as(?u32, silence_pause_ms), retry.failed(.pairing_rejected, null));
}

test "what asking again cannot mend ends the wait" {
    for ([_]Failure{ .relay_key_refused, .bad_handshake, .bad_relay_url, .unsupported_version, .pairing_unreadable }) |failure| {
        var retry: Retry = .following(one);
        try t.expectEqual(@as(?u32, null), retry.failed(failure, null));
    }
}
