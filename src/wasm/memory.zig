//! Linear memory and table growth. Fixed-length wrappers are replaced on
//! growth. Shared wrappers keep the original backing store, and resizable
//! wrappers observe the new size without changing identity.
const std = @import("std");
const linux = @import("builtin").os.tag == .linux;
const w = @import("types.zig");
const store = @import("store.zig");
const rt = @import("../vm.zig");
const mem = @import("../heap.zig");
const shared = @import("../shared.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("../value.zig").Value;
const Object = mem.Object;
const A = std.mem.Allocator;
const table_limit = 10_000_000;
const page_limit = if (@bitSizeOf(usize) < 64) 32767 else if (linux) 16 * 1024 * 1024 else 8192;
pub fn maximum(l: w.Limits) usize {
    return @intCast(@min(l.max orelse (if (l.wide) @as(u64, 1) << 48 else 65536), page_limit));
}
fn growBytes(a: A, old: []u8, size: usize) ?[]u8 {
    return @import("../byte_storage.zig").resize(a, old, size, linux);
}
fn emptyBuffer(vm: *VM, m: V, resizable: bool) Error!V {
    const l = Object.from(m).data.wasm_memory.limits;
    const buffer = try vm.object(if (l.shared) .shared_buffer else .array_buffer, .{ .buffer = .{
        .bytes = &.{},
        .maximum = if (resizable) maximum(l) * w.page else 0,
        .resizable = resizable,
        .shared = l.shared,
        .wasm_memory = m,
        .mapped = linux and !l.shared,
    } });
    if (l.shared) Object.from(buffer).flags.extensible = false;
    return buffer;
}
pub fn create(vm: *VM, l: w.Limits) Error!V {
    if (l.min > maximum(l)) return vm.rangeError("WebAssembly memory exceeds the host limit");
    const owner = try vm.object(.wasm_memory, .{ .wasm_memory = .{ .limits = l, .buffer = V.undef } });
    const m = Object.from(owner).data.wasm_memory;
    m.buffer = try emptyBuffer(vm, owner, false);
    const b = m.buf();
    const size: usize = @as(usize, @intCast(l.min)) * w.page;
    if (l.shared) {
        try vm.heap.checkGrowth(maximum(l) * w.page);
        const block = shared.Block.linear(vm.sharedAllocator(), size, maximum(l) * w.page) catch return vm.rangeError("Out of memory: cannot reserve shared WebAssembly.Memory");
        errdefer block.release();
        try vm.heap.retainShared(block);
        b.bytes = block.bytes;
        b.block = block;
        vm.heap.external_since_gc +|= size;
    } else {
        try vm.heap.checkGrowth(size);
        b.bytes = growBytes(vm.a, &.{}, size) orelse return vm.rangeError("Out of memory: cannot allocate WebAssembly.Memory");
        vm.heap.resized(0, size);
    }
    b.maximum = size;
    return owner;
}
fn discard(old: *mem.Buffer) void {
    old.bytes = &.{};
    old.detached = true;
    old.wasm_memory = V.undef;
}
fn update(vm: *VM, owner: V, delta: u64, mode: ?bool) Error!?usize {
    const m = Object.from(owner).data.wasm_memory;
    const old = m.buf();
    const resizable = mode orelse old.resizable;
    if (mode != null and resizable == old.resizable) return m.size();
    if (mode == null and delta == 0 and m.limits.shared and (old.resizable or old.maximum == m.size() * w.page)) return m.size();
    const max = maximum(m.limits);
    const before = m.size();
    if (delta > max - before) return null;
    const next = if (resizable and old.resizable) m.buffer else try emptyBuffer(vm, owner, resizable);
    const b = Object.from(next).data.buffer;
    var pages = before;
    if (old.block) |block| {
        // Concurrent grow operations must each return a distinct previous
        // length. Fixed-length SharedArrayBuffers retain their old lengths.
        while (delta != 0) {
            if (delta > max - pages) return null;
            const prev = block.size.cmpxchgWeak(pages * w.page, (pages + @as(usize, @intCast(delta))) * w.page, .seq_cst, .seq_cst) orelse break;
            pages = prev / w.page;
        }
        if (b != old) {
            // The existing wrapper already accounts for this reservation.
            try vm.heap.retainShared(block);
            block.retain();
        }
        vm.heap.external_since_gc +|= @as(usize, @intCast(delta)) * w.page;
        b.block = block;
        b.bytes = block.bytes;
    } else {
        const size = (pages + @as(usize, @intCast(delta))) * w.page;
        const prior = old.bytes.len;
        try vm.heap.checkGrowth(size - prior);
        b.bytes = growBytes(vm.a, old.bytes, size) orelse return null;
        vm.heap.resized(prior, size);
        if (b != old) discard(old);
    }
    if (!resizable) b.maximum = (pages + @as(usize, @intCast(delta))) * w.page;
    m.buffer = next;
    return pages;
}
pub fn grow(vm: *VM, owner: V, delta: u64) Error!?usize {
    return update(vm, owner, delta, null);
}
pub fn resize(vm: *VM, owner: V, bytes: usize) Error!void {
    const m = Object.from(owner).data.wasm_memory;
    const current = m.size();
    if (bytes % w.page != 0 or bytes / w.page < current) return vm.rangeError("WebAssembly memory can grow only by whole pages");
    if (m.buf().block) |block| {
        if (!block.grow(bytes)) return vm.rangeError("WebAssembly shared memory growth failed");
        return;
    }
    _ = try grow(vm, owner, bytes / w.page - current) orelse return vm.rangeError("WebAssembly memory growth failed");
}
pub fn getBuffer(vm: *VM, owner: V, mode: ?bool) Error!V {
    const m = Object.from(owner).data.wasm_memory;
    if (mode == true and m.limits.max == null) return vm.typeError("Resizable memory requires a maximum");
    if (mode != null) _ = try update(vm, owner, 0, mode);
    if (m.limits.shared and !m.buf().resizable and m.buf().maximum != m.size() * w.page) _ = try update(vm, owner, 0, null);
    return m.buffer;
}
pub fn createTable(vm: *VM, owner: V, t: w.Table, initial: V) Error!V {
    if (t.limits.min > table_limit) return vm.rangeError("WebAssembly.Table(): Property initial is above the upper bound of 10000000");
    const v = try vm.object(.wasm_table, .{ .wasm_table = .{ .owner = owner, .ty = t.ty, .limits = t.limits } });
    _ = try growTable(vm, Object.from(v), t.limits.min, initial) orelse return vm.rangeError("Unable to allocate table");
    return v;
}
pub fn growTable(vm: *VM, o: *Object, delta: u64, initial: V) Error!?usize {
    const old = o.itemSlice().len;
    const limit = @min(table_limit, o.data.wasm_table.limits.max orelse table_limit);
    if (delta > limit - old) return null;
    try o.itemList().appendNTimes(vm.heap.payloadAllocator(), initial, @intCast(delta));
    vm.heap.external_since_gc +|= @as(usize, @intCast(delta)) * @sizeOf(V);
    return old;
}

pub fn fits(size: usize, offset: w.Raw, len: w.Raw) bool {
    return offset <= size and len <= size - offset;
}
pub fn read(bytes: []const u8, width: u8, is_shared: bool) w.Raw {
    if (is_shared) {
        var result: w.Raw = 0;
        for (0..width) |i| result |= @as(w.Raw, @atomicLoad(u8, &bytes[i], .monotonic)) << @intCast(8 * i);
        return result;
    }
    return switch (width) {
        inline 1, 2, 4, 8, 16 => |n| std.mem.readInt(@Int(.unsigned, n * 8), bytes[0..n], .little),
        else => unreachable,
    };
}
pub fn write(bytes: []u8, width: u8, x: w.Raw, is_shared: bool) void {
    if (is_shared) {
        for (0..width) |i| @atomicStore(u8, &bytes[i], @truncate(x >> @intCast(8 * i)), .monotonic);
        return;
    }
    switch (width) {
        inline 1, 2, 4, 8, 16 => |n| std.mem.writeInt(@Int(.unsigned, n * 8), bytes[0..n], @truncate(x), .little),
        else => unreachable,
    }
}
pub fn copy(dst: []u8, src: []const u8, shared_dst: bool, shared_src: bool) void {
    if (!shared_src and !shared_dst) {
        @memmove(dst, src);
        return;
    }
    const reverse = @intFromPtr(dst.ptr) > @intFromPtr(src.ptr);
    for (0..src.len) |k| {
        const i = if (reverse) src.len - 1 - k else k;
        const x = if (shared_src) @atomicLoad(u8, &src[i], .monotonic) else src[i];
        if (shared_dst) @atomicStore(u8, &dst[i], x, .monotonic) else dst[i] = x;
    }
}
