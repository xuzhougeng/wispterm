const app_io = @import("../runtime.zig");
const std = @import("std");

pub const MAX_SKILL_MD_BYTES: usize = 256 * 1024;

pub const LookupError = error{
    SkillNotFound,
    DuplicateSkillName,
    InvalidSkillMarkdown,
    SkillTooLarge,
};

pub const SkillMeta = struct {
    name: []u8,
    description: []u8,
    dir_name: []u8,
    rel_dir: []u8,

    pub fn deinit(self: *SkillMeta, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        allocator.free(self.dir_name);
        allocator.free(self.rel_dir);
        self.* = undefined;
    }
};

pub const Snapshot = struct {
    name: []u8,
    source: []u8,
    hash_hex: [16]u8,
    content: []u8,

    pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.source);
        allocator.free(self.content);
        self.* = undefined;
    }
};

pub fn listSkills(
    allocator: std.mem.Allocator,
    root_dir: std.Io.Dir,
    skills_rel: []const u8,
) ![]SkillMeta {
    const dir_names = try collectSkillDirNames(allocator, root_dir, skills_rel);
    defer freeStringList(allocator, dir_names);

    var skills: std.ArrayListUnmanaged(SkillMeta) = .empty;
    errdefer {
        for (skills.items) |*skill| skill.deinit(allocator);
        skills.deinit(allocator);
    }

    var skills_dir = openSkillsDir(root_dir, skills_rel) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc(SkillMeta, 0),
        else => return err,
    };
    defer skills_dir.close(app_io.io());

    for (dir_names) |dir_name| {
        var skill_dir = try skills_dir.openDir(app_io.io(), dir_name, .{});
        defer skill_dir.close(app_io.io());

        const bytes = try readSkillMarkdown(allocator, skill_dir) orelse continue;
        defer allocator.free(bytes);

        var meta = try parseSkillMeta(allocator, bytes, skills_rel, dir_name);
        skills.append(allocator, meta) catch |err| {
            meta.deinit(allocator);
            return err;
        };
    }

    std.sort.insertion(SkillMeta, skills.items, {}, skillLessThan);
    return skills.toOwnedSlice(allocator);
}

pub fn freeSkillList(allocator: std.mem.Allocator, list: []SkillMeta) void {
    for (list) |*skill| skill.deinit(allocator);
    allocator.free(list);
}

pub fn loadSkillSnapshot(
    allocator: std.mem.Allocator,
    root_dir: std.Io.Dir,
    skills_rel: []const u8,
    skill_name: []const u8,
) !Snapshot {
    const dir_names = try collectSkillDirNames(allocator, root_dir, skills_rel);
    defer freeStringList(allocator, dir_names);

    var skills_dir = openSkillsDir(root_dir, skills_rel) catch |err| switch (err) {
        error.FileNotFound => return LookupError.SkillNotFound,
        else => return err,
    };
    defer skills_dir.close(app_io.io());

    var candidate: ?SkillCandidate = null;
    errdefer if (candidate) |*found| found.deinit(allocator);

    for (dir_names) |dir_name| {
        var skill_dir = try skills_dir.openDir(app_io.io(), dir_name, .{});
        defer skill_dir.close(app_io.io());

        const bytes = try readSkillMarkdown(allocator, skill_dir) orelse continue;

        var meta = parseSkillMeta(allocator, bytes, skills_rel, dir_name) catch |err| switch (err) {
            LookupError.InvalidSkillMarkdown => {
                allocator.free(bytes);
                if (std.mem.eql(u8, dir_name, skill_name)) return LookupError.InvalidSkillMarkdown;
                continue;
            },
            else => {
                allocator.free(bytes);
                return err;
            },
        };

        const matches_name = std.mem.eql(u8, meta.name, skill_name);
        const matches_dir = std.mem.eql(u8, meta.dir_name, skill_name);
        if (!matches_name and !matches_dir) {
            meta.deinit(allocator);
            allocator.free(bytes);
            continue;
        }

        if (candidate) |*found| {
            meta.deinit(allocator);
            allocator.free(bytes);
            found.deinit(allocator);
            candidate = null;
            return LookupError.DuplicateSkillName;
        }

        candidate = .{ .meta = meta, .bytes = bytes };
    }

    var found = candidate orelse return LookupError.SkillNotFound;
    candidate = null;
    defer found.deinit(allocator);

    var hash_hex: [16]u8 = undefined;
    writeHashHex(&hash_hex, found.bytes);

    const name = try allocator.dupe(u8, found.meta.name);
    errdefer allocator.free(name);
    const source = try allocator.dupe(u8, found.meta.rel_dir);
    errdefer allocator.free(source);
    const content = try allocator.print(
        "# Skill: {s}\nsource: {s}\nhash: {s}\n\n{s}",
        .{ found.meta.name, found.meta.rel_dir, hash_hex[0..], found.bytes },
    );
    errdefer allocator.free(content);

    return .{
        .name = name,
        .source = source,
        .hash_hex = hash_hex,
        .content = content,
    };
}

const SkillCandidate = struct {
    meta: SkillMeta,
    bytes: []u8,

    fn deinit(self: *SkillCandidate, allocator: std.mem.Allocator) void {
        self.meta.deinit(allocator);
        allocator.free(self.bytes);
        self.* = undefined;
    }
};

fn collectSkillDirNames(
    allocator: std.mem.Allocator,
    root_dir: std.Io.Dir,
    skills_rel: []const u8,
) ![][]u8 {
    var skills_dir = openSkillsDir(root_dir, skills_rel) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc([]u8, 0),
        else => return err,
    };
    defer skills_dir.close(app_io.io());

    var names: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer deinitStringArrayList(allocator, &names);

    var it = skills_dir.iterate();
    while (try it.next(app_io.io())) |entry| {
        if (entry.kind != .directory) continue;
        const name = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name);
        try names.append(allocator, name);
    }

    std.sort.insertion([]u8, names.items, {}, stringLessThan);
    return names.toOwnedSlice(allocator);
}

fn freeStringList(allocator: std.mem.Allocator, list: [][]u8) void {
    for (list) |item| allocator.free(item);
    allocator.free(list);
}

fn deinitStringArrayList(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged([]u8)) void {
    for (list.items) |item| allocator.free(item);
    list.deinit(allocator);
}

fn openSkillsDir(root_dir: std.Io.Dir, skills_rel: []const u8) !std.Io.Dir {
    if (skills_rel.len == 0) return root_dir.openDir(app_io.io(), ".", .{ .iterate = true });
    return root_dir.openDir(app_io.io(), skills_rel, .{ .iterate = true });
}

fn readSkillMarkdown(allocator: std.mem.Allocator, skill_dir: std.Io.Dir) !?[]u8 {
    var file = skill_dir.openFile(app_io.io(), "SKILL.md", .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(app_io.io());

    const stat = try file.stat(app_io.io());
    if (stat.size > MAX_SKILL_MD_BYTES) return LookupError.SkillTooLarge;

    return try app_io.readToEndAlloc(file, allocator, MAX_SKILL_MD_BYTES);
}

fn parseSkillMeta(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    skills_rel: []const u8,
    dir_name: []const u8,
) !SkillMeta {
    const frontmatter = frontmatterSlice(bytes) orelse return LookupError.InvalidSkillMarkdown;

    var parsed_name: ?[]const u8 = null;
    var inline_description: ?[]const u8 = null;
    var folded_description: ?[]u8 = null;
    errdefer if (folded_description) |d| allocator.free(d);

    var pos: usize = 0;
    while (pos < frontmatter.len) {
        const line_end = std.mem.indexOfScalarPos(u8, frontmatter, pos, '\n') orelse frontmatter.len;
        const raw_line = frontmatter[pos..line_end];
        pos = if (line_end < frontmatter.len) line_end + 1 else frontmatter.len;

        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        const colon_idx = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon_idx], " \t");
        const value = std.mem.trim(u8, line[colon_idx + 1 ..], " \t");

        if (std.mem.eql(u8, key, "name")) {
            parsed_name = value;
        } else if (std.mem.eql(u8, key, "description")) {
            if (isBlockScalarHeader(value)) {
                // YAML block scalar (">" folded / "|" literal): the real text
                // lives on the following more-indented lines. Fold it into one
                // line so the single-row suggestion popup and `/skills` listing
                // (which terminates each entry with "\n") stay intact.
                const key_indent = leadingWhitespace(raw_line);
                if (folded_description) |d| allocator.free(d);
                folded_description = try foldBlockScalar(allocator, frontmatter, &pos, key_indent);
                inline_description = null;
            } else {
                inline_description = value;
                if (folded_description) |d| {
                    allocator.free(d);
                    folded_description = null;
                }
            }
        }
    }

    const name_value = if (parsed_name) |name|
        if (name.len == 0) dir_name else name
    else
        dir_name;

    const name = try allocator.dupe(u8, name_value);
    errdefer allocator.free(name);
    const description: []u8 = if (folded_description) |d| desc: {
        folded_description = null; // ownership moves into the returned SkillMeta
        break :desc d;
    } else try allocator.dupe(u8, inline_description orelse "");
    errdefer allocator.free(description);
    const dir_name_copy = try allocator.dupe(u8, dir_name);
    errdefer allocator.free(dir_name_copy);
    const rel_dir = try relativeSkillDir(allocator, skills_rel, dir_name);
    errdefer allocator.free(rel_dir);

    return .{
        .name = name,
        .description = description,
        .dir_name = dir_name_copy,
        .rel_dir = rel_dir,
    };
}

fn leadingWhitespace(line: []const u8) usize {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    return i;
}

fn isBlockScalarHeader(value: []const u8) bool {
    if (value.len == 0) return false;
    if (value[0] != '>' and value[0] != '|') return false;
    // Permit chomping ("+"/"-") and explicit-indent (digit) indicators only;
    // a value like ">text" is a plain scalar, not a block scalar header.
    for (value[1..]) |c| {
        switch (c) {
            '-', '+', '0'...'9' => {},
            else => return false,
        }
    }
    return true;
}

/// Fold the indented body of a YAML block scalar (whose ">"/"|" header was just
/// consumed) into a single line: content lines joined by single spaces, blank
/// lines dropped. `pos` starts on the first body line and is left on the first
/// line that dedents to the key's indent (the next key) or at end of input.
fn foldBlockScalar(
    allocator: std.mem.Allocator,
    frontmatter: []const u8,
    pos: *usize,
    key_indent: usize,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    while (pos.* < frontmatter.len) {
        const line_end = std.mem.indexOfScalarPos(u8, frontmatter, pos.*, '\n') orelse frontmatter.len;
        const raw_line = frontmatter[pos.*..line_end];
        const content = std.mem.trim(u8, raw_line, " \t\r");

        if (content.len != 0) {
            // A non-blank line indented no deeper than the key terminates the
            // block; leave `pos` on it so the caller parses it as the next key.
            if (leadingWhitespace(raw_line) <= key_indent) break;
            if (out.items.len != 0) try out.append(allocator, ' ');
            try out.appendSlice(allocator, content);
        }

        pos.* = if (line_end < frontmatter.len) line_end + 1 else frontmatter.len;
    }

    return out.toOwnedSlice(allocator);
}

fn frontmatterSlice(bytes: []const u8) ?[]const u8 {
    const rest = if (std.mem.startsWith(u8, bytes, "---\r\n"))
        bytes["---\r\n".len..]
    else if (std.mem.startsWith(u8, bytes, "---\n"))
        bytes["---\n".len..]
    else
        return null;

    const end_idx = std.mem.indexOf(u8, rest, "\n---\n") orelse
        std.mem.indexOf(u8, rest, "\n---\r\n") orelse
        return null;
    return rest[0..end_idx];
}

fn relativeSkillDir(
    allocator: std.mem.Allocator,
    skills_rel: []const u8,
    dir_name: []const u8,
) ![]u8 {
    if (skills_rel.len == 0) return allocator.dupe(u8, dir_name);
    return allocator.print("{s}/{s}", .{ skills_rel, dir_name });
}

fn writeHashHex(out: *[16]u8, bytes: []const u8) void {
    const hash = std.hash.Wyhash.hash(0, bytes);
    _ = std.mem.print(out, "{x:0>16}", .{hash}) catch unreachable;
}

fn skillLessThan(_: void, a: SkillMeta, b: SkillMeta) bool {
    const name_order = std.mem.order(u8, a.name, b.name);
    if (name_order != .eq) return name_order == .lt;
    return std.mem.order(u8, a.dir_name, b.dir_name) == .lt;
}

fn stringLessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

test "skill_registry: parses SKILL frontmatter and lists sorted skills" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(app_io.io(), "skills/pdf");
    try tmp.dir.writeFile(app_io.io(), .{
        .sub_path = "skills/pdf/SKILL.md",
        .data = "---\nname: pdf\ndescription: Work with PDF files.\n---\n# PDF\n",
    });

    const skills = try listSkills(std.testing.allocator, tmp.dir, "skills");
    defer freeSkillList(std.testing.allocator, skills);

    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("pdf", skills[0].name);
    try std.testing.expectEqualStrings("Work with PDF files.", skills[0].description);
    try std.testing.expectEqualStrings("pdf", skills[0].dir_name);
}

test "skill_registry: parses CRLF SKILL frontmatter" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(app_io.io(), "skills/pdf");
    try tmp.dir.writeFile(app_io.io(), .{
        .sub_path = "skills/pdf/SKILL.md",
        .data = "---\r\nname: pdf\r\ndescription: Work with PDF files.\r\n---\r\n# PDF\r\n",
    });

    const skills = try listSkills(std.testing.allocator, tmp.dir, "skills");
    defer freeSkillList(std.testing.allocator, skills);

    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("pdf", skills[0].name);
    try std.testing.expectEqualStrings("Work with PDF files.", skills[0].description);
}

test "skill_registry: folds a YAML block scalar description into one line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(app_io.io(), "skills/bear");
    try tmp.dir.writeFile(app_io.io(), .{
        .sub_path = "skills/bear/SKILL.md",
        .data = "---\n" ++
            "name: bear\n" ++
            "description: >\n" ++
            "  Find papers that argue against a claim.\n" ++
            "  Sort them by threat level.\n" ++
            "\n" ++
            "  Trigger when the user wants counter-evidence.\n" ++
            "---\n" ++
            "# Bear\n",
    });

    const skills = try listSkills(std.testing.allocator, tmp.dir, "skills");
    defer freeSkillList(std.testing.allocator, skills);

    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("bear", skills[0].name);
    try std.testing.expectEqualStrings(
        "Find papers that argue against a claim. Sort them by threat level. Trigger when the user wants counter-evidence.",
        skills[0].description,
    );
}

test "skill_registry: folds a literal block scalar description into one line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(app_io.io(), "skills/note");
    try tmp.dir.writeFile(app_io.io(), .{
        .sub_path = "skills/note/SKILL.md",
        .data = "---\n" ++
            "name: note\n" ++
            "description: |\n" ++
            "  First line.\n" ++
            "  Second line.\n" ++
            "---\n" ++
            "# Note\n",
    });

    const skills = try listSkills(std.testing.allocator, tmp.dir, "skills");
    defer freeSkillList(std.testing.allocator, skills);

    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("note", skills[0].name);
    try std.testing.expectEqualStrings("First line. Second line.", skills[0].description);
}

test "skill_registry: listSkills cleans up appended metadata on later error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(app_io.io(), "skills/a");
    try tmp.dir.createDirPath(app_io.io(), "skills/b");
    try tmp.dir.writeFile(app_io.io(), .{
        .sub_path = "skills/a/SKILL.md",
        .data = "---\nname: first\n---\n# First\n",
    });
    try tmp.dir.writeFile(app_io.io(), .{
        .sub_path = "skills/b/SKILL.md",
        .data = "# Missing frontmatter",
    });

    try std.testing.expectError(
        LookupError.InvalidSkillMarkdown,
        listSkills(std.testing.allocator, tmp.dir, "skills"),
    );
}

test "skill_registry: snapshot is deterministic and includes hash" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const skill_md = "---\nname: pdf\ndescription: PDF skill.\n---\n# PDF Body";
    try tmp.dir.createDirPath(app_io.io(), "skills/pdf");
    try tmp.dir.writeFile(app_io.io(), .{
        .sub_path = "skills/pdf/SKILL.md",
        .data = skill_md,
    });

    var snapshot = try loadSkillSnapshot(std.testing.allocator, tmp.dir, "skills", "pdf");
    defer snapshot.deinit(std.testing.allocator);
    var second_snapshot = try loadSkillSnapshot(std.testing.allocator, tmp.dir, "skills", "pdf");
    defer second_snapshot.deinit(std.testing.allocator);

    var hasher = std.hash.Wyhash.init(0);
    hasher.update(skill_md);
    var expected_hash: [16]u8 = undefined;
    _ = std.mem.print(&expected_hash, "{x:0>16}", .{hasher.final()}) catch unreachable;

    const expected_content = try std.testing.allocator.print(
        "# Skill: pdf\nsource: skills/pdf\nhash: {s}\n\n{s}",
        .{ expected_hash[0..], skill_md },
    );
    defer std.testing.allocator.free(expected_content);

    try std.testing.expectEqualStrings("pdf", snapshot.name);
    try std.testing.expectEqualStrings("skills/pdf", snapshot.source);
    try std.testing.expectEqualSlices(u8, expected_hash[0..], snapshot.hash_hex[0..]);
    try std.testing.expectEqualStrings(expected_content, snapshot.content);
    try std.testing.expectEqualSlices(u8, snapshot.hash_hex[0..], second_snapshot.hash_hex[0..]);
    try std.testing.expectEqualStrings(snapshot.content, second_snapshot.content);
}

test "skill_registry: duplicate names fail deterministically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(app_io.io(), "skills/a");
    try tmp.dir.createDirPath(app_io.io(), "skills/b");
    try tmp.dir.writeFile(app_io.io(), .{
        .sub_path = "skills/a/SKILL.md",
        .data = "---\nname: same\n---\n# A\n",
    });
    try tmp.dir.writeFile(app_io.io(), .{
        .sub_path = "skills/b/SKILL.md",
        .data = "---\nname: same\n---\n# B\n",
    });

    try std.testing.expectError(
        LookupError.DuplicateSkillName,
        loadSkillSnapshot(std.testing.allocator, tmp.dir, "skills", "same"),
    );
}

test "skill_registry: invalid markdown without frontmatter fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(app_io.io(), "skills/bad");
    try tmp.dir.writeFile(app_io.io(), .{
        .sub_path = "skills/bad/SKILL.md",
        .data = "# Missing frontmatter",
    });

    try std.testing.expectError(
        LookupError.InvalidSkillMarkdown,
        loadSkillSnapshot(std.testing.allocator, tmp.dir, "skills", "bad"),
    );
}

const EvalCase = struct {
    name: []const u8,
    skill: []const u8,
    expected_name: ?[]const u8 = null,
    expected_source: ?[]const u8 = null,
    expected_contains: ?[]const u8 = null,
};

test "skill_registry eval: fixture skills load expected snapshots" {
    const allocator = std.testing.allocator;
    const cases_bytes = try std.Io.Dir.cwd().readFileAlloc(app_io.io(), "tests/eval/skill-load-cases.json", allocator, .limited(64 * 1024));
    defer allocator.free(cases_bytes);

    var parsed = try std.json.parseFromSlice([]EvalCase, allocator, cases_bytes, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    for (parsed.value) |case| {
        if (case.expected_name) |expected_name| {
            var snapshot = try loadSkillSnapshot(allocator, std.Io.Dir.cwd(), "tests/eval/skills", case.skill);
            defer snapshot.deinit(allocator);

            try std.testing.expectEqualStrings(expected_name, snapshot.name);
            if (case.expected_source) |expected_source| {
                try std.testing.expectEqualStrings(expected_source, snapshot.source);
            }
            if (case.expected_contains) |needle| {
                try std.testing.expect(
                    std.mem.indexOf(u8, snapshot.content, needle) != null,
                );
            }
        } else {
            try std.testing.expectError(
                LookupError.SkillNotFound,
                loadSkillSnapshot(allocator, std.Io.Dir.cwd(), "tests/eval/skills", case.skill),
            );
        }
    }
}
