//! Bounds-checked binary decoding. The signed LEB rule checks unused bits
//! before sign extension, including in non-minimal representations.
const std = @import("std");
const w = @import("types.zig");
const E = w.DecodeError;
const Type = w.Type;
const Reader = @This();

bytes: []const u8,
pos: usize = 0,
base: usize = 0,
diagnostic: *w.Diagnostic,
type_count: usize = 0,
version: w.Version = .v3,
exceptions: ?*w.ExceptionMode = null,

pub fn exceptionMode(r: *Reader, mode: w.ExceptionMode) E!void {
    if (mode == .legacy and r.version != .v8) return r.bad("unknown opcode");
    const used = r.exceptions orelse return;
    if (used.* != .unset and used.* != mode) return r.bad("module uses a mix of legacy and new exception handling instructions");
    used.* = mode;
}

pub fn bad(r: *const Reader, msg: w.Name) E {
    r.diagnostic.offset = r.base + r.pos;
    r.diagnostic.message = msg;
    return error.InvalidModule;
}
pub fn badAt(r: *const Reader, at: usize, comptime fmt: w.Name, args: anytype) E {
    r.diagnostic.offset = r.base + at;
    r.diagnostic.message = r.diagnostic.format(fmt, args);
    return error.InvalidModule;
}
pub fn namedIndex(r: *Reader, n: usize, what: w.Name) E!u32 {
    const pos = r.pos;
    const i = try r.uint();
    if (i >= n) return r.badAt(pos, "{s} index {d} out of bounds ({d} {s})", .{ what, i, n, if (n == 1) "entry" else "entries" });
    return i;
}
pub fn eof(r: *const Reader) bool {
    return r.pos == r.bytes.len;
}
pub fn done(r: *const Reader) E!void {
    if (!r.eof()) return r.bad("trailing bytes");
}
pub fn peek(r: *const Reader) E!u8 {
    if (r.eof()) return r.bad("unexpected end of section");
    return r.bytes[r.pos];
}
pub fn byte(r: *Reader) E!u8 {
    const b = try r.peek();
    r.pos += 1;
    return b;
}
pub fn take(r: *Reader, n: usize) E![]const u8 {
    if (n > r.bytes.len - r.pos) return r.bad("section length out of bounds");
    const p = r.pos;
    r.pos += n;
    return r.bytes[p..r.pos];
}
pub fn chunk(r: *Reader) E!Reader {
    const n = try r.uint();
    const start = r.base + r.pos;
    return .{ .bytes = try r.take(n), .version = r.version, .exceptions = r.exceptions, .base = start, .type_count = r.type_count, .diagnostic = r.diagnostic };
}
pub fn name(r: *Reader) E![]const u8 {
    const s = try r.take(try r.uint());
    if (!std.unicode.utf8ValidateSlice(s)) return r.bad("invalid UTF-8 name");
    return s;
}
pub fn int(r: *Reader, comptime T: type) E!T {
    const info = @typeInfo(T).int;
    const signed = info.signedness == .signed;
    const U = @Int(.unsigned, info.bits);
    var result: U = 0;
    var n: usize = 0;
    while (true) : (n += 7) {
        const b = try r.byte();
        if (n + 7 >= info.bits) {
            if (b & 0x80 != 0) return r.bad("LEB128 representation too long");
            const mask: u8 = 0x7f & (@as(u8, 0x7f) << @intCast(info.bits - n));
            if (signed) {
                const neg = b & 0x40 != 0;
                if (b & (mask | (mask >> 1)) != (if (neg) mask | (mask >> 1) else 0)) return r.bad("signed LEB128 out of range");
            } else if (b & mask != 0) return r.bad("unsigned LEB128 out of range");
        }
        result |= @as(U, b & 0x7f) << @intCast(n);
        if (b < 0x80) {
            if (signed and b & 0x40 != 0 and n + 7 < info.bits) result |= @as(U, std.math.maxInt(U)) << @as(std.math.Log2Int(U), @intCast(n + 7));
            return @bitCast(result);
        }
    }
}
pub fn uint(r: *Reader) E!u32 {
    return r.int(u32);
}
pub fn count(r: *Reader) E!u32 {
    return r.boundedCount(1_000_000);
}
pub fn boundedCount(r: *Reader, limit: u32) E!u32 {
    const n = try r.uint();
    if (n > r.bytes.len - r.pos or n > limit) return r.bad("invalid vector length");
    return n;
}
pub fn index(r: *Reader, n: usize) E!u32 {
    const x = try r.uint();
    if (x >= n) return r.bad("index out of bounds");
    return x;
}
pub fn mut(r: *Reader) E!bool {
    return switch (try r.byte()) {
        0 => false,
        1 => true,
        else => r.bad("invalid mutability"),
    };
}
pub fn external(r: *Reader) E!w.Kind {
    const kind = try r.byte();
    if (kind > 4 or (kind == 4 and r.version == .v2)) return r.bad("invalid external kind");
    return @fromBackingInt(kind);
}
pub fn heap(r: *Reader) E!Type {
    const first = try r.peek();
    if (r.version == .v2 and first != 0x6f and first != 0x70) return r.bad("unsupported reference type");
    if (first == 0x69 or first == 0x74) try r.exceptionMode(.modern);
    if (first >= 0x69 and first <= 0x74) return @fromBackingInt(@as(u32, try r.byte()));
    const i = try r.int(i33);
    if (i < 0 or i >= r.type_count) return r.bad("unknown heap type");
    return Type.index(@intCast(i));
}
pub fn value(r: *Reader) E!Type {
    const code = try r.byte();
    if (code == 0x69 or code == 0x74) try r.exceptionMode(.modern);
    if (r.version == .v2 and code < 0x7b and code != 0x6f and code != 0x70) return r.bad("unsupported type");
    return switch (code) {
        0x63 => try r.heap(),
        0x64 => (try r.heap()).required(),
        0x69...0x74, 0x7b...0x7f => |b| @fromBackingInt(@as(u32, b)),
        0x67, 0x66, 0x60, 0x61 => |b| {
            if (r.version != .v8) return r.bad("unknown value type");
            const label: w.Name = switch (b) {
                0x67 => "stringref",
                0x66 => "stringview_wtf8ref",
                0x60 => "stringview_wtf16ref",
                else => "stringview_iterref",
            };
            return r.badAt(r.pos - 1, "invalid value type '{s}', unsupported experimental string references", .{label});
        },
        else => r.bad("unknown value type"),
    };
}
pub fn reference(r: *Reader) E!Type {
    const t = try r.value();
    if (!t.ref()) return r.bad("expected reference type");
    return t;
}
pub fn limits(r: *Reader, is_memory: bool) E!w.Limits {
    const flags = try r.byte();
    if (flags > 7 or (flags & 2 != 0 and (!is_memory or flags & 1 == 0))) return r.bad("invalid limits");
    if (r.version == .v2 and flags > 1) return r.bad("invalid limits flags");
    const wide = flags & 4 != 0;
    const limit: u64 = if (is_memory) (if (wide) @as(u64, 1) << 48 else 65536) else if (wide) std.math.maxInt(u64) else std.math.maxInt(u32);
    const initial_position = r.pos;
    const min: u64 = if (r.version == .v2) try r.uint() else try r.int(u64);
    const maximum_position = r.pos;
    const max: ?u64 = if (flags & 1 == 0) null else if (r.version == .v2) try r.uint() else try r.int(u64);
    if (r.version == .v8 and !is_memory and min > 10_000_000)
        return r.badAt(initial_position, "initial table size ({d} elements) is larger than implementation limit (10000000 elements)", .{min});
    if (r.version == .v8 and is_memory) {
        const pages: u64 = if (wide) 262144 else 65536;
        if (min > pages) return r.badAt(initial_position, "initial memory size ({d} pages) is larger than implementation limit ({d} pages)", .{ min, pages });
        if ((max orelse 0) > pages) return r.badAt(maximum_position, "maximum memory size ({d} pages) is larger than implementation limit ({d} pages)", .{ max.?, pages });
    }
    if (min > limit or (max != null and (max.? < min or max.? > limit))) return r.bad("invalid limits range");
    return .{ .min = min, .max = max, .shared = flags & 2 != 0, .wide = wide };
}
pub fn memIndex(r: *Reader, len: usize) E!u32 {
    if (r.version != .v2) return r.memoryIndex(len);
    if (try r.byte() != 0 or len == 0) return r.bad("memory reserved byte");
    return 0;
}
pub fn memoryIndex(r: *Reader, len: usize) E!u32 {
    const at = r.pos;
    const i = r.uint() catch |err| {
        if (r.pos >= at + 5) return r.badAt(at, "length overflow while decoding memory index", .{});
        return err;
    };
    if (i >= len) return r.badAt(at, "memory index {d} out of bounds ({d} {s})", .{ i, len, if (len == 1) "memory" else "memories" });
    return i;
}
pub fn signatureIndex(r: *Reader, m: *const w.Module) E!u32 {
    const i = try r.index(m.types.len);
    if (m.types[i].kind != .function) return r.bad("expected function type");
    return i;
}
pub fn tag(r: *Reader, m: *const w.Module) E!u32 {
    if (try r.byte() != 0) return r.bad("invalid tag attribute");
    const i = try r.signatureIndex(m);
    if (m.types[i].results.len != 0) return r.bad("tag type with results");
    return i;
}
pub fn table(r: *Reader) E!w.Table {
    const ty = try r.reference();
    return .{ .ty = ty, .limits = try r.limits(false) };
}
pub fn literal(r: *Reader, op: u16) E!u64 {
    return switch (op) {
        0x41 => @as(u32, @bitCast(try r.int(i32))),
        0x42 => @bitCast(try r.int(i64)),
        0x43 => std.mem.readInt(u32, (try r.take(4))[0..4], .little),
        0x44 => std.mem.readInt(u64, (try r.take(8))[0..8], .little),
        else => unreachable,
    };
}
pub fn opcode(r: *Reader) E!u16 {
    const op = try r.byte();
    const prefix: u16 = switch (op) {
        0xfb => w.gc,
        0xfc => w.misc,
        0xfd => w.vector,
        0xfe => w.atomic,
        else => return op,
    };
    const n = try r.uint();
    if (n >= (if (prefix == w.vector) @as(u32, 512) else 256)) {
        const family = if (op == 0xfe) "atomic" else if (op == 0xfc) "numeric" else if (op == 0xfd) "SIMD" else "GC";
        return r.badAt(r.pos, "invalid {s} opcode: 0x{x}{x}", .{ family, op, n });
    }
    return prefix + @as(u16, @intCast(n));
}
