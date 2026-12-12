//! wispterm-bench — standalone CPU-side benchmark CLI.
//!
//! Build with `zig build -Demit-bench -Doptimize=fast` (mirrors Ghostty's
//! `zig build -Demit-bench`). Deliberately a separate artifact, not part of the
//! default install or app packaging: it links ghostty-vt for the TerminalStream
//! case and is intended for branch-to-branch performance comparisons.
const app_io = @import("runtime.zig");
const std = @import("std");
const cli = @import("benchmark/cli.zig");

pub fn main(context: std.process.Init) !void {
    app_io.init(context);
    const allocator = context.gpa;

    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = try app_io.args().toSlice(args_arena.allocator());

    try cli.run(allocator, args[1..]);
}

// Zig does not analyze main() in a test binary. Pull the benchmark cases
// and their helpers into the test root explicitly.
test {
    _ = cli;
    _ = @import("benchmark/TerminalStream.zig");
    _ = @import("benchmark/Benchmark.zig");
    _ = @import("benchmark/options.zig");
    _ = @import("benchmark/payload.zig");
    _ = @import("benchmark/report.zig");
    _ = @import("benchmark/stats.zig");
    _ = @import("benchmark/scenarios.zig");
}
