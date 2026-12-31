//! Use Zig's test protocol, logging, leak checks and stack traces unchanged.
const std = @import("std");
const runner = @import("default_runner");

pub const std_options = runner.std_options;
pub const main = runner.main;
pub const fuzz = runner.fuzz;

pub const debug = struct {
    // In Zig 0.17.1 the default global arena retains unwind scratch space
    // across millions of stack traces captured by std.testing.allocator.
    pub fn getDebugInfoAllocator() std.mem.Allocator {
        return std.heap.smp_allocator;
    }
};
