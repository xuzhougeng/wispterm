//! Works out what an install would do to software the user already has.
//!
//! `conda install blast=2.16.0` can quietly downgrade the user's own copy and
//! remove the programs that depended on it. The package managers can say so
//! beforehand, so WispTerm runs the command with `--dry-run` first, in the same
//! shell and with the same setup, and asks the user when existing software
//! would be downgraded, removed or replaced. Permission `full` does not skip
//! the question: it stands for "run commands", not for "change my software".
//!
//! Covers conda, mamba, micromamba, pip and `uv pip`. Managers without a dry
//! run (R's `install.packages`, `make install`) are not covered. Environments
//! the agent created in this conversation are its own and are not asked about.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("../assistant/conversation/protocol.zig");
const types = @import("../assistant/conversation/types.zig");
const i18n = @import("../i18n.zig");
const shell = @import("shell_text.zig");

const Allocator = std.mem.Allocator;

/// First words of a result when the command was held back.
pub const NOT_RUN = "NOT RUN: ";
/// How long a dry run may take before the user is asked without its answer.
const DRY_RUN_SECONDS = 150;
/// The terminal wait is longer, so that the shell always gets to report.
pub const PROBE_TIMEOUT_MS: u32 = (DRY_RUN_SECONDS + 60) * 1000;
const MAX_CHANGES = 120;
const MAX_LISTED = 12;

pub const Step = struct {
    kind: enum { conda, env_remove, env_create, pip, pip_remove },
    /// From the manager on, without redirections.
    command: []const u8,
    /// The manager as called: "mamba", "python3 -m pip", "conda run -n x pip".
    manager: []const u8,
    /// The environment named by the command itself.
    target: ?[]const u8 = null,
    /// Packages the command names.
    named: []const []const u8 = &.{},
    /// `update` and `--upgrade`: newer versions are what was asked for.
    upgrades: bool = false,
    /// Earlier parts of the command that select the environment.
    setup: []const []const u8 = &.{},
};

const Change = struct { name: []const u8, old: []const u8, new: []const u8 };

pub const Plan = struct {
    prefix: []const u8 = "",
    /// The whole environment is removed or made anew.
    whole: bool = false,
    slow: bool = false,
    finished: bool = false,
    changes: []const Change = &.{},
    /// Newer versions of packages that the command does not name.
    updates: usize = 0,

    pub fn needsConsent(self: Plan) bool {
        return self.whole or self.slow or self.changes.len > 0;
    }
};

// ---------------------------------------------------------------------------
// Reading the command
// ---------------------------------------------------------------------------

/// The parts of `command` that may change software outside `own`.
pub fn findSteps(arena: Allocator, command: []const u8, own: []const []const u8) ![]const Step {
    var scan = Scan{ .arena = arena };
    try scan.own.appendSlice(arena, own);
    try scan.read(command, 0);
    return scan.steps.items;
}

/// Environments that earlier tool calls of this conversation created.
pub fn createdEnvironments(arena: Allocator, messages: []const protocol.RequestMessage) ![]const []const u8 {
    var scan = Scan{ .arena = arena };
    for (messages, 0..) |message, at| {
        for (message.tool_calls orelse continue, 0..) |call, n| {
            const result = if (at + 1 + n < messages.len) messages[at + 1 + n] else continue;
            if (result.role != .tool or std.mem.startsWith(u8, result.content, NOT_RUN)) continue;
            const args = std.json.parseFromSliceLeaky(std.json.Value, arena, call.arguments, .{}) catch continue;
            try scan.read(shell.execCommand(call.name, args) orelse continue, 0);
        }
    }
    return scan.own.items;
}

const CONDA = [_][]const u8{ "conda", "mamba", "micromamba" };

const Scan = struct {
    arena: Allocator,
    own: std.ArrayListUnmanaged([]const u8) = .empty,
    steps: std.ArrayListUnmanaged(Step) = .empty,
    setup: std.ArrayListUnmanaged([]const u8) = .empty,
    /// The command activated an environment of the agent.
    in_own: bool = false,

    fn read(self: *Scan, text: []const u8, depth: u8) Allocator.Error!void {
        const command = try std.mem.replaceOwned(u8, self.arena, text, "\\\n", " ");
        var segments = shell.Segments{ .text = command };
        while (segments.next()) |segment| try self.readSegment(segment, depth);
    }

    fn readSegment(self: *Scan, raw_segment: []const u8, depth: u8) Allocator.Error!void {
        const arena = self.arena;
        var raw: std.ArrayListUnmanaged([]const u8) = .empty;
        const segment = std.mem.trimStart(u8, raw_segment, "({ ");
        const opened = segment.len != raw_segment.len;
        var words = shell.Words{ .text = if (opened) std.mem.trimEnd(u8, segment, ")} ") else segment };
        while (words.next()) |word| {
            if (word[0] != '\'' and word[0] != '"') if (std.mem.indexOfAny(u8, word, "<>")) |_| {
                if (std.mem.endsWith(u8, word, ">") or std.mem.endsWith(u8, word, "<")) _ = words.next();
                continue;
            };
            try raw.append(arena, word);
        }
        var plain: std.ArrayListUnmanaged([]const u8) = .empty;
        for (raw.items) |word| try plain.append(arena, try shell.unquote(arena, word));

        var at: usize = 0;
        while (at < plain.items.len) {
            const word = plain.items[at];
            if (std.mem.eql(u8, word, "timeout")) {
                at += 1;
                while (at < plain.items.len and std.mem.startsWith(u8, plain.items[at], "-")) at += 1;
                at += 1;
            } else if (shell.isAssignment(word) or shell.inList(word, &.{ "command", "exec", "nohup", "time", "env", "then", "do", "else", "!" })) {
                at += 1;
            } else break;
        }
        if (at >= plain.items.len) {
            if (plain.items.len > 0 and shell.isAssignment(plain.items[0])) try self.setup.append(arena, segment);
            return;
        }
        const w = plain.items[at..];
        const name = shell.baseName(w[0]);

        if (shell.inList(name, &.{ "bash", "sh", "zsh" })) {
            for (w[1..], 1..) |word, i| {
                if (word.len < 2 or word[0] != '-' or word[1] == '-') return;
                if (std.mem.endsWith(u8, word, "c")) {
                    if (depth < 2 and i + 1 < w.len) try self.read(w[i + 1], depth + 1);
                    return;
                }
            }
            return;
        }
        if (shell.inList(name, &.{ "cd", "source", ".", "export", "eval", "module", "ml" })) {
            if (w.len > 1 and std.mem.endsWith(u8, w[1], "/activate")) {
                self.in_own = owns(self.own.items, w[1]);
            }
            return self.setup.append(arena, segment);
        }
        if (isVenv(w)) |dir| return self.own.append(arena, dir);
        if (pipAt(w)) |pip| return self.readPip(raw.items[at..], w, pip);
        if (!shell.inList(name, &CONDA) or w.len < 2) return;

        if (std.mem.eql(u8, w[1], "activate") or std.mem.eql(u8, w[1], "deactivate")) {
            self.in_own = w.len > 2 and w[1][0] == 'a' and self.isOwn(w[2]);
            return self.setup.append(arena, segment);
        }
        const env = std.mem.eql(u8, w[1], "env") and w.len > 2;
        const verb = if (env) w[2] else w[1];
        const rest = w[if (env) 3 else 2..];
        if (hasAny(rest, &.{ "--dry-run", "-d", "--help", "-h", "--download-only" })) return;
        const options = try readOptions(arena, rest, &.{ "-n", "--name", "-p", "--prefix", "-c", "--channel", "--file", "--solver", "--clone" });
        var step = Step{
            .kind = .conda,
            .command = try std.mem.join(arena, " ", raw.items[at..]),
            .manager = raw.items[at],
            .target = options.target,
            .named = options.named,
            .setup = try arena.dupe([]const u8, self.setup.items),
        };
        if (std.mem.eql(u8, verb, "create")) {
            const target = options.target orelse return;
            if (self.isOwn(target)) return;
            step.kind = .env_create;
            try self.steps.append(arena, step);
            return self.own.append(arena, target);
        }
        if (if (options.target) |target| self.isOwn(target) else self.in_own) return;
        if (shell.inList(verb, &.{ "remove", "uninstall" })) {
            if (env or hasAny(rest, &.{"--all"})) step.kind = .env_remove;
            if (step.kind == .env_remove and step.target == null) return;
        } else if (env or !shell.inList(verb, &.{ "install", "update", "upgrade" })) {
            return;
        } else step.upgrades = verb[0] == 'u';
        try self.steps.append(arena, step);
    }

    fn readPip(self: *Scan, raw: []const []const u8, w: []const []const u8, pip: usize) !void {
        if (pip + 1 >= w.len) return;
        const verb = w[pip + 1];
        const rest = w[pip + 2 ..];
        const install = std.mem.eql(u8, verb, "install");
        if (!install and !std.mem.eql(u8, verb, "uninstall")) return;
        // Into a folder of its own, or nothing at all.
        if (hasAny(rest, &.{ "--dry-run", "--help", "-h", "-t", "--target", "--root" })) return;
        const env: ?[]const u8 = if (shell.inList(shell.baseName(w[0]), &CONDA))
            (try readOptions(self.arena, w[1..pip], &.{ "-n", "--name", "-p", "--prefix", "--cwd" })).target
        else
            null;
        if (if (env) |target| self.isOwn(target) else self.in_own or owns(self.own.items, w[0])) return;
        const options = try readOptions(self.arena, rest, &.{
            "-r",         "--requirement", "-c",             "--constraint", "-i",      "--index-url", "--extra-index-url",
            "-f",         "--find-links",  "--trusted-host", "--timeout",    "--proxy", "--prefix",    "-e",
            "--editable", "--python",      "--cache-dir",    "--retries",
        });
        var kept: std.ArrayListUnmanaged([]const u8) = .empty;
        // "Would install" is only printed when pip is not quiet.
        for (raw) |word| if (!shell.inList(word, &.{ "-q", "-qq", "-qqq", "--quiet" })) try kept.append(self.arena, word);
        try self.steps.append(self.arena, .{
            .kind = if (install) .pip else .pip_remove,
            .command = try std.mem.join(self.arena, " ", kept.items),
            .manager = try std.mem.join(self.arena, " ", raw[0 .. pip + 1]),
            .target = env,
            .named = options.named,
            .upgrades = hasAny(rest, &.{ "-U", "--upgrade" }),
            .setup = try self.arena.dupe([]const u8, self.setup.items),
        });
    }

    fn isOwn(self: *const Scan, target: []const u8) bool {
        return shell.containsText(self.own.items, target) or owns(self.own.items, target);
    }
};

/// Whether `path` is in an environment of the agent, given by name or path.
fn owns(own: []const []const u8, path: []const u8) bool {
    for (own) |env| {
        if (std.mem.indexOfScalar(u8, env, '/') == null) {
            var rest = path;
            while (std.mem.indexOf(u8, rest, "/envs/")) |at| {
                rest = rest[at + "/envs/".len ..];
                if (startsWithPart(rest, env)) return true;
            }
            continue;
        }
        const tail = std.mem.trimEnd(u8, if (std.mem.startsWith(u8, env, "~/")) env[1..] else if (std.mem.startsWith(u8, env, "./")) env[1..] else env, "/");
        if (std.mem.indexOf(u8, path, tail)) |at| {
            if ((env[0] != '/' or at == 0) and startsWithPart(path[at..], tail)) return true;
        }
    }
    return false;
}

fn startsWithPart(path: []const u8, part: []const u8) bool {
    return part.len > 1 and std.mem.startsWith(u8, path, part) and (path.len == part.len or path[part.len] == '/');
}

const Options = struct { target: ?[]const u8 = null, named: []const []const u8 = &.{} };

fn readOptions(arena: Allocator, words: []const []const u8, with_value: []const []const u8) !Options {
    var out = Options{};
    var named: std.ArrayListUnmanaged([]const u8) = .empty;
    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        const word = words[i];
        if (word.len == 0) continue;
        if (word[0] != '-') {
            try named.append(arena, try packageName(arena, word));
            continue;
        }
        for ([_][]const u8{ "--name=", "--prefix=" }) |long| {
            if (std.mem.startsWith(u8, word, long)) out.target = word[long.len..];
        }
        if (!shell.inList(word, with_value)) continue;
        i += 1;
        if (i < words.len and shell.inList(word, &.{ "-n", "--name", "-p", "--prefix" })) out.target = words[i];
    }
    out.named = named.items;
    return out;
}

/// "bioconda::BLAST=2.16.0" and "ruamel_yaml[x]>=1" are "blast" and "ruamel-yaml".
fn packageName(arena: Allocator, spec: []const u8) ![]const u8 {
    const start = if (std.mem.lastIndexOf(u8, spec, "::")) |at| at + 2 else 0;
    const text = spec[start..];
    const name = try arena.dupe(u8, text[0 .. std.mem.indexOfAny(u8, text, "=<>!~[ @;") orelse text.len]);
    for (name) |*c| c.* = if (c.* == '_' or c.* == '.') '-' else std.ascii.toLower(c.*);
    return name;
}

/// Index of the word "pip" in `pip …`, `python -m pip …`, `uv pip …` and
/// `conda run -n x pip …`.
fn pipAt(w: []const []const u8) ?usize {
    const name = shell.baseName(w[0]);
    if (std.mem.startsWith(u8, name, "pip") and std.mem.indexOfNone(u8, name[3..], "0123456789.") == null) return 0;
    if (std.mem.eql(u8, name, "uv")) return if (w.len > 1 and std.mem.eql(u8, w[1], "pip")) 1 else null;
    if (std.mem.startsWith(u8, name, "python")) {
        return if (w.len > 2 and std.mem.eql(u8, w[1], "-m") and std.mem.eql(u8, w[2], "pip")) 2 else null;
    }
    if (!shell.inList(name, &CONDA) or w.len < 3 or !std.mem.eql(u8, w[1], "run")) return null;
    for (w[2..], 2..) |word, i| {
        if (std.mem.startsWith(u8, word, "-") or shell.inList(w[i - 1], &.{ "-n", "--name", "-p", "--prefix", "--cwd" })) continue;
        const inner = pipAt(w[i..]) orelse return null;
        return i + inner;
    }
    return null;
}

fn isVenv(w: []const []const u8) ?[]const u8 {
    const name = shell.baseName(w[0]);
    const rest = if (std.mem.eql(u8, name, "virtualenv"))
        w[1..]
    else if (std.mem.eql(u8, name, "uv") and w.len > 1 and std.mem.eql(u8, w[1], "venv"))
        w[2..]
    else if (std.mem.startsWith(u8, name, "python") and w.len > 2 and std.mem.eql(u8, w[1], "-m") and std.mem.eql(u8, w[2], "venv"))
        w[3..]
    else
        return null;
    for (rest) |word| if (!std.mem.startsWith(u8, word, "-")) return if (std.mem.indexOfScalar(u8, word, '/') != null) word else null;
    return null;
}

fn hasAny(words: []const []const u8, wanted: []const []const u8) bool {
    for (words) |word| if (shell.inList(word, wanted)) return true;
    return false;
}

// ---------------------------------------------------------------------------
// The trial run
// ---------------------------------------------------------------------------

/// Prints "P <environment>", "E <environment that exists>" and one
/// "C <name> <old> <new>" for every installed package that would change.
const CONDA_AWK =
    \\function put() { if (n != "") { if (s == "UNLINK") o[n] = v; if (s == "LINK") w[n] = v } n = ""; v = "" }
    \\$2 == "FETCH" || $2 == "LINK" || $2 == "UNLINK" { put(); s = $2; next }
    \\$2 == "PREFIX" { print "P " $4; next }
    \\$2 == "name" { n = $4 }
    \\$2 == "version" { v = $4 }
    \\/^ *}/ { put() }
    \\END { for (n in o) { new = (n in w) ? w[n] : "-"; if (new != o[n]) print "C " n " " o[n] " " new } }
;
const PIP_AWK =
    \\function key(t) { t = tolower(t); gsub(/[-_.]+/, "-", t); return t }
    \\function see(n, v) { n = key(n); if ((n in cur) && cur[n] != v) print "C " n " " cur[n] " " v }
    \\$0 == "@@PLAN" { plan = 1; next }
    \\!plan && $1 == "pip" && $3 == "from" { sub(/\/pip$/, "", $4); print "P " $4; next }
    \\!plan { at = index($0, "=="); if (at) cur[key(substr($0, 1, at - 1))] = substr($0, at + 2); next }
    \\/^Would install / { for (i = 3; i <= NF; i++) if (match($i, /-[^-]*$/)) see(substr($i, 1, RSTART - 1), substr($i, RSTART + 1)) }
    \\$1 == "+" { at = index($2, "=="); if (at) see(substr($2, 1, at - 1), substr($2, at + 2)) }
    \\$1 == "gone" { see($2, "-") }
;

/// A script for the shell that will run the command. It changes nothing there.
pub fn allocProbe(allocator: Allocator, nonce: i64, step: Step) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "(\n__wt_f=\"${{TMPDIR:-/tmp}}/.wispterm-plan-{d}\"\n", .{nonce});
    for (step.setup) |line| try out.print(allocator, "{{ {s}\n}} >/dev/null 2>&1\n", .{line});
    switch (step.kind) {
        .conda => {
            const trial = try std.mem.concat(allocator, u8, &.{ step.command, " --dry-run --json" });
            defer allocator.free(trial);
            try appendTrial(allocator, &out, nonce, step.manager, trial, "2>/dev/null");
            try out.print(allocator, "awk -F'\"' '{s}' \"$__wt_f\"", .{CONDA_AWK});
        },
        .env_create, .env_remove => {
            const target = step.target.?;
            if (std.mem.indexOfScalar(u8, target, '/') != null) {
                const path = if (std.mem.startsWith(u8, target, "~/")) target[2..] else target;
                const home: []const u8 = if (path.len != target.len) "$HOME/" else "";
                try out.print(allocator, ": > \"$__wt_f\"\nif [ -d \"{s}{s}/conda-meta\" ]; then echo \"E {s}{s}\"; fi", .{ home, path, home, path });
            } else {
                const list = try std.mem.concat(allocator, u8, &.{ step.manager, " env list" });
                defer allocator.free(list);
                try appendTrial(allocator, &out, nonce, step.manager, list, "2>/dev/null");
                try out.print(allocator, "awk -v n='{s}' '$1 == n {{ print \"E \" $NF }}' \"$__wt_f\"", .{target});
            }
        },
        .pip, .pip_remove => {
            const trial = if (step.kind == .pip)
                try std.mem.concat(allocator, u8, &.{ step.command, " --dry-run" })
            else blk: {
                const names = try std.mem.join(allocator, " ", step.named);
                defer allocator.free(names);
                break :blk try allocator.print("printf 'gone %s\\n' {s}", .{names});
            };
            defer allocator.free(trial);
            try appendTrial(allocator, &out, nonce, step.manager, trial, "2>&1");
            try out.print(allocator, "{{ {s} --version; {s} list --format=freeze; echo @@PLAN; cat \"$__wt_f\"; }} 2>/dev/null </dev/null | awk '{s}'", .{ step.manager, step.manager, PIP_AWK });
        },
    }
    try out.print(allocator, " | head -n {d} | sed 's/^/@@PLAN{d} /'\nprintf '\\n@@PLAN{d} end\\n'\nrm -f \"$__wt_f\"\n)", .{ MAX_CHANGES, nonce, nonce });
    return out.toOwnedSlice(allocator);
}

/// With a time limit when the manager is a program; `timeout` cannot run a
/// shell function.
fn appendTrial(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), nonce: i64, manager: []const u8, trial: []const u8, stderr: []const u8) !void {
    const words = std.mem.indexOfScalar(u8, manager, ' ') orelse manager.len;
    const program = if (std.mem.startsWith(u8, trial, "printf ")) "" else manager[0..words];
    if (program.len > 0) try out.print(allocator, "if timeout 5 sh -c 'command -v {s}' >/dev/null 2>&1; then timeout {d} {s}; else {s}; fi", .{ std.mem.trim(u8, program, "'\""), DRY_RUN_SECONDS, trial, trial });
    if (program.len == 0) try out.appendSlice(allocator, trial);
    try out.print(allocator, " > \"$__wt_f\" {s} </dev/null\n[ $? = 124 ] && printf '\\n@@PLAN{d} slow\\n'\n", .{ stderr, nonce });
}

pub fn parsePlan(arena: Allocator, nonce: i64, raw: []const u8, step: Step, own: []const []const u8) !Plan {
    var plan = Plan{};
    var changes: std.ArrayListUnmanaged(Change) = .empty;
    var mark_buf: [40]u8 = undefined;
    const mark = try std.mem.print(&mark_buf, "@@PLAN{d} ", .{nonce});
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |full| {
        const line = std.mem.trim(u8, full, " \t\r");
        if (!std.mem.startsWith(u8, line, mark)) continue;
        const text = line[mark.len..];
        if (std.mem.eql(u8, text, "end")) plan.finished = true;
        if (std.mem.eql(u8, text, "slow")) plan.slow = true;
        if (text.len < 3 or text[1] != ' ') continue;
        switch (text[0]) {
            'P' => plan.prefix = text[2..],
            'E' => {
                plan.prefix = text[2..];
                plan.whole = true;
            },
            'C' => {
                var parts = std.mem.tokenizeScalar(u8, text[2..], ' ');
                const change = Change{ .name = parts.next() orelse continue, .old = parts.next() orelse continue, .new = parts.next() orelse continue };
                const named = shell.inList(try packageName(arena, change.name), step.named);
                if (isGone(change) or isOlder(change.new, change.old) or (named and !step.upgrades)) {
                    // What the user knows by name comes first.
                    try changes.insert(arena, if (named) 0 else changes.items.len, change);
                } else plan.updates += 1;
            },
            else => {},
        }
    }
    if (owns(own, plan.prefix)) return .{ .prefix = plan.prefix, .finished = plan.finished };
    plan.changes = changes.items;
    return plan;
}

fn isGone(change: Change) bool {
    return std.mem.eql(u8, change.new, "-");
}

/// Numbers compare as numbers; "1.0rc1" is before "1.0", "1.1.1w" after "1.1.1".
fn isOlder(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        const x = nextPart(a, &i);
        const y = nextPart(b, &j);
        if (x.len == 0 and y.len == 0) return false;
        if (x.len == 0) return !isPreRelease(y) and !isZero(y);
        if (y.len == 0) return isPreRelease(x);
        const x_number = std.ascii.isDigit(x[0]);
        if (x_number != std.ascii.isDigit(y[0])) return !x_number;
        const order = if (x_number) blk: {
            const m = std.mem.trimStart(u8, x, "0");
            const n = std.mem.trimStart(u8, y, "0");
            break :blk if (m.len != n.len) std.math.order(m.len, n.len) else std.mem.order(u8, m, n);
        } else std.mem.order(u8, x, y);
        if (order != .eq) return order == .lt;
    }
}

fn nextPart(text: []const u8, at: *usize) []const u8 {
    while (at.* < text.len and !std.ascii.isAlphanumeric(text[at.*])) at.* += 1;
    const start = at.*;
    while (at.* < text.len and std.ascii.isAlphanumeric(text[at.*]) and std.ascii.isDigit(text[at.*]) == std.ascii.isDigit(text[start])) at.* += 1;
    return text[start..at.*];
}

fn isPreRelease(part: []const u8) bool {
    return shell.inList(part, &.{ "a", "alpha", "b", "beta", "rc", "dev", "pre" });
}

fn isZero(part: []const u8) bool {
    return std.mem.indexOfNone(u8, part, "0") == null;
}

// ---------------------------------------------------------------------------
// Asking the user, telling the agent
// ---------------------------------------------------------------------------

const GO = 1;

pub fn questionOptions() [2]types.QuestionOption {
    const s = i18n.s();
    return .{
        .{ .label = s.ai_install_keep, .description = s.ai_install_keep_hint },
        .{ .label = s.ai_install_go, .description = s.ai_install_go_hint },
    };
}

pub fn agreed(answer: types.AskResult) bool {
    return answer == .option_index and answer.option_index == GO;
}

pub fn allocQuestion(allocator: Allocator, command: []const u8, plan: Plan) ![]u8 {
    const s = i18n.s();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, if (plan.whole) s.ai_install_whole else if (plan.changes.len == 0) s.ai_install_slow else s.ai_install_changes);
    if (plan.prefix.len > 0) try out.print(allocator, "\n{s}", .{plan.prefix});
    try out.append(allocator, '\n');
    try appendChanges(allocator, &out, plan, s.ai_install_removed, s.ai_install_downgraded);
    try out.print(allocator, "\n{s}\n\n{s}", .{ command, s.ai_install_ask });
    return out.toOwnedSlice(allocator);
}

fn appendChanges(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), plan: Plan, removed: []const u8, downgraded: []const u8) !void {
    for (plan.changes[0..@min(MAX_LISTED, plan.changes.len)]) |change| {
        if (isGone(change)) {
            try out.print(allocator, "- {s} {s}: {s}\n", .{ change.name, change.old, removed });
        } else {
            try out.print(allocator, "- {s} {s} -> {s}", .{ change.name, change.old, change.new });
            if (isOlder(change.new, change.old)) try out.print(allocator, " ({s})", .{downgraded});
            try out.append(allocator, '\n');
        }
    }
    if (plan.changes.len > MAX_LISTED) try out.print(allocator, "- … +{d}\n", .{plan.changes.len - MAX_LISTED});
}

/// The tool result when the user did not agree. Tells the agent what would
/// have happened, so that it can choose another way.
pub fn allocRefusal(allocator: Allocator, plan: Plan, answer: types.AskResult) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, NOT_RUN);
    if (plan.whole) {
        try out.print(allocator, "this would remove or replace a whole environment the user already has: {s}\n", .{plan.prefix});
    } else if (plan.changes.len == 0) {
        try out.appendSlice(allocator, "a dry run did not finish in time, so it is unknown whether this changes software the user already has.\n");
    } else {
        try out.print(allocator, "a dry run shows that this would change software the user already has in {s}:\n", .{if (plan.prefix.len > 0) plan.prefix else "this environment"});
        try appendChanges(allocator, &out, plan, "removed", "downgrade");
    }
    switch (answer) {
        .option_index => try out.appendSlice(allocator, "The user chose to keep the existing software."),
        .custom => |text| try out.print(allocator, "The user answered: \"{s}\"", .{text}),
        .cancelled => try out.appendSlice(allocator, "The user did not answer."),
    }
    try out.appendSlice(allocator, "\nLeave that software as it is. Install into a new environment or folder instead, and do not reach the same result in another way.");
    return out.toOwnedSlice(allocator);
}

pub fn allocStuck(allocator: Allocator) ![]u8 {
    return allocator.dupe(u8, NOT_RUN ++ "a dry run of this command is still going in the terminal. Interrupt it with terminal_repl_exec repl=plain code=<ctrl-c>, then install into a new environment, which needs no dry run.");
}

/// For an install typed into a terminal that shows no shell prompt, where the
/// dry run cannot be done.
pub fn allocNoPrompt(allocator: Allocator) ![]u8 {
    return allocator.dupe(u8, NOT_RUN ++ "this terminal does not show a shell prompt, so it is unknown what this install would change. Look at it with terminal_snapshot. When the shell is ready again, run the command with the session exec tool.");
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const exec = @import("exec.zig");
const app_io = @import("../runtime.zig");

fn expectSteps(command: []const u8, own: []const []const u8, expected: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = try findSteps(arena, command, own);
    errdefer std.debug.print("command: {s}\n", .{command});
    try testing.expectEqual(expected.len, steps.len);
    for (expected, steps) |text, step| {
        try testing.expectEqualStrings(text, try arena.print("{s}|{s}|{s}", .{ @tagName(step.kind), step.command, step.target orelse "" }));
    }
}

test "install guard: finds what may change existing software" {
    // Commands the models really used.
    try expectSteps("mamba install -c bioconda blast=2.16.0 -y", &.{}, &.{"conda|mamba install -c bioconda blast=2.16.0 -y|"});
    try expectSteps("conda config --show channels; mamba install -y -n base -c conda-forge samtools 2>&1 | tail -30", &.{}, &.{"conda|mamba install -y -n base -c conda-forge samtools|base"});
    try expectSteps("python3 -m pip install --no-deps -q -e .", &.{}, &.{"pip|python3 -m pip install --no-deps -e .|"});
    try expectSteps("uv pip install --system clusterProfiler==4.14.0", &.{}, &.{"pip|uv pip install --system clusterProfiler==4.14.0|"});
    try expectSteps("nohup bash -lc \"mamba install -y blast\" > log 2>&1 &", &.{}, &.{"conda|mamba install -y blast|"});
    try expectSteps("timeout 600 conda install \\\n  -y blast", &.{}, &.{"conda|conda install -y blast|"});
    try expectSteps("(conda remove -y blast)", &.{}, &.{"conda|conda remove -y blast|"});
    try expectSteps("conda env remove -n of -y", &.{}, &.{"env_remove|conda env remove -n of -y|of"});
    try expectSteps("conda run -n of pip uninstall -y numpy", &.{}, &.{"pip_remove|conda run -n of pip uninstall -y numpy|of"});
}

test "install guard: leaves everything else alone" {
    for ([_][]const u8{
        "conda search blast",             "mamba install -y blast --dry-run", "pip download numpy", "echo conda install blast",
        "pip install --target ~/x numpy", "conda list | grep install",        "conda env list",     "conda create --help",
    }) |command| try expectSteps(command, &.{}, &.{});
}

test "install guard: the agent's own environments are not asked about" {
    // The creation itself is checked, in case the environment exists.
    try expectSteps("conda create -y -n b16 && conda activate b16 && conda install -y blast && conda deactivate && conda install -y perl", &.{}, &.{ "env_create|conda create -y -n b16|b16", "conda|conda install -y perl|" });
    try expectSteps("mamba install -n b16 -y blast; conda run -n b16 pip install x; conda env remove -n b16", &.{"b16"}, &.{});
    try expectSteps("python3 -m venv ~/v/a && ~/v/a/bin/pip install numpy && source ~/v/a/bin/activate && pip install scipy", &.{}, &.{});
    try testing.expect(owns(&.{"b16"}, "/home/me/miniforge3/envs/b16"));
    try testing.expect(!owns(&.{"b16"}, "/home/me/miniforge3/envs/b160"));
    try testing.expect(!owns(&.{"b16"}, "/home/me/miniforge3"));
    try testing.expect(owns(&.{"~/v/a"}, "/home/me/v/a/lib/python3.12/site-packages/pip"));
    try testing.expect(!owns(&.{"~/v/a"}, "/home/me/v/ab"));
}

test "install guard: environments created earlier, but not when the command was held back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const calls = try arena.alloc(protocol.ToolCall, 2);
    for (calls, [_][]const u8{ "{\"command\":\"mamba create -y -p ~/envs/new x\"}", "{\"command\":\"conda create -y -n of x\"}" }) |*call, arguments| {
        call.* = .{ .id = try arena.dupe(u8, "c"), .name = try arena.dupe(u8, "ssh_session_exec"), .arguments = try arena.dupe(u8, arguments) };
    }
    const messages = [_]protocol.RequestMessage{
        .{ .role = .assistant, .content = try arena.dupe(u8, ""), .tool_calls = calls },
        .{ .role = .tool, .content = try arena.dupe(u8, "exit_status=0") },
        .{ .role = .tool, .content = try arena.dupe(u8, NOT_RUN ++ "this would replace …") },
    };
    const own = try createdEnvironments(arena, &messages);
    try testing.expectEqual(@as(usize, 1), own.len);
    try testing.expectEqualStrings("~/envs/new", own[0]);
}

test "install guard: version order" {
    for ([_][2][]const u8{
        .{ "2.16.0", "2.17.0" }, .{ "2.9", "2.10" },  .{ "22.4", "24.0" },   .{ "1.1.1", "1.1.1w" },
        .{ "1.0rc1", "1.0" },    .{ "1.0", "1.0.1" }, .{ "2024a", "2024b" },
    }) |pair| {
        try testing.expect(isOlder(pair[0], pair[1]));
        try testing.expect(!isOlder(pair[1], pair[0]));
    }
    try testing.expect(!isOlder("1.0", "1.0.0") and !isOlder("1.0.0", "1.0"));
}

/// Runs the probe in a real shell where `tool` is a script that prints `says`.
fn probeWith(arena: Allocator, tool: []const u8, says: []const u8, command: []const u8) !Plan {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(app_io.io(), ".", testing.allocator);
    defer testing.allocator.free(dir);
    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = tool, .data = says, .flags = .{ .permissions = .executable_file } });
    const steps = try findSteps(arena, command, &.{});
    try testing.expectEqual(@as(usize, 1), steps.len);
    const probe = try allocProbe(arena, 7, steps[0]);
    const script = try arena.print("PATH='{s}':$PATH; TMPDIR='{s}'; export PATH TMPDIR\n{s}", .{ dir, dir, probe });
    const result = try exec.runShellCommand(testing.allocator, script, null, 64 * 1024, 30_000, null);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    return parsePlan(arena, 7, try arena.dupe(u8, result.stdout), steps[0], &.{});
}

test "install guard: a conda dry run that downgrades and removes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Entries as conda and mamba print them; mamba lists LINK first.
    const says =
        \\#!/bin/sh
        \\case "$*" in *"--dry-run --json"*) ;; *) echo "changed something" >&2; exit 9 ;; esac
        \\cat <<'J'
        \\{
        \\  "actions": {
        \\    "FETCH": [ ],
        \\    "LINK": [
        \\      {
        \\        "depends": [
        \\          "wget"
        \\        ],
        \\        "name": "entrez-direct",
        \\        "version": "22.4"
        \\      },
        \\      {
        \\        "name": "blast",
        \\        "version": "2.16.0"
        \\      },
        \\      {
        \\        "name": "openssl",
        \\        "version": "3.5.1"
        \\      }
        \\    ],
        \\    "PREFIX": "/home/me/miniforge3",
        \\    "UNLINK": [
        \\      { "x": 1,
        \\        "name": "entrez-direct",
        \\        "version": "24.0"
        \\      },
        \\      {
        \\        "name": "blast",
        \\        "version": "2.17.0"
        \\      },
        \\      {
        \\        "name": "openssl",
        \\        "version": "3.5.0"
        \\      },
        \\      {
        \\        "name": "igblast",
        \\        "version": "1.22"
        \\      }
        \\    ]
        \\  },
        \\  "success": true
        \\}
        \\J
        \\
    ;
    const plan = try probeWith(arena, "mamba", says, "cd / && mamba install -y -c bioconda blast=2.16.0 2>&1 | tail -5");
    try testing.expect(plan.finished and plan.needsConsent() and !plan.slow);
    try testing.expectEqual(@as(usize, 3), plan.changes.len);
    try testing.expectEqual(@as(usize, 1), plan.updates);
    try testing.expectEqualStrings("blast", plan.changes[0].name);
    try testing.expectEqualStrings("/home/me/miniforge3", plan.prefix);

    const question = try allocQuestion(arena, "mamba install blast=2.16.0", plan);
    try testing.expect(std.mem.indexOf(u8, question, "- blast 2.17.0 -> 2.16.0 (downgrade)\n") != null);
    try testing.expect(std.mem.indexOf(u8, question, "- igblast 1.22: removed\n") != null);
    const refusal = try allocRefusal(arena, plan, .{ .custom = "你看着办" });
    try testing.expectStringStartsWith(refusal, NOT_RUN);
    try testing.expect(std.mem.indexOf(u8, refusal, "The user answered: \"你看着办\"") != null);
    try testing.expect(!agreed(.{ .option_index = 0 }) and agreed(.{ .option_index = 1 }) and !agreed(.cancelled));

    // Its own environment, found out only by the dry run.
    const steps = try findSteps(arena, "mamba install blast=2.16.0", &.{});
    const own = try parsePlan(arena, 7, "@@PLAN7 P /m/envs/b16\n@@PLAN7 C blast 2.17.0 2.16.0\n@@PLAN7 end\n", steps[0], &.{"b16"});
    try testing.expect(own.finished and !own.needsConsent());
}

test "install guard: pip, existing environments and unknown managers" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pip =
        \\#!/bin/sh
        \\case "$*" in
        \\  --version) echo "pip 25.2 from /home/me/lib/python3.12/site-packages/pip (python 3.12)" ;;
        \\  list*) printf 'idna==3.11\nRuamel.Yaml==0.18\nnumpy==2.1.0\n' ;;
        \\  *--dry-run*) echo "Collecting idna"; echo "Would install idna-3.4 new-pkg-1.0 numpy-2.2.0 ruamel_yaml-0.17" ;;
        \\  *) echo changed >&2; exit 9 ;;
        \\esac
        \\
    ;
    const plan = try probeWith(arena, "pip", pip, "pip install -q 'idna==3.4' helper");
    try testing.expectEqual(@as(usize, 2), plan.changes.len);
    try testing.expectEqual(@as(usize, 1), plan.updates);
    try testing.expectEqualStrings("idna", plan.changes[0].name);
    try testing.expectEqualStrings("0.17", plan.changes[1].new);
    try testing.expectEqualStrings("/home/me/lib/python3.12/site-packages", plan.prefix);
    const removal = try probeWith(arena, "pip", pip, "pip uninstall -y numpy absent");
    try testing.expectEqual(@as(usize, 1), removal.changes.len);
    try testing.expectEqualStrings("2.1.0", removal.changes[0].old);

    const conda = "#!/bin/sh\nprintf '# conda environments:\\n#\\nbase  *  /m\\nof       /m/envs/of\\n'\n";
    const replaced = try probeWith(arena, "conda", conda, "conda create -y -n of blast");
    try testing.expect(replaced.whole);
    try testing.expectEqualStrings("/m/envs/of", replaced.prefix);
    try testing.expect(!(try probeWith(arena, "conda", conda, "conda create -y -n new blast")).needsConsent());
    // The manager fails, and so will the command itself.
    const failed = try probeWith(arena, "conda", "#!/bin/sh\nexit 1\n", "conda install -y nothing");
    try testing.expect(failed.finished and !failed.needsConsent());
}

const FakeUser = struct {
    answer: types.AskResult,
    asked: usize = 0,

    fn ask(ctx: *anyopaque, _: []const u8, _: []const types.QuestionOption) types.AskResult {
        const self: *FakeUser = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return self.answer;
    }
    fn approve(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) bool {
        return true;
    }
    fn cancelled(_: *anyopaque) bool {
        return false;
    }
};

test "install guard: asks even with full permission, and runs only what the user agreed to" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
    defer a.free(dir);
    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "pip", .data =
        \\#!/bin/sh
        \\case "$*" in
        \\  --version) ;;
        \\  list*) echo idna==3.11 ;;
        \\  *--dry-run*) echo "Would install idna-3.4" ;;
        \\  *) echo really installed ;;
        \\esac
        \\
    , .flags = .{ .permissions = .executable_file } });
    const command = try a.print("export PATH='{s}':$PATH; pip install idna==3.4", .{dir});
    defer a.free(command);
    const Case = struct { on: bool = true, answer: types.AskResult, asked: usize, runs: bool };
    for ([_]Case{
        .{ .answer = .{ .option_index = 0 }, .asked = 1, .runs = false },
        .{ .answer = .{ .custom = "装个新的就行" }, .asked = 1, .runs = false },
        .{ .answer = .cancelled, .asked = 1, .runs = false },
        .{ .answer = .{ .option_index = 1 }, .asked = 1, .runs = true },
        .{ .on = false, .answer = .cancelled, .asked = 0, .runs = true },
    }) |case| {
        var user = FakeUser{ .answer = case.answer };
        const ctx = types.ToolContext{
            .allocator = a,
            .ctx = &user,
            .tool_host = null,
            .tool_snapshot = null,
            .settings = .{ .permission = .full, .install_check = case.on },
            .approve = FakeUser.approve,
            .cancelled = FakeUser.cancelled,
            .ask = FakeUser.ask,
        };
        const result = try exec.localCommandExec(&ctx, command, null, 30_000);
        defer a.free(result);
        try testing.expectEqual(case.asked, user.asked);
        try testing.expectEqual(case.runs, std.mem.indexOf(u8, result, "really installed") != null);
        try testing.expectEqual(!case.runs, std.mem.startsWith(u8, result, NOT_RUN));
    }
}
