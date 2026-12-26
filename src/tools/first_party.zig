const app_io = @import("../runtime.zig");
const std = @import("std");
const platform_atomic_file = @import("../platform/atomic_file.zig");
const platform_dirs = @import("../platform/dirs.zig");
const platform_process = @import("../platform/process.zig");
const platform_pty_command = @import("../platform/pty_command.zig");

const MAX_STATE_BYTES: usize = 64 * 1024;
const STATE_BASENAME = "agent_tools.json";

pub const Category = enum {
    terminal,
    file,
    web,
    docs,
    memory,
    integration,
    session,
    agent,
};

pub const Definition = struct {
    name: []const u8,
    label: []const u8,
    description: []const u8,
    category: Category,
    disableable: bool = true,
};

const static_definitions = [_]Definition{
    .{ .name = "terminal_list", .label = "terminal_list", .description = "List this Agent's terminal surfaces; all-scope is metadata-only.", .category = .terminal },
    .{ .name = "terminal_context", .label = "terminal_context", .description = "Report the current selected terminal write context.", .category = .terminal },
    .{ .name = "terminal_snapshot", .label = "terminal_snapshot", .description = "Read a bounded text snapshot from an Agent-owned terminal.", .category = .terminal },
    .{ .name = "ui_screenshot", .label = "ui_screenshot", .description = "Capture the active WispTerm tab or focused active-tab panel as a local PNG file.", .category = .terminal },
    .{ .name = "terminal_select", .label = "terminal_select", .description = "Select an Agent-owned terminal for subsequent write tools.", .category = .terminal },
    .{ .name = "terminal_focus", .label = "terminal_focus", .description = "Focus a terminal surface in the visible WispTerm UI.", .category = .terminal },
    .{ .name = "terminal_reconnect", .label = "terminal_reconnect", .description = "Reconnect an exited Agent-owned SSH terminal in place.", .category = .terminal },
    .{ .name = "ssh_session_exec", .label = "ssh_session_exec", .description = "Run a shell command in an already-open SSH terminal surface.", .category = .terminal },
    .{ .name = "usage_check", .label = "usage_check", .description = "Run the usage the agent is about to give you in a new login shell and check the version (needs ai-agent-usage-check = true).", .category = .terminal },
    .{ .name = "terminal_repl_exec", .label = "terminal_repl_exec", .description = "Send text to an already-open interactive REPL or agent app.", .category = .terminal },
    .{ .name = "terminal_answer_prompt", .label = "terminal_answer_prompt", .description = "Answer an approval prompt in an agent terminal surface.", .category = .terminal },
    .{ .name = "ask_user", .label = "ask_user", .description = "Ask the user a blocking multiple-choice question.", .category = .agent },
    .{ .name = "continue_later", .label = "continue_later", .description = "Schedule this Agent session to continue a long-running task later.", .category = .agent },
    .{ .name = "read_file", .label = "read_file", .description = "Read a local or remote text file.", .category = .file },
    .{ .name = "copy_file", .label = "copy_file", .description = "Copy a file between local, WSL, and SSH contexts.", .category = .file },
    .{ .name = "transfer_between_contexts", .label = "transfer_between_contexts", .description = "Transfer a file or directory between local disk and SSH.", .category = .file },
    .{ .name = "write_file", .label = "write_file", .description = "Create or overwrite a local or remote text file.", .category = .file },
    .{ .name = "edit_file", .label = "edit_file", .description = "Replace exact text in a local or remote text file.", .category = .file },
    .{ .name = "ssh_profile_save", .label = "ssh_profile_save", .description = "Create or update a saved WispTerm SSH profile.", .category = .session },
    .{ .name = "ssh_profile_connect", .label = "ssh_profile_connect", .description = "Open a new tab from a saved WispTerm SSH profile.", .category = .session },
    .{ .name = "tab_new", .label = "tab_new", .description = "Open a new WispTerm terminal tab.", .category = .session },
    .{ .name = "tab_close", .label = "tab_close", .description = "Close a selected terminal tab.", .category = .session },
    .{ .name = "skill_info", .label = "skill_info", .description = "Load a WispTerm skill by stable name.", .category = .agent },
    .{ .name = "wispterm_docs", .label = "wispterm_docs", .description = "Read WispTerm's own documentation.", .category = .docs },
    .{ .name = "mcp_config", .label = "mcp_config", .description = "List and configure MCP servers.", .category = .agent },
    .{ .name = "mcp_activate", .label = "mcp_activate", .description = "Activate a configured MCP server's tools for the conversation.", .category = .agent },
    .{ .name = "wispterm_config", .label = "wispterm_config", .description = "List and configure WispTerm settings.", .category = .agent },
    .{ .name = "websearch", .label = "websearch", .description = "Search the web for current information via Jina.", .category = .web },
    .{ .name = "webread", .label = "webread", .description = "Extract key passages from a web page or local document using Jina Reader and a research subagent.", .category = .web },
    .{ .name = "pubmed", .label = "pubmed", .description = "Search PubMed biomedical literature.", .category = .web },
    .{ .name = "subagent", .label = "subagent", .description = "Delegate a self-contained research task to a background subagent.", .category = .agent },
    .{ .name = "send_attachment", .label = "send_attachment", .description = "Send a local file back to the active chat conversation (WeChat or Feishu).", .category = .integration },
    .{ .name = "get_system_time", .label = "get_system_time", .description = "Read the current local system time on demand.", .category = .agent },
    .{ .name = "password_input", .label = "password_input", .description = "Type a stored password into a terminal password prompt after user approval; the agent never sees it.", .category = .agent },
    .{ .name = "memory_save", .label = "memory_save", .description = "Save a durable long-term memory.", .category = .memory },
    .{ .name = "memory_recall", .label = "memory_recall", .description = "Read a durable long-term memory.", .category = .memory },
    .{ .name = "memory_delete", .label = "memory_delete", .description = "Delete a durable long-term memory.", .category = .memory },
    .{ .name = "memory_search", .label = "memory_search", .description = "Search digested history of past AI agent sessions across local and remote hosts.", .category = .memory },
};

const DefinitionLookup = union(enum) {
    catalog,
    definitions: []const Definition,

    fn disableable(self: DefinitionLookup, name: []const u8) ?bool {
        return switch (self) {
            .catalog => catalogDisableable(name),
            .definitions => |definitions| definitionDisableable(definitions, name),
        };
    }
};

pub const DisabledTools = struct {
    names: [][]u8,

    pub fn empty() DisabledTools {
        return .{ .names = &.{} };
    }

    pub fn deinit(self: *DisabledTools, allocator: std.mem.Allocator) void {
        for (self.names) |name| allocator.free(name);
        if (self.names.len > 0) allocator.free(self.names);
        self.* = empty();
    }

    pub fn contains(self: DisabledTools, name: []const u8) bool {
        return isDisabledName(self.names, name);
    }
};

pub fn activeDefinitions(allocator: std.mem.Allocator) ![]Definition {
    var list: std.ArrayListUnmanaged(Definition) = .empty;
    errdefer list.deinit(allocator);

    const local_name = platform_process.localCommandToolName();
    try list.append(allocator, .{
        .name = local_name,
        .label = local_name,
        .description = platform_process.localCommandToolDescription(),
        .category = .terminal,
    });

    for (static_definitions) |definition| try list.append(allocator, definition);

    if (platform_pty_command.wslSessionToolsEnabled()) {
        const wsl_name = platform_pty_command.wslSessionToolName();
        try list.append(allocator, .{
            .name = wsl_name,
            .label = wsl_name,
            .description = platform_pty_command.wslSessionToolDescription(),
            .category = .terminal,
        });
    }

    return list.toOwnedSlice(allocator);
}

pub fn freeDefinitions(allocator: std.mem.Allocator, defs: []Definition) void {
    allocator.free(defs);
}

pub fn isKnown(name: []const u8) bool {
    return catalogDisableable(name) != null;
}

/// Sidebar Copilot is scoped to the tab and split surfaces it was opened on.
/// These tools change the tab set; regular Agent/Copilot-tab sessions keep the
/// full catalog. Host-local exec is restricted separately only for remote tabs.
pub fn isSidebarRestricted(name: []const u8) bool {
    return std.mem.eql(u8, name, "ssh_profile_connect") or
        std.mem.eql(u8, name, "tab_new") or
        std.mem.eql(u8, name, "tab_close");
}

pub fn isHostLocalCommand(name: []const u8) bool {
    return std.mem.eql(u8, name, platform_process.localCommandToolName());
}

fn catalogDisableable(name: []const u8) ?bool {
    if (std.mem.eql(u8, name, platform_process.localCommandToolName())) return true;
    if (platform_pty_command.wslSessionToolsEnabled() and std.mem.eql(u8, name, platform_pty_command.wslSessionToolName())) return true;
    return definitionDisableable(&static_definitions, name);
}

test "first_party_tools: sidebar restrictions keep terminal work in the bound tab" {
    try std.testing.expect(isHostLocalCommand(platform_process.localCommandToolName()));
    try std.testing.expect(!isSidebarRestricted(platform_process.localCommandToolName()));
    try std.testing.expect(isSidebarRestricted("ssh_profile_connect"));
    try std.testing.expect(isSidebarRestricted("tab_new"));
    try std.testing.expect(isSidebarRestricted("tab_close"));
    try std.testing.expect(!isSidebarRestricted("terminal_select"));
    try std.testing.expect(!isSidebarRestricted("ssh_session_exec"));
}

fn definitionDisableable(definitions: []const Definition, name: []const u8) ?bool {
    for (definitions) |definition| {
        if (std.mem.eql(u8, definition.name, name)) return definition.disableable;
    }
    return null;
}

fn catalogContains(defs: []const Definition, name: []const u8) bool {
    for (defs) |definition| {
        if (std.mem.eql(u8, definition.name, name)) return true;
    }
    return false;
}

/// Tools that were renamed. An opt-out saved under the old name carries over.
const renamed_tools = [_]struct { old: []const u8, new: []const u8 }{
    .{ .old = "password_get", .new = "password_input" },
};

fn currentName(name: []const u8) []const u8 {
    for (renamed_tools) |renamed| {
        if (std.mem.eql(u8, renamed.old, name)) return renamed.new;
    }
    return name;
}

pub fn isDisabledName(disabled_names: []const []const u8, name: []const u8) bool {
    for (disabled_names) |disabled| {
        if (std.mem.eql(u8, disabled, name)) return true;
    }
    return false;
}

pub fn parseDisabledToolsJson(allocator: std.mem.Allocator, bytes: []const u8) !DisabledTools {
    return parseDisabledToolsJsonWithLookup(allocator, bytes, .catalog);
}

fn parseDisabledToolsJsonWithLookup(allocator: std.mem.Allocator, bytes: []const u8, lookup: DefinitionLookup) !DisabledTools {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAgentToolsState;

    const disabled_value = parsed.value.object.get("disabled") orelse return DisabledTools.empty();
    if (disabled_value != .array) return error.InvalidAgentToolsState;

    var list: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (list.items) |name| allocator.free(name);
        list.deinit(allocator);
    }

    for (disabled_value.array.items) |item| {
        if (item != .string) continue;
        const name = currentName(item.string);
        const disableable = lookup.disableable(name) orelse continue;
        if (!disableable) continue;
        if (isDisabledName(list.items, name)) continue;
        const owned = try allocator.dupe(u8, name);
        list.append(allocator, owned) catch |err| {
            allocator.free(owned);
            return err;
        };
    }

    return .{ .names = try list.toOwnedSlice(allocator) };
}

pub fn loadDisabledToolsFromPath(allocator: std.mem.Allocator, path: []const u8) !DisabledTools {
    const bytes = std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, allocator, .limited(MAX_STATE_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return DisabledTools.empty(),
        error.StreamTooLong => return error.FileTooBig,
        else => return err,
    };
    defer allocator.free(bytes);
    return parseDisabledToolsJson(allocator, bytes) catch |err| switch (err) {
        error.InvalidAgentToolsState, error.SyntaxError, error.UnexpectedEndOfInput => return DisabledTools.empty(),
        else => return err,
    };
}

pub fn loadDisabledTools(allocator: std.mem.Allocator) !DisabledTools {
    const path = try platform_dirs.pathInConfigDir(allocator, STATE_BASENAME);
    defer allocator.free(path);
    return try loadDisabledToolsFromPath(allocator, path);
}

pub fn disabledToolsJson(allocator: std.mem.Allocator, disabled: DisabledTools) ![]u8 {
    const State = struct {
        disabled: []const []const u8,
    };
    return std.json.Stringify.valueAlloc(allocator, State{ .disabled = disabled.names }, .{ .whitespace = .indent_2 });
}

pub fn writeDisabledToolsToPath(allocator: std.mem.Allocator, path: []const u8, disabled: DisabledTools) !void {
    const json = try disabledToolsJson(allocator, disabled);
    defer allocator.free(json);
    try platform_atomic_file.writeFileReplaceSafe(path, json);
}

pub fn writeDisabledTools(allocator: std.mem.Allocator, disabled: DisabledTools) !void {
    const config_dir = try platform_dirs.configDir(allocator);
    defer allocator.free(config_dir);
    try std.Io.Dir.cwd().createDirPath(app_io.io(), config_dir);
    const path = try std.fs.path.join(allocator, &.{ config_dir, STATE_BASENAME });
    defer allocator.free(path);
    try writeDisabledToolsToPath(allocator, path, disabled);
}

pub fn toggledDisabledTools(allocator: std.mem.Allocator, current: DisabledTools, name: []const u8) !DisabledTools {
    return toggledDisabledToolsWithLookup(allocator, current, name, .catalog);
}

fn toggledDisabledToolsWithLookup(allocator: std.mem.Allocator, current: DisabledTools, name: []const u8, lookup: DefinitionLookup) !DisabledTools {
    const disableable = lookup.disableable(name) orelse return error.UnknownFirstPartyTool;
    if (!disableable) return error.FirstPartyToolNotDisableable;
    var list: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (list.items) |owned| allocator.free(owned);
        list.deinit(allocator);
    }

    var removed = false;
    for (current.names) |existing| {
        if (std.mem.eql(u8, existing, name)) {
            removed = true;
            continue;
        }
        const owned = try allocator.dupe(u8, existing);
        list.append(allocator, owned) catch |err| {
            allocator.free(owned);
            return err;
        };
    }

    if (!removed) {
        const owned = try allocator.dupe(u8, name);
        list.append(allocator, owned) catch |err| {
            allocator.free(owned);
            return err;
        };
    }
    return .{ .names = try list.toOwnedSlice(allocator) };
}

test "first_party_tools: active definitions include webread and the local command tool" {
    const a = std.testing.allocator;
    const defs = try activeDefinitions(a);
    defer freeDefinitions(a, defs);
    const local_name = platform_process.localCommandToolName();

    try std.testing.expect(catalogContains(defs, "webread"));
    try std.testing.expect(catalogContains(defs, "transfer_between_contexts"));
    try std.testing.expect(catalogContains(defs, "continue_later"));
    try std.testing.expect(catalogContains(defs, local_name));
    try std.testing.expectEqual(@as(?bool, true), catalogDisableable("webread"));
    try std.testing.expectEqual(@as(?bool, true), catalogDisableable(local_name));
}

test "first_party_tools: disabled state json filters unknown and duplicate names" {
    const a = std.testing.allocator;
    var disabled = try parseDisabledToolsJson(a,
        \\{"disabled":["webread","missing_tool","webread","pubmed"]}
    );
    defer disabled.deinit(a);

    try std.testing.expect(disabled.contains("webread"));
    try std.testing.expect(disabled.contains("pubmed"));
    try std.testing.expect(!disabled.contains("missing_tool"));
    try std.testing.expectEqual(@as(usize, 2), disabled.names.len);
}

test "first_party_tools: an opt-out saved under a renamed tool carries over" {
    const a = std.testing.allocator;
    var disabled = try parseDisabledToolsJson(a,
        \\{"disabled":["password_get","password_input"]}
    );
    defer disabled.deinit(a);

    try std.testing.expect(disabled.contains("password_input"));
    try std.testing.expect(!disabled.contains("password_get"));
    try std.testing.expectEqual(@as(usize, 1), disabled.names.len);
}

test "first_party_tools: disabled state json filters non-disableable definitions" {
    const a = std.testing.allocator;
    const defs = [_]Definition{
        .{ .name = "sticky_tool", .label = "sticky_tool", .description = "Always on.", .category = .agent, .disableable = false },
        .{ .name = "switchable_tool", .label = "switchable_tool", .description = "User controlled.", .category = .agent, .disableable = true },
    };
    const json =
        \\{"disabled":["sticky_tool","switchable_tool"]}
    ;
    var disabled = try parseDisabledToolsJsonWithLookup(a, json, .{ .definitions = defs[0..] });
    defer disabled.deinit(a);

    try std.testing.expect(!disabled.contains("sticky_tool"));
    try std.testing.expect(disabled.contains("switchable_tool"));
    try std.testing.expectEqual(@as(usize, 1), disabled.names.len);
}

test "first_party_tools: malformed state falls back to empty when loaded from path" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "agent_tools.json", .data = "not json" });
    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "agent_tools.json" });
    defer a.free(path);

    var disabled = try loadDisabledToolsFromPath(a, path);
    defer disabled.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), disabled.names.len);
}

test "first_party_tools: oversized state file propagates an error" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const bytes = try a.alloc(u8, MAX_STATE_BYTES + 1);
    defer a.free(bytes);
    @memset(bytes, ' ');
    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "agent_tools.json", .data = bytes });

    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "agent_tools.json" });
    defer a.free(path);

    try std.testing.expectError(error.FileTooBig, loadDisabledToolsFromPath(a, path));
}

test "first_party_tools: load from path propagates parse allocation failure" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "agent_tools.json", .data = "{\"disabled\":[\"webread\"]}" });
    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "agent_tools.json" });
    defer a.free(path);

    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var counted = try loadDisabledToolsFromPath(counting.allocator(), path);
    defer counted.deinit(counting.allocator());

    var fail_index: usize = 0;
    while (fail_index < counting.alloc_index) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var disabled = loadDisabledToolsFromPath(failing.allocator(), path) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(failing.has_induced_failure);
            continue;
        };

        try std.testing.expect(!failing.has_induced_failure);
        disabled.deinit(failing.allocator());
    }
}

test "first_party_tools: loadDisabledTools propagates config path allocation failure" {
    platform_dirs.setTestConfigDirForCurrentThread("config-root");
    defer platform_dirs.clearTestConfigDirForCurrentThread();

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, loadDisabledTools(failing.allocator()));
    try std.testing.expect(failing.has_induced_failure);
}

test "first_party_tools: toggled state frees duplicated name when append fails" {
    const current = DisabledTools.empty();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });

    try std.testing.expectError(error.OutOfMemory, toggledDisabledTools(failing.allocator(), current, "webread"));
    try std.testing.expect(failing.has_induced_failure);

    var current_names = [_][]u8{@constCast("pubmed")};
    const current_with_existing = DisabledTools{ .names = current_names[0..] };
    var failing_existing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });

    try std.testing.expectError(error.OutOfMemory, toggledDisabledTools(failing_existing.allocator(), current_with_existing, "webread"));
    try std.testing.expect(failing_existing.has_induced_failure);
}

test "first_party_tools: toggled state rejects non-disableable definitions" {
    const defs = [_]Definition{
        .{ .name = "sticky_tool", .label = "sticky_tool", .description = "Always on.", .category = .agent, .disableable = false },
    };
    try std.testing.expectError(
        error.FirstPartyToolNotDisableable,
        toggledDisabledToolsWithLookup(std.testing.allocator, DisabledTools.empty(), "sticky_tool", .{ .definitions = defs[0..] }),
    );
}

test "first_party_tools: toggled state writes and reads atomically" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "agent_tools.json" });
    defer a.free(path);

    const current = DisabledTools.empty();
    var next = try toggledDisabledTools(a, current, "webread");
    defer next.deinit(a);
    try writeDisabledToolsToPath(a, path, next);

    var loaded = try loadDisabledToolsFromPath(a, path);
    defer loaded.deinit(a);
    try std.testing.expect(loaded.contains("webread"));

    var enabled_again = try toggledDisabledTools(a, loaded, "webread");
    defer enabled_again.deinit(a);
    try std.testing.expect(!enabled_again.contains("webread"));
}
