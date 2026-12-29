//! A JavaScript string is a sequence of UTF-16 code units. Internally encode
//! each unit separately (CESU-8). Byte equality, ordering, concatenation and
//! substring search then work even across a boundary between two surrogates.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Bytes = std.ArrayList(u8);
pub const nan = std.math.nan(f64);
pub const inf = std.math.inf(f64);
/// Names are often short and identifiers frequently borrow the same
/// source bytes. Reject unrelated keys before the general comparison.
pub inline fn eq(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (a.len == 0 or a.ptr == b.ptr) return true;
    if (a[0] != b[0]) return false;
    if (@inComptime()) return std.mem.eql(u8, a, b);
    return equalBytes(a, b);
}

pub fn startsWith(s: []const u8, prefix: []const u8) bool {
    return prefix.len <= s.len and eq(s[0..prefix.len], prefix);
}

pub fn endsWith(s: []const u8, suffix: []const u8) bool {
    return suffix.len <= s.len and eq(s[s.len - suffix.len ..], suffix);
}

// Keys can be arbitrarily aligned, including views into larger strings.
// A typed load lets the backend read a block directly, without packing
// individual bytes into lanes or making a temporary aligned copy.
inline fn load(comptime T: type, bytes: []const u8) T {
    return @as(*align(1) const T, @ptrCast(bytes[0..@sizeOf(T)])).*;
}

inline fn sameEnds(comptime T: type, a: []const u8, b: []const u8) bool {
    const last = a.len - @sizeOf(T);
    return (load(T, a) ^ load(T, b)) | (load(T, a[last..]) ^ load(T, b[last..])) == 0;
}

/// Equal lengths are known at the call site. Overlap the last block
/// with the preceding one so every read stays within its slice.
pub fn equalBytes(a: []const u8, b: []const u8) bool {
    std.debug.assert(a.len == b.len);
    if (a.len <= 16) {
        if (a.len >= 8) return sameEnds(u64, a, b);
        if (a.len >= 4) return sameEnds(u32, a, b);
        if (a.len == 0) return true;
        return a[0] == b[0] and a[a.len / 2] == b[a.len / 2] and a[a.len - 1] == b[a.len - 1];
    }
    if (a.len < 32) return equalBlocks(16, a, b);
    return equalBlocks(32, a, b);
}

inline fn equalBlocks(comptime width: usize, a: []const u8, b: []const u8) bool {
    const Block = @Vector(width / 8, u64);
    const last = a.len - width;
    var i: usize = 0;
    while (i < last) : (i += width) {
        if (@reduce(.Or, load(Block, a[i..]) != load(Block, b[i..]))) return false;
    }
    return !@reduce(.Or, load(Block, a[last..]) != load(Block, b[last..]));
}

test "unaligned byte equality covers every position and stops at the slice boundary" {
    var first: [516]u8 = undefined;
    var second: [521]u8 = @splat(0xcc);
    for (&first, 0..) |*byte, i| byte.* = @truncate(i * 71);
    for (0..514) |n| {
        const a = first[1..][0..n];
        const b = second[7..][0..n];
        @memcpy(b, a);
        second[7 + n] = ~first[1 + n];
        try std.testing.expect(eq(a, b));
        try std.testing.expect(!eq(a, second[7..][0 .. n + 1]));
        for (b) |*byte| {
            byte.* ^= 0x80;
            try std.testing.expect(!equalBytes(a, b));
            byte.* ^= 0x80;
        }
    }
}

pub fn read(s: []const u8, i: *usize) u21 {
    const start = i.*;
    if (s[start] < 128) {
        i.* += 1;
        return s[start];
    }
    const n = std.unicode.utf8ByteSequenceLength(s[start]) catch 1;
    i.* = @min(start + n, s.len);
    if (i.* - start != n or n == 1) return 0xfffd;
    return std.unicode.wtf8Decode(s[start..i.*]) catch 0xfffd;
}

pub fn appendUnit(out: *Bytes, a: Allocator, unit: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.wtf8Encode(unit, &buf) catch unreachable;
    try out.appendSlice(a, buf[0..n]);
}

pub fn append(out: *Bytes, a: Allocator, cp: u21) !void {
    if (cp <= 0xffff) return appendUnit(out, a, cp);
    try appendUnit(out, a, 0xd800 + ((cp - 0x10000) >> 10));
    try appendUnit(out, a, 0xdc00 + (cp & 0x3ff));
}

pub fn codePoint(s: []const u8, i: *usize) u21 {
    const first = read(s, i);
    if (first >= 0xd800 and first <= 0xdbff and i.* < s.len) {
        var end = i.*;
        const next = read(s, &end);
        if (next >= 0xdc00 and next <= 0xdfff) {
            i.* = end;
            return 0x10000 + ((first - 0xd800) << 10) + (next - 0xdc00);
        }
    }
    return first;
}

pub fn utf8(a: Allocator, s: []const u8) ![]const u8 {
    return external(a, s, false);
}

/// Dynamic ECMAScript source can contain unpaired surrogates. Keep them
/// during compilation even though host-facing UTF-8 output replaces them.
pub fn wtf8(a: Allocator, s: []const u8) ![]const u8 {
    return external(a, s, true);
}

fn external(a: Allocator, s: []const u8, preserve: bool) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, 0xed) == null) return s;
    var out: Bytes = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const cp = codePoint(s, &i);
        try appendUnit(&out, a, if (!preserve and cp >= 0xd800 and cp <= 0xdfff) 0xfffd else cp);
    }
    return out.items;
}

pub fn fromUtf8(a: Allocator, s: []const u8) ![]const u8 {
    var out: Bytes = .empty;
    var i: usize = 0;
    while (i < s.len) try append(&out, a, read(s, &i));
    return out.items;
}

pub fn len(s: []const u8) usize {
    var n: usize = 0;
    for (s) |byte| n += @intFromBool(byte & 0xc0 != 0x80);
    return n;
}

pub fn offset(s: []const u8, units: usize) usize {
    var n: usize = 0;
    for (s, 0..) |byte, i| {
        if (byte & 0xc0 == 0x80) continue;
        if (n == units) return i;
        n += 1;
    }
    return s.len;
}

pub fn slice(s: []const u8, start: usize, end: usize) []const u8 {
    if (start >= end) return "";
    const rest = s[offset(s, start)..];
    return rest[0..offset(rest, end - start)];
}

pub fn isLine(c: u21) bool {
    return c == '\r' or c == '\n' or c == 0x2028 or c == 0x2029;
}

pub fn isSpace(c: u21) bool {
    return switch (c) {
        9...13, 32, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

pub fn trim(s: []const u8, left: bool, right: bool) []const u8 {
    var start: usize = 0;
    var end: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const prev = i;
        if (isSpace(read(s, &i))) {
            if (start == prev) start = i;
        } else end = i;
    }
    const from = if (left) start else 0;
    return s[from..if (right) @max(from, end) else s.len];
}

pub fn digit(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'z' => c - 'a' + 10,
        'A'...'Z' => c - 'A' + 10,
        else => 255,
    };
}

pub fn radixOf(s: []const u8) u8 {
    if (s.len < 2 or s[0] != '0') return 10;
    return switch (s[1]) {
        'b', 'B' => 2,
        'o', 'O' => 8,
        'x', 'X' => 16,
        else => 10,
    };
}

/// Convert a nondecimal integer with one round-to-nearest-even operation.
/// A finite binary64 integer fits in 1024 bits. After overflow we still
/// validate the suffix so invalid numeric strings continue to produce NaN.
pub fn radixInteger(s: []const u8, base: u8) f64 {
    if (s.len == 0) return nan;
    const Wide = @Int(.unsigned, 2 * @bitSizeOf(usize));
    var limbs: [1024 / @bitSizeOf(usize)]usize = undefined;
    limbs[0] = 0;
    var count: usize = 1;
    var overflow = false;
    for (s) |c| {
        const d = digit(c);
        if (d >= base) return nan;
        if (overflow) continue;
        var carry: usize = d;
        for (limbs[0..count]) |*limb| {
            const product = @as(Wide, limb.*) * base + carry;
            limb.* = @truncate(product);
            carry = @intCast(product >> @bitSizeOf(usize));
        }
        if (carry != 0) {
            if (count == limbs.len) {
                overflow = true;
                continue;
            }
            limbs[count] = carry;
            count += 1;
        }
    }
    if (overflow) return inf;
    if (count == 1) return @floatFromInt(limbs[0]);
    const n = std.math.big.int.Const{ .limbs = limbs[0..count], .positive = true };
    return n.toFloat(f64, .nearest_even)[0];
}

pub const decimal_powers = blk: {
    var table: [16]f64 = undefined;
    table[0] = 1;
    for (1..table.len) |i| table[i] = table[i - 1] * 10;
    break :blk table;
};

pub fn parseNumber(raw: []const u8) f64 {
    // All decimal integers with at most fifteen digits convert exactly.
    // Keep a leading minus on zero, which is observable via Object.is.
    if (raw.len > 0 and raw.len <= 16) {
        const minus = raw[0] == '-';
        const sign_len: usize = @intFromBool(minus or raw[0] == '+');
        const digits = raw[sign_len..];
        if (digits.len > 0) {
            var n: u64 = 0;
            var decimal: usize = 0;
            for (digits, 0..) |c, i| {
                if (c == '.' and decimal == 0) {
                    decimal = i + 1;
                    continue;
                }
                if (!std.ascii.isDigit(c)) break;
                n = 10 * n + (c - '0');
            } else {
                const count = digits.len - @as(usize, @intFromBool(decimal != 0));
                if (count != 0 and count <= 15) {
                    // Both the significand and the power of ten are
                    // exactly representable. There is one rounding.
                    const integer: f64 = @floatFromInt(n);
                    const result = if (decimal != 0) integer / decimal_powers[digits.len - decimal] else integer;
                    return if (minus) -result else result;
                }
            }
        }
    }
    const s = trim(raw, true, true);
    if (s.len == 0) return 0;
    if (eq(s, "Infinity") or eq(s, "+Infinity")) return inf;
    if (eq(s, "-Infinity")) return -inf;
    const radix = radixOf(s);
    if (radix != 10) return radixInteger(s[2..], radix);
    for (s) |c| switch (c) {
        '0'...'9', '+', '-', 'e', 'E', '.' => {},
        else => return nan,
    };
    return std.fmt.parseFloat(f64, s) catch nan;
}

const digit_pairs = blk: {
    var table: [200]u8 = undefined;
    for (0..100) |n| {
        table[2 * n] = '0' + n / 10;
        table[2 * n + 1] = '0' + n % 10;
    }
    break :blk table;
};

/// Write the shortest decimal representation of an exact integer.
fn integerText(buf: *[64]u8, value: i64) []const u8 {
    return writeInteger(buf, value);
}

/// A sign and ten decimal digits cover the entire signed 32-bit range.
pub fn shortInteger(buf: *[11]u8, value: i32) []const u8 {
    return writeInteger(buf, value);
}

/// Twenty digits cover every host-sized index on 32-bit and 64-bit targets.
pub fn indexBytes(buf: *[20]u8, value: usize) []const u8 {
    return writeInteger(buf, value);
}

fn writeInteger(buf: []u8, value: anytype) []const u8 {
    var x = @abs(value);
    var end: usize = buf.len;
    while (x >= 100) {
        const p = 2 * (x % 100);
        end -= 2;
        buf[end..][0..2].* = digit_pairs[p..][0..2].*;
        x /= 100;
    }
    if (x >= 10) {
        end -= 2;
        buf[end..][0..2].* = digit_pairs[2 * x ..][0..2].*;
    } else {
        end -= 1;
        buf[end] = '0' + @as(u8, @intCast(x));
    }
    if (value < 0) {
        end -= 1;
        buf[end] = '-';
    }
    return buf[end..];
}

/// Use a six-place decimal grid only where its spacing is larger than
/// an entire rounding interval. A candidate must round back to n in
/// one correctly rounded division of exact integers. If so, no shorter
/// decimal can represent n except by omitting trailing zeroes here.
fn shortFraction(buf: *[64]u8, n: f64) ?[]const u8 {
    const x = @abs(n);
    if (!(x >= 1e-6 and x < 4294967296.0)) return null;
    const scaled: u64 = @intFromFloat(x * 1_000_000 + 0.5);
    const exact: f64 = @floatFromInt(scaled);
    if (exact / 1_000_000 != x) return null;
    const integer = integerText(buf, @intCast(scaled / 1_000_000));
    const sign: usize = @intFromBool(n < 0);
    if (sign != 0) buf[0] = '-';
    @memcpy(buf[sign..][0..integer.len], integer);
    var i = sign + integer.len;
    buf[i] = '.';
    i += 1;
    const part: u32 = @intCast(scaled % 1_000_000);
    inline for (.{ 10_000, 100, 1 }) |divisor| {
        const p = (part / divisor) % 100 * 2;
        buf[i..][0..2].* = digit_pairs[p..][0..2].*;
        i += 2;
    }
    while (buf[i - 1] == '0') i -= 1;
    return buf[0..i];
}

pub fn number(buf: *[64]u8, n: f64) []const u8 {
    if (n == 0) return "0";
    if (@abs(n) <= 9007199254740991.0 and n == @trunc(n)) {
        const i: i64 = @intFromFloat(n);
        return integerText(buf, i);
    }
    if (shortFraction(buf, n)) |s| return s;
    if (std.math.isNan(n)) return "NaN";
    if (n == inf) return "Infinity";
    if (n == -inf) return "-Infinity";
    const scientific = @abs(n) >= 1e21 or @abs(n) < 1e-6;
    const s = std.fmt.float.render(buf, n, .{ .mode = if (scientific) .scientific else .decimal }) catch unreachable;
    if (scientific and @abs(n) >= 1e21) {
        const pos = std.mem.indexOfScalar(u8, s, 'e').? + 1;
        std.mem.copyBackwards(u8, buf[pos + 1 .. s.len + 1], buf[pos..s.len]);
        buf[pos] = '+';
        return buf[0 .. s.len + 1];
    }
    return s;
}

pub fn toUint32(n: f64) u32 {
    // Select the integral low 32 bits of the significand. At exponent
    // 84 or larger every finite Number is already a multiple of 2^32.
    const bits: u64 = @bitCast(n);
    const field = (bits >> 52) & 0x7ff;
    if (field < 1023 or field >= 1107) return 0;
    const sig = (bits & 0xfffffffffffff) | 0x10000000000000;
    const mag: u32 = if (field < 1075) @truncate(sig >> @as(u6, @intCast(1075 - field))) else @as(u32, @truncate(sig)) << @as(u5, @intCast(field - 1075));
    return if (bits >> 63 != 0) 0 -% mag else mag;
}

pub fn toInt32(n: f64) i32 {
    return @bitCast(toUint32(n));
}

test "UTF-16 indices survive surrogate splits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try fromUtf8(a, "a😀z");
    try std.testing.expectEqual(4, len(s));
    try std.testing.expectEqualStrings("😀", try utf8(a, slice(s, 1, 3)));
    try std.testing.expectEqualStrings("�", try utf8(a, slice(s, 2, 3)));
}

test "number conversion follows ECMAScript boundaries" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1e+21", number(&b, 1e21));
    try std.testing.expectEqualStrings("0.000001", number(&b, 1e-6));
    try std.testing.expectEqualStrings("1e-7", number(&b, 1e-7));
    try std.testing.expectEqualStrings("0", number(&b, -0.0));
    try std.testing.expectEqual(-1, toInt32(4294967295.0));
    try std.testing.expectEqual(1, toUint32(4294967297.5));
    try std.testing.expect(std.math.isNan(parseNumber("1_0")));
}

test "optimized fraction formatting agrees with shortest decimal rendering" {
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    var state: u64 = 314159;
    for (0..25000) |i| {
        state = state *% 6364136223846793005 +% 1;
        const denominator = decimal_powers[1 + i % 6];
        const range: u64 = @intFromFloat(denominator * 4294967296.0);
        const units: f64 = @floatFromInt(state % range);
        const x = units / denominator;
        for ([_]f64{ x, -x, @as(f64, @bitCast(@as(u64, @bitCast(x)) + 1)) }) |n| {
            if (@abs(n) < 1e-6) continue;
            const expected = try std.fmt.float.render(&b, n, .{ .mode = .decimal });
            try std.testing.expectEqualStrings(expected, number(&a, n));
        }
    }
}
