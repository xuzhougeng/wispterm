const app_io = @import("../runtime.zig");
const std = @import("std");

pub const DirectoryWatcher = struct {
    dir: std.Io.Dir,
    kq_fd: i32,
    active: bool,

    pub fn initPath(dir_path: []const u8) ?DirectoryWatcher {
        var dir = std.Io.Dir.openDirAbsolute(app_io.io(), dir_path, .{}) catch return null;
        errdefer dir.close(app_io.io());

        const kq_fd = std.c.kqueue();
        if (kq_fd < 0) return null;
        errdefer _ = std.c.close(kq_fd);

        var self = DirectoryWatcher{
            .dir = dir,
            .kq_fd = kq_fd,
            .active = false,
        };
        self.startWatch();
        return self;
    }

    fn startWatch(self: *DirectoryWatcher) void {
        const NOTE = std.c.NOTE;
        const EV = std.c.EV;
        const changes = [1]std.posix.Kevent{.{
            .ident = @bitCast(@as(isize, self.dir.handle)),
            .filter = std.c.EVFILT.VNODE,
            .flags = EV.ADD | EV.ENABLE | EV.CLEAR,
            .fflags = NOTE.DELETE | NOTE.WRITE | NOTE.EXTEND | NOTE.ATTRIB | NOTE.RENAME | NOTE.REVOKE,
            .data = 0,
            .udata = 0,
        }};
        if (std.c.kevent(self.kq_fd, &changes, changes.len, undefined, 0, null) < 0) {
            self.active = false;
            return;
        }
        self.active = true;
    }

    pub fn hasChanged(self: *DirectoryWatcher) bool {
        if (!self.active) return false;

        var timeout = std.posix.timespec{ .sec = 0, .nsec = 0 };
        var events: [8]std.posix.Kevent = undefined;
        const count = std.c.kevent(self.kq_fd, undefined, 0, &events, events.len, &timeout);
        if (count < 0) {
            self.active = false;
            return false;
        }
        return count > 0;
    }

    pub fn deinit(self: *DirectoryWatcher) void {
        _ = std.c.close(self.kq_fd);
        self.dir.close(app_io.io());
    }
};
