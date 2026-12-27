const std = @import("std");
const builtin = @import("builtin");
const input_key = @import("../../input/key.zig");
const Config = @import("../../config.zig");
const shell_integration = @import("../../platform/shell_integration.zig");
const remote_endpoint = @import("../../remote_endpoint.zig");
const settings_picker = @import("settings_picker.zig");
const settings_page_layout = @import("settings_page_layout.zig");

pub const SETTINGS_FONT_FAMILY_ROW: usize = 0;
pub const SETTINGS_FONT_SIZE_ROW: usize = 1;
pub const SETTINGS_THEME_ROW: usize = 2;
pub const SETTINGS_CONTROL_ROW_START: usize = 3;
pub const SHELL_INTEGRATION_ROWS: usize = if (shell_integration.supported) 2 else 0;
pub const SETTINGS_RAW_CONFIG_ROW: usize = SETTINGS_CONTROL_ROW_START + 9 + SHELL_INTEGRATION_ROWS;
pub const SETTINGS_RESTORE_DEFAULTS_ROW: usize = SETTINGS_CONTROL_ROW_START + 10 + SHELL_INTEGRATION_ROWS;
/// Free of the shell-integration / raw-config indices on every OS.
pub const SETTINGS_SYSTEM_PROXY_ROW: usize = SETTINGS_CONTROL_ROW_START + 13;
pub const SETTINGS_PROXY_ADDRESS_ROW: usize = SETTINGS_CONTROL_ROW_START + 14;
pub const SETTINGS_RESEARCH_PROXY_ROW: usize = SETTINGS_CONTROL_ROW_START + 15;
pub const SETTINGS_RESEARCH_PROXY_ADDRESS_ROW: usize = SETTINGS_CONTROL_ROW_START + 16;
/// Remote access rows (config keys `remote-*` / `lan-stream-enabled`).
pub const SETTINGS_REMOTE_ENABLED_ROW: usize = SETTINGS_CONTROL_ROW_START + 17;
pub const SETTINGS_REMOTE_SERVER_URL_ROW: usize = SETTINGS_CONTROL_ROW_START + 18;
pub const SETTINGS_REMOTE_DEVICE_NAME_ROW: usize = SETTINGS_CONTROL_ROW_START + 19;
pub const SETTINGS_REMOTE_SESSION_KEY_ROW: usize = SETTINGS_CONTROL_ROW_START + 20;
pub const SETTINGS_LAN_STREAM_ROW: usize = SETTINGS_CONTROL_ROW_START + 21;
pub const SETTINGS_REMOTE_RELAY_KEY_ROW: usize = SETTINGS_CONTROL_ROW_START + 22;
/// The LAN screen stream exists only on macOS (see `lan_stream.supported`);
/// mirrored here so this pure module stays free of platform imports.
pub const LAN_STREAM_SUPPORTED = builtin.os.tag == .macos;
/// The Remote category ends with the devices paired for agent control: one
/// row each, or a single row saying there are none. Unlike every other row
/// these come and go, so their ids sit apart from the fixed ones. The list
/// itself belongs to `ctl/pair_ui.zig`; this page only knows how long it is.
pub const SETTINGS_PAIRED_NONE_ROW: usize = 900;
pub const SETTINGS_PAIRED_ROW_BASE: usize = 1000;
/// More pairings than this are not listed.
pub const MAX_PAIRED_ROWS: usize = 64;

/// Which paired device a row id stands for.
pub fn pairedIndex(row_id: usize) ?usize {
    if (row_id < SETTINGS_PAIRED_ROW_BASE or row_id >= SETTINGS_PAIRED_ROW_BASE + MAX_PAIRED_ROWS) return null;
    return row_id - SETTINGS_PAIRED_ROW_BASE;
}

pub const Category = enum {
    general,
    appearance,
    ai,
    remote,
    system,
};

const GENERAL_ROWS = [_]usize{
    SETTINGS_CONTROL_ROW_START + 3, // shell
    SETTINGS_CONTROL_ROW_START + 6, // language
    SETTINGS_CONTROL_ROW_START + 7, // restore tabs
    SETTINGS_RAW_CONFIG_ROW,
    SETTINGS_RESTORE_DEFAULTS_ROW,
};
const APPEARANCE_ROWS = [_]usize{
    SETTINGS_FONT_FAMILY_ROW,
    SETTINGS_FONT_SIZE_ROW,
    SETTINGS_THEME_ROW,
    SETTINGS_CONTROL_ROW_START + 0, // cursor style
    SETTINGS_CONTROL_ROW_START + 1, // cursor blink
    SETTINGS_CONTROL_ROW_START + 2, // focus follows mouse
};
const AI_ROWS = [_]usize{
    SETTINGS_CONTROL_ROW_START + 4, // default AI
    SETTINGS_SYSTEM_PROXY_ROW, // enable provider proxy
    SETTINGS_PROXY_ADDRESS_ROW, // system proxy or host:port
    SETTINGS_RESEARCH_PROXY_ROW, // enable research proxy
    SETTINGS_RESEARCH_PROXY_ADDRESS_ROW, // inherited or custom research proxy
    SETTINGS_CONTROL_ROW_START + 5, // WeChat direct
    SETTINGS_CONTROL_ROW_START + 8, // distill suggestions
};
const REMOTE_ROWS_BASE = [_]usize{
    SETTINGS_REMOTE_ENABLED_ROW,
    SETTINGS_REMOTE_SERVER_URL_ROW,
    SETTINGS_REMOTE_RELAY_KEY_ROW,
    SETTINGS_REMOTE_DEVICE_NAME_ROW,
    SETTINGS_REMOTE_SESSION_KEY_ROW,
};
const REMOTE_ROWS = if (LAN_STREAM_SUPPORTED) REMOTE_ROWS_BASE ++ [_]usize{SETTINGS_LAN_STREAM_ROW} else REMOTE_ROWS_BASE;
const SYSTEM_ROWS = [_]usize{
    SETTINGS_CONTROL_ROW_START + 9, // Start menu
    SETTINGS_CONTROL_ROW_START + 10, // startup
};

pub fn categoryCount() usize {
    return if (shell_integration.supported) 5 else 4;
}

pub fn categoryAt(index: usize) ?Category {
    return switch (index) {
        0 => .general,
        1 => .appearance,
        2 => .ai,
        3 => .remote,
        4 => if (shell_integration.supported) .system else null,
        else => null,
    };
}

pub fn categoryRows(category: Category) []const usize {
    return switch (category) {
        .general => GENERAL_ROWS[0..],
        .appearance => APPEARANCE_ROWS[0..],
        .ai => AI_ROWS[0..],
        .remote => REMOTE_ROWS[0..],
        .system => if (shell_integration.supported) SYSTEM_ROWS[0..] else &.{},
    };
}

pub const Action = enum {
    open_font_picker,
    font_size_minus,
    font_size_plus,
    cycle_theme,
    cycle_theme_prev,
    cycle_cursor_style,
    toggle_cursor_blink,
    toggle_focus_follows_mouse,
    open_shell_picker,
    choose_picker_value,
    close_picker,
    cycle_default_ai_profile,
    cycle_default_ai_profile_prev,
    toggle_weixin_direct,
    cycle_language,
    toggle_restore_tabs,
    toggle_distill_suggest,
    toggle_system_proxy,
    edit_proxy,
    commit_proxy,
    toggle_research_proxy,
    edit_research_proxy,
    commit_research_proxy,
    toggle_remote_enabled,
    edit_remote_server_url,
    edit_remote_relay_key,
    edit_remote_device_name,
    edit_remote_session_key,
    commit_remote_field,
    toggle_lan_stream,
    /// Remove the paired device under the focus; asked for a second time.
    remove_paired_device,
    toggle_start_menu,
    toggle_startup,
    open_raw_config,
    restore_defaults,
    select_general,
    select_appearance,
    select_ai,
    select_remote,
    select_system,
};

/// Which remote text field an inline edit targets.
pub const RemoteField = enum {
    server_url,
    relay_key,
    device_name,
    session_key,

    pub fn row(self: RemoteField) usize {
        return switch (self) {
            .server_url => SETTINGS_REMOTE_SERVER_URL_ROW,
            .relay_key => SETTINGS_REMOTE_RELAY_KEY_ROW,
            .device_name => SETTINGS_REMOTE_DEVICE_NAME_ROW,
            .session_key => SETTINGS_REMOTE_SESSION_KEY_ROW,
        };
    }

    pub fn fromRow(row_id: usize) ?RemoteField {
        return switch (row_id) {
            SETTINGS_REMOTE_SERVER_URL_ROW => .server_url,
            SETTINGS_REMOTE_RELAY_KEY_ROW => .relay_key,
            SETTINGS_REMOTE_DEVICE_NAME_ROW => .device_name,
            SETTINGS_REMOTE_SESSION_KEY_ROW => .session_key,
            else => null,
        };
    }

    pub fn editAction(self: RemoteField) Action {
        return switch (self) {
            .server_url => .edit_remote_server_url,
            .relay_key => .edit_remote_relay_key,
            .device_name => .edit_remote_device_name,
            .session_key => .edit_remote_session_key,
        };
    }

    pub fn configKey(self: RemoteField) []const u8 {
        return switch (self) {
            .server_url => "remote-server-url",
            .relay_key => "remote-relay-key",
            .device_name => "remote-device-name",
            .session_key => "remote-session-key",
        };
    }

    /// Not shown outside of editing.
    pub fn secret(self: RemoteField) bool {
        return self == .relay_key or self == .session_key;
    }

    /// Whether `value` may be saved. Empty clears the setting.
    pub fn accepts(self: RemoteField, value: []const u8) bool {
        return switch (self) {
            .server_url => remoteServerUrlValid(value),
            .relay_key => value.len == 0 or remote_endpoint.validRelayKey(value),
            .device_name, .session_key => true,
        };
    }
};

pub const State = struct {
    visible: bool = false,
    category: Category = .general,
    focus: usize = GENERAL_ROWS[0],
    cfg_dirty: bool = true,
    cfg_loaded: bool = false,
    cfg_cache: Config = .{},
    picker: settings_picker.State = .{},
    picker_choices: []const []const u8 = &.{},
    picker_choices_owned: bool = false,
    picker_allocator: ?std.mem.Allocator = null,
    // Type-to-search for owned (font) lists: hundreds of families are
    // unusable with arrows alone (#647). `picker_view` holds the matches.
    picker_query: [64]u8 = undefined,
    picker_query_len: usize = 0,
    picker_view: std.ArrayListUnmanaged([]const u8) = .empty,
    proxy_editing: bool = false,
    proxy_draft_invalid: bool = false,
    proxy_draft_len: usize = 0,
    proxy_draft: [255]u8 = undefined,
    research_proxy_editing: bool = false,
    research_proxy_draft_invalid: bool = false,
    research_proxy_draft_len: usize = 0,
    research_proxy_draft: [255]u8 = undefined,
    remote_editing: ?RemoteField = null,
    remote_draft_invalid: bool = false,
    remote_draft_len: usize = 0,
    remote_draft: [remote_endpoint.max_relay_key_len]u8 = undefined,
    /// How many paired devices the Remote category lists.
    paired_count: usize = 0,
    /// The paired device whose removal waits for a second Enter.
    paired_confirm: ?usize = null,
    /// The first row the list showed last time. The list keeps still while the
    /// focused row stays in view, so a row does not move under the pointer
    /// between the two clicks that remove a paired device.
    first_row: usize = 0,

    /// Rows of the selected category, the paired devices included.
    pub fn rowCount(self: *const State) usize {
        const fixed = categoryRows(self.category).len;
        if (self.category != .remote) return fixed;
        return fixed + @max(1, self.paired_count);
    }

    pub fn rowAt(self: *const State, index: usize) ?usize {
        const fixed = categoryRows(self.category);
        if (index < fixed.len) return fixed[index];
        if (self.category != .remote) return null;
        const extra = index - fixed.len;
        if (self.paired_count == 0) return if (extra == 0) SETTINGS_PAIRED_NONE_ROW else null;
        return if (extra < self.paired_count) SETTINGS_PAIRED_ROW_BASE + extra else null;
    }

    /// The list of paired devices was read again: `count` of them now.
    pub fn setPairedCount(self: *State, count: usize) void {
        const shown = @min(count, MAX_PAIRED_ROWS);
        if (shown == self.paired_count) return;
        self.paired_count = shown;
        self.paired_confirm = null;
        if (self.category != .remote) return;
        // The row under the focus may be gone: fall back to the last one.
        for (0..self.rowCount()) |index| {
            if (self.rowAt(index) == self.focus) return;
        }
        self.focus = self.rowAt(self.rowCount() - 1).?;
    }

    pub fn open(self: *State) void {
        self.closePicker(null);
        self.endProxyEdit();
        self.endResearchProxyEdit();
        self.endRemoteEdit();
        self.visible = true;
        self.selectCategory(.general);
        self.cfg_dirty = true;
    }

    pub fn selectCategory(self: *State, category: Category) void {
        self.endProxyEdit();
        self.endResearchProxyEdit();
        self.endRemoteEdit();
        self.paired_confirm = null;
        const rows = categoryRows(category);
        if (rows.len == 0) return;
        self.category = category;
        self.focus = rows[0];
    }

    pub fn focusIndex(self: *const State) usize {
        for (0..self.rowCount()) |idx| {
            if (self.rowAt(idx) == self.focus) return idx;
        }
        return 0;
    }

    fn moveFocus(self: *State, delta: isize) void {
        self.paired_confirm = null;
        const row_count = self.rowCount();
        if (row_count == 0) return;
        const current: isize = @intCast(self.focusIndex());
        const count: isize = @intCast(row_count);
        self.focus = self.rowAt(@intCast(@mod(current + delta, count))).?;
    }

    /// Enter or a click on a paired device: the first asks, the second
    /// removes. Delete and Backspace ask too.
    fn pairedPrimary(self: *State, index: usize) ?Action {
        if (self.paired_confirm == index) return .remove_paired_device;
        self.paired_confirm = index;
        return null;
    }

    pub fn close(self: *State, allocator: ?std.mem.Allocator) void {
        self.visible = false;
        self.paired_confirm = null;
        self.endProxyEdit();
        self.endResearchProxyEdit();
        self.endRemoteEdit();
        self.closePicker(null);
        if (self.cfg_loaded) {
            const alloc = allocator orelse return;
            self.cfg_cache.deinit(alloc);
            self.cfg_loaded = false;
        }
        self.cfg_cache = .{};
        self.cfg_dirty = true;
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.closePicker(allocator);
        self.endResearchProxyEdit();
        self.endRemoteEdit();
        if (self.cfg_loaded) self.cfg_cache.deinit(allocator);
        self.cfg_cache = .{};
        self.cfg_loaded = false;
        self.cfg_dirty = true;
        self.visible = false;
    }

    pub fn reloadConfig(self: *State) void {
        self.cfg_dirty = true;
    }

    pub fn cfg(self: *State, allocator: std.mem.Allocator) *Config {
        if (self.cfg_dirty) {
            if (self.cfg_loaded) {
                self.cfg_cache.deinit(allocator);
                self.cfg_loaded = false;
            }
            self.cfg_cache = .{};
            self.cfg_cache = Config.load(allocator) catch {
                self.cfg_dirty = false;
                return &self.cfg_cache;
            };
            self.cfg_loaded = true;
            self.cfg_dirty = false;
        }
        return &self.cfg_cache;
    }

    pub fn openPicker(self: *State, kind: settings_picker.Kind, choices: []const []const u8, current: []const u8, owned: bool, allocator: ?std.mem.Allocator) void {
        std.debug.assert(!owned or allocator != null);
        self.closePicker(null);
        self.picker_choices = choices;
        self.picker_choices_owned = owned;
        self.picker_allocator = if (owned) allocator else null;
        self.picker.open(kind, choices, current);
    }

    pub fn closePicker(self: *State, allocator: ?std.mem.Allocator) void {
        if (self.picker_choices_owned) {
            if (self.picker_allocator orelse allocator) |alloc| {
                for (self.picker_choices) |choice| alloc.free(choice);
                alloc.free(self.picker_choices);
                self.picker_view.deinit(alloc);
            } else return;
        }
        self.picker.close();
        self.picker_view = .empty;
        self.picker_query_len = 0;
        self.picker_choices = &.{};
        self.picker_choices_owned = false;
        self.picker_allocator = null;
    }

    pub fn pickerOpen(self: *const State) bool {
        return self.picker.kind != null;
    }

    pub fn pickerKind(self: *const State) ?settings_picker.Kind {
        return self.picker.kind;
    }

    /// The choices currently listed: every choice, or the search matches.
    fn pickerVisible(self: *const State) []const []const u8 {
        return if (self.picker_query_len > 0) self.picker_view.items else self.picker_choices;
    }

    pub fn pickerCount(self: *const State) usize {
        return if (self.pickerOpen()) self.pickerVisible().len else 0;
    }

    pub fn pickerValue(self: *const State) ?[]const u8 {
        return self.picker.selectedValue(self.pickerVisible());
    }

    pub fn pickerValueAt(self: *const State, index: usize) ?[]const u8 {
        const visible = self.pickerVisible();
        if (!self.pickerOpen() or index >= visible.len) return null;
        return visible[index];
    }

    pub fn selectPickerIndex(self: *State, index: usize) bool {
        if (!self.pickerOpen() or index >= self.pickerVisible().len) return false;
        self.picker.selected = index;
        return true;
    }

    pub fn pickerQuery(self: *const State) []const u8 {
        return self.picker_query[0..self.picker_query_len];
    }

    /// Append a typed character to the picker search. Only owned lists (the
    /// font picker) are searchable; the short shell list ignores typing.
    pub fn insertPickerChar(self: *State, cp: u21) bool {
        if (!self.pickerOpen()) return false;
        const alloc = self.picker_allocator orelse return true;
        if (cp < 32 or cp == 127) return true;
        var utf8: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &utf8) catch return true;
        if (self.picker_query_len + n > self.picker_query.len) return true;
        @memcpy(self.picker_query[self.picker_query_len..][0..n], utf8[0..n]);
        self.picker_query_len += n;
        self.refilterPicker(alloc);
        return true;
    }

    fn pickerBackspace(self: *State) void {
        if (self.picker_query_len == 0) return;
        var end = self.picker_query_len - 1;
        while (end > 0 and (self.picker_query[end] & 0xC0) == 0x80) end -= 1; // drop a whole UTF-8 char
        self.picker_query_len = end;
        if (self.picker_allocator) |alloc| self.refilterPicker(alloc);
    }

    fn refilterPicker(self: *State, alloc: std.mem.Allocator) void {
        self.picker.selected = 0;
        self.picker_view.clearRetainingCapacity();
        const query = self.pickerQuery();
        for (self.picker_choices) |choice| {
            if (std.ascii.findIgnoreCase(choice, query) == null) continue;
            self.picker_view.append(alloc, choice) catch return;
        }
    }

    pub fn beginProxyEdit(self: *State, current: []const u8) void {
        const trimmed = std.mem.trim(u8, current, " \t\r\n");
        const n = @min(trimmed.len, self.proxy_draft.len);
        @memcpy(self.proxy_draft[0..n], trimmed[0..n]);
        self.proxy_draft_len = n;
        self.proxy_editing = true;
        self.proxy_draft_invalid = false;
    }

    pub fn endProxyEdit(self: *State) void {
        self.proxy_editing = false;
        self.proxy_draft_len = 0;
        self.proxy_draft_invalid = false;
    }

    pub fn proxyDraft(self: *const State) []const u8 {
        return self.proxy_draft[0..self.proxy_draft_len];
    }

    pub fn insertProxyChar(self: *State, cp: u21) bool {
        if (!self.proxy_editing) return false;
        if (cp < 33 or cp > 126) return true;
        const c: u8 = @intCast(cp);
        if (!proxyAddressChar(c) or self.proxy_draft_len >= self.proxy_draft.len) return true;
        self.proxy_draft[self.proxy_draft_len] = c;
        self.proxy_draft_len += 1;
        self.proxy_draft_invalid = false;
        return true;
    }

    pub fn proxyBackspace(self: *State) void {
        if (self.proxy_draft_len > 0) self.proxy_draft_len -= 1;
        self.proxy_draft_invalid = false;
    }

    pub fn beginResearchProxyEdit(self: *State, current: []const u8) void {
        const trimmed = std.mem.trim(u8, current, " \t\r\n");
        const n = @min(trimmed.len, self.research_proxy_draft.len);
        @memcpy(self.research_proxy_draft[0..n], trimmed[0..n]);
        self.research_proxy_draft_len = n;
        self.research_proxy_editing = true;
        self.research_proxy_draft_invalid = false;
    }

    pub fn endResearchProxyEdit(self: *State) void {
        self.research_proxy_editing = false;
        self.research_proxy_draft_len = 0;
        self.research_proxy_draft_invalid = false;
    }

    pub fn researchProxyDraft(self: *const State) []const u8 {
        return self.research_proxy_draft[0..self.research_proxy_draft_len];
    }

    pub fn insertResearchProxyChar(self: *State, cp: u21) bool {
        if (!self.research_proxy_editing) return false;
        if (cp < 33 or cp > 126) return true;
        const c: u8 = @intCast(cp);
        if (!proxyAddressChar(c) or self.research_proxy_draft_len >= self.research_proxy_draft.len) return true;
        self.research_proxy_draft[self.research_proxy_draft_len] = c;
        self.research_proxy_draft_len += 1;
        self.research_proxy_draft_invalid = false;
        return true;
    }

    pub fn researchProxyBackspace(self: *State) void {
        if (self.research_proxy_draft_len > 0) self.research_proxy_draft_len -= 1;
        self.research_proxy_draft_invalid = false;
    }

    pub fn beginRemoteEdit(self: *State, field: RemoteField, current: []const u8) void {
        const trimmed = std.mem.trim(u8, current, " \t\r\n");
        const n = @min(trimmed.len, self.remote_draft.len);
        @memcpy(self.remote_draft[0..n], trimmed[0..n]);
        self.remote_draft_len = n;
        self.remote_editing = field;
        self.remote_draft_invalid = false;
    }

    pub fn endRemoteEdit(self: *State) void {
        self.remote_editing = null;
        self.remote_draft_len = 0;
        self.remote_draft_invalid = false;
    }

    pub fn remoteDraft(self: *const State) []const u8 {
        return self.remote_draft[0..self.remote_draft_len];
    }

    /// The device name is free text (UTF-8, spaces allowed); the relay URL and
    /// the keys are single ASCII tokens without whitespace.
    pub fn insertRemoteChar(self: *State, cp: u21) bool {
        const field = self.remote_editing orelse return false;
        if (cp < 32 or cp == 127) return true;
        if (field != .device_name and (cp > 126 or cp == ' ')) return true;
        var utf8: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &utf8) catch return true;
        if (self.remote_draft_len + n > self.remote_draft.len) return true;
        @memcpy(self.remote_draft[self.remote_draft_len..][0..n], utf8[0..n]);
        self.remote_draft_len += n;
        self.remote_draft_invalid = false;
        return true;
    }

    pub fn remoteBackspace(self: *State) void {
        if (self.remote_draft_len == 0) return;
        var end = self.remote_draft_len - 1;
        while (end > 0 and (self.remote_draft[end] & 0xC0) == 0x80) end -= 1; // drop a whole UTF-8 char
        self.remote_draft_len = end;
        self.remote_draft_invalid = false;
    }

    pub fn handleKey(self: *State, ev: input_key.KeyEvent) ?Action {
        if (self.remote_editing != null) {
            return switch (ev.key) {
                .escape => blk: {
                    self.endRemoteEdit();
                    break :blk null;
                },
                .enter => .commit_remote_field,
                .backspace, .delete => blk: {
                    self.remoteBackspace();
                    break :blk null;
                },
                else => null,
            };
        }
        if (self.research_proxy_editing) {
            return switch (ev.key) {
                .escape => blk: {
                    self.endResearchProxyEdit();
                    break :blk null;
                },
                .enter => .commit_research_proxy,
                .backspace, .delete => blk: {
                    self.researchProxyBackspace();
                    break :blk null;
                },
                else => null,
            };
        }
        if (self.proxy_editing) {
            return switch (ev.key) {
                .escape => blk: {
                    self.endProxyEdit();
                    break :blk null;
                },
                .enter => .commit_proxy,
                .backspace, .delete => blk: {
                    self.proxyBackspace();
                    break :blk null;
                },
                else => null,
            };
        }
        if (self.pickerOpen()) {
            return switch (ev.key) {
                .escape, .arrow_left => .close_picker,
                .arrow_down, .tab => blk: {
                    self.picker.move(1, self.pickerVisible().len);
                    break :blk null;
                },
                .arrow_up => blk: {
                    self.picker.move(-1, self.pickerVisible().len);
                    break :blk null;
                },
                .backspace, .delete => blk: {
                    self.pickerBackspace();
                    break :blk null;
                },
                .enter, .arrow_right => .choose_picker_value,
                else => null,
            };
        }
        if (pairedIndex(self.focus)) |index| {
            const armed = self.paired_confirm == index;
            switch (ev.key) {
                .enter => return self.pairedPrimary(index),
                .delete, .backspace => if (!armed) return self.pairedPrimary(index),
                else => {},
            }
        }
        // Any other key takes back a removal that was waiting for its Enter.
        self.paired_confirm = null;
        switch (ev.key) {
            .escape => return null,
            .arrow_down, .tab => {
                self.moveFocus(1);
                return null;
            },
            .arrow_up => {
                self.moveFocus(-1);
                return null;
            },
            .arrow_left => return self.focusLeftAction(),
            .arrow_right => return self.focusRightAction(),
            .enter => return self.focusPrimaryAction(),
            else => return null,
        }
    }

    pub fn handleScroll(self: *State, delta_y: f64) void {
        if (!self.visible) return;
        if (self.pickerOpen()) {
            if (delta_y > 0) self.picker.move(-1, self.pickerVisible().len) else if (delta_y < 0) self.picker.move(1, self.pickerVisible().len);
            return;
        }
        if (delta_y > 0) {
            self.moveFocus(-1);
        } else if (delta_y < 0) {
            self.moveFocus(1);
        }
    }

    pub fn hitTest(self: *State, layout: settings_page_layout.Layout, x: f32, y: f32) ?Action {
        if (layout.categoryAt(x, y)) |index| {
            return switch (categoryAt(index) orelse return null) {
                .general => .select_general,
                .appearance => .select_appearance,
                .ai => .select_ai,
                .remote => .select_remote,
                .system => .select_system,
            };
        }

        const row_index = layout.rowAt(x, y) orelse return null;
        if (self.pickerOpen()) {
            if (!self.selectPickerIndex(row_index)) return null;
            return .choose_picker_value;
        }
        const row = self.rowAt(row_index) orelse return null;
        if (self.paired_confirm != null and self.focus != row) {
            // A removal was waiting for its second press. A click on any other
            // row only calls it off: it must not also switch that row.
            self.paired_confirm = null;
            self.focus = row;
            return null;
        }
        if (pairedIndex(row)) |index| {
            self.focus = row;
            return self.pairedPrimary(index);
        }
        self.focus = row;
        if (row == SETTINGS_PAIRED_NONE_ROW) return null;

        if (row == SETTINGS_FONT_SIZE_ROW) {
            return switch (layout.fontControlAt(x) orelse return null) {
                .minus => .font_size_minus,
                .plus => .font_size_plus,
            };
        }
        if (row == SETTINGS_THEME_ROW) return .cycle_theme;
        if (row == SETTINGS_FONT_FAMILY_ROW) return .open_font_picker;

        const control_row = row - SETTINGS_CONTROL_ROW_START;
        if (shell_integration.supported) {
            if (control_row == 9) return .toggle_start_menu;
            if (control_row == 10) return .toggle_startup;
        }
        return switch (control_row) {
            0 => .cycle_cursor_style,
            1 => .toggle_cursor_blink,
            2 => .toggle_focus_follows_mouse,
            3 => .open_shell_picker,
            4 => .cycle_default_ai_profile,
            5 => .toggle_weixin_direct,
            6 => .cycle_language,
            7 => .toggle_restore_tabs,
            8 => .toggle_distill_suggest,
            13 => .toggle_system_proxy,
            14 => .edit_proxy,
            15 => .toggle_research_proxy,
            16 => .edit_research_proxy,
            17 => .toggle_remote_enabled,
            18 => .edit_remote_server_url,
            19 => .edit_remote_device_name,
            20 => .edit_remote_session_key,
            21 => .toggle_lan_stream,
            22 => .edit_remote_relay_key,
            9 + SHELL_INTEGRATION_ROWS => .open_raw_config,
            10 + SHELL_INTEGRATION_ROWS => .restore_defaults,
            else => null,
        };
    }

    pub fn firstVisibleRow(self: *const State, visible_rows: usize) usize {
        const row_count = self.rowCount();
        if (visible_rows == 0 or row_count <= visible_rows) return 0;
        const focus = @min(self.focusIndex(), row_count - 1);
        if (focus < visible_rows) return 0;
        return @min(focus - visible_rows + 1, row_count - visible_rows);
    }

    pub fn focusPrimaryAction(self: *const State) ?Action {
        if (shell_integration.supported) {
            if (self.focus == SETTINGS_CONTROL_ROW_START + 9) return .toggle_start_menu;
            if (self.focus == SETTINGS_CONTROL_ROW_START + 10) return .toggle_startup;
        }
        return switch (self.focus) {
            SETTINGS_FONT_FAMILY_ROW => .open_font_picker,
            SETTINGS_FONT_SIZE_ROW => .font_size_plus,
            SETTINGS_THEME_ROW => .cycle_theme,
            SETTINGS_CONTROL_ROW_START + 0 => .cycle_cursor_style,
            SETTINGS_CONTROL_ROW_START + 1 => .toggle_cursor_blink,
            SETTINGS_CONTROL_ROW_START + 2 => .toggle_focus_follows_mouse,
            SETTINGS_CONTROL_ROW_START + 3 => .open_shell_picker,
            SETTINGS_CONTROL_ROW_START + 4 => .cycle_default_ai_profile,
            SETTINGS_CONTROL_ROW_START + 5 => .toggle_weixin_direct,
            SETTINGS_CONTROL_ROW_START + 6 => .cycle_language,
            SETTINGS_CONTROL_ROW_START + 7 => .toggle_restore_tabs,
            SETTINGS_CONTROL_ROW_START + 8 => .toggle_distill_suggest,
            SETTINGS_SYSTEM_PROXY_ROW => .toggle_system_proxy,
            SETTINGS_PROXY_ADDRESS_ROW => .edit_proxy,
            SETTINGS_RESEARCH_PROXY_ROW => .toggle_research_proxy,
            SETTINGS_RESEARCH_PROXY_ADDRESS_ROW => .edit_research_proxy,
            SETTINGS_REMOTE_ENABLED_ROW => .toggle_remote_enabled,
            SETTINGS_REMOTE_SERVER_URL_ROW => .edit_remote_server_url,
            SETTINGS_REMOTE_RELAY_KEY_ROW => .edit_remote_relay_key,
            SETTINGS_REMOTE_DEVICE_NAME_ROW => .edit_remote_device_name,
            SETTINGS_REMOTE_SESSION_KEY_ROW => .edit_remote_session_key,
            SETTINGS_LAN_STREAM_ROW => .toggle_lan_stream,
            SETTINGS_CONTROL_ROW_START + 9 + SHELL_INTEGRATION_ROWS => .open_raw_config,
            SETTINGS_CONTROL_ROW_START + 10 + SHELL_INTEGRATION_ROWS => .restore_defaults,
            else => null,
        };
    }

    pub fn focusLeftAction(self: *const State) ?Action {
        return switch (self.focus) {
            SETTINGS_FONT_SIZE_ROW => .font_size_minus,
            SETTINGS_THEME_ROW => .cycle_theme_prev,
            SETTINGS_CONTROL_ROW_START + 4 => .cycle_default_ai_profile_prev,
            else => null,
        };
    }

    pub fn focusRightAction(self: *const State) ?Action {
        return switch (self.focus) {
            SETTINGS_FONT_SIZE_ROW => .font_size_plus,
            SETTINGS_THEME_ROW => .cycle_theme,
            else => self.focusPrimaryAction(),
        };
    }
};

test "settings page state open resets to General and marks config dirty" {
    var state = State{ .visible = false, .focus = 4, .cfg_dirty = false };

    state.open();

    try std.testing.expect(state.visible);
    try std.testing.expectEqual(Category.general, state.category);
    try std.testing.expectEqual(GENERAL_ROWS[0], state.focus);
    try std.testing.expect(state.cfg_dirty);
}

test "settings page key navigation wraps within the selected category" {
    var state = State{ .visible = true, .category = .appearance, .focus = APPEARANCE_ROWS[0] };

    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .arrow_up }));
    try std.testing.expectEqual(APPEARANCE_ROWS[APPEARANCE_ROWS.len - 1], state.focus);

    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .arrow_down }));
    try std.testing.expectEqual(APPEARANCE_ROWS[0], state.focus);

    try std.testing.expectEqual(Action.open_font_picker, state.handleKey(.{ .key = .enter }).?);
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .arrow_down }));
    try std.testing.expectEqual(Action.font_size_plus, state.handleKey(.{ .key = .enter }).?);
    try std.testing.expectEqual(Action.font_size_minus, state.handleKey(.{ .key = .arrow_left }).?);
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .escape }));
}

test "settings page exposes shell integration rows only on Windows" {
    try std.testing.expectEqual(if (shell_integration.supported) @as(usize, 2) else 0, SHELL_INTEGRATION_ROWS);
    if (shell_integration.supported) {
        var state = State{ .visible = true, .focus = SETTINGS_CONTROL_ROW_START + 9 };
        try std.testing.expectEqual(Action.toggle_start_menu, state.focusPrimaryAction().?);
        state.focus += 1;
        try std.testing.expectEqual(Action.toggle_startup, state.focusPrimaryAction().?);
    }
}

/// A relay URL the remote client can dial: http(s):// or ws(s):// with a host.
/// Mirrors `remote_client.buildEndpoint` so the Settings page rejects what the
/// client would reject at startup. Empty is allowed (clears the key).
pub fn remoteServerUrlValid(value: []const u8) bool {
    if (value.len == 0) return true;
    const uri = std.Uri.parse(value) catch return false;
    const host = uri.host orelse return false;
    if (host.percent_encoded.len == 0) return false;
    const scheme = uri.scheme;
    return std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "wss") or
        std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "ws");
}

test "remote server url validation matches the relay client" {
    try std.testing.expect(remoteServerUrlValid(""));
    try std.testing.expect(remoteServerUrlValid("https://remote.example.com"));
    try std.testing.expect(remoteServerUrlValid("ws://127.0.0.1:8787/relay"));
    try std.testing.expect(!remoteServerUrlValid("remote.example.com"));
    try std.testing.expect(!remoteServerUrlValid("ftp://remote.example.com"));
    try std.testing.expect(!remoteServerUrlValid("https://"));
}

test "remote category lists the remote-* rows and the LAN stream only on macOS" {
    const rows = categoryRows(.remote);
    try std.testing.expectEqual(SETTINGS_REMOTE_ENABLED_ROW, rows[0]);
    try std.testing.expectEqual(SETTINGS_REMOTE_RELAY_KEY_ROW, rows[2]);
    try std.testing.expectEqual(SETTINGS_REMOTE_SESSION_KEY_ROW, rows[4]);
    try std.testing.expectEqual(@as(usize, if (LAN_STREAM_SUPPORTED) 6 else 5), rows.len);
    try std.testing.expectEqual(Category.remote, categoryAt(3).?);
    try std.testing.expectEqual(if (shell_integration.supported) @as(usize, 5) else 4, categoryCount());
}

test "the remote category ends with the paired devices, or one row saying there are none" {
    var state = State{ .visible = true };
    state.selectCategory(.remote);
    const fixed = categoryRows(.remote).len;

    try std.testing.expectEqual(fixed + 1, state.rowCount());
    try std.testing.expectEqual(SETTINGS_PAIRED_NONE_ROW, state.rowAt(fixed).?);
    try std.testing.expectEqual(@as(?usize, null), state.rowAt(fixed + 1));

    state.setPairedCount(2);
    try std.testing.expectEqual(fixed + 2, state.rowCount());
    try std.testing.expectEqual(SETTINGS_REMOTE_ENABLED_ROW, state.rowAt(0).?);
    try std.testing.expectEqual(SETTINGS_PAIRED_ROW_BASE, state.rowAt(fixed).?);
    try std.testing.expectEqual(SETTINGS_PAIRED_ROW_BASE + 1, state.rowAt(fixed + 1).?);
    try std.testing.expectEqual(@as(?usize, null), state.rowAt(fixed + 2));
    try std.testing.expectEqual(@as(?usize, 1), pairedIndex(SETTINGS_PAIRED_ROW_BASE + 1));
    try std.testing.expectEqual(@as(?usize, null), pairedIndex(SETTINGS_PAIRED_NONE_ROW));
    try std.testing.expectEqual(@as(?usize, null), pairedIndex(SETTINGS_REMOTE_ENABLED_ROW));
    try std.testing.expectEqual(@as(?usize, null), pairedIndex(SETTINGS_PAIRED_ROW_BASE + MAX_PAIRED_ROWS));

    // Other categories never grow, whatever is paired.
    state.selectCategory(.appearance);
    try std.testing.expectEqual(APPEARANCE_ROWS.len, state.rowCount());
    try std.testing.expectEqual(@as(?usize, null), state.rowAt(APPEARANCE_ROWS.len));

    // A list longer than the page shows is cut, not overrun.
    state.setPairedCount(MAX_PAIRED_ROWS + 9);
    try std.testing.expectEqual(MAX_PAIRED_ROWS, state.paired_count);
}

test "arrow keys walk from the fixed remote rows into the paired devices and wrap" {
    var state = State{ .visible = true };
    state.selectCategory(.remote);
    state.setPairedCount(2);

    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .arrow_up }));
    try std.testing.expectEqual(SETTINGS_PAIRED_ROW_BASE + 1, state.focus);
    try std.testing.expectEqual(state.rowCount() - 1, state.focusIndex());
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .arrow_up }));
    try std.testing.expectEqual(SETTINGS_PAIRED_ROW_BASE, state.focus);
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .arrow_down }));
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .arrow_down }));
    try std.testing.expectEqual(SETTINGS_REMOTE_ENABLED_ROW, state.focus);

    // The view follows the focus into the list.
    state.focus = SETTINGS_PAIRED_ROW_BASE + 1;
    try std.testing.expectEqual(state.rowCount() - 3, state.firstVisibleRow(3));

    // With nothing paired the lone row can be reached and does nothing.
    state.setPairedCount(0);
    try std.testing.expectEqual(SETTINGS_PAIRED_NONE_ROW, state.focus);
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .enter }));
    try std.testing.expectEqual(@as(?usize, null), state.paired_confirm);
}

test "a paired device is removed by Enter twice; anything else in between takes it back" {
    var state = State{ .visible = true };
    state.selectCategory(.remote);
    state.setPairedCount(2);
    state.focus = SETTINGS_PAIRED_ROW_BASE;

    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .enter }));
    try std.testing.expectEqual(@as(?usize, 0), state.paired_confirm);
    try std.testing.expectEqual(Action.remove_paired_device, state.handleKey(.{ .key = .enter }).?);

    // Delete and Backspace ask as well, but never confirm.
    state.paired_confirm = null;
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .delete }));
    try std.testing.expectEqual(@as(?usize, 0), state.paired_confirm);
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .delete }));
    try std.testing.expectEqual(@as(?usize, null), state.paired_confirm);
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .backspace }));
    try std.testing.expectEqual(@as(?usize, 0), state.paired_confirm);

    // Escape, a stray key, moving away, the wheel, another category: all cancel.
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .escape }));
    try std.testing.expectEqual(@as(?usize, null), state.paired_confirm);
    _ = state.handleKey(.{ .key = .enter });
    _ = state.handleKey(.{ .key = .arrow_right });
    try std.testing.expectEqual(@as(?usize, null), state.paired_confirm);
    _ = state.handleKey(.{ .key = .enter });
    _ = state.handleKey(.{ .key = .arrow_down });
    try std.testing.expectEqual(@as(?usize, null), state.paired_confirm);
    try std.testing.expectEqual(SETTINGS_PAIRED_ROW_BASE + 1, state.focus);
    // Enter on the row moved to asks about that one: it is not a second Enter.
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .enter }));
    try std.testing.expectEqual(@as(?usize, 1), state.paired_confirm);
    state.handleScroll(1);
    try std.testing.expectEqual(@as(?usize, null), state.paired_confirm);
    _ = state.handleKey(.{ .key = .enter });
    state.selectCategory(.general);
    try std.testing.expectEqual(@as(?usize, null), state.paired_confirm);
}

test "when the list of paired devices shrinks, the focus and a pending removal do not point past it" {
    var state = State{ .visible = true };
    state.selectCategory(.remote);
    state.setPairedCount(3);
    state.focus = SETTINGS_PAIRED_ROW_BASE + 2;
    _ = state.handleKey(.{ .key = .enter });
    try std.testing.expectEqual(@as(?usize, 2), state.paired_confirm);

    state.setPairedCount(2);
    try std.testing.expectEqual(@as(?usize, null), state.paired_confirm);
    try std.testing.expectEqual(SETTINGS_PAIRED_ROW_BASE + 1, state.focus);
    state.setPairedCount(0);
    try std.testing.expectEqual(SETTINGS_PAIRED_NONE_ROW, state.focus);

    // A fixed row under the focus stays put, and so does an unchanged list.
    state.focus = SETTINGS_REMOTE_ENABLED_ROW;
    state.setPairedCount(4);
    try std.testing.expectEqual(SETTINGS_REMOTE_ENABLED_ROW, state.focus);
    state.focus = SETTINGS_PAIRED_ROW_BASE + 3;
    _ = state.handleKey(.{ .key = .enter });
    state.setPairedCount(4);
    try std.testing.expectEqual(@as(?usize, 3), state.paired_confirm);

    // In another category the focus is none of this list's business.
    state.selectCategory(.general);
    state.setPairedCount(0);
    try std.testing.expectEqual(GENERAL_ROWS[0], state.focus);
}

test "remote text rows edit inline and commit on Enter" {
    var state = State{ .visible = true, .category = .remote, .focus = SETTINGS_REMOTE_SERVER_URL_ROW };
    try std.testing.expectEqual(Action.edit_remote_server_url, state.focusPrimaryAction().?);
    state.focus = SETTINGS_REMOTE_RELAY_KEY_ROW;
    try std.testing.expectEqual(Action.edit_remote_relay_key, state.focusPrimaryAction().?);
    try std.testing.expect(RemoteField.relay_key.accepts("") and RemoteField.relay_key.accepts("0123456789abcdef"));
    try std.testing.expect(!RemoteField.relay_key.accepts("quo\"te"));
    state.focus = SETTINGS_REMOTE_DEVICE_NAME_ROW;
    try std.testing.expectEqual(Action.edit_remote_device_name, state.focusPrimaryAction().?);
    state.focus = SETTINGS_REMOTE_SESSION_KEY_ROW;
    try std.testing.expectEqual(Action.edit_remote_session_key, state.focusPrimaryAction().?);
    state.focus = SETTINGS_REMOTE_ENABLED_ROW;
    try std.testing.expectEqual(Action.toggle_remote_enabled, state.focusPrimaryAction().?);

    state.beginRemoteEdit(.server_url, " https://remote.example.com ");
    try std.testing.expectEqualStrings("https://remote.example.com", state.remoteDraft());
    try std.testing.expect(state.insertRemoteChar(' ')); // consumed, not inserted
    try std.testing.expect(state.insertRemoteChar('/'));
    try std.testing.expectEqualStrings("https://remote.example.com/", state.remoteDraft());
    try std.testing.expectEqual(Action.commit_remote_field, state.handleKey(.{ .key = .enter }).?);
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .escape }));
    try std.testing.expect(state.remote_editing == null);

    state.beginRemoteEdit(.device_name, "");
    try std.testing.expect(state.insertRemoteChar('工'));
    try std.testing.expect(state.insertRemoteChar(' '));
    try std.testing.expect(state.insertRemoteChar('A'));
    try std.testing.expectEqualStrings("工 A", state.remoteDraft());
    _ = state.handleKey(.{ .key = .backspace });
    _ = state.handleKey(.{ .key = .backspace });
    _ = state.handleKey(.{ .key = .backspace });
    try std.testing.expectEqualStrings("", state.remoteDraft());
    state.selectCategory(.ai);
    try std.testing.expect(state.remote_editing == null);
}

fn proxyAddressChar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', ':', '-', '_', '[', ']', '/' => true,
        else => false,
    };
}

test "settings proxy address accepts host:port and backspace" {
    var state = State{ .visible = true, .category = .ai, .focus = SETTINGS_PROXY_ADDRESS_ROW };
    try std.testing.expectEqual(Action.edit_proxy, state.focusPrimaryAction().?);
    state.beginProxyEdit("127.0.0.1:1");
    try std.testing.expect(state.insertProxyChar('2'));
    try std.testing.expect(state.insertProxyChar(' '));
    try std.testing.expectEqualStrings("127.0.0.1:12", state.proxyDraft());
    state.proxyBackspace();
    try std.testing.expectEqualStrings("127.0.0.1:1", state.proxyDraft());
    try std.testing.expectEqual(Action.commit_proxy, state.handleKey(.{ .key = .enter }).?);
    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .escape }));
    try std.testing.expect(!state.proxy_editing);
}

test "settings research proxy toggle and address edit are independent" {
    var state = State{ .visible = true, .category = .ai, .focus = SETTINGS_RESEARCH_PROXY_ROW };
    try std.testing.expectEqual(Action.toggle_research_proxy, state.focusPrimaryAction().?);
    state.focus = SETTINGS_RESEARCH_PROXY_ADDRESS_ROW;
    try std.testing.expectEqual(Action.edit_research_proxy, state.focusPrimaryAction().?);
    state.beginResearchProxyEdit("");
    try std.testing.expect(state.insertResearchProxyChar('1'));
    try std.testing.expectEqualStrings("1", state.researchProxyDraft());
    try std.testing.expectEqual(Action.commit_research_proxy, state.handleKey(.{ .key = .enter }).?);
    state.endResearchProxyEdit();
}

test "settings page category selection scopes visible rows" {
    var state = State{ .visible = true };
    state.selectCategory(.ai);
    state.focus = AI_ROWS[AI_ROWS.len - 1];

    const scroll = state.firstVisibleRow(2);

    try std.testing.expectEqual(Category.ai, state.category);
    try std.testing.expectEqual(AI_ROWS.len - 2, scroll);
}

test "appearance exposes font family before font size" {
    const rows = categoryRows(.appearance);
    try std.testing.expectEqual(SETTINGS_FONT_FAMILY_ROW, rows[0]);
    try std.testing.expectEqual(SETTINGS_FONT_SIZE_ROW, rows[1]);
}

test "settings page choice picker handles navigation selection and cancel" {
    const choices = [_][]const u8{ "bash", "zsh", "fish" };
    var state = State{ .visible = true };
    state.openPicker(.shell, &choices, "zsh", false, null);

    try std.testing.expectEqual(@as(?Action, null), state.handleKey(.{ .key = .arrow_down }));
    try std.testing.expectEqualStrings("fish", state.pickerValue().?);
    try std.testing.expectEqual(Action.choose_picker_value, state.handleKey(.{ .key = .enter }).?);
    try std.testing.expectEqual(Action.close_picker, state.handleKey(.{ .key = .escape }).?);
}

test "settings page font picker filters by typed text and backspace restores the list" {
    const gpa = std.testing.allocator;
    const raw = [_][]const u8{ "JetBrains Mono", "Microsoft YaHei", "SimHei", "SimSun" };
    const choices = try gpa.alloc([]const u8, raw.len);
    for (raw, 0..) |name, i| choices[i] = try gpa.dupe(u8, name);

    var state = State{ .visible = true };
    state.openPicker(.font_family, choices, "JetBrains Mono", true, gpa);
    defer state.closePicker(null);

    for ("HEI") |ch| try std.testing.expect(state.insertPickerChar(ch));
    try std.testing.expectEqualStrings("HEI", state.pickerQuery());
    try std.testing.expectEqual(@as(usize, 2), state.pickerCount());
    try std.testing.expectEqualStrings("Microsoft YaHei", state.pickerValue().?);
    _ = state.handleKey(.{ .key = .arrow_down });
    try std.testing.expectEqualStrings("SimHei", state.pickerValue().?);
    try std.testing.expectEqual(Action.choose_picker_value, state.handleKey(.{ .key = .enter }).?);

    try std.testing.expect(state.insertPickerChar('x'));
    try std.testing.expectEqual(@as(usize, 0), state.pickerCount());
    try std.testing.expect(state.pickerValue() == null);

    for (0..4) |_| _ = state.handleKey(.{ .key = .backspace });
    try std.testing.expectEqualStrings("", state.pickerQuery());
    try std.testing.expectEqual(raw.len, state.pickerCount());
}

test "settings page shell picker ignores typing" {
    const choices = [_][]const u8{ "bash", "zsh" };
    var state = State{ .visible = true };
    state.openPicker(.shell, &choices, "bash", false, null);
    try std.testing.expect(state.insertPickerChar('z'));
    try std.testing.expectEqual(@as(usize, 2), state.pickerCount());
}

test "settings page hit test selects a picker row without AppWindow" {
    const choices = [_][]const u8{ "bash", "zsh" };
    var state = State{ .visible = true };
    state.openPicker(.shell, &choices, "bash", false, null);
    const layout = settings_page_layout.compute(.{
        .window_height = 700,
        .top_offset = 40,
        .content_x = 0,
        .content_width = 900,
        .cell_height = 20,
        .focus_index = 0,
        .row_count = choices.len,
        .category_count = categoryCount(),
    });

    const action = state.hitTest(layout, layout.content_x + 10, layout.row_top_px + layout.row_h + 1);

    try std.testing.expectEqual(Action.choose_picker_value, action.?);
    try std.testing.expectEqualStrings("zsh", state.pickerValue().?);
}

test "clicking a paired device asks first and removes on the second click of the same row" {
    var state = State{ .visible = true };
    state.selectCategory(.remote);
    state.setPairedCount(2);
    const layout = settings_page_layout.compute(.{
        .window_height = 1200,
        .top_offset = 40,
        .content_x = 0,
        .content_width = 900,
        .cell_height = 20,
        .focus_index = 0,
        .row_count = state.rowCount(),
        .category_count = categoryCount(),
    });
    const fixed: f32 = @floatFromInt(categoryRows(.remote).len);
    const x = layout.content_x + 10;
    const first_y = layout.row_top_px + layout.row_h * fixed + 1;
    const second_y = first_y + layout.row_h;

    try std.testing.expectEqual(@as(?Action, null), state.hitTest(layout, x, first_y));
    try std.testing.expectEqual(SETTINGS_PAIRED_ROW_BASE, state.focus);
    try std.testing.expectEqual(@as(?usize, 0), state.paired_confirm);
    // A click on the other device only takes the question back; the next two
    // clicks there ask about that one and remove it.
    try std.testing.expectEqual(@as(?Action, null), state.hitTest(layout, x, second_y));
    try std.testing.expectEqual(@as(?usize, null), state.paired_confirm);
    try std.testing.expectEqual(SETTINGS_PAIRED_ROW_BASE + 1, state.focus);
    try std.testing.expectEqual(@as(?Action, null), state.hitTest(layout, x, second_y));
    try std.testing.expectEqual(@as(?usize, 1), state.paired_confirm);
    try std.testing.expectEqual(Action.remove_paired_device, state.hitTest(layout, x, second_y).?);
    state.paired_confirm = null; // carrying out the removal closes the question

    // While the question is open, a click on a switch does not flip it: the
    // row may have moved under the pointer. The click after that does.
    try std.testing.expectEqual(@as(?Action, null), state.hitTest(layout, x, first_y));
    try std.testing.expectEqual(@as(?usize, 0), state.paired_confirm);
    try std.testing.expectEqual(@as(?Action, null), state.hitTest(layout, x, layout.row_top_px + 1));
    try std.testing.expectEqual(@as(?usize, null), state.paired_confirm);
    try std.testing.expectEqual(Action.toggle_remote_enabled, state.hitTest(layout, x, layout.row_top_px + 1).?);

    // The row that says nothing is paired takes the focus and nothing else.
    state.setPairedCount(0);
    try std.testing.expectEqual(@as(?Action, null), state.hitTest(layout, x, first_y));
    try std.testing.expectEqual(SETTINGS_PAIRED_NONE_ROW, state.focus);
    try std.testing.expectEqual(@as(?Action, null), state.hitTest(layout, x, second_y));
}

test "settings page reopen releases owned picker choices and resets picker" {
    var state = State{ .visible = true };
    const choices = try std.testing.allocator.alloc([]const u8, 2);
    choices[0] = try std.testing.allocator.dupe(u8, "Fira Code");
    choices[1] = try std.testing.allocator.dupe(u8, "JetBrains Mono");
    state.openPicker(.font_family, choices, "Fira Code", true, std.testing.allocator);

    state.open();

    try std.testing.expect(state.visible);
    try std.testing.expect(!state.pickerOpen());
    try std.testing.expectEqual(@as(usize, 0), state.pickerCount());
}

test "settings page deinit frees loaded cache after reload invalidation" {
    var state = State{};

    _ = state.cfg(std.testing.allocator);
    state.reloadConfig();
    state.deinit(std.testing.allocator);
}

test "settings page close frees loaded cache after reload invalidation" {
    var state = State{ .visible = true };

    _ = state.cfg(std.testing.allocator);
    state.reloadConfig();
    state.close(std.testing.allocator);
}

test "settings page null close leaves loaded cache for later deinit" {
    var state = State{ .visible = true };

    _ = state.cfg(std.testing.allocator);
    state.close(null);
    state.deinit(std.testing.allocator);
}
