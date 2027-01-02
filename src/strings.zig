const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const V = @import("value.zig").Value;
const text = @import("text.zig");
const unicode = @import("unicode.zig");
const eq = text.eq;
const ops = @import("operations.zig");
const objects = @import("objects.zig");
const iterator = @import("iterator.zig");
const b = @import("builtins.zig");
const arg = b.arg;
const Finder = @import("metered_search.zig").Finder;
const max_size = 128 * 1024 * 1024;

pub fn install(vm: *VM) Error!void {
    const ctor = try vm.get(vm.realm.global, "String");
    try b.methods(vm, ctor, .string_static, &.{ .{ "fromCharCode", 1 }, .{ "fromCodePoint", 1 }, .{ "raw", 1 } });
    const p = vm.proto(.string);
    try b.methods(vm, p, .string, &.{
        .{ "valueOf", 0 },       .{ "toString", 0 },     .{ "at", 1 },         .{ "charAt", 1 },            .{ "charCodeAt", 1 },        .{ "codePointAt", 1 },
        .{ "concat", 1 },        .{ "endsWith", 1 },     .{ "includes", 1 },   .{ "indexOf", 1 },           .{ "isWellFormed", 0 },      .{ "lastIndexOf", 1 },
        .{ "localeCompare", 1 }, .{ "match", 1 },        .{ "matchAll", 1 },   .{ "normalize", 0 },         .{ "padEnd", 1 },            .{ "padStart", 1 },
        .{ "repeat", 1 },        .{ "replace", 2 },      .{ "replaceAll", 2 }, .{ "search", 1 },            .{ "slice", 2 },             .{ "split", 2 },
        .{ "startsWith", 1 },    .{ "substr", 2 },       .{ "substring", 2 },  .{ "toLocaleLowerCase", 0 }, .{ "toLocaleUpperCase", 0 }, .{ "toLowerCase", 0 },
        .{ "toUpperCase", 0 },   .{ "toWellFormed", 0 }, .{ "trim", 0 },       .{ "trimStart", 0 },         .{ "trimEnd", 0 },           .{ "anchor", 1 },
        .{ "big", 0 },           .{ "blink", 0 },        .{ "bold", 0 },       .{ "fixed", 0 },             .{ "fontcolor", 1 },         .{ "fontsize", 1 },
        .{ "italics", 0 },       .{ "link", 1 },         .{ "small", 0 },      .{ "strike", 0 },            .{ "sub", 0 },               .{ "sup", 0 },
    });
    try vm.builtin(p, "trimLeft", try vm.get(p, "trimStart"));
    try vm.builtin(p, "trimRight", try vm.get(p, "trimEnd"));
    try b.symbolMethod(vm, p, .iterator, try b.native(vm, .string, "[Symbol.iterator]", 0, V.undef));
}

pub fn static(vm: *VM, name: Name, args: []const V) Error!V {
    const a = vm.temp();
    var out: text.Bytes = .empty;
    if (eq(name, "raw")) {
        const template = try objects.box(vm, arg(args, 0));
        const raw = try objects.box(vm, try vm.get(template, "raw"));
        const count = try ops.length(vm, try vm.get(raw, "length"));
        for (0..count) |i| {
            try vm.tick();
            if (i > 0 and i < args.len) try out.appendSlice(a, try vm.string(args[i]));
            try out.appendSlice(a, try vm.string(try vm.getIndex(raw, i)));
        }
    } else for (args) |v| {
        const x = try vm.number(v);
        if (eq(name, "fromCharCode")) {
            try text.append(&out, a, @as(u16, @truncate(text.toUint32(x))));
        } else {
            if (!std.math.isFinite(x) or x < 0 or x > 0x10ffff or @trunc(x) != x) return vm.rangeError("Invalid code point");
            try text.append(&out, a, @intFromFloat(x));
        }
    }
    return vm.str(out.items);
}

fn clamp(n: f64, size: usize) usize {
    return @intFromFloat(@min(@as(f64, @floatFromInt(size)), @max(0, ops.integer(n))));
}

const String = @import("value.zig").String;
/// The caller has already converted the index. In the common case the
/// integer cast also performs the required truncation toward zero.
pub fn characterCode(vm: *VM, str: *const String, position: f64, comptime point: bool) V {
    const missing = if (point) V.undef else V.nan;
    if (position <= -1 or position >= @as(f64, @floatFromInt(str.length)) or str.length == 0) return missing;
    // NaN and negative fractions above -1 both address unit zero.
    const at: usize = if (position > 0) @intFromFloat(position) else 0;
    if (str.length == str.data.len) return V.int(str.data[at]);
    if (vm.characters.read(str, at, point)) |unit| return V.int(unit);
    var i = str.offset(at);
    if (i == str.data.len) return missing;
    return V.int(if (point) text.codePoint(str.data, &i) else text.read(str.data, &i));
}

pub fn char(vm: *VM, name: Name, s: Name, position: V, meta: ?*const String) Error!V {
    const index = try vm.number(position);
    if (meta) |str| {
        if (eq(name, "charCodeAt")) return characterCode(vm, str, index, false);
        if (eq(name, "codePointAt")) return characterCode(vm, str, index, true);
    }
    var n = ops.integer(index);
    if (eq(name, "at") and n < 0) n += @floatFromInt(if (meta) |m| m.length else text.len(s));
    if (n < 0 or n >= @as(f64, @floatFromInt(s.len))) {
        if (eq(name, "charAt")) return vm.str("");
        return if (eq(name, "charCodeAt")) V.nan else V.undef;
    }
    const at: usize = @intFromFloat(n);
    if (meta) |str| {
        if (at < str.length and str.length != s.len) {
            if (vm.characters.read(str, at, false)) |unit| {
                var buf: [4]u8 = undefined;
                const size = std.unicode.wtf8Encode(unit, &buf) catch unreachable;
                return vm.str(buf[0..size]);
            }
        }
    }
    var i = if (meta) |m| m.offset(at) else text.offset(s, at);
    if (i == s.len) {
        if (eq(name, "charAt")) return vm.str("");
        return if (eq(name, "charCodeAt")) V.nan else V.undef;
    }
    const start = i;
    const cp = if (eq(name, "codePointAt")) text.codePoint(s, &i) else text.read(s, &i);
    return if (eq(name, "charAt") or eq(name, "at")) vm.str(s[start..i]) else V.int(cp);
}

pub fn isRegExp(vm: *VM, value: V) Error!bool {
    if (!value.isObject()) return false;
    const custom = try vm.get(value, vm.sym(.match).bytes());
    if (!custom.is(V.undef)) return ops.truthy(custom);
    return Object.from(value).data == .regexp;
}

fn search(vm: *VM, name: Name, s: Name, value: V, position: V, meta: ?*const String) Error!V {
    const first = eq(name, "indexOf");
    const last = eq(name, "lastIndexOf");
    if (!first and !last and try isRegExp(vm, value)) return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "First argument to String.prototype.", name, " must not be a regular expression" }));
    const needle = try vm.string(value);
    const pos = try vm.number(position);
    if (vm.metered() and !eq(name, "startsWith") and !eq(name, "endsWith")) {
        const len = if (meta) |m| m.length else text.len(s);
        const index = if (last and std.math.isNan(pos)) len else clamp(pos, len);
        const offset = if (index == 0) 0 else if (meta) |m| m.offset(index) else text.offset(s, index);
        var finder = Finder{ .needle = needle };
        const found = if (needle.len == 0) offset else if (last)
            try Finder.last(vm, s[0..@min(s.len, offset + needle.len)], needle)
        else
            try finder.next(vm, s, offset);
        if (!first and !last) return V.boolean(found != null);
        return if (found) |i| V.int(if (meta) |m| m.unitsBefore(i) else text.len(s[0..i])) else V.int(-1);
    }
    return find(name, s, needle, pos, position.is(V.undef), meta);
}

fn find(name: Name, s: Name, needle: Name, pos: f64, absent: bool, meta: ?*const String) V {
    const last = eq(name, "lastIndexOf");
    const ends = eq(name, "endsWith");
    const len = if (meta) |m| m.length else text.len(s);
    const index = if ((last and std.math.isNan(pos)) or (ends and absent)) len else clamp(pos, len);
    return findAt(name, s, needle, index, meta);
}

/// index is already clamped to the length in UTF-16 code units. Keep
/// conversion separate so a native search can pass a checked integer.
pub inline fn findAt(name: Name, s: Name, needle: Name, index: usize, meta: ?*const String) V {
    const first = eq(name, "indexOf");
    const last = eq(name, "lastIndexOf");
    const ends = eq(name, "endsWith");
    const offset = if (index == 0) 0 else if (meta) |m| m.offset(index) else text.offset(s, index);
    if (ends) return V.boolean(text.endsWith(s[0..offset], needle));
    if (eq(name, "startsWith")) return V.boolean(text.startsWith(s[offset..], needle));
    const found = if (needle.len == 0) offset else if (last)
        text.findBytesLast(s[0..@min(s.len, offset + needle.len)], needle)
    else
        text.findBytesPos(s, offset, needle);
    if (!first and !last) return V.boolean(found != null);
    return if (found) |i| V.int(if (meta) |m| m.unitsBefore(i) else text.len(s[0..i])) else V.int(-1);
}

fn slice(vm: *VM, name: Name, s: Name, start: V, end: V, meta: ?*const String) Error!V {
    const len = if (meta) |m| m.length else text.len(s);
    const x = try vm.number(start);
    const y = if (end.is(V.undef)) @as(f64, @floatFromInt(len)) else try vm.number(end);
    const from, const to = bounds(name, x, y, len);
    if (meta) |m| return vm.heap.substring(m, from, to);
    return vm.str(text.slice(s, from, to));
}

pub inline fn bounds(name: Name, x: f64, y: f64, len: usize) struct { usize, usize } {
    if (eq(name, "substring")) {
        const i = clamp(x, len);
        const j = clamp(y, len);
        return .{ @min(i, j), @max(i, j) };
    }
    const i = ops.relative(x, len);
    const j = if (eq(name, "substr")) i + clamp(y, len - i) else ops.relative(y, len);
    return .{ i, j };
}

fn repeat(vm: *VM, s: Name, count: V) Error!V {
    const n = ops.integer(try vm.number(count));
    if (n < 0 or std.math.isInf(n)) {
        if (!vm.options.dialect.d8) return vm.rangeError("Invalid count value");
        return vm.rangeError(try std.mem.concat(vm.temp(), u8, &.{ "Invalid count value: ", try @import("diagnostics.zig").valueText(vm, count) }));
    }
    if (s.len == 0 or n == 0) return vm.str("");
    if (n > @as(f64, @floatFromInt(max_size / s.len))) return vm.rangeError("Invalid string length");
    const size = @as(usize, @intFromFloat(n)) * s.len;
    // Reject oversized results before building a temporary copy. Short
    // strings can be returned from the heap's existing cache.
    if (size > 24) try vm.heap.checkGrowth(size);
    const out = try vm.temp().alloc(u8, size);
    var pos: usize = 0;
    while (pos < out.len) : (pos += s.len) @memcpy(out[pos..][0..s.len], s);
    return vm.str(out);
}

fn pad(vm: *VM, s: Name, n: V, filler: V, left: bool) Error!V {
    const len = text.len(s);
    const size = try ops.length(vm, n);
    if (size <= len) return vm.str(s);
    const fill = if (filler.is(V.undef)) " " else try vm.string(filler);
    if (fill.len == 0) return vm.str(s);
    if (size > max_size) return vm.rangeError("Invalid string length");
    const width = text.len(fill);
    const count = size - len;
    if (count / width > max_size / fill.len) return vm.rangeError("Invalid string length");
    const partial = text.slice(fill, 0, count % width);
    const bytes = s.len + count / width * fill.len + partial.len;
    if (bytes > 24) try vm.heap.checkGrowth(bytes);
    var output: text.Bytes = .empty;
    const a = vm.temp();
    if (!left) try output.appendSlice(a, s);
    for (0..count / width) |_| try output.appendSlice(a, fill);
    try output.appendSlice(a, partial);
    if (left) try output.appendSlice(a, s);
    return vm.str(output.items);
}

fn split(vm: *VM, subject: V, value: V, limit_arg: V) Error!V {
    const s = subject.bytes();
    const result = try vm.array(&.{});
    const array = Object.from(result);
    const limit = if (limit_arg.is(V.undef)) std.math.maxInt(u32) else text.toUint32(try vm.number(limit_arg));
    const sep = try vm.string(value);
    if (limit == 0) return result;
    if (value.is(V.undef)) {
        try array.append(&vm.heap, subject);
    } else if (sep.len == 0) {
        var i: usize = 0;
        while (i < s.len and array.indexedLength() < limit) {
            const start = i;
            _ = text.read(s, &i);
            try vm.work(16);
            try array.append(&vm.heap, try vm.str(s[start..i]));
        }
    } else {
        var finder = Finder{ .needle = sep };
        var start: usize = 0;
        while (array.indexedLength() < limit) {
            const end = try finder.next(vm, s, start);
            try array.append(&vm.heap, try vm.heap.stringSpan(subject, s[start .. end orelse s.len]));
            start = (end orelse break) + sep.len;
        }
    }
    return result;
}

/// GetSubstitution for both literal and regular expression replacements.
/// Indices here are byte offsets in the internal code-unit encoding.
pub fn substitute(vm: *VM, out: *text.Bytes, s: Name, start: usize, end: usize, matched: Name, replacement: Name, captures: []const V, groups: V) Error!void {
    const a = vm.temp();
    var i: usize = 0;
    while (i < replacement.len) : (i += 1) {
        if (out.items.len > 128 * 1024 * 1024) return vm.rangeError("Invalid string length");
        if (replacement[i] != '$' or i + 1 == replacement.len) {
            try out.append(a, replacement[i]);
            continue;
        }
        const c = replacement[i + 1];
        switch (c) {
            '$' => try out.append(a, '$'),
            '&' => try out.appendSlice(a, matched),
            '`' => try out.appendSlice(a, s[0..start]),
            '\'' => try out.appendSlice(a, s[end..]),
            '0'...'9' => {
                var index: usize = c - '0';
                if (i + 2 < replacement.len and std.ascii.isDigit(replacement[i + 2])) {
                    const two = index * 10 + (replacement[i + 2] - '0');
                    if (two > 0 and two <= captures.len) {
                        index = two;
                        i += 1;
                    }
                }
                if (index == 0 or index > captures.len) {
                    try out.append(a, '$');
                    continue;
                }
                const v = captures[index - 1];
                if (!v.is(V.undef)) try out.appendSlice(a, try vm.string(v));
            },
            '<' => {
                const close = std.mem.findScalarPos(u8, replacement, i + 2, '>');
                if (groups.is(V.undef) or close == null) {
                    try out.append(a, '$');
                    continue;
                }
                const v = try vm.get(groups, replacement[i + 2 .. close.?]);
                if (!v.is(V.undef)) try out.appendSlice(a, try vm.string(v));
                i = close.? - 1;
            },
            else => {
                try out.append(a, '$');
                continue;
            },
        }
        i += 1;
    }
}

// A one-byte needle cannot match inside a multibyte code unit. Size
// the result once and copy the gaps directly into the new string.
const CharSwap = struct {
    data: Name,
    needle: u8,
    repl: Name,

    pub fn fill(swap: CharSwap, out: []u8) void {
        var used: usize = 0;
        var from: usize = 0;
        while (text.findBytePos(swap.data, from, swap.needle)) |at| {
            const size = at - from;
            @memcpy(out[used..][0..size], swap.data[from..at]);
            used += size;
            @memcpy(out[used..][0..swap.repl.len], swap.repl);
            used += swap.repl.len;
            from = at + 1;
        }
        @memcpy(out[used..], swap.data[from..]);
    }
};

fn replace(vm: *VM, subject: V, value: V, replacement: V, all: bool, parent: ?V) Error!V {
    const s = subject.bytes();
    // A user's toString can produce the only reference to the search
    // text. Keep the actual string passed to the callback across matches.
    const search_value = if (parent != null) try ops.stringValue(vm, value) else V.undef;
    const needle = if (parent != null) search_value.bytes() else try vm.string(value);
    const callback = ops.callable(replacement);
    const repl = if (callback) "" else try vm.string(replacement);
    var out: text.Bytes = .empty;
    var cursor: usize = 0;
    var search_pos: usize = 0;
    var finder = Finder{ .needle = needle };
    if (all and !callback and needle.len == 1 and needle[0] < 128 and !vm.metered() and
        vm.options.parent_interrupt == null and std.mem.findScalar(u8, repl, '$') == null)
    {
        const count = text.countByte(s, needle[0]);
        if (count == 0) return subject;
        const size = (s.len - count) +| count *| repl.len;
        if (size <= max_size) {
            const units = subject.ptr(String).length - count + count * text.len(repl);
            return vm.heap.fillString(size, units, CharSwap{ .data = s, .needle = needle[0], .repl = repl });
        }
    }
    while (search_pos <= s.len) {
        const start = if (needle.len == 0) search_pos else try finder.next(vm, s, search_pos) orelse break;
        const end = start + needle.len;
        if (!callback and !all and repl.len == 0) {
            if (start == 0) return vm.heap.stringSpan(subject, s[end..]);
            if (end == s.len) return vm.heap.stringSpan(subject, s[0..start]);
        }
        try out.appendSlice(vm.temp(), s[cursor..start]);
        if (callback) {
            // The position is counted from the start for each match.
            if (vm.metered()) try vm.work(start / 8);
            const match = if (parent != null) search_value else try vm.str(needle);
            const inputs = [_]V{ match, V.int(text.len(s[0..start])), subject };
            const result = if (parent) |callee|
                try vm.callRooted(callee, replacement, V.undef, &inputs, subject)
            else
                try vm.call(replacement, V.undef, &inputs);
            try out.appendSlice(vm.temp(), try vm.string(result));
        } else try substitute(vm, &out, s, start, end, needle, repl, &.{}, V.undef);
        cursor = end;
        if (!all or (needle.len == 0 and end == s.len)) break;
        search_pos = end;
        if (needle.len == 0) _ = text.read(s, &search_pos);
        if (out.items.len > max_size) return vm.rangeError("Invalid string length");
    }
    if (cursor == 0 and out.items.len == 0) return subject;
    try out.appendSlice(vm.temp(), s[cursor..]);
    return vm.str(out.items);
}

fn symbolOp(vm: *VM, callee: V, name: Name, this: V, args: []const V) Error!V {
    const first = arg(args, 0);
    const second = arg(args, 1);
    const all = eq(name, "matchAll") or eq(name, "replaceAll");
    const sym: rt.Symbol = if (eq(name, "split")) .split else if (eq(name, "match")) .match else if (eq(name, "matchAll")) .matchAll else if (eq(name, "search")) .search else .replace;
    if (first.isObject()) {
        if (all and try isRegExp(vm, first)) {
            const flags = try vm.get(first, "flags");
            if (flags.nullish() or std.mem.findScalar(u8, try vm.string(flags), 'g') == null) return vm.typeError("Expected a global regular expression");
        }
        const method = try vm.get(first, vm.sym(sym).bytes());
        if (!method.nullish()) return vm.call(method, first, if (sym == .split or sym == .replace) &.{ this, second } else &.{this});
    }
    const subject = if (this.isString()) this else try vm.str(try vm.string(this));
    if (sym == .split) return split(vm, subject, first, second);
    if (sym == .replace) {
        const parent = if (vm.canRootCall(callee, this, args, second)) callee else null;
        return replace(vm, subject, first, second, all, parent);
    }
    const re = try b.regexp(vm, if (first.is(V.undef)) "" else try vm.string(first), if (all) "g" else "");
    return vm.call(try vm.get(re, vm.sym(sym).bytes()), re, &.{subject});
}

fn html(vm: *VM, name: Name, s: Name, v: V) Error!V {
    const tags = [_]struct { Name, Name, Name }{
        .{ "anchor", "a", "name" },        .{ "big", "big", "" },           .{ "blink", "blink", "" }, .{ "bold", "b", "" },     .{ "fixed", "tt", "" },
        .{ "fontcolor", "font", "color" }, .{ "fontsize", "font", "size" }, .{ "italics", "i", "" },   .{ "link", "a", "href" }, .{ "small", "small", "" },
        .{ "strike", "strike", "" },       .{ "sub", "sub", "" },           .{ "sup", "sup", "" },
    };
    for (tags) |entry| if (eq(entry[0], name)) {
        const tag = entry[1];
        const attr = if (entry[2].len == 0) "" else try std.mem.concat(vm.temp(), u8, &.{
            " ", entry[2], "=\"", try std.mem.replaceOwned(u8, vm.temp(), try vm.string(v), "\"", "&quot;"), "\"",
        });
        return vm.str(try std.mem.concat(vm.temp(), u8, &.{ "<", tag, attr, ">", s, "</", tag, ">" }));
    };
    return vm.typeError("Unknown String method");
}

const AsciiCase = struct {
    src: Name,
    upper: bool,
    pub fn fill(c: AsciiCase, out: []u8) void {
        if (c.upper) text.asciiToUpper(out, c.src) else text.asciiToLower(out, c.src);
    }
};

pub fn invoke(vm: *VM, callee: V, name: Name, this: V, args: []const V) Error!V {
    if (this.nullish()) {
        if (!vm.options.dialect.d8) return vm.typeError("String method called on null or undefined");
        if (eq(name, "toString") or eq(name, "valueOf")) return @import("diagnostics.zig").primitive(vm, "String", name);
        const method = if (eq(name, "trimStart")) "trimLeft" else if (eq(name, "trimEnd")) "trimRight" else name;
        return @import("diagnostics.zig").typeError(vm, &.{ "String.prototype.", method, " called on null or undefined" });
    }
    if (eq(name, "valueOf") or eq(name, "toString")) return objects.stringValue(this) orelse if (vm.options.dialect.d8) @import("diagnostics.zig").primitive(vm, "String", name) else vm.typeError("Expected a String receiver");
    const first = arg(args, 0);
    const second = arg(args, 1);
    if (eq(name, "split") or eq(name, "match") or eq(name, "matchAll") or eq(name, "search") or eq(name, "replace") or eq(name, "replaceAll"))
        return symbolOp(vm, callee, name, this, args);
    const s = try vm.string(this);
    if (eq(name, "[Symbol.iterator]")) return iterator.create(vm, if (this.isString()) this else try vm.str(s), .string);
    if (eq(name, "at") or eq(name, "charAt") or eq(name, "charCodeAt") or eq(name, "codePointAt")) return char(vm, name, s, first, if (this.isString()) this.ptr(String) else null);
    if (eq(name, "slice") or eq(name, "substr") or eq(name, "substring")) return slice(vm, name, s, first, second, if (this.isString()) this.ptr(String) else null);
    if (eq(name, "indexOf") or eq(name, "lastIndexOf") or eq(name, "includes") or eq(name, "startsWith") or eq(name, "endsWith"))
        return search(vm, name, s, first, second, if (this.isString()) this.ptr(String) else null);
    if (vm.metered()) for ([_]Name{ "trim", "trimStart", "trimEnd", "isWellFormed", "toWellFormed", "normalize" }) |scan| {
        if (eq(name, scan)) try vm.work(if (eq(name, "normalize")) 64 * s.len else 4 * s.len);
    };
    if (eq(name, "trim") or eq(name, "trimStart") or eq(name, "trimEnd")) return vm.heap.stringSpan(this, text.trim(s, !eq(name, "trimEnd"), !eq(name, "trimStart")));
    if (eq(name, "toLocaleLowerCase") or eq(name, "toLocaleUpperCase")) {
        const locales = try @import("intl_options.zig").canonicalList(vm, first);
        const lang = std.mem.sliceTo(if (locales.len == 0) vm.options.locale else locales[0], '-');
        return vm.str(try unicode.changeCaseLocale(vm.temp(), s, eq(name, "toLocaleUpperCase"), lang));
    }
    if (eq(name, "toUpperCase") or eq(name, "toLowerCase")) {
        const upper = eq(name, "toUpperCase");
        if (this.isString() and this.ptr(String).length == s.len) {
            return vm.heap.fillString(s.len, s.len, AsciiCase{ .src = s, .upper = upper });
        }
        return vm.str(try unicode.changeCase(vm.temp(), s, upper));
    }
    if (eq(name, "repeat")) return repeat(vm, s, first);
    if (eq(name, "padStart") or eq(name, "padEnd")) return pad(vm, s, first, second, eq(name, "padStart"));
    if (eq(name, "localeCompare")) {
        const other = try vm.string(first);
        var collator = try @import("intl.zig").prototypeFormatter(vm, .Collator, second, arg(args, 2), "String.prototype.localeCompare");
        return @import("intl_collator.zig").compare(vm, &collator, s, other);
    }

    if (eq(name, "normalize")) {
        const form = if (first.is(V.undef)) "NFC" else try vm.string(first);
        if (!eq(form, "NFC") and !eq(form, "NFD") and !eq(form, "NFKC") and !eq(form, "NFKD")) return vm.rangeError("Invalid normalization form");
        const input = if (vm.options.normalize_wellformed) try text.fromUtf8(vm.temp(), try text.utf8(vm.temp(), s)) else s;
        return vm.str(try unicode.normalize(vm.temp(), input, form[form.len - 1] == 'C', form.len == 4));
    }
    if (eq(name, "concat")) {
        if (args.len == 1) {
            const suffix = try vm.string(first);
            if (s.len + suffix.len > 128 * 1024 * 1024) return vm.rangeError("Invalid string length");
            return vm.heap.concatenate(this, s, suffix);
        }
        var out: text.Bytes = .empty;
        try out.appendSlice(vm.temp(), s);
        for (args) |v| try out.appendSlice(vm.temp(), try vm.string(v));
        return vm.str(out.items);
    }
    if (eq(name, "toWellFormed")) return vm.str(try text.fromUtf8(vm.temp(), try text.utf8(vm.temp(), s)));
    if (eq(name, "isWellFormed")) {
        if (text.findByte(s, 0xed) == null) return V.yes;
        var i: usize = 0;
        while (i < s.len) {
            const cp = text.codePoint(s, &i);
            if (cp >= 0xd800 and cp <= 0xdfff) return V.no;
        }
        return V.yes;
    }
    return html(vm, name, s, first);
}
