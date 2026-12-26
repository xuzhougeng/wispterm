//! Shared tool-related types for the AI chat module: surfaces, snapshots, the
//! tool host vtable, agent settings, and the ToolContext seam handed to the
//! (leaf) tool layer so it never touches Session. No Session/ChatRequest deps.
const std = @import("std");
const chatops_reply = @import("../../chatops/reply.zig");
const agent_detector = @import("../../terminal_agents/detector.zig");
const ai_chat_protocol = @import("protocol.zig");
const ai_agent_access = @import("../../agent/access.zig");
const terminal_lease = @import("../../agent/terminal_lease.zig");
const ssh_connection = @import("../../ssh/connection.zig");
const secret_redact = @import("../../credential/redact.zig");
pub const SshConnection = ssh_connection.SshConnection;

const DEFAULT_AGENT_TIMEOUT_MS: u32 = 60_000;
const DEFAULT_AGENT_OUTPUT_LIMIT: u32 = 16 * 1024;

pub const AgentSettings = struct {
    enabled: bool = false,
    permission: AgentPermission = .confirm,
    command_timeout_ms: u32 = DEFAULT_AGENT_TIMEOUT_MS,
    output_limit: u32 = DEFAULT_AGENT_OUTPUT_LIMIT,
    /// Private file-access rules (owned by the app layer; null = guard inactive).
    access_rules: ?*const ai_agent_access.AccessRules = null,
    /// Effective working directory for the conversation (borrowed; null = unset).
    /// When set, the local command tool defaults its cwd here and commands
    /// confined to it skip the approval prompt (the sandbox).
    working_dir: ?[]const u8 = null,
    /// Master switch for the Copilot long-term memory system (config
    /// `ai-memory-enabled`). Gates index injection and memory tool advertisement.
    memory_enabled: bool = false,
    /// When true, the Copilot may append a "distill this into a skill?" prompt
    /// after tool-heavy turns (config `ai-distill-suggest`). Off by default.
    distill_suggest_enabled: bool = false,
    /// Testing the usage told to the user (config `ai-agent-usage-check`).
    usage_check: bool = false,
    /// Asking before and after work that changes software the user already has
    /// (config `ai-agent-install-check`).
    install_check: bool = false,
    dynamic_tools: []const ai_chat_protocol.DynamicToolSpec = &.{},
    dynamic_binary_tools: []const DynamicBinaryTool = &.{},
    mcp_tools: []const McpTool = &.{},
    disabled_first_party_tools: []const []const u8 = &.{},
};

pub const DynamicBinaryTool = struct {
    function_name: []const u8,
    executable_abs: []const u8,
    description: []const u8,
};

/// One tool exposed by an external MCP (Model Context Protocol) server the
/// Copilot may call. `function_name` is both the model-facing name and the
/// server-side tool name (v0 assumes no cross-server collisions; prefix
/// per-server if that changes). The server is spawned per call via stdio.
pub const McpTool = struct {
    function_name: []const u8,
    description: []const u8,
    server_command: []const u8,
    server_args: []const []const u8 = &.{},
};

pub const ScheduleContext = struct {
    session_id: []const u8,
    model: []const u8,
    title: []const u8,
};

pub const ScheduleContinuationFn = *const fn (
    ctx: *anyopaque,
    schedule: ScheduleContext,
    delay_ms: i64,
    message: []const u8,
) anyerror!u32;

// AgentPermission lives in agent/config.zig (extracted so config.zig
// stays out of the ai_chat dependency graph). Re-export the single source of truth.
pub const AgentPermission = @import("../../agent/config.zig").AgentPermission;

pub const ToolSurface = struct {
    id: []u8,
    title: []u8,
    cwd: []u8,
    snapshot: []u8,
    tab_index: usize,
    focused: bool,
    is_ssh: bool,
    is_wsl: bool,
    terminal_access: terminal_lease.Access = .unowned,
    ssh_connection: ?SshConnection = null,
    agent_app: agent_detector.App = .none,
    agent_state: agent_detector.State = .none,
    agent_confidence: u8 = 0,
    ptr: *anyopaque,

    pub fn deinit(self: ToolSurface, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        allocator.free(self.cwd);
        allocator.free(self.snapshot);
    }

    /// The agent detection captured with this snapshot (UI thread, request
    /// start). Tools that wait use `ToolHost.surfaceAgentState` for the live
    /// value when the host provides it.
    pub fn liveDetection(self: ToolSurface) agent_detector.Detection {
        return .{ .app = self.agent_app, .state = self.agent_state, .confidence = self.agent_confidence };
    }

    /// The request snapshot is captured on the UI thread. Remove data a
    /// foreign agent must not inherit before the worker starts.
    pub fn redactForForeignAgent(self: *ToolSurface, allocator: std.mem.Allocator) !void {
        allocator.free(self.cwd);
        self.cwd = try allocator.dupe(u8, "");
        allocator.free(self.snapshot);
        self.snapshot = try allocator.dupe(u8, "");
        self.ssh_connection = null;
    }

    pub const InitMeta = struct {
        tab_index: usize,
        focused: bool,
        is_ssh: bool,
        is_wsl: bool,
        terminal_access: terminal_lease.Access = .unowned,
        ssh_connection: ?SshConnection = null,
        agent_app: agent_detector.App = .none,
        agent_state: agent_detector.State = .none,
        agent_confidence: u8 = 0,
        ptr: *anyopaque,
    };

    /// Build an owned ToolSurface from borrowed strings plus an already-owned
    /// snapshot. Takes ownership of `snapshot` even on failure, so a caller
    /// can pass a freshly built snapshot without its own cleanup path.
    pub fn initOwned(
        allocator: std.mem.Allocator,
        id: []const u8,
        title: []const u8,
        cwd: []const u8,
        snapshot: []u8,
        meta: InitMeta,
    ) !ToolSurface {
        errdefer allocator.free(snapshot);
        const id_owned = try allocator.dupe(u8, id);
        errdefer allocator.free(id_owned);
        const title_owned = try allocator.dupe(u8, title);
        errdefer allocator.free(title_owned);
        const cwd_owned = try allocator.dupe(u8, cwd);
        return .{
            .id = id_owned,
            .title = title_owned,
            .cwd = cwd_owned,
            .snapshot = snapshot,
            .tab_index = meta.tab_index,
            .focused = meta.focused,
            .is_ssh = meta.is_ssh,
            .is_wsl = meta.is_wsl,
            .terminal_access = meta.terminal_access,
            .ssh_connection = meta.ssh_connection,
            .agent_app = meta.agent_app,
            .agent_state = meta.agent_state,
            .agent_confidence = meta.agent_confidence,
            .ptr = meta.ptr,
        };
    }

    pub fn clone(self: ToolSurface, allocator: std.mem.Allocator) !ToolSurface {
        const id = try allocator.dupe(u8, self.id);
        errdefer allocator.free(id);
        const title = try allocator.dupe(u8, self.title);
        errdefer allocator.free(title);
        const cwd = try allocator.dupe(u8, self.cwd);
        errdefer allocator.free(cwd);
        const snapshot = try allocator.dupe(u8, self.snapshot);
        errdefer allocator.free(snapshot);
        return .{
            .id = id,
            .title = title,
            .cwd = cwd,
            .snapshot = snapshot,
            .tab_index = self.tab_index,
            .focused = self.focused,
            .is_ssh = self.is_ssh,
            .is_wsl = self.is_wsl,
            .terminal_access = self.terminal_access,
            .ssh_connection = self.ssh_connection,
            .agent_app = self.agent_app,
            .agent_state = self.agent_state,
            .agent_confidence = self.agent_confidence,
            .ptr = self.ptr,
        };
    }
};

pub const ToolSnapshot = struct {
    surfaces: []ToolSurface,
    active_tab: usize,

    pub fn deinit(self: ToolSnapshot, allocator: std.mem.Allocator) void {
        for (self.surfaces) |surface| surface.deinit(allocator);
        allocator.free(self.surfaces);
    }

    pub fn clone(self: ToolSnapshot, allocator: std.mem.Allocator) !ToolSnapshot {
        const surfaces = try allocator.alloc(ToolSurface, self.surfaces.len);
        errdefer allocator.free(surfaces);
        var written: usize = 0;
        errdefer {
            for (surfaces[0..written]) |surface| surface.deinit(allocator);
        }
        for (self.surfaces) |surface| {
            surfaces[written] = try surface.clone(allocator);
            written += 1;
        }
        return .{
            .surfaces = surfaces,
            .active_tab = self.active_tab,
        };
    }
};

pub const ToolClosedTab = struct {
    tab_index: usize,
    active_tab: usize,
    title: []u8,

    pub fn deinit(self: ToolClosedTab, allocator: std.mem.Allocator) void {
        allocator.free(self.title);
    }
};

pub const UiScreenshotTarget = enum {
    focused_panel,
    active_tab,

    pub fn label(self: UiScreenshotTarget) []const u8 {
        return switch (self) {
            .focused_panel => "focused_panel",
            .active_tab => "active_tab",
        };
    }
};

pub const UiScreenshotResult = struct {
    path: []u8,
    mime: []const u8 = "image/png",
    width: u32,
    height: u32,
    target: UiScreenshotTarget,
    surface_id: ?[]u8 = null,

    pub fn deinit(self: UiScreenshotResult, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.surface_id) |surface_id| allocator.free(surface_id);
    }
};

pub const SshProfileSaveArgs = struct {
    name: []const u8 = "",
    host: []const u8,
    user: []const u8,
    password: []const u8 = "",
    port: []const u8 = "",
    proxy_jump: []const u8 = "",
    proxy_type: []const u8 = "",
    proxy_host: []const u8 = "",
    proxy_port: []const u8 = "",
    auth_method: []const u8 = "",
    identity_file: []const u8 = "",
};

pub const SavedSshProfile = struct {
    name: []u8,
    host: []u8,
    user: []u8,
    port: []u8,
    auth_method: []u8,
    updated_existing: bool,
    password_saved: bool,
    identity_file_saved: bool,

    pub fn deinit(self: SavedSshProfile, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.host);
        allocator.free(self.user);
        allocator.free(self.port);
        allocator.free(self.auth_method);
    }
};

/// Snapshot of a surface's child-process exit state, for the ACP `terminal/*`
/// capability to report command completion back to an external agent.
pub const SurfaceExitInfo = struct {
    exited: bool,
    exit_code: ?u32,
};

pub const ToolHost = struct {
    ctx: *anyopaque,
    collectSnapshot: *const fn (*anyopaque, std.mem.Allocator) anyerror!ToolSnapshot,
    surfaceSnapshot: *const fn (*anyopaque, std.mem.Allocator, []const u8, *anyopaque) anyerror![]u8,
    writeSurface: *const fn (*anyopaque, []const u8, *anyopaque, []const u8) bool,
    spawnTab: *const fn (*anyopaque, std.mem.Allocator, []const u8, ?[]const u8) anyerror!ToolSurface,
    closeTab: *const fn (*anyopaque, std.mem.Allocator, ?usize, ?[]const u8, ?[]const u8) anyerror!ToolClosedTab,
    saveSshProfile: *const fn (*anyopaque, std.mem.Allocator, SshProfileSaveArgs) anyerror!SavedSshProfile,
    connectSshProfile: *const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror!ToolSurface,
    /// Resolve `surface_id` to its SSH connection for out-of-band file IO, or
    /// null for local/WSL/unknown surfaces. Only the real AppWindow host sets
    /// this; others leave it null (file tools then treat the target as local).
    sshConnectionForSurface: ?*const fn (*anyopaque, []const u8) ?SshConnection = null,
    uiScreenshot: ?*const fn (*anyopaque, std.mem.Allocator, UiScreenshotTarget, ?[]const u8, ?[]const u8) anyerror!UiScreenshotResult = null,
    focusTerminal: ?*const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror!ToolSurface = null,
    reconnectTerminal: ?*const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror!ToolSurface = null,
    /// Poll a surface's child-process exit state (ACP `terminal/output` /
    /// `terminal/wait_for_exit`). Only the real AppWindow host sets this.
    surfaceExitStatus: ?*const fn (*anyopaque, []const u8, *anyopaque) anyerror!SurfaceExitInfo = null,
    /// Kill a surface's child process (ACP `terminal/kill`). Only the real
    /// AppWindow host sets this.
    killSurfaceChild: ?*const fn (*anyopaque, []const u8, *anyopaque) anyerror!void = null,
    /// The surface's live agent detection (hook marker or screen detection),
    /// readable from the tool worker thread. Only the real AppWindow host sets
    /// this; without it, agent-app waits fall back to screen-quiet heuristics.
    surfaceAgentState: ?*const fn (*anyopaque, []const u8, *anyopaque) ?agent_detector.Detection = null,
};

pub const OwnedReplyContext = struct {
    sender: chatops_reply.AttachmentSender,
    to_user_id: []u8,
    context_token: []u8,
    model_context: []u8 = &.{},

    pub fn init(allocator: std.mem.Allocator, ctx: chatops_reply.ReplyContext) !OwnedReplyContext {
        var out = OwnedReplyContext{
            .sender = ctx.sender,
            .to_user_id = try allocator.dupe(u8, ctx.to_user_id),
            .context_token = &.{},
        };
        errdefer allocator.free(out.to_user_id);
        out.context_token = try allocator.dupe(u8, ctx.context_token);
        errdefer allocator.free(out.context_token);
        out.model_context = if (ctx.model_context.len != 0) try allocator.dupe(u8, ctx.model_context) else &.{};
        return out;
    }

    pub fn clone(self: OwnedReplyContext, allocator: std.mem.Allocator) !OwnedReplyContext {
        var out = OwnedReplyContext{
            .sender = self.sender,
            .to_user_id = try allocator.dupe(u8, self.to_user_id),
            .context_token = &.{},
        };
        errdefer allocator.free(out.to_user_id);
        out.context_token = try allocator.dupe(u8, self.context_token);
        errdefer allocator.free(out.context_token);
        out.model_context = if (self.model_context.len != 0) try allocator.dupe(u8, self.model_context) else &.{};
        return out;
    }

    pub fn deinit(self: *OwnedReplyContext, allocator: std.mem.Allocator) void {
        allocator.free(self.to_user_id);
        allocator.free(self.context_token);
        if (self.model_context.len != 0) allocator.free(self.model_context);
        self.* = undefined;
    }
};

pub const ApprovalView = struct {
    tool: []const u8,
    command: []const u8,
    reason: []const u8,
};

/// One selectable answer to an `ask_user` question.
pub const QuestionOption = struct {
    label: []const u8,
    description: []const u8 = "",
};

/// Snapshot of a pending `ask_user` question for the UI / WeChat push. Slices
/// borrow Session-owned memory and are only valid while the question is pending
/// (read under the Session's question mutex via `questionView`).
pub const QuestionView = struct {
    question: []const u8,
    options: []const QuestionOption,
    scroll_offset: f32 = 0,
    generation: u64 = 0,
};

/// Outcome of a blocking `askUser` call.
pub const AskResult = union(enum) {
    /// Zero-based index into the option list the caller supplied.
    option_index: usize,
    /// Free-text answer. Borrows Session-owned memory valid until the next
    /// `askUser` call (the single worker thread reads it immediately).
    custom: []const u8,
    /// The request was stopped or the session closed before an answer arrived.
    cancelled,
};

fn noopNote(_: *anyopaque, _: []const u8) void {}
fn noopProgress(_: *anyopaque, _: []const u8) void {}
fn noopAsk(_: *anyopaque, _: []const u8, _: []const QuestionOption) AskResult {
    return .cancelled;
}

/// Narrow context handed to the tool layer so it never touches `Session`.
pub const ToolContext = struct {
    allocator: std.mem.Allocator,
    ctx: *anyopaque, // opaque Session; only the callbacks below dereference it
    tool_host: ?ToolHost,
    tool_snapshot: ?ToolSnapshot,
    settings: AgentSettings,
    /// Process-local identity for this live Agent/Copilot instance. It is
    /// intentionally distinct from a persisted conversation session ID.
    agent_instance_id: terminal_lease.AgentId = 0,
    copilot: bool = false,
    /// Environments the agent created in this conversation (names or paths).
    created_envs: []const []const u8 = &.{},
    /// What the conversation knows about the software the user had.
    software: ?*@import("../../agent_tools/software_state.zig").State = null,
    reply_context: ?OwnedReplyContext = null,
    schedule_context: ?ScheduleContext = null,
    schedule_continuation: ?ScheduleContinuationFn = null,
    /// Only successful reads go to the isolated reader after output masking.
    webread_document: bool = false,
    write_context_surface_id: [64]u8 = undefined,
    write_context_surface_id_len: usize = 0,
    /// Conversation-owned filter that masks secrets `password_input` typed in
    /// this conversation out of every later tool result. Null in test contexts.
    secret_filter: ?*secret_redact.Filter = null,

    approve: *const fn (ctx: *anyopaque, tool: []const u8, command: []const u8, reason: []const u8) bool,
    cancelled: *const fn (ctx: *anyopaque) bool,
    /// Post a transcript note (e.g. a diff) before an approval prompt. Defaults
    /// to a no-op so test contexts need not wire it.
    note: *const fn (ctx: *anyopaque, text: []const u8) void = noopNote,
    /// Post an ephemeral progress line to the chat card while a tool runs
    /// (persist_to_history=false; never enters LLM context). Defaults to a
    /// no-op so test contexts need not wire it.
    progress: *const fn (ctx: *anyopaque, text: []const u8) void = noopProgress,
    /// Present a blocking multiple-choice question to the user (ask_user tool).
    /// Defaults to immediate cancellation so test contexts need not wire it.
    ask: *const fn (ctx: *anyopaque, question: []const u8, options: []const QuestionOption) AskResult = noopAsk,

    pub fn requestApproval(self: *const ToolContext, tool: []const u8, command: []const u8, reason: []const u8) bool {
        return self.approve(self.ctx, tool, command, reason);
    }
    pub fn isCancelled(self: *const ToolContext) bool {
        return self.cancelled(self.ctx);
    }
    pub fn writeContextSurfaceId(self: *const ToolContext) ?[]const u8 {
        if (self.write_context_surface_id_len == 0) return null;
        return self.write_context_surface_id[0..self.write_context_surface_id_len];
    }
    pub fn emitNote(self: *const ToolContext, text: []const u8) void {
        self.note(self.ctx, text);
    }
    pub fn emitProgress(self: *const ToolContext, text: []const u8) void {
        self.progress(self.ctx, text);
    }
    pub fn askUser(self: *const ToolContext, question: []const u8, options: []const QuestionOption) AskResult {
        return self.ask(self.ctx, question, options);
    }
    pub fn scheduleContinuation(self: *const ToolContext, delay_ms: i64, message: []const u8) !u32 {
        const schedule = self.schedule_context orelse return error.NoScheduleContext;
        const callback = self.schedule_continuation orelse return error.NoScheduler;
        return callback(self.ctx, schedule, delay_ms, message);
    }
    pub fn sshConnectionForSurface(self: *const ToolContext, surface_id: []const u8) ?SshConnection {
        const host = self.tool_host orelse return null;
        const resolver = host.sshConnectionForSurface orelse return null;
        return resolver(host.ctx, surface_id);
    }
};

test "ToolSurface.initOwned dupes borrowed strings and adopts the owned snapshot" {
    const a = std.testing.allocator;
    var dummy: u8 = 0;
    const snapshot = try a.dupe(u8, "snap");
    const conn = SshConnection.fromParts(.{
        .user = "alice",
        .host = "example.test",
        .port = "2222",
        .proxy_jump = "jump.example.test",
    });
    const id_src = "surface-1";
    const ts = try ToolSurface.initOwned(a, id_src, "title-1", "/work", snapshot, .{
        .tab_index = 3,
        .focused = true,
        .is_ssh = true,
        .is_wsl = true,
        .ssh_connection = conn,
        .ptr = @ptrCast(&dummy),
    });
    defer ts.deinit(a);

    try std.testing.expectEqualStrings("surface-1", ts.id);
    try std.testing.expect(ts.id.ptr != id_src.ptr); // copied, not aliased
    try std.testing.expectEqualStrings("title-1", ts.title);
    try std.testing.expectEqualStrings("/work", ts.cwd);
    try std.testing.expect(ts.snapshot.ptr == snapshot.ptr); // ownership moved, no copy
    try std.testing.expectEqual(@as(usize, 3), ts.tab_index);
    try std.testing.expect(ts.focused);
    try std.testing.expect(ts.is_ssh);
    try std.testing.expect(ts.is_wsl);
    const stored = ts.ssh_connection orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("alice", stored.user());
    try std.testing.expectEqualStrings("example.test", stored.host());
    try std.testing.expectEqualStrings("2222", stored.port());
    try std.testing.expectEqualStrings("jump.example.test", stored.proxyJump());
}

test "ToolSurface.initOwned frees the snapshot and earlier dupes when an allocation fails" {
    // Fail each of the three dupes in turn. The adopted snapshot comes from
    // the leak-checking testing allocator, so any path that drops it (or an
    // earlier dupe) fails the test at the end-of-test leak check.
    var dummy: u8 = 0;
    var fail_index: usize = 0;
    while (fail_index < 3) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = fail_index,
        });
        const snapshot = try std.testing.allocator.dupe(u8, "snap");
        try std.testing.expectError(error.OutOfMemory, ToolSurface.initOwned(
            failing.allocator(),
            "surface-1",
            "title-1",
            "/work",
            snapshot,
            .{
                .tab_index = 0,
                .focused = false,
                .is_ssh = false,
                .is_wsl = false,
                .ptr = @ptrCast(&dummy),
            },
        ));
    }
}
