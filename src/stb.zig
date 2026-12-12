//! The subset of Ghostty's bundled stb_image.h used by WispTerm.
pub extern fn stbi_load(filename: [*c]const u8, x: *c_int, y: *c_int, channels: *c_int, desired: c_int) [*c]u8;
pub extern fn stbi_load_from_memory(buffer: [*c]const u8, len: c_int, x: *c_int, y: *c_int, channels: *c_int, desired: c_int) [*c]u8;
pub extern fn stbi_image_free(data: ?*anyopaque) void;
