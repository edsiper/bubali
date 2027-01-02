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

pub const simd_width: usize = blk: {
    const suggested = std.simd.suggestVectorLength(u8) orelse 16;
    break :blk if (suggested >= 32) 32 else 16;
};
const Vec = @Vector(simd_width, u8);
const MaskInt = @Int(.unsigned, simd_width);
const is_little = @import("builtin").cpu.arch.endian() == .little;

inline fn firstBit(mask: MaskInt) usize {
    return if (is_little) @ctz(mask) else @clz(mask);
}

inline fn lastBit(mask: MaskInt) usize {
    return if (is_little) (simd_width - 1 - @clz(mask)) else @ctz(mask);
}

inline fn clearFirstBit(mask: MaskInt, lane: usize) MaskInt {
    return if (is_little) mask & (mask - 1) else mask ^ (@as(MaskInt, 1) << @intCast(simd_width - 1 - lane));
}

inline fn clearLastBit(mask: MaskInt, lane: usize) MaskInt {
    return mask ^ (@as(MaskInt, 1) << @intCast(if (is_little) lane else simd_width - 1 - lane));
}

/// Short inputs and early matches are common, so start with simple blocks.
/// The standard search is unrolled and uses wider vectors on a long input.
pub fn findByte(s: []const u8, byte: u8) ?usize {
    const target: Vec = @splat(byte);
    var i: usize = 0;
    while (s.len - i >= simd_width) : (i += simd_width) {
        if (i == 8 * simd_width) return std.mem.findScalarPos(u8, s, i, byte);
        const mask: MaskInt = @bitCast(@as(Vec, s[i..][0..simd_width].*) == target);
        if (mask != 0) return i + firstBit(mask);
    }
    while (i < s.len) : (i += 1) {
        if (s[i] == byte) return i;
    }
    return null;
}

pub inline fn findBytePos(s: []const u8, start: usize, byte: u8) ?usize {
    if (start >= s.len) return null;
    return if (findByte(s[start..], byte)) |off| start + off else null;
}

pub fn findByteLast(s: []const u8, byte: u8) ?usize {
    const target: Vec = @splat(byte);
    var end = s.len;
    while (end >= simd_width) {
        const base = end - simd_width;
        const v: Vec = s[base..][0..simd_width].*;
        const mask: MaskInt = @bitCast(v == target);
        if (mask != 0) return base + lastBit(mask);
        end = base;
    }
    while (end > 0) {
        end -= 1;
        if (s[end] == byte) return end;
    }
    return null;
}

pub fn countByte(s: []const u8, byte: u8) usize {
    const target: Vec = @splat(byte);
    var total: usize = 0;
    var i: usize = 0;
    while (s.len - i >= simd_width) : (i += simd_width) {
        const v: Vec = s[i..][0..simd_width].*;
        const mask: MaskInt = @bitCast(v == target);
        total += @popCount(mask);
    }
    while (i < s.len) : (i += 1) {
        total += @intFromBool(s[i] == byte);
    }
    return total;
}

/// Portable SIMD two-byte prefilter substring search. Never reads beyond s.
pub fn findBytes(s: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > s.len) return null;
    if (needle.len == 1) return std.mem.findScalar(u8, s, needle[0]);

    const first = needle[0];
    const last = needle[needle.len - 1];
    const span = needle.len - 1;
    const v_first: Vec = @splat(first);
    const v_last: Vec = @splat(last);
    const mid = needle[1..span];

    var i: usize = 0;
    while (s.len - i >= span + simd_width) : (i += simd_width) {
        const a: Vec = s[i..][0..simd_width].*;
        const b: Vec = s[i + span ..][0..simd_width].*;
        var mask: MaskInt = @as(MaskInt, @bitCast(a == v_first)) & @as(MaskInt, @bitCast(b == v_last));
        while (mask != 0) {
            const lane = firstBit(mask);
            const pos = i + lane;
            if (mid.len == 0 or equalBytes(s[pos + 1 .. pos + span], mid)) return pos;
            mask = clearFirstBit(mask, lane);
        }
    }

    const limit = s.len - needle.len;
    while (i <= limit) : (i += 1) {
        if (s[i] == first and s[i + span] == last) {
            if (mid.len == 0 or equalBytes(s[i + 1 .. i + span], mid)) return i;
        }
    }
    return null;
}

pub inline fn findBytesPos(s: []const u8, start: usize, needle: []const u8) ?usize {
    if (start > s.len) return null;
    return if (findBytes(s[start..], needle)) |off| start + off else null;
}

/// Reverse portable SIMD two-byte prefilter substring search. Never reads beyond s.
pub fn findBytesLast(s: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return s.len;
    if (needle.len > s.len) return null;
    if (needle.len == 1) return findByteLast(s, needle[0]);

    const first = needle[0];
    const last = needle[needle.len - 1];
    const span = needle.len - 1;
    const v_first: Vec = @splat(first);
    const v_last: Vec = @splat(last);
    const mid = needle[1..span];

    var end = s.len - span; // exclusive upper bound of valid start indices
    while (end >= simd_width) {
        const base = end - simd_width;
        const a: Vec = s[base..][0..simd_width].*;
        const b: Vec = s[base + span ..][0..simd_width].*;
        var mask: MaskInt = @as(MaskInt, @bitCast(a == v_first)) & @as(MaskInt, @bitCast(b == v_last));
        while (mask != 0) {
            const lane = lastBit(mask);
            const pos = base + lane;
            if (mid.len == 0 or equalBytes(s[pos + 1 .. pos + span], mid)) return pos;
            mask = clearLastBit(mask, lane);
        }
        end = base;
    }

    while (end > 0) {
        end -= 1;
        if (s[end] == first and s[end + span] == last) {
            if (mid.len == 0 or equalBytes(s[end + 1 .. end + span], mid)) return end;
        }
    }
    return null;
}

pub fn asciiPrefixLen(s: []const u8) usize {
    const hi: Vec = @splat(0x80);
    var i: usize = 0;
    while (s.len - i >= simd_width) : (i += simd_width) {
        const v: Vec = s[i..][0..simd_width].*;
        const mask: MaskInt = @bitCast(v >= hi);
        if (mask != 0) return i + firstBit(mask);
    }
    while (i < s.len) : (i += 1) {
        if (s[i] >= 0x80) break;
    }
    return i;
}

pub fn asciiToLower(out: []u8, src: []const u8) void {
    convertCase(out, src, 'A');
}

pub fn asciiToUpper(out: []u8, src: []const u8) void {
    convertCase(out, src, 'a');
}

/// Flip the case of the 26 letters from `first`. The last block may overlap
/// the one before it. Every block reads the source, so that is harmless.
fn convertCase(out: []u8, src: []const u8, comptime first: u8) void {
    std.debug.assert(out.len == src.len);
    inline for (.{ simd_width, 16, 8, 4 }) |width| if (src.len >= width) {
        var i: usize = 0;
        while (src.len - i > width) : (i += width) caseBlock(width, first, out[i..][0..width], src[i..][0..width]);
        const last = src.len - width;
        return caseBlock(width, first, out[last..][0..width], src[last..][0..width]);
    };
    for (out, src) |*o, c| o.* = if (c -% first < 26) c ^ 0x20 else c;
}

inline fn caseBlock(comptime width: usize, comptime first: u8, out: *[width]u8, src: *const [width]u8) void {
    const Block = @Vector(width, u8);
    const v: Block = src.*;
    const letter = v -% @as(Block, @splat(first)) < @as(Block, @splat(26));
    out.* = v ^ @select(u8, letter, @as(Block, @splat(0x20)), @as(Block, @splat(0)));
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
    if (findByte(s, 0xed) == null) return s;
    var out: Bytes = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const cp = codePoint(s, &i);
        try appendUnit(&out, a, if (!preserve and cp >= 0xd800 and cp <= 0xdfff) 0xfffd else cp);
    }
    return out.items;
}

pub fn fromUtf8(a: Allocator, s: []const u8) ![]const u8 {
    const prefix = asciiPrefixLen(s);
    if (prefix == s.len) return a.dupe(u8, s);
    var out: Bytes = .empty;
    try out.ensureTotalCapacity(a, s.len);
    out.appendSliceAssumeCapacity(s[0..prefix]);
    var i: usize = prefix;
    while (i < s.len) {
        if (s[i] < 128) {
            const run = asciiPrefixLen(s[i..]);
            try out.appendSlice(a, s[i .. i + run]);
            i += run;
        } else {
            try append(&out, a, read(s, &i));
        }
    }
    return out.items;
}

pub fn len(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    // The plain loop is as fast on short strings, which are the common case.
    if (s.len >= 64) {
        while (s.len - i >= simd_width) : (i += simd_width) n += simd_width - continuationCount(s[i..][0..simd_width].*);
    }
    for (s[i..]) |byte| n += @intFromBool(byte & 0xc0 != 0x80);
    return n;
}

inline fn continuationCount(v: Vec) usize {
    const cont: MaskInt = @bitCast((v & @as(Vec, @splat(0xc0))) == @as(Vec, @splat(0x80)));
    return @popCount(cont);
}

/// The byte position of a code unit. The slice must start at a character.
pub fn offset(s: []const u8, units: usize) usize {
    if (units == 0) return 0;
    var n: usize = 0;
    var i: usize = 0;
    while (s.len - i >= simd_width) {
        const chunk_units = simd_width - continuationCount(s[i..][0..simd_width].*);
        if (n + chunk_units > units) break;
        n += chunk_units;
        i += simd_width;
    }
    while (i < s.len) : (i += 1) {
        if (s[i] & 0xc0 == 0x80) continue;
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

inline fn isAsciiSpace(c: u8) bool {
    return c == ' ' or (c >= 9 and c <= 13);
}

inline fn asciiSpaceMask(v: Vec) MaskInt {
    const sp: Vec = @splat(' ');
    const lo: Vec = @splat(9);
    const hi: Vec = @splat(13);
    const ctrl = @select(bool, v >= lo, v <= hi, @as(@Vector(simd_width, bool), @splat(false)));
    return @as(MaskInt, @bitCast(v == sp)) | @as(MaskInt, @bitCast(ctrl));
}

pub fn trim(s: []const u8, left: bool, right: bool) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    if (left) {
        while (end - start >= simd_width) {
            const v: Vec = s[start..][0..simd_width].*;
            const non_ws: MaskInt = ~asciiSpaceMask(v);
            if (non_ws != 0) {
                start += firstBit(non_ws);
                break;
            }
            start += simd_width;
        }
        while (start < end) {
            if (s[start] < 128) {
                if (!isAsciiSpace(s[start])) break;
                start += 1;
            } else {
                var next = start;
                if (!isSpace(read(s, &next))) break;
                start = next;
            }
        }
    }
    if (right) {
        while (end - start >= simd_width) {
            const base = end - simd_width;
            const v: Vec = s[base..][0..simd_width].*;
            const non_ws: MaskInt = ~asciiSpaceMask(v);
            if (non_ws != 0) {
                end = base + lastBit(non_ws) + 1;
                break;
            }
            end = base;
        }
        while (end > start) {
            const last_byte = s[end - 1];
            if (last_byte < 128) {
                if (!isAsciiSpace(last_byte)) break;
                end -= 1;
            } else {
                var lead = end - 1;
                var backed: usize = 0;
                while (lead > start and backed < 3 and (s[lead] & 0xc0) == 0x80) {
                    lead -= 1;
                    backed += 1;
                }
                var probe = lead;
                const cp = read(s[0..end], &probe);
                if (probe != end or !isSpace(cp)) break;
                end = lead;
            }
        }
    }
    return s[start..end];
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

test "SIMD byte and substring searches agree with std.mem across lengths and alignments" {
    var hay: [260]u8 = undefined;
    for (&hay, 0..) |*b, i| b.* = @intCast('a' + (i * 13 + 7) % 19);
    hay[0] = 'X';
    hay[15] = 'Y';
    hay[16] = 'Z';
    hay[31] = 'W';
    hay[32] = 'Q';
    hay[259] = 'K';

    for (0..64) |off| {
        const s = hay[off..];
        for ([_]u8{ 'X', 'Y', 'Z', 'W', 'Q', 'K', 'a', 'z', 0 }) |ch| {
            try std.testing.expectEqual(std.mem.findScalar(u8, s, ch), findByte(s, ch));
            try std.testing.expectEqual(std.mem.findScalarLast(u8, s, ch), findByteLast(s, ch));
            try std.testing.expectEqual(std.mem.countScalar(u8, s, ch), countByte(s, ch));
        }
    }

    for (0..80) |len_s| {
        const s = hay[3..][0..len_s];
        for (0..12) |len_n| {
            if (len_n <= len_s) {
                const start = (len_s - len_n) / 2;
                const needle = s[start..][0..len_n];
                try std.testing.expectEqual(std.mem.find(u8, s, needle), findBytes(s, needle));
                try std.testing.expectEqual(std.mem.findLast(u8, s, needle), findBytesLast(s, needle));
            }
            var miss: [12]u8 = @splat('!');
            if (len_n > 0) {
                miss[0] = 'a';
                try std.testing.expectEqual(std.mem.find(u8, s, miss[0..len_n]), findBytes(s, miss[0..len_n]));
                try std.testing.expectEqual(std.mem.findLast(u8, s, miss[0..len_n]), findBytesLast(s, miss[0..len_n]));
            }
        }
    }
}

test "SIMD len, offset, fromUtf8, trim and ASCII case agree with scalar semantics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Mixed ASCII, 2-byte, 3-byte, 4-byte emoji
    const sample = try fromUtf8(a, "0123456789abcdef_caf\xc3\xa9_\xe2\x80\x94_\xf0\x9f\x98\x80_0123456789abcdef0123456789abcdef");
    var scalar_len: usize = 0;
    for (sample) |b| scalar_len += @intFromBool(b & 0xc0 != 0x80);
    try std.testing.expectEqual(scalar_len, len(sample));
    for (0..scalar_len + 2) |u| {
        var n: usize = 0;
        var expected: usize = sample.len;
        for (sample, 0..) |b, idx| {
            if (b & 0xc0 == 0x80) continue;
            if (n == u) {
                expected = idx;
                break;
            }
            n += 1;
        }
        try std.testing.expectEqual(expected, offset(sample, u));
    }

    // Trim edge cases: ASCII spaces, Unicode spaces (NBSP, BOM, U+2028, U+3000), all-space, empty
    const nbsp = "\xc2\xa0";
    const bom = "\xef\xbb\xbf";
    const ideographic = "\xe3\x80\x80";
    const padded = "                    \t\r\n" ++ nbsp ++ "hello world" ++ ideographic ++ bom ++ "                    \t\n";
    try std.testing.expectEqualStrings("hello world", trim(padded, true, true));
    try std.testing.expectEqualStrings("hello world" ++ ideographic ++ bom ++ "                    \t\n", trim(padded, true, false));
    try std.testing.expectEqualStrings("                    \t\r\n" ++ nbsp ++ "hello world", trim(padded, false, true));
    try std.testing.expectEqualStrings("", trim("                                    \t\r\n" ++ nbsp, true, true));
    try std.testing.expectEqualStrings("", trim("", true, true));

    // ASCII case conversion across all lengths 0..80
    var src_buf: [80]u8 = undefined;
    var out_lo: [80]u8 = undefined;
    var out_hi: [80]u8 = undefined;
    var ref_lo: [80]u8 = undefined;
    var ref_hi: [80]u8 = undefined;
    for (&src_buf, 0..) |*b, i| b.* = @intCast(32 + (i % 95));
    for (0..81) |n| {
        asciiToLower(out_lo[0..n], src_buf[0..n]);
        asciiToUpper(out_hi[0..n], src_buf[0..n]);
        _ = std.ascii.lowerString(ref_lo[0..n], src_buf[0..n]);
        _ = std.ascii.upperString(ref_hi[0..n], src_buf[0..n]);
        try std.testing.expectEqualStrings(ref_lo[0..n], out_lo[0..n]);
        try std.testing.expectEqualStrings(ref_hi[0..n], out_hi[0..n]);
    }
}

test "vector text helpers match scalar references on random and malformed bytes" {
    const t = std.testing;
    const Reference = struct {
        fn trim(s: []const u8, left: bool, right: bool) []const u8 {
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
        fn fromUtf8(a: Allocator, s: []const u8) ![]const u8 {
            var out: Bytes = .empty;
            var i: usize = 0;
            while (i < s.len) try append(&out, a, read(s, &i));
            return out.items;
        }
    };
    const pieces = [_][]const u8{
        "a",                 "b",        "Z",            "@",        "[",            "`",            "{",            " ",            " ",            " ",            "\t",           "\n",               "\x0b", "\x00", "\x7f",     "0123456789abcdef",
        "                 ", "\xc2\xa0", "\xc2\x85",     "\xc3\xa9", "\xe2\x80\xa8", "\xe3\x80\x80", "\xef\xbb\xbf", "\xe1\x9a\x80", "\xe2\x80\x8b", "\xed\xa0\xbd", "\xed\xb8\x80", "\xf0\x9f\x98\x80",
        // Stray continuation bytes, truncated sequences and invalid bytes.
        "\x80", "\xa0", "\xbf\x80", "\xc2",
        "\xe3\x80",          "\xe2",     "\xf0\x9f\x98", "\xff",     "\xc0\x80",
    };
    const well_formed = 28;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(41);
    const r = prng.random();
    for (0..6000) |round| {
        _ = arena.reset(.retain_capacity);
        var out: Bytes = .empty;
        const valid = round % 2 == 0;
        for (0..r.uintAtMost(usize, if (round % 5 == 0) 60 else 9)) |_|
            try out.appendSlice(arena.allocator(), pieces[r.uintLessThan(usize, if (valid) well_formed else pieces.len)]);
        // An exact allocation lets the allocator notice a write past the end.
        const s = try t.allocator.dupe(u8, out.items);
        defer t.allocator.free(s);
        var units: usize = 0;
        for (s) |c| units += @intFromBool(c & 0xc0 != 0x80);
        try t.expectEqual(units, len(s));
        if (valid) {
            var n: usize = 0;
            for (s, 0..) |c, i| if (c & 0xc0 != 0x80) {
                try t.expectEqual(i, offset(s, n));
                n += 1;
            };
            try t.expectEqual(s.len, offset(s, n));
            for ([_][2]bool{ .{ true, true }, .{ true, false }, .{ false, true } }) |side| {
                const expected = Reference.trim(s, side[0], side[1]);
                const actual = trim(s, side[0], side[1]);
                try t.expectEqualStrings(expected, actual);
                if (actual.len != 0) try t.expectEqual(expected.ptr, actual.ptr);
            }
        }
        try t.expectEqualSlices(u8, try Reference.fromUtf8(arena.allocator(), s), try fromUtf8(arena.allocator(), s));
        const lower = try t.allocator.alloc(u8, s.len);
        defer t.allocator.free(lower);
        const upper = try t.allocator.alloc(u8, s.len);
        defer t.allocator.free(upper);
        asciiToLower(lower, s);
        asciiToUpper(upper, s);
        for (s, lower, upper) |c, l, u| {
            try t.expectEqual(std.ascii.toLower(c), l);
            try t.expectEqual(std.ascii.toUpper(c), u);
        }
        for ([_]u8{ 'a', ' ', 0x80, 0xed, 0xff }) |c| {
            try t.expectEqual(std.mem.findScalar(u8, s, c), findByte(s, c));
            try t.expectEqual(std.mem.findScalarLast(u8, s, c), findByteLast(s, c));
            try t.expectEqual(std.mem.countScalar(u8, s, c), countByte(s, c));
        }
        const at = r.uintAtMost(usize, s.len);
        const needle = s[at..][0..r.uintAtMost(usize, @min(s.len - at, 40))];
        const start = r.uintAtMost(usize, s.len);
        try t.expectEqual(std.mem.findPos(u8, s, start, needle), findBytesPos(s, start, needle));
        try t.expectEqual(std.mem.findLast(u8, s[0..start], needle), findBytesLast(s[0..start], needle));
    }
}
