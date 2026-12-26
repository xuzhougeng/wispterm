//! Builds a command that runs a script the way the user's next login sees the
//! machine: a login shell with an empty environment, started from the terminal
//! that is already open. Nothing the agent set in its own shell reaches it.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The PATH a login starts from is in /etc/environment on systems that use PAM
/// for it; the profile files of the user then extend it. `what` names the
/// caller in the message for a shell that is not supported.
pub fn allocCommand(allocator: Allocator, inner: []const u8, what: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\__wt_path=$(sed -n 's/^PATH=//p' /etc/environment 2>/dev/null | tail -n 1 | tr -d '"')
        \\case "${SHELL##*/}" in
        \\bash|zsh) (cd "$HOME" && env -i HOME="$HOME" USER="${USER:-$(id -un)}" LOGNAME="${LOGNAME:-$(id -un)}" SHELL="$SHELL" TERM="${TERM:-dumb}" LANG="${LANG:-C}" PATH="${__wt_path:-/usr/local/bin:/usr/bin:/bin}" "$SHELL" -l -i -c
    );
    try out.append(allocator, ' ');
    try appendQuoted(allocator, &out, inner);
    try out.print(allocator, " </dev/null 2>&1) ;;\n*) echo \"{s} supports bash and zsh, not $SHELL\" ;;\nesac", .{what});
    return out.toOwnedSlice(allocator);
}

pub fn appendQuoted(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8) !void {
    try out.append(allocator, '\'');
    for (text) |c| {
        if (c == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, c);
    }
    try out.append(allocator, '\'');
}
