const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("../runtime.zig");
const dirs = @import("../platform/dirs.zig");
const atomic_file = @import("../platform/atomic_file.zig");
const Provider = @import("protocol.zig").Provider;
const Action = @import("client.zig").SkillAction;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const document = @embedFile("wispterm/SKILL.md");
const events = [_][]const u8{ "SessionStart", "SessionEnd" };

pub fn run(arena: Allocator, action: Action) ![]const u8 {
    if (action == .print) return document;
    const home = try dirs.homeDir(arena);
    const exe = try std.process.executablePathAlloc(runtime.io(), arena);
    return manage(arena, action, exe, .{
        .home = home,
        .claude = try configRoot(arena, "CLAUDE_CONFIG_DIR", home, ".claude"),
        .codex = try configRoot(arena, "CODEX_HOME", home, ".codex"),
    });
}

const Roots = struct { home: []const u8, claude: []const u8, codex: []const u8 };

fn configRoot(arena: Allocator, name: []const u8, home: []const u8, default: []const u8) ![]const u8 {
    const value = runtime.environ().getAlloc(arena, name) catch |err| switch (err) {
        error.EnvironmentVariableMissing => "",
        else => return err,
    };
    if (value.len != 0) return value;
    return std.fs.path.join(arena, &.{ home, default });
}

fn manage(arena: Allocator, action: Action, exe: []const u8, roots: Roots) ![]const u8 {
    for ([_][]const u8{ roots.home, roots.claude, roots.codex }) |root| {
        if (!std.fs.path.isAbsolute(root)) return error.ExpectedAbsoluteConfigDirectory;
    }
    const targets = [_]Target{
        try Target.prepare(arena, action, .claude_code, exe, roots.claude, roots.claude, "settings.json"),
        try Target.prepare(arena, action, .codex, exe, try std.fs.path.join(arena, &.{ roots.home, ".agents" }), roots.codex, "hooks.json"),
    };
    var output: std.ArrayListUnmanaged(u8) = .empty;
    for (targets) |target| {
        try target.apply(arena, action);
        try output.print(arena, "{s}: skill={s} SessionStart={s} SessionEnd={s}\n  {s}\n  {s}\n", .{
            @tagName(target.provider),
            @tagName(target.skill_state),
            presence(target.present[0]),
            presence(target.present[1]),
            target.skill_path,
            target.config_path,
        });
    }
    if (action != .remove) try output.appendSlice(arena, "Review the hooks in Codex with /hooks. Pane control requires agent-control-enabled = true and a WispTerm restart.\n");
    return output.items;
}

fn presence(present: bool) []const u8 {
    return if (present) "installed" else "missing";
}

const Target = struct {
    provider: Provider,
    skill_path: []const u8,
    config_path: []const u8,
    skill_state: enum { installed, missing, modified },
    skill_change: bool = false,
    present: [events.len]bool = @splat(false),
    original: ?[]const u8,
    replacement: ?[]const u8 = null,

    fn prepare(arena: Allocator, action: Action, provider: Provider, exe: []const u8, skill_root: []const u8, config_root: []const u8, filename: []const u8) !Target {
        const skill_dir = try std.fs.path.join(arena, &.{ skill_root, "skills", "wispterm" });
        if (try statKind(skill_dir)) |kind| {
            if (kind != .directory) return error.ExpectedSkillDirectory;
        }
        const skill_path = try std.fs.path.join(arena, &.{ skill_dir, "SKILL.md" });
        const config_path = try std.fs.path.join(arena, &.{ config_root, filename });
        const installed = try read(arena, skill_path);
        var target: Target = .{
            .provider = provider,
            .skill_path = skill_path,
            .config_path = config_path,
            .skill_state = if (installed) |data| if (std.mem.eql(u8, data, document)) .installed else .modified else .missing,
            .original = try read(arena, config_path),
        };
        if (action == .setup and target.skill_state == .modified) return error.ExistingSkillDiffers;
        target.skill_change = (action == .setup and target.skill_state == .missing) or
            (action == .remove and target.skill_state == .installed);
        if (target.skill_change) target.skill_state = if (action == .setup) .installed else .missing;

        const raw = std.mem.trimStart(u8, target.original orelse "{}", " \t\r\n");
        var root = try std.json.parseFromSliceLeaky(Value, arena, if (raw.len == 0) "{}" else raw, .{ .parse_numbers = false });
        if (root != .object) return error.InvalidSettingsObject;
        const hooks = (try root.object.getOrPutValue(arena, "hooks", .{ .object = .empty })).value_ptr;
        if (hooks.* != .object) return error.InvalidHooksObject;
        const handler = try hookHandler(arena, provider, exe);
        var changed = false;
        for (events, 0..) |event, index| {
            const entry = try hooks.object.getOrPutValue(arena, event, .{ .array = .init(arena) });
            const groups = entry.value_ptr;
            if (groups.* != .array) return error.InvalidHookGroups;
            const was_empty = groups.array.items.len == 0;
            var group_index = groups.array.items.len;
            while (group_index > 0) {
                group_index -= 1;
                const group = groups.array.items[group_index];
                if (group != .object) return error.InvalidHookGroup;
                const commands = group.object.getPtr("hooks") orelse return error.InvalidHookGroup;
                if (commands.* != .array) return error.InvalidHookGroup;
                var command_index = commands.array.items.len;
                var removed = false;
                while (command_index > 0) {
                    command_index -= 1;
                    if (!sameHandler(commands.array.items[command_index], handler)) continue;
                    if (action != .remove) {
                        target.present[index] = true;
                        continue;
                    }
                    _ = commands.array.orderedRemove(command_index);
                    removed = true;
                    changed = true;
                }
                if (removed and commands.array.items.len == 0) _ = groups.array.orderedRemove(group_index);
            }
            if (action == .setup and !target.present[index]) {
                var group: Value = .{ .object = .empty };
                var commands = std.json.Array.init(arena);
                try commands.append(handler);
                try group.object.put(arena, "hooks", .{ .array = commands });
                try groups.array.append(group);
                target.present[index] = true;
                changed = true;
            }
            if (groups.array.items.len == 0 and (!entry.found_existing or !was_empty)) _ = hooks.object.orderedRemove(event);
        }
        if (changed) {
            if (hooks.object.count() == 0) _ = root.object.orderedRemove("hooks");
            const encoded = try std.json.Stringify.valueAlloc(arena, root, .{ .whitespace = .indent_2 });
            target.replacement = try arena.print("{s}\n", .{encoded});
        }
        return target;
    }

    fn apply(self: Target, arena: Allocator, action: Action) !void {
        if (self.skill_change and action == .setup) {
            if (try read(arena, self.skill_path) != null) return error.SkillChanged;
            try atomic_file.writeFileReplaceSafeWithOptions(self.skill_path, document, .{ .mode = 0o600 });
        }
        if (self.replacement) |replacement| {
            const current = try read(arena, self.config_path);
            if (self.original) |original| {
                if (!std.mem.eql(u8, original, current orelse return error.SettingsChanged)) return error.SettingsChanged;
            } else if (current != null) return error.SettingsChanged;
            try atomic_file.writeFileReplaceSafeWithOptions(self.config_path, replacement, .{ .mode = 0o600 });
        }
        if (self.skill_change and action == .remove) {
            if (!std.mem.eql(u8, document, (try read(arena, self.skill_path)) orelse return)) return error.SkillChanged;
            try std.Io.Dir.cwd().deleteFile(runtime.io(), self.skill_path);
            std.Io.Dir.cwd().deleteDir(runtime.io(), std.fs.path.dirname(self.skill_path).?) catch {};
        }
    }
};

fn statKind(path: []const u8) !?std.Io.File.Kind {
    const stat = std.Io.Dir.cwd().statFile(runtime.io(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return stat.kind;
}

fn read(arena: Allocator, path: []const u8) !?[]const u8 {
    const kind = try statKind(path) orelse return null;
    if (kind != .file) return error.ExpectedRegularFile;
    return try std.Io.Dir.cwd().readFileAlloc(runtime.io(), path, arena, .limited(4 * 1024 * 1024));
}

fn hookHandler(arena: Allocator, provider: Provider, exe: []const u8) !Value {
    if (std.mem.indexOfAny(u8, exe, "\r\n") != null) return error.UnsupportedExecutablePath;
    const windows = builtin.os.tag == .windows;
    const direct = windows and provider == .claude_code;
    const command = if (direct) exe else if (windows) windows_command: {
        if (std.mem.indexOfAny(u8, exe, "\"%!") != null) return error.UnsupportedExecutablePath;
        break :windows_command try arena.print("\"{s}\" skill hook {s}", .{ exe, @tagName(provider) });
    } else try arena.print("'{s}' skill hook {s}", .{ try std.mem.replaceOwned(u8, arena, exe, "'", "'\\''"), @tagName(provider) });
    var handler: Value = .{ .object = .empty };
    try handler.object.put(arena, "type", .{ .string = "command" });
    try handler.object.put(arena, "command", .{ .string = command });
    if (direct) {
        var args = std.json.Array.init(arena);
        for ([_][]const u8{ "skill", "hook", @tagName(provider) }) |arg| try args.append(.{ .string = arg });
        try handler.object.put(arena, "args", .{ .array = args });
    }
    try handler.object.put(arena, "timeout", .{ .number_string = "3" });
    return handler;
}

fn sameHandler(candidate: Value, handler: Value) bool {
    if (candidate != .object or candidate.object.count() != handler.object.count()) return false;
    var fields = handler.object.iterator();
    while (fields.next()) |entry| {
        const value = candidate.object.get(entry.key_ptr.*) orelse return false;
        switch (entry.value_ptr.*) {
            .string => |expected| if (value != .string or !std.mem.eql(u8, expected, value.string)) return false,
            .number_string => |expected| if (value != .number_string or !std.mem.eql(u8, expected, value.number_string)) return false,
            .array => |args| {
                if (value != .array or value.array.items.len != args.items.len) return false;
                for (value.array.items, args.items) |arg, expected| {
                    if (arg != .string or !std.mem.eql(u8, arg.string, expected.string)) return false;
                }
            },
            else => return false,
        }
    }
    return true;
}

fn testRoots(arena: Allocator, dir: std.Io.Dir) !Roots {
    const home = try dir.realPathFileAlloc(runtime.io(), ".", arena);
    return .{
        .home = home,
        .claude = try std.fs.path.join(arena, &.{ home, "claude" }),
        .codex = try std.fs.path.join(arena, &.{ home, "codex" }),
    };
}

test "skill offline lifecycle merges without duplicating or deleting user data" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const roots = try testRoots(alloc, tmp.dir);
    const exe = try std.fs.path.join(alloc, &.{ roots.home, "agent's tools", "wisptermctl" });
    const io = runtime.io();
    const before = try manage(alloc, .status, exe, roots);
    try std.testing.expectEqual(2, std.mem.count(u8, before, "skill=missing"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "claude", .{}));
    try tmp.dir.createDirPath(io, "claude");
    const existing =
        \\{"other":1.002300,"hooks":{"SessionStart":[{"matcher":"resume","hooks":[{"type":"command","command":"mine"}]}],"Stop":[]}}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "claude/settings.json", .data = existing });
    const setup = try manage(alloc, .setup, exe, roots);
    const settings = try tmp.dir.readFileAlloc(io, "claude/settings.json", alloc, .limited(4096));
    const hooks = try tmp.dir.readFileAlloc(io, "codex/hooks.json", alloc, .limited(4096));
    try std.testing.expectEqual(2, std.mem.count(u8, setup, "skill=installed SessionStart=installed SessionEnd=installed"));
    try std.testing.expectEqualStrings(setup, try manage(alloc, .status, exe, roots));
    try std.testing.expectEqualStrings(setup, try manage(alloc, .setup, exe, roots));
    try std.testing.expectEqualStrings(settings, try tmp.dir.readFileAlloc(io, "claude/settings.json", alloc, .limited(4096)));
    try std.testing.expectEqualStrings(hooks, try tmp.dir.readFileAlloc(io, "codex/hooks.json", alloc, .limited(4096)));
    try std.testing.expectEqual(2, std.mem.count(u8, hooks, "skill hook codex"));
    try std.testing.expect(std.mem.indexOf(u8, hooks, "\"args\"") == null);
    inline for (.{ "claude/skills/wispterm/SKILL.md", ".agents/skills/wispterm/SKILL.md" }) |path| {
        try std.testing.expectEqualStrings(try run(alloc, .print), try tmp.dir.readFileAlloc(io, path, alloc, .limited(4096)));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = ".agents/skills/wispterm/SKILL.md", .data = "user edition" });
    try std.testing.expectError(error.ExistingSkillDiffers, manage(alloc, .setup, exe, roots));
    const removed = try manage(alloc, .remove, exe, roots);
    try std.testing.expectEqualStrings(removed, try manage(alloc, .remove, exe, roots));
    try std.testing.expect(std.mem.indexOf(u8, removed, "skill=modified") != null);
    try std.testing.expectEqualStrings("user edition", try tmp.dir.readFileAlloc(io, ".agents/skills/wispterm/SKILL.md", alloc, .limited(4096)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "claude/skills/wispterm/SKILL.md", .{}));
    const after = try tmp.dir.readFileAlloc(io, "claude/settings.json", alloc, .limited(4096));
    const root = try std.json.parseFromSliceLeaky(Value, alloc, after, .{ .parse_numbers = false });
    try std.testing.expectEqualStrings(existing, try std.json.Stringify.valueAlloc(alloc, root, .{}));
}

test "skill setup validates both providers before writing any file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const roots = try testRoots(alloc, tmp.dir);
    const io = runtime.io();
    try tmp.dir.createDirPath(io, "codex");
    for ([_][]const u8{ "{", "[]", "{\"hooks\":false}", "{\"hooks\":{\"SessionStart\":{}}}", "{\"hooks\":{},\"hooks\":{}}" }) |bad| {
        try tmp.dir.writeFile(io, .{ .sub_path = "codex/hooks.json", .data = bad });
        if (manage(alloc, .setup, "wisptermctl", roots)) |_| return error.ExpectedInvalidData else |_| {}
        try std.testing.expectEqualStrings(bad, try tmp.dir.readFileAlloc(io, "codex/hooks.json", alloc, .limited(4096)));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "claude", .{}));
    }
}
