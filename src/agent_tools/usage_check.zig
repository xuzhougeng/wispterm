//! The `usage_check` tool: runs what the agent is about to tell the user in a
//! brand-new login shell on the same machine.
//!
//! No new connection and no credentials are needed. The terminal the user
//! already opened starts a login shell with an empty environment, so nothing
//! the agent set up during the install (PATH, activated environments,
//! variables, working directory) can make a wrong command look right.
//!
//! The agent picks the commands, so it can miss that a sibling program still
//! reaches an older copy: `blastn` is new, `blastp` is not. After the steps
//! WispTerm therefore looks at every program that was installed together with
//! the ones the agent ran, and reports each name that leads somewhere else. It
//! also reports older copies that the work broke (see existing_copies.zig).
const std = @import("std");
const builtin = @import("builtin");
const app_io = @import("../runtime.zig");
const types = @import("../assistant/conversation/types.zig");
const usage_review = @import("../assistant/conversation/usage_review.zig");
const exec = @import("exec.zig");
const existing_copies = @import("existing_copies.zig");
const login_shell = @import("login_shell.zig");
const appendQuoted = login_shell.appendQuoted;
const terminal_tools = @import("terminal.zig");
const tool_args = @import("args.zig");
const tool_output = @import("output.zig");

const ToolContext = types.ToolContext;
const Allocator = std.mem.Allocator;

const MAX_STEPS = 8;
/// Loading a large R or Python package on a busy server takes a while.
const MIN_TIMEOUT_MS: u32 = 180_000;
const STEP_OUTPUT_BYTES = 1500;
const MAX_OTHER_COPIES = 60;
const FAILED = "USAGE CHECK FAILED: ";

pub fn run(ctx: *ToolContext, arguments: []const u8) ![]u8 {
    const allocator = ctx.allocator;
    const args = tool_args.parse(allocator, arguments) orelse return allocator.dupe(u8, "Invalid tool arguments");
    defer args.deinit();
    const steps = tool_args.stringArray(allocator, args.value, "steps") catch |err| switch (err) {
        error.InvalidToolArguments => return allocator.dupe(u8, "Invalid steps; expected an array of strings."),
        else => |e| return e,
    };
    defer tool_args.freeStringArray(allocator, steps);
    if (steps.len == 0 or steps.len > MAX_STEPS) return allocator.print("Invalid steps; expected 1 to {d}.", .{MAX_STEPS});
    const expect = std.mem.trim(u8, tool_args.string(args.value, "expect") orelse "", " \t\r\n");
    if (expect.len == 0) return allocator.dupe(u8, "Missing expect: give the text, normally the version, that the output must contain.");
    const input = tool_args.string(args.value, "program_input") orelse "";
    const timeout_ms = @max(MIN_TIMEOUT_MS, tool_args.int(args.value, "timeout_ms") orelse ctx.settings.command_timeout_ms);

    const shown = try shownText(allocator, steps, input);
    defer allocator.free(shown);
    if (usage_review.changesSoftware(shown) or exec.isDangerousCommand(shown) or exec.containsWord(shown, "sudo")) {
        return allocator.dupe(u8, "Not run: usage_check only runs usage that changes nothing. Leave out installing, removing and sudo.");
    }

    const nonce = app_io.milliTimestamp();
    const script = try allocScript(allocator, nonce, steps, input, if (ctx.schedule_context) |context| context.session_id else null);
    defer allocator.free(script);
    const raw = try runInTerminal(ctx, tool_args.string(args.value, "surface_id"), shown, script, timeout_ms);
    defer allocator.free(raw);
    return tool_output.truncateOwned(allocator, ctx.settings, try allocVerdict(allocator, nonce, raw, steps.len, expect));
}

fn runInTerminal(ctx: *ToolContext, surface_arg: ?[]const u8, shown: []const u8, script: []const u8, timeout_ms: u32) ![]u8 {
    if (surface_arg orelse terminal_tools.selectedWriteContext(ctx)) |surface_id| {
        const snapshot = terminal_tools.collectToolSnapshot(ctx) catch return ctx.allocator.dupe(u8, "No terminal snapshot host is available.");
        defer snapshot.deinit(ctx.allocator);
        const surface = terminal_tools.resolveSurfaceId(snapshot, surface_id, terminal_tools.selectedWriteContext(ctx)) orelse
            return terminal_tools.allocNoSurfaceError(ctx.allocator, snapshot, surface_id);
        if (surface.is_ssh) return exec.unixSessionExecShown(ctx, .ssh, surface.id, shown, script, timeout_ms);
        if (surface.is_wsl) return exec.unixSessionExecShown(ctx, .wsl, surface.id, shown, script, timeout_ms);
    }
    if (builtin.os.tag == .windows) return ctx.allocator.dupe(u8, "usage_check needs an SSH or WSL terminal on Windows.");
    return exec.localCommandExecShown(ctx, shown, script, null, timeout_ms);
}

/// What the approval card shows: the user's view, without the wrapper.
fn shownText(allocator: Allocator, steps: []const []const u8, input: []const u8) ![]u8 {
    const joined = try std.mem.join(allocator, "\n", steps);
    if (input.len == 0) return joined;
    defer allocator.free(joined);
    return std.mem.concat(allocator, u8, &.{ joined, "\n", input });
}

/// Each step runs in the same shell, one after the other, as if typed. Its
/// output goes through a file so that the shell itself keeps what a step sets.
fn allocScript(allocator: Allocator, nonce: i64, steps: []const []const u8, input: []const u8, conversation: ?[]const u8) ![]u8 {
    var inner: std.ArrayListUnmanaged(u8) = .empty;
    defer inner.deinit(allocator);
    try inner.print(allocator, "__wt_f=\"${{TMPDIR:-/tmp}}/.wispterm-usage-{d}\"\n", .{nonce});
    if (conversation) |id| try existing_copies.appendCapture(allocator, &inner, id);
    if (input.len > 0) {
        try inner.appendSlice(allocator, "printf '%s\\n' ");
        try appendQuoted(allocator, &inner, input);
        try inner.appendSlice(allocator, " > \"$__wt_f.in\"\n");
    }
    for (steps, 1..) |step, n| {
        const last = n == steps.len;
        const typed = try std.mem.concat(allocator, u8, &.{
            std.mem.trim(u8, step, " \t\r\n"),
            if (last and input.len > 0 and opensR(step)) " --no-save --slave" else "",
        });
        defer allocator.free(typed);
        try inner.appendSlice(allocator, "printf '\\n@@USAGE");
        // Through eval, so that "~" and "$HOME" mean what they mean when typed.
        const lookup = try std.mem.concat(allocator, u8, &.{ "command -v ", firstWord(typed) });
        defer allocator.free(lookup);
        try inner.print(allocator, "{d} {d} program=%s\\n' \"$(eval ", .{ nonce, n });
        try appendQuoted(allocator, &inner, lookup);
        try inner.appendSlice(allocator, " 2>/dev/null)\"\n{ eval ");
        try appendQuoted(allocator, &inner, typed);
        try inner.print(allocator, "\n}} > \"$__wt_f\" 2>&1 < {s}; __wt_s=$?\ntail -c {d} \"$__wt_f\"; printf '\\n@@USAGE{d} {d} exit=%s\\n' \"$__wt_s\"\n", .{
            if (last and input.len > 0) "\"$__wt_f.in\"" else "/dev/null",
            STEP_OUTPUT_BYTES,
            nonce,
            n,
        });
    }
    try appendSiblingCheck(allocator, &inner, nonce, steps);
    if (conversation != null) try existing_copies.appendCompare(allocator, &inner, nonce);
    try inner.appendSlice(allocator, "for __wt_x in '' .in .sh .names .env .alias; do rm -f \"$__wt_f$__wt_x\"; done\n");

    return login_shell.allocCommand(allocator, inner.items, "usage_check");
}

/// `$1` is a program the steps ran. Writes the programs installed together with
/// it to the file `$3` as name|path, and unless `$4` is "path" (the steps gave
/// a full path) lists those whose names reach a different file. "Together"
/// means the same conda package, or else the same folder and about the same
/// time (ctime: unpacking keeps the old mtime). System folders are skipped.
const SIBLINGS_SH =
    \\__wt_at() {
    \\  __wt_p=$(command -v "$1" 2>/dev/null)
    \\  case $__wt_p in alias\ *) __wt_p=${__wt_p#*=}; __wt_p=${__wt_p#\'}; __wt_p=${__wt_p%%[\'\ ]*} ;; esac
    \\  case $__wt_p in /*) printf '%s\n' "$__wt_p" ;; esac
    \\}
    \\(
    \\p=$(__wt_at "$1"); [ -n "$p" ] || exit 0
    \\d=$(dirname "$p"); b=$(basename "$p"); printf '%s|%s\n' "$b" "$p" >> "$3"
    \\if [ ! -d "$d/../conda-meta" ]; then
    \\  p=$(readlink -f "$p" 2>/dev/null || printf '%s' "$p"); d=$(dirname "$p")
    \\fi
    \\case $d in /bin|/sbin|/usr/bin|/usr/sbin|/usr/local/bin|/usr/local/sbin) exit 0 ;; esac
    \\{ if [ -d "$d/../conda-meta" ]; then
    \\  j=$(grep -lF "\"bin/$b\"" "$d"/../conda-meta/*.json 2>/dev/null | head -n 1)
    \\  [ -n "$j" ] && grep -oE '"bin/[^"/]+"' "$j" | tr -d '"' | sed 's|^bin/||'
    \\else
    \\  c=$(stat -c %Z "$p" 2>/dev/null || stat -f %c "$p")
    \\  find "$d" -maxdepth 1 -type f -cmin "-$(( ($(date +%s) - c) / 60 + 30 ))" | sed 's|.*/||'
    \\fi; } | sort -u | while IFS= read -r n; do
    \\  [ -f "$d/$n" ] && [ -x "$d/$n" ] || continue
    \\  printf '%s|%s\n' "$n" "$d/$n" >> "$3"; [ "$4" = path ] && continue
    \\  q=$(__wt_at "$n"); [ -n "$q" ] && [ "$q" != "$d/$n" ] || continue
    \\  cmp -s "$q" "$d/$n" || printf '@@USAGE%s other %s|%s|%s\n' "$2" "$n" "$q" "$d/$n"
    \\done
    \\)
;

fn appendSiblingCheck(allocator: Allocator, inner: *std.ArrayListUnmanaged(u8), nonce: i64, steps: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var runs: std.ArrayListUnmanaged([]const u8) = .empty;
    for (steps) |step| {
        for (try usage_review.programRuns(arena, step)) |run_| {
            // Through a launcher the lookup happens inside the environment.
            const call = try arena.print("{s} \"$__wt_f.sh\" {s} {d} \"$__wt_f.names\" {s}\n", .{ if (run_.launcher.len > 0) try arena.print("{s} sh", .{run_.launcher}) else ".", run_.program, nonce, if (run_.by_path) "path" else "name" });
            for (runs.items) |seen| {
                if (std.mem.eql(u8, seen, call)) break;
            } else try runs.append(arena, call);
        }
    }
    if (runs.items.len == 0) return;
    try inner.appendSlice(allocator, "printf '%s\\n' ");
    try appendQuoted(allocator, inner, SIBLINGS_SH);
    try inner.appendSlice(allocator, " > \"$__wt_f.sh\"\n{\n");
    for (runs.items) |call| try inner.appendSlice(allocator, call);
    try inner.print(allocator, "}} </dev/null 2>/dev/null | sort -u | head -n {d}\n", .{MAX_OTHER_COPIES});
}

fn firstWord(step: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, step, " \t\n;&|") orelse step.len;
    return step[0..end];
}

/// R reads a script from its input only when told not to save the session.
fn opensR(step: []const u8) bool {
    const text = std.mem.trim(u8, step, " \t\r\n");
    const name = text[if (std.mem.lastIndexOfAny(u8, text, "/ \t")) |at| at + 1 else 0..];
    return std.mem.eql(u8, name, "R");
}

/// Reads the step markers back and says whether every step ended well and the
/// expected text came out of one of them.
fn allocVerdict(allocator: Allocator, nonce: i64, raw: []const u8, count: usize, expect: []const u8) ![]u8 {
    var details: std.ArrayListUnmanaged(u8) = .empty;
    defer details.deinit(allocator);
    var failed_step: usize = 0;
    var failed_status: []const u8 = "";
    var found = false;
    var from: usize = 0;
    for (1..count + 1) |n| {
        var buf: [80]u8 = undefined;
        const start_mark = try std.mem.print(&buf, "@@USAGE{d} {d} program=", .{ nonce, n });
        const program_at = (std.mem.indexOfPos(u8, raw, from, start_mark) orelse return allocUnfinished(allocator, n, raw)) + start_mark.len;
        const program_end = std.mem.indexOfScalarPos(u8, raw, program_at, '\n') orelse raw.len;
        var exit_buf: [80]u8 = undefined;
        const exit_mark = try std.mem.print(&exit_buf, "@@USAGE{d} {d} exit=", .{ nonce, n });
        const exit_at = std.mem.indexOfPos(u8, raw, program_end, exit_mark) orelse return allocUnfinished(allocator, n, raw);
        const output = std.mem.trim(u8, raw[program_end..exit_at], " \t\r\n");
        from = exit_at + exit_mark.len;
        var status_end = from;
        while (status_end < raw.len and std.ascii.isDigit(raw[status_end])) status_end += 1;
        const status = raw[from..status_end];
        if (failed_step == 0 and !std.mem.eql(u8, status, "0")) {
            failed_step = n;
            failed_status = status;
        }
        found = found or containsExpected(output, expect);
        try details.print(allocator, "\n[step {d}] exit={s} program={s}\n{s}", .{ n, status, std.mem.trim(u8, raw[program_at..program_end], " \t\r"), output });
    }
    const advice = "Do not tell the user this usage. Find usage that passes, or fix the setup, and check again.";
    if (failed_step > 0) return allocator.print(FAILED ++ "step {d} exited with status {s}. " ++ advice ++ "{s}", .{ failed_step, failed_status, details.items });
    if (!found) return allocator.print(FAILED ++ "no step printed \"{s}\". It may have reached another copy or version. " ++ advice ++ "{s}", .{ expect, details.items });
    const others = try allocOtherCopies(allocator, nonce, raw[from..]);
    defer allocator.free(others);
    const existing = try existing_copies.allocReport(allocator, nonce, raw[from..]);
    defer allocator.free(existing.list);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, usage_review.PASSED ++ " in a new login shell");
    if (others.len > 0) {
        try out.print(allocator, ", but not for everything that was installed. " ++
            "With this usage these programs of the same installation still reach another copy:\n{s}" ++
            "Better find usage that reaches all of them, without changing the user's other software, and check it again. " ++
            "Otherwise tell the user each of these names and where the new copy is.", .{others});
    } else try out.appendSlice(allocator, ", also for the other programs of the same installation. Tell the user exactly these steps.");
    if (existing.list.len > 0) try out.print(allocator, "\n\nBut this work changed software the user already had:\n{s}{s}", .{ existing.list, usage_review.HARM_ADVICE ++ usage_review.HARM_TOLD });
    if (existing.partial) try out.appendSlice(allocator, "\nThere are more older copies than could be tested here.");
    try out.appendSlice(allocator, details.items);
    return out.toOwnedSlice(allocator);
}

fn allocOtherCopies(allocator: Allocator, nonce: i64, raw: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [48]u8 = undefined;
    const mark = try std.mem.print(&buf, "@@USAGE{d} other ", .{nonce});
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |full| {
        const line = std.mem.trim(u8, full, " \t\r");
        if (!std.mem.startsWith(u8, line, mark)) continue;
        var parts = std.mem.splitScalar(u8, line[mark.len..], '|');
        const copy = usage_review.OtherCopy{ .name = parts.next().?, .reached = parts.next() orelse continue, .installed = parts.next() orelse continue };
        try copy.write(allocator, &out);
    }
    return out.toOwnedSlice(allocator);
}

fn allocUnfinished(allocator: Allocator, step: usize, raw: []const u8) ![]u8 {
    return allocator.print(FAILED ++ "step {d} did not finish.\n{s}", .{ step, raw });
}

/// Finds `needle` as a whole version: "1.3" is not in "1.3.1" or "11.3".
fn containsExpected(text: []const u8, needle: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, needle)) |at| {
        from = at + 1;
        const end = at + needle.len;
        if (std.ascii.isDigit(needle[0]) and at > 0 and
            (std.ascii.isDigit(text[at - 1]) or (text[at - 1] == '.' and at > 1 and std.ascii.isDigit(text[at - 2])))) continue;
        if (std.ascii.isDigit(needle[needle.len - 1]) and end < text.len and
            (std.ascii.isDigit(text[end]) or (text[end] == '.' and end + 1 < text.len and std.ascii.isDigit(text[end + 1])))) continue;
        return true;
    }
    return false;
}

test "usage check: the expected version is matched as a whole" {
    try std.testing.expect(containsExpected("samtools 1.3\nUsing htslib 1.3", "samtools 1.3"));
    try std.testing.expect(containsExpected("version 1.3.", "1.3"));
    try std.testing.expect(!containsExpected("samtools 1.3.1", "samtools 1.3"));
    try std.testing.expect(!containsExpected("samtools 11.3 / 4.1.3 / 1.30", "1.3"));
    try std.testing.expect(containsExpected("[1] ‘4.14.0’", "4.14.0"));
}

test "usage check: verdicts" {
    const a = std.testing.allocator;
    const Case = struct { raw: []const u8, starts: []const u8 };
    for ([_]Case{
        .{ .raw = "exit_status=0\n@@USAGE7 1 program=conda\n\n@@USAGE7 1 exit=0\n@@USAGE7 2 program=/e/bin/samtools\nsamtools 1.3\n@@USAGE7 2 exit=0\n", .starts = usage_review.PASSED },
        // Activation fails, and an older copy answers.
        .{ .raw = "@@USAGE7 1 program=mamba\ncritical error\n@@USAGE7 1 exit=1\n@@USAGE7 2 program=/old/samtools\nsamtools 1.3\n@@USAGE7 2 exit=0\n", .starts = FAILED ++ "step 1 exited with status 1." },
        .{ .raw = "@@USAGE7 1 program=conda\n\n@@USAGE7 1 exit=0\n@@USAGE7 2 program=/old/samtools\nsamtools 1.15.1\n@@USAGE7 2 exit=0\n", .starts = FAILED ++ "no step printed \"1.3\"." },
        .{ .raw = "@@USAGE7 1 program=conda\n\n@@USAGE7 1 exit=0\n@@USAGE7 2 program=samtools\n", .starts = FAILED ++ "step 2 did not finish." },
        // The path of the program is not its output.
        .{ .raw = "@@USAGE7 1 program=/x/1.3/samtools\n\n@@USAGE7 1 exit=0\n@@USAGE7 2 program=/x/1.3/samtools\n\n@@USAGE7 2 exit=0\n", .starts = FAILED ++ "no step printed" },
    }) |case| {
        const text = try allocVerdict(a, 7, case.raw, 2, "1.3");
        defer a.free(text);
        try std.testing.expectStringStartsWith(text, case.starts);
    }
}

test "usage check: refuses steps that change something" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var dummy: u8 = 0;
    var ctx = testContext(&dummy);
    for ([_][]const u8{
        "{\"steps\":[\"pip install scanpy\"],\"expect\":\"1\"}",
        "{\"steps\":[\"sudo samtools\"],\"expect\":\"1\"}",
        "{\"steps\":[\"rm -rf ~/x\"],\"expect\":\"1\"}",
    }) |arguments| {
        const text = try run(&ctx, arguments);
        defer ctx.allocator.free(text);
        try std.testing.expectStringStartsWith(text, "Not run:");
    }
}

/// The scripts name a file in /tmp after it, and the fast and the full suite may
/// run at the same time.
fn testNonce() i64 {
    return if (builtin.os.tag == .windows) 7 else std.c.getpid();
}

test "usage check: a real login shell keeps state between steps and drops the caller's environment" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const nonce = testNonce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
    defer a.free(home);
    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = ".bash_profile", .data = "export FROM_PROFILE=it\\'s-1.3\n" });
    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "tool", .data = "#!/bin/sh\necho ran\n", .flags = .{ .permissions = .executable_file } });
    const script = try allocScript(a, nonce, &.{ "SEEN=\"$FROM_PROFILE\"; ~/tool", "echo \"[$SEEN] [$LEAKED] $(pwd -P)\"; cat", "false" }, "", null);
    defer a.free(script);
    const command = try a.print("HOME='{s}'; SHELL=/bin/bash; LEAKED=yes; export HOME SHELL LEAKED\n{s}", .{ home, script });
    defer a.free(command);
    const result = try exec.runShellCommand(a, command, null, 16 * 1024, 30_000, null);
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    const text = try allocVerdict(a, nonce, result.stdout, 3, "it's-1.3");
    defer a.free(text);
    try std.testing.expectStringStartsWith(text, FAILED ++ "step 3 exited with status 1.");
    const line = try a.print("[it's-1.3] [] {s}", .{home});
    defer a.free(line);
    try std.testing.expect(std.mem.indexOf(u8, text, line) != null);

    const by_path = try allocScript(a, nonce, &.{"$HOME/tool"}, "", null);
    defer a.free(by_path);
    const path_command = try a.print("HOME='{s}'; SHELL=/bin/bash; export HOME SHELL\n{s}", .{ home, by_path });
    defer a.free(path_command);
    const path_result = try exec.runShellCommand(a, path_command, null, 16 * 1024, 30_000, null);
    defer a.free(path_result.stdout);
    defer a.free(path_result.stderr);
    const program = try a.print("program={s}/tool", .{home});
    defer a.free(program);
    try std.testing.expect(std.mem.indexOf(u8, path_result.stdout, program) != null);
}

test "usage check: programs installed together that reach another copy are reported" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const nonce = testNonce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
    defer a.free(home);
    const files = [_][2][]const u8{
        .{ "old/blastp", "echo 2.2" },   .{ "env/bin/blastp", "echo 2.16" },
        .{ "env/bin/blastn", "echo 2" }, .{ "env/bin/same", "echo 1" },
        .{ "old/same", "echo 1" },       .{ "env/bin/perl", "echo 5.40" },
        .{ "old/perl", "echo 5.36" },
        // Not conda: unpacked into a folder, with one link in PATH.
           .{ "soft/bin/toola", "echo 2" },
        .{ "soft/bin/toolb", "echo 2" }, .{ "old/toolb", "echo 1" },
    };
    for ([_][]const u8{ "old", "env/bin", "env/conda-meta", "soft/bin", "links" }) |dir| try tmp.dir.createDirPath(app_io.io(), dir);
    for (files) |file| {
        const text = try a.print("#!/bin/sh\n{s}\n", .{file[1]});
        defer a.free(text);
        try tmp.dir.writeFile(app_io.io(), .{ .sub_path = file[0], .data = text, .flags = .{ .permissions = .executable_file } });
    }
    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "env/conda-meta/blast-2.16.json", .data = "{\"files\": [\"bin/blastn\", \"bin/blastp\", \"bin/same\", \"lib/x\"]}" });
    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "env/conda-meta/perl-5.40.json", .data = "{\"files\": [\"bin/perl\"]}" });
    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = ".bash_profile", .data = "ln -sf \"$HOME/soft/bin/toola\" \"$HOME/links/toola\"\nexport PATH=\"$HOME/links:$HOME/old:$HOME/env/bin:$PATH\"\n" });
    const Case = struct { step: []const u8, expected: []const u8 };
    for ([_]Case{
        .{ .step = "blastn", .expected = "- blastp reaches {h}/old/blastp (new copy: {h}/env/bin/blastp)\n" },
        .{ .step = "~/env/bin/blastn", .expected = "" },
        .{ .step = "PATH=\"$HOME/env/bin:$PATH\"; blastn", .expected = "" },
        .{ .step = "alias blastp=\"$HOME/env/bin/blastp\"; blastn", .expected = "" },
        .{ .step = "toola", .expected = "- toolb reaches {h}/old/toolb (new copy: {h}/soft/bin/toolb)\n" },
    }) |case| {
        const script = try allocScript(a, nonce, &.{case.step}, "", null);
        defer a.free(script);
        const command = try a.print("HOME='{s}'; SHELL=/bin/bash; export HOME SHELL\n{s}", .{ home, script });
        defer a.free(command);
        const result = try exec.runShellCommand(a, command, null, 16 * 1024, 30_000, null);
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        const others = try allocOtherCopies(a, nonce, result.stdout);
        defer a.free(others);
        const expected = try std.mem.replaceOwned(u8, a, case.expected, "{h}", home);
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, others);
        const verdict = try allocVerdict(a, nonce, result.stdout, 1, "2");
        defer a.free(verdict);
        try std.testing.expectStringStartsWith(verdict, usage_review.PASSED);
    }
}

test "usage check: older copies that the work broke, replaced or removed are reported" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const nonce = testNonce();
    // Like MAFFT: a wrapper that finds its parts through a variable.
    const wrapper = "#!/bin/sh\nlib=${ALIGN_LIB:-$(dirname \"$0\")/../lib}\n[ \"$(cat $lib/v)\" = VER ] || { echo \"VER != $(cat $lib/v)\" >&2; exit 1; }\necho VER\n";
    const Case = struct { work: []const u8, step: []const u8 = "align", expected: []const u8 };
    for ([_]Case{
        // The new copy has its own folder and nothing else changed.
        .{ .work = "", .step = "~/new/bin/align", .expected = "" },
        // A variable for the new copy breaks the old ones, whichever way the new one is started.
        .{
            .work = "printf 'export ALIGN_LIB=~/new/lib\\nexport PATH=~/new/bin:$PATH\\n' >> ~/.bash_profile",
            .expected = "- {h}/base/bin/align no longer works as before. Now: \"7.526 != 7.505\". Before: \"7.526\"\n" ++
                "- {h}/base/envs/of/bin/align no longer works as before. Now: \"7.526 != 7.505\". Before: \"7.526\"\n" ++
                "- align now starts {h}/new/bin/align instead of {h}/base/bin/align\n",
        },
        .{
            .work = "echo 'export ALIGN_LIB=~/new/lib' >> ~/.bash_profile",
            .step = "~/new/bin/align",
            .expected = "- {h}/base/bin/align no longer works as before. Now: \"7.526 != 7.505\". Before: \"7.526\"\n" ++
                "- {h}/base/envs/of/bin/align no longer works as before. Now: \"7.526 != 7.505\". Before: \"7.526\"\n",
        },
        .{ .work = "echo 'alias align=\"$HOME/new/bin/align\"' >> ~/.bash_profile", .expected = "- align now starts {h}/new/bin/align instead of {h}/base/bin/align\n" },
        .{
            .work = "rm ~/base/envs/of/bin/align; cp ~/new/bin/align ~/base/bin/align; cp ~/new/lib/v ~/base/lib/v",
            .expected = "- {h}/base/bin/align was replaced\n- {h}/base/envs/of/bin/align is gone\n",
        },
    }, 0..) |case, n| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
        defer a.free(home);
        for ([_][2][]const u8{ .{ "base", "7.526" }, .{ "base/envs/of", "7.526" }, .{ "new", "7.505" } }) |copy| {
            const bin = try a.print("{s}/bin", .{copy[0]});
            defer a.free(bin);
            const lib = try a.print("{s}/lib", .{copy[0]});
            defer a.free(lib);
            try tmp.dir.createDirPath(app_io.io(), bin);
            try tmp.dir.createDirPath(app_io.io(), lib);
            const program = try a.print("{s}/align", .{bin});
            defer a.free(program);
            const version = try a.print("{s}/v", .{lib});
            defer a.free(version);
            const text = try std.mem.replaceOwned(u8, a, wrapper, "VER", copy[1]);
            defer a.free(text);
            try tmp.dir.writeFile(app_io.io(), .{ .sub_path = version, .data = copy[1] });
            // Not there yet when the notes are taken.
            if (std.mem.eql(u8, copy[0], "new")) try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "download", .data = text, .flags = .{ .permissions = .executable_file } }) else try tmp.dir.writeFile(app_io.io(), .{ .sub_path = program, .data = text, .flags = .{ .permissions = .executable_file } });
        }
        try tmp.dir.createDirPath(app_io.io(), "base/conda-meta");
        try tmp.dir.writeFile(app_io.io(), .{ .sub_path = ".bash_profile", .data = "export PATH=\"$HOME/base/bin:$PATH\"\nexport TOKEN=\"it's a \\$ecret\"\n" });

        const note = try existing_copies.allocNoteCommand(a, "conversation");
        defer a.free(note);
        const script = try allocScript(a, nonce, &.{case.step}, "", "conversation");
        defer a.free(script);
        // A second note in the same conversation must not replace the first.
        const command = try a.print("HOME='{s}'; SHELL=/bin/bash; export HOME SHELL; cd ~\n{s}\nsleep 1; mv ~/download ~/new/bin/align\n{s}\n{s}\n{s}", .{ home, note, case.work, note, script });
        defer a.free(command);
        const result = try exec.runShellCommand(a, command, null, 64 * 1024, 60_000, null);
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        errdefer std.debug.print("case {d}:\n{s}\n{s}\n", .{ n, result.stdout, result.stderr });
        const report = try existing_copies.allocReport(a, nonce, result.stdout);
        defer a.free(report.list);
        const expected = try std.mem.replaceOwned(u8, a, case.expected, "{h}", home);
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, report.list);
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, "ecret") == null);
    }
}

test "software sweep: every way to change what a new terminal starts is seen" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const nonce = testNonce();
    const Case = struct { work: []const u8, new: usize = 1, expected: []const u8 = "" };
    for ([_]Case{
        .{ .work = ":", .new = 0 },
        // A new environment that is not in PATH.
        .{ .work = "mkdir -p ~/base/envs/n/bin; cp ~/flow24 ~/base/envs/n/bin/flow" },
        // Downloaded and moved: no package manager, no startup file.
        .{ .work = "mv ~/flow24 ~/bin/flow", .expected = "- flow now starts {h}/bin/flow instead of {h}/base/bin/flow\n" },
        // Under another name nothing changes for the user.
        .{ .work = "mv ~/flow24 ~/bin/flow24" },
        .{ .work = "mkdir ~/f; mv ~/flow24 ~/f/flow; echo 'export PATH=~/f:$PATH' >> ~/.bash_profile", .expected = "- flow now starts {h}/f/flow instead of {h}/base/bin/flow\n" },
        .{ .work = "echo \"alias flow='$HOME/flow24'\" >> ~/.bash_profile", .new = 0, .expected = "- flow now starts {h}/flow24 instead of {h}/base/bin/flow\n" },
        .{ .work = "echo 'export PATH=/usr/bin:/bin' >> ~/.bash_profile", .new = 0, .expected = "- flow now starts nothing instead of {h}/base/bin/flow\n- other now starts nothing instead of {h}/base/bin/other\n" },
        // Written over by hand, and by a package manager.
        .{ .work = "cp ~/flow24 ~/base/bin/flow", .expected = "- {h}/base/bin/flow was replaced\n" },
        .{ .work = "cp ~/flow24 ~/base/bin/flow; echo '{\"files\":[\"bin/flow\"]}' > ~/base/conda-meta/flow-24.json" },
        // Another program of the user that this work is not about.
        .{ .work = "cp ~/flow24 ~/base/bin/other", .new = 0 },
        .{ .work = "rm ~/base/bin/other", .new = 0, .expected = "- {h}/base/bin/other is gone\n" },
        // Taken back again.
        .{ .work = "cp ~/flow24 ~/bin/flow; rm ~/bin/flow", .new = 0 },
    }, 0..) |case, n| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
        defer a.free(home);
        for ([_][]const u8{ "bin", "base/bin", "base/conda-meta" }) |dir| try tmp.dir.createDirPath(app_io.io(), dir);
        for ([_][2][]const u8{ .{ "base/bin/flow", "25" }, .{ "base/bin/other", "1" }, .{ "flow24", "24.10" } }) |file| {
            const text = try a.print("#!/bin/sh\necho {s}\n", .{file[1]});
            defer a.free(text);
            try tmp.dir.writeFile(app_io.io(), .{ .sub_path = file[0], .data = text, .flags = .{ .permissions = .executable_file } });
        }
        try tmp.dir.writeFile(app_io.io(), .{ .sub_path = ".bash_profile", .data = "export PATH=\"$HOME/bin:$HOME/base/bin:/usr/bin:/bin\"\n" });
        const note = try existing_copies.allocNoteCommand(a, "c");
        defer a.free(note);
        const sweep = try existing_copies.allocSweepCommand(a, nonce, "c", &.{ "flow", "install" });
        defer a.free(sweep);
        const command = try a.print("HOME='{s}'; SHELL=/bin/bash; TMPDIR=$HOME; export HOME SHELL TMPDIR; cd ~\n{s}\nsleep 1\n{s}\n{s}\nls -A ~ | grep wispterm-usage", .{ home, note, case.work, sweep });
        defer a.free(command);
        const result = try exec.runShellCommand(a, command, null, 64 * 1024, 60_000, null);
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        errdefer std.debug.print("case {d}: {s}\n{s}\n{s}\n", .{ n, case.work, result.stdout, result.stderr });
        try std.testing.expect(existing_copies.wasNoted(result.stdout));
        var arena_state = std.heap.ArenaAllocator.init(a);
        defer arena_state.deinit();
        const found = try existing_copies.readReport(arena_state.allocator(), nonce, result.stdout);
        try std.testing.expect(found.finished);
        const report = try existing_copies.allocReport(a, nonce, result.stdout);
        defer a.free(report.list);
        const expected = try std.mem.replaceOwned(u8, a, case.expected, "{h}", home);
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, report.list);
        try std.testing.expectEqual(case.new, found.new_programs);
    }
}

test "software sweep: without notes there is nothing to say" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const nonce = testNonce();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
    defer a.free(home);
    const sweep = try existing_copies.allocSweepCommand(a, nonce, "c", &.{});
    defer a.free(sweep);
    const command = try a.print("HOME='{s}'; SHELL=/bin/bash; export HOME SHELL\n{s}", .{ home, sweep });
    defer a.free(command);
    const result = try exec.runShellCommand(a, command, null, 64 * 1024, 60_000, null);
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    try std.testing.expect(!(try existing_copies.readReport(arena_state.allocator(), nonce, result.stdout)).finished);
}

fn testContext(dummy: *u8) ToolContext {
    const Fake = struct {
        fn approve(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) bool {
            return true;
        }
        fn cancelled(_: *anyopaque) bool {
            return false;
        }
    };
    return .{
        .allocator = std.testing.allocator,
        .ctx = dummy,
        .tool_host = null,
        .tool_snapshot = null,
        .settings = .{ .permission = .full },
        .approve = Fake.approve,
        .cancelled = Fake.cancelled,
    };
}
