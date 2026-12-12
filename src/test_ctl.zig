//! Keep the control socket tests in the same module as the host I/O context.
test {
    _ = @import("ctl/socket_test.zig");
    _ = @import("platform/proxy_socket.zig");
}
