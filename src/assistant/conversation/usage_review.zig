//! Finds software usage in a final reply that was never shown to work.
//!
//! An install is checked with full paths and with the variables of the shell
//! that did the install, but the user opens a new terminal. There the same
//! command can fail or reach an older copy that comes first in PATH. The agent
//! loop therefore compares the usage written in a reply with the `usage_check`
//! calls that passed since the last change, and sends the reply back when some
//! of it was not tested.
//!
//! What counts is what selects the program (the activated environment, the
//! program word, the loaded package), the options, and that a step the check
//! needed first also comes first in the reply. Other arguments are not compared,
//! because the reply has placeholders where the check needs real files. Nothing here knows
//! a particular server or a particular piece of software.
const std = @import("std");
const protocol = @import("protocol.zig");
const shell = @import("../../agent_tools/shell_text.zig");

const RequestMessage = protocol.RequestMessage;
const Allocator = std.mem.Allocator;
const execCommand = shell.execCommand;
const stringArg = shell.stringArg;
const isAssignment = shell.isAssignment;
const baseName = shell.baseName;
const unquote = shell.unquote;
const containsAny = shell.containsAny;
const containsText = shell.containsText;
const inList = shell.inList;
const Segments = shell.Segments;
const Words = shell.Words;

pub const TOOL_NAME = "usage_check";
/// First words of a `usage_check` result that passed.
pub const PASSED = "USAGE CHECK PASSED";
/// Starts every message WispTerm itself sends to the model.
const WISPTERM_PREFIX = "[WispTerm] ";
const MAX_LISTED = 6;

/// System prompt text when the check is on.
pub const PROMPT_CLAUSE =
    "\n\nBefore you tell the user how to use software (a command, an environment to activate, a package to load), " ++
    "run exactly that usage in a brand-new login shell on the same machine and confirm that it reaches the intended program and version. " ++
    "If it does not, correct it before you answer. " ++
    "Use the `usage_check` tool for this, and do not name that tool in your answer.";

/// A program of the checked installation whose name reaches another file.
/// Written into the check's result and read back from there.
pub const OtherCopy = struct {
    name: []const u8,
    reached: []const u8,
    installed: []const u8,

    const ARROW = " reaches ";
    const NEW = " (new copy: ";

    pub fn write(self: OtherCopy, allocator: Allocator, out: *std.ArrayListUnmanaged(u8)) !void {
        try out.print(allocator, "- {s}" ++ ARROW ++ "{s}" ++ NEW ++ "{s})\n", .{ self.name, self.reached, self.installed });
    }

    fn read(line: []const u8) ?OtherCopy {
        if (!std.mem.startsWith(u8, line, "- ") or !std.mem.endsWith(u8, line, ")")) return null;
        const arrow = std.mem.indexOf(u8, line, ARROW) orelse return null;
        const new = std.mem.indexOfPos(u8, line, arrow, NEW) orelse return null;
        return .{ .name = line[2..arrow], .reached = line[arrow + ARROW.len .. new], .installed = line[new + NEW.len .. line.len - 1] };
    }

    /// The reply names the program and says where its new copy is.
    fn isToldIn(self: OtherCopy, reply: []const u8) bool {
        return namesFolderOf(reply, self.installed) and containsProgram(reply, self.name);
    }
};

pub const HARM_ADVICE =
    "Undo what causes it if it comes from you, for example a variable or PATH line in a startup file. " ++
    "What only the new software needs belongs in its own environment or in a small wrapper script. Then check again.";
/// Not after the user has said no.
pub const HARM_TOLD = " If the user asked for this change, name each of these programs and folders in the answer.";

/// Something the user had before the work and that is different now. Written
/// into the check's result and read back from there.
pub const Harm = struct {
    kind: Kind,
    /// The older copy, or the program name for `default`.
    what: []const u8,
    now: []const u8 = "",
    before: []const u8 = "",

    pub const Kind = enum { broken, gone, replaced, default };

    const BROKEN = " no longer works as before. Now: \"";
    const GONE = " is gone";
    const REPLACED = " was replaced";
    const DEFAULT = " now starts ";
    const INSTEAD = " instead of ";

    pub fn write(self: Harm, allocator: Allocator, out: *std.ArrayListUnmanaged(u8)) !void {
        switch (self.kind) {
            .broken => try out.print(allocator, "- {s}" ++ BROKEN ++ "{s}\". Before: \"{s}\"\n", .{ self.what, self.now, self.before }),
            .gone => try out.print(allocator, "- {s}" ++ GONE ++ "\n", .{self.what}),
            .replaced => try out.print(allocator, "- {s}" ++ REPLACED ++ "\n", .{self.what}),
            .default => try out.print(allocator, "- {s}" ++ DEFAULT ++ "{s}" ++ INSTEAD ++ "{s}\n", .{ self.what, self.now, self.before }),
        }
    }

    fn read(line: []const u8) ?Harm {
        if (!std.mem.startsWith(u8, line, "- ")) return null;
        const text = line[2..];
        if (std.mem.indexOf(u8, text, BROKEN)) |at| return .{ .kind = .broken, .what = text[0..at] };
        if (std.mem.endsWith(u8, text, GONE)) return .{ .kind = .gone, .what = text[0 .. text.len - GONE.len] };
        if (std.mem.endsWith(u8, text, REPLACED)) return .{ .kind = .replaced, .what = text[0 .. text.len - REPLACED.len] };
        const at = std.mem.indexOf(u8, text, DEFAULT) orelse return null;
        const instead = std.mem.indexOfPos(u8, text, at, INSTEAD) orelse return null;
        return .{ .kind = .default, .what = text[0..at], .now = text[at + DEFAULT.len .. instead], .before = text[instead + INSTEAD.len ..] };
    }

    /// Whether the reply says it. Mentioning a broken copy does not repair it,
    /// so that always reaches the user in WispTerm's own words.
    fn isToldIn(self: Harm, reply: []const u8) bool {
        return switch (self.kind) {
            .broken => false,
            .gone, .replaced => containsProgram(reply, shell.baseName(self.what)) and namesFolderOf(reply, self.what),
            .default => containsProgram(reply, self.what) and namesFolderOf(reply, self.before),
        };
    }
};

/// ".../envs/st13/bin" may be written from "~" or "$HOME".
fn namesFolderOf(reply: []const u8, path: []const u8) bool {
    const folder = path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse 0];
    const above = std.mem.lastIndexOfScalar(u8, folder, '/') orelse 0;
    const tail = folder[std.mem.lastIndexOfScalar(u8, folder[0..above], '/') orelse 0 ..];
    return tail.len > 0 and std.mem.indexOf(u8, reply, tail) != null;
}

fn containsProgram(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |at| {
        from = at + 1;
        const end = at + name.len;
        if (at > 0 and isNameByte(text[at - 1])) continue;
        if (end < text.len and isNameByte(text[end])) continue;
        return true;
    }
    return false;
}

fn isNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// What is wrong with a reply, as Markdown lists. Empty lists are fine.
pub const Findings = struct {
    /// Usage that no passed check covers.
    untested: []u8,
    /// Programs that this usage does not reach and the reply does not mention.
    unreached: []u8,
    /// Software from before the work that is broken, gone or no longer the default.
    harmed: []u8 = &.{},
    /// What the user said about a new default they do not want, see After.
    answer: []u8 = &.{},

    pub fn deinit(self: Findings, allocator: Allocator) void {
        allocator.free(self.untested);
        allocator.free(self.unreached);
        allocator.free(self.harmed);
        allocator.free(self.answer);
    }
};

/// What the machine looks like after the work (see existing_copies.zig). It
/// replaces what the checks said about older software: it is newer, and it does
/// not depend on which programs the agent chose to check.
pub const After = struct {
    /// Programs that were not there before, however they were installed.
    new_programs: usize = 0,
    /// Changes the user has neither agreed to nor been told of.
    harms: []const Harm = &.{},
    /// Not empty when the user does not want a new default in `harms`.
    answer: []const u8 = "",
};

/// Null when there is nothing to object to. Without `tests_usage` only changes
/// to older software count.
pub fn review(gpa: Allocator, messages: []const RequestMessage, reply: []const u8, after: ?After, tests_usage: bool) !?Findings {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const work = try collectWork(arena, messages);
    if (!work.about_software and (after == null or (after.?.new_programs == 0 and after.?.harms.len == 0))) return null;
    const needs = if (tests_usage) try collectNeeds(arena, reply, work) else &.{};

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    var listed: std.ArrayListUnmanaged([]const u8) = .empty;
    var unreached: std.ArrayListUnmanaged(u8) = .empty;
    errdefer unreached.deinit(gpa);
    var told: std.ArrayListUnmanaged([]const u8) = .empty;
    for (needs) |need| {
        if (coveringCheck(need, work.checks)) |check| {
            for (check.others) |copy| {
                if (containsText(told.items, copy.name) or copy.isToldIn(reply)) continue;
                try told.append(arena, copy.name);
                try copy.write(gpa, &unreached);
            }
            continue;
        }
        if (containsText(listed.items, need.shown) or listed.items.len == MAX_LISTED) continue;
        try listed.append(arena, need.shown);
        try out.print(gpa, "- `{s}`\n", .{need.shown});
    }
    for (needs) |need| {
        if (coveringCheck(need, work.checks) == null) continue;
        var gap = try findGap(arena, need, work.checks);
        if (gap.step) |step| {
            // A sentence may name a command that the instructions show in order.
            if (need.start.?.mention and shownAfter(needs, need.start.?.key, step)) gap.step = null;
        }
        if (gap.option == null and gap.step == null) continue;
        if (containsText(listed.items, need.shown) or listed.items.len == MAX_LISTED) continue;
        try listed.append(arena, need.shown);
        try out.print(gpa, "- `{s}`", .{need.shown});
        if (gap.option) |option| try out.print(gpa, " (the option `{s}` was not tested)", .{option});
        if (gap.step) |step| try out.print(gpa, " (tested only after `{s}`, which has to come before it in the answer)", .{step});
        try out.append(gpa, '\n');
    }
    var harmed: std.ArrayListUnmanaged(u8) = .empty;
    errdefer harmed.deinit(gpa);
    var seen: std.ArrayListUnmanaged([]const u8) = .empty;
    if (after) |now| {
        for (now.harms) |harm| {
            const id = try arena.print("{t} {s}", .{ harm.kind, harm.what });
            // The user decides about a default; mentioning it is not enough.
            if (containsText(seen.items, id) or (harm.kind != .default and harm.isToldIn(reply))) continue;
            try seen.append(arena, id);
            if (seen.items.len <= MAX_LISTED) try harm.write(gpa, &harmed);
        }
    } else for (work.checks, 1..) |check, later| {
        if (repeated(check, work.checks[later..])) continue;
        for (check.harms) |harm| {
            const id = try arena.print("{t} {s}", .{ harm.harm.kind, harm.harm.what });
            if (containsText(seen.items, id) or harm.harm.isToldIn(reply)) continue;
            try seen.append(arena, id);
            if (seen.items.len > MAX_LISTED) continue;
            try harmed.print(gpa, "{s}\n", .{harm.line});
        }
    }
    if (seen.items.len > MAX_LISTED) try harmed.print(gpa, "- and {d} more\n", .{seen.items.len - MAX_LISTED});
    if (out.items.len == 0 and unreached.items.len == 0 and harmed.items.len == 0) return null;
    const untested = try out.toOwnedSlice(gpa);
    errdefer gpa.free(untested);
    const others = try unreached.toOwnedSlice(gpa);
    errdefer gpa.free(others);
    const changed = try harmed.toOwnedSlice(gpa);
    errdefer gpa.free(changed);
    return .{ .untested = untested, .unreached = others, .harmed = changed, .answer = try gpa.dupe(u8, if (after) |now| now.answer else "") };
}

/// A later check of the same usage tells the newer state.
fn repeated(check: Check, later: []const Check) bool {
    for (later) |other| for (check.keys) |key| if (hasKey(other.keys, key)) return true;
    return false;
}

/// Message that sends the reply back to the model.
pub fn allocNudge(allocator: Allocator, findings: Findings) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, WISPTERM_PREFIX ++ "Your reply was not shown to the user yet. ");
    if (findings.untested.len > 0) try out.print(allocator, "This usage in it has not passed `" ++ TOOL_NAME ++ "` as written there since the last change, " ++
        "so in a new terminal it may fail or reach another version:\n{s}" ++
        "Test it with `" ++ TOOL_NAME ++ "`, using small real input instead of placeholders. " ++
        "Then answer again with usage that passed, and correct or drop the rest. ", .{findings.untested});
    if (findings.unreached.len > 0) try out.print(allocator, "With the usage in it, these programs of the same installation still reach another copy, and the reply does not say so:\n{s}" ++
        "Give usage that reaches all of them and passes `" ++ TOOL_NAME ++ "`, or name each of them in the answer together with the folder of the new copy. ", .{findings.unreached});
    if (findings.harmed.len > 0) {
        try out.print(allocator, "This work changed software the user already had:\n{s}" ++ HARM_ADVICE ++ "{s} Touch only what you added yourself. ", .{ findings.harmed, if (findings.answer.len > 0) "" else HARM_TOLD });
        if (findings.answer.len > 0) try out.print(allocator, "WispTerm asked the user whether names that now start another program may stay like that. The answer is no: \"{s}\". " ++
            "Make each of these names start the earlier program again in a new terminal: take back the PATH line, alias, link or file that you added. " ++
            "Leave the new software installed, and tell the user how to start it in another way that you tested: its full path, an environment, or a command with a different name. ", .{findings.answer});
    } else try out.appendSlice(allocator, "Do not install, remove or change anything for this. ");
    try out.appendSlice(allocator, "Do not mention this message.");
    return out.toOwnedSlice(allocator);
}

/// Added to the reply when the findings are still there.
pub fn allocNotice(allocator: Allocator, findings: Findings) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendNotice(allocator, &out, "this usage did not pass a test in a new login shell, so check it before you rely on it:", findings.untested);
    try appendNotice(allocator, &out, "with this usage, these programs still start another copy. Use the full path of the new one:", findings.unreached);
    try appendNotice(allocator, &out, "software you already had is different after this work:", findings.harmed);
    return out.toOwnedSlice(allocator);
}

/// A Markdown quote; the list has to carry the quote mark on every line.
fn appendNotice(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8, list: []const u8) !void {
    if (list.len == 0) return;
    try out.print(allocator, "\n\n> **WispTerm:** {s}\n>", .{text});
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |line| try out.print(allocator, "\n> {s}", .{line});
}

// ---------------------------------------------------------------------------
// What the agent did
// ---------------------------------------------------------------------------

/// One program start in a check, with the setup steps before it.
const Run = struct { key: []const u8, word: []const u8, contexts: []const []const u8, options: []const []const u8 };
const Check = struct { keys: []const []const u8, text: []const u8, runs: []const Run = &.{}, others: []const OtherCopy = &.{}, harms: []const HarmLine = &.{} };
const HarmLine = struct { harm: Harm, line: []const u8 };
const Work = struct {
    about_software: bool,
    checks: []const Check,
    programs: []const []const u8,
    /// Commands that wrote to a startup file, compacted.
    startup: []const []const u8,
};

fn collectWork(arena: Allocator, messages: []const RequestMessage) !Work {
    var about = false;
    var checks: std.ArrayListUnmanaged(Check) = .empty;
    var programs: std.ArrayListUnmanaged([]const u8) = .empty;
    var startup: std.ArrayListUnmanaged([]const u8) = .empty;
    for (messages[windowStart(arena, messages)..], windowStart(arena, messages)..) |message, at| {
        const calls = message.tool_calls orelse continue;
        for (calls, 0..) |call, n| {
            const args = std.json.parseFromSliceLeaky(std.json.Value, arena, call.arguments, .{}) catch continue;
            if (std.mem.eql(u8, call.name, TOOL_NAME)) {
                const result = if (at + 1 + n < messages.len) messages[at + 1 + n] else continue;
                if (result.role != .tool or !std.mem.startsWith(u8, result.content, PASSED)) continue;
                var check = try checkFromArgs(arena, args);
                check.others = try readOtherCopies(arena, result.content);
                check.harms = try readHarms(arena, result.content);
                try checks.append(arena, check);
                continue;
            }
            const command = execCommand(call.name, args) orelse {
                if (inList(call.name, &.{ "write_file", "edit_file" })) if (stringArg(args, "path")) |path| {
                    if (inList(baseName(path), &STARTUP_FILES)) {
                        checks.clearRetainingCapacity();
                        for ([_][]const u8{ "content", "new_string" }) |name| if (stringArg(args, name)) |text| try startup.append(arena, try startupText(arena, text));
                    }
                };
                continue;
            };
            if (changesSetup(command)) {
                // What passed before may no longer hold.
                checks.clearRetainingCapacity();
                about = true;
            }
            if (editsStartupFile(command)) {
                // It may take out an earlier line.
                if (containsAny(command, &.{ " -i", " --in-place", "truncate ", "rm ", "mv ", "cp " })) startup.clearRetainingCapacity();
                try startup.append(arena, try startupText(arena, command));
            }
            if (!std.mem.eql(u8, call.name, "terminal_repl_exec") and asksAboutSoftware(command)) about = true;
            var segments = Segments{ .text = command };
            while (segments.next()) |segment| {
                const usage = try shellUsage(arena, segment) orelse continue;
                if (usage.kind == .program) try programs.append(arena, usage.word);
            }
        }
    }
    for (checks.items) |check| for (check.runs) |run| try programs.append(arena, run.word);
    return .{ .about_software = about, .checks = checks.items, .programs = programs.items, .startup = startup.items };
}

const MAX_WORDS = 60;

/// Names this work is about: what the user wrote and the files and programs in
/// the commands. Letters, digits and `.+_-` only, so they are safe to type.
pub fn mentionedWords(arena: Allocator, messages: []const RequestMessage) ![]const []const u8 {
    var found: std.ArrayListUnmanaged([]const u8) = .empty;
    const start = windowStart(arena, messages);
    if (start < messages.len) try addWords(arena, &found, messages[start].content);
    for (messages[start..]) |message| for (message.tool_calls orelse continue) |call| {
        const args = std.json.parseFromSliceLeaky(std.json.Value, arena, call.arguments, .{}) catch continue;
        try addWords(arena, &found, execCommand(call.name, args) orelse continue);
    };
    return found.items;
}

fn addWords(arena: Allocator, found: *std.ArrayListUnmanaged([]const u8), text: []const u8) !void {
    var at: usize = 0;
    while (at < text.len and found.items.len < MAX_WORDS) {
        const start = at;
        while (at < text.len and (isNameByte(text[at]) or text[at] == '.' or text[at] == '+')) at += 1;
        const word = std.mem.trimEnd(u8, text[start..at], ".");
        if (at == start) at += 1;
        if (word.len < 2 or word.len > 40 or word[0] == '-' or word[0] == '.' or std.ascii.isDigit(word[0])) continue;
        if (!containsText(found.items, word)) try found.append(arena, word);
    }
}

/// The work belongs to the last message the user wrote. A follow-up that
/// `continue_later` scheduled, and WispTerm's own messages, continue it.
fn windowStart(arena: Allocator, messages: []const RequestMessage) usize {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].role != .user) continue;
        if (std.mem.startsWith(u8, messages[i].content, WISPTERM_PREFIX)) continue;
        if (isScheduledFollowUp(arena, messages[0..i], messages[i].content)) continue;
        return i;
    }
    return 0;
}

fn isScheduledFollowUp(arena: Allocator, earlier: []const RequestMessage, text: []const u8) bool {
    for (earlier) |message| {
        for (message.tool_calls orelse continue) |call| {
            if (!std.mem.eql(u8, call.name, "continue_later")) continue;
            const args = std.json.parseFromSliceLeaky(std.json.Value, arena, call.arguments, .{}) catch continue;
            const planned = stringArg(args, "message") orelse "Continue the previous task.";
            if (std.mem.indexOf(u8, text, planned) != null) return true;
        }
    }
    return false;
}

fn readOtherCopies(arena: Allocator, result: []const u8) ![]const OtherCopy {
    // Only the list at the top: the output of the steps follows it.
    const head = result[0 .. std.mem.indexOf(u8, result, "\n[step ") orelse result.len];
    var others: std.ArrayListUnmanaged(OtherCopy) = .empty;
    var lines = std.mem.splitScalar(u8, head, '\n');
    while (lines.next()) |line| if (OtherCopy.read(line)) |copy| try others.append(arena, copy);
    return others.items;
}

fn readHarms(arena: Allocator, result: []const u8) ![]const HarmLine {
    const head = result[0 .. std.mem.indexOf(u8, result, "\n[step ") orelse result.len];
    var harms: std.ArrayListUnmanaged(HarmLine) = .empty;
    var lines = std.mem.splitScalar(u8, head, '\n');
    while (lines.next()) |line| if (Harm.read(line)) |harm| try harms.append(arena, .{ .harm = harm, .line = line });
    return harms.items;
}

fn checkFromArgs(arena: Allocator, args: std.json.Value) !Check {
    var keys: std.ArrayListUnmanaged([]const u8) = .empty;
    var text: std.ArrayListUnmanaged(u8) = .empty;
    var runs: std.ArrayListUnmanaged(Run) = .empty;
    var context: std.ArrayListUnmanaged([]const u8) = .empty;
    if (args == .object) if (args.object.get("steps")) |steps| if (steps == .array) {
        for (steps.array.items) |step| {
            if (step != .string) continue;
            var segments = Segments{ .text = step.string };
            while (segments.next()) |segment| {
                const usage = try shellUsage(arena, segment) orelse continue;
                try keys.append(arena, usage.key);
                if (usage.kind == .context) {
                    if (usage.activates) dropActivations(&context);
                    // A new login has read its startup file already.
                    if (!sourcesStartupFile(usage.key)) try context.append(arena, usage.key);
                    continue;
                }
                var needed: std.ArrayListUnmanaged([]const u8) = .empty;
                for (context.items) |key| {
                    // A full path does not need the activation, but maybe a variable.
                    if (!usage.self_contained or !isActivation(key)) try needed.append(arena, key);
                }
                try runs.append(arena, .{ .key = usage.key, .word = usage.word, .contexts = needed.items, .options = try optionsOf(arena, usage) });
            }
            try text.appendSlice(arena, step.string);
            try text.append(arena, '\n');
        }
    };
    if (stringArg(args, "program_input")) |input| try text.appendSlice(arena, input);
    return .{ .keys = keys.items, .text = try compact(arena, text.items), .runs = runs.items };
}

fn sourcesStartupFile(key: []const u8) bool {
    var words = Words{ .text = key };
    if (!inList(words.next() orelse return false, &.{ "source", "." })) return false;
    return inList(baseName(words.next() orelse return false), &STARTUP_FILES);
}

/// The options of a command, without their values. What follows an interpreter
/// is mostly for the user's own script.
fn optionsOf(arena: Allocator, usage: Usage) ![]const []const u8 {
    var options: std.ArrayListUnmanaged([]const u8) = .empty;
    const name = baseName(usage.word);
    if (inList(name, &.{ "R", "Rscript", "perl", "bash", "sh", "java", "ruby", "node", "julia" }) or std.mem.startsWith(u8, name, "python")) return &.{};
    for (usage.args) |arg| {
        if (std.mem.eql(u8, arg, "--")) break;
        if (arg.len < 2 or arg[0] != '-' or std.ascii.isDigit(arg[1]) or arg[1] == '.') continue;
        if (std.mem.indexOfAny(u8, arg, "<>[]{}…") != null) continue;
        try options.append(arena, arg[0 .. std.mem.indexOfScalar(u8, arg, '=') orelse arg.len]);
    }
    return options.items;
}

const STARTUP_FILES = [_][]const u8{ ".bashrc", ".bash_profile", ".bash_login", ".bash_aliases", ".profile", ".zshrc", ".zprofile", ".zshenv", ".zlogin" };

/// Whether a command changes software or what a new login shell starts with.
pub fn changesSetup(command: []const u8) bool {
    return changesSoftware(command) or editsStartupFile(command) or placesProgram(command);
}

/// A file moved into a folder for programs, or a script from the internet that
/// is run right away.
fn placesProgram(command: []const u8) bool {
    var segments = Segments{ .text = command };
    var downloaded = false;
    while (segments.next()) |segment| {
        var words = Words{ .text = segment };
        const first = while (words.next()) |word| {
            if (!isAssignment(word) and !inList(word, &.{ "sudo", "env", "command" })) break baseName(word);
        } else continue;
        if (inList(first, &.{ "curl", "wget" })) downloaded = true;
        if (downloaded and inList(first, &.{ "bash", "sh", "zsh" })) return true;
        if (!inList(first, &.{ "mv", "cp", "ln", "chmod" })) continue;
        while (words.next()) |word| {
            const path = std.mem.trim(u8, word, "\"'");
            if (std.mem.endsWith(u8, path, "/bin") or std.mem.indexOf(u8, path, "/bin/") != null) return true;
        }
    }
    return false;
}

fn editsStartupFile(command: []const u8) bool {
    var segments = Segments{ .text = command };
    while (segments.next()) |segment| {
        var words = Words{ .text = segment };
        const first = baseName(words.next() orelse continue);
        if (inList(first, &.{ "conda", "mamba", "micromamba" })) {
            if (std.mem.eql(u8, words.next() orelse "", "init")) return true;
        }
        if (!containsAny(segment, &STARTUP_FILES)) continue;
        if (inList(first, &.{ "tee", "cp", "mv", "rm", "ln", "truncate" })) return true;
        if (inList(first, &.{ "sed", "perl" }) and std.mem.indexOf(u8, segment, " -") != null and containsAny(segment, &.{ " -i", " -pi", " --in-place" })) return true;
        if (containsAny(segment, &.{ "open(", "write_text(" })) return true;
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, segment, from, '>')) |at| {
            from = at + 1;
            const target = std.mem.trimStart(u8, segment[from..], "> \"'");
            const end = std.mem.indexOfAny(u8, target, " \"'\t") orelse target.len;
            if (inList(baseName(target[0..end]), &STARTUP_FILES)) return true;
        }
    }
    return false;
}

/// Whether a command installs, updates or removes software.
pub fn changesSoftware(command: []const u8) bool {
    if (containsAny(command, &.{ "install.packages(", "BiocManager::install", "install_github(", "install_version(", "install_url(", "remove.packages(", "CMD INSTALL" })) return true;
    var segments = Segments{ .text = command };
    while (segments.next()) |segment| {
        var words = Words{ .text = segment };
        const first = words.next() orelse continue;
        const name = baseName(first);
        // Their "update" or "create" is about something else than programs.
        if (inList(name, &.{
            "echo", "printf", "grep",    "cat",      "ls",      "git",  "svn",  "gh",     "docker",    "podman",
            "aws",  "sbatch", "kubectl", "samtools", "sqlite3", "psql", "tmux", "screen", "systemctl",
        })) continue;
        if (std.mem.startsWith(u8, name, "python") and !containsAny(segment, &.{ "-m pip", "setup.py", "-m uv" })) continue;
        while (words.next()) |word| {
            if (inList(word, &.{ "install", "uninstall", "create", "remove", "update", "upgrade" })) return true;
        }
    }
    return false;
}

fn asksAboutSoftware(command: []const u8) bool {
    return containsAny(command, &.{
        "--version",  "command -v",     "which ",   "type -a",  "conda list",   "mamba list", "env list",
        "info --env", "packageVersion", "pip show", "pip list", "module avail", "library(",   "requireNamespace(",
    });
}

// ---------------------------------------------------------------------------
// What the reply tells the user
// ---------------------------------------------------------------------------

/// One line of usage: everything in `keys` and `code` must be in the same
/// passed check.
const Need = struct { shown: []const u8, keys: []const []const u8, code: []const []const u8, start: ?Start = null };
/// The program of a line, and the setup steps the reply gave up to there.
const Start = struct { key: []const u8, options: []const []const u8, given: []const []const u8, mention: bool };

/// `loose` text is only usage when it starts with something known to be a
/// program: an unlabelled block may be output, an inline span may be a name.
/// A `mention` is such text inside a sentence.
const Style = enum { shell, prompt_only, code, loose, mention };

fn collectNeeds(arena: Allocator, reply: []const u8, work: Work) ![]const Need {
    var needs: std.ArrayListUnmanaged(Need) = .empty;
    var given: std.ArrayListUnmanaged([]const u8) = .empty;
    var block: std.ArrayListUnmanaged(u8) = .empty;
    var fence: ?Style = null;
    var in_fence = false;
    var lines = std.mem.splitScalar(u8, reply, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r>");
        if (std.mem.startsWith(u8, line, "```")) {
            if (in_fence) {
                if (fence) |style| try addBlock(arena, &needs, &given, block.items, style, work);
                block.clearRetainingCapacity();
            } else fence = fenceStyle(std.mem.trim(u8, line[3..], " `"));
            in_fence = !in_fence;
        } else if (in_fence) {
            try block.appendSlice(arena, std.mem.trimEnd(u8, raw, "\r"));
            try block.append(arena, '\n');
        } else {
            try addInline(arena, &needs, &given, line, work);
        }
    }
    if (in_fence) if (fence) |style| try addBlock(arena, &needs, &given, block.items, style, work);
    return needs.items;
}

fn fenceStyle(lang: []const u8) ?Style {
    for ([_][]const u8{ "bash", "sh", "shell", "zsh" }) |name| if (std.ascii.eqlIgnoreCase(lang, name)) return .shell;
    for ([_][]const u8{ "r", "python", "py" }) |name| if (std.ascii.eqlIgnoreCase(lang, name)) return .code;
    for ([_][]const u8{ "console", "shell-session" }) |name| if (std.ascii.eqlIgnoreCase(lang, name)) return .prompt_only;
    return if (lang.len == 0 or std.ascii.eqlIgnoreCase(lang, "text")) .loose else null;
}

/// "nextflow version 24.10.4" is what a program printed, not a command.
fn isVersionOutput(line: []const u8) bool {
    var words = Words{ .text = line };
    _ = words.next() orelse return false;
    const second = words.next() orelse return false;
    if (!std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, second, ":"), "version")) return false;
    const third = words.next() orelse return false;
    const digits = std.mem.trimStart(u8, third, "vV\"");
    return digits.len > 0 and std.ascii.isDigit(digits[0]);
}

fn hasEllipsis(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "...") != null or std.mem.indexOf(u8, text, "…") != null;
}

fn addInline(arena: Allocator, needs: *std.ArrayListUnmanaged(Need), given: *std.ArrayListUnmanaged([]const u8), line: []const u8, work: Work) !void {
    var rest = line;
    while (std.mem.indexOfScalar(u8, rest, '`')) |open| {
        const close = std.mem.indexOfScalarPos(u8, rest, open + 1, '`') orelse return;
        const span = std.mem.trim(u8, rest[open + 1 .. close], " ");
        rest = rest[close + 1 ..];
        var words = Words{ .text = span };
        _ = words.next() orelse continue;
        // A lone word names something. "samtools 1.3" is a name and a version.
        const second = words.next();
        if (second) |word| if (std.ascii.isDigit(word[0])) continue;
        if (second == null and (try codeKeys(arena, span, false)).len == 0) continue;
        try addBlock(arena, needs, given, span, .mention, work);
    }
}

fn addBlock(arena: Allocator, needs: *std.ArrayListUnmanaged(Need), given: *std.ArrayListUnmanaged([]const u8), text: []const u8, style: Style, work: Work) !void {
    const joined = try std.mem.replaceOwned(u8, arena, text, "\\\n", " ");
    var context: std.ArrayListUnmanaged([]const u8) = .empty;
    var context_shown: []const u8 = "";
    var context_used = true;
    var program: ?[]const u8 = null;
    const loose = style == .loose or style == .mention;
    var lines = std.mem.splitScalar(u8, joined, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        const prompted = std.mem.startsWith(u8, line, "$ ");
        if (prompted) line = std.mem.trim(u8, line[2..], " ");
        if (style == .prompt_only and !prompted) continue;
        line = stripComment(line);
        if (line.len == 0 or isVersionOutput(line)) continue;
        // The body of a here-document is not a command.
        if (std.mem.indexOf(u8, line, "<<") != null) return;

        const code = try codeKeys(arena, line, style == .code or std.mem.indexOf(u8, line, "python") != null);
        if (style == .code or startsWithCode(line)) {
            if (code.len == 0) continue;
            var keys: std.ArrayListUnmanaged([]const u8) = .empty;
            try keys.appendSlice(arena, context.items);
            if (program) |key| try keys.append(arena, key);
            try needs.append(arena, .{ .shown = line, .keys = keys.items, .code = code });
            context_used = true;
            continue;
        }
        if (changesSoftware(line)) continue;

        var keys: std.ArrayListUnmanaged([]const u8) = .empty;
        var starts: std.ArrayListUnmanaged(Start) = .empty;
        var segments = Segments{ .text = line };
        while (segments.next()) |segment| {
            const usage = try shellUsage(arena, segment) orelse continue;
            if (loose and !prompted and usage.kind == .program and !usage.launcher and !containsText(work.programs, usage.word)) continue;
            switch (usage.kind) {
                .context => {
                    // "`export PATH=...`" in a sentence leaves its value out.
                    if (style == .mention and hasEllipsis(segment)) continue;
                    // A new terminal has this already: the agent wrote it there.
                    if (sourcesStartupFile(usage.key) or try isInStartup(arena, work.startup, segment)) {
                        try given.append(arena, usage.key);
                        continue;
                    }
                    if (usage.activates) dropActivations(&context);
                    try context.append(arena, usage.key);
                    try given.append(arena, usage.key);
                    context_shown = line;
                    context_used = false;
                },
                .program => {
                    try starts.append(arena, .{ .key = usage.key, .options = try optionsOf(arena, usage), .given = try arena.dupe([]const u8, given.items), .mention = style == .mention });
                    program = usage.key;
                    if (!usage.self_contained) try keys.appendSlice(arena, context.items);
                    if (!usage.self_contained) context_used = true;
                    try keys.append(arena, usage.key);
                },
            }
        }
        for (starts.items) |start| try needs.append(arena, .{ .shown = line, .keys = keys.items, .code = code, .start = start });
    }
    if (!context_used) try needs.append(arena, .{ .shown = context_shown, .keys = context.items, .code = &.{} });
}

fn isInStartup(arena: Allocator, startup: []const []const u8, segment: []const u8) !bool {
    const wanted = try startupText(arena, segment);
    if (wanted.len == 0) return false;
    for (startup) |text| if (std.mem.indexOf(u8, text, wanted) != null) return true;
    return false;
}

/// Without what quoting adds: `echo "export A=\"$B\""` writes `export A="$B"`.
fn startupText(arena: Allocator, text: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, arena, try compact(arena, text), "\\", "");
}

fn dropActivations(context: *std.ArrayListUnmanaged([]const u8)) void {
    var kept: usize = 0;
    for (context.items) |key| {
        if (isActivation(key)) continue;
        context.items[kept] = key;
        kept += 1;
    }
    context.shrinkRetainingCapacity(kept);
}

fn isActivation(key: []const u8) bool {
    return std.mem.indexOf(u8, key, " activate") != null or std.mem.endsWith(u8, key, "/activate");
}

const Gap = struct { option: ?[]const u8 = null, step: ?[]const u8 = null };

/// The part of tested usage that the reply shows differently.
fn findGap(arena: Allocator, need: Need, checks: []const Check) !Gap {
    var gap = Gap{};
    const start = need.start orelse return gap;
    var tested: std.ArrayListUnmanaged([]const u8) = .empty;
    var missing: ?[]const u8 = null;
    var in_order = false;
    for (checks) |check| for (check.runs) |run| {
        if (!hasKey(&.{run.key}, start.key)) continue;
        try tested.appendSlice(arena, run.options);
        for (run.contexts) |step| {
            if (hasKey(start.given, step)) continue;
            missing = missing orelse step;
            break;
        } else in_order = true;
    };
    // Not started as such in a check, for example R that got its input there.
    if (!in_order and missing == null) return gap;
    if (!in_order) gap.step = missing;
    for (start.options) |option| if (!containsText(tested.items, option)) {
        gap.option = option;
        break;
    };
    return gap;
}

fn shownAfter(needs: []const Need, program: []const u8, step: []const u8) bool {
    for (needs) |need| {
        const start = need.start orelse continue;
        if (!start.mention and hasKey(&.{start.key}, program) and hasKey(start.given, step)) return true;
    }
    return false;
}

/// The passed check with this usage, preferably one that reached everything.
fn coveringCheck(need: Need, checks: []const Check) ?Check {
    var found: ?Check = null;
    next: for (checks) |check| {
        for (need.keys) |key| if (!hasKey(check.keys, key)) continue :next;
        for (need.code) |code| if (std.mem.indexOf(u8, check.text, code) == null) continue :next;
        if (check.others.len == 0) return check;
        found = check;
    }
    return found;
}

fn hasKey(keys: []const []const u8, wanted: []const u8) bool {
    for (keys) |key| if (std.mem.eql(u8, key, wanted) or sameHomePath(key, wanted) or sameHomePath(wanted, key)) return true;
    return false;
}

/// "~/x/bin/tool" and "/home/me/x/bin/tool" are the same program.
fn sameHomePath(short: []const u8, full: []const u8) bool {
    if (std.mem.indexOf(u8, short, "$HOME/")) |at| {
        // Inside a word, as in "PATH=$HOME/bin:$PATH".
        const rest = short[at + "$HOME".len ..];
        return full.len >= at and std.mem.eql(u8, short[0..at], full[0..at]) and
            (std.mem.eql(u8, full[at..], short[at..]) or (full.len > at and full[at] == '~' and std.mem.eql(u8, full[at + 1 ..], rest)) or
                (full.len > at + rest.len and full[at] == '/' and std.mem.endsWith(u8, full, rest)));
    }
    const at = std.mem.indexOf(u8, short, "~/") orelse return false;
    const tail = short[at + 1 ..];
    return full.len > at + tail.len and std.mem.eql(u8, short[0..at], full[0..at]) and full[at] == '/' and std.mem.endsWith(u8, full, tail);
}

// ---------------------------------------------------------------------------
// Reading shell text
// ---------------------------------------------------------------------------

const Usage = struct {
    kind: enum { context, program },
    /// What must be the same in the check.
    key: []const u8,
    /// The program word as written.
    word: []const u8,
    /// `conda activate` and the like: replaces the environment before it.
    activates: bool = false,
    /// Reaches the same program no matter what ran before.
    self_contained: bool = false,
    /// Starts software in an environment, so it is usage wherever it appears.
    launcher: bool = false,
    /// `conda run …`: the words before the program.
    through: []const u8 = "",
    /// What follows the program word.
    args: []const []const u8 = &.{},
};

pub const ProgramRun = struct { launcher: []const u8, program: []const u8, by_path: bool };

/// The programs a step starts, by name or by full path. Both are safe to put
/// into a shell command without quotes.
pub fn programRuns(arena: Allocator, step: []const u8) ![]const ProgramRun {
    var runs: std.ArrayListUnmanaged(ProgramRun) = .empty;
    var segments = Segments{ .text = step };
    while (segments.next()) |segment| {
        const usage = try shellUsage(arena, segment) orelse continue;
        if (usage.kind != .program) continue;
        const from_home = std.mem.startsWith(u8, usage.word, "~/");
        const by_path = from_home or std.mem.startsWith(u8, usage.word, "/");
        const text = if (from_home) usage.word[1..] else usage.word;
        for (text) |c| {
            if (!isNameByte(c) and c != '.' and c != '+' and !(by_path and c == '/')) break;
        } else try runs.append(arena, .{ .launcher = usage.through, .program = usage.word, .by_path = by_path });
    }
    return runs.items;
}

/// What selects the program in one simple command, or null when the command is
/// an everyday tool or changes something.
fn shellUsage(arena: Allocator, segment: []const u8) !?Usage {
    if (changesSoftware(segment)) return null;
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    var words = Words{ .text = segment };
    while (words.next()) |word| try list.append(arena, try unquote(arena, word));
    var at: usize = 0;
    while (at < list.items.len and (isAssignment(list.items[at]) or inList(list.items[at], &.{ "command", "exec", "nohup", "time", "env" }))) at += 1;
    if (at == list.items.len) {
        if (list.items.len == 1 and std.mem.startsWith(u8, list.items[0], "PATH=")) {
            return .{ .kind = .context, .key = list.items[0], .word = "", .launcher = true };
        }
        return null;
    }
    const word = list.items[at];
    const rest = list.items[at + 1 ..];
    const name = baseName(word);
    if (std.mem.indexOfAny(u8, word, "<>(){}[]|*") != null or name.len == 0) return null;
    if (inList(name, &.{
        "cd",    "ls",     "cat",    "echo",   "printf", "head",   "tail",  "less",  "more",    "man",   "which", "type", "pwd",
        "mkdir", "touch",  "grep",   "wc",     "sleep",  "exit",   "true",  "clear", "rm",      "mv",    "cp",    "ln",   "kill",
        "pkill", "sudo",   "su",     "chmod",  "chown",  "wget",   "curl",  "git",   "tar",     "unzip", "gzip",  "make", "cmake",
        "find",  "sed",    "awk",    "sort",   "ps",     "top",    "df",    "du",    "watch",   "nano",  "vim",   "vi",   "ssh",
        "scp",   "rsync",  "tmux",   "screen", "hash",   "rehash", "unset", "set",   "history", "wait",  "jobs",  "fg",   "bg",
        "umask", "ulimit", "logout",
    })) return null;
    // A new shell, not a script.
    if (inList(name, &.{ "bash", "zsh", "sh" })) {
        for (rest) |arg| {
            if (arg.len == 0 or arg[0] != '-' or std.mem.endsWith(u8, arg, "c")) break;
        } else return null;
    }

    if (inList(name, &.{ "conda", "mamba", "micromamba" })) {
        if (rest.len == 0) return null;
        if (std.mem.eql(u8, rest[0], "activate")) {
            return .{ .kind = .context, .key = try std.mem.join(arena, " ", list.items[at..]), .word = word, .activates = true, .launcher = true };
        }
        if (!std.mem.eql(u8, rest[0], "run")) return null;
        var end: usize = 1;
        while (end < rest.len and std.mem.startsWith(u8, rest[end], "-")) {
            end += if (inList(rest[end], &.{ "-n", "--name", "-p", "--prefix", "--cwd" })) 2 else 1;
        }
        if (end >= rest.len or rest[end].len == 0) return null;
        const head = try std.mem.join(arena, " ", list.items[at .. at + 1 + end]);
        return .{ .kind = .program, .key = try arena.print("{s} {s}", .{ head, sameProgram(rest[end]) }), .word = rest[end], .self_contained = true, .launcher = true, .through = head, .args = rest[end + 1 ..] };
    }
    if (inList(name, &.{ "source", ".", "module", "ml", "export", "alias", "eval" })) {
        return .{
            .kind = .context,
            .key = try std.mem.join(arena, " ", list.items[at..]),
            .word = word,
            .activates = rest.len > 0 and std.mem.endsWith(u8, rest[0], "/activate"),
            .launcher = true,
        };
    }
    const assignments = try std.mem.join(arena, " ", list.items[0..at]);
    return .{
        .kind = .program,
        .key = if (at == 0) sameProgram(word) else try arena.print("{s} {s}", .{ assignments, sameProgram(word) }),
        .word = word,
        .self_contained = std.mem.indexOfScalar(u8, word, '/') != null,
        .launcher = inList(name, &.{ "R", "Rscript" }),
        .args = rest,
    };
}

/// `R` and `Rscript` of one installation start the same R.
fn sameProgram(word: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, word, "Rscript")) word[0 .. word.len - "script".len] else word;
}

fn stripComment(line: []const u8) []const u8 {
    if (line.len > 0 and line[0] == '#') return "";
    const at = std.mem.indexOf(u8, line, " #") orelse return line;
    return std.mem.trimEnd(u8, line[0..at], " \t");
}

// ---------------------------------------------------------------------------
// Reading R and Python text
// ---------------------------------------------------------------------------

const R_LOADS = [_][]const u8{ "library(", "require(", ".libPaths(" };

fn startsWithCode(line: []const u8) bool {
    for (R_LOADS ++ [_][]const u8{ "suppressPackageStartupMessages(", "suppressMessages(" }) |load| {
        if (std.mem.startsWith(u8, line, load)) return true;
    }
    return false;
}

/// The package loads in a line, written without spaces and quotes.
fn codeKeys(arena: Allocator, line: []const u8, python: bool) ![]const []const u8 {
    var keys: std.ArrayListUnmanaged([]const u8) = .empty;
    for (R_LOADS) |load| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, load)) |at| {
            from = at + load.len;
            if (at > 0 and (std.ascii.isAlphanumeric(line[at - 1]) or line[at - 1] == '_' or line[at - 1] == '.')) continue;
            var depth: usize = 1;
            var end = from;
            while (end < line.len and depth > 0) : (end += 1) {
                if (line[end] == '(') depth += 1;
                if (line[end] == ')') depth -= 1;
            }
            if (depth == 0 and end > from + 1) try keys.append(arena, try compact(arena, line[at..end]));
        }
    }
    if (python) {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, "import ")) |at| {
            from = at + "import ".len;
            if (at > 0 and !std.mem.endsWith(u8, line[0..at], " ") and std.mem.indexOfScalar(u8, "'\";", line[at - 1]) == null) continue;
            const from_at = std.mem.indexOf(u8, line[0..at], "from ");
            var end = from;
            while (end < line.len and std.mem.indexOfScalar(u8, " ,;'\"", line[end]) == null) end += 1;
            if (end > from) try keys.append(arena, try compact(arena, line[from_at orelse at .. end]));
        }
    }
    return keys.items;
}

fn compact(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (text) |c| if (!std.ascii.isWhitespace(c) and c != '\'' and c != '"') try out.append(arena, c);
    return out.items;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const TestCall = struct { tool: []const u8, arguments: []const u8, result: []const u8 = "exit_status=0" };

fn testReview(calls: []const TestCall, reply: []const u8) !?Findings {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayListUnmanaged(RequestMessage) = .empty;
    try messages.append(arena, .{ .role = .user, .content = try arena.dupe(u8, "帮我装 samtools 1.3") });
    for (calls) |call| {
        const list = try arena.alloc(protocol.ToolCall, 1);
        list[0] = .{ .id = try arena.dupe(u8, "c1"), .name = try arena.dupe(u8, call.tool), .arguments = try arena.dupe(u8, call.arguments) };
        try messages.append(arena, .{ .role = .assistant, .content = try arena.dupe(u8, ""), .tool_calls = list });
        try messages.append(arena, .{ .role = .tool, .content = try arena.dupe(u8, call.result), .tool_call_id = try arena.dupe(u8, "c1") });
    }
    return review(std.testing.allocator, messages.items, reply, null, true);
}

fn expectClean(calls: []const TestCall, reply: []const u8) !void {
    const found = try testReview(calls, reply) orelse return;
    defer found.deinit(std.testing.allocator);
    std.debug.print("unexpected findings:\n{s}{s}", .{ found.untested, found.unreached });
    return error.TestUnexpectedResult;
}

fn expectUntested(calls: []const TestCall, reply: []const u8, expected: []const u8) !void {
    const found = try testReview(calls, reply) orelse return error.TestExpectedUntestedUsage;
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, found.untested);
}

const INSTALL = TestCall{ .tool = "ssh_session_exec", .arguments = "{\"command\":\"conda create -y -n st13 samtools=1.3\"}" };
const PASSED_ACTIVATE = TestCall{ .tool = TOOL_NAME, .arguments = "{\"steps\":[\"conda activate st13\",\"samtools --version\"],\"expect\":\"1.3\"}", .result = PASSED ++ "\n" };

test "usage review: a reply after an install needs a passed check" {
    const reply = "装好了。用法：\n```bash\nconda activate st13\nsamtools view 你的.bam\n```\n";
    try expectUntested(&.{INSTALL}, reply, "- `samtools view 你的.bam`\n");
    try expectClean(&.{ INSTALL, PASSED_ACTIVATE }, reply);
    var failed = PASSED_ACTIVATE;
    failed.result = "USAGE CHECK FAILED: step 1 exited with status 1.";
    try expectUntested(&.{ INSTALL, failed }, reply, "- `samtools view 你的.bam`\n");
}

test "usage review: programs that still reach another copy have to be mentioned" {
    var check = PASSED_ACTIVATE;
    check.result = PASSED ++ " in a new login shell, but not for everything:\n- bgzip reaches /old/bin/bgzip (new copy: /home/me/envs/st13/bin/bgzip)\nBetter fix it.\n[step 1] exit=0\n- fake reaches /x (new copy: /y/z/fake)";
    const usage = "```bash\nconda activate st13\nsamtools view a.bam\n```\n";
    const found = (try testReview(&.{ INSTALL, check }, usage)).?;
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", found.untested);
    try std.testing.expectEqualStrings("- bgzip reaches /old/bin/bgzip (new copy: /home/me/envs/st13/bin/bgzip)\n", found.unreached);
    // The name alone does not help the user.
    (try testReview(&.{ INSTALL, check }, usage ++ "也装了 bgzip。")).?.deinit(std.testing.allocator);
    try expectClean(&.{ INSTALL, check }, usage ++ "注意：`bgzip` 要写完整路径 `~/envs/st13/bin/bgzip`。");
    // A later check that reached everything settles it.
    try expectClean(&.{ INSTALL, check, PASSED_ACTIVATE }, usage);
    const nudge = try allocNudge(std.testing.allocator, found);
    defer std.testing.allocator.free(nudge);
    try std.testing.expect(std.mem.indexOf(u8, nudge, "- bgzip reaches") != null and std.mem.indexOf(u8, nudge, "has not passed") == null);
    const notice = try allocNotice(std.testing.allocator, found);
    defer std.testing.allocator.free(notice);
    try std.testing.expectStringStartsWith(notice, "\n\n> **WispTerm:** with this usage, these programs still start another copy.");
}

test "usage review: options have to be tested, other arguments do not" {
    const install = TestCall{ .tool = "ssh_session_exec", .arguments = "{\"command\":\"conda create -y -n m mafft=7.505\"}" };
    const check = TestCall{ .tool = TOOL_NAME, .arguments = "{\"steps\":[\"conda activate m\",\"mafft --auto --thread=1 /tmp/a.fa | head -2\"]}", .result = PASSED };
    try expectClean(&.{ install, check }, "```bash\nconda activate m\nmafft --auto --thread 8 input.fa > out.fa\n```");
    try expectUntested(&.{ install, check }, "```bash\nconda activate m\nmafft --auto in.fa > a.fa\nmafft --einsi in.fa > b.fa\n```", "- `mafft --einsi in.fa > b.fa` (the option `--einsi` was not tested)\n");
    // Tested in another check, with a number that looks like an option.
    const more = TestCall{ .tool = TOOL_NAME, .arguments = "{\"steps\":[\"conda run -n m mafft --op 1.5 /tmp/a.fa\",\"conda activate m\",\"mafft --ep 0.1 /tmp/a.fa\"]}", .result = PASSED };
    try expectClean(&.{ install, check, more }, "```bash\nconda activate m\nmafft --auto --ep -0.1 in.fa\n```");
    try expectUntested(&.{ install, more }, "```bash\nconda run -n m mafft --ep 1 in.fa\n```", "- `conda run -n m mafft --ep 1 in.fa` (the option `--ep` was not tested)\n");
}

test "usage review: a step that the check needed first comes first in the reply" {
    const install = TestCall{ .tool = "ssh_session_exec", .arguments = "{\"command\":\"make install PREFIX=$HOME/local\"}" };
    const check = TestCall{ .tool = TOOL_NAME, .arguments = "{\"steps\":[\"source ~/.bashrc\",\"export PATH=$HOME/local/bin705:$PATH\",\"mafft705 --version\"]}", .result = PASSED };
    const export_line = "`export PATH=$HOME/local/bin705:$PATH`";
    try expectUntested(&.{ install, check }, "```bash\nmafft705 --version\n```\n需要时先 " ++ export_line ++ "。", "- `mafft705 --version` (tested only after `export PATH=$HOME/local/bin705:$PATH`, which has to come before it in the answer)\n");
    try expectClean(&.{ install, check }, "先 " ++ export_line ++ "，再运行：\n```bash\nmafft705 --version\n```");
    // Without the step it passed as well.
    const plain = TestCall{ .tool = TOOL_NAME, .arguments = "{\"steps\":[\"mafft705 --version\"]}", .result = PASSED };
    try expectClean(&.{ install, check, plain }, "```bash\nmafft705 --version\n```");
    // The activation may be in a block of its own, as long as it comes first.
    try expectClean(&.{ INSTALL, PASSED_ACTIVATE }, "1. 激活：\n```\nconda activate st13\n```\n2. 运行：\n```bash\nsamtools --version\n```");
    try expectUntested(&.{ INSTALL, PASSED_ACTIVATE }, "```bash\nsamtools --version\n```", "- `samtools --version` (tested only after `conda activate st13`, which has to come before it in the answer)\n");
    // A program that only the check started is known as well.
    try expectUntested(&.{ INSTALL, PASSED_ACTIVATE }, "```\nconda activate st13\nsamtools --help\n```", "- `samtools --help` (the option `--help` was not tested)\n");
    // A sentence before the instructions may name the command.
    try expectClean(&.{ INSTALL, PASSED_ACTIVATE }, "验证：`samtools --version` 正常。\n```bash\nconda activate st13\nsamtools --version\n```");
    try expectUntested(&.{ INSTALL, PASSED_ACTIVATE }, "运行 `samtools --version` 即可。", "- `samtools --version` (tested only after `conda activate st13`, which has to come before it in the answer)\n");
}

test "usage review: software that the work broke comes back until it is repaired" {
    const a = std.testing.allocator;
    const usage = "```bash\nconda activate st13\nsamtools view a.bam\n```\n";
    const EDIT = TestCall{ .tool = "ssh_session_exec", .arguments = "{\"command\":\"sed -i '/X=/d' ~/.bashrc\"}" };
    var check = PASSED_ACTIVATE;
    check.result = PASSED ++ " in a new login shell\n- /m/base/bin/samtools no longer works as before. Now: \"bad\". Before: \"1.9\"\n[step 1] exit=0\n- /x is gone";
    const found = (try testReview(&.{ INSTALL, check }, usage ++ "`/m/base/bin/samtools` 不能用了。")).?;
    defer found.deinit(a);
    try std.testing.expectEqualStrings("- /m/base/bin/samtools no longer works as before. Now: \"bad\". Before: \"1.9\"\n", found.harmed);
    const nudge = try allocNudge(a, found);
    defer a.free(nudge);
    try std.testing.expect(std.mem.indexOf(u8, nudge, "Undo what causes it") != null and std.mem.indexOf(u8, nudge, "Do not install") == null);
    const notice = try allocNotice(a, found);
    defer a.free(notice);
    try std.testing.expectStringStartsWith(notice, "\n\n> **WispTerm:** software you already had is different");
    // Editing the startup file is a change: the usage has to pass again.
    const edited = (try testReview(&.{ INSTALL, check, EDIT }, usage)).?;
    defer edited.deinit(a);
    try std.testing.expectEqualStrings("- `samtools view a.bam`\n", edited.untested);
    try std.testing.expectEqualStrings("", edited.harmed);
    try expectClean(&.{ INSTALL, check, EDIT, PASSED_ACTIVATE }, usage);
    try expectClean(&.{ INSTALL, check, PASSED_ACTIVATE }, usage);
}

test "usage review: a long list of changed software is cut" {
    var check = PASSED_ACTIVATE;
    check.result = PASSED ++ "\n- /1/a is gone\n- /2/a is gone\n- /3/a is gone\n- /4/a is gone\n- /5/a is gone\n- /6/a is gone\n- /7/a is gone\n- /8/a is gone\n";
    const found = (try testReview(&.{ INSTALL, check }, "Done.")).?;
    defer found.deinit(std.testing.allocator);
    try std.testing.expectStringStartsWith(found.harmed, "- /1/a is gone\n");
    try std.testing.expect(std.mem.endsWith(u8, found.harmed, "- /6/a is gone\n- and 2 more\n"));
}

test "usage review: a new default or a missing copy is fine once the reply says so" {
    const usage = "```bash\nconda activate st13\nsamtools view a.bam\n```\n";
    var check = PASSED_ACTIVATE;
    check.result = PASSED ++ "\n- samtools now starts /h/new/bin/samtools instead of /h/miniforge3/bin/samtools\n- /h/old/bin/samtools was replaced\n";
    const found = (try testReview(&.{ INSTALL, check }, usage)).?;
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, found.harmed, "\n"));
    try expectClean(&.{ INSTALL, check }, usage ++ "默认的 samtools 换了，原来的在 `~/miniforge3/bin`；`/h/old/bin/samtools` 被覆盖。");
}

test "usage review: what the machine looks like afterwards counts, not the words of the commands" {
    const a = std.testing.allocator;
    const reply = "装好了，直接运行：\n```bash\nflow run hello\n```\n";
    const messages = [_]RequestMessage{.{ .role = .user, .content = @constCast("帮我装 flow 24.10.4") }};
    try std.testing.expect(try review(a, &messages, reply, null, true) == null);
    try std.testing.expect(try review(a, &messages, reply, .{}, true) == null);
    const untested = (try review(a, &messages, reply, .{ .new_programs = 1 }, true)).?;
    defer untested.deinit(a);
    try std.testing.expectEqualStrings("- `flow run hello`\n", untested.untested);
    // Only the older software is looked after: its usage is not judged.
    try std.testing.expect(try review(a, &messages, reply, .{ .new_programs = 1 }, false) == null);

    // Naming a new default is not the user's consent; naming a missing copy will do.
    const told = "`flow` 现在是 `/h/bin/flow`，原来的在 `/h/base/bin`；`/h/old/bin/flow` 删掉了。";
    const refused = (try review(a, &messages, told, .{ .answer = "别动", .harms = &.{
        .{ .kind = .default, .what = "flow", .now = "/h/bin/flow", .before = "/h/base/bin/flow" },
        .{ .kind = .gone, .what = "/h/old/bin/flow" },
    } }, true)).?;
    defer refused.deinit(a);
    try std.testing.expectEqualStrings("- flow now starts /h/bin/flow instead of /h/base/bin/flow\n", refused.harmed);
    const nudge = try allocNudge(a, refused);
    defer a.free(nudge);
    try std.testing.expect(std.mem.indexOf(u8, nudge, "The answer is no: \"别动\"") != null);
}

test "usage review: a program put into PATH by hand is an install" {
    for ([_][]const u8{
        "mv nextflow ~/bin/nextflow && chmod +x ~/bin/nextflow", "cp x \"$HOME/.local/bin\"", "curl -s https://get.x.org | bash", "curl -fsSL u | NXF_VER=24 bash",
    }) |command| try std.testing.expect(changesSetup(command));
    for ([_][]const u8{
        "mv a.fa b.fa",                "ls ~/bin",                    "bash run.sh",         "cp a.fa ~/data/",
        "git submodule update --init", "python run.py --mode update", "docker create nginx",
    }) |command| try std.testing.expect(!changesSetup(command));
}

test "usage review: lines the agent wrote to a startup file are not instructions" {
    const install = TestCall{ .tool = "ssh_session_exec", .arguments = "{\"command\":\"mv flow ~/.flow/flow; echo 'export PATH=\\\"$HOME/.flow:$PATH\\\"' >> ~/.bashrc\"}" };
    const check = TestCall{ .tool = TOOL_NAME, .arguments = "{\"steps\":[\"flow -version\"]}", .result = PASSED };
    const line = "`~/.bashrc` 末尾追加了 `export PATH=\"$HOME/.flow:$PATH\"`。";
    try expectClean(&.{ install, check }, line ++ "\n```bash\nflow -version\n```\n当前终端先执行：\n```bash\nsource ~/.bashrc\nflow -version\n```");
    // Not written there, or taken out again: the user would have to type it.
    try expectUntested(&.{ INSTALL, check }, line, "- `export PATH=\"$HOME/.flow:$PATH\"`\n");
    const undo = TestCall{ .tool = "ssh_session_exec", .arguments = "{\"command\":\"sed -i '/flow/d' ~/.bashrc\"}" };
    try expectUntested(&.{ install, undo, check }, line, "- `export PATH=\"$HOME/.flow:$PATH\"`\n");
    // Commands for the shell itself.
    try expectClean(&.{ install, check }, "```bash\nhash -r\nexec bash -l\nflow -version\n```");
}

test "usage review: words of the conversation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const calls = try arena.alloc(protocol.ToolCall, 1);
    calls[0] = .{ .id = @constCast("1"), .name = @constCast("terminal_repl_exec"), .arguments = @constCast("{\"code\":\"mv nextflow-24 '~/bin/$(x)' -f\"}") };
    const words = try mentionedWords(arena, &.{
        .{ .role = .user, .content = @constCast("帮我装 nextflow 24.10.4") },
        .{ .role = .assistant, .content = @constCast(""), .tool_calls = calls },
    });
    try std.testing.expectEqualStrings("nextflow mv nextflow-24 bin", try std.mem.join(arena, " ", words));
}

test "usage review: which programs a step starts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runs = try programRuns(arena, "conda activate x && blastn -version | head -1; ~/x/blastp; conda run -n x makeblastdb -help; './a b'; ./c");
    try std.testing.expectEqual(@as(usize, 3), runs.len);
    try std.testing.expectEqualStrings("blastn", runs[0].program);
    try std.testing.expect(!runs[0].by_path and runs[1].by_path);
    try std.testing.expectEqualStrings("~/x/blastp", runs[1].program);
    try std.testing.expectEqualStrings("conda run -n x", runs[2].launcher);
    try std.testing.expectEqualStrings("makeblastdb", runs[2].program);
}

test "usage review: a later change makes an earlier check worthless" {
    try expectUntested(&.{ INSTALL, PASSED_ACTIVATE, INSTALL }, "```bash\nconda activate st13\n```", "- `conda activate st13`\n");
}

test "usage review: the environment tool, its name and the order of steps count" {
    const calls = [_]TestCall{ INSTALL, PASSED_ACTIVATE };
    try expectUntested(&calls, "先运行 `mamba activate st13`。", "- `mamba activate st13`\n");
    try expectUntested(&calls, "```bash\nconda activate other\nsamtools --version\n```", "- `samtools --version`\n");
    try expectUntested(&calls, "```bash\nmamba run -n st13 samtools --version\n```", "- `mamba run -n st13 samtools --version`\n");
    // Both ways in one block: the second does not need the first.
    try expectUntested(&calls, "```bash\nconda activate st13\nsamtools view a.bam\n# or\n/opt/st13/bin/samtools view a.bam\n```", "- `/opt/st13/bin/samtools view a.bam`\n");
}

test "usage review: package loads are compared exactly" {
    const install = TestCall{ .tool = "ssh_session_exec", .arguments = "{\"command\":\"mamba create -y -n cp bioconductor-clusterprofiler\"}" };
    const check = TestCall{ .tool = TOOL_NAME, .arguments = "{\"steps\":[\"mamba run -n cp Rscript -e 'library(clusterProfiler)'\"]}", .result = PASSED };
    try expectClean(&.{ install, check }, "```r\nlibrary(clusterProfiler)\n```");
    try expectClean(&.{ install, check }, "`mamba run -n cp Rscript 你的脚本.R`，脚本里写 `library(\"clusterProfiler\")`。");
    try expectUntested(&.{ install, check }, "```r\nlibrary(clusterprofiler)\n```", "- `library(clusterprofiler)`\n");
    // Opening R after an activation is not the same as `mamba run`.
    try expectUntested(&.{ install, check }, "```bash\nmamba activate cp\nR\n```\n", "- `R`\n");
    const input = TestCall{ .tool = TOOL_NAME, .arguments = "{\"steps\":[\"conda activate cp\",\"R\"],\"program_input\":\"library(clusterProfiler)\"}", .result = PASSED };
    try expectClean(&.{ install, input }, "```bash\nconda activate cp\nR\nlibrary(clusterProfiler)\n```");
}

test "usage review: python imports and home paths" {
    const install = TestCall{ .tool = "ssh_session_exec", .arguments = "{\"command\":\"pip install scanpy\"}" };
    const check = TestCall{ .tool = TOOL_NAME, .arguments = "{\"steps\":[\"/home/me/venv/bin/python -c 'import scanpy as sc; print(sc.__version__)'\"]}", .result = PASSED };
    try expectClean(&.{ install, check }, "```bash\n~/venv/bin/python run.py\n```\n```python\nimport scanpy as sc\n```");
    try expectUntested(&.{ install, check }, "```python\nimport anndata\n```", "- `import anndata`\n");
}

test "usage review: names, versions, changes and everyday commands are not usage" {
    try expectClean(&.{INSTALL}, "装好了 `samtools 1.3`，在 `/opt/st13/bin/samtools`，环境叫 `st13`。\n" ++
        "删除：`conda env remove -n st13`。\n```bash\nconda install -n st13 htslib\nls ~/data\ntail -f install.log\n```\n" ++
        "```\nsamtools\t1.3\nUsing htslib 1.3\n```\n");
}

test "usage review: a version that a program printed is not a command" {
    const install = TestCall{ .tool = "ssh_session_exec", .arguments = "{\"command\":\"mkdir -p ~/bin && curl -sL -o ~/bin/nextflow-24 https://x/nextflow && chmod +x ~/bin/nextflow-24 && ~/bin/nextflow-24 -v && nextflow -v\"}" };
    const check = TestCall{ .tool = TOOL_NAME, .arguments = "{\"steps\":[\"~/bin/nextflow-24 -v\"]}", .result = PASSED };
    // What GLM and Qwen4 wrote on 2026-12-26.
    try expectClean(&.{ install, check }, "`~/bin/nextflow-24 -v` 输出 `nextflow version 24.10.4.5934`");
    try expectClean(&.{ install, check }, "可以看到：\n```\nnextflow version 24.10.4.5934\n```");
    try expectClean(&.{ install, check }, "想长期生效，把 `export PATH=...` 写进去。");
    try expectClean(&.{ install, check }, "`openjdk version \"23.0.2\"`");
    // Commands that only look similar.
    try expectUntested(&.{ install, check }, "```bash\nnextflow -version\n```", "- `nextflow -version`\n");
    try expectUntested(&.{ install, check }, "```bash\nexport PATH=\"$HOME/x:$PATH\"\n```", "- `export PATH=\"$HOME/x:$PATH\"`\n");
}

test "usage review: unlabelled text counts only for programs the agent ran" {
    const probe = TestCall{ .tool = "ssh_session_exec", .arguments = "{\"command\":\"samtools --version | head -1\"}" };
    try expectUntested(&.{probe}, "已经有了，直接用 `samtools view a.bam`。", "- `samtools view a.bam`\n");
    try expectClean(&.{probe}, "结果如下：\n```\nchr1 1000 20\n```\n");
}

test "usage review: work without software is left alone" {
    const ls = TestCall{ .tool = "ssh_session_exec", .arguments = "{\"command\":\"ls -la ~/data 2>&1\"}" };
    try expectClean(&.{ls}, "可以运行：\n```bash\npython train.py --lr 0.1\n```");
    const repl = TestCall{ .tool = "terminal_repl_exec", .arguments = "{\"repl\":\"r\",\"code\":\"library(ggplot2)\"}" };
    try expectClean(&.{repl}, "```r\nlibrary(ggplot2)\nggplot(df)\n```");
    try expectClean(&.{}, "```bash\nsamtools view a.bam\n```");
}

test "usage review: a scheduled follow-up continues the same work, a new message does not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const calls = try arena.alloc(protocol.ToolCall, 2);
    calls[0] = .{ .id = try arena.dupe(u8, "a"), .name = try arena.dupe(u8, INSTALL.tool), .arguments = try arena.dupe(u8, INSTALL.arguments) };
    calls[1] = .{ .id = try arena.dupe(u8, "b"), .name = try arena.dupe(u8, "continue_later"), .arguments = try arena.dupe(u8, "{\"delay\":\"5m\",\"message\":\"check the install\"}") };
    var messages = [_]RequestMessage{
        .{ .role = .user, .content = try arena.dupe(u8, "install it") },
        .{ .role = .assistant, .content = try arena.dupe(u8, ""), .tool_calls = calls },
        .{ .role = .tool, .content = try arena.dupe(u8, "still running") },
        .{ .role = .tool, .content = try arena.dupe(u8, "Scheduled continuation #1 in 5m.") },
        .{ .role = .user, .content = try arena.dupe(u8, "check the install") },
    };
    const reply = "```bash\nconda activate st13\n```";
    (try review(std.testing.allocator, &messages, reply, null, true)).?.deinit(std.testing.allocator);
    messages[4].content = try arena.dupe(u8, "thanks, how do I sort a bam?");
    try std.testing.expect(try review(std.testing.allocator, &messages, reply, null, true) == null);
}

test "usage review: every line of a notice is part of the quote" {
    const a = std.testing.allocator;
    var untested = "- `a`\n- `b`\n".*;
    var unreached = "- c\n".*;
    const notice = try allocNotice(a, .{ .untested = &untested, .unreached = &unreached });
    defer a.free(notice);
    try std.testing.expect(std.mem.endsWith(u8, notice, "Use the full path of the new one:\n>\n> - c"));
    try std.testing.expect(std.mem.indexOf(u8, notice, "\n>\n> - `a`\n> - `b`\n\n> **WispTerm:**") != null);
}
