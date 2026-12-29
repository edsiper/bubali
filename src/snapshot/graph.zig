//! Allocate identities first, then fill edges. Neither pass walks the JS
//! graph recursively, calls accessors, or borrows storage from the image.
const std = @import("std");
const fmt = @import("format.zig");
const Programs = @import("programs.zig");
const rt = @import("../vm.zig");
const mem = @import("../heap.zig");
const val = @import("../value.zig");
const locale = @import("locale.zig");
const Site = @import("../error_stack.zig").Site;
const temporal = @import("../temporal_types.zig");
const buffers = @import("../buffers.zig");
const eq = @import("../text.zig").eq;
const Error = fmt.Error;
const Writer = fmt.Writer;
const Reader = fmt.Reader;
const VM = rt.Engine;
const V = val.Value;
const Object = mem.Object;
const Name = []const u8;
const Kind = enum { string, symbol, bigint, cell, object, literal, substring };

// A chain of concatenations may retain hundreds of prefixes in one
// append-only buffer. Save its longest live extent once. Neither unused
// capacity nor the tail left by a dead string belongs in the image.
const Prefixes = std.AutoHashMapUnmanaged(*val.AppendBuffer, *const val.String);

fn sharedBuffer(s: *const val.String) ?*val.AppendBuffer {
    if (s.header.kind != .string or s.isInline()) return null;
    const buf = s.storage.large.source.buffer orelse return null;
    return if (buf.refs > 1) buf else null;
}

pub fn save(vm: *VM, w: *Writer, programs: *const Programs) Error!void {
    var prefixes: Prefixes = .empty;
    for (vm.heap.members[0..vm.heap.live]) |h| {
        if (h.kind != .string) continue;
        const s: *const val.String = @alignCast(@fieldParentPtr("header", h));
        const buf = sharedBuffer(s) orelse continue;
        const entry = try prefixes.getOrPut(w.scratch, buf);
        if (!entry.found_existing or entry.value_ptr.*.length < s.length) entry.value_ptr.* = s;
    }
    const count = w.buf.items.len;
    try w.count(0);
    var i: usize = 0;
    while (i < w.nodes.items.len) : (i += 1) {
        const v = w.nodes.items[i];
        const offset = w.buf.items.len;
        try w.count(0);
        switch (v.tag()) {
            .string => {
                const s = v.ptr(val.String);
                const view = s.header.kind == .substring;
                const flat = if (view) s.storage.view.root else s;
                const root = if (sharedBuffer(flat)) |buf| prefixes.get(buf).? else flat;
                if (root != s) {
                    try w.write(Kind.substring);
                    try w.value(V.ref(.string, root));
                    try w.write(if (view) s.storage.view.start else @as(usize, 0));
                    try w.write(s.length);
                } else if (programs.literals.get(v)) |ref| {
                    try w.write(Kind.literal);
                    try w.write(ref);
                } else {
                    try w.write(Kind.string);
                    try w.bytes(v.bytes());
                }
            },
            .symbol => {
                try w.write(Kind.symbol);
                try w.bytes(v.bytes());
            },
            .bigint => {
                try w.write(Kind.bigint);
                const n = v.ptr(mem.BigInt).value.toConst();
                try w.write(n.positive);
                try w.count(n.limbs.len);
                for (n.limbs) |limb| try w.int(u64, limb);
            },
            .cell => {
                try w.write(Kind.cell);
                try w.value(v.ptr(val.Cell).value);
            },
            .object => {
                try w.write(Kind.object);
                try saveObject(vm, w, programs, Object.from(v));
            },
            else => unreachable,
        }
        w.setSize(offset);
    }
    std.mem.writeInt(u32, w.buf.items[count..][0..4], @intCast(i), .little);
}

// These are VM-owned functions created after bootstrap. They carry only
// traced JS data and, for import continuations, a module identifier.
fn dynamicNative(family: mem.Family) bool {
    return switch (family) {
        .promise_resolver, .promise_executor, .promise_handler, .async_resume, .async_array, .error_object, .callsite, .module_handler, .resource, .decorator, .instance_initializer, .proxy_static, .console, .intl_bound => true,
        else => false,
    };
}

const closure_fields = .{ "lexical_this", "lexical_target", "super_owner", "home" };
const generator_fields = .{ "callee", "async_fn", "pc", "resume_reg", "promise", "state" };
const temporal_fields = .{ "kind", "ns", "calendar", "duration" };

// Version 2 writes one byte per flag, including a final reserved byte.
// Keep that order independent of the heap's packed layout. Page-local
// allocation state and write barriers belong to the current heap only.
const ArrayFlags = @FieldType(Object, "array_flags");
const flag_fields = .{
    "length_writable",     "joining", "sealed",         "frozen",    "watched",
    "intrinsic_prototype", "profile", "sparse_indices", "had_holes", "console",
    "initial_dense",
};

fn writeFlags(w: *Writer, flags: ArrayFlags) Error!void {
    inline for (flag_fields) |field| try w.write(@field(flags, field));
    try w.int(u8, 0);
}

fn readFlags(r: *Reader) Error!ArrayFlags {
    var flags: ArrayFlags = .{};
    inline for (flag_fields) |field| @field(flags, field) = try r.read(@FieldType(ArrayFlags, field));
    if (try r.int(u8) != 0 or flags.joining) return error.InvalidSnapshot;
    flags.watched = false;
    return flags;
}

test "version two object flags exclude heap-local state" {
    const a = std.testing.allocator;
    var w = Writer{ .a = a, .scratch = a };
    defer w.buf.deinit(a);
    try writeFlags(&w, .{ .profile = .double, .had_holes = true, .console = .context, .fresh_batch = true, .store_barrier = true });
    const bytes = [_]u8{ 1, 0, 0, 0, 0, 0, 1, 0, 1, 2, 0, 0 };
    try std.testing.expectEqualSlices(u8, &bytes, w.buf.items);
    var r = Reader{ .data = &bytes };
    const flags = try readFlags(&r);
    try std.testing.expect(flags.had_holes and flags.profile == .double and flags.console == .context);
    try std.testing.expect(!flags.fresh_batch and !flags.store_barrier and r.remaining() == 0);
    w.buf.items[bytes.len - 1] = 1;
    var invalid = Reader{ .data = w.buf.items };
    try std.testing.expectError(error.InvalidSnapshot, readFlags(&invalid));
}

fn saveObject(vm: *VM, w: *Writer, programs: *const Programs, obj: *Object) Error!void {
    try obj.materializeFields(vm);
    if (obj.realm != vm.realm or obj.array_flags.joining) return error.UnsupportedSnapshotState;
    const kind: mem.DataKind = obj.data;
    try w.write(kind);
    switch (obj.data) {
        .ordinary, .array, .arguments, .eval_env, .error_object, .raw_json, .callsite, .realm_api, .map, .set, .weak_map, .weak_set => {},
        .native => |n| {
            if ((n.callback != null and (vm.options.host_data == null or n.builtin_id == 0)) or (n.builtin_id == 0 and !dynamicNative(n.family))) return error.UnsupportedSnapshotState;
            try w.write(n.builtin_id);
            try w.write(n.family);
            try w.bytes(n.name);
            try w.write(n.constructible);
            try programs.putModule(w, n.module);
            try w.value(n.data);
        },
        .function => |f| {
            try w.write(try programs.id(f.code));
            try w.values(f.context.captures);
            inline for (closure_fields) |field| try w.value(@field(f.context, field));
        },
        .generator => |g| {
            if (g.state == .running) return error.SnapshotBusy;
            inline for (generator_fields) |field| try w.write(@field(g, field));
            try w.values(g.args);
            try w.values(g.registers);
        },
        .regexp => |re| {
            try w.bytes(re.program.source);
            try w.bytes(re.program.options);
            try w.write(re.legacy);
        },
        .buffer => |buf| {
            if (buf.shared or buf.block != null or !buf.wasm_memory.is(V.undef)) return error.UnsupportedSnapshotState;
            try w.write(buf.maximum);
            try w.write(buf.resizable);
            try w.write(buf.detached);
            try w.write(buf.immutable);
            try w.bytes(buf.bytes);
            try w.value(buf.detach_key);
        },
        .view => |view| {
            try w.value(view.buffer);
            try w.write(view.kind);
            try w.write(view.offset);
            try w.write(view.fixed);
        },
        .namespace => |ns| {
            try programs.putModule(w, ns.module);
            try w.write(ns.deferred);
        },
        .wasm_tag => |tag| if (!tag.js or !obj.valueOf().is(vm.realm.wasm_js_tag)) return error.UnsupportedSnapshotState,
        .intl => |s| try locale.save(w, s),
        .temporal => |t| {
            inline for (temporal_fields) |field| try w.write(@field(t, field));
            try w.bytes(t.tz.id);
        },
        .iterator => |it| {
            // Store the original holder list below. A receiver's shape
            // ID is valid only in this heap, so resume by descriptor.
            var saved = it.*;
            if (it.kind == .enumerate) {
                saved.next_method = V.undef;
                saved.extra = V.undef;
            }
            try w.write(saved);
        },
        inline .helper, .async_array => |payload| try w.write(payload.*),
        inline .resources, .weak_ref, .registry, .bound, .boxed, .date, .async_hook, .proxy => |payload| try w.write(payload),
        inline .promise, .capability => |payload| try w.write(payload.*),
        else => return error.UnsupportedSnapshotState,
    }
    try w.value(obj.proto);
    try w.write(obj.flags.extensible);
    try w.write(obj.flags.html_dda);
    try writeFlags(w, obj.array_flags);
    try w.write(obj.indexedLength());
    if (obj.data == .iterator and obj.data.iterator.kind == .enumerate) {
        var holders: [2]V = undefined;
        try w.values(@import("../iterator.zig").enumerationHolders(obj, &holders));
    } else try w.values(obj.itemSlice());
    try w.count(obj.props.count());
    for (obj.props.keys(), 0..) |key, i| {
        try w.bytes(key);
        // Keep the wire format independent of deferred allocation. Writing
        // the completed descriptor enqueues its prototype in the same graph.
        const d = obj.props.at(i);
        if (d.value.is(V.empty) and obj.data == .function and eq(key, "prototype")) {
            try w.write(try @import("../objects.zig").materializePrototype(vm, obj, d));
        } else try w.write(d);
    }
}

pub const Fresh = struct {
    natives: std.ArrayList(?*Object) = .empty,
    ordinary: std.ArrayList(*Object) = .empty,
    strings: std.StringHashMapUnmanaged(V) = .empty,
    symbols: std.AutoHashMapUnmanaged(u64, void) = .empty,
    first_symbol: u64,
    js_tag: ?V,

    pub fn init(vm: *VM, a: std.mem.Allocator, counter: u64) Error!Fresh {
        var fresh = Fresh{ .first_symbol = vm.symbol_counter, .js_tag = vm.realm.wasm_js_tag };
        if (counter < vm.symbol_counter or counter == std.math.maxInt(u64)) return error.InvalidSnapshot;
        vm.symbol_counter = counter;
        for (vm.heap.members[0..vm.heap.live]) |h| {
            if (h.kind == .string) {
                const s: *val.String = @alignCast(@fieldParentPtr("header", h));
                try fresh.strings.put(a, s.data, V.ref(.string, s));
            }
            if (h.kind != .object) continue;
            const obj: *Object = @alignCast(@fieldParentPtr("header", h));
            if (obj.data == .native) {
                try fresh.natives.append(a, obj);
            } else {
                // The disposable realm's property tables have no readers.
                // Free them before reserving space for the incoming graph.
                obj.resetProperties(&vm.heap);
                // Incoming ordinary objects can carry private state. Only
                // reuse allocations with space for an auxiliary list.
                if (obj.data == .ordinary and obj.header.storage == .normal) try fresh.ordinary.append(a, obj);
            }
        }
        return fresh;
    }

    fn symbol(f: *Fresh, vm: *VM, scratch: std.mem.Allocator, key: Name) Error!V {
        if (key.len < 3 or key[0] < 0xfe) return error.InvalidSnapshot;
        const start: usize = if (key[0] == 0xfe and key[1] == '@') 2 else 1;
        var end = start;
        while (end < key.len and std.ascii.isDigit(key[end])) end += 1;
        if (end == start or end >= key.len or key[start] == '0') return error.InvalidSnapshot;
        switch (key[end]) {
            ':' => {},
            '!' => if (key[0] != 0xff or key.len != end + 1) return error.InvalidSnapshot,
            ' ' => if (key[0] != 0xfe or std.mem.findScalar(u8, key[end..], ':') == null) return error.InvalidSnapshot,
            else => return error.InvalidSnapshot,
        }
        try validateText(key[end + 1 ..]);
        const id = std.fmt.parseInt(u64, key[start..end], 10) catch return error.InvalidSnapshot;
        if (id > vm.symbol_counter or (try f.symbols.getOrPut(scratch, id)).found_existing) return error.InvalidSnapshot;
        if (id <= f.first_symbol) return vm.heap.symbols.get(key) orelse error.InvalidSnapshot;
        return vm.heap.string(key, true);
    }

    fn native(f: *Fresh, vm: *VM, r: *Reader, p: *const Programs) Error!V {
        const id = try r.int(u16);
        const family = try r.read(mem.Family);
        const name = try r.bytes();
        const constructible = try r.read(bool);
        const module = try p.getModule(r);
        if (id != 0) {
            if (id > f.natives.items.len or module != null) return error.InvalidSnapshot;
            const obj = f.natives.items[id - 1] orelse return error.InvalidSnapshot;
            const n = obj.data.native;
            if (n.builtin_id != id or n.family != family or !eq(n.name, name) or n.constructible != constructible) return error.SnapshotIncompatible;
            f.natives.items[id - 1] = null;
            return obj.valueOf();
        }
        if (!dynamicNative(family) or (module != null and family != .module_handler)) return error.InvalidSnapshot;
        try validateText(name);
        return vm.heap.nativeFunction(V.nil, .{
            .family = family,
            .name = try vm.storage.allocator().dupe(u8, name),
            .constructible = constructible,
            .module = module,
        }, null);
    }
};

pub fn validateText(s: Name) Error!void {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return error.InvalidSnapshot;
        if (n > 3 or n > s.len - i) return error.InvalidSnapshot;
        _ = std.unicode.wtf8Decode(s[i..][0..n]) catch return error.InvalidSnapshot;
        i += n;
    }
}

fn bigInt(vm: *VM, r: *Reader) Error!V {
    const positive = try r.read(bool);
    const count = try r.count(8);
    if (count == 0 or count > 16 * 1024 * 1024 / 64) return error.InvalidSnapshot;
    var small: [5]usize = undefined;
    const limbs = if (count <= small.len) small[0..count] else blk: {
        try vm.heap.checkGrowth(count * @sizeOf(usize));
        break :blk try vm.a.alloc(usize, count);
    };
    errdefer if (count > small.len) vm.a.free(limbs);
    for (limbs) |*limb| limb.* = try r.read(usize);
    if (limbs[count - 1] == 0 and (!positive or count > 1)) return error.InvalidSnapshot;
    if (count <= small.len) return vm.heap.smallBigint(.{ .positive = positive, .limbs = limbs });
    var n = std.math.big.int.Managed{ .allocator = vm.a, .limbs = limbs, .metadata = 1 };
    n.setMetadata(positive, count);
    return vm.heap.bigint(n);
}

fn makeBuffer(vm: *VM, r: *Reader) Error!V {
    const max = try r.read(usize);
    const resizable = try r.read(bool);
    const detached = try r.read(bool);
    const immutable = try r.read(bool);
    const data = try r.bytes();
    if (max > @import("../byte_storage.zig").limit or data.len > max or (detached and (immutable or data.len != 0)) or
        (!detached and !resizable and data.len != max)) return error.InvalidSnapshot;
    const v = try buffers.privateBuffer(vm, data.len, if (resizable) max else null) orelse return error.OutOfMemory;
    const buf = Object.from(v).data.buffer;
    @memcpy(buf.bytes, data);
    buf.maximum = max;
    buf.detached = detached;
    buf.immutable = immutable;
    return v;
}

fn allocate(vm: *VM, r: *Reader, p: *const Programs, fresh: *Fresh) Error!V {
    switch (try r.read(Kind)) {
        .literal => {
            const code = try p.get(r);
            const v = code.constants[try r.id(code.constants.len)];
            if (!v.isString()) return error.InvalidSnapshot;
            return v;
        },
        // Flat roots can follow their views in breadth-first order.
        .substring => return V.empty,
        .string => {
            const s = try r.bytes();
            try validateText(s);
            return fresh.strings.get(s) orelse try vm.str(s);
        },
        .symbol => return fresh.symbol(vm, p.scratch, try r.bytes()),
        .bigint => return bigInt(vm, r),
        .cell => return vm.heap.cell(V.undef),
        .object => {},
    }
    const kind = try r.read(mem.DataKind);
    const data: mem.Data = switch (kind) {
        .ordinary => {
            if (fresh.ordinary.pop()) |obj| return obj.valueOf();
            return vm.heap.plain(V.nil, .ordinary);
        },
        inline .array, .arguments, .eval_env, .error_object, .raw_json, .callsite, .realm_api => |k| @unionInit(mem.Data, @tagName(k), {}),
        inline .map, .set, .weak_map, .weak_set => |k| @unionInit(mem.Data, @tagName(k), .empty),
        .native => return fresh.native(vm, r, p),
        .function => {
            const code = try p.get(r);
            const n = try r.count(8);
            const expected = if (code.eval_mode and code.owner.?.eval_site != null) code.owner.?.eval_site.?.bindings.len else code.captures.len;
            if (n != expected) return error.InvalidSnapshot;
            return vm.heap.function(V.nil, .{ .code = code, .captures = &.{} }, n);
        },
        .generator => .{ .generator = .{ .callee = V.undef, .async_fn = false, .args = &.{}, .registers = &.{} } },
        .regexp => {
            const source = try r.bytes();
            const flags = try r.bytes();
            try validateText(source);
            try validateText(flags);
            return @import("../regexp.zig").dynamic(vm, source, flags, V.nil);
        },
        .buffer => return makeBuffer(vm, r),
        .view => .{ .view = .{ .buffer = V.undef, .kind = .data, .offset = 0, .fixed = null } },
        .namespace => .{ .namespace = .{ .module = try p.getModule(r) orelse return error.InvalidSnapshot, .deferred = try r.read(bool) } },
        .wasm_tag => {
            const tag = fresh.js_tag orelse return error.InvalidSnapshot;
            if (!tag.isObject() or Object.from(tag).data != .wasm_tag) return error.InvalidSnapshot;
            fresh.js_tag = null;
            return tag;
        },
        .intl => .{ .intl = .{ .kind = .Locale } },
        .temporal => {
            var t = temporal.Record{ .kind = .Now };
            inline for (temporal_fields) |field| @field(t, field) = try r.read(@FieldType(temporal.Record, field));
            const zone = try r.bytes();
            for (t.duration.fields) |n| if (n == std.math.minInt(i128)) return error.InvalidSnapshot;
            if (!t.valid() or zone.len > 256) return error.InvalidSnapshot;
            t.tz = try @import("../temporal_zone.zig").find(vm, zone);
            return t.create(vm);
        },
        .iterator => .{ .iterator = .{ .kind = .values, .target = V.undef } },
        .helper => .{ .helper = .{ .kind = .map } },
        .async_array => .{ .async_array = .{ .output = V.undef, .mapper = V.undef, .receiver = V.undef } },
        .resources => .{ .resources = .{ .async_stack = false } },
        .weak_ref => .{ .weak_ref = V.undef },
        .registry => .{ .registry = .{ .callback = V.undef } },
        .bound => .{ .bound = .{ .target = V.undef, .receiver = V.undef } },
        .boxed => .{ .boxed = V.undef },
        .date => .{ .date = 0 },
        .async_hook => .{ .async_hook = .{ .order = 0 } },
        .promise => .{ .promise = .{} },
        .capability => .{ .capability = .{} },
        .proxy => .{ .proxy = .{ .target = V.undef, .handler = V.undef } },
        else => return error.InvalidSnapshot,
    };
    return vm.heap.object(V.nil, data);
}

pub fn is(v: V, kind: mem.DataKind) bool {
    return v.isObject() and Object.from(v).data == kind;
}

pub fn resultSlot(v: V) bool {
    return v.is(V.undef) or is(v, .promise) or is(v, .capability);
}

fn loadView(obj: *Object, r: *Reader) Error!void {
    const view = obj.data.view;
    view.* = .{ .buffer = try r.value(), .kind = try r.read(mem.Element), .offset = try r.read(usize), .fixed = try r.read(?usize) };
    if (!buffers.isBuffer(view.buffer)) return error.InvalidSnapshot;
    const buf = view.backing();
    const width = view.kind.size();
    if (view.offset > buf.maximum or view.offset % width != 0) return error.InvalidSnapshot;
    if (view.fixed) |len| {
        if (len % width != 0 or len > buf.maximum - view.offset) return error.InvalidSnapshot;
    } else if (!buf.resizable) return error.InvalidSnapshot;
    obj.refreshView();
}

fn loadGenerator(vm: *VM, g: *mem.Suspension, r: *Reader) Error!void {
    inline for (generator_fields) |field| @field(g, field) = try r.read(@FieldType(mem.Suspension, field));
    g.args = try r.values(vm.heap.payloadAllocator());
    g.registers = try r.values(vm.heap.payloadAllocator());
    if (g.state == .running or (!g.promise.is(V.undef) and !is(g.promise, .promise))) return error.InvalidSnapshot;
    if (g.state == .done) {
        if (g.args.len != 0 or g.registers.len != 0 or (!g.callee.is(V.undef) and !is(g.callee, .function))) return error.InvalidSnapshot;
        return;
    }
    if (!is(g.callee, .function)) return error.InvalidSnapshot;
    const code = Object.from(g.callee).data.function.code;
    if (code.async_fn != g.async_fn or code.regs != g.registers.len or g.pc == 0 or g.pc >= code.insts.len) return error.InvalidSnapshot;
    const pause = code.insts[g.pc - 1];
    if (g.state == .start) {
        if (pause.op != .generator_start or (!code.generator and code.kind != .module)) return error.InvalidSnapshot;
    } else if ((pause.op != .yield and pause.op != .await_value) or pause.a != g.resume_reg or g.resume_reg >= code.regs) return error.InvalidSnapshot;
}

fn loadItems(vm: *VM, obj: *Object, r: *Reader) Error!void {
    const heap = &vm.heap;
    const n = try r.count(8);
    if (obj.elementStorage() == .dynamic) obj.itemList().deinit(heap.payloadAllocator());
    obj.itemList().* = .empty;
    if (obj.data == .array) obj.data.array.elements = .dynamic;
    switch (obj.data) {
        .map, .set, .weak_map, .weak_set => {
            if (n % 2 != 0) return error.InvalidSnapshot;
            // Keep tombstones. A live iterator still refers to positions
            // in this vector. Rebuild the hash index using the new keys.
            const table = obj.collection();
            try obj.itemList().ensureTotalCapacityPrecise(heap.payloadAllocator(), n);
            for (0..n / 2) |_| {
                const key = try r.value();
                const value = try r.value();
                if (key.is(V.empty)) {
                    if (!value.is(V.empty)) return error.InvalidSnapshot;
                    obj.itemList().appendSliceAssumeCapacity(&.{ key, value });
                } else {
                    if ((obj.data == .weak_map or obj.data == .weak_set) and !key.isObject() and key.tag() != .symbol) return error.InvalidSnapshot;
                    if (table.get(obj.itemSlice(), key) != null) return error.InvalidSnapshot;
                    try table.put(heap, obj, key, value);
                }
            }
            return;
        },
        .array => {
            // Short arrays can keep their mutable slots in the object.
            if (n <= @import("../shapes.zig").inline_count) {
                var items: [@import("../shapes.zig").inline_count]V = undefined;
                for (items[0..n]) |*v| v.* = try r.value();
                const length = obj.indexedLength();
                try obj.initElements(heap, items[0..n], n, null);
                obj.data.array.length = length;
                return;
            }
        },
        .promise => if (n % 4 != 0) return error.InvalidSnapshot,
        .registry, .function => if (n % 3 != 0) return error.InvalidSnapshot,
        else => {},
    }
    try obj.itemList().ensureTotalCapacityPrecise(heap.payloadAllocator(), n);
    for (0..n) |_| obj.itemList().appendAssumeCapacity(try r.value());
}

fn sameKeys(obj: *Object, original: Reader, n: usize) Error!bool {
    if (obj.props.count() != n) return false;
    var r = original;
    for (obj.props.keys()) |key| {
        if (!eq(try r.bytes(), key) or (obj.props.descriptorPtr(key) == null and obj.props.callable() == null)) return false;
        const desc = try r.read(mem.Descriptor);
        if (obj.props.callable() != null and !obj.props.replace(key, desc)) return false;
    }
    return true;
}

fn loadProperties(vm: *VM, obj: *Object, r: *Reader) Error!void {
    const n = try r.count(45);
    // Seed inline callable descriptors. The key check below falls back
    // to ordinary storage if the function's properties have been edited.
    if (obj.props.count() == 0) {
        if (obj.data == .native and n == 2) obj.initNativeProperties(V.undef, 0);
        if (obj.data == .function and (n == 2 or n == 3 or n == 5))
            obj.initFunctionProperties(V.undef, if (n == 2) V.undef else V.nil, n == 5);
    }
    const reuse = obj.props.count() != 0 and try sameKeys(obj, r.*, n);
    if (!reuse and obj.props.count() != 0) obj.resetProperties(&vm.heap);
    for (0..n) |_| {
        const key = try r.bytes();
        const desc = try r.read(mem.Descriptor);
        if (!desc.symbol.is(V.undef)) {
            if (desc.symbol.tag() != .symbol or !eq(desc.symbol.bytes(), key)) return error.InvalidSnapshot;
        } else if (key.len == 0 or key[0] < 0xfe) try validateText(key);
        if (reuse) {
            if (!obj.props.replace(key, desc)) return error.InvalidSnapshot;
        } else {
            if (obj.props.contains(key)) return error.InvalidSnapshot;
            try obj.put(vm.a, key, desc);
        }
    }
}

fn fill(vm: *VM, value: V, r: *Reader) Error!void {
    if (value.tag() == .cell) {
        vm.heap.setCell(value, try r.value());
        return;
    }
    if (!value.isObject()) return;
    const obj = Object.from(value);
    switch (obj.data) {
        .native => |n| n.data = try r.value(),
        .function => |f| {
            for (f.context.captures) |*capture| {
                capture.* = try r.value();
                if (capture.tag() != .cell) return error.InvalidSnapshot;
            }
            inline for (closure_fields) |field| @field(f.context, field) = try r.value();
        },
        .generator => |g| try loadGenerator(vm, g, r),
        .intl => |s| try locale.load(vm, r, s),
        .regexp => |re| re.legacy = try r.read(bool),
        .buffer => |buf| buf.detach_key = try r.value(),
        .view => try loadView(obj, r),
        inline .iterator, .helper, .async_array => |payload| payload.* = try r.read(@TypeOf(payload.*)),
        inline .resources, .weak_ref, .registry, .bound, .boxed, .date, .async_hook, .proxy => |*payload| payload.* = try r.read(@TypeOf(payload.*)),
        inline .promise, .capability => |payload| payload.* = try r.read(@TypeOf(payload.*)),
        else => {},
    }
    obj.proto = try r.value();
    if (!obj.proto.is(V.nil) and !obj.proto.isObject()) return error.InvalidSnapshot;
    obj.flags.extensible = try r.read(bool);
    obj.flags.html_dda = try r.read(bool);
    obj.array_flags = try readFlags(r);
    obj.array_flags.store_barrier = obj.array_flags.frozen;
    const length = try r.int(u32);
    switch (obj.data) {
        .array => obj.data.array.length = length,
        .arguments => obj.data.arguments = length,
        else => if (length != 0) return error.InvalidSnapshot,
    }
    try loadItems(vm, obj, r);
    try loadProperties(vm, obj, r);
    obj.header.revision = 0;
}

fn validateNative(obj: *Object) Error!void {
    const n = obj.data.native;
    if (n.builtin_id != 0) return;
    switch (n.family) {
        .promise_resolver => {
            if (!is(n.data, .array)) return error.InvalidSnapshot;
            const slots = Object.from(n.data).itemSlice();
            if (slots.len != 1 or (!slots[0].is(V.undef) and !is(slots[0], .promise))) return error.InvalidSnapshot;
        },
        .promise_executor => if (!is(n.data, .capability)) return error.InvalidSnapshot,
        .intl_bound => if (!is(n.data, .intl)) return error.InvalidSnapshot,
        .proxy_static => if (!is(n.data, .proxy)) return error.InvalidSnapshot,
        .async_resume => if (!is(n.data, .generator)) return error.InvalidSnapshot,
        .async_array => if (!is(n.data, .async_array)) return error.InvalidSnapshot,
        .promise_handler => {
            if (eq(n.name, "iteratorResult") or eq(n.name, "missingThrow") or eq(n.name, "rejectIterator")) return;
            if (!is(n.data, .array)) return error.InvalidSnapshot;
            const slots = Object.from(n.data).itemSlice();
            if (eq(n.name, "finallyFulfill") or eq(n.name, "finallyReject") or eq(n.name, "restore")) {
                if (slots.len != 2) return error.InvalidSnapshot;
            } else {
                if (!eq(n.name, "fulfillElement") and !eq(n.name, "rejectElement")) return error.InvalidSnapshot;
                if (slots.len != 3 or !is(slots[0], .array)) return error.InvalidSnapshot;
                const state = Object.from(slots[0]).itemSlice();
                if (state.len < 4 or !state[1].isObject() or !state[3].isString()) return error.InvalidSnapshot;
                if (slots[1].isNumber()) {
                    const index = slots[1].asNum();
                    if (!(index >= 0 and index < @as(f64, @floatFromInt(Object.from(state[1]).itemSlice().len))) or @trunc(index) != index) return error.InvalidSnapshot;
                } else if (!slots[1].isString() and slots[1].tag() != .symbol) return error.InvalidSnapshot;
            }
        },
        else => {},
    }
}

fn nextLink(obj: *Object, comptime prototypes: bool) V {
    if (prototypes) return obj.proto;
    return switch (obj.data) {
        .bound => |b| b.target,
        .proxy => |p| p.target,
        else => V.nil,
    };
}

// During loading no code is running or watching revisions. Use the fresh
// revision word for two linear-time cycle checks, then clear it.
fn validateChains(nodes: []const V, comptime prototypes: bool) Error!void {
    for (nodes) |node| {
        var v = node;
        while (v.isObject()) {
            const obj = Object.from(v);
            if (obj.header.revision == 2) break;
            if (obj.header.revision != 0) return error.InvalidSnapshot;
            obj.header.revision = 1;
            v = nextLink(obj, prototypes);
        }
        v = node;
        while (v.isObject()) {
            const obj = Object.from(v);
            if (obj.header.revision != 1) break;
            obj.header.revision = 2;
            v = nextLink(obj, prototypes);
        }
    }
    for (nodes) |node| if (node.isObject()) {
        Object.from(node).header.revision = 0;
    };
}

fn validateObject(obj: *Object) Error!void {
    const items = obj.itemSlice();
    switch (obj.data) {
        .native => try validateNative(obj),
        .intl => try locale.validate(obj),
        .callsite => if (!Site.validSlots(items)) return error.InvalidSnapshot,
        .error_object => if (items.len > 1) {
            if ((items.len - 2) % Site.width != 0 or !items[0].isString() or !items[1].isSmallInteger() or
                items[1].asNum() < 0 or items[1].asNum() > @as(f64, @floatFromInt(items[0].bytes().len))) return error.InvalidSnapshot;
            var i: usize = 2;
            while (i < items.len) : (i += Site.width) if (!Site.validSlots(items[i..][0..Site.width])) return error.InvalidSnapshot;
        },
        .promise => |promise| {
            if (promise.state != .pending and items.len != 0) return error.InvalidSnapshot;
            var i: usize = 2;
            while (i < items.len) : (i += 4) if (!resultSlot(items[i])) return error.InvalidSnapshot;
        },
        .generator => {
            if (items.len % 3 != 0) return error.InvalidSnapshot;
            var i: usize = 0;
            while (i < items.len) : (i += 3) {
                if (!items[i].isString() or !is(items[i + 2], .promise)) return error.InvalidSnapshot;
            }
        },
        .arguments => for (items) |v| {
            if (!v.is(V.undef) and v.tag() != .cell) return error.InvalidSnapshot;
        },
        .proxy => |proxy| if (!proxy.target.isObject() or (!proxy.handler.isObject() and !proxy.handler.is(V.nil))) return error.InvalidSnapshot,
        .bound => |bound| if (!bound.target.isObject()) return error.InvalidSnapshot,
        .iterator => |it| if (!it.done) switch (it.kind) {
            .map_keys, .map_values, .map_entries => if (!is(it.target, .map)) return error.InvalidSnapshot,
            .set_values, .set_entries => if (!is(it.target, .set)) return error.InvalidSnapshot,
            .string => if (!it.target.isString()) return error.InvalidSnapshot,
            else => {},
        },
        .realm_api => if (items.len != 1 or items[0].tag() != .cell) return error.InvalidSnapshot,
        .helper => |helper| if (helper.running) return error.InvalidSnapshot,
        .async_array => |state| if (!is(state.output, .promise)) return error.InvalidSnapshot,
        .async_hook => if (items.len != 4) return error.InvalidSnapshot,
        .weak_ref => |v| if (!v.is(V.undef) and !v.isObject() and v.tag() != .symbol) return error.InvalidSnapshot,
        .array => if (obj.indexedLength() < items.len) return error.InvalidSnapshot,
        .boxed => |v| if (v.isObject() or v.nullish() or v.tag() == .cell or v.is(V.empty)) return error.InvalidSnapshot,
        else => {},
    }
}

pub fn load(vm: *VM, r: *Reader, programs: *const Programs, fresh: *Fresh) Error![]const V {
    const count = try r.count(9);
    if (count > fmt.max_records) return error.SnapshotTooLarge;
    const scratch = programs.scratch;
    const nodes = try scratch.alloc(V, count);
    const tails = try scratch.alloc(Name, count);
    for (nodes, tails) |*node, *tail| {
        var record = Reader{ .data = try r.bytes() };
        node.* = try allocate(vm, &record, programs, fresh);
        tail.* = record.data[record.pos..];
    }
    try r.done();
    for (nodes, tails) |*node, *tail| {
        if (!node.is(V.empty)) continue;
        var record = Reader{ .data = tail.*, .nodes = nodes };
        const v = try record.value();
        if (!v.isString()) return error.InvalidSnapshot;
        const root = v.ptr(val.String);
        if (root.header.kind == .substring) return error.InvalidSnapshot;
        const start = try record.read(usize);
        const len = try record.read(usize);
        if (start > root.length or len > root.length - start) return error.InvalidSnapshot;
        try record.done();
        node.* = try vm.heap.substring(root, start, start + len);
        tail.* = "";
    }
    vm.realm.protectors = null;
    defer vm.realm.protectors = vm.protectors;
    for (nodes, tails) |value, data| {
        var record = Reader{ .data = data, .nodes = nodes };
        try fill(vm, value, &record);
        try record.done();
    }
    try validateChains(nodes, true);
    try validateChains(nodes, false);
    for (nodes) |value| if (value.isObject()) try validateObject(Object.from(value));
    return nodes;
}
