//! The pairing UI's own state and wording, kept with the feature and out of
//! renderer/overlays.zig (AGENTS.md: new UI state lives in a feature-owned
//! module, never as another g_* in the integration layer).
//!
//! Holds the one pairing form of this window, the list of paired devices that
//! Settings shows, and every string either of them displays. The overlay
//! code draws rows from what this module hands it and does the three things
//! that need the app: finding out where this instance is reachable, copying
//! to the clipboard, and telling the remote host that the pairings changed.
//!
//! `threadlocal` matches the app model: each window runs on its own thread.
//! Spec: docs/protocols/device-control.md
const std = @import("std");
const i18n = @import("../i18n.zig");
const input_key = @import("../input/key.zig");
const protocol = @import("protocol.zig");
const pairing = @import("pairing.zig");
const pair_form = @import("pair_form.zig");

threadlocal var g_form: pair_form.State = .{};
threadlocal var g_preview: ?pairing.Preview = null;
threadlocal var g_hint_buf: [512]u8 = undefined;

threadlocal var g_devices: []pairing.Entry = &.{};
threadlocal var g_devices_loaded: bool = false;
threadlocal var g_devices_unreadable: bool = false;

/// The pairing file. Tests point this at one held in memory.
threadlocal var g_store: pairing.Store = pairing.file_store;

pub fn form() *pair_form.State {
    return &g_form;
}

/// Where this instance stands as a device to be controlled.
pub const Here = struct {
    /// Set when it cannot be paired with as it is.
    block: ?pair_form.Block = null,
    local: pairing.Local = .{ .server_url = "", .session_key = "", .device_name = "" },
    /// What `agent-control-remote` allows right now; null when it is off.
    mode: ?protocol.Access = null,
};

// ---- wording ---------------------------------------------------------------

const Text = struct {
    controller_title: []const u8,
    device_title: []const u8,
    row_peer_name: []const u8,
    row_access: []const u8,
    access_read: []const u8,
    access_write: []const u8,
    row_generate: []const u8,
    row_code: []const u8,
    row_copy: []const u8,
    row_notice: []const u8,
    notice_off: []const u8,
    notice_read: []const u8,
    row_cancel: []const u8,
    row_done: []const u8,
    row_close: []const u8,
    row_local_name: []const u8,
    row_add: []const u8,
    code_empty: []const u8,
    code_pasted_before: []const u8,
    code_pasted_after: []const u8,
    hint_read: []const u8,
    hint_write: []const u8,
    hint_done: []const u8,
    hint_paste: []const u8,
    preview_device: []const u8,
    preview_relay: []const u8,
    block_remote_off: []const u8,
    block_no_fixed_key: []const u8,
    note_name_invalid: []const u8,
    note_replace_controller: []const u8,
    note_replace_device: []const u8,
    note_code_missing: []const u8,
    note_code_invalid: []const u8,
    note_store_unreadable: []const u8,
    note_store_unwritable: []const u8,
    note_copied: []const u8,
    note_copy_failed: []const u8,
    toast_added: []const u8,
    toast_removed: []const u8,
    toast_remove_failed: []const u8,
    list_none_title: []const u8,
    list_none_detail: []const u8,
    list_unreadable_detail: []const u8,
    list_controller_read: []const u8,
    list_controller_write: []const u8,
    list_device: []const u8,
    list_remove: []const u8,
    list_confirm: []const u8,
    list_confirm_footer: []const u8,
};

const en = Text{
    .controller_title = "Pair Controlling Device",
    .device_title = "Add Remote Device",
    .row_peer_name = "Their device name",
    .row_access = "Access",
    .access_read = "read · view only   <-/->",
    .access_write = "write · can run any command   <-/->",
    .row_generate = "Generate Pairing Code",
    .row_code = "Pairing code",
    .row_copy = "Copy Pairing Code",
    .row_notice = "This computer",
    .notice_off = "agent-control-remote = off: it cannot connect yet",
    .notice_read = "agent-control-remote = read: it gets read only",
    .row_cancel = "Cancel",
    .row_done = "Done",
    .row_close = "Close",
    .row_local_name = "Name on this computer",
    .row_add = "Add Device",
    .code_empty = "(paste it here)",
    .code_pasted_before = "pasted · ",
    .code_pasted_after = " characters · Backspace clears",
    .hint_read = "Read: that device can only view this computer's terminals\nand their state. It cannot type or run anything.",
    .hint_write = "Write: that device can run any command on this computer\nand type into the servers it is logged in to.",
    .hint_done = "This code works like a password and is shown only once.\nPass it to the other device over a channel you trust.",
    .hint_paste = "Paste the pairing code from the device you want to control.\nIt is not displayed here. Backspace clears it.",
    .preview_device = "Device ",
    .preview_relay = " · relay ",
    .block_remote_off = "This WispTerm is not set up for a relay yet.\nSettings > Remote: enable remote access, set the URL, restart.",
    .block_no_fixed_key = "Pairing needs a fixed session key.\nSet one in Settings > Remote, then restart WispTerm.",
    .note_name_invalid = "Enter a name: up to 64 bytes, no control characters.",
    .note_replace_controller = "That name is already paired. Press Enter again to replace it.\nIts old pairing code stops working at once.",
    .note_replace_device = "That name is listed already. Enter again replaces it.",
    .note_code_missing = "Paste the pairing code first.",
    .note_code_invalid = "That is not a valid pairing code.",
    .note_store_unreadable = "The pairing file cannot be read; nothing was changed.",
    .note_store_unwritable = "The pairing file could not be saved.",
    .note_copied = "Copied. Choose Done once the other device has it.",
    .note_copy_failed = "Could not copy to the clipboard.",
    .toast_added = "Added. Control it with: wisptermctl --remote ",
    .toast_removed = "Pairing removed",
    .toast_remove_failed = "Could not remove the pairing",
    .list_none_title = "Paired devices",
    .list_none_detail = "None yet. Use Pair Controlling Device or Add Remote Device.",
    .list_unreadable_detail = "The pairing file cannot be read.",
    .list_controller_read = "Paired device · may view this computer (read)",
    .list_controller_write = "Paired device · may control this computer (write)",
    .list_device = "Paired device · this computer can control it · relay ",
    .list_remove = "Remove",
    .list_confirm = "Enter again",
    .list_confirm_footer = "Enter removes this pairing  ·  any other key cancels",
};

const zh_CN = Text{
    .controller_title = "配对控制设备",
    .device_title = "添加远程设备",
    .row_peer_name = "对方设备名称",
    .row_access = "权限",
    .access_read = "只读 · 只能查看   <-/->",
    .access_write = "可写 · 可运行任意命令   <-/->",
    .row_generate = "生成配对码",
    .row_code = "配对码",
    .row_copy = "复制配对码",
    .row_notice = "本机设置",
    .notice_off = "agent-control-remote = off，对方暂时连不上",
    .notice_read = "agent-control-remote = read，对方实际只读",
    .row_cancel = "取消",
    .row_done = "完成",
    .row_close = "关闭",
    .row_local_name = "在本机的名称",
    .row_add = "添加设备",
    .code_empty = "（在此粘贴）",
    .code_pasted_before = "已粘贴 · ",
    .code_pasted_after = " 个字符 · Backspace 清空",
    .hint_read = "只读：对方只能查看这台电脑的终端内容和状态\n不能输入，也不能运行任何命令",
    .hint_write = "可写：对方能在这台电脑上运行任意命令\n也能向这台电脑已登录的服务器输入命令",
    .hint_done = "配对码等同于密码，只显示这一次\n请通过你信任的渠道交给对方",
    .hint_paste = "粘贴要控制的那台设备生成的配对码\n配对码不会显示出来，按 Backspace 清空",
    .preview_device = "设备 ",
    .preview_relay = " · 中继 ",
    .block_remote_off = "这台 WispTerm 还没有接入中继\n在“设置 > 远程”启用远程访问并填写中继地址，然后重启",
    .block_no_fixed_key = "配对需要固定的会话密钥\n在“设置 > 远程”填写会话密钥，然后重启",
    .note_name_invalid = "请填写名称：最长 64 字节，不含控制字符",
    .note_replace_controller = "已有同名设备：再按一次 Enter 替换\n替换后旧配对码立即失效",
    .note_replace_device = "已有同名设备：再按一次 Enter 替换",
    .note_code_missing = "请先粘贴配对码",
    .note_code_invalid = "这不是有效的配对码",
    .note_store_unreadable = "配对文件无法读取，未做任何修改",
    .note_store_unwritable = "配对文件保存失败",
    .note_copied = "已复制。对方收到后选“完成”",
    .note_copy_failed = "复制到剪贴板失败",
    .toast_added = "已添加。用这条命令控制它：wisptermctl --remote ",
    .toast_removed = "已删除配对",
    .toast_remove_failed = "删除配对失败",
    .list_none_title = "已配对设备",
    .list_none_detail = "还没有。在命令面板运行“配对控制设备”或“添加远程设备”",
    .list_unreadable_detail = "配对文件无法读取",
    .list_controller_read = "已配对设备 · 可以查看这台电脑（只读）",
    .list_controller_write = "已配对设备 · 可以控制这台电脑（可写）",
    .list_device = "已配对设备 · 这台电脑可以控制它 · 中继 ",
    .list_remove = "删除",
    .list_confirm = "再按一次 Enter",
    .list_confirm_footer = "Enter 删除这个配对  ·  其他键取消",
};

fn tx() *const Text {
    return switch (i18n.lang()) {
        .en => &en,
        .zh_CN => &zh_CN,
    };
}

pub fn title() []const u8 {
    return switch (g_form.kind) {
        .controller => tx().controller_title,
        .device => tx().device_title,
    };
}

/// The first line of the form's instruction. Valid until the next call.
pub fn hint() []const u8 {
    return instructionLine(0);
}

/// Its second line, or nothing. The form keeps room for it, so that the rows
/// do not move when one instruction replaces another.
pub fn hintMore() []const u8 {
    return instructionLine(1);
}

fn instructionLine(index: usize) []const u8 {
    var lines = std.mem.splitScalar(u8, instruction(), '\n');
    var at: usize = 0;
    while (lines.next()) |line| : (at += 1) {
        if (at == index) return line;
    }
    return "";
}

/// The whole instruction: one line, or two with a line break between them.
fn instruction() []const u8 {
    const text = tx();
    const st = &g_form;
    switch (st.note) {
        .none => {},
        .name_invalid => return text.note_name_invalid,
        .confirm_replace => return if (st.kind == .controller) text.note_replace_controller else text.note_replace_device,
        .code_missing => return text.note_code_missing,
        .code_invalid => return text.note_code_invalid,
        .store_unreadable => return text.note_store_unreadable,
        .store_unwritable => return text.note_store_unwritable,
        .copied => return text.note_copied,
        .copy_failed => return text.note_copy_failed,
    }
    switch (st.kind) {
        .controller => return switch (st.stage) {
            .edit => if (st.access == .write) text.hint_write else text.hint_read,
            .done => text.hint_done,
            .blocked => switch (st.block) {
                .remote_off => text.block_remote_off,
                .no_fixed_key => text.block_no_fixed_key,
            },
        },
        .device => {
            if (st.code_len == 0) return text.hint_paste;
            const shown = if (g_preview) |*p| p else return text.note_code_invalid;
            return std.mem.print(&g_hint_buf, "{s}{s}{s}{s}", .{
                text.preview_device, shown.deviceName(), text.preview_relay, shown.relayHost(),
            }) catch text.hint_paste;
        },
    }
}

pub fn rowLabel(row: pair_form.Row) []const u8 {
    const text = tx();
    return switch (row) {
        .name => if (g_form.kind == .controller) text.row_peer_name else text.row_local_name,
        .access => text.row_access,
        .code => text.row_code,
        .submit => if (g_form.kind == .controller) text.row_generate else text.row_add,
        .copy => text.row_copy,
        .notice => text.row_notice,
        .cancel => text.row_cancel,
        .close => if (g_form.stage == .blocked) text.row_close else text.row_done,
    };
}

/// The right-hand text of a row; `buf` backs the ones that are composed.
pub fn rowValue(row: pair_form.Row, buf: []u8) []const u8 {
    const text = tx();
    const st = &g_form;
    return switch (row) {
        .name => st.name(),
        .access => if (st.access == .write) text.access_write else text.access_read,
        .code => blk: {
            // The controller shows the string it made; a pasted one is only
            // counted, there is nothing in it to read.
            if (st.stage == .done) break :blk st.code();
            if (st.code_len == 0) break :blk text.code_empty;
            break :blk std.mem.print(buf, "{s}{d}{s}", .{ text.code_pasted_before, st.code_len, text.code_pasted_after }) catch "";
        },
        .notice => switch (st.limit) {
            .none => "",
            .off => text.notice_off,
            .read_only => text.notice_read,
        },
        .submit, .copy, .cancel, .close => "",
    };
}

// ---- the form --------------------------------------------------------------

pub fn openController(here: Here) void {
    g_preview = null;
    g_form.openController(here.block orelse if (here.local.reachable()) null else .remote_off);
}

pub fn openDevice() void {
    g_preview = null;
    g_form.openDevice();
}

pub fn close() void {
    g_preview = null;
    g_form.hide();
}

/// Read the pasted pairing string again: what it says goes into the
/// instruction line, and its device name into the name field.
fn refreshPreview(allocator: std.mem.Allocator) void {
    g_preview = null;
    const st = &g_form;
    if (st.kind != .device or st.stage != .edit or st.code_len == 0) return;
    g_preview = pairing.preview(allocator, st.code()) catch return;
    st.suggestName(g_preview.?.deviceName());
}

pub fn handleKey(allocator: std.mem.Allocator, ev: input_key.KeyEvent) pair_form.Action {
    const action = g_form.handleKey(ev);
    refreshPreview(allocator);
    return action;
}

pub fn insertChar(allocator: std.mem.Allocator, codepoint: u21) void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(codepoint, &buf) catch return;
    if (g_form.insert(buf[0..n])) refreshPreview(allocator);
}

pub fn paste(allocator: std.mem.Allocator, text: []const u8) void {
    if (g_form.paste(text)) refreshPreview(allocator);
}

/// The clipboard took the pairing string, or did not.
pub fn copied(ok: bool) void {
    g_form.note = if (ok) .copied else .copy_failed;
}

/// A line for a toast.
pub const Toast = struct {
    buf: [200]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Toast) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Outcome = union(enum) {
    /// Nothing was saved; the form says why, or asks for confirmation.
    none,
    /// A controller was paired: the remote host must look at its sessions
    /// again, because a device paired again under a name loses its old key.
    paired,
    /// A device was added and the form closed.
    added: Toast,
};

/// Do what the form's submit row stands for.
pub fn submit(allocator: std.mem.Allocator, here: Here) Outcome {
    return switch (g_form.kind) {
        .controller => submitController(allocator, here),
        .device => submitDevice(allocator),
    };
}

fn noteFor(err: pairing.Error) pair_form.Note {
    return switch (err) {
        error.InvalidName => .name_invalid,
        error.NotPairingString, error.InvalidPairing => .code_invalid,
        error.StoreUnreadable => .store_unreadable,
        error.OutOfMemory, error.StoreUnwritable, error.NotReachable => .store_unwritable,
    };
}

fn submitController(allocator: std.mem.Allocator, here: Here) Outcome {
    const st = &g_form;
    if (st.stage != .edit) return .none;
    const name = pairing.cleanName(st.name()) catch {
        st.fail(.name_invalid);
        return .none;
    };
    if (!st.replace_armed) {
        const taken = pairing.controllerExists(allocator, g_store, name) catch |err| {
            st.fail(noteFor(err));
            return .none;
        };
        if (taken) {
            st.armReplace();
            return .none;
        }
    }
    const access = st.access;
    const text = pairing.pairController(allocator, g_store, here.local, name, access) catch |err| {
        st.fail(noteFor(err));
        return .none;
    };
    defer {
        std.crypto.secureZero(u8, text);
        allocator.free(text);
    }
    invalidateDevices(allocator);

    const limit: pair_form.Limit = if (here.mode) |mode|
        (if (mode == .read and access == .write) .read_only else .none)
    else
        .off;
    if (!st.showPairing(text, limit)) {
        // Too long to show is too long for the other side to accept: a
        // pairing nobody can use is not left behind.
        _ = pairing.unpair(allocator, g_store, .controller, name) catch false;
        st.fail(.store_unwritable);
    }
    return .paired;
}

fn submitDevice(allocator: std.mem.Allocator) Outcome {
    const st = &g_form;
    if (st.code_len == 0) {
        st.fail(.code_missing);
        return .none;
    }
    const shown = pairing.preview(allocator, st.code()) catch |err| {
        st.fail(noteFor(err));
        return .none;
    };
    // An empty field takes the name the device gave itself.
    const typed = std.mem.trim(u8, st.name(), " \t\r\n");
    const name = if (typed.len == 0) shown.deviceName() else pairing.cleanName(typed) catch {
        st.fail(.name_invalid);
        return .none;
    };
    if (!st.replace_armed) {
        const taken = pairing.deviceExists(allocator, g_store, name) catch |err| {
            st.fail(noteFor(err));
            return .none;
        };
        if (taken) {
            st.armReplace();
            return .none;
        }
    }
    pairing.addDevice(allocator, g_store, st.code(), name) catch |err| {
        st.fail(noteFor(err));
        return .none;
    };
    invalidateDevices(allocator);

    var toast: Toast = .{};
    const line = std.mem.print(&toast.buf, "{s}{s}", .{ tx().toast_added, name }) catch tx().toast_added;
    toast.len = line.len;
    close();
    return .{ .added = toast };
}

// ---- the list in Settings --------------------------------------------------

/// Every pairing, controllers first. Read from the file once, then kept
/// until `invalidateDevices`.
pub fn devices(allocator: std.mem.Allocator) []const pairing.Entry {
    if (!g_devices_loaded) {
        g_devices_loaded = true;
        g_devices_unreadable = false;
        g_devices = pairing.list(allocator, g_store) catch |err| blk: {
            g_devices_unreadable = err == error.StoreUnreadable;
            break :blk &.{};
        };
    }
    return g_devices;
}

/// The list is empty because the pairing file could not be read.
pub fn devicesUnreadable() bool {
    return g_devices_unreadable;
}

/// Forget the list; the next `devices` reads the file again. Called when
/// Settings opens and after every change made here.
pub fn invalidateDevices(allocator: std.mem.Allocator) void {
    if (g_devices.len != 0) allocator.free(g_devices);
    g_devices = &.{};
    g_devices_loaded = false;
    g_devices_unreadable = false;
}

pub const Removed = enum {
    /// A controller is gone: the remote host must end its session now.
    controller,
    device,
    /// It was not in the file any more; the list is fresh again.
    gone,
    failed,
};

/// Remove the pairing at `index` of `devices`.
pub fn removeDevice(allocator: std.mem.Allocator, index: usize) Removed {
    const list = devices(allocator);
    if (index >= list.len) return .gone;
    const entry = list[index];
    const removed = pairing.unpair(allocator, g_store, entry.side, entry.name()) catch return .failed;
    invalidateDevices(allocator);
    if (!removed) return .gone;
    return switch (entry.side) {
        .controller => .controller,
        .device => .device,
    };
}

/// What Settings says under a device's name.
pub fn deviceDetail(entry: *const pairing.Entry, buf: []u8) []const u8 {
    const text = tx();
    return switch (entry.side) {
        .controller => if (entry.access == .write) text.list_controller_write else text.list_controller_read,
        .device => std.mem.print(buf, "{s}{s}", .{ text.list_device, entry.relayHost() }) catch text.list_device,
    };
}

pub fn listNoneTitle() []const u8 {
    return tx().list_none_title;
}

pub fn listNoneDetail() []const u8 {
    return if (g_devices_unreadable) tx().list_unreadable_detail else tx().list_none_detail;
}

pub fn listRemoveLabel(armed: bool) []const u8 {
    return if (armed) tx().list_confirm else tx().list_remove;
}

pub fn listConfirmFooter() []const u8 {
    return tx().list_confirm_footer;
}

pub fn removedToast(removed: Removed) []const u8 {
    return if (removed == .failed) tx().toast_remove_failed else tx().toast_removed;
}

// ---- tests ----
const t = std.testing;
const peers_mod = @import("peers.zig");

const Fixture = struct {
    memory: pairing.MemoryStore = .{},

    fn start(self: *Fixture) void {
        i18n.setLang(.en);
        g_store = self.memory.store();
        close();
    }

    fn deinit(self: *Fixture) void {
        close();
        invalidateDevices(t.allocator);
        g_store = pairing.file_store;
        self.memory.deinit();
        i18n.setLang(.en);
    }
};

const ws_a: Here = .{
    .local = .{ .server_url = "https://relay.example.com/base", .session_key = "Workstation", .device_name = "ws-a" },
    .mode = .write,
};

fn key(k: input_key.Key) input_key.KeyEvent {
    return .{ .key = k };
}

fn typeText(text: []const u8) void {
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| insertChar(t.allocator, cp);
}

/// Drive the controller form to a pairing string and return a copy of it.
fn pairAs(name: []const u8, access: protocol.Access, here: Here) ![]u8 {
    openController(here);
    typeText(name);
    if (access == .write) g_form.access = .write;
    try t.expect(submit(t.allocator, here) == .paired);
    try t.expectEqual(pair_form.Stage.done, g_form.stage);
    return t.allocator.dupe(u8, g_form.code());
}

test "pairing a controller through the form saves it and shows a string the other side accepts" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();

    openController(ws_a);
    try t.expectEqualStrings("Pair Controlling Device", title());
    try t.expectEqualStrings(en.hint_read, instruction());
    typeText("laptop-b");
    _ = handleKey(t.allocator, key(.tab));
    _ = handleKey(t.allocator, key(.arrow_right));
    // Granting write says in so many words what that hands over.
    try t.expectEqualStrings(en.hint_write, instruction());
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings(en.access_write, rowValue(.access, &buf));
    _ = handleKey(t.allocator, key(.tab));
    try t.expectEqual(pair_form.Action.submit, handleKey(t.allocator, key(.enter)));

    try t.expect(submit(t.allocator, ws_a) == .paired);
    try t.expectEqual(pair_form.Stage.done, g_form.stage);
    try t.expectEqualStrings(en.hint_done, instruction());
    try t.expectEqualStrings("Done", rowLabel(.close));
    try t.expectEqualSlices(pair_form.Row, &.{ .code, .copy, .close }, g_form.rows());
    try t.expectEqualStrings(g_form.code(), rowValue(.code, &buf));

    var parsed = try peers_mod.parsePairing(t.allocator, g_form.code());
    defer parsed.deinit();
    try t.expectEqualStrings("https://relay.example.com/base", parsed.value.server_url);
    try t.expectEqualStrings("Workstation", parsed.value.session_key);
    try t.expectEqualStrings("ws-a", parsed.value.device_name);

    var peers = try fx.memory.read();
    defer peers.deinit();
    try t.expectEqual(@as(usize, 1), peers.accept.items.len);
    try t.expectEqualStrings("laptop-b", peers.accept.items[0].name);
    try t.expectEqual(protocol.Access.write, peers.accept.items[0].access);
    try t.expectEqualSlices(u8, &parsed.value.key, &peers.accept.items[0].key);

    copied(true);
    try t.expectEqualStrings(en.note_copied, instruction());
    copied(false);
    try t.expectEqualStrings(en.note_copy_failed, instruction());

    // Submitting again from the result does not pair a second time.
    try t.expect(submit(t.allocator, ws_a) == .none);
    try t.expectEqual(@as(usize, 1), fx.memory.saves);
}

test "the controller form says when this instance's own setting stands in the way" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();
    var buf: [128]u8 = undefined;

    var off = ws_a;
    off.mode = null;
    t.allocator.free(try pairAs("one", .read, off));
    try t.expectEqual(pair_form.Limit.off, g_form.limit);
    try t.expectEqualStrings(en.notice_off, rowValue(.notice, &buf));
    try t.expectEqualSlices(pair_form.Row, &.{ .code, .copy, .notice, .close }, g_form.rows());

    var read_only = ws_a;
    read_only.mode = .read;
    t.allocator.free(try pairAs("two", .write, read_only));
    try t.expectEqual(pair_form.Limit.read_only, g_form.limit);
    try t.expectEqualStrings(en.notice_read, rowValue(.notice, &buf));

    t.allocator.free(try pairAs("three", .read, read_only));
    try t.expectEqual(pair_form.Limit.none, g_form.limit);
    t.allocator.free(try pairAs("four", .write, ws_a));
    try t.expectEqual(pair_form.Limit.none, g_form.limit);
}

test "a controller form that cannot work says what to set, and saves nothing" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();

    openController(.{ .block = .no_fixed_key, .local = ws_a.local });
    try t.expectEqual(pair_form.Stage.blocked, g_form.stage);
    try t.expectEqualStrings(en.block_no_fixed_key, instruction());
    try t.expectEqualStrings("Close", rowLabel(.close));
    try t.expect(submit(t.allocator, ws_a) == .none);

    // No relay address at all is blocked even if the caller did not say so.
    openController(.{});
    try t.expectEqual(pair_form.Stage.blocked, g_form.stage);
    try t.expectEqualStrings(en.block_remote_off, instruction());
    try t.expectEqual(@as(usize, 0), fx.memory.saves);
}

test "a bad name, a taken name and a broken file are each said in the form" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();

    openController(ws_a);
    try t.expect(submit(t.allocator, ws_a) == .none);
    try t.expectEqualStrings(en.note_name_invalid, instruction());
    typeText("laptop");
    try t.expectEqualStrings(en.hint_read, instruction());
    try t.expect(submit(t.allocator, ws_a) == .paired);
    const first = try t.allocator.dupe(u8, g_form.code());
    defer t.allocator.free(first);

    // The same name again, in another case: asks first, replaces on the second go.
    openController(ws_a);
    typeText("LAPTOP");
    try t.expect(submit(t.allocator, ws_a) == .none);
    try t.expectEqualStrings(en.note_replace_controller, instruction());
    try t.expectEqual(@as(usize, 1), fx.memory.saves);
    try t.expect(submit(t.allocator, ws_a) == .paired);
    try t.expectEqual(@as(usize, 2), fx.memory.saves);
    try t.expect(!std.mem.eql(u8, first, g_form.code()));
    {
        var peers = try fx.memory.read();
        defer peers.deinit();
        try t.expectEqual(@as(usize, 1), peers.accept.items.len);
        try t.expectEqualStrings("LAPTOP", peers.accept.items[0].name);
    }

    fx.memory.unwritable = true;
    openController(ws_a);
    typeText("tablet");
    try t.expect(submit(t.allocator, ws_a) == .none);
    try t.expectEqualStrings(en.note_store_unwritable, instruction());
    try t.expectEqual(pair_form.Stage.edit, g_form.stage);
    fx.memory.unwritable = false;

    fx.memory.unreadable = true;
    try t.expect(submit(t.allocator, ws_a) == .none);
    try t.expectEqualStrings(en.note_store_unreadable, instruction());
    try t.expectEqual(@as(usize, 2), fx.memory.saves);
}

test "a pairing string too long for the other side is not left paired" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();

    const prefix = "https://relay.example.com/";
    var long_url: [prefix.len + 3600]u8 = @splat('p');
    @memcpy(long_url[0..prefix.len], prefix);
    const far: Here = .{ .local = .{ .server_url = &long_url, .session_key = "Workstation", .device_name = "ws-a" }, .mode = .write };
    openController(far);
    typeText("laptop");
    _ = submit(t.allocator, far);
    try t.expectEqual(pair_form.Stage.edit, g_form.stage);
    try t.expectEqualStrings(en.note_store_unwritable, instruction());
    var peers = try fx.memory.read();
    defer peers.deinit();
    try t.expectEqual(@as(usize, 0), peers.accept.items.len);
}

test "adding a device: the pasted string is previewed, named after the device, and saved" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();
    const code = try pairAs("laptop-b", .write, ws_a);
    defer t.allocator.free(code);
    var buf: [128]u8 = undefined;

    openDevice();
    try t.expectEqualStrings("Add Remote Device", title());
    try t.expectEqualStrings(en.hint_paste, instruction());
    try t.expectEqualStrings(en.code_empty, rowValue(.code, &buf));
    try t.expect(submit(t.allocator, .{}) == .none);
    try t.expectEqualStrings(en.note_code_missing, instruction());

    paste(t.allocator, code);
    try t.expectEqualStrings("Device ws-a · relay relay.example.com", hint());
    try t.expectEqualStrings("ws-a", g_form.name());
    // The pasted string is counted, never echoed.
    const shown = rowValue(.code, &buf);
    try t.expect(std.mem.indexOf(u8, shown, "wispctl1") == null);
    try t.expect(std.mem.startsWith(u8, shown, "pasted · "));

    const outcome = submit(t.allocator, .{});
    try t.expectEqualStrings("Added. Control it with: wisptermctl --remote ws-a", outcome.added.text());
    try t.expect(!g_form.visible);
    try t.expectEqual(@as(usize, 0), g_form.code_len);

    var peers = try fx.memory.read();
    defer peers.deinit();
    try t.expectEqual(@as(usize, 1), peers.targets.items.len);
    try t.expectEqualStrings("ws-a", peers.targets.items[0].name);
    try t.expectEqualStrings("https://relay.example.com/base", peers.targets.items[0].server_url);
    try t.expectEqualSlices(u8, &peers.accept.items[0].key, &peers.targets.items[0].key);
}

test "adding a device under a name of one's own, an emptied name, and a taken one" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();
    const code = try pairAs("laptop-b", .read, ws_a);
    defer t.allocator.free(code);

    openDevice();
    paste(t.allocator, code);
    _ = handleKey(t.allocator, key(.tab));
    for (0..4) |_| _ = handleKey(t.allocator, key(.backspace));
    try t.expectEqualStrings("", g_form.name());
    typeText("工作站");
    try t.expectEqualStrings("Added. Control it with: wisptermctl --remote 工作站", submit(t.allocator, .{}).added.text());

    // An emptied name falls back to the device's own.
    openDevice();
    paste(t.allocator, code);
    _ = handleKey(t.allocator, key(.tab));
    for (0..4) |_| _ = handleKey(t.allocator, key(.backspace));
    try t.expectEqualStrings("Added. Control it with: wisptermctl --remote ws-a", submit(t.allocator, .{}).added.text());

    // Taken: asks first.
    openDevice();
    paste(t.allocator, code);
    try t.expect(submit(t.allocator, .{}) == .none);
    try t.expectEqualStrings(en.note_replace_device, instruction());
    try t.expect(g_form.visible);
    try t.expect(submit(t.allocator, .{}) == .added);

    var peers = try fx.memory.read();
    defer peers.deinit();
    try t.expectEqual(@as(usize, 2), peers.targets.items.len);
}

test "what is pasted but is not a pairing string is refused in words" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();

    openDevice();
    paste(t.allocator, "hello");
    try t.expectEqualStrings(en.note_code_invalid, instruction());
    try t.expectEqualStrings("", g_form.name());
    try t.expect(submit(t.allocator, .{}) == .none);
    try t.expectEqualStrings(en.note_code_invalid, instruction());

    paste(t.allocator, "wispctl1.not-base64-json");
    try t.expect(submit(t.allocator, .{}) == .none);
    try t.expectEqualStrings(en.note_code_invalid, instruction());
    try t.expectEqual(@as(usize, 0), fx.memory.saves);

    // Clearing the field brings the guidance back.
    _ = handleKey(t.allocator, key(.backspace));
    try t.expectEqualStrings(en.hint_paste, instruction());
}

test "Settings lists both sides, removes by position, and says which side went" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();
    var buf: [200]u8 = undefined;

    try t.expectEqual(@as(usize, 0), devices(t.allocator).len);
    try t.expect(!devicesUnreadable());
    try t.expectEqualStrings(en.list_none_detail, listNoneDetail());

    const code = try pairAs("laptop-b", .write, ws_a);
    defer t.allocator.free(code);
    t.allocator.free(try pairAs("tablet", .read, ws_a));
    openDevice();
    paste(t.allocator, code);
    try t.expect(submit(t.allocator, .{}) == .added);

    // The forms refreshed the list themselves.
    const list = devices(t.allocator);
    try t.expectEqual(@as(usize, 3), list.len);
    try t.expectEqualStrings("laptop-b", list[0].name());
    try t.expectEqualStrings(en.list_controller_write, deviceDetail(&list[0], &buf));
    try t.expectEqualStrings(en.list_controller_read, deviceDetail(&list[1], &buf));
    try t.expectEqualStrings("ws-a", list[2].name());
    try t.expectEqualStrings("Paired device · this computer can control it · relay relay.example.com", deviceDetail(&list[2], &buf));
    try t.expectEqualStrings("Remove", listRemoveLabel(false));
    try t.expectEqualStrings("Enter again", listRemoveLabel(true));

    try t.expectEqual(Removed.controller, removeDevice(t.allocator, 0));
    try t.expectEqual(@as(usize, 2), devices(t.allocator).len);
    try t.expectEqualStrings("tablet", devices(t.allocator)[0].name());
    try t.expectEqual(Removed.device, removeDevice(t.allocator, 1));
    try t.expectEqual(Removed.gone, removeDevice(t.allocator, 5));
    try t.expectEqualStrings(en.toast_removed, removedToast(.device));

    fx.memory.unwritable = true;
    try t.expectEqual(Removed.failed, removeDevice(t.allocator, 0));
    try t.expectEqualStrings(en.toast_remove_failed, removedToast(.failed));
    fx.memory.unwritable = false;
    try t.expectEqual(@as(usize, 1), devices(t.allocator).len);

    // Removed behind the list's back: nothing to do, and the list catches up.
    _ = try pairing.unpair(t.allocator, g_store, .controller, "tablet");
    try t.expectEqual(Removed.gone, removeDevice(t.allocator, 0));
    try t.expectEqual(@as(usize, 0), devices(t.allocator).len);
}

test "a pairing file that cannot be read shows as such, not as no devices" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();
    fx.memory.unreadable = true;

    try t.expectEqual(@as(usize, 0), devices(t.allocator).len);
    try t.expect(devicesUnreadable());
    try t.expectEqualStrings(en.list_unreadable_detail, listNoneDetail());

    fx.memory.unreadable = false;
    invalidateDevices(t.allocator);
    try t.expectEqual(@as(usize, 0), devices(t.allocator).len);
    try t.expect(!devicesUnreadable());
}

test "the wording follows the interface language" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();
    i18n.setLang(.zh_CN);

    openController(ws_a);
    try t.expectEqualStrings("配对控制设备", title());
    try t.expectEqualStrings("对方设备名称", rowLabel(.name));
    g_form.access = .write;
    try t.expectEqualStrings(zh_CN.hint_write, instruction());
    openDevice();
    try t.expectEqualStrings("添加远程设备", title());
    try t.expectEqualStrings("在本机的名称", rowLabel(.name));
    try t.expectEqualStrings("添加设备", rowLabel(.submit));
}

/// Columns a text takes in the form: CJK and full-width forms count as two.
fn testColumns(text: []const u8) usize {
    var columns: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| columns += if (cp >= 0x2E80) 2 else 1;
    return columns;
}

test "an instruction is one or two lines, and each line fits the form at its widest" {
    // The form is at most 760 px wide; at the default text size that is about
    // 70 columns. The write warning must never be cut short there.
    const widest = 64;
    inline for (.{ en, zh_CN }) |table| {
        inline for (@typeInfo(Text).@"struct".field_names) |field_name| {
            const is_instruction = comptime std.mem.startsWith(u8, field_name, "hint_") or
                std.mem.startsWith(u8, field_name, "block_") or
                std.mem.startsWith(u8, field_name, "note_");
            if (is_instruction) {
                var lines = std.mem.splitScalar(u8, @field(table, field_name), '\n');
                var count: usize = 0;
                while (lines.next()) |line| : (count += 1) {
                    try t.expect(line.len > 0);
                    try t.expect(testColumns(line) <= widest);
                }
                try t.expect(count <= 2);
            }
        }
    }
}

test "the instruction is handed out line by line" {
    var fx: Fixture = .{};
    fx.start();
    defer fx.deinit();

    openController(ws_a);
    g_form.access = .write;
    try t.expectEqualStrings("Write: that device can run any command on this computer", hint());
    try t.expectEqualStrings("and type into the servers it is logged in to.", hintMore());

    g_form.fail(.name_invalid);
    try t.expectEqualStrings(en.note_name_invalid, hint());
    try t.expectEqualStrings("", hintMore());
}
