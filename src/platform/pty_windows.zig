const winapi = @import("winapi.zig");
const app_io = @import("../runtime.zig");
const std = @import("std");
const pty_command = @import("pty_command.zig");
const pty_command_windows = @import("pty_command_windows.zig");
const conpty_dll = @import("conpty_dll.zig");
const console_host_policy = @import("console_host_policy.zig");

const windows = std.os.windows;
const HANDLE = windows.HANDLE;
const INVALID_HANDLE_VALUE = windows.INVALID_HANDLE_VALUE;
const DWORD = windows.DWORD;
const BOOL = i32;
const HRESULT = i32;
const PseudoConsoleHandle = conpty_dll.HPCON;

const log = std.log.scoped(.conpty);

const s_ok: HRESULT = 0;
const handle_flag_inherit: DWORD = 0x00000001;

const COORD = conpty_dll.COORD;

/// Which console host implementation services new sessions; forwarded from
/// the `windows-conpty` config key by the app layer.
pub fn setConsoleHostPreference(pref: console_host_policy.Preference) void {
    conpty_dll.setPreference(pref);
}

const SECURITY_ATTRIBUTES = extern struct {
    nLength: DWORD,
    lpSecurityDescriptor: ?*anyopaque,
    bInheritHandle: BOOL,
};

extern "kernel32" fn SetHandleInformation(hObject: HANDLE, dwMask: DWORD, dwFlags: DWORD) callconv(.winapi) BOOL;

extern "kernel32" fn CreatePipe(
    hReadPipe: *HANDLE,
    hWritePipe: *HANDLE,
    lpPipeAttributes: ?*const SECURITY_ATTRIBUTES,
    nSize: DWORD,
) callconv(.winapi) BOOL;

extern "kernel32" fn ReadFile(
    hFile: HANDLE,
    lpBuffer: [*]u8,
    nNumberOfBytesToRead: DWORD,
    lpNumberOfBytesRead: *DWORD,
    lpOverlapped: ?*winapi.OVERLAPPED,
) callconv(.winapi) BOOL;

extern "kernel32" fn WriteFile(
    hFile: HANDLE,
    lpBuffer: [*]const u8,
    nNumberOfBytesToWrite: DWORD,
    lpNumberOfBytesWritten: *DWORD,
    lpOverlapped: ?*winapi.OVERLAPPED,
) callconv(.winapi) BOOL;

extern "kernel32" fn PeekNamedPipe(
    hNamedPipe: HANDLE,
    lpBuffer: ?*anyopaque,
    nBufferSize: DWORD,
    lpBytesRead: ?*DWORD,
    lpTotalBytesAvail: ?*DWORD,
    lpBytesLeftThisMessage: ?*DWORD,
) callconv(.winapi) BOOL;

extern "kernel32" fn CancelIoEx(
    hFile: HANDLE,
    lpOverlapped: ?*winapi.OVERLAPPED,
) callconv(.winapi) BOOL;

extern "kernel32" fn CreateJobObjectW(attributes: ?*const SECURITY_ATTRIBUTES, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetInformationJobObject(job: HANDLE, class: DWORD, info: *const anyopaque, size: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn QueryInformationJobObject(job: HANDLE, class: DWORD, info: *anyopaque, size: DWORD, returned: ?*DWORD) callconv(.winapi) BOOL;

const WslJob = struct {
    const basic_accounting_information: DWORD = 1;
    const extended_limit_information: DWORD = 9;
    const kill_on_job_close: DWORD = 0x00002000;
    const shutdown_grace_ns = 200 * std.time.ns_per_ms;

    const ExtendedLimitInformation = extern struct {
        basic: extern struct {
            per_process_user_time_limit: i64,
            per_job_user_time_limit: i64,
            limit_flags: DWORD,
            minimum_working_set_size: usize,
            maximum_working_set_size: usize,
            active_process_limit: DWORD,
            affinity: usize,
            priority_class: DWORD,
            scheduling_class: DWORD,
        },
        io_counters: [6]u64,
        process_memory_limit: usize,
        job_memory_limit: usize,
        peak_process_memory_used: usize,
        peak_job_memory_used: usize,
    };

    const BasicAccountingInformation = extern struct {
        total_user_time: i64,
        total_kernel_time: i64,
        this_period_total_user_time: i64,
        this_period_total_kernel_time: i64,
        total_page_fault_count: DWORD,
        total_processes: DWORD,
        active_processes: DWORD,
        total_terminated_processes: DWORD,
    };

    fn create() !HANDLE {
        const job = CreateJobObjectW(null, null) orelse return error.CreateWslJobFailed;
        errdefer windows.CloseHandle(job);
        var info = std.mem.zeroes(ExtendedLimitInformation);
        info.basic.limit_flags = kill_on_job_close;
        if (SetInformationJobObject(job, extended_limit_information, &info, @sizeOf(ExtendedLimitInformation)) == 0)
            return error.ConfigureWslJobFailed;
        return job;
    }

    fn waitForClients(job: HANDLE) void {
        const timer = app_io.Timer.start();
        while (timer.read() < shutdown_grace_ns) {
            var info: BasicAccountingInformation = undefined;
            if (QueryInformationJobObject(job, basic_accounting_information, &info, @sizeOf(BasicAccountingInformation), null) == 0)
                return;
            if (info.active_processes == 0) return;
            app_io.sleep(10 * std.time.ns_per_ms);
        }
    }
};

pub const ReadError = error{ ReadInterrupted, BrokenPipe, ReadFailed };
pub const WriteError = error{ BrokenPipe, WriteFailed };

pub const winsize = struct {
    ws_col: u16,
    ws_row: u16,
    ws_xpixel: u16 = 0,
    ws_ypixel: u16 = 0,
};

pub const Pty = struct {
    out_pipe: HANDLE,
    in_pipe: HANDLE,
    out_pipe_pty: HANDLE,
    in_pipe_pty: HANDLE,
    pseudo_console: PseudoConsoleHandle,
    wsl_job: ?HANDLE,
    api: *const conpty_dll.Api,
    size: winsize,
    is_virtual: bool,

    pub fn open(size: winsize) !Pty {
        var self: Pty = undefined;
        self.size = size;
        self.is_virtual = false;
        self.wsl_job = null;

        if (CreatePipe(&self.out_pipe, &self.out_pipe_pty, null, 0) == 0) {
            return error.CreatePipeFailed;
        }
        errdefer {
            windows.CloseHandle(self.out_pipe);
            windows.CloseHandle(self.out_pipe_pty);
        }

        if (CreatePipe(&self.in_pipe_pty, &self.in_pipe, null, 0) == 0) {
            return error.CreatePipeFailed;
        }
        errdefer {
            windows.CloseHandle(self.in_pipe);
            windows.CloseHandle(self.in_pipe_pty);
        }

        _ = SetHandleInformation(self.out_pipe, handle_flag_inherit, 0);
        _ = SetHandleInformation(self.out_pipe_pty, handle_flag_inherit, 0);
        _ = SetHandleInformation(self.in_pipe, handle_flag_inherit, 0);
        _ = SetHandleInformation(self.in_pipe_pty, handle_flag_inherit, 0);

        const coord = COORD{ .X = @intCast(size.ws_col), .Y = @intCast(size.ws_row) };
        var api = conpty_dll.acquire();
        var hr = api.create(coord, self.in_pipe_pty, self.out_pipe_pty, 0, &self.pseudo_console);
        if (hr != s_ok and api.choice == .bundled) {
            // One broken redistributable must not break every new tab: latch
            // back to the inbox implementation and retry once.
            log.warn("bundled create failed (hr=0x{x}); falling back to system pseudo console", .{@as(u32, @bitCast(hr))});
            conpty_dll.stickToSystem();
            api = conpty_dll.systemApi();
            hr = api.create(coord, self.in_pipe_pty, self.out_pipe_pty, 0, &self.pseudo_console);
        }
        if (hr != s_ok) return error.CreatePseudoConsoleFailed;
        self.api = api;

        return self;
    }

    pub const VirtualController = struct {
        /// Surface input written via `Pty.writeInput` is read from this handle.
        input_read: HANDLE,
        /// tmux pane output is written here and read by the Surface via
        /// `Pty.readOutput`.
        output_write: HANDLE,

        pub fn invalidForTest() VirtualController {
            return .{
                .input_read = INVALID_HANDLE_VALUE,
                .output_write = INVALID_HANDLE_VALUE,
            };
        }

        pub fn deinit(self: *VirtualController) void {
            if (self.input_read != INVALID_HANDLE_VALUE) {
                windows.CloseHandle(self.input_read);
                self.input_read = INVALID_HANDLE_VALUE;
            }
            if (self.output_write != INVALID_HANDLE_VALUE) {
                windows.CloseHandle(self.output_write);
                self.output_write = INVALID_HANDLE_VALUE;
            }
        }

        pub fn writeOutput(self: *VirtualController, bytes: []const u8) void {
            writeAllHandle(self.output_write, bytes);
        }

        pub fn inputAvailable(self: *const VirtualController) bool {
            if (self.input_read == INVALID_HANDLE_VALUE) return false;
            var available: DWORD = 0;
            if (PeekNamedPipe(self.input_read, null, 0, null, &available, null) == 0) return false;
            return available > 0;
        }

        pub fn readInput(self: *VirtualController, buffer: []u8) ?usize {
            if (self.input_read == INVALID_HANDLE_VALUE or buffer.len == 0) return null;
            var bytes_read: DWORD = 0;
            const to_read: DWORD = @intCast(@min(buffer.len, std.math.maxInt(DWORD)));
            if (ReadFile(self.input_read, buffer.ptr, to_read, &bytes_read, null) == 0) return null;
            return @intCast(bytes_read);
        }
    };

    pub const VirtualPair = struct {
        pty: Pty,
        controller: VirtualController,
    };

    /// Create a virtual PTY backed by two pipes. The returned `pty` is owned by
    /// a Surface; the returned controller is owned by the tmux bridge.
    pub fn openVirtual(size: winsize) !VirtualPair {
        var self: Pty = undefined;
        self.size = size;
        self.is_virtual = true;
        self.wsl_job = null;
        self.out_pipe_pty = INVALID_HANDLE_VALUE;
        self.in_pipe_pty = INVALID_HANDLE_VALUE;
        self.pseudo_console = INVALID_HANDLE_VALUE;

        var controller = VirtualController.invalidForTest();

        if (CreatePipe(&self.out_pipe, &controller.output_write, null, 0) == 0) {
            return error.CreatePipeFailed;
        }
        errdefer {
            windows.CloseHandle(self.out_pipe);
            windows.CloseHandle(controller.output_write);
        }

        if (CreatePipe(&controller.input_read, &self.in_pipe, null, 0) == 0) {
            return error.CreatePipeFailed;
        }
        errdefer {
            windows.CloseHandle(controller.input_read);
            windows.CloseHandle(self.in_pipe);
        }

        _ = SetHandleInformation(self.out_pipe, handle_flag_inherit, 0);
        _ = SetHandleInformation(controller.output_write, handle_flag_inherit, 0);
        _ = SetHandleInformation(controller.input_read, handle_flag_inherit, 0);
        _ = SetHandleInformation(self.in_pipe, handle_flag_inherit, 0);

        return .{ .pty = self, .controller = controller };
    }

    pub fn deinit(self: *Pty) void {
        // Idempotent: every handle is cleared after release so a second deinit
        // (or a double cleanup path) cannot close an already-closed handle, which
        // on Windows corrupts the heap (STATUS_HEAP_CORRUPTION, 0xc0000374).
        // The reader has stopped. Closing the output pipe before the console
        // prevents older ConPTY implementations from blocking on final output.
        if (self.out_pipe != INVALID_HANDLE_VALUE) {
            windows.CloseHandle(self.out_pipe);
            self.out_pipe = INVALID_HANDLE_VALUE;
        }
        if (self.pseudo_console != INVALID_HANDLE_VALUE) {
            self.api.close(self.pseudo_console);
            self.pseudo_console = INVALID_HANDLE_VALUE;
        }
        if (self.in_pipe != INVALID_HANDLE_VALUE) {
            windows.CloseHandle(self.in_pipe);
            self.in_pipe = INVALID_HANDLE_VALUE;
        }
        if (self.out_pipe_pty != INVALID_HANDLE_VALUE) {
            windows.CloseHandle(self.out_pipe_pty);
            self.out_pipe_pty = INVALID_HANDLE_VALUE;
        }
        if (self.in_pipe_pty != INVALID_HANDLE_VALUE) {
            windows.CloseHandle(self.in_pipe_pty);
            self.in_pipe_pty = INVALID_HANDLE_VALUE;
        }
        if (self.wsl_job) |job| {
            // Give the relay a chance to exit after ConPTY's normal close.
            // Closing the job then terminates only the remaining Windows
            // processes that belong to this terminal session.
            WslJob.waitForClients(job);
            windows.CloseHandle(job);
            self.wsl_job = null;
        }
    }

    pub fn getSize(self: *const Pty) winsize {
        return self.size;
    }

    pub fn setSize(self: *Pty, s: winsize) !void {
        if (self.is_virtual) {
            self.size = s;
            return;
        }
        const coord = COORD{ .X = @intCast(s.ws_col), .Y = @intCast(s.ws_row) };
        const hr = self.api.resize(self.pseudo_console, coord);
        if (hr != s_ok) return error.ResizePseudoConsoleFailed;
        self.size = s;
    }

    pub fn startCommand(self: *Pty, command: *pty_command.Command, command_line: pty_command.CommandLine, cwd: pty_command.Cwd, advertise_terminal_capabilities: bool) !void {
        if (self.is_virtual) return error.VirtualPtyHasNoProcess;
        const job = if (try pty_command_windows.isWslClient(command_line)) try WslJob.create() else null;
        errdefer if (job) |handle| windows.CloseHandle(handle);
        try pty_command_windows.startInPseudoConsole(
            command,
            self.pseudo_console,
            command_line,
            cwd,
            advertise_terminal_capabilities,
            if (job) |*handle| handle else null,
        );
        self.wsl_job = job;
    }

    pub fn readOutput(self: *Pty, buffer: []u8) ReadError!usize {
        if (buffer.len == 0) return 0;

        var bytes_read: DWORD = 0;
        const to_read: DWORD = @intCast(@min(buffer.len, std.math.maxInt(DWORD)));
        if (ReadFile(self.out_pipe, buffer.ptr, to_read, &bytes_read, null) == 0) {
            return switch (windows.GetLastError()) {
                .OPERATION_ABORTED => error.ReadInterrupted,
                .BROKEN_PIPE => error.BrokenPipe,
                else => error.ReadFailed,
            };
        }
        return @intCast(bytes_read);
    }

    pub fn writeInput(self: *Pty, data: []const u8) WriteError!void {
        var offset: usize = 0;
        while (offset < data.len) {
            const remaining = data.len - offset;
            const chunk_len: DWORD = @intCast(@min(remaining, std.math.maxInt(DWORD)));
            var bytes_written: DWORD = 0;

            if (WriteFile(
                self.in_pipe,
                data[offset..].ptr,
                chunk_len,
                &bytes_written,
                null,
            ) == 0) {
                return switch (windows.GetLastError()) {
                    .BROKEN_PIPE, .NO_DATA => error.BrokenPipe,
                    else => error.WriteFailed,
                };
            }
            if (bytes_written == 0) return error.BrokenPipe;
            offset += @intCast(bytes_written);
        }
    }

    pub fn outputAvailable(self: *Pty) ?usize {
        var available: DWORD = 0;
        if (PeekNamedPipe(self.out_pipe, null, 0, null, &available, null) == 0) return null;
        return @intCast(available);
    }

    pub fn cancelOutputRead(self: *Pty) void {
        _ = CancelIoEx(self.out_pipe, null);
    }
};

fn writeAllHandle(handle: HANDLE, data: []const u8) void {
    if (handle == INVALID_HANDLE_VALUE) return;
    var offset: usize = 0;
    while (offset < data.len) {
        const remaining = data.len - offset;
        const chunk_len: DWORD = @intCast(@min(remaining, std.math.maxInt(DWORD)));
        var bytes_written: DWORD = 0;

        if (WriteFile(
            handle,
            data[offset..].ptr,
            chunk_len,
            &bytes_written,
            null,
        ) == 0) return;
        if (bytes_written == 0) return;
        offset += @intCast(bytes_written);
    }
}

test "platform pty exposes size and lifecycle API" {
    try std.testing.expect(@hasDecl(@This(), "winsize"));
    try std.testing.expect(@hasDecl(@This(), "Pty"));

    const PtyType = @This().Pty;
    const open_info = @typeInfo(@TypeOf(PtyType.open)).@"fn";
    try std.testing.expectEqual(@as(usize, 1), open_info.param_types.len);
    try std.testing.expect(open_info.param_types[0].? == @This().winsize);

    const get_size_info = @typeInfo(@TypeOf(PtyType.getSize)).@"fn";
    try std.testing.expectEqual(@as(usize, 1), get_size_info.param_types.len);
    try std.testing.expect(get_size_info.param_types[0].? == *const PtyType);

    const set_size_info = @typeInfo(@TypeOf(PtyType.setSize)).@"fn";
    try std.testing.expectEqual(@as(usize, 2), set_size_info.param_types.len);
    try std.testing.expect(set_size_info.param_types[0].? == *PtyType);
    try std.testing.expect(set_size_info.param_types[1].? == @This().winsize);
}

test "platform pty owns pipe IO operations" {
    const PtyType = @This().Pty;

    const read_info = @typeInfo(@TypeOf(PtyType.readOutput)).@"fn";
    try std.testing.expectEqual(@as(usize, 2), read_info.param_types.len);
    try std.testing.expect(read_info.param_types[0].? == *PtyType);
    try std.testing.expect(read_info.param_types[1].? == []u8);

    const write_info = @typeInfo(@TypeOf(PtyType.writeInput)).@"fn";
    try std.testing.expectEqual(@as(usize, 2), write_info.param_types.len);
    try std.testing.expect(write_info.param_types[0].? == *PtyType);
    try std.testing.expect(write_info.param_types[1].? == []const u8);

    const peek_info = @typeInfo(@TypeOf(PtyType.outputAvailable)).@"fn";
    try std.testing.expectEqual(@as(usize, 1), peek_info.param_types.len);
    try std.testing.expect(peek_info.param_types[0].? == *PtyType);

    const cancel_info = @typeInfo(@TypeOf(PtyType.cancelOutputRead)).@"fn";
    try std.testing.expectEqual(@as(usize, 1), cancel_info.param_types.len);
    try std.testing.expect(cancel_info.param_types[0].? == *PtyType);
}

test "platform pty binds each session to its creating console host api" {
    try std.testing.expect(@hasField(Pty, "api"));
}
