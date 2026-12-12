//! Windows ABI used by WispTerm but no longer exported by std.os.windows.
const std = @import("std");
const windows = std.os.windows;
const HANDLE = windows.HANDLE;
const HKEY = windows.HKEY;

pub const PROCESS_INFORMATION = extern struct {
    hProcess: HANDLE,
    hThread: HANDLE,
    dwProcessId: u32,
    dwThreadId: u32,
};

pub const OVERLAPPED = extern struct {
    Internal: usize,
    InternalHigh: usize,
    DUMMYUNIONNAME: extern union {
        Offset: [2]u32,
        Pointer: ?*anyopaque,
    },
    hEvent: ?HANDLE,
};

pub const FILE_SHARE_READ = 1;
pub const FILE_SHARE_WRITE = 2;
pub const FILE_SHARE_DELETE = 4;
pub const OPEN_EXISTING = 3;
pub const KEY_READ = 0x20019;
pub const RRF = struct {
    pub const RT_REG_SZ = 0x00000002;
};
pub const GetLastError = windows.GetLastError;

pub extern "advapi32" fn RegOpenKeyExW(HKEY, [*:0]const u16, u32, u32, *HKEY) callconv(.winapi) i32;
pub extern "advapi32" fn RegCloseKey(HKEY) callconv(.winapi) i32;
pub extern "advapi32" fn RegQueryValueExW(HKEY, [*:0]const u16, ?*u32, ?*u32, ?*anyopaque, ?*u32) callconv(.winapi) i32;
pub extern "advapi32" fn RegGetValueW(HKEY, [*:0]const u16, [*:0]const u16, u32, ?*u32, ?*anyopaque, *u32) callconv(.winapi) i32;

pub extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
pub extern "kernel32" fn WaitForSingleObject(HANDLE, u32) callconv(.winapi) u32;
pub extern "kernel32" fn TerminateProcess(HANDLE, u32) callconv(.winapi) i32;
pub extern "kernel32" fn LoadLibraryW([*:0]const u16) callconv(.winapi) ?windows.HMODULE;
pub extern "kernel32" fn FreeLibrary(windows.HMODULE) callconv(.winapi) i32;
pub extern "kernel32" fn GetProcAddress(windows.HMODULE, [*:0]const u8) callconv(.winapi) ?windows.FARPROC;
pub extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?windows.HMODULE;
pub extern "kernel32" fn SetEnvironmentVariableW([*:0]const u16, ?[*:0]const u16) callconv(.winapi) i32;
pub extern "kernel32" fn WriteFile(HANDLE, [*]const u8, u32, ?*u32, ?*OVERLAPPED) callconv(.winapi) i32;
pub extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*windows.SECURITY_ATTRIBUTES, u32, u32, ?HANDLE) callconv(.winapi) HANDLE;
pub extern "kernel32" fn CreateEventExW(?*windows.SECURITY_ATTRIBUTES, ?[*:0]const u16, u32, u32) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn ReadDirectoryChangesW(HANDLE, *anyopaque, u32, i32, u32, ?*u32, ?*OVERLAPPED, ?*const anyopaque) callconv(.winapi) i32;
pub extern "kernel32" fn CancelIo(HANDLE) callconv(.winapi) i32;

pub fn wait(handle: HANDLE, timeout_ms: u32) error{ WaitTimeOut, WaitFailed }!void {
    return switch (WaitForSingleObject(handle, timeout_ms)) {
        0 => {},
        258 => error.WaitTimeOut,
        else => error.WaitFailed,
    };
}
