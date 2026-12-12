//! Compile-time fixtures shared by tests that exercise input size limits.
pub fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    const bytes: [count][text.len]u8 = @splat(text[0..text.len].*);
    return comptime @ptrCast(&bytes);
}
