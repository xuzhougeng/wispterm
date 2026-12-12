const builtin = @import("builtin");

extern fn wispterm_local_offset_seconds() c_int;

/// Seconds east of UTC for the current moment. The session caches this value.
/// Freestanding tools without libc display UTC.
pub fn localOffsetSeconds() i32 {
    return if (builtin.link_libc) wispterm_local_offset_seconds() else 0;
}
