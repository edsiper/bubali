//! Substring search with a worst case that grows with the sum of the input
//! lengths, in steps that charge the engine. The standard search is faster on
//! ordinary text, but takes time proportional to their product on repetitive
//! input and cannot stop half way. Only engines with a fuel limit or an
//! interrupt flag come here.
const std = @import("std");
const txt = @import("text.zig");
const VM = @import("vm.zig").Engine;
const Error = @import("vm.zig").Error;

/// Inputs this small finish long before the next check in any case.
const small = 16 * 1024;
const step = 16 * 1024;

/// Search for one needle, repeatedly if the caller wants every match.
pub const Finder = struct {
    needle: []const u8,
    reverse: bool = false,
    /// For each prefix, the length of its longest border.
    borders: []const u32 = &.{},

    pub fn next(f: *Finder, vm: *VM, s: []const u8, start: usize) Error!?usize {
        const rest = s[start..];
        const n = f.needle;
        if (n.len > rest.len) return null;
        if (n.len <= 1 or !vm.metered() or rest.len * n.len <= small) {
            const found = txt.findBytesPos(s, start, n);
            // A single byte is found much faster than it can be charged for.
            try vm.work(16 + (if (found) |i| i - start else rest.len) / 16);
            return found;
        }
        const end = try f.scan(vm, rest) orelse return null;
        return start + end - n.len;
    }

    pub fn last(vm: *VM, s: []const u8, needle: []const u8) Error!?usize {
        if (needle.len > s.len) return null;
        if (!vm.metered() or s.len * @max(1, needle.len) <= small) {
            try vm.work(16);
            return txt.findBytesLast(s, needle);
        }
        var f = Finder{ .needle = needle, .reverse = true };
        const end = try f.scan(vm, s) orelse return null;
        return s.len - end;
    }

    fn at(f: *const Finder, s: []const u8, i: usize) u8 {
        return if (f.reverse) s[s.len - 1 - i] else s[i];
    }

    fn prepare(f: *Finder, vm: *VM) Error!void {
        const n = f.needle;
        const table = try vm.temp().alloc(u32, n.len);
        table[0] = 0;
        var k: u32 = 0;
        for (1..n.len) |i| {
            if (i % step == 0) try vm.work(2 * step);
            const c = f.at(n, i);
            while (k > 0 and f.at(n, k) != c) k = table[k - 1];
            if (f.at(n, k) == c) k += 1;
            table[i] = k;
        }
        f.borders = table;
    }

    /// Returns the end of the first match, in the direction of the search.
    fn scan(f: *Finder, vm: *VM, s: []const u8) Error!?usize {
        if (f.needle.len == 0) return 0;
        if (f.borders.len == 0) try f.prepare(vm);
        const n = f.needle;
        var k: usize = 0;
        for (0..s.len) |i| {
            if (i % step == 0) try vm.work(step);
            const c = f.at(s, i);
            while (k > 0 and f.at(n, k) != c) k = f.borders[k - 1];
            if (f.at(n, k) == c) k += 1;
            if (k == n.len) {
                try vm.work(i % step);
                return i + 1;
            }
        }
        return null;
    }
};

test "metered searches agree with the standard library" {
    const t = std.testing;
    var vm = try VM.init(t.allocator, .{ .fuel = 1 << 40 });
    defer vm.deinit();
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    var text: [3000]u8 = undefined;
    var needle: [40]u8 = undefined;
    for (0..400) |round| {
        const letters: u8 = if (round % 2 == 0) 1 else 2;
        for (&text) |*c| c.* = 'a' + r.uintAtMost(u8, letters);
        const n = needle[0..r.intRangeAtMost(usize, 7, needle.len)];
        if (round % 3 == 0) {
            for (n) |*c| c.* = 'a' + r.uintAtMost(u8, letters);
        } else @memcpy(n, text[r.uintLessThan(usize, text.len - n.len)..][0..n.len]);
        var f = Finder{ .needle = n };
        var pos: usize = r.uintLessThan(usize, 100);
        while (true) {
            const found = try f.next(&vm, &text, pos);
            try t.expectEqual(std.mem.findPos(u8, &text, pos, n), found);
            pos = (found orelse break) + 1;
        }
        try t.expectEqual(std.mem.findLast(u8, &text, n), try Finder.last(&vm, &text, n));
    }
}

test "repetitive searches stop when the fuel runs out and otherwise finish" {
    const t = std.testing;
    const source =
        \\let n='a'.repeat(200000), s=(n+'b').repeat(4), m='a'.repeat(200001);
        \\[s.indexOf(m),s.lastIndexOf(m),s.split(m).length,s.replaceAll(m,'x')===s,s.includes(m)].join()
    ;
    var low = try VM.init(t.allocator, .{ .fuel = 20000, .jit = .off });
    defer low.deinit();
    try t.expectError(error.ExecutionLimit, low.eval(source, "low.js"));
    var high = try VM.init(t.allocator, .{ .fuel = 10_000_000, .jit = .off });
    defer high.deinit();
    try t.expectEqualStrings("-1,-1,1,true,false", (try high.eval(source, "high.js")).bytes());
}
