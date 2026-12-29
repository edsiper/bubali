//! Exact accumulation for Math.sumPrecise. Every finite binary64 value is
//! an integer multiple of 2^-1074. Even a sum of 2^53 maximum values fits
//! in 34 limbs. Only the final conversion rounds, with ties to even.
const std = @import("std");
const rt = @import("vm.zig");
const V = @import("value.zig").Value;
const iterator = @import("iterator.zig");
const hidden = 1 << 52;
const sign = 1 << 63;
const inf = 0x7ff0000000000000;
const Magnitude = struct {
    words: [34]u64 = @splat(0),

    fn add(m: *Magnitude, x: u64) void {
        const exp: usize = @intCast(x >> 52);
        const frac = (x & (hidden - 1)) | @as(u64, if (exp == 0) 0 else hidden);
        const shift = exp -| 1;
        var i = shift / 64;
        var carry = @as(u128, frac) << @intCast(shift % 64);
        while (carry > 0) : (i += 1) {
            carry += m.words[i];
            m.words[i] = @truncate(carry);
            carry >>= 64;
        }
    }

    fn less(a: Magnitude, b: Magnitude) bool {
        var i = a.words.len;
        while (i > 0) {
            i -= 1;
            if (a.words[i] != b.words[i]) return a.words[i] < b.words[i];
        }
        return false;
    }

    fn subtract(a: *Magnitude, b: Magnitude) void {
        var borrow: u64 = 0;
        for (&a.words, b.words) |*word, y| {
            const x, const b1 = @subWithOverflow(word.*, borrow);
            word.*, const b2 = @subWithOverflow(x, y);
            borrow = b1 | b2;
        }
        std.debug.assert(borrow == 0);
    }

    fn rounded(m: *const Magnitude) u64 {
        var i = m.words.len;
        while (i > 0 and m.words[i - 1] == 0) i -= 1;
        if (i == 0) return 0;
        const top = i * 64 - 1 - @as(usize, @clz(m.words[i - 1]));
        if (top <= 52) return m.words[0];
        const discard = top - 52;
        if (discard >= 2046) return inf;
        const pos = discard / 64;
        const offset = discard % 64;
        var result = m.words[pos] >> @intCast(offset);
        if (offset != 0) result |= m.words[pos + 1] << @intCast(64 - offset);
        result += @as(u64, discard) << 52;
        const guard = (discard - 1) / 64;
        const bit = @as(u64, 1) << @intCast((discard - 1) % 64);
        if (m.words[guard] & bit == 0) return result;
        if ((result & 1) != 0 or (m.words[guard] & (bit - 1)) != 0) return result + 1;
        for (m.words[0..guard]) |word| if (word != 0) return result + 1;
        return result;
    }
};

const Accumulator = struct {
    positive: Magnitude = .{},
    negative: Magnitude = .{},
    negative_zero: bool = true,
    pos_inf: bool = false,
    neg_inf: bool = false,
    nan: bool = false,

    inline fn add(sum: *Accumulator, number: V) void {
        const bits = number.bits;
        if (bits != sign) sum.negative_zero = false;
        const x = bits & (@as(u64, sign) - 1);
        if (x > inf) sum.nan = true else if (x == inf) {
            if (bits == inf) sum.pos_inf = true else sum.neg_inf = true;
        } else if (bits == x) sum.positive.add(x) else sum.negative.add(x);
    }

    fn finish(sum: *Accumulator) V {
        if (sum.nan or (sum.pos_inf and sum.neg_inf)) return V.nan;
        if (sum.pos_inf) return .{ .bits = inf };
        if (sum.neg_inf) return .{ .bits = inf | sign };
        if (sum.negative_zero) return .{ .bits = sign };
        if (sum.positive.less(sum.negative)) {
            sum.negative.subtract(sum.positive);
            return .{ .bits = sum.negative.rounded() | sign };
        }
        sum.positive.subtract(sum.negative);
        return .{ .bits = sum.positive.rounded() };
    }
};

const mem = @import("heap.zig");

// Non-shared views use native byte order. No JavaScript runs between
// taking the length and reading the last element. An unaligned view is
// still safe because bytesAsSlice preserves the input's alignment.
fn viewSum(comptime T: type, bytes: []const u8) V {
    const input = std.mem.bytesAsSlice(T, bytes);
    if (@typeInfo(T) == .int) {
        // Up to 2^31-1 terms of at most 32 bits fit in a signed 64-bit
        // accumulator. The conversion to Number rounds exactly once.
        var total: i64 = 0;
        for (input) |n| total += n;
        return V.int(total);
    }
    var sum = Accumulator{};
    for (input) |n| sum.add(V.num(n));
    return sum.finish();
}

fn typed(view: mem.View, index: *usize) ?V {
    const buf = view.backing();
    if (buf.shared or view.kind == .data or view.kind.big()) return null;
    const size = view.byteLength() orelse return null;
    const width = view.kind.size();
    const count = size / width;
    if (index.* >= count) return .{ .bits = sign };
    if (count - index.* > std.math.maxInt(i32)) return null;
    const data = buf.bytes[view.offset..][index.* * width .. size];
    index.* = count;
    return switch (view.kind) {
        .int8 => viewSum(i8, data),
        .uint8, .uint8_clamped => viewSum(u8, data),
        .int16 => viewSum(i16, data),
        .uint16 => viewSum(u16, data),
        .int32 => viewSum(i32, data),
        .uint32 => viewSum(u32, data),
        .float16 => viewSum(f16, data),
        .float32 => viewSum(f32, data),
        .float64 => viewSum(f64, data),
        else => unreachable,
    };
}

// Acquire the actual iterator record first. Its factory or next getter
// can execute arbitrary code, and the returned iterator may be shared
// with JS or already partly consumed. Commit progress only on success.
// A hole, non-number or unusual layout resumes ordinary iteration from
// the original position, preserving getters and IteratorClose.
fn direct(vm: *rt.Engine, it: *mem.Iterator) ?V {
    if (it.done or !it.target.isObject()) return null;
    const source = mem.Object.from(it.target);
    if (it.kind == .values and source.data == .view) {
        const result = typed(source.data.view.*, &it.index) orelse return null;
        it.done = true;
        vm.stats.view_sums += 1;
        return result;
    }
    const items = source.itemSlice();
    var sum = Accumulator{};
    switch (it.kind) {
        .values => {
            if (source.data != .array or source.array_flags.sparse_indices or items.len != source.indexedLength()) return null;
            for (items[@min(it.index, items.len)..]) |v| {
                if (!v.isNumber()) return null;
                sum.add(v);
            }
            vm.stats.array_sums += 1;
        },
        .map_keys, .map_values, .set_values => {
            const off = @as(usize, @intFromBool(it.kind == .map_values));
            var i = it.index;
            while (i + 1 < items.len) : (i += 2) {
                if (items[i].is(V.empty)) continue;
                const v = items[i + off];
                if (!v.isNumber()) return null;
                sum.add(v);
            }
            vm.stats.collection_sums += 1;
        },
        else => return null,
    }
    it.index = @max(it.index, items.len);
    it.done = true;
    return sum.finish();
}

/// A trained Math.sumPrecise call can select the built-in iterator
/// protocol before opening a record. Both factory and next must be
/// protected. A failed scan changes nothing, so baseline can acquire
/// the actual iterator and perform IteratorClose on an abrupt exit.
pub fn guarded(vm: *rt.Engine, input: V) ?V {
    if (!input.isObject() or !vm.canSkipBuiltin() or vm.options.max_call_depth -| vm.call_depth < 2) return null;
    const obj = mem.Object.from(input);
    if (obj.realm != vm.realm) return null;
    switch (obj.data) {
        .array => if (!iterator.standardArray(vm, input)) return null,
        .view => |view| {
            if (!vm.protectors.array_iterator or !vm.protectors.typed_iterator or view.kind == .data) return null;
            // Each concrete TypedArray prototype inherits @@iterator
            // from %TypedArray%.prototype. Verify both live links.
            if (!obj.proto.is(vm.realm.typed_protos[@backingInt(view.kind)]) or
                !mem.Object.from(obj.proto).proto.is(vm.proto(.typed_array))) return null;
        },
        .set => if (!vm.protectors.set_iterator or !obj.proto.is(vm.proto(.set))) return null,
        else => return null,
    }
    var it = mem.Iterator{ .target = input, .kind = if (obj.data == .set) .set_values else .values };
    const value = direct(vm, &it) orelse return null;
    vm.stats.inlined_sums += 1;
    return value;
}

pub fn precise(vm: *rt.Engine, input: V) rt.Error!V {
    const it = try iterator.from(vm, input, false);
    if (vm.canSkipBuiltin()) if (direct(vm, mem.Object.from(it).data.iterator)) |value| return value;
    var sum = Accumulator{};
    var count: u64 = 0;
    while (true) {
        try vm.tick();
        const step = try iterator.next(vm, it);
        if (step.done) break;
        errdefer iterator.closeAbrupt(vm, it);
        if (count == 9007199254740991) return vm.typeError("Too many summands");
        count += 1;
        if (!step.value.isNumber()) return vm.typeError("Math.sumPrecise requires numbers");
        sum.add(step.value);
    }
    return sum.finish();
}
