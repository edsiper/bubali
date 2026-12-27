//! Uint8Array hex and base64 methods. Write into an existing destination
//! one complete chunk at a time, so an error leaves the valid prefix intact.
const std = @import("std");
const mem = @import("heap.zig");
const VM = @import("vm.zig").Engine;
const Error = @import("vm.zig").Error;
const V = @import("value.zig").Value;
const Name = mem.Name;
const text = @import("text.zig");
const eq = text.eq;
const arg = @import("builtins.zig").arg;
const typed = @import("typed_arrays.zig");
const truthy = @import("operations.zig").truthy;
const Options = struct {
    url: bool = false,
    omit: bool = false,
    mode: enum { loose, strict, stop } = .loose,
};

fn options(vm: *VM, obj: V, encode: bool) Error!Options {
    if (obj.is(V.undef)) return .{};
    if (!obj.isObject()) return vm.typeError("Expected base64 options object");
    var result = Options{};
    const alphabet = try vm.get(obj, "alphabet");
    if (!alphabet.is(V.undef)) {
        if (!alphabet.isString() or (!eq(alphabet.bytes(), "base64url") and !eq(alphabet.bytes(), "base64")))
            return vm.typeError("Invalid base64 alphabet");
        result.url = eq(alphabet.bytes(), "base64url");
    }
    if (encode) {
        result.omit = truthy(try vm.get(obj, "omitPadding"));
    } else {
        const last = try vm.get(obj, "lastChunkHandling");
        if (!last.is(V.undef)) {
            if (!last.isString()) return vm.typeError("Invalid lastChunkHandling");
            const mode = last.bytes();
            result.mode = if (eq(mode, "loose")) .loose else if (eq(mode, "strict")) .strict else if (eq(mode, "stop-before-partial")) .stop else return vm.typeError("Invalid lastChunkHandling");
        }
    }
    return result;
}

fn asBytes(view: mem.View) []u8 {
    return view.backing().bytes[view.offset..][0..view.length()];
}

fn encodeBytes(vm: *VM, bytes: Name, hex: bool, opts: Options) Error!V {
    if (hex) {
        const chars = "0123456789abcdef";
        const result = try vm.temp().alloc(u8, bytes.len * 2);
        for (bytes, 0..) |byte, i| {
            result[2 * i] = chars[byte >> 4];
            result[2 * i + 1] = chars[byte & 15];
        }
        return vm.str(result);
    }
    const encoder = std.base64.Base64Encoder.init(if (opts.url) std.base64.url_safe_alphabet_chars else std.base64.standard_alphabet_chars, if (opts.omit) null else '=');
    const result = try vm.temp().alloc(u8, encoder.calcSize(bytes.len));
    return vm.str(encoder.encode(result, bytes));
}

const Progress = struct { read: usize = 0, written: usize = 0 };

fn fromHex(vm: *VM, str: Name, dest: []u8) Error!Progress {
    if (text.len(str) % 2 != 0) return vm.fail(.syntax_error, "Odd hex string length");
    const count = @min(str.len / 2, dest.len);
    for (dest[0..count], 0..) |*out, i| {
        const hi = text.digit(str[2 * i]);
        const lo = text.digit(str[2 * i + 1]);
        if (hi >= 16 or lo >= 16) return vm.fail(.syntax_error, "Invalid hex digit");
        @atomicStore(u8, out, (hi << 4) | lo, .monotonic);
    }
    return .{ .read = count * 2, .written = count };
}

fn skip(s: Name, start: usize) usize {
    var i = start;
    while (i < s.len) : (i += 1) switch (s[i]) {
        ' ', 9, 10, 12, 13 => {},
        else => break,
    };
    return i;
}

fn invalid(vm: *VM) Error {
    return vm.fail(.syntax_error, "Invalid base64 string");
}

fn fromBase64(vm: *VM, str: Name, dest: []u8, opts: Options) Error!Progress {
    const alphabet = if (opts.url) std.base64.url_safe_alphabet_chars else std.base64.standard_alphabet_chars;
    var table: [256]u8 = @splat(255);
    for (alphabet, 0..) |c, i| table[c] = @intCast(i);
    var p = Progress{};
    var i: usize = 0;
    // The d8 host inspects one more group after an exact fit. It consumes
    // final whitespace and reports malformed trailing input. ECMAScript's
    // normal behavior stops as soon as no more bytes can be written.
    const d8 = vm.options.dialect.d8;
    if (dest.len == 0) return p;
    while (d8 or p.written < dest.len) {
        var n: usize = 0;
        var chunk: u32 = 0;
        while (n < 4) : (n += 1) {
            i = skip(str, i);
            if (i == str.len) {
                if (n == 0) return .{ .read = i, .written = p.written };
                if (opts.mode == .stop) return p;
                if (n == 1 or opts.mode == .strict) return invalid(vm);
                break;
            }
            const c = str[i];
            i += 1;
            if (c == '=') {
                if (n < 2) return invalid(vm);
                if (n == 2) {
                    i = skip(str, i);
                    if (i == str.len and opts.mode == .stop) return p;
                    if (i == str.len or str[i] != '=') return invalid(vm);
                    i += 1;
                }
                i = skip(str, i);
                if (i < str.len) return invalid(vm);
                if (opts.mode == .strict and chunk & @as(u32, if (n == 2) 15 else 3) != 0) return invalid(vm);
                break;
            }
            if (!d8 and n > dest.len - p.written) return p;
            const digit = table[c];
            if (digit >= 64) return invalid(vm);
            chunk = (chunk << 6) | digit;
        }
        if (n - 1 > dest.len - p.written) return p;
        chunk <<= @intCast((4 - n) * 6);
        for (0..n - 1) |j| @atomicStore(u8, &dest[p.written + j], @truncate(chunk >> @intCast(16 - 8 * j)), .monotonic);
        p.written += n - 1;
        p.read = i;
    }
    return p;
}

pub fn invoke(vm: *VM, name: Name, this: V, args: []const V) Error!V {
    const hex = std.mem.endsWith(u8, name, "Hex");
    const encode = name[0] == 't';
    const create = name[0] == 'f';
    if (!create) {
        if (!typed.isTyped(this) or mem.Object.from(this).data.view.kind != .uint8) return vm.typeError("Expected Uint8Array");
        if (!encode and mem.Object.from(this).data.view.backing().immutable) return vm.typeError("Immutable ArrayBuffer");
    }
    const input = arg(args, 0);
    if (!encode and !input.isString()) return vm.typeError("Expected a string");
    const opts = if (hex) Options{} else try options(vm, arg(args, if (encode) 0 else 1), encode);
    const view = if (create) null else try typed.validate(vm, this);
    const shared = !create and view.?.backing().shared;
    if (encode) {
        const bytes = asBytes(view.?);
        if (!shared) return encodeBytes(vm, bytes, hex, opts);
        const snapshot = try vm.temp().alloc(u8, bytes.len);
        for (bytes, snapshot) |*src, *dst| dst.* = @atomicLoad(u8, src, .monotonic);
        return encodeBytes(vm, snapshot, hex, opts);
    }
    const str = input.bytes();
    const dest = if (create) try vm.temp().alloc(u8, str.len) else asBytes(view.?);
    const p = if (hex) try fromHex(vm, str, dest) else try fromBase64(vm, str, dest, opts);
    if (create) {
        const result = try typed.allocate(vm, .uint8, p.written, vm.realm.typed_protos[@backingInt(mem.Element.uint8)]);
        @memcpy(asBytes(mem.Object.from(result).data.view.*), dest[0..p.written]);
        return result;
    }
    const result = try vm.object(.object, .ordinary);
    try vm.put(result, "read", V.int(p.read));
    try vm.put(result, "written", V.int(p.written));
    return result;
}
