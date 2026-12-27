//! wisptermctl client logic: arg parsing, escape decoding, wait-for matching,
//! and agent-state predicates. Pure (std + the terminal_agents screen regex)
//! and unit-tested; the socket round-trip lives in wisptermctl.zig which calls
//! these helpers.
const std = @import("std");
const protocol = @import("protocol.zig");
const key_names = @import("key_names.zig");
const setup_args = @import("setup_args.zig");
const screen_regex = @import("../terminal_agents/screen_regex.zig");
const agent_detector = @import("../terminal_agents/detector.zig");

pub const AgentState = agent_detector.State;
pub const AgentApp = agent_detector.App;
pub const SkillAction = enum { setup, status, remove, print };

test "skill actions accept only the explicit management commands and supported hook providers" {
    inline for (@typeInfo(SkillAction).@"enum".field_names) |name| {
        try std.testing.expectEqual(@field(SkillAction, name), (try parseArgs(&.{ "skill", name })).skill);
    }
    try std.testing.expectEqual(.claude_code, (try parseArgs(&.{ "skill", "hook", "claude_code" })).skill_hook);
    try std.testing.expectError(error.ExpectedSkillAction, parseArgs(&.{"skill"}));
    try std.testing.expectError(error.ExpectedSkillAction, parseArgs(&.{ "skill", "remove", "all" }));
    try std.testing.expectError(error.InvalidProvider, parseArgs(&.{ "skill", "hook", "other" }));
}

/// Agent lifecycle states a wait can stop on, as `--until` spells them.
/// `ready` = idle / done / waiting_approval / needs_input (the default set:
/// the agent can take input, or needs a decision first).
pub const UntilSet = struct {
    bits: u16 = 0,

    pub fn with(self: UntilSet, state: AgentState) UntilSet {
        return .{ .bits = self.bits | (@as(u16, 1) << @backingInt(state)) };
    }

    pub fn contains(self: UntilSet, state: AgentState) bool {
        return (self.bits >> @backingInt(state)) & 1 == 1;
    }

    pub fn isEmpty(self: UntilSet) bool {
        return self.bits == 0;
    }

    pub const ready: UntilSet = (UntilSet{}).with(.idle).with(.done).with(.waiting_approval).with(.needs_input);
    pub const blocked: UntilSet = (UntilSet{}).with(.waiting_approval).with(.needs_input);

    /// How many states there are, and so the most labels a set has.
    pub const max_labels: usize = @typeInfo(AgentState).@"enum".field_names.len;

    /// The set as state labels, the form a request carries it in.
    pub fn labels(self: UntilSet, buf: *[max_labels][]const u8) []const []const u8 {
        var count: usize = 0;
        inline for (@typeInfo(AgentState).@"enum".field_names) |field_name| {
            const state: AgentState = @field(AgentState, field_name);
            if (self.contains(state)) {
                buf[count] = state.label();
                count += 1;
            }
        }
        return buf[0..count];
    }

    /// The inverse of `labels`. Null for a label this build does not know:
    /// a set that could not be matched faithfully is not matched at all.
    pub fn fromLabels(list: []const []const u8) ?UntilSet {
        var set = UntilSet{};
        for (list) |label| set = set.with(agent_detector.stateFromLabel(label) orelse return null);
        return set;
    }

    /// Parse one `--until` value. Accepts the state labels plus the short
    /// badge spellings (`run`, `ask`, `input`) and `blocked` / `ready`.
    pub fn parseOne(self: UntilSet, word: []const u8) ?UntilSet {
        if (std.mem.eql(u8, word, "ready")) return .{ .bits = self.bits | ready.bits };
        if (std.mem.eql(u8, word, "blocked") or std.mem.eql(u8, word, "ask")) return .{ .bits = self.bits | blocked.bits };
        if (std.mem.eql(u8, word, "run") or std.mem.eql(u8, word, "working")) return self.with(.running);
        if (std.mem.eql(u8, word, "input")) return self.with(.needs_input);
        if (agent_detector.stateFromLabel(word)) |s| return self.with(s);
        return null;
    }
};

pub const Action = union(enum) {
    skill: SkillAction,
    skill_hook: protocol.Provider,
    panes,
    get_text: struct { id: []const u8, recent: ?u32 },
    send_text: struct { id: []const u8, data: []const u8, submit: bool }, // data still escaped
    label: struct { id: []const u8, label: protocol.Label },
    wait: struct { id: []const u8, timeout_ms: ?u32 },
    close: struct { id: []const u8 },
    events,
    /// Key names in press order; every one already validated with
    /// `key_names.parse` so a typo fails before any request is sent.
    send_keys: struct { id: []const u8, keys: []const []const u8 },
    wait_for: struct {
        id: []const u8,
        pattern: []const u8,
        timeout_ms: u32,
        /// Match `pattern` as a regex against each line instead of a substring.
        regex: bool,
        /// Only the last N lines of the text are searched (null = all).
        lines: ?u32,
    },
    ui_state,
    // command is the argv tail after `--`, without shell expansion;
    // empty = open a plain shell tab (or `kind`'s executable when set).
    spawn: struct {
        run: bool,
        label: protocol.Label,
        cwd: []const u8,
        command: []const []const u8,
        /// Agent kind label (`--kind codex`); "" = plain command.
        kind: []const u8,
        split: protocol.SpawnSplit,
        /// Start the command again after WispTerm restarts.
        persist: bool,
        /// Block until the agent reports a ready state (requires `kind`).
        wait_ready: bool,
        timeout_ms: u32,
    },
    agent_state: struct { id: []const u8 },
    wait_agent: struct { id: []const u8, until: UntilSet, timeout_ms: u32 },
    prompt: struct {
        id: []const u8,
        text: []const u8, // still escaped
        wait: bool,
        until: UntilSet,
        timeout_ms: u32,
    },
    /// The paired devices this machine can control.
    remotes,
    /// `host`, `pair`, `add`, `unpair`: set device control up.
    setup: setup_args.Command,
    help,
    version,
};

/// Longest device name `--remote` takes (the pairing file's own limit).
pub const max_remote_name_len: usize = 64;

/// argv with the global `--remote <device>` option taken out.
pub const RemoteSplit = struct {
    /// The paired device to run the command on; "" = this instance.
    remote: []const u8,
    /// The remaining arguments, in order. Owned by the caller.
    rest: []const []const u8,
};

/// Take `--remote <device>` out of `args`, wherever it stands before a literal
/// `--`. Like every other option, text after `--` is never read as one, so a
/// body that is itself "--remote" still goes through.
pub fn splitRemote(allocator: std.mem.Allocator, args: []const []const u8) !RemoteSplit {
    var rest: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer rest.deinit(allocator);
    var remote: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) {
            try rest.appendSlice(allocator, args[i..]);
            break;
        }
        const inline_value = std.mem.startsWith(u8, args[i], "--remote=");
        if (!inline_value and !std.mem.eql(u8, args[i], "--remote")) {
            try rest.append(allocator, args[i]);
            continue;
        }
        if (remote != null) return error.DuplicateRemote;
        const name = if (inline_value) args[i]["--remote=".len..] else name: {
            if (i + 1 >= args.len or std.mem.eql(u8, args[i + 1], "--")) return error.MissingFlagValue;
            i += 1;
            break :name args[i];
        };
        if (name.len == 0 or name.len > max_remote_name_len) return error.InvalidRemote;
        remote = name;
    }
    return .{ .remote = remote orelse "", .rest = try rest.toOwnedSlice(allocator) };
}

/// Default `spawn --wait-ready` and `wait-agent` timeouts (herdr uses 30 s for
/// start and no default for waits; we always bound a wait).
pub const default_ready_timeout_ms: u32 = 30_000;
pub const default_wait_timeout_ms: u32 = 60_000;

/// Resolve `--kind` to the executable to run and the canonical label sent to
/// the server. Null for an unknown kind.
pub fn resolveKind(word: []const u8) ?struct { app: AgentApp, executable: []const u8, label: []const u8 } {
    const app = agent_detector.appFromProcessName(word);
    if (!app.isTerminalAgent()) return null;
    return .{ .app = app, .executable = app.executable(), .label = app.label() };
}

/// Whether `--remote <device>` means anything for a command: not for those
/// about this machine (see also `protocol.localOnly`).
pub fn takesRemote(action: Action) bool {
    return switch (action) {
        .skill, .skill_hook, .events, .remotes, .setup => false,
        .panes, .get_text, .send_text, .label, .wait, .close, .send_keys, .wait_for, .ui_state, .spawn, .agent_state, .wait_agent, .prompt, .help, .version => true,
    };
}

/// How a wait spends its time between looks. On this instance it polls: a
/// look is a loopback round trip. On a paired device every look would be a
/// sealed round trip through the relay, so the request itself carries the
/// condition and the device holds it (long_wait.zig), a round at a time.
pub const WaitPacing = struct {
    /// The command runs on a paired device.
    remote: bool,

    /// The least time between two looks at a paired device, for the rounds
    /// it does not hold: a device from before long waits, or one already
    /// holding as many as it takes.
    pub const remote_poll_ms: u64 = 1000;

    /// How long one request asks a paired device to hold a wait: as long as
    /// a device will. Other commands for that device do not wait behind it
    /// (the link carries several requests at once), so a shorter round would
    /// only add round trips through the relay.
    pub const remote_hold_ms: u32 = protocol.max_wait_ms;

    /// How long to ask for the next round to be held, with `remaining_ms` of
    /// the wait left. 0 = not at all (this instance, or no time left).
    pub fn holdMs(self: WaitPacing, remaining_ms: i64) u32 {
        if (!self.remote or remaining_ms <= 0) return 0;
        return @intCast(@min(remaining_ms, @as(i64, remote_hold_ms)));
    }

    /// How long to sleep after a round that took `spent_ms` and did not find
    /// what is waited for. This instance: `local_ms`, every time. A paired
    /// device: what is left of a second, which is nothing after a round the
    /// device held.
    pub fn pauseMs(self: WaitPacing, local_ms: u64, spent_ms: i64) u64 {
        if (!self.remote) return local_ms;
        const interval = @max(local_ms, remote_poll_ms);
        if (spent_ms <= 0) return interval;
        const spent: u64 = @intCast(spent_ms);
        return if (spent >= interval) 0 else interval - spent;
    }
};

/// What an `agent-state` result says, as far as a wait cares.
pub const AgentReading = struct {
    app: AgentApp,
    state: AgentState,
    confidence: u8,

    /// Whether this is what a wait for `until` (and, when given, for the
    /// agent `want_app`) is waiting for.
    pub fn satisfies(self: AgentReading, until: UntilSet, want_app: ?AgentApp) bool {
        if (want_app) |app| {
            if (self.app != app) return false;
        }
        return until.contains(self.state);
    }
};

/// Read the JSON object `agent-state` answers with. A field that is missing
/// or not understood reads as "none".
pub fn parseAgentReading(allocator: std.mem.Allocator, json: []const u8) !AgentReading {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    const obj = if (parsed.value == .object) parsed.value.object else return error.MalformedResponse;
    var reading: AgentReading = .{ .app = .none, .state = .none, .confidence = 0 };
    if (obj.get("agentApp")) |v| {
        if (v == .string) reading.app = agent_detector.appFromLabel(v.string) orelse .none;
    }
    if (obj.get("agentState")) |v| {
        if (v == .string) reading.state = agent_detector.stateFromLabel(v.string) orelse .none;
    }
    if (obj.get("agentConfidence")) |v| {
        if (v == .integer and v.integer >= 0) reading.confidence = @intCast(@min(v.integer, 255));
    }
    return reading;
}

/// `wait-for` matching: substring (default) or per-line regex, optionally
/// restricted to the last `lines` lines of `haystack`.
pub fn waitMatchText(allocator: std.mem.Allocator, haystack: []const u8, pattern: []const u8, regex: bool, lines: ?u32) !bool {
    const scope = if (lines) |n| lastLines(haystack, n) else haystack;
    if (!regex) return waitMatch(scope, pattern);
    var re = try screen_regex.Regex.compile(allocator, pattern);
    defer re.deinit();
    return re.anyLineMatches(scope);
}

/// The last `n` lines of `text` (Rust `lines()` semantics for counting).
pub fn lastLines(text: []const u8, n: u32) []const u8 {
    if (n == 0) return "";
    var count: usize = 0;
    var i = text.len;
    // Count newlines from the end; a trailing newline does not start a line.
    if (i > 0 and text[i - 1] == '\n') i -= 1;
    while (i > 0) {
        i -= 1;
        if (text[i] == '\n') {
            count += 1;
            if (count == n) return text[i + 1 ..];
        }
    }
    return text;
}

/// Decode C-style escapes (\n \r \t \0 \\ \xNN) into raw bytes. Unknown escapes
/// are passed through verbatim (backslash kept). Caller owns the result.
pub fn decodeEscapes(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '\\' or i + 1 >= s.len) {
            try out.append(allocator, s[i]);
            continue;
        }
        i += 1;
        switch (s[i]) {
            'n' => try out.append(allocator, '\n'),
            'r' => try out.append(allocator, '\r'),
            't' => try out.append(allocator, '\t'),
            '0' => try out.append(allocator, 0),
            '\\' => try out.append(allocator, '\\'),
            'x' => {
                if (i + 2 < s.len) {
                    const hi = std.fmt.charToDigit(s[i + 1], 16) catch {
                        try out.appendSlice(allocator, "\\x");
                        continue;
                    };
                    const lo = std.fmt.charToDigit(s[i + 2], 16) catch {
                        try out.appendSlice(allocator, "\\x");
                        continue;
                    };
                    try out.append(allocator, hi * 16 + lo);
                    i += 2;
                } else {
                    try out.appendSlice(allocator, "\\x");
                }
            },
            else => {
                try out.append(allocator, '\\');
                try out.append(allocator, s[i]);
            },
        }
    }
    return out.toOwnedSlice(allocator);
}

/// MVP wait-for matching = literal substring (case-sensitive).
pub fn waitMatch(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    return std.mem.indexOf(u8, haystack, needle) != null;
}

/// The PTY launcher receives one command line. Preserve argument boundaries
/// (including empty args) for its POSIX parser and for Windows CreateProcess.
pub fn commandLine(a: std.mem.Allocator, argv: []const []const u8, windows: bool) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    var raw_len: usize = 0;
    for (argv, 0..) |arg, i| {
        raw_len += arg.len + 1;
        if (i > 0) try out.append(a, ' ');
        if (arg.len > 0 and std.mem.indexOfAny(u8, arg, if (windows) " \t\n\r\"" else " \t\n\r\x0b\x0c\"'\\") == null) {
            try out.appendSlice(a, arg);
            continue;
        }
        try out.append(a, '"');
        if (windows) {
            var slashes: usize = 0;
            for (arg) |b| {
                if (b == '\\') {
                    slashes += 1;
                    continue;
                }
                const count = if (b == '"') 2 * slashes + 1 else slashes;
                for (0..count) |_| try out.append(a, '\\');
                slashes = 0;
                try out.append(a, b);
            }
            for (0..slashes * 2) |_| try out.append(a, '\\');
        } else {
            for (arg) |b| {
                if (b == '"' or b == '\\') try out.append(a, '\\');
                try out.append(a, b);
            }
        }
        try out.append(a, '"');
    }
    // The POSIX launcher's fixed argv storage rejects larger commands.
    if (!windows and (argv.len > 64 or raw_len > 1024)) return error.CommandTooLong;
    return out.toOwnedSlice(a);
}

test "command lines preserve scripts, empty args, backslashes and literal quotes" {
    const posix = try commandLine(t.allocator, &.{ "/bin/sh", "-c", "echo \"ok\"; exit 37", "" }, false);
    defer t.allocator.free(posix);
    try t.expectEqualStrings("/bin/sh -c \"echo \\\"ok\\\"; exit 37\" \"\"", posix);
    const windows = try commandLine(t.allocator, &.{ "echo.exe", "C:\\dir name\\", "he\"llo" }, true);
    defer t.allocator.free(windows);
    try t.expectEqualStrings("echo.exe \"C:\\dir name\\\\\" \"he\\\"llo\"", windows);
}

/// Parse argv[1..] into an Action. A missing or unknown command is an error
/// (so the CLI exits non-zero), distinct from an explicit help request
/// (`help`/`-h`/`--help`), which prints usage to stdout and exits 0.
pub fn parseArgs(args: []const []const u8) !Action {
    if (args.len == 0) return error.NoCommand;
    const cmd = args[0];
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "--help")) return .help;
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version")) return .version;
    if (try setup_args.parse(args)) |command| return .{ .setup = command };
    if (std.mem.eql(u8, cmd, "skill")) {
        if (args.len == 3 and std.mem.eql(u8, args[1], "hook"))
            return .{ .skill_hook = std.meta.stringToEnum(protocol.Provider, args[2]) orelse return error.InvalidProvider };
        if (args.len != 2) return error.ExpectedSkillAction;
        return .{ .skill = std.meta.stringToEnum(SkillAction, args[1]) orelse return error.ExpectedSkillAction };
    }
    if (std.mem.eql(u8, cmd, "panes")) return .panes;
    if (std.mem.eql(u8, cmd, "ui-state")) return .ui_state;
    if (std.mem.eql(u8, cmd, "remotes")) return .remotes;
    if (std.mem.eql(u8, cmd, "events")) {
        if (args.len != 2 or !std.mem.eql(u8, args[1], "--json")) return error.ExpectedJson;
        return .events;
    }
    if (std.mem.eql(u8, cmd, "label")) {
        const id = (try flagValue(args, "-t")) orelse return error.MissingTarget;
        const name = positionalAfterFlags(args) orelse return error.MissingLabel;
        return .{ .label = .{ .id = id, .label = protocol.Label.parse(name) orelse return error.InvalidLabel } };
    }
    if (std.mem.eql(u8, cmd, "wait")) {
        const id = (try flagValue(args, "-t")) orelse positionalAfterFlags(args) orelse return error.MissingTarget;
        return .{ .wait = .{ .id = id, .timeout_ms = try timeoutFlag(args) } };
    }
    if (std.mem.eql(u8, cmd, "close")) {
        // Only -t: a stray word must not close a pane that happens to have it
        // as its label, and only one pane is closed per command.
        const id = (try flagValue(args, "-t")) orelse return error.MissingTarget;
        if (positionalAfterFlags(args) != null) return error.UnexpectedArgument;
        return .{ .close = .{ .id = id } };
    }
    if (std.mem.eql(u8, cmd, "get-text")) {
        const id = (try flagValue(args, "-t")) orelse return error.MissingTarget;
        const recent = if (try flagValue(args, "--recent")) |r| try std.fmt.parseInt(u32, r, 10) else null;
        return .{ .get_text = .{ .id = id, .recent = recent } };
    }
    if (std.mem.eql(u8, cmd, "send-text")) {
        const id = (try flagValue(args, "-t")) orelse return error.MissingTarget;
        const text = positionalAfterFlags(args) orelse return error.MissingText;
        return .{ .send_text = .{ .id = id, .data = text, .submit = hasFlag(args, "--submit") } };
    }
    if (std.mem.eql(u8, cmd, "send-keys")) {
        const id = (try flagValue(args, "-t")) orelse return error.MissingTarget;
        const keys = positionalTailAfterFlags(args);
        if (keys.len == 0) return error.MissingKeys;
        for (keys) |k| if (key_names.parse(k) == null) return error.UnknownKey;
        return .{ .send_keys = .{ .id = id, .keys = keys } };
    }
    const run = std.mem.eql(u8, cmd, "run");
    if (run or std.mem.eql(u8, cmd, "spawn")) {
        const label = if (try flagValue(args, "--label")) |value|
            protocol.Label.parse(value) orelse return error.InvalidLabel
        else
            protocol.Label{};
        const command = argsAfterDoubleDash(args);
        if (run and (command.len == 0 or command[0].len == 0)) return error.MissingCommand;
        const cwd = (try flagValue(args, "--cwd")) orelse "";
        const kind = (try flagValue(args, "--kind")) orelse "";
        if (kind.len != 0 and resolveKind(kind) == null) return error.UnknownKind;
        const split = if (try flagValue(args, "--split")) |s| (protocol.SpawnSplit.parse(s) orelse return error.InvalidSplit) else .none;
        const wait_ready = hasFlag(args, "--wait-ready");
        if (wait_ready and kind.len == 0) return error.WaitReadyNeedsKind;
        const persist = hasFlag(args, "--persist");
        // An agent started afresh would lose its conversation. Program Resume
        // brings the conversation back, without this flag.
        if (persist and kind.len != 0) return error.PersistNotForKind;
        if (persist and (command.len == 0 or command[0].len == 0)) return error.MissingCommand;
        const timeout = (try timeoutFlag(args)) orelse default_ready_timeout_ms;
        return .{ .spawn = .{
            .persist = persist,
            .cwd = cwd,
            .command = command,
            .run = run,
            .label = label,
            .kind = kind,
            .split = split,
            .wait_ready = wait_ready,
            .timeout_ms = timeout,
        } };
    }
    if (std.mem.eql(u8, cmd, "wait-for")) {
        const id = (try flagValue(args, "-t")) orelse return error.MissingTarget;
        const pat = positionalAfterFlags(args) orelse return error.MissingText;
        const timeout = (try timeoutFlag(args)) orelse default_wait_timeout_ms;
        const lines = if (try flagValue(args, "--lines")) |l| try std.fmt.parseInt(u32, l, 10) else null;
        return .{ .wait_for = .{ .id = id, .pattern = pat, .timeout_ms = timeout, .regex = hasFlag(args, "--regex"), .lines = lines } };
    }
    if (std.mem.eql(u8, cmd, "agent-state")) {
        const id = (try flagValue(args, "-t")) orelse return error.MissingTarget;
        return .{ .agent_state = .{ .id = id } };
    }
    if (std.mem.eql(u8, cmd, "wait-agent")) {
        const id = (try flagValue(args, "-t")) orelse return error.MissingTarget;
        const until = try untilFlags(args);
        const timeout = (try timeoutFlag(args)) orelse default_wait_timeout_ms;
        return .{ .wait_agent = .{ .id = id, .until = if (until.isEmpty()) UntilSet.ready else until, .timeout_ms = timeout } };
    }
    if (std.mem.eql(u8, cmd, "prompt")) {
        const id = (try flagValue(args, "-t")) orelse return error.MissingTarget;
        const text = positionalAfterFlags(args) orelse return error.MissingText;
        const wait = hasFlag(args, "--wait");
        const until = try untilFlags(args);
        if (!until.isEmpty() and !wait) return error.UntilNeedsWait;
        const timeout = (try timeoutFlag(args)) orelse default_wait_timeout_ms;
        return .{ .prompt = .{ .id = id, .text = text, .wait = wait, .until = if (until.isEmpty()) UntilSet.ready else until, .timeout_ms = timeout } };
    }
    return error.UnknownCommand;
}

const known_flags = [_][]const u8{ "-t", "--recent", "--timeout", "--cwd", "--kind", "--split", "--lines", "--until", "--label" };
const known_switches = [_][]const u8{ "--regex", "--wait", "--wait-ready", "--submit" };

/// `--timeout SECONDS` → milliseconds, clamped so a large value cannot
/// overflow u32 (panic). Null when absent.
fn timeoutFlag(args: []const []const u8) !?u32 {
    const s = (try flagValue(args, "--timeout")) orelse return null;
    const secs: u64 = try std.fmt.parseInt(u32, s, 10);
    return @as(u32, @intCast(@min(secs * 1000, @as(u64, std.math.maxInt(u32)))));
}

/// Every `--until X` occurrence, OR-ed together.
fn untilFlags(args: []const []const u8) !UntilSet {
    var set = UntilSet{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) break;
        if (!std.mem.eql(u8, args[i], "--until")) continue;
        if (i + 1 >= args.len) return error.MissingFlagValue;
        set = set.parseOne(args[i + 1]) orelse return error.UnknownState;
        i += 1;
    }
    return set;
}

fn hasFlag(args: []const []const u8, flag: []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, "--")) return false;
        if (std.mem.eql(u8, a, flag)) return true;
    }
    return false;
}

fn flagValue(args: []const []const u8, flag: []const u8) !?[]const u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) return null; // end-of-options; rest is positional
        if (args[i].len > flag.len and args[i][flag.len] == '=' and std.mem.startsWith(u8, args[i], flag))
            return args[i][flag.len + 1 ..];
        if (std.mem.eql(u8, args[i], flag)) {
            if (i + 1 >= args.len) return error.MissingFlagValue;
            return args[i + 1];
        }
    }
    return null;
}

/// Everything from the first positional (see `positionalAfterFlags`) to the
/// end of argv, or everything after a literal `--`. Flags must precede the
/// list: a flag-looking token inside it is taken as a key name and fails
/// key parsing with a clear error rather than being silently swallowed.
fn positionalTailAfterFlags(args: []const []const u8) []const []const u8 {
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) return args[i + 1 ..];
        if (isKnownFlag(args[i])) {
            i += 1;
            continue;
        }
        if (isKnownSwitch(args[i]) or isInlineFlag(args[i])) continue;
        return args[i..];
    }
    return args[args.len..];
}

/// First token (after the command) that is neither a known flag nor a flag's
/// value. A literal `--` ends option parsing, so the token after it is taken
/// verbatim (lets you send a body that is itself a reserved flag string).
fn positionalAfterFlags(args: []const []const u8) ?[]const u8 {
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--")) {
            return if (i + 1 < args.len) args[i + 1] else null;
        }
        if (isKnownFlag(args[i])) {
            i += 1; // skip its value
            continue;
        }
        if (isKnownSwitch(args[i]) or isInlineFlag(args[i])) continue;
        return args[i];
    }
    return null;
}

fn isInlineFlag(a: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, a, '=') orelse return false;
    return isKnownFlag(a[0..eq]);
}

fn isKnownSwitch(a: []const u8) bool {
    for (known_switches) |f| {
        if (std.mem.eql(u8, a, f)) return true;
    }
    return false;
}

/// Everything after a literal `--` (the program + its args for `spawn`). Empty
/// slice when there is no `--` or nothing follows it.
fn argsAfterDoubleDash(args: []const []const u8) []const []const u8 {
    for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--")) return args[i + 1 ..];
    }
    return &.{};
}

fn isKnownFlag(a: []const u8) bool {
    for (known_flags) |f| {
        if (std.mem.eql(u8, a, f)) return true;
    }
    return false;
}

// ---- tests ----
const t = std.testing;

test "decodeEscapes handles \\n \\t \\x1b and passes unknowns through" {
    const out = try decodeEscapes(t.allocator, "a\\tb\\nc\\x1bd\\q");
    defer t.allocator.free(out);
    try t.expectEqualSlices(u8, &[_]u8{ 'a', '\t', 'b', '\n', 'c', 0x1b, 'd', '\\', 'q' }, out);
}

test "decodeEscapes leaves a trailing lone backslash" {
    const out = try decodeEscapes(t.allocator, "ab\\");
    defer t.allocator.free(out);
    try t.expectEqualStrings("ab\\", out);
}

test "waitMatch substring" {
    try t.expect(waitMatch("...done.", "done"));
    try t.expect(!waitMatch("running", "done"));
    try t.expect(waitMatch("anything", ""));
}

test "parseArgs covers every command and required-flag errors" {
    try t.expectEqual(Action.panes, try parseArgs(&.{"panes"}));

    const g = try parseArgs(&.{ "get-text", "-t", "s1", "--recent", "200" });
    try t.expectEqualStrings("s1", g.get_text.id);
    try t.expectEqual(@as(?u32, 200), g.get_text.recent);

    const s = try parseArgs(&.{ "send-text", "-t", "s1", "ls\\n" });
    try t.expectEqualStrings("ls\\n", s.send_text.data);
    try t.expectEqualStrings("s1", s.send_text.id);

    const w = try parseArgs(&.{ "wait-for", "-t", "s1", "done", "--timeout", "5" });
    try t.expectEqualStrings("done", w.wait_for.pattern);
    try t.expectEqual(@as(u32, 5000), w.wait_for.timeout_ms);
    try t.expect(!w.wait_for.regex);
    try t.expect(w.wait_for.lines == null);

    try t.expectError(error.MissingTarget, parseArgs(&.{"get-text"}));
    try t.expectError(error.MissingText, parseArgs(&.{ "send-text", "-t", "s1" }));
    // No command at all is an error (non-zero exit), like an unknown command —
    // only an explicit help request prints usage and exits 0.
    try t.expectError(error.NoCommand, parseArgs(&.{}));
    try t.expectEqual(Action.help, try parseArgs(&.{"help"}));
    try t.expectEqual(Action.help, try parseArgs(&.{"-h"}));
    try t.expectEqual(Action.help, try parseArgs(&.{"--help"}));
    try t.expectEqual(Action.version, try parseArgs(&.{"version"}));
    try t.expectEqual(Action.version, try parseArgs(&.{"--version"}));
    // Unknown command is an error (non-zero exit), not silent help.
    try t.expectError(error.UnknownCommand, parseArgs(&.{"bogus"}));
}

test "parseArgs maps ui-state to its no-arg action" {
    try t.expectEqual(Action.ui_state, try parseArgs(&.{"ui-state"}));
}

test "run targets, submit switch, label rejection and waits" {
    const run = (try parseArgs(&.{ "run", "--label", "tests", "--split=below", "--", "make", "test" })).spawn;
    try t.expect(run.run);
    try t.expectEqualStrings("tests", run.label.slice());
    try t.expectEqual(.down, run.split);
    try t.expectEqualStrings("test", run.command[1]);
    try t.expectError(error.InvalidLabel, parseArgs(&.{ "run", "--label=00000000000000ff", "--", "true" }));
    try t.expectError(error.InvalidLabel, parseArgs(&.{ "label", "-t", "foo", "bad/name" }));
    try t.expectError(error.MissingCommand, parseArgs(&.{ "run", "--label", "x" }));
    try t.expectEqualStrings("tests", (try parseArgs(&.{ "wait", "tests" })).wait.id);
    try t.expectEqual(3000, (try parseArgs(&.{ "wait", "-t", "tests", "--timeout", "3" })).wait.timeout_ms.?);
    try t.expect((try parseArgs(&.{ "send-text", "--submit", "-t", "tests", "hello" })).send_text.submit);
    try t.expect(!(try parseArgs(&.{ "send-text", "-t", "tests", "--", "--submit" })).send_text.submit);
    try t.expectEqual(Action.events, try parseArgs(&.{ "events", "--json" }));
}

test "parseArgs spawn: cwd + command tail after --" {
    const a = try parseArgs(&.{ "spawn", "--cwd", "F:\\proj", "--", "claude", "-r", "abc" });
    try t.expectEqualStrings("F:\\proj", a.spawn.cwd);
    try t.expectEqual(@as(usize, 3), a.spawn.command.len);
    try t.expectEqualStrings("claude", a.spawn.command[0]);
    try t.expectEqualStrings("abc", a.spawn.command[2]);
    try t.expectEqualStrings("", a.spawn.kind);
    try t.expectEqual(protocol.SpawnSplit.none, a.spawn.split);
    try t.expect(!a.spawn.wait_ready);
}

test "parseArgs spawn: --kind / --split / --wait-ready" {
    const a = try parseArgs(&.{ "spawn", "--kind", "codex", "--split", "right", "--wait-ready", "--timeout", "45", "--", "-m", "gpt-5.4" });
    try t.expectEqualStrings("codex", a.spawn.kind);
    try t.expectEqual(protocol.SpawnSplit.right, a.spawn.split);
    try t.expect(a.spawn.wait_ready);
    try t.expectEqual(@as(u32, 45_000), a.spawn.timeout_ms);
    try t.expectEqualStrings("-m", a.spawn.command[0]);
    const r = resolveKind("codex").?;
    try t.expectEqualStrings("codex", r.executable);
    try t.expectEqualStrings("codex", r.label);
    // Aliases resolve to the canonical label and launcher.
    const c = resolveKind("claude").?;
    try t.expectEqual(AgentApp.claude_code, c.app);
    try t.expectEqualStrings("claude", c.executable);
    try t.expectEqualStrings("claude_code", c.label);
    try t.expectEqualStrings("cursor-agent", resolveKind("cursor").?.executable);

    try t.expectError(error.UnknownKind, parseArgs(&.{ "spawn", "--kind", "vim" }));
    try t.expectError(error.InvalidSplit, parseArgs(&.{ "spawn", "--split", "left" }));
    try t.expectError(error.WaitReadyNeedsKind, parseArgs(&.{ "spawn", "--wait-ready" }));
    const d = try parseArgs(&.{ "spawn", "--kind", "codex" });
    try t.expectEqual(default_ready_timeout_ms, d.spawn.timeout_ms);
}

test "parseArgs close names exactly one target" {
    const c = try parseArgs(&.{ "close", "-t", "tests" });
    try t.expectEqualStrings("tests", c.close.id);
    try t.expect(takesRemote(c));
    try t.expectError(error.MissingTarget, parseArgs(&.{"close"}));
    try t.expectError(error.MissingTarget, parseArgs(&.{ "close", "tests" }));
    try t.expectError(error.UnexpectedArgument, parseArgs(&.{ "close", "-t", "a", "b" }));
}

test "parseArgs wait-for: --regex and --lines" {
    const w = try parseArgs(&.{ "wait-for", "-t", "s1", "--regex", "--lines", "80", "passed|failed" });
    try t.expectEqualStrings("passed|failed", w.wait_for.pattern);
    try t.expect(w.wait_for.regex);
    try t.expectEqual(@as(?u32, 80), w.wait_for.lines);
}

test "parseArgs agent-state / wait-agent / prompt" {
    const s = try parseArgs(&.{ "agent-state", "-t", "s1" });
    try t.expectEqualStrings("s1", s.agent_state.id);

    const w = try parseArgs(&.{ "wait-agent", "-t", "s1" });
    try t.expect(w.wait_agent.until.contains(.idle));
    try t.expect(w.wait_agent.until.contains(.done));
    try t.expect(w.wait_agent.until.contains(.waiting_approval));
    try t.expect(!w.wait_agent.until.contains(.running));
    try t.expectEqual(default_wait_timeout_ms, w.wait_agent.timeout_ms);

    const wb = try parseArgs(&.{ "wait-agent", "-t", "s1", "--until", "blocked", "--until", "done", "--timeout", "2" });
    try t.expect(wb.wait_agent.until.contains(.waiting_approval));
    try t.expect(wb.wait_agent.until.contains(.needs_input));
    try t.expect(wb.wait_agent.until.contains(.done));
    try t.expect(!wb.wait_agent.until.contains(.idle));
    try t.expectEqual(@as(u32, 2000), wb.wait_agent.timeout_ms);
    try t.expectError(error.UnknownState, parseArgs(&.{ "wait-agent", "-t", "s1", "--until", "sleepy" }));

    const p = try parseArgs(&.{ "prompt", "-t", "s1", "Review the diff", "--wait", "--until", "run" });
    try t.expectEqualStrings("Review the diff", p.prompt.text);
    try t.expect(p.prompt.wait);
    try t.expect(p.prompt.until.contains(.running));
    try t.expect(!p.prompt.until.contains(.idle));
    const pn = try parseArgs(&.{ "prompt", "-t", "s1", "hello" });
    try t.expect(!pn.prompt.wait);
    try t.expect(pn.prompt.until.contains(.idle));
    try t.expectError(error.UntilNeedsWait, parseArgs(&.{ "prompt", "-t", "s1", "hello", "--until", "done" }));
    try t.expectError(error.MissingText, parseArgs(&.{ "prompt", "-t", "s1", "--wait" }));
}

test "waitMatchText: substring, regex per line, and last-N-lines scope" {
    try t.expect(try waitMatchText(t.allocator, "a\nb\ntest result: ok\n", "result:", false, null));
    try t.expect(try waitMatchText(t.allocator, "a\n12 passed\n", "^\\d+ (passed|failed)$", true, null));
    try t.expect(!try waitMatchText(t.allocator, "a\n12 passed\n", "^passed$", true, null));
    try t.expect(try waitMatchText(t.allocator, "old passed\nnew\n", "passed", false, null));
    try t.expect(!try waitMatchText(t.allocator, "old passed\nnew\n", "passed", false, 1));
    try t.expectError(error.UnterminatedClass, waitMatchText(t.allocator, "x", "[", true, null));
    try t.expectEqualStrings("b\nc", lastLines("a\nb\nc", 2));
    try t.expectEqualStrings("c\n", lastLines("a\nb\nc\n", 1));
    try t.expectEqualStrings("a\nb", lastLines("a\nb", 9));
    try t.expectEqualStrings("", lastLines("a\nb", 0));
}

test "parseArgs run/spawn: --persist needs a command and is not for --kind" {
    try t.expect((try parseArgs(&.{ "run", "--persist", "--", "make" })).spawn.persist);
    try t.expect((try parseArgs(&.{ "spawn", "--persist", "--", "make" })).spawn.persist);
    // After `--` it belongs to the command.
    try t.expect(!(try parseArgs(&.{ "run", "--", "make", "--persist" })).spawn.persist);
    try t.expectError(error.MissingCommand, parseArgs(&.{ "spawn", "--persist" }));
    try t.expectError(error.PersistNotForKind, parseArgs(&.{ "spawn", "--persist", "--kind", "codex" }));
}

test "parseArgs spawn: bare (no cwd, no command) is a plain shell tab" {
    const a = try parseArgs(&.{"spawn"});
    try t.expectEqualStrings("", a.spawn.cwd);
    try t.expectEqual(@as(usize, 0), a.spawn.command.len);
}

test "parseArgs: large --timeout does not overflow u32 (clamps)" {
    const w = try parseArgs(&.{ "wait-for", "-t", "s1", "done", "--timeout", "5000000" });
    try t.expectEqual(@as(u32, std.math.maxInt(u32)), w.wait_for.timeout_ms); // 5_000_000 * 1000 clamped
    // An out-of-u32 seconds value is a clean parse error, not a crash.
    try t.expectError(error.Overflow, parseArgs(&.{ "wait-for", "-t", "s1", "done", "--timeout", "99999999999" }));
}

test "parseArgs send-keys: key list after flags, validated up front" {
    const k = try parseArgs(&.{ "send-keys", "-t", "s1", "esc", "ctrl+c", "Enter" });
    try t.expectEqualStrings("s1", k.send_keys.id);
    try t.expectEqual(@as(usize, 3), k.send_keys.keys.len);
    try t.expectEqualStrings("ctrl+c", k.send_keys.keys[1]);
    // `--` ends options so a key spelled like a flag (none exist today, but
    // `-t` as a chord part could) is still taken verbatim.
    const dd = try parseArgs(&.{ "send-keys", "-t", "s1", "--", "up", "down" });
    try t.expectEqual(@as(usize, 2), dd.send_keys.keys.len);
    try t.expectEqualStrings("up", dd.send_keys.keys[0]);
    // Flags after the list are key names, and fail as such.
    try t.expectError(error.UnknownKey, parseArgs(&.{ "send-keys", "esc", "-t", "s1" }));
    try t.expectError(error.UnknownKey, parseArgs(&.{ "send-keys", "-t", "s1", "esc", "hyper+q" }));
    try t.expectError(error.MissingKeys, parseArgs(&.{ "send-keys", "-t", "s1" }));
    try t.expectError(error.MissingTarget, parseArgs(&.{ "send-keys", "esc" }));
}

test "parseArgs: -- lets a body equal to a reserved flag through" {
    const s = try parseArgs(&.{ "send-text", "-t", "s1", "--", "--timeout" });
    try t.expectEqualStrings("s1", s.send_text.id);
    try t.expectEqualStrings("--timeout", s.send_text.data);
}

test "splitRemote takes --remote out wherever it stands before --" {
    {
        const split = try splitRemote(t.allocator, &.{ "--remote", "ws-a", "get-text", "-t", "s1", "--recent", "5" });
        defer t.allocator.free(split.rest);
        try t.expectEqualStrings("ws-a", split.remote);
        const a = try parseArgs(split.rest);
        try t.expectEqualStrings("s1", a.get_text.id);
        try t.expectEqual(@as(?u32, 5), a.get_text.recent);
    }
    {
        // After the command, between its own flags: the text is not mistaken
        // for the device, nor the device for the text.
        const split = try splitRemote(t.allocator, &.{ "send-text", "-t", "s1", "--remote", "ws-a", "ls\\n" });
        defer t.allocator.free(split.rest);
        try t.expectEqualStrings("ws-a", split.remote);
        const a = try parseArgs(split.rest);
        try t.expectEqualStrings("s1", a.send_text.id);
        try t.expectEqualStrings("ls\\n", a.send_text.data);
    }
    {
        const split = try splitRemote(t.allocator, &.{"panes"});
        defer t.allocator.free(split.rest);
        try t.expectEqualStrings("", split.remote);
        try t.expectEqual(@as(usize, 1), split.rest.len);
    }
}

test "splitRemote leaves everything after -- alone" {
    {
        // A program of one's own that has a --remote flag.
        const split = try splitRemote(t.allocator, &.{ "--remote", "ws-a", "spawn", "--", "ssh", "--remote", "x" });
        defer t.allocator.free(split.rest);
        try t.expectEqualStrings("ws-a", split.remote);
        const a = try parseArgs(split.rest);
        try t.expectEqual(@as(usize, 3), a.spawn.command.len);
        try t.expectEqualStrings("--remote", a.spawn.command[1]);
    }
    {
        // The literal text "--remote", sent to a local terminal.
        const split = try splitRemote(t.allocator, &.{ "send-text", "-t", "s1", "--", "--remote" });
        defer t.allocator.free(split.rest);
        try t.expectEqualStrings("", split.remote);
        const a = try parseArgs(split.rest);
        try t.expectEqualStrings("--remote", a.send_text.data);
    }
}

test "splitRemote refuses a missing, empty, overlong or repeated device" {
    try t.expectError(error.MissingFlagValue, splitRemote(t.allocator, &.{ "panes", "--remote" }));
    // Never swallow the `--` (and with it the text) as the device name.
    try t.expectError(error.MissingFlagValue, splitRemote(t.allocator, &.{ "send-text", "-t", "s1", "--remote", "--", "rm -rf x" }));
    try t.expectError(error.InvalidRemote, splitRemote(t.allocator, &.{ "--remote", "", "panes" }));
    const overlong: [max_remote_name_len + 1]u8 = @splat('x');
    try t.expectError(error.InvalidRemote, splitRemote(t.allocator, &.{ "--remote", &overlong, "panes" }));
    try t.expectError(error.DuplicateRemote, splitRemote(t.allocator, &.{ "--remote", "a", "--remote", "b", "panes" }));
}

test "splitRemote also takes the name after an equals sign" {
    const split = try splitRemote(t.allocator, &.{ "get-text", "--remote=ws-a", "-t", "s1" });
    defer t.allocator.free(split.rest);
    try t.expectEqualStrings("ws-a", split.remote);
    try t.expectEqual(@as(usize, 3), split.rest.len);

    // An empty name is an error, never "this machine".
    try t.expectError(error.InvalidRemote, splitRemote(t.allocator, &.{ "panes", "--remote=" }));
    try t.expectError(error.DuplicateRemote, splitRemote(t.allocator, &.{ "panes", "--remote=a", "--remote", "b" }));
    // After `--` it belongs to the child.
    const child = try splitRemote(t.allocator, &.{ "run", "--", "tool", "--remote=x" });
    defer t.allocator.free(child.rest);
    try t.expectEqualStrings("", child.remote);
    try t.expectEqual(@as(usize, 4), child.rest.len);
}

test "commands about this machine do not take a remote device" {
    for ([_][]const []const u8{
        &.{"remotes"},
        &.{ "events", "--json" },
        &.{ "skill", "status" },
        &.{ "host", "status" },
        &.{ "pair", "laptop" },
        &.{ "add", "ws" },
    }) |args| try t.expect(!takesRemote(try parseArgs(args)));
    for ([_][]const []const u8{
        &.{"panes"},
        &.{ "run", "--", "make" },
        &.{ "wait", "tests" },
        &.{ "label", "-t", "tests", "unit" },
    }) |args| try t.expect(takesRemote(try parseArgs(args)));
}

test "parseArgs maps remotes to its no-arg action" {
    try t.expect((try parseArgs(&.{"remotes"})) == .remotes);
}

test "an until set goes to state labels and back" {
    var buf: [UntilSet.max_labels][]const u8 = undefined;
    for ([_]UntilSet{
        UntilSet.ready,
        UntilSet.blocked,
        (UntilSet{}).with(.running),
        (UntilSet{}).with(.none).with(.halted).with(.failed),
        UntilSet{},
    }) |set| {
        const list = set.labels(&buf);
        try std.testing.expectEqual(@as(usize, @popCount(set.bits)), list.len);
        try std.testing.expectEqual(set.bits, UntilSet.fromLabels(list).?.bits);
    }
    const ready = UntilSet.ready.labels(&buf);
    try std.testing.expectEqual(@as(usize, 4), ready.len);
    try std.testing.expectEqualStrings("idle", ready[0]);
    try std.testing.expectEqualStrings("done", ready[3]);

    // Every state at once fits the buffer.
    var all = UntilSet{};
    inline for (@typeInfo(AgentState).@"enum".field_names) |field_name| all = all.with(@field(AgentState, field_name));
    try std.testing.expectEqual(UntilSet.max_labels, all.labels(&buf).len);
}

test "an until list with a label this build does not know is no set" {
    try std.testing.expect(UntilSet.fromLabels(&.{ "idle", "pondering" }) == null);
    // The CLI's shorthands are not wire labels.
    try std.testing.expect(UntilSet.fromLabels(&.{"ready"}) == null);
    try std.testing.expectEqual(@as(u16, 0), UntilSet.fromLabels(&.{}).?.bits);
}

test "an agent-state result is read into app, state and confidence" {
    const a = std.testing.allocator;
    const full = try parseAgentReading(a, "{\"agentApp\":\"codex\",\"agentState\":\"running\",\"agentBadge\":\"run\",\"agentConfidence\":80}");
    try std.testing.expectEqual(AgentApp.codex, full.app);
    try std.testing.expectEqual(AgentState.running, full.state);
    try std.testing.expectEqual(@as(u8, 80), full.confidence);

    const bare = try parseAgentReading(a, "{}");
    try std.testing.expectEqual(AgentApp.none, bare.app);
    try std.testing.expectEqual(AgentState.none, bare.state);
    try std.testing.expectEqual(@as(u8, 0), bare.confidence);

    const odd = try parseAgentReading(a, "{\"agentApp\":7,\"agentState\":\"pondering\",\"agentConfidence\":9000}");
    try std.testing.expectEqual(AgentApp.none, odd.app);
    try std.testing.expectEqual(AgentState.none, odd.state);
    try std.testing.expectEqual(@as(u8, 255), odd.confidence);

    try std.testing.expectError(error.MalformedResponse, parseAgentReading(a, "[]"));
    try std.testing.expect(std.meta.isError(parseAgentReading(a, "not json")));
}

test "a reading satisfies a wait by state, and by agent when one is asked for" {
    const idle_codex: AgentReading = .{ .app = .codex, .state = .idle, .confidence = 0 };
    try std.testing.expect(idle_codex.satisfies(UntilSet.ready, null));
    try std.testing.expect(idle_codex.satisfies(UntilSet.ready, .codex));
    try std.testing.expect(!idle_codex.satisfies(UntilSet.ready, .claude_code));
    try std.testing.expect(!idle_codex.satisfies((UntilSet{}).with(.running), null));
    try std.testing.expect(!idle_codex.satisfies((UntilSet{}).with(.running), .codex));
    // A shell before the agent has started: ready-looking, but not the agent.
    const shell: AgentReading = .{ .app = .none, .state = .idle, .confidence = 0 };
    try std.testing.expect(!shell.satisfies(UntilSet.ready, .codex));
}

test "a wait on this instance polls at its own interval and never asks to be held" {
    const local: WaitPacing = .{ .remote = false };
    try std.testing.expectEqual(@as(u32, 0), local.holdMs(60_000));
    try std.testing.expectEqual(@as(u32, 0), local.holdMs(0));
    try std.testing.expectEqual(@as(u64, 100), local.pauseMs(100, 0));
    try std.testing.expectEqual(@as(u64, 100), local.pauseMs(100, 5000));
    try std.testing.expectEqual(@as(u64, 500), local.pauseMs(500, 499));
}

test "a wait on a paired device is held a round at a time, never past what is left" {
    const remote: WaitPacing = .{ .remote = true };
    // A round is as long as a device will hold a request, and no longer.
    try std.testing.expectEqual(@as(u32, 25_000), WaitPacing.remote_hold_ms);
    try std.testing.expectEqual(protocol.max_wait_ms, WaitPacing.remote_hold_ms);
    try std.testing.expectEqual(@as(u32, 25_000), remote.holdMs(60_000));
    try std.testing.expectEqual(@as(u32, 25_000), remote.holdMs(25_000));
    try std.testing.expectEqual(@as(u32, 24_999), remote.holdMs(24_999));
    try std.testing.expectEqual(@as(u32, 1), remote.holdMs(1));
    try std.testing.expectEqual(@as(u32, 0), remote.holdMs(0));
    try std.testing.expectEqual(@as(u32, 0), remote.holdMs(-250));
}

test "after a round the device held there is no pause; after one it did not, the rest of a second" {
    const remote: WaitPacing = .{ .remote = true };
    try std.testing.expectEqual(@as(u64, 0), remote.pauseMs(100, 25_000));
    try std.testing.expectEqual(@as(u64, 0), remote.pauseMs(100, 1000));
    try std.testing.expectEqual(@as(u64, 1), remote.pauseMs(100, 999));
    try std.testing.expectEqual(@as(u64, 960), remote.pauseMs(100, 40));
    try std.testing.expectEqual(@as(u64, 1000), remote.pauseMs(100, 0));
    // A clock that went backwards does not turn into a huge sleep.
    try std.testing.expectEqual(@as(u64, 1000), remote.pauseMs(500, -30));
    // A local interval longer than a second is kept.
    try std.testing.expectEqual(@as(u64, 1500), remote.pauseMs(2000, 500));
}
