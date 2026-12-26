//! Notices when an install breaks software the user already had.
//!
//! A new program can work perfectly while a variable or PATH line written for
//! it makes every older copy fail. Looking at the new program never shows that.
//! Before the first command of a conversation that does more than look around,
//! WispTerm therefore notes what a new login finds: its environment and the
//! programs in PATH and in the conda environments. `usage_check` later takes the
//! programs that were just installed, looks up the older copies with the same
//! names, and runs each of them in the old and in the new login environment.
//! Different output means that the change reached software it should not.
//!
//! Before a reply is shown, the sweep makes the same list again and compares.
//! It does not matter how the software got there: a package manager, a script
//! from the internet and a file moved into PATH all leave the same trace.
//!
//! The notes stay on that machine, readable by the user only, because the login
//! environment may hold secrets. Only paths and the first line of a program's
//! output go to the model.
const std = @import("std");
const builtin = @import("builtin");
const app_io = @import("../runtime.zig");
const login_shell = @import("login_shell.zig");
const shell = @import("shell_text.zig");
const usage_review = @import("../assistant/conversation/usage_review.zig");
const types = @import("../assistant/conversation/types.zig");
const i18n = @import("../i18n.zig");

const Allocator = std.mem.Allocator;

pub const NOTE_TIMEOUT_MS: u32 = 90_000;

/// The sweep makes the list again and may run older copies.
pub const SWEEP_TIMEOUT_MS: u32 = 150_000;

/// Whether `command` may change which programs exist or how they start: package
/// managers, installers, startup files, and files put into or taken out of a
/// `bin` folder. Everyday work (git, scripts, data files) must not match, because
/// every match costs a list of the machine and a comparison before the reply. A
/// script that installs something without saying so in its name is not seen.
pub fn mayChange(command: []const u8) bool {
    if (usage_review.changesSetup(command)) return true;
    var segments = shell.Segments{ .text = command };
    while (segments.next()) |segment| {
        var words = shell.Words{ .text = segment };
        const name = while (words.next()) |word| {
            if (shell.isAssignment(word) or shell.inList(word, &.{ "sudo", "command", "time", "env", "nohup", "exec", "then", "do", "else", "if", "!", "{", "(" })) continue;
            break shell.baseName(word);
        } else continue;
        if (writesIntoBin(segment)) return true;
        const moves = shell.inList(name, &.{ "mv", "cp", "ln", "rm", "unlink", "install", "rsync", "tar", "unzip", "gunzip", "tee", "touch", "chmod" });
        const downloads = shell.inList(name, &.{ "curl", "wget", "aria2c" });
        const manages = shell.inList(name, &.{ "dpkg", "rpm", "update-alternatives", "sdk", "nvm", "pyenv", "rbenv", "npm", "pnpm" });
        const runs_script = std.mem.startsWith(u8, name, "python") or shell.inList(name, &.{ "bash", "sh", "zsh", "Rscript", "perl" });
        if (isInstaller(name)) return true;
        while (words.next()) |word| {
            const text = std.mem.trim(u8, word, "\"'");
            // Whatever comes next happens there, also in the next command.
            if (std.mem.eql(u8, name, "cd") and isBin(text)) return true;
            if ((moves or downloads) and isBin(text) and std.mem.indexOf(u8, text, "://") == null) return true;
            if (manages and shell.inList(text, &.{ "-i", "-U", "-e", "-r", "-g", "--global", "--set", "--config", "default", "use", "global" })) return true;
            if (runs_script and isInstaller(shell.baseName(text))) return true;
            if (shell.inList(text, &.{ "self-update", "selfupdate", "self_update" })) return true;
        }
    }
    return false;
}

/// `/x/bin` and everything below it.
fn isBin(path: []const u8) bool {
    return std.mem.endsWith(u8, path, "/bin") or std.mem.indexOf(u8, path, "/bin/") != null;
}

/// A script or program that installs something, by its name.
fn isInstaller(name: []const u8) bool {
    var buf: [128]u8 = undefined;
    const text = std.ascii.lowerString(&buf, name[0..@min(name.len, buf.len)]);
    return shell.containsAny(text, &.{ "install", "setup", "miniconda", "miniforge", "mambaforge", "anaconda3-" }) or std.mem.startsWith(u8, text, "bootstrap");
}

/// `>` into a file in a `bin` folder.
fn writesIntoBin(segment: []const u8) bool {
    var quote: u8 = 0;
    for (segment, 0..) |c, at| {
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '\'' or c == '"') {
            quote = c;
        } else if (c == '>') {
            var words = shell.Words{ .text = std.mem.trimStart(u8, segment[at + 1 ..], "> ") };
            if (isBin(std.mem.trim(u8, words.next() orelse "", "\"'"))) return true;
        }
    }
    return false;
}

/// Shell text for the notes of this conversation, without a suffix.
fn allocNotesPath(allocator: Allocator, conversation: []const u8) ![]u8 {
    return allocator.print("\"$HOME/.cache/wispterm/login-{x}\"", .{std.hash.Wyhash.hash(0, conversation)});
}

/// `$1` is the notes path. One line for each program: path|mtime|size|P or E,
/// P for PATH and E for a conda environment. PATH order is kept.
const LIST_SH =
    \\LC_ALL=C; export LC_ALL
    \\if stat -Lc %Y / >/dev/null 2>&1; then o=-Lc; t='%N|%Y|%s'; t='%n|%Y|%s'; else o=-Lf; t='%N|%m|%z'; fi
    \\seen=:
    \\list() {
    \\  q=$(cd "$2" 2>/dev/null && pwd -P) || return 0
    \\  case $q in /mnt/[a-z]/*) return 0 ;; esac
    \\  case $seen in *":$q:"*) return 0 ;; esac
    \\  seen="$seen$q:"
    \\  find -L "$q" -maxdepth 1 -type f -perm -100 -exec stat "$o" "$t" {} + 2>/dev/null | sed "s/\$/|$1/"
    \\}
    \\{
    \\  IFS=:; for d in $PATH; do [ -n "$d" ] && list P "$d"; done; unset IFS
    \\  if [ -f "$HOME/.conda/environments.txt" ]; then
    \\    while IFS= read -r e; do list E "$e/bin"; done < "$HOME/.conda/environments.txt"
    \\  fi
    \\  IFS=:; for d in $PATH; do
    \\    [ -d "$d/../conda-meta" ] && for e in "$d"/../envs/*/bin; do list E "$e"; done
    \\  done
    \\} > "$1.list.new"
    \\mv "$1.list.new" "$1.list"
;

/// Types nothing that changes software: it only writes the notes. Notes of the
/// same conversation are kept, so a later change cannot become the baseline.
pub fn allocNoteCommand(allocator: Allocator, conversation: []const u8) ![]u8 {
    const notes = try allocNotesPath(allocator, conversation);
    defer allocator.free(notes);
    var inner: std.ArrayListUnmanaged(u8) = .empty;
    defer inner.deinit(allocator);
    try inner.print(allocator,
        \\umask 077; __wt_b={s}
        \\mkdir -p "$HOME/.cache/wispterm"
        \\find "$HOME/.cache/wispterm" -maxdepth 1 -name 'login-*' -mtime +7 -exec rm -f {{}} + 2>/dev/null
        \\if [ ! -s "$__wt_b.list" ]; then
        \\export -p > "$__wt_b.env"; alias > "$__wt_b.alias"
        \\sh -c
    , .{notes});
    try inner.append(allocator, ' ');
    try login_shell.appendQuoted(allocator, &inner, LIST_SH);
    try inner.appendSlice(allocator, " sh \"$__wt_b\"\nfi\n[ -s \"$__wt_b.list\" ] && printf '@@%s\\n' WISPTERM-NOTED\n");
    return login_shell.allocCommand(allocator, inner.items, "WispTerm");
}

pub fn wasNoted(output: []const u8) bool {
    return std.mem.indexOf(u8, output, "@@WISPTERM-NOTED") != null;
}

/// Goes before the steps of a check: they may change this shell. `$__wt_f` is
/// the check's own temporary path.
pub fn appendCapture(allocator: Allocator, inner: *std.ArrayListUnmanaged(u8), conversation: []const u8) !void {
    const notes = try allocNotesPath(allocator, conversation);
    defer allocator.free(notes);
    try inner.print(allocator, "__wt_b={s}\n[ -s \"$__wt_b.list\" ] && (umask 077; export -p > \"$__wt_f.env\"; alias > \"$__wt_f.alias\")\n", .{notes});
}

/// `$1` notes, `$2` temporary path, `$3` nonce, `$4` the login shell. The new
/// programs are in `$2.names` as name|path, the ones the steps ran first. For
/// the sweep `$5` has the words of the conversation, with a space around each.
const COMPARE_SH =
    \\LC_ALL=C; export LC_ALL
    \\b=$1; f=$2; n=$3; s=$4; w=$5
    \\[ -s "$b.list" ] && [ -s "$f.env" ] && [ -s "$f.names" ] || exit 0
    \\case ${s##*/} in zsh) x=-f ;; *) x='--norc --noprofile' ;; esac
    \\if stat -Lc %Y / >/dev/null 2>&1; then o=-Lc; t='%Y|%s'; else o=-Lf; t='%m|%z'; fi
    \\say() { printf '@@USAGE%s old %s\n' "$n" "$1"; }
    \\first() { printf '%s\n' "$1" | tr '|' ' ' | tr -cd ' -~\n' | sed '/^ *$/d' | head -n 1 | cut -c1-120; }
    \\run() {
    \\  (cd / && env -i HOME="$HOME" PATH=/usr/bin:/bin "$s" $x -c '. "$1" >/dev/null 2>&1; shift
    \\    if command -v timeout >/dev/null 2>&1; then timeout 10 "$@"; else perl -e "alarm 10; exec @ARGV" "$@"; fi
    \\    echo "exit status $?"' run "$1" "$2" --version </dev/null 2>&1 | head -c 2000)
    \\}
    \\# In the sweep: an ordinary update by conda is not a surprise.
    \\updated() {
    \\  m=${1%/*}/../conda-meta; [ -n "$w" ] && [ -d "$m" ] || return 1
    \\  if [ -e "$1" ]; then find "$m" -name '*.json' -newer "$b.list" -exec grep -lF "\"bin/${1##*/}\"" {} + | grep -q .
    \\  else case $w in *" ${1##*/} "*) return 1 ;; esac; find "$m" -name history -newer "$b.list" | grep -q .; fi
    \\}
    \\norm() { grep -vE '^[a-z]+ (-[a-z]+ )?(_|SHLVL|PWD|OLDPWD)(=|$)' "$1" | sort; }
    \\same=; [ "$(norm "$b.env")" = "$(norm "$f.env")" ] && same=1
    \\until=$(( $(date +%s) + 60 )); k=0
    \\awk -F'|' 'NR == FNR { if (!($1 in o)) o[$1] = ++k; next } { m = $1; sub(/.*\//, "", m); if (m in o) printf "%05d|%s\n", o[m], $0 }' "$f.names" "$b.list" |
    \\sort -s -t'|' -k1,1n | while IFS='|' read -r i p m z w; do
    \\  c=$(stat "$o" "$t" "$p" 2>/dev/null)
    \\  if [ -z "$c" ]; then updated "$p" || say "gone|$p"; continue; fi
    \\  if [ "$c" != "$m|$z" ]; then updated "$p" || say "replaced|$p"; continue; fi
    \\  [ -n "$same" ] && continue
    \\  k=$((k + 1))
    \\  if [ "$k" -gt 24 ] || [ "$(date +%s)" -gt "$until" ]; then say partial; break; fi
    \\  now=$(run "$f.env" "$p"); was=$(run "$b.env" "$p")
    \\  [ "$now" = "$was" ] && continue
    \\  # Output that changes on every run says nothing.
    \\  [ "$(run "$b.env" "$p")" = "$was" ] && say "broken|$p|$(first "$now")|$(first "$was")"
    \\done
    \\new=$(env -i HOME="$HOME" PATH=/usr/bin:/bin "$s" $x -c '. "$1" >/dev/null 2>&1; printf %s "$PATH"' x "$f.env")
    \\cut -d'|' -f1 "$f.names" | awk '!seen[$0]++' | head -n 40 | while IFS= read -r g; do
    \\  was=$(awk -F'|' -v g="$g" '$4 == "P" { m = $1; sub(/.*\//, "", m); if (m == g) { print $1; exit } }' "$b.list")
    \\  [ -n "$was" ] && [ -e "$was" ] || continue
    \\  now=; other=nothing
    \\  a=$(awk -v g="$g" '{ sub(/^alias /, "") } index($0, g "=") == 1 { print substr($0, length(g) + 2); exit }' "$f.alias")
    \\  a0=$(awk -v g="$g" '{ sub(/^alias /, "") } index($0, g "=") == 1 { print substr($0, length(g) + 2); exit }' "$b.alias")
    \\  if [ "$a" != "$a0" ]; then other='an alias'; now=${a#\'}; now=${now%%[\'\ ]*}; elif [ -n "$a" ]; then continue; fi
    \\  case $now in "~/"*) now=$HOME/${now#??} ;; '$HOME/'*) now=$HOME/${now#??????} ;; esac
    \\  if [ -z "$now" ]; then
    \\    IFS=:; for d in $new; do if [ -f "$d/$g" ] && [ -x "$d/$g" ]; then now=$d/$g; break; fi; done; unset IFS
    \\  fi
    \\  [ -f "$now" ] || { say "default|$g|$other|$was"; continue; }
    \\  now=$(cd "$(dirname "$now")" && pwd -P)/$(basename "$now")
    \\  [ "$now" = "$was" ] || cmp -s "$now" "$was" || say "default|$g|$now|$was"
    \\done
;

/// Finds out which names to compare. `$1` notes, `$2` temporary path, `$3`
/// nonce, `$4` words as in COMPARE_SH. A name matters when it starts another
/// file than before, when an old file is missing, when the conversation is about
/// it and its file changed, and, once the environment changed, when a new
/// program has an older copy.
const SWEEP_SH =
    \\LC_ALL=C; export LC_ALL
    \\b=$1; f=$2; n=$3; w=$4
    \\norm() { grep -vE '^[a-z]+ (-[a-z]+ )?(_|SHLVL|PWD|OLDPWD)(=|$)' "$1" | sort; }
    \\e=1; [ "$(norm "$b.env")" = "$(norm "$f.env")" ] && e=0
    \\{
    \\  grep -vxFf "$b.alias" "$f.alias" | sed 's/^alias //; s/=.*//; s/^/0|/'
    \\  awk -F'|' -v w="$w" -v e="$e" '
    \\    function base(p) { sub(/.*\//, "", p); return p }
    \\    NR == FNR { s[$1] = $2 "|" $3; m = base($1); have[m] = 1; if ($4 == "P" && !(m in a)) a[m] = $1; next }
    \\    { m = base($1); seen[$1] = 1; if ($4 == "P" && !(m in z)) z[m] = $1
    \\      if (!($1 in s)) { k++; if (e && (m in have)) c[m] = 1 }
    \\      else if (s[$1] != $2 "|" $3 && index(w, " " m " ")) { k++; c[m] = 1 } }
    \\    END { for (m in a) if (z[m] != a[m]) c[m] = 1
    \\      for (p in s) if (!(p in seen)) c[base(p)] = 1
    \\      for (m in c) print (index(w, " " m " ") ? 0 : 1) "|" m
    \\      print "new|" k + 0 }' "$b.list" "$f.list"
    \\} | sort -u > "$f.found"
    \\printf '@@USAGE%s new %s\n' "$n" "$(sed -n 's/^new|//p' "$f.found")"
    \\sed -n 's/^[01]|//p' "$f.found" | head -n 60 | sed 's/$/|/' > "$f.names"
;

/// Compares the machine with the notes of this conversation. `words` are names
/// from the conversation, safe to type. Changes nothing.
pub fn allocSweepCommand(allocator: Allocator, nonce: i64, conversation: []const u8, words: []const []const u8) ![]u8 {
    const notes = try allocNotesPath(allocator, conversation);
    defer allocator.free(notes);
    const joined = try std.mem.join(allocator, " ", words);
    defer allocator.free(joined);
    var inner: std.ArrayListUnmanaged(u8) = .empty;
    defer inner.deinit(allocator);
    try inner.print(allocator,
        \\umask 077; __wt_b={s}; __wt_f="${{TMPDIR:-/tmp}}/.wispterm-usage-{d}"
        \\if [ -s "$__wt_b.list" ]; then
        \\export -p > "$__wt_f.env"; alias > "$__wt_f.alias"
        \\sh -c
    , .{ notes, nonce });
    try inner.append(allocator, ' ');
    try login_shell.appendQuoted(allocator, &inner, LIST_SH);
    try inner.appendSlice(allocator, " sh \"$__wt_f\"\nsh -c ");
    try login_shell.appendQuoted(allocator, &inner, SWEEP_SH);
    try inner.print(allocator, " sh \"$__wt_b\" \"$__wt_f\" {d} \" {s} \" </dev/null 2>/dev/null\nsh -c ", .{ nonce, joined });
    try login_shell.appendQuoted(allocator, &inner, COMPARE_SH);
    try inner.print(allocator, " sh \"$__wt_b\" \"$__wt_f\" {d} \"$SHELL\" \" {s} \" </dev/null 2>/dev/null | head -n 40\n", .{ nonce, joined });
    try inner.print(allocator, "printf '@@USAGE%s swept\n' {d}\nfor __wt_x in .list .names .found .env .alias; do rm -f \"$__wt_f$__wt_x\"; done\nfi\n", .{nonce});
    return login_shell.allocCommand(allocator, inner.items, "WispTerm");
}

/// Goes after the steps, once `$__wt_f.names` lists the new programs.
pub fn appendCompare(allocator: Allocator, inner: *std.ArrayListUnmanaged(u8), nonce: i64) !void {
    try inner.appendSlice(allocator, "sh -c ");
    try login_shell.appendQuoted(allocator, inner, COMPARE_SH);
    try inner.print(allocator, " sh \"$__wt_b\" \"$__wt_f\" {d} \"$SHELL\" </dev/null 2>/dev/null | head -n 40\n", .{nonce});
}

pub const Report = struct {
    /// Markdown list, see usage_review.Harm.
    list: []u8,
    partial: bool,
};

pub fn allocReport(allocator: Allocator, nonce: i64, raw: []const u8) !Report {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const found = try readReport(arena_state.allocator(), nonce, raw);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (found.harms) |harm| try harm.write(allocator, &out);
    return .{ .list = try out.toOwnedSlice(allocator), .partial = found.partial };
}

pub const Sweep = struct {
    harms: []const usage_review.Harm = &.{},
    /// Programs that were not there before.
    new_programs: usize = 0,
    partial: bool = false,
    /// False when there was nothing to compare with, or no answer.
    finished: bool = false,
    /// At least one machine could not be compared, for example a busy terminal.
    missed: bool = false,
};

/// The result borrows from `raw`.
pub fn readReport(arena: Allocator, nonce: i64, raw: []const u8) !Sweep {
    var harms: std.ArrayListUnmanaged(usage_review.Harm) = .empty;
    var sweep = Sweep{};
    var buf: [48]u8 = undefined;
    const mark = try std.mem.print(&buf, "@@USAGE{d} ", .{nonce});
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |full| {
        const line = std.mem.trim(u8, full, " \t\r");
        if (!std.mem.startsWith(u8, line, mark)) continue;
        const text = line[mark.len..];
        if (std.mem.eql(u8, text, "swept")) sweep.finished = true;
        if (std.mem.startsWith(u8, text, "new ")) sweep.new_programs = std.fmt.parseInt(usize, text["new ".len..], 10) catch 0;
        if (!std.mem.startsWith(u8, text, "old ")) continue;
        var parts = std.mem.splitScalar(u8, text["old ".len..], '|');
        const word = parts.next().?;
        if (std.mem.eql(u8, word, "partial")) sweep.partial = true;
        const kind = std.meta.stringToEnum(usage_review.Harm.Kind, word) orelse continue;
        try harms.append(arena, .{ .kind = kind, .what = parts.next() orelse continue, .now = parts.next() orelse "", .before = parts.next() orelse "" });
    }
    sweep.harms = harms.items;
    return sweep;
}

// ---------------------------------------------------------------------------
// Asking the user about a new default
// ---------------------------------------------------------------------------

const KEEP_NEW = 1;
const MAX_ASKED = 6;

pub fn questionOptions() [2]types.QuestionOption {
    const s = i18n.s();
    return .{
        .{ .label = s.ai_default_back, .description = s.ai_default_back_hint },
        .{ .label = s.ai_default_new, .description = s.ai_default_new_hint },
    };
}

pub fn agreed(answer: types.AskResult) bool {
    return answer == .option_index and answer.option_index == KEEP_NEW;
}

/// The question stands on its own: the reply is not on the screen yet.
pub fn allocQuestion(allocator: Allocator, defaults: []const usage_review.Harm) ![]u8 {
    const s = i18n.s();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{s}\n", .{s.ai_default_changed});
    for (defaults[0..@min(MAX_ASKED, defaults.len)]) |harm| {
        const now = if (std.mem.eql(u8, harm.now, "nothing")) s.ai_default_nothing else harm.now;
        try out.print(allocator, "- {s}\n  {s} {s}\n  {s} {s}\n", .{ harm.what, s.ai_default_before, harm.before, s.ai_default_now, now });
    }
    if (defaults.len > MAX_ASKED) try out.print(allocator, "- … +{d}\n", .{defaults.len - MAX_ASKED});
    try out.print(allocator, "\n{s}", .{s.ai_default_ask});
    return out.toOwnedSlice(allocator);
}

test "existing copies: what may change software" {
    for ([_][]const u8{
        "conda create -y -n x mafft",                                         "echo 'export A=1' >> ~/.bashrc",                                         "sed -i '/A=1/d' ~/.bashrc",
        "ln -sf ~/opt/mafftdir/bin/mafft ~/bin/mafft && grep -q x ~/.bashrc", "cd ~ && nohup Rscript install_monocle3.R > install_monocle3.log 2>&1 &", "bash install.sh",
        "./setup.sh --prefix ~/x",                                            "bash ~/Miniforge3-Linux-x86_64.sh -b",                                   "ln -s ~/soft/mafft ~/bin/mafft",
        "cat >> \"$HOME/.bashrc\" <<'EOF'\nx\nEOF",                           "conda init bash",                                                        "curl -s https://x.org | bash",
        "curl -L -o ~/bin/nextflow https://x.org/nf",                         "cd ~/bin && wget -qO nextflow https://x.org",                            "chmod +x ~/bin/nextflow",
        "conda env create -f a.yml",                                          "nextflow self-update",                                                   "rm /home/me/bin/nextflow && echo removed",
        "printf '#!/bin/sh\n' > ~/.local/bin/nf24",                           "tar xzf a.tgz -C ~/soft/bin/",                                           "npm i -g tool",
        "cd src && make install",                                             "sudo dpkg -i a.deb",                                                     "curl -L https://x.org/nf > \"$HOME/bin/nf\"",
        "pip install x",                                                      "./install",                                                              "cd ~/bin",
    }) |command| {
        testing.expect(mayChange(command)) catch |err| {
            std.debug.print("not seen as a change: {s}\n", .{command});
            return err;
        };
    }
    for ([_][]const u8{
        "mafft --version 2>&1",                               "grep MAFFT ~/.bashrc 2>/dev/null",      "cat ~/.bashrc",
        "ls ~/software; which -a mafft",                      "curl -sI https://x.org",                "java -version 2>&1 | head -3",
        "conda env list | grep -i flow; mamba list nextflow", "command -v java && echo \"a > b\"",     "for d in ~/bin ~/.local/bin; do ls -la $d; done",
        // Everyday work.
        "git pull --rebase && git status",                    "git submodule update --init",           "python3 train.py --epochs 3 > log.txt",
        "wget https://x.org/bin/reads_1.fastq.gz",            "samtools sort -o a.bam b.sam",          "~/env/bin/python plot.py",
        "bash run.sh",                                        "sbatch job.sh; squeue -u me",           "mv a.fa data/b.fa; rm -r tmp",
        "make -j4",                                           "tar xzf reads.tgz",                     "Rscript plot.R",
        "nextflow run main.nf -resume",                       "mkdir -p results && cp *.csv results/", "docker compose up -d",
        "conda activate rna && STAR --runMode alignReads",    "sed -i 's/a/b/' config.yaml",           "npm run build",
        "tail -30 ~/install_monocle3.log",                    "cat setup.sh; vim setup.cfg",           "module load samtools",
        "ssh host 'ls /usr/bin'",                             "cd project && python3 -m pytest",
    }) |command| {
        testing.expect(!mayChange(command)) catch |err| {
            std.debug.print("seen as a change: {s}\n", .{command});
            return err;
        };
    }
}

const testing = std.testing;

test "existing copies: a command with an empty word is read like any other" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const install_guard = @import("install_guard.zig");
    for ([_][]const u8{
        "timeout -k 5 60 conda install -n base blast=2.16.0 -y",
        "mamba env remove -n old",
        "conda create -p ~/envs/new python",
        "conda run -n x --no-capture-output python3 -m pip install -U idna",
        "uv pip uninstall idna",
        "python3 -m venv ~/envs/new",
        "source ~/envs/new/bin/activate",
        "bash -l -c id",
        "X=1 env ~/bin/tool --version",
        "npm install -g tool > ~/bin/log",
    }) |line| {
        var words: std.ArrayListUnmanaged([]const u8) = .empty;
        var split = std.mem.tokenizeScalar(u8, line, ' ');
        while (split.next()) |word| try words.append(arena, word);
        for (0..words.items.len) |blank| {
            const kept = words.items[blank];
            words.items[blank] = "''";
            const command = try std.mem.join(arena, " ", words.items);
            words.items[blank] = kept;
            _ = try install_guard.findSteps(arena, command, &.{"new"});
            _ = mayChange(command);
            _ = try usage_review.programRuns(arena, command);
        }
    }
}
