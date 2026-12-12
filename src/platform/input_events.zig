const std = @import("std");

pub const KeyCode = usize;

pub const key_backspace: KeyCode = 0x08;
pub const key_tab: KeyCode = 0x09;
pub const key_space: KeyCode = 0x20;
pub const key_enter: KeyCode = 0x0D;
pub const key_shift: KeyCode = 0x10;
pub const key_control: KeyCode = 0x11;
pub const key_alt: KeyCode = 0x12;
pub const key_escape: KeyCode = 0x1B;
pub const key_page_up: KeyCode = 0x21;
pub const key_page_down: KeyCode = 0x22;
pub const key_end: KeyCode = 0x23;
pub const key_home: KeyCode = 0x24;
pub const key_left: KeyCode = 0x25;
pub const key_up: KeyCode = 0x26;
pub const key_right: KeyCode = 0x27;
pub const key_down: KeyCode = 0x28;
pub const key_f1: KeyCode = 0x70;
pub const key_f2: KeyCode = 0x71;
pub const key_f3: KeyCode = 0x72;
pub const key_f4: KeyCode = 0x73;
pub const key_f5: KeyCode = 0x74;
pub const key_f6: KeyCode = 0x75;
pub const key_f7: KeyCode = 0x76;
pub const key_f8: KeyCode = 0x77;
pub const key_f9: KeyCode = 0x78;
pub const key_f10: KeyCode = 0x79;
pub const key_f11: KeyCode = 0x7A;
pub const key_f12: KeyCode = 0x7B;
pub const key_insert: KeyCode = 0x2D;
pub const key_delete: KeyCode = 0x2E;
pub const key_left_shift: KeyCode = 0xA0;
pub const key_right_shift: KeyCode = 0xA1;
pub const key_left_control: KeyCode = 0xA2;
pub const key_right_control: KeyCode = 0xA3;
pub const key_left_alt: KeyCode = 0xA4;
pub const key_right_alt: KeyCode = 0xA5;

pub const Modifiers = struct {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,
};

pub const KeyEvent = struct {
    key_code: KeyCode,
    ctrl: bool,
    shift: bool,
    alt: bool,
    super: bool = false,
};

pub const CharEvent = struct {
    codepoint: u21,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,

    /// True when the character is text to insert rather than part of a
    /// Ctrl/Alt chord. Ctrl and Alt held together is how Windows reports
    /// AltGr, which international layouts need for `@`, `{`, `[`, `\` and
    /// friends, so that counts as text too. Super is the caller's to judge.
    pub fn isTextInput(self: CharEvent) bool {
        return self.ctrl == self.alt;
    }
};

/// Reassembles UTF-16 code units that arrive one at a time (Win32 WM_CHAR
/// delivers an astral character such as an emoji as two messages) into
/// codepoints. A high surrogate is held until its low half arrives; an
/// unpaired half is dropped instead of being reported as a bogus codepoint.
pub const Utf16Assembler = struct {
    pending_high: u16 = 0,

    pub fn feed(self: *Utf16Assembler, unit: u16) ?u21 {
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            self.pending_high = unit;
            return null;
        }
        const high = self.pending_high;
        self.pending_high = 0;
        if (unit >= 0xDC00 and unit <= 0xDFFF) {
            if (high == 0) return null;
            return @intCast(0x10000 + ((@as(u32, high) - 0xD800) << 10) + (@as(u32, unit) - 0xDC00));
        }
        return unit;
    }
};

test "Utf16Assembler pairs surrogates and drops unpaired halves" {
    var a: Utf16Assembler = .{};
    try std.testing.expectEqual(@as(?u21, 'a'), a.feed('a'));
    // U+1F600 = D83D DE00
    try std.testing.expectEqual(@as(?u21, null), a.feed(0xD83D));
    try std.testing.expectEqual(@as(?u21, 0x1F600), a.feed(0xDE00));
    // Lone low surrogate, then a high surrogate followed by a BMP unit.
    try std.testing.expectEqual(@as(?u21, null), a.feed(0xDE00));
    try std.testing.expectEqual(@as(?u21, null), a.feed(0xD83D));
    try std.testing.expectEqual(@as(?u21, 'b'), a.feed('b'));
    try std.testing.expectEqual(@as(?u21, 0x4F60), a.feed(0x4F60));
}

pub const MouseButton = enum { left, right, middle };
pub const MouseButtonAction = enum { press, release, double_click };

pub const MouseButtonEvent = struct {
    button: MouseButton,
    action: MouseButtonAction,
    x: i32,
    y: i32,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,
};

pub const MouseMoveEvent = struct {
    x: i32,
    y: i32,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,
};

pub const MouseWheelEvent = struct {
    delta: i16,
    xpos: i32,
    ypos: i32,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
};

test "platform input events expose backend-neutral keyboard and mouse shapes" {
    const key = KeyEvent{ .key_code = key_left, .ctrl = true, .shift = false, .alt = true };
    try std.testing.expectEqual(key_left, key.key_code);
    try std.testing.expect(key.ctrl);
    try std.testing.expect(!key.shift);
    try std.testing.expect(key.alt);

    const button = MouseButtonEvent{ .button = .left, .action = .press, .x = 10, .y = 20 };
    try std.testing.expectEqual(MouseButton.left, button.button);
    try std.testing.expectEqual(MouseButtonAction.press, button.action);
    try std.testing.expectEqual(@as(i32, 10), button.x);
    try std.testing.expectEqual(@as(i32, 20), button.y);
}

test "platform input events expose key code constants used by input logic" {
    try std.testing.expectEqual(@as(KeyCode, 0x0D), key_enter);
    try std.testing.expectEqual(@as(KeyCode, 0x1B), key_escape);
    try std.testing.expectEqual(@as(KeyCode, 0x25), key_left);
    try std.testing.expectEqual(@as(KeyCode, 0x26), key_up);
    try std.testing.expectEqual(@as(KeyCode, 0x2E), key_delete);
    try std.testing.expectEqual(@as(KeyCode, 0x70), key_f1);
    try std.testing.expectEqual(@as(KeyCode, 0x71), key_f2);
    try std.testing.expectEqual(@as(KeyCode, 0x7B), key_f12);
}

test "char events treat AltGr (Ctrl+Alt) as text and lone Ctrl or Alt as a chord" {
    try std.testing.expect((CharEvent{ .codepoint = 'a' }).isTextInput());
    try std.testing.expect((CharEvent{ .codepoint = '@', .ctrl = true, .alt = true }).isTextInput());
    try std.testing.expect(!(CharEvent{ .codepoint = 'a', .ctrl = true }).isTextInput());
    try std.testing.expect(!(CharEvent{ .codepoint = 'a', .alt = true }).isTextInput());
}
