//! State of the two pairing forms. Both are Form dialogs drawn inside the
//! session-launcher box: a column of rows under a title and a one-line
//! instruction.
//!
//!   controller  "Pair Controlling Device", on the computer to be controlled:
//!               name the other device, choose read or write, get a pairing
//!               string to carry over.
//!   device      "Add Remote Device", on the controlling computer: paste that
//!               string, confirm the name.
//!
//! Pure: no file, no clipboard, no text. `pair_ui.zig` owns the instance,
//! does the work an `Action` asks for and supplies the wording.
//! Spec: docs/protocols/device-control.md
const std = @import("std");
const input_key = @import("../input/key.zig");
const protocol = @import("protocol.zig");
const peers_mod = @import("peers.zig");

pub const NAME_MAX = peers_mod.max_name_len;
/// Room for the longest pairing string the other side would accept.
pub const CODE_MAX = 4096 + 16;

pub const Kind = enum { controller, device };

pub const Stage = enum {
    /// Filling in the fields.
    edit,
    /// Controller form only: paired, the pairing string is on show.
    done,
    /// Controller form only: this instance cannot be paired with as it is.
    blocked,
};

/// Why a controller cannot be paired with this instance yet.
pub const Block = enum {
    /// No relay connection is configured for this run.
    remote_off,
    /// It is on the relay under a key that changes at every start.
    no_fixed_key,
};

pub const Row = enum {
    /// The other device's name: text.
    name,
    /// Controller form: read or write.
    access,
    /// The pairing string: pasted (device form) or shown (controller, done).
    code,
    submit,
    copy,
    /// Controller form, done: this instance's own setting stands in the way.
    notice,
    cancel,
    close,
};

/// What the host does after a key or click.
pub const Action = enum { none, submit, copy, close };

/// What the instruction line says instead of the usual guidance.
pub const Note = enum {
    none,
    name_invalid,
    /// The name is taken: submitting again replaces that entry.
    confirm_replace,
    code_missing,
    code_invalid,
    store_unreadable,
    store_unwritable,
    copied,
    copy_failed,
};

/// How this instance's own `agent-control-remote` limits a new pairing.
pub const Limit = enum {
    none,
    /// It is off: the device cannot connect until it is switched on.
    off,
    /// It is `read` and the device was granted `write`.
    read_only,
};

const controller_edit = [_]Row{ .name, .access, .submit, .cancel };
const controller_done = [_]Row{ .code, .copy, .close };
const controller_done_limited = [_]Row{ .code, .copy, .notice, .close };
const controller_blocked = [_]Row{.close};
const device_edit = [_]Row{ .code, .name, .submit, .cancel };

pub const State = struct {
    visible: bool = false,
    kind: Kind = .controller,
    stage: Stage = .edit,
    block: Block = .remote_off,
    focus: usize = 0,
    name_buf: [NAME_MAX]u8 = undefined,
    name_len: usize = 0,
    /// Device form: the name was typed, so it no longer follows the pairing
    /// string's own.
    name_typed: bool = false,
    access: protocol.Access = .read,
    code_buf: [CODE_MAX]u8 = undefined,
    code_len: usize = 0,
    note: Note = .none,
    replace_armed: bool = false,
    limit: Limit = .none,

    /// Open the controller form, or say why it cannot be used.
    pub fn openController(self: *State, block: ?Block) void {
        self.reset();
        self.kind = .controller;
        if (block) |why| {
            self.stage = .blocked;
            self.block = why;
        }
        self.visible = true;
    }

    pub fn openDevice(self: *State) void {
        self.reset();
        self.kind = .device;
        self.visible = true;
    }

    /// Close, and leave no pairing string behind.
    pub fn hide(self: *State) void {
        self.reset();
    }

    fn reset(self: *State) void {
        self.* = .{};
        // Last: the default of `code_buf` is undefined, so the assignment
        // above may leave the old bytes or fill it with a debug pattern.
        std.crypto.secureZero(u8, &self.code_buf);
    }

    pub fn rows(self: *const State) []const Row {
        return switch (self.kind) {
            .device => &device_edit,
            .controller => switch (self.stage) {
                .edit => &controller_edit,
                .done => if (self.limit == .none) &controller_done else &controller_done_limited,
                .blocked => &controller_blocked,
            },
        };
    }

    pub fn rowCount(self: *const State) usize {
        return self.rows().len;
    }

    pub fn focusedRow(self: *const State) Row {
        const list = self.rows();
        return list[@min(self.focus, list.len - 1)];
    }

    pub fn name(self: *const State) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn code(self: *const State) []const u8 {
        return self.code_buf[0..self.code_len];
    }

    /// The text field under the focus, if it can be typed into.
    fn editing(self: *const State) ?Row {
        if (self.stage != .edit) return null;
        return switch (self.focusedRow()) {
            .name => .name,
            .code => .code,
            else => null,
        };
    }

    fn touched(self: *State) void {
        self.note = .none;
        self.replace_armed = false;
    }

    /// Typed or pasted text. Returns whether anything changed.
    pub fn insert(self: *State, bytes: []const u8) bool {
        const field = self.editing() orelse return false;
        const before = self.name_len + self.code_len;
        switch (field) {
            .name => {
                appendText(&self.name_buf, &self.name_len, bytes, .text);
                self.name_typed = true;
            },
            .code => appendText(&self.code_buf, &self.code_len, bytes, .token),
            else => unreachable,
        }
        if (self.name_len + self.code_len == before) return false;
        self.touched();
        return true;
    }

    /// Pasted text. A pairing string goes to its field wherever the focus is
    /// and replaces what was there: nobody pastes half of one.
    pub fn paste(self: *State, text: []const u8) bool {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (self.kind == .device and self.stage == .edit and std.mem.startsWith(u8, trimmed, peers_mod.pairing_prefix)) {
            self.clearCode();
            appendText(&self.code_buf, &self.code_len, trimmed, .token);
            self.touched();
            return true;
        }
        return self.insert(text);
    }

    fn clearCode(self: *State) void {
        std.crypto.secureZero(u8, &self.code_buf);
        self.code_len = 0;
    }

    /// Backspace: one character of the name, all of the pairing string.
    pub fn backspace(self: *State) bool {
        const field = self.editing() orelse return false;
        switch (field) {
            .name => {
                if (self.name_len == 0) return false;
                var end = self.name_len - 1;
                while (end > 0 and (self.name_buf[end] & 0xC0) == 0x80) end -= 1;
                self.name_len = end;
                self.name_typed = true;
            },
            .code => {
                if (self.code_len == 0) return false;
                self.clearCode();
            },
            else => unreachable,
        }
        self.touched();
        return true;
    }

    /// Device form: the pairing string names the device. Use that name until
    /// the user types one.
    pub fn suggestName(self: *State, suggested: []const u8) void {
        if (self.kind != .device or self.name_typed) return;
        self.name_len = 0;
        appendText(&self.name_buf, &self.name_len, suggested, .text);
    }

    fn moveFocus(self: *State, delta: isize) void {
        const count: isize = @intCast(self.rowCount());
        const current: isize = @intCast(@min(self.focus, self.rowCount() - 1));
        self.focus = @intCast(@mod(current + delta, count));
        self.replace_armed = false;
        if (self.note == .confirm_replace) self.note = .none;
    }

    fn toggleAccess(self: *State) void {
        self.access = if (self.access == .read) .write else .read;
        self.touched();
    }

    pub fn handleKey(self: *State, ev: input_key.KeyEvent) Action {
        switch (ev.key) {
            .escape => return .close,
            .tab, .arrow_down => self.moveFocus(1),
            .arrow_up => self.moveFocus(-1),
            .arrow_left, .arrow_right => if (self.stage == .edit and self.focusedRow() == .access) self.toggleAccess(),
            .backspace, .delete => _ = self.backspace(),
            .enter => return self.activate(),
            else => {},
        }
        return .none;
    }

    /// A click on a row: focus it. True if it is a row to `activate`; a text
    /// field only takes the focus.
    pub fn click(self: *State, row_index: usize) bool {
        if (row_index >= self.rowCount()) return false;
        if (row_index != self.focus) {
            self.focus = row_index;
            self.replace_armed = false;
            if (self.note == .confirm_replace) self.note = .none;
        }
        return self.editing() == null;
    }

    /// Enter on the focused row.
    pub fn activate(self: *State) Action {
        switch (self.focusedRow()) {
            // Enter in a field moves on, as Tab does.
            .name => self.moveFocus(1),
            .code => {
                if (self.stage == .done) return .copy;
                self.moveFocus(1);
            },
            .access => self.toggleAccess(),
            .notice => {},
            .submit => return .submit,
            .copy => return .copy,
            .cancel, .close => return .close,
        }
        return .none;
    }

    /// Submitting found the name taken: the next submit replaces that entry.
    pub fn armReplace(self: *State) void {
        self.replace_armed = true;
        self.note = .confirm_replace;
    }

    pub fn fail(self: *State, note: Note) void {
        self.replace_armed = false;
        self.note = note;
    }

    /// Controller form: paired. Show `pairing` once. False if it does not
    /// fit, in which case nothing is kept.
    pub fn showPairing(self: *State, pairing: []const u8, limit: Limit) bool {
        if (pairing.len == 0 or pairing.len > CODE_MAX) return false;
        self.clearCode();
        @memcpy(self.code_buf[0..pairing.len], pairing);
        self.code_len = pairing.len;
        self.stage = .done;
        self.limit = limit;
        self.note = .none;
        self.replace_armed = false;
        self.focus = 1; // Copy
        return true;
    }
};

const TextKind = enum {
    /// A name: anything but control characters.
    text,
    /// A pairing string: no whitespace inside, whatever the clipboard added.
    token,
};

/// Append what fits of `bytes`, whole UTF-8 sequences only.
fn appendText(buf: []u8, len: *usize, bytes: []const u8, kind: TextKind) void {
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            i += 1;
            continue;
        };
        if (i + n > bytes.len) return;
        const seq = bytes[i .. i + n];
        i += n;
        if (n == 1) {
            const c = seq[0];
            if (c < 0x20 or c == 0x7f) continue;
            if (kind == .token and c == ' ') continue;
        } else if (!std.unicode.utf8ValidateSlice(seq)) continue;
        if (len.* + n > buf.len) return;
        @memcpy(buf[len.*..][0..n], seq);
        len.* += n;
    }
}

// ---- tests ----
const t = std.testing;

fn key(k: input_key.Key) input_key.KeyEvent {
    return .{ .key = k };
}

test "the controller form: name, access, generate, cancel" {
    var st: State = .{};
    st.openController(null);
    try t.expect(st.visible);
    try t.expectEqual(Stage.edit, st.stage);
    try t.expectEqualSlices(Row, &.{ .name, .access, .submit, .cancel }, st.rows());
    try t.expectEqual(Row.name, st.focusedRow());
    try t.expectEqual(protocol.Access.read, st.access);

    try t.expect(st.insert("laptop"));
    try t.expect(st.insert("-乙"));
    try t.expectEqualStrings("laptop-乙", st.name());
    try t.expect(st.backspace());
    try t.expectEqualStrings("laptop-", st.name());

    // Enter in the name field moves on instead of submitting half a form.
    try t.expectEqual(Action.none, st.handleKey(key(.enter)));
    try t.expectEqual(Row.access, st.focusedRow());
    try t.expectEqual(Action.none, st.handleKey(key(.arrow_right)));
    try t.expectEqual(protocol.Access.write, st.access);
    try t.expectEqual(Action.none, st.handleKey(key(.arrow_left)));
    try t.expectEqual(protocol.Access.read, st.access);
    try t.expectEqual(Action.none, st.handleKey(key(.enter)));
    try t.expectEqual(protocol.Access.write, st.access);
    // Typing on a row that is not a field changes nothing.
    try t.expect(!st.insert("x"));
    try t.expect(!st.backspace());
    try t.expectEqualStrings("laptop-", st.name());

    try t.expectEqual(Action.none, st.handleKey(key(.tab)));
    try t.expectEqual(Action.submit, st.handleKey(key(.enter)));
    try t.expectEqual(Action.none, st.handleKey(key(.arrow_down)));
    try t.expectEqual(Action.close, st.handleKey(key(.enter)));
    try t.expectEqual(Action.close, st.handleKey(key(.escape)));
}

test "focus wraps both ways, and left/right only act on the access row" {
    var st: State = .{};
    st.openController(null);
    try t.expectEqual(Action.none, st.handleKey(key(.arrow_up)));
    try t.expectEqual(Row.cancel, st.focusedRow());
    try t.expectEqual(Action.none, st.handleKey(key(.arrow_right)));
    try t.expectEqual(protocol.Access.read, st.access);
    try t.expectEqual(Action.none, st.handleKey(key(.arrow_down)));
    try t.expectEqual(Row.name, st.focusedRow());
}

test "a name takes no control characters and stops at its limit on a whole character" {
    var st: State = .{};
    st.openController(null);
    try t.expect(st.insert("a\tb\nc\x7f"));
    try t.expectEqualStrings("abc", st.name());
    try t.expect(!st.insert("\x01\x02"));

    var long: [NAME_MAX]u8 = @splat('x');
    st.name_len = 0;
    try t.expect(st.insert(long[0 .. NAME_MAX - 1]));
    // One byte of room left: a three-byte character does not go in by halves.
    try t.expect(!st.insert("乙"));
    try t.expectEqual(NAME_MAX - 1, st.name_len);
    try t.expect(st.insert("yz"));
    try t.expectEqual(NAME_MAX, st.name_len);
    try t.expectEqual(@as(u8, 'y'), st.name()[NAME_MAX - 1]);
    // Bytes that are not UTF-8 are dropped, not stored.
    st.name_len = 0;
    try t.expect(st.insert("a\xffb\xe4\xb9"));
    try t.expectEqualStrings("ab", st.name());
}

fn clickRow(st: *State, row_index: usize) Action {
    return if (st.click(row_index)) st.activate() else .none;
}

test "clicking a button row does what Enter there does; clicking a field only focuses it" {
    var st: State = .{};
    st.openController(null);
    try t.expectEqual(Action.none, clickRow(&st, 1));
    try t.expectEqual(Row.access, st.focusedRow());
    try t.expectEqual(protocol.Access.write, st.access);
    try t.expectEqual(Action.submit, clickRow(&st, 2));
    try t.expectEqual(Action.close, clickRow(&st, 3));
    try t.expect(!st.click(4));
    try t.expectEqual(@as(usize, 3), st.focus);

    // The name field keeps the focus where Enter would have moved on.
    try t.expect(!st.click(0));
    try t.expectEqual(Row.name, st.focusedRow());
    try t.expect(st.insert("x"));

    var dev: State = .{};
    dev.openDevice();
    dev.focus = 2;
    try t.expect(!dev.click(0));
    try t.expectEqual(Row.code, dev.focusedRow());
    try t.expect(!dev.click(1));
    try t.expect(dev.click(2));
}

test "a taken name is replaced only by submitting twice in a row" {
    var st: State = .{};
    st.openController(null);
    _ = st.insert("laptop");
    st.armReplace();
    try t.expect(st.replace_armed);
    try t.expectEqual(Note.confirm_replace, st.note);

    // Editing the name, changing the access or walking away all disarm it.
    try t.expect(st.insert("2"));
    try t.expect(!st.replace_armed);
    try t.expectEqual(Note.none, st.note);
    st.armReplace();
    _ = st.handleKey(key(.arrow_down));
    try t.expect(!st.replace_armed);
    try t.expectEqual(Note.none, st.note);
    st.armReplace();
    _ = st.handleKey(key(.enter)); // toggles the access
    try t.expect(!st.replace_armed);
    st.armReplace();
    _ = st.click(3);
    try t.expect(!st.replace_armed);
    // Clicking the row it is armed on is the second submit.
    st.focus = 2;
    st.armReplace();
    try t.expectEqual(Action.submit, clickRow(&st, 2));
    try t.expect(st.replace_armed);

    // Another kind of note survives moving the focus.
    st.fail(.store_unwritable);
    _ = st.handleKey(key(.arrow_up));
    try t.expectEqual(Note.store_unwritable, st.note);
}

test "once paired, the controller form shows the string with Copy under the focus" {
    var st: State = .{};
    st.openController(null);
    _ = st.insert("laptop");
    st.armReplace();
    try t.expect(st.showPairing("wispctl1.abc", .none));
    try t.expectEqual(Stage.done, st.stage);
    try t.expectEqualStrings("wispctl1.abc", st.code());
    try t.expectEqualSlices(Row, &.{ .code, .copy, .close }, st.rows());
    try t.expectEqual(Row.copy, st.focusedRow());
    try t.expectEqual(Note.none, st.note);
    try t.expect(!st.replace_armed);

    try t.expectEqual(Action.copy, st.handleKey(key(.enter)));
    try t.expectEqual(Action.copy, clickRow(&st, 0)); // clicking the string copies it
    try t.expectEqual(Action.close, clickRow(&st, 2));
    // Nothing is editable any more.
    st.focus = 0;
    try t.expect(!st.insert("x"));
    try t.expect(!st.backspace());
    try t.expect(!st.paste("wispctl1.zzz"));
    try t.expectEqualStrings("wispctl1.abc", st.code());
    _ = st.handleKey(key(.arrow_right));
    try t.expectEqual(protocol.Access.read, st.access);
}

test "a limit from this instance's own setting gets a row of its own" {
    var st: State = .{};
    st.openController(null);
    try t.expect(st.showPairing("wispctl1.abc", .off));
    try t.expectEqualSlices(Row, &.{ .code, .copy, .notice, .close }, st.rows());
    try t.expectEqual(Action.none, clickRow(&st, 2));
    try t.expectEqual(Action.close, clickRow(&st, 3));
}

test "a pairing string that does not fit is not shown in part" {
    var st: State = .{};
    st.openController(null);
    const long: [CODE_MAX + 1]u8 = @splat('a');
    try t.expect(!st.showPairing(&long, .none));
    try t.expectEqual(Stage.edit, st.stage);
    try t.expectEqual(@as(usize, 0), st.code_len);
    try t.expect(!st.showPairing("", .none));
    try t.expect(st.showPairing(long[0..CODE_MAX], .none));
}

test "a blocked controller form can only be closed" {
    var st: State = .{};
    st.openController(.no_fixed_key);
    try t.expectEqual(Stage.blocked, st.stage);
    try t.expectEqual(Block.no_fixed_key, st.block);
    try t.expectEqualSlices(Row, &.{.close}, st.rows());
    try t.expect(!st.insert("x"));
    try t.expectEqual(Action.none, st.handleKey(key(.arrow_down)));
    try t.expectEqual(Action.close, st.handleKey(key(.enter)));
}

test "the device form: a pasted pairing string lands in its field from any row" {
    var st: State = .{};
    st.openDevice();
    try t.expectEqualSlices(Row, &.{ .code, .name, .submit, .cancel }, st.rows());
    try t.expectEqual(Row.code, st.focusedRow());

    st.focus = 2;
    try t.expect(st.paste("  wispctl1.abc def\r\n"));
    try t.expectEqualStrings("wispctl1.abcdef", st.code());
    // Pasting another replaces it rather than gluing the two together.
    st.focus = 1;
    try t.expect(st.paste("wispctl1.xyz"));
    try t.expectEqualStrings("wispctl1.xyz", st.code());
    try t.expectEqualStrings("", st.name());

    // Other text goes where the focus is.
    try t.expect(st.paste("ws-a"));
    try t.expectEqualStrings("ws-a", st.name());
    st.focus = 3;
    try t.expect(!st.paste("ignored"));
    st.focus = 0;
    try t.expect(st.paste("junk"));
    try t.expectEqualStrings("wispctl1.xyzjunk", st.code());

    // Backspace clears the string whole; nobody edits one by hand.
    try t.expect(st.backspace());
    try t.expectEqualStrings("", st.code());
    try t.expect(!st.backspace());
}

test "the device form takes the device's own name until one is typed" {
    var st: State = .{};
    st.openDevice();
    st.suggestName("ws-a");
    try t.expectEqualStrings("ws-a", st.name());
    st.suggestName("ws-b");
    try t.expectEqualStrings("ws-b", st.name());

    st.focus = 1;
    try t.expect(st.backspace());
    try t.expectEqualStrings("ws-", st.name());
    st.suggestName("ws-c");
    try t.expectEqualStrings("ws-", st.name());

    // The controller form has no name to take from anywhere.
    var other: State = .{};
    other.openController(null);
    other.suggestName("ws-a");
    try t.expectEqualStrings("", other.name());
}

test "closing a form wipes the pairing string and resets everything" {
    var st: State = .{};
    st.openDevice();
    _ = st.paste("wispctl1.secret");
    st.focus = 1;
    _ = st.insert("ws-a");
    st.fail(.code_invalid);
    st.hide();
    try t.expect(!st.visible);
    try t.expectEqual(@as(usize, 0), st.code_len);
    try t.expectEqual(@as(usize, 0), st.name_len);
    try t.expect(std.mem.allEqual(u8, &st.code_buf, 0));
    try t.expectEqual(Note.none, st.note);
    try t.expectEqual(@as(usize, 0), st.focus);

    // Opening one form after the other starts clean too.
    st.openController(null);
    _ = st.insert("laptop");
    _ = st.showPairing("wispctl1.k", .off);
    st.openDevice();
    try t.expectEqual(Kind.device, st.kind);
    try t.expectEqual(Stage.edit, st.stage);
    try t.expectEqual(Limit.none, st.limit);
    try t.expectEqualStrings("", st.code());
    try t.expectEqualStrings("", st.name());
}
