//! Structured cloning for shell workers and the d8 serialization helpers.
//! Common values use the version 16 serialization tags. Shared blocks are
//! transported out of band. References in the byte stream are ordinals,
//! never pointers into a JS heap.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const V = @import("value.zig").Value;
const Object = mem.Object;
const Block = @import("shared.zig").Block;
const Name = mem.Name;
const text = @import("text.zig");
const objects = @import("objects.zig");
const ops = @import("operations.zig");
const arrays = @import("arrays.zig");
const buffers = @import("buffers.zig");
const wasm = @import("wasm/types.zig");
const collections = @import("collections.zig");
const arg = @import("builtins.zig").arg;
const Allocator = std.mem.Allocator;
const max_bytes = 128 * 1024 * 1024;
const view_codes = "bBCwWdDhfFqQ?";
const regexp_flags = "gimyus-dv";
const errors = [_]struct { rt.Proto, u8, Name }{
    .{ .type_error, 'T', "TypeError" },     .{ .range_error, 'R', "RangeError" },
    .{ .syntax_error, 'S', "SyntaxError" }, .{ .reference_error, 'F', "ReferenceError" },
    .{ .uri_error, 'U', "URIError" },       .{ .eval_error, 'E', "EvalError" },
};

pub const Message = struct {
    bytes: []u8,
    blocks: []*Block,
    a: Allocator,

    pub fn deinit(msg: Message) void {
        for (msg.blocks) |block| block.release();
        msg.a.free(msg.blocks);
        msg.a.free(msg.bytes);
    }
    pub fn decode(msg: Message, vm: *VM) Error!V {
        var decoder = Decoder{ .vm = vm, .s = msg.bytes, .blocks = msg.blocks, .worker = true };
        return decoder.read();
    }
};

fn transferList(vm: *VM, transfer: V) Error![]const V {
    if (transfer.is(V.undef)) return &.{};
    if (!try arrays.isArray(vm, transfer)) return vm.typeError("Transfer list must be an array");
    const len = try ops.length(vm, try vm.get(transfer, "length"));
    var seen: std.AutoHashMapUnmanaged(V, void) = .empty;
    var values: std.ArrayList(V) = .empty;
    for (0..len) |i| {
        try vm.tick();
        const item = try vm.getIndex(transfer, i);
        if (!buffers.isBuffer(item)) return vm.typeError("Only ArrayBuffers are transferable");
        const data = Object.from(item).data.buffer;
        if (data.detached or data.shared or data.immutable or data.wasm_memory.isObject() or !data.detach_key.is(V.undef)) return vm.typeError("Invalid transferable buffer");
        if ((try seen.getOrPut(vm.temp(), item)).found_existing) return vm.typeError("Duplicate transferable");
        try values.append(vm.temp(), item);
    }
    return values.items;
}

pub fn encode(vm: *VM, a: Allocator, values: []const V, transfer: V, worker: bool) Error!Message {
    const list = try transferList(vm, transfer);
    var e = Encoder{ .a = a, .vm = vm, .worker = worker };
    defer e.bytes.deinit(a);
    errdefer {
        for (e.blocks.items) |block| block.release();
        e.blocks.deinit(a);
    }
    try e.append(&.{ 0xff, 16 });
    for (values) |v| try e.write(v);
    const bytes = try e.bytes.toOwnedSlice(a);
    errdefer a.free(bytes);
    // A getter in the graph may have transferred a listed buffer in turn.
    // Complete validation before detaching any buffer in this transfer.
    for (list) |item| {
        const buf = Object.from(item).data.buffer;
        if (buf.detached) return vm.typeError("Detached transferable buffer");
        if (!buf.detach_key.is(V.undef)) return vm.typeError("Cannot transfer a keyed ArrayBuffer");
    }
    const blocks = try e.blocks.toOwnedSlice(a);
    errdefer {
        for (blocks) |block| block.release();
        a.free(blocks);
    }
    for (list) |item| try buffers.detach(vm, item);
    return .{ .a = a, .bytes = bytes, .blocks = blocks };
}

const Encoder = struct {
    vm: *VM,
    a: Allocator,
    worker: bool,
    bytes: std.ArrayList(u8) = .empty,
    blocks: std.ArrayList(*Block) = .empty,
    ids: std.AutoHashMapUnmanaged(V, u32) = .empty,
    depth: usize = 0,

    fn byte(e: *Encoder, b: u8) Error!void {
        if (e.bytes.items.len >= max_bytes) return e.vm.rangeError("Serialized data too large");
        try e.bytes.append(e.a, b);
    }
    fn append(e: *Encoder, s: Name) Error!void {
        if (s.len > max_bytes - e.bytes.items.len) return e.vm.rangeError("Serialized data too large");
        try e.bytes.appendSlice(e.a, s);
    }
    fn uint(e: *Encoder, n: usize) Error!void {
        if (n > std.math.maxInt(u32)) return e.vm.rangeError("Serialized length out of range");
        var v = n;
        while (v >= 128) : (v >>= 7) try e.byte(@as(u8, @truncate(v)) | 128);
        try e.byte(@intCast(v));
    }
    fn double(e: *Encoder, n: f64) Error!void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, @bitCast(n), .little);
        try e.append(&buf);
    }
    fn number(e: *Encoder, n: f64) Error!void {
        if (n >= -2147483648 and n <= 2147483647 and n == @trunc(n) and !(n == 0 and std.math.signbit(n))) {
            const signed: i32 = @intFromFloat(n);
            try e.byte('I');
            try e.uint(@as(u32, @bitCast((signed << 1) ^ (signed >> 31))));
        } else {
            try e.byte('N');
            try e.double(n);
        }
    }
    fn big(e: *Encoder, v: V) Error!void {
        const n = @import("bigint.zig").get(v);
        const data = n.toConst();
        const size = if (n.eqlZero()) 0 else data.limbs.len * @sizeOf(usize);
        const aligned = std.mem.alignForward(usize, size, 8);
        try e.uint(2 * aligned + @as(usize, @intFromBool(!data.positive)));
        if (size == 0) return;
        for (data.limbs) |limb| {
            var b: [@sizeOf(usize)]u8 = undefined;
            std.mem.writeInt(usize, &b, limb, .little);
            try e.append(&b);
        }
        for (size..aligned) |_| try e.byte(0);
    }
    fn string(e: *Encoder, s: Name) Error!void {
        var i: usize = 0;
        var wide = false;
        var n: usize = 0;
        while (i < s.len) : (n += 1) {
            if (text.read(s, &i) > 255) wide = true;
        }
        if (!wide) {
            try e.byte('"');
            try e.uint(n);
            if (s.len == n) return e.append(s);
            i = 0;
            while (i < s.len) try e.byte(@intCast(text.read(s, &i)));
            return;
        }
        var prefix: usize = 2;
        var len = 2 * n;
        while (len >= 128) : (len >>= 7) prefix += 1;
        if ((e.bytes.items.len + prefix) & 1 != 0) try e.byte(0);
        try e.byte('c');
        try e.uint(n * 2);
        i = 0;
        while (i < s.len) {
            const c = text.read(s, &i);
            try e.byte(@truncate(c));
            try e.byte(@intCast(c >> 8));
        }
    }
    fn unsupported(e: *Encoder) Error {
        return e.vm.fail(.err, "Value could not be cloned");
    }
    fn properties(e: *Encoder, v: V) Error!usize {
        const keys = try objects.keys(e.vm, v, true, .strings);
        var count: usize = 0;
        for (keys) |key| {
            const name = key.bytes();
            const own = (try objects.own(e.vm, v, name)) orelse continue;
            if (!own.enumerable) continue;
            const item = if (own.accessor) try e.vm.get(v, name) else own.value;
            if (objects.arrayIndex(name)) |index| try e.number(@floatFromInt(index)) else try e.string(name);
            try e.write(item);
            count += 1;
        }
        return count;
    }
    fn array(e: *Encoder, v: V, obj: *Object) Error!void {
        const len = obj.indexedLength();
        if (len == obj.itemSlice().len and obj.props.count() == 0) {
            try e.byte('A');
            try e.uint(len);
            for (0..len) |i| {
                // A nested getter can mutate the source array.
                const items = obj.itemSlice();
                if (i < items.len and !items[i].is(V.empty)) {
                    try e.write(items[i]);
                } else if (obj.array_flags.sparse_indices) {
                    const key = try objects.indexString(e.vm, i);
                    if (try objects.own(e.vm, v, key)) |desc| {
                        if (desc.enumerable) {
                            try e.write(try e.vm.get(v, key));
                            continue;
                        }
                    }
                    try e.byte('-');
                } else try e.byte('-');
            }
            try e.byte('$');
            try e.uint(0);
        } else {
            try e.byte('a');
            try e.uint(len);
            const count = try e.properties(v);
            try e.byte('@');
            try e.uint(count);
        }
        try e.uint(len);
    }
    fn collection(e: *Encoder, obj: *Object) Error!void {
        const map = obj.data == .map;
        try e.byte(if (map) ';' else '\'');
        const items = try e.vm.temp().dupe(V, obj.itemSlice());
        var n: usize = 0;
        var i: usize = 0;
        while (i < items.len) : (i += 2) {
            if (items[i].is(V.empty)) continue;
            try e.write(items[i]);
            if (map) try e.write(items[i + 1]);
            n += if (map) @as(usize, 2) else 1;
        }
        try e.byte(if (map) ':' else ',');
        try e.uint(n);
    }
    fn buffer(e: *Encoder, v: V, data: *const mem.Buffer) Error!void {
        if (data.detached) return e.unsupported();
        if (data.shared) {
            if (!e.worker) return e.unsupported();
            const linear = data.wasm_memory.isObject();
            try e.byte(if (linear) 'w' else 'u');
            try e.uint(e.blocks.items.len);
            if (linear) {
                const l = Object.from(data.wasm_memory).data.wasm_memory.limits;
                try e.uint(data.length() / wasm.page);
                try e.byte(@as(u8, @intFromBool(l.wide)) | (@as(u8, @intFromBool(data.resizable)) << 1));
                try e.double(@floatFromInt(l.max.?));
            }
            try e.blocks.ensureUnusedCapacity(e.a, 1);
            e.blocks.appendAssumeCapacity(try e.vm.shareBuffer(v));
            return;
        }
        try e.byte(if (data.resizable) '~' else if (data.immutable) 'i' else 'B');
        try e.uint(data.length());
        if (data.resizable) try e.uint(data.maximum);
        try e.append(data.bytes);
    }
    fn errorObject(e: *Encoder, v: V) Error!void {
        try e.byte('r');
        const name = try e.vm.string(try e.vm.get(v, "name"));
        for (errors) |info| if (text.eq(name, info[2])) {
            try e.byte(info[1]);
            break;
        };
        if (try objects.own(e.vm, v, "message")) |d| if (!d.accessor) {
            try e.byte('m');
            try e.string(try e.vm.string(d.value));
        };
        const stack = try e.vm.get(v, "stack");
        if (stack.isString()) {
            try e.byte('s');
            try e.string(stack.bytes());
        }
        if (try objects.own(e.vm, v, "cause")) |d| if (!d.accessor) {
            try e.byte('c');
            try e.write(d.value);
        };
        try e.byte('.');
    }
    fn write(e: *Encoder, v: V) Error!void {
        e.depth += 1;
        defer e.depth -= 1;
        if (e.depth > 256) return e.vm.rangeError("Structured clone nesting limit exceeded");
        try e.vm.tick();
        if (v.isNumber()) return e.number(v.asNum());
        if (v.isString()) return e.string(v.bytes());
        if (v.isBool()) return e.byte(if (v.is(V.yes)) 'T' else 'F');
        if (v.is(V.nil)) return e.byte('0');
        if (v.is(V.undef)) return e.byte('_');
        if (v.tag() == .bigint) {
            try e.byte('Z');
            return e.big(v);
        }
        if (!v.isObject()) return e.unsupported();
        if (e.ids.get(v)) |id| {
            try e.byte('^');
            return e.uint(id);
        }
        const obj = Object.from(v);
        if (obj.data == .view) try e.write(obj.data.view.buffer);
        if (obj.data == .wasm_memory) {
            if (!e.worker or !obj.data.wasm_memory.limits.shared) return e.unsupported();
            try e.write(try @import("wasm/memory.zig").getBuffer(e.vm, v, null));
        }
        try e.ids.putNoClobber(e.vm.temp(), v, e.ids.count());
        switch (obj.data) {
            .ordinary, .raw_json => {
                try e.byte('o');
                const count = try e.properties(v);
                try e.byte('{');
                try e.uint(count);
            },
            .array => try e.array(v, obj),
            .map, .set => try e.collection(obj),
            .boxed => |p| {
                if (p.isNumber()) {
                    try e.byte('n');
                    return e.double(p.asNum());
                }
                if (p.isBool()) return e.byte(if (p.is(V.yes)) 'y' else 'x');
                if (p.isString()) {
                    try e.byte('s');
                    return e.string(p.bytes());
                }
                if (p.tag() == .bigint) {
                    try e.byte('z');
                    return e.big(p);
                }
                return e.unsupported();
            },
            .date => |n| {
                try e.byte('D');
                try e.double(n);
            },
            .regexp => |re| {
                try e.byte('R');
                try e.string(re.program.source);
                var flags: u32 = 0;
                for (re.program.options) |flag| {
                    const bit = std.mem.findScalar(u8, regexp_flags, flag) orelse return e.unsupported();
                    flags |= @as(u32, 1) << @intCast(bit);
                }
                try e.uint(flags);
            },
            .error_object => try e.errorObject(v),
            .buffer => |buf| try e.buffer(v, buf),
            .wasm_memory => try e.byte('W'),
            .wasm_module => |m| {
                // Revalidate in the receiver. Modules never share pointers to
                // another VM's GC objects, code, or executable mappings.
                if (!e.worker) return e.unsupported();
                try e.byte('M');
                try e.byte(@as(u8, @intFromBool(m.js_strings)) | (@as(u8, @intFromBool(m.js_path)) << 1));
                if (m.string_constants) |ns| {
                    try e.uint(ns.len + 1);
                    try e.append(ns);
                } else try e.uint(0);
                try e.uint(m.source.len);
                try e.append(m.source);
            },
            .view => |view| {
                const len = view.byteLength() orelse return e.unsupported();
                try e.byte('V');
                try e.byte(view_codes[@backingInt(view.kind)]);
                try e.uint(view.offset);
                try e.uint(if (view.fixed == null) 0 else len);
                const rab = view.backing().resizable and !view.backing().shared;
                try e.uint(@as(usize, @intFromBool(rab)) * 2 + @as(usize, @intFromBool(view.fixed == null)));
            },
            else => return e.unsupported(),
        }
    }
};

const Decoder = struct {
    vm: *VM,
    s: Name,
    i: usize = 0,
    blocks: []const *Block = &.{},
    ids: std.ArrayList(V) = .empty,
    depth: usize = 0,
    version: u32 = 16,
    worker: bool = false,

    fn bad(d: *Decoder) Error {
        return d.vm.fail(.err, "Unable to deserialize cloned data");
    }
    fn raw(d: *Decoder, n: usize) Error!Name {
        if (n > d.s.len - d.i) return d.bad();
        const result = d.s[d.i..][0..n];
        d.i += n;
        return result;
    }
    fn byte(d: *Decoder) Error!u8 {
        if (d.i == d.s.len) return d.bad();
        defer d.i += 1;
        return d.s[d.i];
    }
    fn peek(d: *Decoder) Error!u8 {
        while (d.i < d.s.len and d.s[d.i] == 0) d.i += 1;
        if (d.i == d.s.len) return d.bad();
        return d.s[d.i];
    }
    fn tag(d: *Decoder) Error!u8 {
        const c = try d.peek();
        d.i += 1;
        return c;
    }
    fn uint(d: *Decoder) Error!u32 {
        var n: u32 = 0;
        for (0..5) |i| {
            const b = try d.byte();
            if (i == 4 and b > 15) return d.bad();
            n |= @as(u32, b & 127) << @intCast(i * 7);
            if (b < 128) return n;
        }
        unreachable;
    }
    fn double(d: *Decoder) Error!f64 {
        return @bitCast(std.mem.readInt(u64, (try d.raw(8))[0..8], .little));
    }

    fn string(d: *Decoder, kind: u8) Error!V {
        const bytes = try d.raw(try d.uint());
        if (kind == 'S') return d.vm.utf8String(bytes);
        if (kind != 'c' and kind != '"') return d.bad();
        var out: text.Bytes = .empty;
        const a = d.vm.temp();
        if (kind == 'c') {
            if (bytes.len % 2 != 0) return d.bad();
            var i: usize = 0;
            while (i < bytes.len) : (i += 2) try text.append(&out, a, std.mem.readInt(u16, bytes[i..][0..2], .little));
        } else {
            for (bytes) |c| try text.append(&out, a, c);
        }
        return d.vm.str(out.items);
    }
    fn big(d: *Decoder) Error!V {
        const header = try d.uint();
        const n: usize = header >> 1;
        if (n == 0) return @import("bigint.zig").fromInt(d.vm, 0);
        if (n > 2 * 1024 * 1024 or n % @sizeOf(usize) != 0) return d.bad();
        const bytes = try d.raw(n);
        var len = n / @sizeOf(usize);
        var result = try std.math.big.int.Managed.initCapacity(d.vm.a, len);
        errdefer result.deinit();
        for (result.limbs[0..len], 0..) |*limb, i| {
            limb.* = std.mem.readInt(usize, bytes[i * @sizeOf(usize) ..][0..@sizeOf(usize)], .little);
        }
        while (len > 1 and result.limbs[len - 1] == 0) len -= 1;
        result.setMetadata(header & 1 == 0 or (len == 1 and result.limbs[0] == 0), len);
        return d.vm.heap.bigint(result);
    }
    fn record(d: *Decoder, v: V) Error!V {
        try d.ids.append(d.vm.temp(), v);
        return v;
    }
    fn properties(d: *Decoder, obj: V, end: u8) Error!void {
        var count: usize = 0;
        while (try d.peek() != end) : (count += 1) {
            const key = try d.value();
            if (!key.isString() and !key.isNumber()) return d.bad();
            const name = try d.vm.string(key);
            if ((try objects.own(d.vm, obj, name)) != null) return d.bad();
            const item = try d.value();
            _ = try objects.define(d.vm, obj, name, .{ .value = item }, true);
        }
        d.i += 1;
        if (try d.uint() != count) return d.bad();
    }
    fn array(d: *Decoder, dense: bool) Error!V {
        const len = try d.uint();
        const arr = try d.record(try d.vm.object(.array, .array));
        const obj = Object.from(arr);
        if (dense) {
            if (len > d.s.len - d.i or len > max_bytes / @sizeOf(V)) return d.bad();
            try obj.initElements(&d.vm.heap, &.{}, len, null);
            for (0..len) |_| {
                if (try d.peek() == '-') {
                    d.i += 1;
                    obj.itemList().appendAssumeCapacity(V.empty);
                } else obj.itemList().appendAssumeCapacity(try d.value());
            }
        }
        obj.data.array.length = len;
        try d.properties(arr, if (dense) '$' else '@');
        if (try d.uint() != len or obj.indexedLength() != len) return d.bad();
        return arr;
    }
    fn collection(d: *Decoder, map: bool) Error!V {
        const v = try d.record(if (map) try d.vm.object(.map, .{ .map = .empty }) else try d.vm.object(.set, .{ .set = .empty }));
        const end: u8 = if (map) ':' else ',';
        var n: usize = 0;
        while (try d.peek() != end) {
            const key = try d.value();
            const item = if (map) try d.value() else key;
            try collections.insert(d.vm, Object.from(v), key, item);
            n += if (map) @as(usize, 2) else 1;
        }
        d.i += 1;
        if (try d.uint() != n) return d.bad();
        return v;
    }
    fn errorObject(d: *Decoder) Error!V {
        var proto: rt.Proto = .err;
        const initial = try d.peek();
        for (errors) |entry| if (initial == entry[1]) {
            proto = entry[0];
            d.i += 1;
            break;
        };
        const obj = try d.record(try @import("error_stack.zig").create(d.vm, d.vm.proto(proto)));
        while (true) {
            const field = try d.tag();
            switch (field) {
                '.' => return obj,
                'm' => try d.vm.builtin(obj, "message", try d.string(try d.tag())),
                's' => try Object.from(obj).itemList().append(d.vm.heap.payloadAllocator(), try d.string(try d.tag())),
                'c' => try d.vm.builtin(obj, "cause", try d.value()),
                else => return d.bad(),
            }
        }
    }
    fn regexp(d: *Decoder) Error!V {
        const source = try d.string(try d.tag());
        const mask = try d.uint();
        if (mask >= 512 or mask & 64 != 0) return d.bad();
        var flags: [regexp_flags.len]u8 = undefined;
        var n: usize = 0;
        for (regexp_flags, 0..) |ch, bit| if (mask & (@as(u32, 1) << @intCast(bit)) != 0) {
            flags[n] = ch;
            n += 1;
        };
        return d.record(try @import("regexp.zig").dynamic(d.vm, source.bytes(), flags[0..n], d.vm.proto(.regexp)));
    }
    fn buffer(d: *Decoder, kind: u8) Error!V {
        if (kind == 'u' or kind == 'w') {
            if (!d.worker) return d.bad();
            const index = try d.uint();
            if (index >= d.blocks.len) return d.bad();
            const v = try d.vm.importSharedBuffer(d.blocks[index]);
            if (kind == 'w') {
                const b = Object.from(v).data.buffer;
                const len = @as(usize, try d.uint()) * wasm.page;
                const flags = try d.byte();
                const max = try d.double();
                if (flags > 3 or len > b.length() or !(max >= 0 and max <= @as(f64, 0x1000000000000))) return d.bad();
                const limits = wasm.Limits{ .min = len / wasm.page, .max = @intFromFloat(max), .wide = flags & 1 != 0, .shared = true };
                if (@import("wasm/memory.zig").maximum(limits) * wasm.page != b.bytes.len) return d.bad();
                b.resizable = flags & 2 != 0;
                if (!b.resizable) b.maximum = len;
                b.wasm_memory = try d.vm.object(.wasm_memory, .{ .wasm_memory = .{ .limits = limits, .buffer = v } });
                Object.from(v).flags.extensible = false;
            }
            return d.record(v);
        }
        const n = try d.uint();
        const max: ?usize = if (kind == '~') try d.uint() else null;
        const contents = try d.raw(n);
        const v = try buffers.alloc(d.vm, n, max, false);
        const data = Object.from(v).data.buffer;
        @memcpy(data.bytes, contents);
        data.immutable = kind == 'i';
        return d.record(v);
    }
    fn view(d: *Decoder, backing: V) Error!V {
        const code = try d.byte();
        const type_id = std.mem.findScalar(u8, view_codes, code) orelse return d.bad();
        const kind: mem.Element = @fromBackingInt(@as(u8, @intCast(type_id)));
        const offset = try d.uint();
        const length = try d.uint();
        const flags = if (d.version >= 14) try d.uint() else 0;
        const buf = Object.from(backing).data.buffer;
        const size = buf.length();
        if (offset > size or length > size - offset or offset % kind.size() != 0 or length % kind.size() != 0) return d.bad();
        if (flags > 3 or (flags != 0 and !buf.resizable) or (flags & 2 != 0 and buf.shared)) return d.bad();
        const proto = if (kind == .data) d.vm.proto(.data_view) else d.vm.realm.typed_protos[type_id];
        return d.record(try d.vm.heap.object(proto, .{ .view = .{
            .buffer = backing,
            .offset = offset,
            .kind = kind,
            .fixed = if (flags & 1 == 0) length else null,
        } }));
    }
    fn value(d: *Decoder) Error!V {
        d.depth += 1;
        defer d.depth -= 1;
        if (d.depth > 256) return d.bad();
        try d.vm.tick();
        const kind = try d.tag();
        const v: V = switch (kind) {
            '_' => V.undef,
            '0' => V.nil,
            'T' => V.yes,
            'F' => V.no,
            'U' => V.int(try d.uint()),
            'I' => blk: {
                const n = try d.uint();
                break :blk V.int(@as(i32, @bitCast((n >> 1) ^ (0 -% (n & 1)))));
            },
            'N' => V.num(try d.double()),
            'Z' => try d.big(),
            '"', 'c', 'S' => try d.string(kind),
            '^' => blk: {
                const id = try d.uint();
                if (id >= d.ids.items.len) return d.bad();
                break :blk d.ids.items[id];
            },
            'o' => blk: {
                const obj = try d.record(try d.vm.object(.object, .ordinary));
                try d.properties(obj, '{');
                break :blk obj;
            },
            'A', 'a' => try d.array(kind == 'A'),
            ';', '\'' => try d.collection(kind == ';'),
            'r' => try d.errorObject(),
            'D' => try d.record(try d.vm.object(.date, .{ .date = try d.double() })),
            'R' => try d.regexp(),
            'x', 'y', 'n', 'z', 's' => blk: {
                const primitive = switch (kind) {
                    'x' => V.no,
                    'y' => V.yes,
                    'n' => V.num(try d.double()),
                    'z' => try d.big(),
                    's' => try d.string(try d.tag()),
                    else => unreachable,
                };
                break :blk try d.record(try objects.box(d.vm, primitive));
            },
            'B', '~', 'u', 'w', 'i' => try d.buffer(kind),
            'M' => blk: {
                if (!d.worker) return d.bad();
                const js = try d.byte();
                const size = try d.uint();
                const ns = if (size == 0) null else try d.raw(size - 1);
                const source = try d.raw(try d.uint());
                break :blk try d.record(try @import("wasm/link.zig").compileOptions(d.vm, source, .{ .js = js & 1 != 0, .js_path = js & 2 != 0, .constants = ns }));
            },
            else => return d.bad(),
        };
        if (buffers.isBuffer(v) and d.i < d.s.len and d.s[d.i] == 'V') {
            d.i += 1;
            return d.view(v);
        }
        if (d.worker and buffers.isBuffer(v) and d.i < d.s.len and d.s[d.i] == 'W') {
            d.i += 1;
            const owner = Object.from(v).data.buffer.wasm_memory;
            if (!owner.isObject()) return d.bad();
            return d.record(owner);
        }
        return v;
    }
    fn read(d: *Decoder) Error!V {
        if (try d.byte() != 0xff) return d.bad();
        d.version = try d.uint();
        if (d.version < 13 or d.version > 16) return d.bad();
        return d.value();
    }
};

pub fn serialize(vm: *VM, _: V, args: []const V) Error!V {
    const msg = try encode(vm, vm.a, args, V.undef, false);
    defer msg.deinit();
    const storage = try buffers.alloc(vm, msg.bytes.len, null, false);
    @memcpy(Object.from(storage).data.buffer.bytes, msg.bytes);
    return storage;
}
pub fn deserialize(vm: *VM, _: V, args: []const V) Error!V {
    const src = arg(args, 0);
    if (!buffers.isBuffer(src)) return vm.typeError("Expected an ArrayBuffer");
    const buf = Object.from(src).data.buffer;
    if (buf.shared or buf.detached) return vm.typeError("Expected an attached, non-shared ArrayBuffer");
    var d = Decoder{ .vm = vm, .s = buf.bytes };
    return d.read();
}

pub fn structuredClone(vm: *VM, _: V, args: []const V) Error!V {
    const options = arg(args, 1);
    const transfer = if (options.nullish()) V.undef else try vm.get(options, "transfer");
    const msg = try encode(vm, vm.a, &.{arg(args, 0)}, transfer, true);
    defer msg.deinit();
    return msg.decode(vm);
}
