const std = @import("std");

const ssh_askpass_password_env = "WISPTERM_SSH_PASSWORD";

pub fn main(context: std.process.Init) !void {
    const password = context.environ_map.get(ssh_askpass_password_env) orelse return;
    try std.Io.File.stdout().writeStreamingAll(context.io, password);
}
