const app_io = @import("../runtime.zig");
const std = @import("std");
const platform_input = @import("input_events.zig");
const platform_window = @import("window.zig");
const window_macos = @import("window_macos.zig");

pub const FileDropHandler = *const fn (path: []const u8, x: i32, y: i32) bool;
const MessageCallback = *const fn (
    message: platform_window.MessageId,
    wparam: platform_window.WordParam,
    lparam: platform_window.LongParam,
) ?platform_window.MessageResult;
const ResizeCallback = *const fn (width: i32, height: i32) void;

const NativeHandle = platform_window.NativeHandle;

const Error = error{
    AppKitWindowInitFailed,
};

fn RingBuffer(comptime T: type, comptime N: usize) type {
    return struct {
        items: [N]T = undefined,
        head: usize = 0,
        count: usize = 0,

        pub fn push(self: *@This(), item: T) void {
            const idx = (self.head + self.count) % N;
            self.items[idx] = item;
            if (self.count < N) {
                self.count += 1;
            } else {
                self.head = (self.head + 1) % N;
            }
        }

        pub fn pop(self: *@This()) ?T {
            if (self.count == 0) return null;
            const item = self.items[self.head];
            self.head = (self.head + 1) % N;
            self.count -= 1;
            return item;
        }

        pub fn clear(self: *@This()) void {
            self.head = 0;
            self.count = 0;
        }
    };
}

const RawKeyEvent = extern struct {
    key_code: usize,
    ctrl: bool,
    shift: bool,
    alt: bool,
    super: bool,
};

const RawCharEvent = extern struct {
    codepoint: u32,
    ctrl: bool,
    shift: bool,
    alt: bool,
    super: bool,
};

const RawMouseButtonEvent = extern struct {
    button: u8,
    action: u8,
    x: i32,
    y: i32,
    ctrl: bool,
    shift: bool,
    alt: bool,
    super: bool,
};

const RawMouseMoveEvent = extern struct {
    x: i32,
    y: i32,
    ctrl: bool,
    shift: bool,
    alt: bool,
    super: bool,
};

const RawMouseWheelEvent = extern struct {
    delta: i16,
    xpos: i32,
    ypos: i32,
    ctrl: bool,
    shift: bool,
    alt: bool,
};

const RawMessageEvent = extern struct {
    message: platform_window.MessageId,
    wparam: platform_window.WordParam,
    lparam: platform_window.LongParam,
};

const RawFileDropEvent = extern struct {
    path: [4096]u8,
    path_len: usize,
    x: i32,
    y: i32,
};

extern fn wispterm_macos_window_create(
    width: i32,
    height: i32,
    title: [*:0]const u16,
    x: i32,
    y: i32,
    has_position: bool,
    maximize: bool,
) ?NativeHandle;
extern fn wispterm_macos_window_destroy(handle: NativeHandle) void;
extern fn wispterm_macos_window_poll(handle: NativeHandle) void;
extern fn wispterm_macos_window_close_requested(handle: NativeHandle) bool;
extern fn wispterm_macos_window_visible(handle: NativeHandle) bool;
extern fn wispterm_macos_window_is_key(handle: NativeHandle) bool;
extern fn wispterm_macos_held_modifiers() RawKeyEvent;

pub fn heldModifiers() platform_input.Modifiers {
    const flags = wispterm_macos_held_modifiers();
    return .{ .ctrl = flags.ctrl, .shift = flags.shift, .alt = flags.alt, .super = flags.super };
}
extern fn wispterm_macos_window_get_framebuffer_size(handle: NativeHandle, width: *i32, height: *i32, dpi: *u32) void;
extern fn wispterm_macos_window_set_content_size(handle: NativeHandle, width: i32, height: i32) void;
extern fn wispterm_macos_window_metal_layer(handle: NativeHandle) ?*anyopaque;
extern fn wispterm_macos_window_pop_key_event(handle: NativeHandle, out: *RawKeyEvent) bool;
extern fn wispterm_macos_window_pop_char_event(handle: NativeHandle, out: *RawCharEvent) bool;
extern fn wispterm_macos_window_pop_mouse_button_event(handle: NativeHandle, out: *RawMouseButtonEvent) bool;
extern fn wispterm_macos_window_pop_mouse_move_event(handle: NativeHandle, out: *RawMouseMoveEvent) bool;
extern fn wispterm_macos_window_pointer_outside(handle: NativeHandle) bool;
extern fn wispterm_macos_window_pop_mouse_wheel_event(handle: NativeHandle, out: *RawMouseWheelEvent) bool;
extern fn wispterm_macos_window_pop_message_event(handle: NativeHandle, out: *RawMessageEvent) bool;
extern fn wispterm_macos_window_pop_file_drop_event(handle: NativeHandle, out: *RawFileDropEvent) bool;
extern fn wispterm_macos_window_copy_ime_preedit(handle: NativeHandle, out: [*]u8, out_len: usize) usize;
extern fn wispterm_macos_window_set_ime_caret(handle: NativeHandle, x: i32, y: i32, height: i32) void;
extern fn wispterm_macos_window_test_push_key(handle: NativeHandle, key_code: usize, ctrl: bool, shift: bool, alt: bool) void;
extern fn wispterm_macos_window_test_map_key_code(native_key_code: u16, characters_utf8: ?[*:0]const u8) usize;
extern fn wispterm_macos_window_test_perform_key_equivalent(handle: NativeHandle, characters_utf8: [*:0]const u8, native_key_code: u16, shift: bool, alt: bool) bool;
extern fn wispterm_macos_window_test_push_char(handle: NativeHandle, codepoint: u32, ctrl: bool, shift: bool, alt: bool) void;
extern fn wispterm_macos_window_test_insert_text_after_key(handle: NativeHandle, codepoint: u32, ctrl: bool, shift: bool, alt: bool) void;
extern fn wispterm_macos_window_test_push_mouse_button(handle: NativeHandle, button: u8, action: u8, x: i32, y: i32, ctrl: bool, shift: bool, alt: bool) void;
extern fn wispterm_macos_window_test_push_mouse_move(handle: NativeHandle, x: i32, y: i32, ctrl: bool, shift: bool, alt: bool) void;
extern fn wispterm_macos_window_test_set_pointer_outside(handle: NativeHandle, outside: bool) void;
extern fn wispterm_macos_window_test_push_mouse_wheel(handle: NativeHandle, delta: i16, xpos: i32, ypos: i32, ctrl: bool, shift: bool, alt: bool) void;
extern fn wispterm_macos_window_test_set_ime_preedit(handle: NativeHandle, text: [*:0]const u8) void;
extern fn wispterm_macos_window_test_set_marked_text(handle: NativeHandle, text: [*:0]const u8, selection_location: u64, selection_length: u64) void;
extern fn wispterm_macos_window_test_insert_text(handle: NativeHandle, text: [*:0]const u8) void;
extern fn wispterm_macos_window_test_selected_range(handle: NativeHandle, location: *u64, length: *u64) void;
extern fn wispterm_macos_window_test_marked_range(handle: NativeHandle, location: *u64, length: *u64) void;
extern fn wispterm_macos_window_test_push_file_drop(handle: NativeHandle, path: [*:0]const u8, x: i32, y: i32) void;
extern fn wispterm_macos_test_autorelease_into_caller_pool(deallocated: *bool) void;

var global_window: ?*Window = null;
var test_message_seen: bool = false;
var test_message_value: platform_window.WordParam = 0;
var test_drop_seen: bool = false;
var test_drop_x: i32 = 0;
var test_drop_y: i32 = 0;
var sync_test_message: platform_window.MessageId = 0;
var sync_test_wparam: platform_window.WordParam = 0;

pub const Window = struct {
    pub const FramebufferSize = struct {
        width: i32,
        height: i32,
    };

    hwnd: NativeHandle,
    width: i32 = 0,
    height: i32 = 0,
    dpi: u32 = 96,
    titlebar_height: i32 = platform_window.titlebar_height,
    sidebar_width: i32 = 0,
    tab_count: usize = 0,
    /// -1 until the first pointer event, so nothing renders hovered at launch.
    mouse_x: i32 = -1,
    mouse_y: i32 = -1,
    hovered_button: platform_window.CaptionButton = .none,
    ime_caret_x: i32 = 12,
    ime_caret_y: i32 = 10,
    ime_caret_height: i32 = 20,
    ime_composing: bool = false,
    focused: bool = true,
    is_minimized: bool = false,
    is_fullscreen: bool = false,
    close_requested: bool = false,
    dpi_changed: bool = false,
    size_changed: bool = true,
    on_resize: ?ResizeCallback = null,
    on_message: ?MessageCallback = null,
    on_file_drop: ?FileDropHandler = null,
    ime_preedit_buf: [1024]u8 = undefined,
    ime_preedit_len: usize = 0,
    ime_preedit_changed: bool = false,
    key_events: RingBuffer(platform_input.KeyEvent, 64) = .{},
    char_events: RingBuffer(platform_input.CharEvent, 64) = .{},
    mouse_button_events: RingBuffer(platform_input.MouseButtonEvent, 32) = .{},
    mouse_move_events: RingBuffer(platform_input.MouseMoveEvent, 64) = .{},
    mouse_wheel_events: RingBuffer(platform_input.MouseWheelEvent, 16) = .{},

    pub fn init(width: i32, height: i32, title: [*:0]const u16, x: ?i32, y: ?i32, maximize: bool) !Window {
        const has_position = x != null and y != null;
        const handle = wispterm_macos_window_create(
            width,
            height,
            title,
            x orelse 0,
            y orelse 0,
            has_position,
            maximize,
        ) orelse return Error.AppKitWindowInitFailed;

        var window = Window{ .hwnd = handle };
        window.refreshGeometry();
        return window;
    }

    pub fn deinit(self: *Window) void {
        if (global_window == self) global_window = null;
        wispterm_macos_window_destroy(self.hwnd);
    }

    pub fn pollEvents(self: *Window) bool {
        wispterm_macos_window_poll(self.hwnd);
        self.drainMessageEvents();
        self.drainFileDropEvents();
        self.drainInputEvents();
        self.refreshGeometry();
        self.focused = wispterm_macos_window_is_key(self.hwnd);
        self.close_requested = self.close_requested or wispterm_macos_window_close_requested(self.hwnd);
        return !self.close_requested;
    }

    pub fn isVisible(self: *Window) bool {
        return wispterm_macos_window_visible(self.hwnd);
    }

    pub fn swapBuffers(self: *Window) void {
        _ = self;
    }

    pub fn getFramebufferSize(self: *Window) FramebufferSize {
        self.refreshGeometry();
        return .{ .width = self.width, .height = self.height };
    }

    pub fn setSize(self: *Window, width: i32, height: i32) void {
        wispterm_macos_window_set_content_size(self.hwnd, width, height);
        self.refreshGeometry();
    }

    pub fn setImeCaret(self: *Window, x: i32, y: i32, height: i32) void {
        self.ime_caret_x = @max(0, x);
        self.ime_caret_y = @max(0, y);
        self.ime_caret_height = @max(1, height);
        wispterm_macos_window_set_ime_caret(self.hwnd, x, y, height);
    }

    pub fn imePreeditText(self: *const Window) []const u8 {
        return self.ime_preedit_buf[0..self.ime_preedit_len];
    }

    /// One-shot: true when the marked text changed since the last call. The
    /// preedit is painted by the render loop, and an update often comes with
    /// no key event (dictation streams interim text, and an active IME
    /// composition swallows the raw keys), so the loop must repaint for it.
    pub fn takeImePreeditChanged(self: *Window) bool {
        const changed = self.ime_preedit_changed;
        self.ime_preedit_changed = false;
        return changed;
    }

    pub fn clearTransientInputQueues(self: *Window) void {
        self.mouse_button_events.clear();
        self.mouse_move_events.clear();
        self.mouse_wheel_events.clear();
        self.hovered_button = .none;
        self.mouse_x = -1;
        self.mouse_y = -1;
    }

    fn refreshGeometry(self: *Window) void {
        var width: i32 = self.width;
        var height: i32 = self.height;
        var dpi_value: u32 = self.dpi;
        wispterm_macos_window_get_framebuffer_size(self.hwnd, &width, &height, &dpi_value);

        const size_changed = width != self.width or height != self.height;
        const dpi_changed = dpi_value != self.dpi;
        self.width = width;
        self.height = height;
        self.dpi = dpi_value;
        self.size_changed = self.size_changed or size_changed;
        self.dpi_changed = self.dpi_changed or dpi_changed;
        if (size_changed) {
            if (self.on_resize) |callback| callback(width, height);
        }
    }

    fn drainInputEvents(self: *Window) void {
        var key: RawKeyEvent = undefined;
        while (wispterm_macos_window_pop_key_event(self.hwnd, &key)) {
            self.key_events.push(.{
                .key_code = key.key_code,
                .ctrl = key.ctrl,
                .shift = key.shift,
                .alt = key.alt,
                .super = key.super,
            });
        }

        var char: RawCharEvent = undefined;
        while (wispterm_macos_window_pop_char_event(self.hwnd, &char)) {
            if (char.codepoint <= 0x10FFFF) {
                self.char_events.push(.{
                    .codepoint = @intCast(char.codepoint),
                    .ctrl = char.ctrl,
                    .shift = char.shift,
                    .alt = char.alt,
                    .super = char.super,
                });
            }
        }

        var button: RawMouseButtonEvent = undefined;
        while (wispterm_macos_window_pop_mouse_button_event(self.hwnd, &button)) {
            self.mouse_x = button.x;
            self.mouse_y = button.y;
            self.mouse_button_events.push(.{
                .button = @fromBackingInt(@intCast(button.button)),
                .action = @fromBackingInt(@intCast(button.action)),
                .x = button.x,
                .y = button.y,
                .ctrl = button.ctrl,
                .shift = button.shift,
                .alt = button.alt,
                .super = button.super,
            });
        }

        var move: RawMouseMoveEvent = undefined;
        while (wispterm_macos_window_pop_mouse_move_event(self.hwnd, &move)) {
            self.mouse_x = move.x;
            self.mouse_y = move.y;
            self.mouse_move_events.push(.{
                .x = move.x,
                .y = move.y,
                .ctrl = move.ctrl,
                .shift = move.shift,
                .alt = move.alt,
                .super = move.super,
            });
        }
        // Mouse-moved events stop at the window edge; the tracking-area exit
        // clears the last in-window position so hover state does not stick.
        if (wispterm_macos_window_pointer_outside(self.hwnd)) {
            self.mouse_x = -1;
            self.mouse_y = -1;
        }

        var wheel: RawMouseWheelEvent = undefined;
        while (wispterm_macos_window_pop_mouse_wheel_event(self.hwnd, &wheel)) {
            self.mouse_wheel_events.push(.{
                .delta = wheel.delta,
                .xpos = wheel.xpos,
                .ypos = wheel.ypos,
                .ctrl = wheel.ctrl,
                .shift = wheel.shift,
                .alt = wheel.alt,
            });
        }

        var preedit: [1024]u8 = undefined;
        const preedit_len = @min(
            wispterm_macos_window_copy_ime_preedit(self.hwnd, preedit[0..].ptr, preedit.len),
            preedit.len,
        );
        if (!std.mem.eql(u8, preedit[0..preedit_len], self.imePreeditText())) {
            @memcpy(self.ime_preedit_buf[0..preedit_len], preedit[0..preedit_len]);
            self.ime_preedit_len = preedit_len;
            self.ime_preedit_changed = true;
        }
        self.ime_composing = self.ime_preedit_len > 0;
    }

    fn drainMessageEvents(self: *Window) void {
        var msg: RawMessageEvent = undefined;
        while (wispterm_macos_window_pop_message_event(self.hwnd, &msg)) {
            // Synchronous cross-thread sends (window_macos.sendMessage) arrive
            // tagged as sync_message and carry a *SyncCall in lparam. Run the
            // real handler here — on the event-loop thread that owns the
            // threadlocal UI state — then hand the result back to the blocked
            // caller, emulating Win32's synchronous SendMessage.
            if (msg.message == window_macos.sync_message) {
                const call = window_macos.syncCallFromLparam(msg.lparam);
                var result: platform_window.MessageResult = 0;
                if (self.on_message) |callback| {
                    result = callback(call.message, call.wparam, call.lparam) orelse 0;
                }
                window_macos.completeSyncCall(call, result);
                continue;
            }
            if (self.on_message) |callback| {
                _ = callback(msg.message, msg.wparam, msg.lparam);
            }
        }
    }

    fn drainFileDropEvents(self: *Window) void {
        var drop: RawFileDropEvent = undefined;
        while (wispterm_macos_window_pop_file_drop_event(self.hwnd, &drop)) {
            if (self.on_file_drop) |callback| {
                const len = @min(drop.path_len, drop.path.len);
                _ = callback(drop.path[0..len], drop.x, drop.y);
            }
        }
    }
};

pub fn setGlobalWindow(window: *Window) void {
    global_window = window;
}

pub fn glGetProcAddress(name: [*:0]const u8) callconv(.c) ?*const anyopaque {
    _ = name;
    return null;
}

pub fn metalLayer(window: *Window) ?*anyopaque {
    return wispterm_macos_window_metal_layer(window.hwnd);
}

test "macOS backend drains translated key events" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Input Smoke");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    wispterm_macos_window_test_push_key(window.hwnd, platform_input.key_enter, true, false, true);
    _ = window.pollEvents();

    const ev = window.key_events.pop() orelse return error.ExpectedKeyEvent;
    try std.testing.expectEqual(platform_input.key_enter, ev.key_code);
    try std.testing.expect(ev.ctrl);
    try std.testing.expect(!ev.shift);
    try std.testing.expect(ev.alt);
}

fn ignoreMenuAction(_: @import("../keybind.zig").Action) void {}

// ⌘Q used to do nothing while a terminal window had focus: the content view
// claimed every ⌘ key for the keybinds, so AppKit never offered it to the main
// menu's Quit item. WispTermAppDelegate answers terminate: with Cancel and
// closes the windows itself, so the real Quit path is safe to drive here.
test "macOS ⌘Q in a focused window quits through the menu; ⌘C still reaches the keybinds" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Quit Shortcut");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();
    @import("menu_macos.zig").install(ignoreMenuAction);
    _ = window.pollEvents();
    _ = window_macos.consumeQuitRequest();

    // kVK_ANSI_C = 8: Copy is a WispTerm keybind, so it is pushed as a key event.
    try std.testing.expect(wispterm_macos_window_test_perform_key_equivalent(window.hwnd, "c", 8, false, false));
    try std.testing.expect(window.pollEvents());
    const copy = window.key_events.pop() orelse return error.ExpectedKeyEvent;
    try std.testing.expectEqual(@as(usize, 'C'), copy.key_code);
    try std.testing.expect(copy.super);
    try std.testing.expect(!window_macos.consumeQuitRequest());

    // kVK_ANSI_Q = 12: Quit runs terminate:, which closes our window instead.
    try std.testing.expect(wispterm_macos_window_test_perform_key_equivalent(window.hwnd, "q", 12, false, false));
    try std.testing.expect(window_macos.consumeQuitRequest());
    try std.testing.expect(!window.pollEvents());
    try std.testing.expect(window.key_events.pop() == null);
}

test "macOS backend normalizes control-modified shortcut key codes" {
    const ctrl_p = [_:0]u8{0x10};
    try std.testing.expectEqual(@as(usize, 'P'), wispterm_macos_window_test_map_key_code(35, &ctrl_p));
    try std.testing.expectEqual(@as(usize, 'P'), wispterm_macos_window_test_map_key_code(35, "P"));
    try std.testing.expectEqual(@as(usize, 'P'), wispterm_macos_window_test_map_key_code(35, "p"));
    try std.testing.expectEqual(@as(usize, 0xC0), wispterm_macos_window_test_map_key_code(50, null));

    // Punctuation keys must map to their Windows virtual-key codes (not the
    // raw character) so Cmd shortcuts on them match: "="/"+" -> 0xBB,
    // "-"/"_" -> 0xBD, "," -> 0xBC, "[" -> 0xDB, "]" -> 0xDD.
    try std.testing.expectEqual(@as(usize, 0xBB), wispterm_macos_window_test_map_key_code(24, "="));
    try std.testing.expectEqual(@as(usize, 0xBB), wispterm_macos_window_test_map_key_code(24, "+"));
    try std.testing.expectEqual(@as(usize, 0xBD), wispterm_macos_window_test_map_key_code(27, "-"));
    try std.testing.expectEqual(@as(usize, 0xBD), wispterm_macos_window_test_map_key_code(27, "_"));
    try std.testing.expectEqual(@as(usize, 0xBC), wispterm_macos_window_test_map_key_code(43, ","));
    try std.testing.expectEqual(@as(usize, 0xDB), wispterm_macos_window_test_map_key_code(33, "["));
    try std.testing.expectEqual(@as(usize, 0xDD), wispterm_macos_window_test_map_key_code(30, "]"));

    // Period (47), quote (39), semicolon (41), backslash (42) and slash (44) were
    // missing from the ANSI map, so they fell through to their raw ASCII value —
    // which collided with the hard-coded navigation/edit codes at the top of the
    // switch: '.' -> 0x2E == key_delete rang the shell bell on every period (and
    // '。', the same physical key), and '\'' -> 0x27 == key_right silently moved
    // the cursor. They must map to their Windows VK_OEM codes instead.
    try std.testing.expectEqual(@as(usize, 0xBE), wispterm_macos_window_test_map_key_code(47, "."));
    try std.testing.expect(wispterm_macos_window_test_map_key_code(47, ".") != platform_input.key_delete);
    try std.testing.expectEqual(@as(usize, 0xDE), wispterm_macos_window_test_map_key_code(39, "'"));
    try std.testing.expect(wispterm_macos_window_test_map_key_code(39, "'") != platform_input.key_right);
    try std.testing.expectEqual(@as(usize, 0xBA), wispterm_macos_window_test_map_key_code(41, ";"));
    try std.testing.expectEqual(@as(usize, 0xDC), wispterm_macos_window_test_map_key_code(42, "\\"));
    try std.testing.expectEqual(@as(usize, 0xBF), wispterm_macos_window_test_map_key_code(44, "/"));
}

test "macOS backend maps F2 to the shared function-key code" {
    // kVK_F2 is 120. charactersIgnoringModifiers is NSF2FunctionKey (U+F705).
    const nsf2 = "\u{F705}";
    try std.testing.expectEqual(
        @as(usize, platform_input.key_f2),
        wispterm_macos_window_test_map_key_code(120, nsf2),
    );
    try std.testing.expectEqual(
        @as(usize, platform_input.key_f2),
        wispterm_macos_window_test_map_key_code(120, null),
    );
    try std.testing.expectEqual(@as(usize, platform_input.key_f1), wispterm_macos_window_test_map_key_code(122, null));
    try std.testing.expectEqual(@as(usize, platform_input.key_f12), wispterm_macos_window_test_map_key_code(111, null));
}

test "macOS backend maps keypad Enter to normal Enter" {
    // AppKit reports the keypad key as native key code 0x4C and character
    // NSEnterCharacter (U+0003), not the carriage return produced by Return.
    const keypad_enter = [_:0]u8{0x03};
    try std.testing.expectEqual(
        @as(usize, platform_input.key_enter),
        wispterm_macos_window_test_map_key_code(0x4C, &keypad_enter),
    );
    try std.testing.expectEqual(
        @as(usize, platform_input.key_enter),
        wispterm_macos_window_test_map_key_code(0x4C, null),
    );
}

test "macOS backend drains text, mouse, wheel, and IME preedit events" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Input Smoke");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    wispterm_macos_window_test_push_char(window.hwnd, 'A', false, true, false);
    wispterm_macos_window_test_push_mouse_button(window.hwnd, 0, 2, 10, 20, false, false, true);
    wispterm_macos_window_test_push_mouse_move(window.hwnd, 30, 40, true, false, false);
    wispterm_macos_window_test_push_mouse_wheel(window.hwnd, 120, 30, 40, false, true, false);
    _ = window.pollEvents();
    wispterm_macos_window_test_set_ime_preedit(window.hwnd, "zhong");
    window.ime_preedit_len = @min(
        wispterm_macos_window_copy_ime_preedit(window.hwnd, window.ime_preedit_buf[0..].ptr, window.ime_preedit_buf.len),
        window.ime_preedit_buf.len,
    );
    window.ime_composing = window.ime_preedit_len > 0;

    const char = window.char_events.pop() orelse return error.ExpectedCharEvent;
    try std.testing.expectEqual(@as(u21, 'A'), char.codepoint);
    try std.testing.expect(char.shift);

    const button = window.mouse_button_events.pop() orelse return error.ExpectedMouseButtonEvent;
    try std.testing.expectEqual(platform_input.MouseButton.left, button.button);
    try std.testing.expectEqual(platform_input.MouseButtonAction.double_click, button.action);
    try std.testing.expectEqual(@as(i32, 10), button.x);
    try std.testing.expect(button.alt);

    const move = window.mouse_move_events.pop() orelse return error.ExpectedMouseMoveEvent;
    try std.testing.expectEqual(@as(i32, 30), move.x);
    try std.testing.expect(move.ctrl);

    const wheel = window.mouse_wheel_events.pop() orelse return error.ExpectedMouseWheelEvent;
    try std.testing.expectEqual(@as(i16, 120), wheel.delta);
    try std.testing.expect(wheel.shift);

    try std.testing.expectEqualStrings("zhong", window.imePreeditText());
}

test "macOS backend clears the pointer position when it leaves the view" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Pointer Exit Smoke");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    // Replay the bridge events directly. pollEvents also pumps AppKit, so a
    // real mouseExited from another window opening can replace the test state.
    try std.testing.expectEqual(@as(i32, -1), window.mouse_x);
    wispterm_macos_window_test_set_pointer_outside(window.hwnd, false);
    wispterm_macos_window_test_push_mouse_move(window.hwnd, 30, 40, false, false, false);
    window.drainInputEvents();
    try std.testing.expectEqual(@as(i32, 30), window.mouse_x);
    try std.testing.expectEqual(@as(i32, 40), window.mouse_y);

    wispterm_macos_window_test_set_pointer_outside(window.hwnd, true);
    window.drainInputEvents();
    try std.testing.expectEqual(@as(i32, -1), window.mouse_x);
    try std.testing.expectEqual(@as(i32, -1), window.mouse_y);

    wispterm_macos_window_test_set_pointer_outside(window.hwnd, false);
    wispterm_macos_window_test_push_mouse_move(window.hwnd, 50, 60, false, false, false);
    window.drainInputEvents();
    try std.testing.expectEqual(@as(i32, 50), window.mouse_x);
    try std.testing.expectEqual(@as(i32, 60), window.mouse_y);
}

test "macOS backend preserves Option modifier on text generated by keyDown" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Option Text Smoke");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    wispterm_macos_window_test_insert_text_after_key(window.hwnd, 0x00A1, false, false, true);
    _ = window.pollEvents();

    const char = window.char_events.pop() orelse return error.ExpectedCharEvent;
    try std.testing.expectEqual(@as(u21, 0x00A1), char.codepoint);
    try std.testing.expect(char.alt);
    try std.testing.expect(!char.ctrl);
    try std.testing.expect(!char.shift);
}

const ns_not_found: u64 = std.math.maxInt(i64);

fn expectRange(expected_location: u64, expected_length: u64, query: *const fn (NativeHandle, *u64, *u64) callconv(.c) void, hwnd: NativeHandle) !void {
    var location: u64 = 0xdead;
    var length: u64 = 0xdead;
    query(hwnd, &location, &length);
    try std.testing.expectEqual(expected_location, location);
    try std.testing.expectEqual(expected_length, length);
}

// Issue #671: dictation and voice input methods probe -selectedRange before
// they start and refuse to run when it reports {NSNotFound, 0}.
test "macOS text input client reports an insertion point so dictation can start" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Dictation Range");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    try expectRange(0, 0, &wispterm_macos_window_test_selected_range, window.hwnd);
    try expectRange(ns_not_found, 0, &wispterm_macos_window_test_marked_range, window.hwnd);

    // NSRange counts UTF-16 code units: "你好" is 2 units, not its 6 UTF-8 bytes.
    wispterm_macos_window_test_set_marked_text(window.hwnd, "你好", 2, 0);
    try expectRange(0, 2, &wispterm_macos_window_test_marked_range, window.hwnd);
    try expectRange(2, 0, &wispterm_macos_window_test_selected_range, window.hwnd);

    // An out-of-range IME selection is clamped to the end of the marked text.
    wispterm_macos_window_test_set_marked_text(window.hwnd, "ab", 9, 4);
    try expectRange(2, 0, &wispterm_macos_window_test_selected_range, window.hwnd);

    // Committing ends the composition and restores the empty caret.
    wispterm_macos_window_test_insert_text(window.hwnd, "ab");
    try expectRange(0, 0, &wispterm_macos_window_test_selected_range, window.hwnd);
    try expectRange(ns_not_found, 0, &wispterm_macos_window_test_marked_range, window.hwnd);
}

test "macOS backend delivers dictated text committed without a key event" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Dictation Commit");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();
    _ = window.pollEvents();
    _ = window.takeImePreeditChanged();

    // Interim result streamed as marked text: surfaced as a one-shot change
    // so the loop repaints the preedit without any key event.
    wispterm_macos_window_test_set_marked_text(window.hwnd, "你好世", 3, 0);
    _ = window.pollEvents();
    try std.testing.expectEqualStrings("你好世", window.imePreeditText());
    try std.testing.expect(window.ime_composing);
    try std.testing.expect(window.takeImePreeditChanged());
    try std.testing.expect(!window.takeImePreeditChanged());
    _ = window.pollEvents();
    try std.testing.expect(!window.takeImePreeditChanged());

    // Final result committed with -insertText: outside -keyDown:.
    wispterm_macos_window_test_insert_text(window.hwnd, "你好世界");
    _ = window.pollEvents();
    try std.testing.expectEqualStrings("", window.imePreeditText());
    try std.testing.expect(!window.ime_composing);
    try std.testing.expect(window.takeImePreeditChanged());
    for ([_]u21{ 0x4F60, 0x597D, 0x4E16, 0x754C }) |expected| {
        const char = window.char_events.pop() orelse return error.ExpectedCharEvent;
        try std.testing.expectEqual(expected, char.codepoint);
        try std.testing.expect(!char.ctrl and !char.alt and !char.super);
    }
    try std.testing.expect(window.char_events.pop() == null);
}

test "macOS text committed outside a key event wakes the main-thread pump" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Dictation Wake");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    // Let the events window creation keeps producing settle (a pump that
    // sleeps out its whole timeout), so only the commit can wake the next one.
    var quiet = false;
    var attempts: usize = 0;
    while (!quiet and attempts < 20) : (attempts += 1) {
        const settle = app_io.Timer.start();
        platform_window.pumpAppEvents(0.2);
        quiet = settle.read() >= 150 * std.time.ns_per_ms;
    }
    if (!quiet) return error.SkipZigTest;
    // Dictation inserts from a run-loop source, not an NSEvent: without a
    // posted wakeup this pump would sleep out its full timeout.
    wispterm_macos_window_test_insert_text(window.hwnd, "x");
    const timer = app_io.Timer.start();
    platform_window.pumpAppEvents(5.0);
    try std.testing.expect(timer.read() < 3 * std.time.ns_per_s);
    _ = window.pollEvents();
    const char = window.char_events.pop() orelse return error.ExpectedCharEvent;
    try std.testing.expectEqual(@as(u21, 'x'), char.codepoint);
}

fn testMessageCallback(
    message: platform_window.MessageId,
    wparam: platform_window.WordParam,
    lparam: platform_window.LongParam,
) ?platform_window.MessageResult {
    _ = message;
    _ = lparam;
    test_message_seen = true;
    test_message_value = wparam;
    return 1;
}

test "macOS backend drains posted platform messages" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Message Smoke");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    test_message_seen = false;
    test_message_value = 0;
    window.on_message = testMessageCallback;

    try std.testing.expect(platform_window.postMessage(window.hwnd, platform_window.hotkey_message, 42, 0));
    _ = window.pollEvents();

    try std.testing.expect(test_message_seen);
    try std.testing.expectEqual(@as(platform_window.WordParam, 42), test_message_value);
}

fn syncTestCallback(
    message: platform_window.MessageId,
    wparam: platform_window.WordParam,
    lparam: platform_window.LongParam,
) ?platform_window.MessageResult {
    _ = lparam;
    sync_test_message = message;
    sync_test_wparam = wparam;
    return @as(platform_window.MessageResult, @intCast(wparam)) + 1000;
}

const SyncSendProbe = struct {
    hwnd: NativeHandle,
    result: platform_window.MessageResult = 0,
    finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *SyncSendProbe) void {
        self.result = platform_window.sendMessage(self.hwnd, platform_window.appMessage(0x10), 7, 0);
        self.finished.store(true, .release);
    }
};

test "macOS backend sendMessage runs the handler on the event-loop thread and returns its result" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Sync Send Smoke");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    sync_test_message = 0;
    sync_test_wparam = 0;
    window.on_message = syncTestCallback;

    // sendMessage must block the caller until the event-loop thread drains the
    // queue and runs the handler, so the call has to come from a worker thread
    // while this thread plays the role of the event loop and pumps.
    var probe = SyncSendProbe{ .hwnd = window.hwnd };
    const sender = try std.Thread.spawn(.{}, SyncSendProbe.run, .{&probe});
    defer sender.join();

    var spins: usize = 0;
    while (!probe.finished.load(.acquire) and spins < 2000) : (spins += 1) {
        _ = window.pollEvents();
        app_io.sleep(std.time.ns_per_ms);
    }

    try std.testing.expect(probe.finished.load(.acquire));
    try std.testing.expectEqual(platform_window.appMessage(0x10), sync_test_message);
    try std.testing.expectEqual(@as(platform_window.WordParam, 7), sync_test_wparam);
    try std.testing.expectEqual(@as(platform_window.MessageResult, 1007), probe.result);
}

const MessageRaceContext = struct {
    hwnd: NativeHandle,
    total: usize,
    inflight_cap: usize,
    // Number of slots the consumer has popped. The producer reads this to
    // bound in-flight messages below the ring capacity so the queue never
    // legitimately overwrites — any lost/duplicated message is therefore a
    // synchronization bug, not expected ring-buffer eviction.
    consumed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn messageRaceProducer(ctx: *MessageRaceContext) void {
    var i: usize = 0;
    while (i < ctx.total) : (i += 1) {
        // Throttle on the consumer's own atomic counter (never the bridge's
        // internal, racy count) so in-flight stays < ring capacity.
        while (i -% ctx.consumed.load(.acquire) >= ctx.inflight_cap) {
            if (ctx.stop.load(.acquire)) return;
            std.atomic.spinLoopHint();
        }
        if (ctx.stop.load(.acquire)) return;
        _ = platform_window.postMessage(ctx.hwnd, platform_window.hotkey_message, i, 0);
    }
}

test "macOS message queue survives concurrent push and pop" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Message Race");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    const total: usize = 200_000;
    var ctx = MessageRaceContext{
        .hwnd = window.hwnd,
        .total = total,
        .inflight_cap = 16, // < message ring capacity (32) so no legitimate eviction
    };

    const allocator = std.testing.allocator;
    const seen = try allocator.alloc(bool, total);
    defer allocator.free(seen);
    @memset(seen, false);

    const producer = try std.Thread.spawn(.{}, messageRaceProducer, .{&ctx});

    var received: usize = 0;
    var duplicates: usize = 0;
    var corrupt: usize = 0;
    var popped: usize = 0;
    const timer = app_io.Timer.start();
    const timeout_ns: u64 = 30 * std.time.ns_per_s;

    while (received < total) {
        var ev: RawMessageEvent = undefined;
        if (wispterm_macos_window_pop_message_event(window.hwnd, &ev)) {
            popped += 1;
            ctx.consumed.store(popped, .release);
            if (ev.message != platform_window.hotkey_message or ev.wparam >= total) {
                corrupt += 1;
            } else if (seen[ev.wparam]) {
                duplicates += 1;
            } else {
                seen[ev.wparam] = true;
                received += 1;
            }
        } else {
            std.atomic.spinLoopHint();
        }
        if (timer.read() > timeout_ns) break;
    }

    ctx.stop.store(true, .release);
    producer.join();

    try std.testing.expectEqual(@as(usize, 0), corrupt);
    try std.testing.expectEqual(@as(usize, 0), duplicates);
    try std.testing.expectEqual(total, received);
}

fn keyRaceProducer(ctx: *MessageRaceContext) void {
    var i: usize = 0;
    while (i < ctx.total) : (i += 1) {
        while (i -% ctx.consumed.load(.acquire) >= ctx.inflight_cap) {
            if (ctx.stop.load(.acquire)) return;
            std.atomic.spinLoopHint();
        }
        if (ctx.stop.load(.acquire)) return;
        // Encode the sequence number in the key code so the consumer can
        // detect loss/duplication/torn reads.
        wispterm_macos_window_test_push_key(ctx.hwnd, i, false, false, false);
    }
}

// Mirrors the message-queue race test for an input queue: with additional
// windows the main thread pushes input events (AppKit dispatch during
// pumpAppEvents) while the per-window worker thread pops them, so the input
// rings must serialize too. Uses the key ring as the representative for the
// shared input_lock.
test "macOS input queue survives concurrent push and pop" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Input Race");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    const total: usize = 200_000;
    var ctx = MessageRaceContext{
        .hwnd = window.hwnd,
        .total = total,
        .inflight_cap = 32, // < key ring capacity (64) so no legitimate eviction
    };

    const allocator = std.testing.allocator;
    const seen = try allocator.alloc(bool, total);
    defer allocator.free(seen);
    @memset(seen, false);

    const producer = try std.Thread.spawn(.{}, keyRaceProducer, .{&ctx});

    var received: usize = 0;
    var duplicates: usize = 0;
    var corrupt: usize = 0;
    var popped: usize = 0;
    const timer = app_io.Timer.start();
    const timeout_ns: u64 = 30 * std.time.ns_per_s;

    while (received < total) {
        var ev: RawKeyEvent = undefined;
        if (wispterm_macos_window_pop_key_event(window.hwnd, &ev)) {
            popped += 1;
            ctx.consumed.store(popped, .release);
            if (ev.key_code >= total) {
                corrupt += 1;
            } else if (seen[ev.key_code]) {
                duplicates += 1;
            } else {
                seen[ev.key_code] = true;
                received += 1;
            }
        } else {
            std.atomic.spinLoopHint();
        }
        if (timer.read() > timeout_ns) break;
    }

    ctx.stop.store(true, .release);
    producer.join();

    try std.testing.expectEqual(@as(usize, 0), corrupt);
    try std.testing.expectEqual(@as(usize, 0), duplicates);
    try std.testing.expectEqual(total, received);
}

fn testFileDropCallback(path: []const u8, x: i32, y: i32) bool {
    test_drop_seen = std.mem.eql(u8, path, "/tmp/wispterm-drop.txt");
    test_drop_x = x;
    test_drop_y = y;
    return true;
}

test "macOS backend drains file drop events" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Drop Smoke");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    test_drop_seen = false;
    test_drop_x = 0;
    test_drop_y = 0;
    window.on_file_drop = testFileDropCallback;

    wispterm_macos_window_test_push_file_drop(window.hwnd, "/tmp/wispterm-drop.txt", 11, 22);
    _ = window.pollEvents();

    try std.testing.expect(test_drop_seen);
    try std.testing.expectEqual(@as(i32, 11), test_drop_x);
    try std.testing.expectEqual(@as(i32, 22), test_drop_y);
}

// Worker-thread idle wait: every window past the first runs its loop on a
// worker thread (Dock reopen / new-window), and the event-driven render gate
// blocks in pumpAppEvents between frames. -[NSApp nextEventMatchingMask:] is
// main-thread-only (AppKit throws NSInternalInconsistencyException off-main),
// so off-main the pump must block on the wakeup condition instead.
const WorkerPumpProbe = struct {
    ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    elapsed_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(-1),

    fn run(self: *@This()) void {
        // Consume any wakeup signalled before this test (earlier tests push
        // events) so the timed pump below measures only the test's wakeup.
        platform_window.pumpAppEvents(0.001);
        self.ready.store(true, .release);
        const timer = app_io.Timer.start();
        platform_window.pumpAppEvents(5.0);
        self.elapsed_ms.store(@intCast(timer.read() / std.time.ns_per_ms), .release);
    }

    fn awaitReady(self: *@This()) void {
        while (!self.ready.load(.acquire)) std.Thread.yield() catch {};
    }
};

test "macOS pumpAppEvents on a worker thread blocks and wakes on postWakeup" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Worker Pump");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    var probe = WorkerPumpProbe{};
    const worker = try std.Thread.spawn(.{}, WorkerPumpProbe.run, .{&probe});
    probe.awaitReady();
    // Even if this lands before the worker re-enters the pump, the wakeup must
    // not be lost: the next pump call has to return immediately.
    platform_window.postWakeup();
    worker.join();

    const elapsed = probe.elapsed_ms.load(.acquire);
    try std.testing.expect(elapsed >= 0);
    try std.testing.expect(elapsed < 3000);
}

test "macOS pumpAppEvents on a worker thread wakes when input is pushed" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Worker Pump Input");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    var probe = WorkerPumpProbe{};
    const worker = try std.Thread.spawn(.{}, WorkerPumpProbe.run, .{&probe});
    probe.awaitReady();
    wispterm_macos_window_test_push_key(window.hwnd, 0x41, false, false, false);
    worker.join();

    const elapsed = probe.elapsed_ms.load(.acquire);
    try std.testing.expect(elapsed >= 0);
    try std.testing.expect(elapsed < 3000);
}

test "macOS pumpAppEvents on a worker thread wakes when the IME preedit changes" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Worker Pump Preedit");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    var probe = WorkerPumpProbe{};
    const worker = try std.Thread.spawn(.{}, WorkerPumpProbe.run, .{&probe});
    probe.awaitReady();
    wispterm_macos_window_test_set_marked_text(window.hwnd, "ni", 2, 0);
    worker.join();

    const elapsed = probe.elapsed_ms.load(.acquire);
    try std.testing.expect(elapsed >= 0);
    try std.testing.expect(elapsed < 3000);
}

test "macOS loop-iteration scope drains objects autoreleased during the iteration" {
    // Regression for the 1.40.5 footprint leak: with no NSApplicationMain there
    // is no outer pool, so objects AppKit autoreleased in the render loop were
    // never freed. endLoopIteration must actually release them.
    var deallocated = false;
    const scope = platform_window.beginLoopIteration();
    wispterm_macos_test_autorelease_into_caller_pool(&deallocated);
    try std.testing.expect(!deallocated);
    platform_window.endLoopIteration(scope);
    try std.testing.expect(deallocated);
}

test "macOS isMaximized follows zoom/unzoom through the cached zoom state" {
    const title = std.unicode.utf8ToUtf16LeStringLiteral("WispTerm Zoom Cache");
    var window = try Window.init(320, 180, title, null, null, false);
    defer window.deinit();

    try std.testing.expect(!platform_window.isMaximized(window.hwnd));
    _ = platform_window.showMaximized(window.hwnd);
    try std.testing.expect(platform_window.isMaximized(window.hwnd));
    _ = platform_window.showRestored(window.hwnd);
    try std.testing.expect(!platform_window.isMaximized(window.hwnd));
}
