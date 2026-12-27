//! Non-executable byte storage. Large Linux buffers use demand-zero
//! mappings. Ordinary allocations still go through the embedding allocator.
const std = @import("std");
const A = std.mem.Allocator;
pub const supported = @import("builtin").os.tag == .linux;
pub const threshold = 16 * 1024 * 1024;
pub const limit = if (supported and @bitSizeOf(usize) >= 64) std.math.maxInt(u32) else 128 * 1024 * 1024;

pub fn release(a: A, bytes: []u8, mapped: bool) void {
    if (bytes.len == 0) return;
    if (comptime supported) {
        if (mapped) {
            std.posix.munmap(@alignCast(bytes));
            return;
        }
    }
    a.free(bytes);
}
pub fn resize(a: A, old: []u8, size: usize, mapped: bool) ?[]u8 {
    if (size == old.len) return old;
    if (size == 0) {
        release(a, old, mapped);
        return &.{};
    }
    if (comptime supported) {
        if (mapped) {
            if (old.len == 0) return std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch null;
            const page = std.heap.pageSize();
            const before = std.mem.alignForward(usize, old.len, page);
            const after = std.mem.alignForward(usize, size, page);
            const bytes = if (before == after) old.ptr[0..size] else std.posix.mremap(@alignCast(old.ptr), before, after, .{ .MAYMOVE = true }, null) catch return null;
            // A shrink can leave data beyond the logical end of the last
            // page. The kernel only zeroes newly mapped pages.
            if (size > old.len) @memset(bytes[old.len..@min(size, before)], 0);
            return bytes[0..size];
        }
    }
    const bytes = a.realloc(old, size) catch return null;
    if (size > old.len) @memset(bytes[old.len..], 0);
    return bytes;
}
