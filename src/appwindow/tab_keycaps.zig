const std = @import("std");
const keybind = @import("../keybind.zig");
const dispatch = @import("../input/command_dispatch.zig");
const Modifiers = @import("../platform/input_events.zig").Modifiers;
const UiEffect = @import("ui_effect.zig").UiEffect;

pub const State = struct {
    digits: [9]u8 = @splat(0),

    pub fn digit(self: *const State, index: usize) ?u8 {
        if (index >= self.digits.len or self.digits[index] == 0) return null;
        return self.digits[index];
    }

    pub fn update(self: *State, bindings: *const keybind.Set, held: Modifiers, tab_count: usize) UiEffect {
        var next: State = .{};
        if (held.alt or held.super or held.ctrl or held.shift) {
            const mods: keybind.Mods = .{ .ctrl = held.ctrl, .shift = held.shift, .alt = held.alt, .win = held.super };
            for (bindings.items[0..bindings.len]) |binding| {
                if (binding.global or binding.scope != .app or !binding.trigger.mods.eql(mods)) continue;
                const key = binding.trigger.key_code;
                if (key < '0' or key > '9') continue;
                const command = dispatch.resolve(binding.action, .late) orelse continue;
                if (command == .switch_tab and command.switch_tab < tab_count) next.digits[command.switch_tab] = @intCast(key);
            }
        }
        if (std.mem.eql(u8, &self.digits, &next.digits)) return .none;
        self.* = next;
        return .repaint;
    }
};

test "tab hints match the configured modifiers and digits and redraw only on changes" {
    var state: State = .{};
    var set = keybind.Set.defaults();
    try std.testing.expect(state.update(&set, .{ .alt = true }, 12).needs_rebuild);
    try std.testing.expectEqual(@as(u8, '9'), state.digit(8).?);
    try std.testing.expectEqual(null, state.digit(9));
    try std.testing.expect(!state.update(&set, .{ .alt = true }, 12).needs_rebuild);
    try std.testing.expect(state.update(&set, .{ .alt = true, .shift = true }, 12).needs_rebuild);
    try std.testing.expectEqual(null, state.digit(0));
    try set.apply("ctrl+shift+7=switch_tab_1");
    _ = state.update(&set, .{ .alt = true }, 2);
    try std.testing.expectEqual(null, state.digit(0));
    try std.testing.expectEqual(@as(u8, '2'), state.digit(1).?);
    try std.testing.expectEqual(null, state.digit(2));
    _ = state.update(&set, .{ .ctrl = true, .shift = true }, 2);
    try std.testing.expectEqual(@as(u8, '7'), state.digit(0).?);
    try std.testing.expect(state.update(&set, .{}, 2).needs_rebuild);
    try std.testing.expectEqual(null, state.digit(0));
}
