const std = @import("std");

pub fn prepareCliConsole() void {
    if (GetStdHandle(@bitCast(@as(i32, -11))) == null) {
        const attach_parent_process: std.os.windows.DWORD = 0xFFFFFFFF;
        _ = AttachConsole(attach_parent_process);
    }
}

extern "kernel32" fn AttachConsole(dwProcessId: std.os.windows.DWORD) callconv(.winapi) i32;

extern "kernel32" fn GetStdHandle(id: u32) callconv(.winapi) ?std.os.windows.HANDLE;
