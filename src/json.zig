//! The JSON grammar is deliberately independent from the JavaScript parser.
//! In particular, "__proto__" is an ordinary data property here.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const Object = mem.Object;
const shapes = @import("shapes.zig");
const V = @import("value.zig").Value;
const text = @import("text.zig");
const eq = text.eq;
const ops = @import("operations.zig");
const objects = @import("objects.zig");
const arrays = @import("arrays.zig");
const b = @import("builtins.zig");
const arg = b.arg;

pub fn install(vm: *VM) Error!void {
    const obj = try vm.object(.object, .ordinary);
    try vm.builtin(vm.realm.global, "JSON", obj);
    try b.tagObject(vm, obj, "JSON");
    try b.methods(vm, obj, .json, &.{ .{ "parse", 2 }, .{ "stringify", 3 }, .{ "rawJSON", 1 }, .{ "isRawJSON", 1 } });
}

/// Parse records exist only for a callable reviver. Keep the original
/// primitive spelling, and restrict it to the original parent and value.
/// Repeated JSON input often consists of the same immutable text and
/// mutable results. Keep one private tree per realm, built only on the
/// second parse. Never allow JavaScript to reach a cached container.
/// Only the two traced values below survive the call. No source slices
/// into the temporary arena or caller-owned objects can enter the cache.
pub const Cache = struct {
    source: V = V.undef,
    tree: V = V.undef,
    base_revision: u32 = 0,
    array_revision: u32 = 0,

    fn matches(cache: *const Cache, input: V) bool {
        return cache.source.is(input) or (cache.source.isString() and eq(cache.source.bytes(), input.bytes()));
    }

    // Bound retained heap space, recursion and work on one-off documents.
    // Dictionaries and array-index properties use the general parser.
    fn eligible(value: V, budget: *usize, depth: usize) bool {
        if (!value.isObject()) return true;
        if (depth == 32) return false;
        const obj = Object.from(value);
        if (obj.array_flags.sparse_indices or obj.props.layout == null) return false;
        const fields = if (obj.data == .array) obj.items.items else obj.props.storage.slots[0..obj.props.layout.?.names.len];
        if (fields.len > budget.*) return false;
        budget.* -= fields.len;
        for (fields) |item| if (!eligible(item, budget, depth + 1)) return false;
        return true;
    }

    fn clone(vm: *VM, value: V) Error!V {
        const obj = Object.from(value);
        const result = if (obj.data == .array) blk: {
            const copy = try vm.heap.plain(vm.proto(.array), .array);
            try Object.from(copy).initElements(&vm.heap, obj.items.items, obj.items.items.len, null);
            break :blk copy;
        } else blk: {
            const copy = try vm.heap.plain(vm.proto(.object), .ordinary);
            const layout = obj.props.layout.?;
            var site = @import("bytecode.zig").Literal{ .names = layout.names, .layout = layout, .sparse_indices = false };
            try Object.from(copy).initLiteral(vm.a, &site, obj.props.storage.slots[0..layout.names.len]);
            break :blk copy;
        };
        const copy = Object.from(result);
        const fields = if (copy.data == .array) copy.items.items else copy.props.storage.slots[0..copy.props.layout.?.names.len];
        for (fields) |*item| if (item.isObject()) {
            item.* = try clone(vm, item.*);
        };
        return result;
    }

    pub fn read(cache: *Cache, vm: *VM, input: V) Error!?V {
        if (!cache.tree.isObject() or !cache.matches(input)) return null;
        vm.stats.json_template_hits +%= 1;
        return try clone(vm, cache.tree);
    }

    fn save(cache: *Cache, vm: *VM, input: V, result: V) Error!V {
        if (!result.isObject()) return result;
        if (!cache.matches(input)) {
            cache.source = input;
            cache.tree = V.undef;
            return result;
        }
        if (!cache.tree.is(V.undef)) return result;
        var budget: usize = 1024;
        if (!eligible(result, &budget, 0)) {
            cache.tree = V.nil;
            return result;
        }
        // The newly parsed tree has never escaped. Copy it for the first
        // caller too so later mutations cannot invalidate a future parse.
        cache.tree = result;
        return clone(vm, result);
    }
};

const Record = struct {
    value: V = V.undef,
    source: Name = "",
    children: std.StringHashMapUnmanaged(*Record) = .empty,
    fn child(parent: ?*Record, vm: *VM, key: Name) Error!?*Record {
        const current = parent orelse return null;
        const r = try vm.temp().create(Record);
        r.* = .{};
        try current.children.put(vm.temp(), key, r);
        return r;
    }
};

/// The input is already CESU-8. Stringification must also inspect
/// surrogates, whose first byte is ED. Never read beyond the slice,
/// even on the last iteration at the end of a mapped input.
fn normalRun(s: Name, comptime writing: bool) usize {
    const Vector = @Vector(16, u8);
    var i: usize = 0;
    while (s.len - i >= 16) : (i += 16) {
        const bytes: Vector = s[i..][0..16].*;
        const controls: u16 = @bitCast(bytes < @as(Vector, @splat(32)));
        const quote_mask: u16 = @bitCast(bytes == @as(Vector, @splat('"')));
        const slash_mask: u16 = @bitCast(bytes == @as(Vector, @splat('\\')));
        const surrogate: u16 = if (writing) @bitCast(bytes == @as(Vector, @splat(0xed))) else 0;
        const mask = controls | quote_mask | slash_mask | surrogate;
        if (mask != 0) return i + if (@import("builtin").cpu.arch.endian() == .little) @as(usize, @ctz(mask)) else @as(usize, @clz(mask));
    }
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c < 32 or c == '"' or c == '\\' or (writing and c == 0xed)) break;
    }
    return i;
}

const Parser = struct {
    vm: *VM,
    src: Name,
    i: usize = 0,
    depth: usize = 0,
    /// Input before this offset has been charged to the engine.
    paid: usize = 0,

    fn diagnostic(p: *Parser, at: usize, description: Name) Error {
        var line: usize = 1;
        var column: usize = 1;
        var pos: usize = 0;
        var cr = false;
        for (p.src[0..at]) |ch| {
            if (ch & 0xc0 == 0x80) continue;
            pos += 1;
            if (ch == '\r' or ch == '\n') {
                if (ch != '\n' or !cr) line += 1;
                column = 1;
            } else column += 1;
            cr = ch == '\r';
        }
        const message = std.fmt.allocPrint(p.vm.temp(), "{s} at position {d} (line {d} column {d})", .{ description, pos, line, column }) catch return error.OutOfMemory;
        return p.vm.fail(.syntax_error, message);
    }

    fn fail(p: *Parser) Error {
        if (p.i >= p.src.len) return p.vm.fail(.syntax_error, "Unexpected end of JSON input");
        const s = p.src;
        const a = p.vm.temp();
        for ([_]Name{ "undefined", "NaN", "Infinity", "[object Object]" }) |name| if (eq(s, name)) {
            const msg = std.mem.concat(a, u8, &.{ "\"", s, "\" is not valid JSON" }) catch return error.OutOfMemory;
            return p.vm.fail(.syntax_error, msg);
        };
        // Find a short UTF-16 window around the offending code unit.
        const units = text.len(s);
        const pos = text.len(s[0..p.i]);
        const from = if (units > 20) text.offset(s, pos -| 10) else 0;
        const to = if (units > 20) text.offset(s, pos + 10) else s.len;
        const token = s[p.i..][0..text.offset(s[p.i..], 1)];
        const message = std.mem.concat(a, u8, &.{ "Unexpected token '", token, "', ", if (units > 20 and pos >= 10) "..." else "", "\"", s[from..to], "\"", if (to == s.len) "" else "...", " is not valid JSON" }) catch return error.OutOfMemory;
        return p.vm.fail(.syntax_error, message);
    }

    fn peek(p: *Parser) u8 {
        return if (p.i == p.src.len) 0 else p.src[p.i];
    }

    fn take(p: *Parser, c: u8) bool {
        if (p.peek() != c) return false;
        p.i += 1;
        return true;
    }

    fn skip(p: *Parser) void {
        while (true) switch (p.peek()) {
            '\r', '\n', ' ', '\t' => p.i += 1,
            else => return,
        };
    }

    fn string(p: *Parser) Error!Name {
        if (!p.take('"')) return p.diagnostic(p.i, "Expected double-quoted property name in JSON");
        var out: text.Bytes = .empty;
        var start = p.i;
        while (p.i < p.src.len) {
            p.i += normalRun(p.src[p.i..], false);
            if (p.i == p.src.len) break;
            const c = p.src[p.i];
            p.i += 1;
            if (c < 32) return p.diagnostic(p.i - 1, "Bad control character in string literal in JSON");

            // Strings without escapes can be copied straight from input
            // to their final storage, including ordinary object keys.
            const part = p.src[start .. p.i - 1];
            if (c == '"' and out.items.len == 0) return part;
            const a = p.vm.temp();
            try out.appendSlice(a, part);
            if (c == '"') return out.items;
            if (p.i == p.src.len) return p.fail();
            if (p.src[p.i] >= 0xc4) return p.fail();
            const escaped = p.src[p.i];
            p.i += 1;
            if (escaped == 'u') {
                var code: u21 = 0;
                for (0..4) |_| {
                    const digit = text.digit(p.peek());
                    if (digit >= 16) return p.diagnostic(p.i, "Bad Unicode escape in JSON");
                    code = code * 16 + digit;
                    p.i += 1;
                }
                try text.append(&out, a, code);
            } else try out.append(a, switch (escaped) {
                '\\', '/', '"' => escaped,
                'b' => 8,
                't' => '\t',
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                else => return p.diagnostic(p.i - 1, "Bad escaped character in JSON"),
            });
            start = p.i;
        }
        return p.diagnostic(p.i, "Unterminated string in JSON");
    }

    fn digits(p: *Parser, description: Name) Error!void {
        if (!std.ascii.isDigit(p.peek())) return p.diagnostic(p.i, description);
        while (std.ascii.isDigit(p.peek())) p.i += 1;
    }

    fn number(p: *Parser) Error!V {
        // Accumulate short decimal numbers while checking the grammar.
        // Wrapping on very long significands is harmless. They go to
        // the general parser, as do all numbers with an exponent.
        const start = p.i;
        const negative = p.take('-');
        const digits_start = p.i;
        var n: u64 = 0;
        if (p.take('0')) {
            if (std.ascii.isDigit(p.peek())) return p.diagnostic(p.i, "Unexpected number in JSON");
        } else {
            if (!std.ascii.isDigit(p.peek())) return p.diagnostic(p.i, "No number after minus sign in JSON");
            while (std.ascii.isDigit(p.peek())) : (p.i += 1) n = n *% 10 +% (p.src[p.i] - '0');
        }
        var fraction: usize = 0;
        if (p.take('.')) {
            const point = p.i;
            if (!std.ascii.isDigit(p.peek())) return p.diagnostic(p.i, "Unterminated fractional number in JSON");
            while (std.ascii.isDigit(p.peek())) : (p.i += 1) n = n *% 10 +% (p.src[p.i] - '0');
            fraction = p.i - point;
        }
        if (p.take('e') or p.take('E')) {
            if (!p.take('-')) _ = p.take('+');
            try p.digits("Exponent part is missing a number in JSON");
        } else if (p.i - digits_start - @as(usize, @intFromBool(fraction != 0)) <= 15) {
            const integer: f64 = @floatFromInt(n);
            const value = if (fraction == 0) integer else integer / text.decimal_powers[fraction];
            return V.num(if (negative) -value else value);
        }
        return V.num(text.parseNumber(p.src[start..p.i]));
    }

    // The final width of an uncached JSON object becomes known at the
    // closing brace. Share its field history with fixed-width literals.
    fn finishLayout(obj: *Object) void {
        const layout = obj.props.layout orelse return;
        if (obj.array_flags.sparse_indices or !layout.table.inspect_fields) return;
        var shape = layout.table.literalRoot(layout.names.len);
        for (layout.names) |name| shape = shape.next(name) orelse return;
        obj.adoptLayout(shape.observeRecord(obj.props.storage.slots[0..layout.names.len]));
    }

    fn parse(p: *Parser, record: ?*Record) Error!V {
        p.skip();
        const start = p.i;
        if (start - p.paid >= 4096) {
            try p.vm.work(4 * (start - p.paid));
            p.paid = start;
        }
        const value = try p.parseValue(record);
        if (record) |r| {
            r.value = value;
            r.source = p.src[start..p.i];
        }
        return value;
    }

    /// Repeated records often have the same ordered list of keys. Only
    /// consume exact, unescaped key tokens. On a mismatch install the
    /// prefix already read and continue with the general grammar, without
    /// reparsing nested values or losing duplicate-key semantics.
    fn knownObject(p: *Parser, obj: *Object, layout: *shapes.Layout) Error!bool {
        var values: [16]V = undefined;
        const names = layout.names;
        if (!layout.simple_json or names.len > values.len) return false;
        var count: usize = 0;
        var ended = false;
        while (count < names.len) {
            const name = names[count];
            const rest = p.src[p.i..];
            if (rest.len < name.len + 3 or rest[0] != '"' or rest[name.len + 1] != '"' or rest[name.len + 2] != ':' or
                !eq(rest[1..][0..name.len], name)) break;
            p.i += name.len + 3;
            values[count] = try p.parse(null);
            count += 1;
            p.skip();
            if (p.take('}')) {
                ended = true;
                break;
            }
            if (!p.take(',')) return p.diagnostic(p.i, "Expected ',' or '}' after property value in JSON");
            p.skip();
        }
        if (count == names.len) {
            var literal = @import("bytecode.zig").Literal{ .names = names, .layout = layout, .sparse_indices = false };
            try obj.initLiteral(p.vm.a, &literal, values[0..count]);
        } else {
            for (names[0..count], values[0..count]) |name, value| try obj.put(p.vm.a, name, .{ .value = value });
            // A closing brace in the prefix skips the generic loop below.
            if (ended and p.vm.options.dialect.native_syntax) finishLayout(obj);
        }
        return ended;
    }

    fn parseValue(p: *Parser, record: ?*Record) Error!V {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > 512) return p.vm.rangeError("JSON nesting limit exceeded");
        p.skip();
        if (p.take('[')) {
            const result = try p.vm.array(&.{});
            p.skip();
            if (p.take(']')) return result;
            while (true) {
                const obj = Object.from(result);
                const next = if (record == null) null else try Record.child(record, p.vm, try objects.indexString(p.vm, obj.length));
                try obj.append(&p.vm.heap, try p.parse(next));
                p.skip();
                if (p.take(']')) return result;
                if (!p.take(',')) return p.diagnostic(p.i, "Expected ',' or ']' after array element in JSON");
            }
        }
        if (p.take('{')) {
            const result = try p.vm.object(.object, .ordinary);
            p.skip();
            if (p.take('}')) return result;
            if (p.peek() != '"') return p.diagnostic(p.i, "Expected property name or '}' in JSON");
            const obj = Object.from(result);
            const hints = &p.vm.heap.shapes_table.?.json_recent;
            const use_hint = record == null and p.depth < hints.len;
            if (use_hint) if (hints[p.depth]) |layout| {
                if (try p.knownObject(obj, layout)) {
                    hints[p.depth] = obj.props.layout;
                    return result;
                }
            };
            while (true) {
                p.skip();
                const key = try p.string();
                p.skip();
                if (!p.take(':')) return p.diagnostic(p.i, "Expected ':' after property name in JSON");
                const value = try p.parse(try Record.child(record, p.vm, key));
                const before = obj.props.count();
                try obj.put(p.vm.a, key, .{ .value = value });
                // A repeated name consumes an input field without adding
                // a slot. Keep last-value semantics and insertion order,
                // but do not offer this record as a known schema for the
                // next sibling or for the private parse template.
                if (obj.props.layout != null and before == obj.props.count())
                    _ = try obj.dictionaryStorage(p.vm.a);
                p.skip();
                if (p.take('}')) {
                    if (p.vm.options.dialect.native_syntax) finishLayout(obj);
                    if (use_hint) hints[p.depth] = obj.props.layout;
                    return result;
                }
                if (!p.take(',')) return p.diagnostic(p.i, "Expected ',' or '}' after property value in JSON");
            }
        }
        if (p.peek() == '"') return p.vm.str(try p.string());
        inline for (.{ .{ "true", V.yes }, .{ "false", V.no }, .{ "null", V.nil } }) |item| {
            if (p.peek() == item[0][0]) {
                for (item[0]) |ch| if (!p.take(ch)) return switch (p.peek()) {
                    '-', '0'...'9' => p.diagnostic(p.i, "Unexpected number in JSON"),
                    '"' => p.diagnostic(p.i, "Unexpected string in JSON"),
                    else => p.fail(),
                };
                return item[1];
            }
        }
        if (p.peek() != '-' and !std.ascii.isDigit(p.peek())) return p.fail();
        return p.number();
    }
};

fn revive(vm: *VM, parent: V, key: V, callback: V, depth: usize, record: ?*const Record) Error!V {
    if (depth > 512) return vm.rangeError("JSON nesting limit exceeded");
    const value = try vm.get(parent, key.bytes());
    const active = if (record != null and ops.sameValue(value, record.?.value)) record else null;
    if (value.isObject()) {
        const list = try arrays.isArray(vm, value);
        const keys = if (list) &.{} else try objects.keys(vm, value, true, .strings);
        const len = if (list) try ops.length(vm, try vm.get(value, "length")) else keys.len;
        for (0..len) |i| {
            const prop = if (list) try vm.str(try objects.indexString(vm, i)) else keys[i];
            const next = try revive(vm, value, prop, callback, depth + 1, if (active) |r| r.children.get(prop.bytes()) else null);
            if (next.is(V.undef)) {
                _ = try objects.remove(vm, value, prop.bytes(), false);
            } else _ = try objects.define(vm, value, prop.bytes(), .{ .value = next }, false);
        }
    }
    const context = try vm.object(.object, .ordinary);
    if (!value.isObject() and active != null) try vm.put(context, "source", try vm.str(active.?.source));
    return vm.call(callback, parent, &.{ key, value, context });
}

pub fn quote(a: std.mem.Allocator, out: *text.Bytes, s: Name) Error!void {
    var i = normalRun(s, true);
    const prefix = try out.addManyAsSlice(a, 1 + i + @as(usize, @intFromBool(i == s.len)));
    prefix[0] = '"';
    @memcpy(prefix[1..][0..i], s[0..i]);
    if (i == s.len) {
        prefix[i + 1] = '"';
        return;
    }
    while (i < s.len) {
        const start = i;
        const cp = text.codePoint(s, &i);
        switch (cp) {
            '"' => try out.appendSlice(a, "\\\""),
            '\\' => try out.appendSlice(a, "\\\\"),
            8 => try out.appendSlice(a, "\\b"),
            '\t' => try out.appendSlice(a, "\\t"),
            '\n' => try out.appendSlice(a, "\\n"),
            12 => try out.appendSlice(a, "\\f"),
            '\r' => try out.appendSlice(a, "\\r"),
            0...7, 11, 14...31, 0xd800...0xdfff => {
                const digits = "0123456789abcdef";
                try out.appendSlice(a, &.{ '\\', 'u', digits[(cp >> 12) & 15], digits[(cp >> 8) & 15], digits[(cp >> 4) & 15], digits[cp & 15] });
            },
            else => try out.appendSlice(a, s[start..i]),
        }
        const run = i;
        i += normalRun(s[i..], true);
        if (run != i) try out.appendSlice(a, s[run..i]);
    }
    try out.append(a, '"');
}

fn unbox(v: V) V {
    return if (v.isObject() and Object.from(v).data == .boxed) Object.from(v).data.boxed else v;
}

const Writer = struct {
    vm: *VM,
    out: text.Bytes = .empty,
    gap: Name = "",
    replacer: V = V.undef,
    keys: ?[]const V = null,
    stack: std.ArrayList(Path) = .empty,

    const Path = struct {
        object: V,
        key: Name,
        index: bool,

        fn label(item: Path, a: std.mem.Allocator) Error!Name {
            if (item.key.len == 0) return "<anonymous>";
            if (item.index) return std.mem.concat(a, u8, &.{ "index ", item.key });
            return std.mem.concat(a, u8, &.{ "property '", item.key, "'" });
        }

        fn class(item: Path) Name {
            return objects.diagnosticClass(item.object);
        }
    };

    fn circular(w: *Writer, first: usize, last: Path) Error!void {
        const path = w.stack.items[first..];
        const a = w.vm.temp();
        var message: text.Bytes = .empty;
        try message.appendSlice(a, "Converting circular structure to JSON\n    --> starting at object with constructor '");
        try message.appendSlice(a, path[0].class());
        try message.append(a, '\'');
        for (path[1..], 1..) |item, i| {
            if (i > 2 and i < path.len - 1) {
                if (i == 3) try message.appendSlice(a, "\n    |     ...");
                continue;
            }
            try message.appendSlice(a, "\n    |     ");
            try message.appendSlice(a, try item.label(a));
            try message.appendSlice(a, " -> object with constructor '");
            try message.appendSlice(a, item.class());
            try message.append(a, '\'');
        }
        try message.appendSlice(a, "\n    --- ");
        try message.appendSlice(a, try last.label(a));
        try message.appendSlice(a, " closes the circle");
        return w.vm.typeError(message.items);
    }

    fn setup(w: *Writer, replacer: V, space: V) Error!void {
        const vm = w.vm;
        if (ops.callable(replacer)) {
            w.replacer = replacer;
        } else if (try arrays.isArray(vm, replacer)) {
            var list: std.ArrayList(V) = .empty;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            const len = try ops.length(vm, try vm.get(replacer, "length"));
            for (0..len) |i| {
                try vm.tick();
                const v = try vm.getIndex(replacer, i);
                if (!unbox(v).isNumber() and !unbox(v).isString()) continue;
                const name = try vm.string(v);
                if (!(try seen.getOrPut(vm.temp(), name)).found_existing) try list.append(vm.temp(), try vm.str(name));
            }
            w.keys = list.items;
        }
        if (unbox(space).isNumber()) {
            w.gap = "          "[0..@min(10, try ops.length(vm, space))];
        } else if (unbox(space).isString()) w.gap = text.slice(try vm.string(space), 0, 10);
    }

    fn append(w: *Writer, s: Name) Error!void {
        if (w.out.items.len + s.len > 128 * 1024 * 1024) return w.vm.rangeError("Invalid string length");
        try w.out.appendSlice(w.vm.temp(), s);
    }

    fn indent(w: *Writer, n: usize) Error!void {
        if (w.gap.len == 0) return;
        try w.append("\n");
        for (0..n) |_| try w.append(w.gap);
    }

    fn convert(w: *Writer, obj: V, key: V) Error!V {
        const vm = w.vm;
        var v = try vm.get(obj, key.bytes());
        if (v.isObject() or v.tag() == .bigint) {
            const to_json = try vm.get(v, "toJSON");
            if (ops.callable(to_json)) v = try vm.call(to_json, v, &.{key});
        }
        if (!w.replacer.is(V.undef)) v = try vm.call(w.replacer, obj, &.{ key, v });
        if (v.isObject() and Object.from(v).data == .boxed) {
            const raw = unbox(v);
            if (raw.isNumber()) v = V.num(try vm.number(v)) else if (raw.isString()) v = try vm.str(try vm.string(v)) else if (raw.isBool() or raw.tag() == .bigint) v = raw;
        }
        if (v.tag() == .bigint) return vm.typeError("Cannot serialize a BigInt");
        if (v.tag() == .symbol or ops.callable(v)) return V.undef;
        return v;
    }

    /// No getters, proxies, replacers or conversions may run while
    /// speculating. If a guard fails, discard the bytes and restart at
    /// the root. That makes toJSON and other user code run exactly once.
    fn plain(w: *Writer, v: V, ancestors: []V, depth: usize) Error!bool {
        if (v.isString()) {
            try quote(w.vm.temp(), &w.out, v.bytes());
        } else if (v.isNumber()) {
            var buf: [64]u8 = undefined;
            try w.append(if (std.math.isFinite(v.asNum())) text.number(&buf, v.asNum()) else "null");
        } else if (v.isBool()) {
            try w.append(if (v.is(V.yes)) "true" else "false");
        } else if (v.is(V.nil) or v.is(V.undef) or v.tag() == .symbol) {
            try w.append("null");
        } else {
            if (!v.isObject() or depth >= ancestors.len) return false;
            const obj = Object.from(v);
            if (obj.array_flags.sparse_indices) return false;
            for (ancestors[0..depth]) |parent| if (v.is(parent)) return false;
            ancestors[depth] = v;
            if (obj.data == .array) {
                if (!obj.proto.is(w.vm.proto(.array)) or obj.props.count() != 0 or obj.length != obj.items.items.len) return false;
                try w.append("[");
                for (obj.items.items, 0..) |item, i| {
                    if (item.is(V.empty)) return false;
                    if (i != 0) try w.append(",");
                    if (!try w.plain(item, ancestors, depth + 1)) return false;
                }
                try w.append("]");
            } else if (obj.data == .ordinary) {
                if (!obj.proto.is(w.vm.proto(.object)) and !obj.proto.is(V.nil)) return false;
                const layout = obj.props.layout orelse return false;
                try w.append("{");
                var first = true;
                for (layout.names, 0..) |key, i| {
                    if (!layout.simple_json and eq(key, "toJSON")) return false;
                    const item = obj.props.storage.slots[i];
                    if (item.is(V.undef) or item.tag() == .symbol) continue;
                    if (layout.simple_json) {
                        const offset: usize = @intFromBool(!first);
                        const token = try w.out.addManyAsSlice(w.vm.temp(), key.len + 3 + offset);
                        if (!first) token[0] = ',';
                        token[offset] = '"';
                        @memcpy(token[offset + 1 ..][0..key.len], key);
                        token[token.len - 2] = '"';
                        token[token.len - 1] = ':';
                    } else {
                        if (!first) try w.append(",");
                        try quote(w.vm.temp(), &w.out, key);
                        try w.append(":");
                    }
                    first = false;
                    if (!try w.plain(item, ancestors, depth + 1)) return false;
                }
                try w.append("}");
            } else return false;
        }
        return true;
    }

    fn tryPlain(w: *Writer, v: V) Error!bool {
        const vm = w.vm;
        if (vm.options.fuel != 0 or vm.options.interrupt != null) return false;
        if (v.isObject()) {
            const base = Object.from(vm.proto(.object));
            const array = Object.from(vm.proto(.array));
            if (!base.proto.is(V.nil) or !array.proto.is(vm.proto(.object))) return false;
            // Property additions and dictionary edits clear the revision.
            // Prototype links must still be checked on every invocation.
            const cache = &vm.realm.json_cache;
            if (cache.base_revision == 0 or cache.base_revision != base.header.revision or
                cache.array_revision == 0 or cache.array_revision != array.header.revision)
            {
                if (base.props.contains("toJSON") or array.props.contains("toJSON")) return false;
                cache.base_revision = vm.heap.revision(base) orelse 0;
                cache.array_revision = vm.heap.revision(array) orelse 0;
            }
        }
        var ancestors: [64]V = undefined;
        return w.plain(v, &ancestors, 0);
    }

    fn write(w: *Writer, v: V, name: Name, index: bool) Error!void {
        const vm = w.vm;
        if (v.isString()) {
            try vm.work(2 * v.bytes().len);
            return quote(vm.temp(), &w.out, v.bytes());
        }
        if (v.is(V.undef) or (v.isNumber() and !std.math.isFinite(v.asNum()))) return w.append("null");
        if (!v.isObject()) return w.append(try vm.string(v));
        if (Object.from(v).data == .raw_json) return w.append((try vm.get(v, "rawJSON")).bytes());
        const path: Path = .{ .object = v, .key = name, .index = index };
        try vm.work(w.stack.items.len);
        for (w.stack.items, 0..) |item, i| if (v.is(item.object)) return w.circular(i, path);
        if (w.stack.items.len > 512) return vm.rangeError("JSON nesting limit exceeded");
        try w.stack.append(vm.temp(), path);
        defer _ = w.stack.pop();
        const list = try arrays.isArray(vm, v);
        const keys = if (list) &.{} else w.keys orelse try objects.keys(vm, v, true, .strings);
        const len = if (list) try ops.length(vm, try vm.get(v, "length")) else keys.len;
        // A nonempty array needs at least one character per element, a
        // separator between elements, and two brackets. Check before any
        // potentially unbounded list walk or temporary allocations.
        if (list and len > (128 * 1024 * 1024 - 1) / 2) return vm.rangeError("Invalid string length");
        try w.append(if (list) "[" else "{");
        var first = true;
        for (0..len) |i| {
            try vm.tick();
            const key = if (list) try vm.str(try objects.indexString(vm, i)) else keys[i];
            const item = try w.convert(v, key);
            if (item.is(V.undef) and !list) continue;
            if (!first) try w.append(",");
            try w.indent(w.stack.items.len);
            first = false;
            if (!list) {
                try quote(vm.temp(), &w.out, key.bytes());
                try w.append(if (w.gap.len == 0) ":" else ": ");
            }
            try w.write(item, key.bytes(), list);
        }
        if (!first) try w.indent(w.stack.items.len - 1);
        try w.append(if (list) "]" else "}");
    }
};

/// The single argument path cannot invoke user code. A miss can safely
/// restart with normal call frames for accessors, toJSON or exceptions.
pub fn stringifyPlain(vm: *VM, value: V) Error!?V {
    if (value.is(V.undef) or value.tag() == .symbol) return V.undef;
    var writer = Writer{ .vm = vm };
    if (!try writer.tryPlain(value)) return null;
    return try vm.str(writer.out.items);
}

pub fn invoke(vm: *VM, name: Name, args: []const V) Error!V {
    const value = arg(args, 0);
    const callback = arg(args, 1);
    if (eq(name, "isRawJSON")) return V.boolean(value.isObject() and Object.from(value).data == .raw_json);
    if (eq(name, "stringify")) {
        var w = Writer{ .vm = vm };
        if (callback.is(V.undef) and arg(args, 2).is(V.undef)) {
            if (value.is(V.undef) or value.tag() == .symbol) return V.undef;
            if (try w.tryPlain(value)) return vm.str(w.out.items);
            w.out.clearRetainingCapacity();
        }
        try w.setup(callback, arg(args, 2));
        const holder = try vm.object(.object, .ordinary);
        try vm.put(holder, "", value);
        const v = try w.convert(holder, try vm.str(""));
        if (v.is(V.undef)) return V.undef;
        try w.write(v, "", false);
        return vm.str(w.out.items);
    }
    var parser = Parser{ .vm = vm, .src = try vm.string(value) };
    if (eq(name, "rawJSON")) {
        if (parser.src.len == 0) return vm.fail(.syntax_error, "Invalid value for JSON.rawJSON");
        // Only a primitive token is allowed. Reject leading trivia and
        // containers before attempting to allocate the nested parse tree.
        switch (parser.peek()) {
            't', 'f', 'n', '"', '-', '0'...'9' => {},
            else => return parser.fail(),
        }
        _ = try parser.parse(null);
        if (parser.i != parser.src.len) return vm.fail(.syntax_error, "Invalid value for JSON.rawJSON");
        const raw = try vm.heap.object(V.nil, .raw_json);
        const obj = Object.from(raw);
        try obj.put(vm.a, "rawJSON", .{ .value = try vm.str(parser.src), .writable = false, .configurable = false });
        obj.extensible = false;
        return raw;
    }
    const revive_result = ops.callable(callback);
    const reusable = !revive_result and value.isString() and parser.src.len >= 2 and parser.src.len <= 16384;
    const cache = &vm.realm.json_cache;
    if (reusable) if (try cache.read(vm, value)) |hit| return hit;
    var root = Record{};
    const result = try parser.parse(if (revive_result) &root else null);
    parser.skip();
    try vm.work(4 * (parser.i - parser.paid));
    if (parser.i != parser.src.len) return parser.diagnostic(parser.i, "Unexpected non-whitespace character after JSON");
    if (reusable) return cache.save(vm, value, result);
    if (!revive_result) return result;
    const holder = try vm.object(.object, .ordinary);
    try vm.put(holder, "", result);
    return revive(vm, holder, try vm.str(""), callback, 0, &root);
}
