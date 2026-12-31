//! Guarded calls to native builtins. Each site remembers a weak identity,
//! never the result of a property lookup. This also covers extracted methods
//! and invalidates on a replacement, an accessor, or a realm transition.
const std = @import("std");
const bc = @import("bytecode.zig");
const mem = @import("heap.zig");
const rt = @import("vm.zig");
const jit = @import("jit.zig");
const arrays = @import("arrays.zig");
const iterator = @import("iterator.zig");
const strings = @import("strings.zig");
const String = @import("value.zig").String;
const tables = @import("collections.zig");
const eq = @import("text.zig").eq;
const V = bc.Value;
const Object = mem.Object;
const Kind = bc.Intrinsic;

fn classify(f: *rt.Frame, site: *const bc.Inst, n: *const mem.Native, info: *bc.Inst.Builtin) Kind {
    const name = n.name;
    if (n.family == .math) {
        if (site.e == 1 and eq(name, "sumPrecise")) return .sum_precise;
        const op = @import("math_ops.zig").Operation.lookup(name) orelse return .unsupported;
        if (op.arity() != site.e) return .unsupported;
        info.math_op = op;
        return .math;
    }
    if (n.family == .intl_bound and site.e >= 2 and Object.from(n.data).data.intl.kind == .Collator)
        return .collator_compare;
    if (n.family == .constructor and eq(name, "BigInt") and site.e >= 1) return .to_bigint;
    if (n.family == .constructor and site.e == 1 and eq(name, "String")) return .string_call;
    if (n.family == .constructor and site.e == 1 and eq(name, "Number")) return .number_call;
    if (n.family == .constructor and site.e == 1 and eq(name, "Boolean")) return .boolean_call;
    if (n.family == .global and site.e == 1 and eq(name, "queueMicrotask")) return .queue_microtask;
    if (n.family == .array_static and eq(name, "isArray")) return .is_array;
    if (n.family == .object_static and eq(name, "hasOwn") and site.e >= 2) return .has_own;
    if (n.family == .object_static and eq(name, "assign") and site.e == 2) return .object_assign;
    if (n.family == .object_static and site.e == 1) {
        if (eq(name, "keys")) return .object_keys;
        if (eq(name, "freeze")) return .object_freeze;
        if (eq(name, "seal")) return .object_seal;
    }
    if (site.c == bc.none) return .unsupported;
    if (n.family == .function and site.e == 1 and eq(name, "bind")) return .function_bind;
    if (n.family == .string and site.e == 2 and eq(name, "replace")) {
        // String searches can still use the native tail transfer in
        // an inlined wrapper. Only train this stub for RegExp searches.
        const search = f.registers[site.d];
        if (search.isObject() and Object.from(search).data == .regexp) return .string_replace;
    }
    switch (n.family) {
        .fast_api => return @import("fast_api.zig").classify(f, site, n),
        .array_static => if (eq(name, "from")) return .array_from,
        .data_view => {
            if (!n.data.isNumber() or name.len < 4 or name[3] == ' ') return .unsupported;
            const write = name[0] == 's';
            if (site.e < (if (write) @as(u32, 2) else 1)) return .unsupported;
            info.element = @fromBackingInt(@as(u8, @intFromFloat(n.data.asNum())));
            return if (write) .data_set else .data_get;
        },
        .object => if (eq(name, "hasOwnProperty")) return .own_method,
        .function => if (eq(name, "call")) {
            const target = f.registers[site.c];
            if (site.e == 1 and target.is(f.vm.realm.array_values)) {
                info.via_call = true;
                return .array_values;
            }
            if (site.e > 1) {
                if (@import("jit_math_call.zig").classify(f.vm, target, site.e - 1)) |op| {
                    info.math_op = op;
                    return .math_call;
                }
            }
            if (site.e >= 2 and ownMethod(f.vm, target)) return .own_call;
            if (site.e >= 1) {
                if (@import("jit_search.zig").method(f.vm, target)) |kind| {
                    info.via_call = true;
                    return kind;
                }
            }
            if (target.isObject() and Object.from(target).functionCode() != null) return .function_call;
        },
        .promise_static => if (eq(name, "resolve")) return .promise_resolve,
        .promise => if (eq(name, "then")) return .promise_then,
        .regexp => {
            if (eq(name, "test")) return .regexp_test;
            if (eq(name, "exec")) return .regexp_exec;
        },
        .json => if (site.e == 1) {
            if (eq(name, "parse")) return .json_parse;
            if (eq(name, "stringify")) return .json_stringify;
        },
        .collection => {
            if (n.data.is(V.int(@backingInt(rt.Proto.map)))) {
                if (eq(name, "get")) return .map_get;
                if (eq(name, "has")) return .map_has;
                if (eq(name, "delete")) return .map_delete;
                if (eq(name, "set")) return .map_set;
            } else if (n.data.is(V.int(@backingInt(rt.Proto.set)))) {
                if (eq(name, "has")) return .set_has;
                if (eq(name, "delete")) return .set_delete;
                if (eq(name, "add")) return .set_add;
            }
        },
        .typed_array => if (eq(name, "slice") and site.e <= 2) return .typed_slice,
        .array => {
            if (site.e == 0 and eq(name, "values")) return .array_values;
            if (eq(name, "concat")) return .array_concat;
            if (eq(name, "slice")) return .array_slice;
            if (eq(name, "includes")) return .array_includes;
            if (eq(name, "indexOf")) return .array_index_of;
            if (eq(name, "lastIndexOf")) return .array_last_index_of;
            if (@import("jit_array_math.zig").classify(f, site, n, info)) |kind| return kind;
            if (eq(name, "forEach") and site.e == 1 and @import("jit_array_callback.zig").canIterate(f.registers[site.c], f.registers[site.d])) return .array_for_each;
            if (eq(name, "sort") and site.e != 0 and arrays.canSortPacked(f.registers[site.c], f.registers[site.d])) return .array_sort;
            if (eq(name, "push")) return .push;
            if (eq(name, "pop")) return .pop;
            if (@import("array_move.zig").classify(name)) |kind| return kind;
        },
        .string => inline for ([_]Kind{
            .charAt,     .at,        .charCodeAt, .codePointAt, .localeCompare,
            .slice,      .substring, .substr,     .indexOf,     .lastIndexOf,
            .startsWith, .endsWith,  .includes,   .trim,        .trimStart,
            .trimEnd,
        }) |kind| {
            if (eq(name, @tagName(kind))) return kind;
        },
        else => {},
    }
    return .unsupported;
}

pub fn observe(f: *rt.Frame, site: *bc.Inst, callee: *Object) void {
    if (site.op != .call or site.builtinCall().intrinsic != .unobserved or callee.realm != f.vm.realm) return;
    if (callee.data == .bound) {
        // Record the identity of the native target. A loop can bind the
        // same method to a different iterator on every trip.
        const target = Object.from(callee.data.bound.target);
        if (target.realm == f.vm.realm and target.data == .native and target.data.native.family == .iterator and
            target.data.native.data.is(f.vm.proto(.array_iterator)) and eq(target.data.native.name, "next"))
        {
            const revision = f.vm.heap.revision(target) orelse return;
            site.record(.builtin, .{ .intrinsic = .bound_next, .revision = revision });
            if (f.optimized) f.code.tiering.invalidated = true;
            return;
        }
        return @import("jit_math_call.zig").observeBound(f, site, callee);
    }
    if (callee.data != .native) return;
    @import("jit_bound.zig").observe(f, site, callee.data.native);
    var info = bc.Inst.Builtin{};
    info.intrinsic = classify(f, site, callee.data.native, &info);
    if (info.intrinsic != .unsupported) info.revision = f.vm.heap.revision(callee) orelse return;
    site.record(.builtin, info);
    if (info.intrinsic == .unsupported) return;
    if (info.intrinsic.stringSearch()) @import("jit_search.zig").observe(f, site);
    if (info.intrinsic == .math) observeMath(f, site);
    if (info.intrinsic == .math_call or info.intrinsic == .own_call) {
        // classify verified the live receiver and arity. Keep the
        // target identity separate from Function.prototype.call.
        if (f.code.owner) |unit| {
            const target = Object.from(f.registers[site.c]);
            unit.rememberPartner(f.vm, site, f.vm.heap.revision(target) orelse 0);
        }
    }
    if (info.intrinsic == .function_call) observeForward(f, site);
    if (info.intrinsic == .push and site.e > 0 and site.e <= max_push and site.feedback == .cold) observePush(f, site);
    if (f.optimized) f.code.tiering.invalidated = true;
}

/// Profile the JS function which receives the forwarded arguments. Only
/// code identities are retained. Closures, their lexical state and the
/// actual receiver remain runtime operands even at monomorphic sites.
pub fn observeForward(f: *rt.Frame, site: *bc.Inst) void {
    const builtin = f.registers[site.b];
    if (!builtin.isObject() or Object.from(builtin).header.revision != site.builtinCall().revision or
        Object.from(builtin).realm != f.vm.realm) return;
    const target = f.registers[site.c];
    if (!target.isObject() or Object.from(target).realm != f.vm.realm) return;
    const code = Object.from(target).functionCode() orelse return;
    const unit = f.code.owner orelse return;
    code.prepare(f.vm) catch return;
    if (code.owner == unit) _ = unit.rememberTarget(f.vm, site, code);
}

/// Initially emit a straight numeric call. Widen once when an argument
/// needs ToNumber so that repeated primitive conversions stay in the JIT.
pub fn observeMath(f: *rt.Frame, site: *bc.Inst) void {
    if (site.feedback == .generic) return;
    const target = f.registers[site.b];
    if (!target.isObject() or Object.from(target).header.revision != site.builtinCall().revision) return;
    for (f.registers[site.d..][0..site.e]) |v| {
        if (v.isNumber()) continue;
        site.feedback = .generic;
        if (f.optimized) f.code.tiering.invalidated = true;
        return;
    }
    site.feedback = .number;
}

pub const max_push = 8;

pub fn observePush(f: *rt.Frame, site: *bc.Inst) void {
    const receiver = f.registers[site.c];
    site.feedback = .generic;
    if (!receiver.isObject() or Object.from(receiver).data != .array) return;
    for (f.registers[site.d..][0..site.e]) |v| if (!v.isNumber()) return;
    site.feedback = .number;
}

pub fn canInlineArray(ins: bc.Inst) bool {
    const call = ins.builtinCall();
    return switch (call.intrinsic) {
        .pop => call.revision != 0 and ins.c != bc.none and ins.e == 0,
        .is_array => call.revision != 0 and ins.d != bc.none and ins.e == 1,
        .push => ins.feedback == .generic and ins.c != bc.none and ins.d != bc.none and
            ins.e > 0 and ins.e <= max_push,
        else => false,
    };
}

// Guard the original builtin and its realm first. Push and pop also check
// the receiver and all affected slots before the first write. A miss can
// retry the entire operation, including proxy traps, in the builtin stub.
pub fn arrayCall(as: anytype, ins: bc.Inst, pc: bc.Index, stub_fn: jit.Stub) !void {
    var guards: [4]u32 = undefined;
    var failed: std.ArrayList(u32) = .empty;
    defer failed.deinit(as.allocator);
    const guard_count = try as.planGuards(ins, true, &guards);
    try as.builtinRealm(&failed);
    switch (ins.builtinCall().intrinsic) {
        .pop => try as.popPacked(.{ .input = ins.c }, &failed),
        .is_array => try failed.append(as.allocator, try as.ssaIsArray(.{ .input = ins.d })),
        .push => try as.pushSpare(.{ .input = ins.c }, .{ .input = ins.d }, false, &failed, @intCast(ins.e)),
        else => unreachable,
    }
    try as.store(ins.a);
    if (as.hooks.inline_counters) try as.nestedHits(1, 0);
    const end = try as.decisionJump();
    for (guards[0..guard_count]) |offset| as.resolveCall(offset);
    for (failed.items) |offset| as.resolveCall(offset);
    try as.guardedBuiltin(stub_fn, pc);
    as.resolveCall(end);
}

// A numeric append cannot introduce pointers into a previously clean
// array. Validate *all* inputs before allowing the first element write.
pub fn numericPush(as: anytype, ins: bc.Inst, pc: bc.Index, known: []const bool, push_stub: jit.Stub) !void {
    var guards: [max_push]u32 = undefined;
    var count: usize = 0;
    for (0..ins.e) |i| {
        const r = ins.d + @as(bc.Index, @intCast(i));
        if (known[r]) continue;
        guards[count] = try as.guard(r);
        count += 1;
    }
    try as.guardedBuiltin(push_stub, pc);
    if (count != 0) try as.cold.add(as, guards[0..count], ins.op, pc, .{ .builtin = as.hooks.deopt });
}

fn ownMethod(vm: *rt.Engine, method: V) bool {
    if (!method.isObject()) return false;
    const obj = Object.from(method);
    return obj.realm == vm.realm and obj.data == .native and
        obj.data.native.family == .object and eq(obj.data.native.name, "hasOwnProperty");
}

// These receivers report own names directly from their property tables.
// Skip keys with observable coercion and all exotic descriptor lookups.
fn hasOwn(vm: *rt.Engine, value: V, key: V) ?V {
    if (!value.isObject() or @import("objects.zig").restricted(vm, value)) return null;
    const obj = Object.from(value);
    if (obj.data == .array and key.isNumber()) {
        const n = key.asNum();
        if (n < 0 or n >= 4294967295.0 or !(n == @trunc(n))) return null;
        const i: u32 = @intFromFloat(n);
        if (i < obj.itemSlice().len and !obj.itemSlice()[i].is(V.empty)) return V.yes;
        if (obj.array_flags.sparse_indices) return null;
        return V.no;
    }
    if (!key.isString() and key.tag() != .symbol) return null;
    const bytes = key.bytes();
    if (!namedTable(obj, bytes)) return null;
    if (obj.data == .array and eq(bytes, "length")) return V.yes;
    if (obj.data == .ordinary and obj.shape > @import("shapes.zig").array and key.isString())
        return V.boolean(@import("property_cache.zig").ownSlot(&vm.heap, obj, key) != null);
    return V.boolean(obj.props.contains(bytes));
}

fn namedTable(obj: *const Object, bytes: []const u8) bool {
    return switch (obj.data) {
        .ordinary, .function, .native, .bound, .arguments, .regexp, .date, .map, .set, .error_object => true,
        .array => bytes.len == 0 or !std.ascii.isDigit(bytes[0]),
        else => false,
    };
}

/// The in operator can walk ordinary property tables without
/// calling getters. A proxy anywhere in the chain, key conversion
/// or an invalid receiver resumes at the original instruction.
pub const Membership = struct {
    const Source = @import("jit_resume.zig").Source;
    receiver: Source,
    key: Source,

    pub fn observe(value: V, key: V) bc.Feedback {
        if (!value.isObject() or (!key.isString() and key.tag() != .symbol)) return .generic;
        return if (namedTable(Object.from(value), key.bytes())) .named_membership else .generic;
    }

    pub fn run(f: *rt.Frame, plan: *const Membership, spills: [*]const V) callconv(.c) u64 {
        var value = plan.receiver.read(f, spills);
        const key = plan.key.read(f, spills);
        if (!key.isString() and key.tag() != .symbol) return V.empty.bits;
        if (@import("objects.zig").private(key.bytes())) return V.empty.bits;
        for (0..8) |_| {
            const found = hasOwn(f.vm, value, key) orelse return V.empty.bits;
            if (found.is(V.yes)) return V.yes.bits;
            value = Object.from(value).proto;
            if (value.is(V.nil)) return V.no.bits;
        }
        return V.empty.bits;
    }
};

/// These checks can only inspect internal data. Proxy handling,
/// conversions and invalid receivers must run in the real JS frame.
fn read(vm: *rt.Engine, kind: Kind, recv: V, first: V, second: V) ?V {
    switch (kind) {
        .sum_precise => return @import("sum.zig").guarded(vm, first),
        .is_array => {
            if (!first.isObject()) return V.no;
            const obj = Object.from(first);
            if (obj.data == .proxy) return null;
            return V.boolean(obj.data == .array);
        },
        inline .indexOf, .lastIndexOf, .startsWith, .endsWith, .includes => |op| return @import("jit_search.zig").read(op, recv, first, second),
        inline .charCodeAt, .codePointAt => |op| {
            // Neither operation produces a heap string. The number
            // guard rules out ToPrimitive and its possible side effects.
            if (!recv.isString() or !first.isNumber()) return null;
            return strings.characterCode(vm, recv.ptr(String), first.asNum(), op == .codePointAt);
        },
        .own_method => return hasOwn(vm, recv, first),
        .has_own, .own_call => {
            if (kind == .own_call and (vm.options.max_call_depth -| vm.call_depth < 2 or !ownMethod(vm, recv))) return null;
            return hasOwn(vm, first, second);
        },
        .map_get, .map_has, .set_has => {
            if (!recv.isObject()) return null;
            const obj = Object.from(recv);
            if (if (kind == .set_has) obj.data != .set else obj.data != .map) return null;
            const index = obj.collection().get(obj.itemSlice(), tables.normalized(first));
            if (kind == .map_get) return if (index) |i| obj.itemSlice()[i + 1] else V.undef;
            return V.boolean(index != null);
        },
        else => unreachable,
    }
}

// No conversion or user code. The collection owns its backing table, so
// a successful mutation invalidates no named slot or dense array proof.
// Reads always inspect the current table and never forward across calls.
fn updateCollection(f: *rt.Frame, kind: Kind, recv: V, key: V, value: V) rt.Error!?V {
    if (!recv.isObject()) return null;
    const obj = Object.from(recv);
    const map = kind == .map_delete or kind == .map_set;
    if (if (map) obj.data != .map else obj.data != .set) return null;
    switch (kind) {
        .map_set, .set_add => {
            try tables.insert(f.vm, obj, key, value);
            f.needs_poll = true;
            return recv;
        },
        .map_delete, .set_delete => return V.boolean(obj.collection().remove(obj.itemSlice(), tables.normalized(key))),
        else => unreachable,
    }
}

// Primitive conversions need no JS frame. Symbols need a TypeError
// from the original Number call and objects can invoke user code.
inline fn convert(vm: *rt.Engine, value: V, comptime kind: Kind) ?V {
    if (!vm.canSkipBuiltin() or vm.options.parent_interrupt != null) return null;
    if (kind == .boolean_call) return V.boolean(@import("operations.zig").truthy(value));
    return switch (value.tag()) {
        .number => value,
        .bigint => V.num(@import("bigint.zig").get(value).toFloat(f64, .nearest_even)[0]),
        .primitive, .string => V.num(vm.number(value) catch unreachable),
        else => null,
    };
}

inline fn stringCall(f: *rt.Frame, first: V, comptime in_region: bool) rt.Error!?V {
    const vm = f.vm;
    // Keep Symbol's descriptive form, BigInt formatting and any
    // user-defined conversion in the regular native call frame.
    if (!vm.canSkipBuiltin() or (in_region and vm.options.parent_interrupt != null)) return null;
    if (first.isString()) return first;
    if (!first.isNumber() and first.tag() != .primitive) return null;
    if (in_region and vm.needsSafepoint()) return null;
    f.needs_poll = true;
    return try @import("operations.zig").stringValue(vm, first);
}

// Both call paths consume evaluated arguments. Object coercions and
// non-string receivers need a real builtin frame. The heap can retain
// the parent string in a view, but cannot collect inside this helper.
inline fn stringPart(comptime kind: Kind, f: *rt.Frame, recv: V, first: V, second: V) rt.Error!?V {
    if (!recv.isString()) return null;
    const vm = f.vm;
    const result = switch (kind) {
        .slice, .substring, .substr => blk: {
            if ((!first.isNumber() and !first.is(V.undef)) or
                (!second.isNumber() and !second.is(V.undef))) return null;
            const s = recv.ptr(String);
            const x = if (first.isNumber()) first.asNum() else 0;
            const y = if (second.isNumber()) second.asNum() else @as(f64, @floatFromInt(s.length));
            const start, const end = strings.bounds(@tagName(kind), x, y, s.length);
            break :blk try vm.heap.substring(s, start, end);
        },
        .trim, .trimStart, .trimEnd => blk: {
            const bytes = @import("text.zig").trim(recv.bytes(), kind != .trimEnd, kind != .trimStart);
            break :blk try vm.heap.stringSpan(recv, bytes);
        },
        else => unreachable,
    };
    if (vm.needsSafepoint()) f.needs_poll = true;
    return result;
}

/// A compact layout contains only enumerable own string fields. Without
/// index keys, layout order is enumeration order. Copy into a new mutable
/// array on every call, even when the same shape is seen repeatedly.
fn ownKeys(f: *rt.Frame, value: V) rt.Error!?V {
    const vm = f.vm;
    if (!value.isObject() or vm.needsSafepoint() or !vm.canSkipBuiltin()) return null;
    const obj = Object.from(value);
    if (obj.data != .ordinary or obj.realm != vm.realm or obj.array_flags.sparse_indices or
        @import("objects.zig").restricted(vm, value)) return null;
    const layout = obj.props.layout orelse return null;
    if (layout.external) return null;
    var keys: [@import("shapes.zig").max_fields]V = undefined;
    for (layout.names, 0..) |name, i| keys[i] = try vm.str(name);
    const result = try vm.arrayWithCapacity(keys[0..layout.names.len], layout.names.len);
    if (vm.needsSafepoint()) f.needs_poll = true;
    return result;
}

/// Compact, local ordinary objects have no user-visible internal
/// methods. Validate the whole receiver before changing extensibility.
fn integrity(f: *rt.Frame, value: V, freeze: bool) rt.Error!?V {
    const vm = f.vm;
    if (!value.isObject() or vm.needsSafepoint() or !vm.canSkipBuiltin()) return null;
    const obj = Object.from(value);
    if (obj.data != .ordinary or obj.realm != vm.realm or !obj.flags.extensible or
        obj.array_flags.intrinsic_prototype or obj.array_flags.watched or
        value.is(vm.realm.global) or value.is(vm.realm.bindings())) return null;
    const layout = obj.props.layout orelse return null;
    if (layout.external) return null;
    const result = try @import("object_builtins.zig").integrity(vm, value, freeze, false);
    if (vm.needsSafepoint()) f.needs_poll = true;
    return result;
}

/// All inputs are evaluated SSA values. The intrinsic identity check
/// precedes this leaf, which never invokes JS or collects. Operations
/// that allocate can request a poll at the next safepoint.
pub const Inline = struct {
    const Source = @import("jit_resume.zig").Source;
    kind: Kind,
    repeating: bool,
    receiver: Source,
    first: Source,
    second: Source,

    pub fn entry(plan: *const Inline) usize {
        return switch (plan.kind) {
            .array_index_of => @intFromPtr(&Search(.index_of).invoke),
            .array_last_index_of => @intFromPtr(&Search(.last_index_of).invoke),
            .array_includes => @intFromPtr(&Search(.includes).invoke),
            inline .is_array, .own_call, .own_method, .has_own => |op| @intFromPtr(&Read(op).invoke),
            else => @intFromPtr(&run),
        };
    }
    fn Read(comptime op: Kind) type {
        return struct {
            pub fn invoke(f: *rt.Frame, plan: *const Inline, spills: [*]const V) callconv(.c) u64 {
                const recv = plan.receiver.read(f, spills);
                const first = plan.first.read(f, spills);
                const second = plan.second.read(f, spills);

                return (@call(.always_inline, read, .{ f.vm, op, recv, first, second }) orelse V.empty).bits;
            }
        };
    }
    fn Search(comptime mode: @import("array_search.zig").Mode) type {
        return struct {
            pub fn invoke(f: *rt.Frame, plan: *const Inline, spills: [*]const V) callconv(.c) u64 {
                const recv = plan.receiver.read(f, spills);
                const needle = plan.first.read(f, spills);
                const arg = plan.second.read(f, spills);
                return @import("array_search.zig").read(f.vm, mode, recv, needle, arg).bits;
            }
        };
    }

    fn run(f: *rt.Frame, plan: *const Inline, spills: [*]const V) callconv(.c) u64 {
        const recv = plan.receiver.read(f, spills);
        const first = plan.first.read(f, spills);
        const second = plan.second.read(f, spills);
        switch (plan.kind) {
            .object_keys => {
                const result = ownKeys(f, first) catch |err| {
                    f.failure = err;
                    return V.empty.bits;
                };
                return (result orelse V.empty).bits;
            },
            .object_freeze, .object_seal => {
                const result = integrity(f, first, plan.kind == .object_freeze) catch |err| {
                    f.failure = err;
                    return V.empty.bits;
                };
                return (result orelse V.empty).bits;
            },
            .map_delete, .map_set, .set_delete, .set_add => {
                // A miss must precede the mutation. Allocation errors
                // propagate through the same terminal path as typed copies.
                if ((plan.kind == .map_set or plan.kind == .set_add) and f.vm.needsSafepoint()) return V.empty.bits;
                const result = updateCollection(f, plan.kind, recv, first, second) catch |err| {
                    f.failure = err;
                    return V.empty.bits;
                };
                return (result orelse V.empty).bits;
            },
            inline .slice, .substring, .substr, .trim, .trimStart, .trimEnd => |kind| {
                if (f.vm.needsSafepoint()) return V.empty.bits;
                const result = stringPart(kind, f, recv, first, second) catch |err| {
                    f.failure = err;
                    return V.empty.bits;
                };
                return (result orelse V.empty).bits;
            },
            .typed_slice => {
                if (f.vm.needsSafepoint()) return V.empty.bits;
                const result = @import("typed_arrays.zig").inlineSlice(f, recv, first, second) catch |err| {
                    f.failure = err;
                    return V.empty.bits;
                };
                return (result orelse V.empty).bits;
            },
            inline .number_call, .boolean_call => |kind| return (convert(f.vm, first, kind) orelse V.empty).bits,
            .string_call => {
                const result = stringCall(f, first, true) catch |err| {
                    f.failure = err;
                    return V.empty.bits;
                };
                return (result orelse V.empty).bits;
            },
            .string_replace => {
                const result = @import("regexp.zig").regionReplace(f, recv, first, second) catch |err| {
                    f.failure = err;
                    return V.empty.bits;
                };
                return (result orelse V.empty).bits;
            },
            inline .regexp_exec, .regexp_test => |op| {
                // A straight-line region can defer scratch cleanup to
                // the next poll. Leave a loop before scratch can grow
                // unboundedly across iterations without a real frame.
                if (plan.repeating and f.vm.scratch_used) return V.empty.bits;
                const result = @import("regexp.zig").inlineExec(f, recv, first, if (op == .regexp_test) .test_match else .array, true) catch |err| {
                    f.failure = err;
                    return V.empty.bits;
                };
                return (result orelse V.empty).bits;
            },
            else => return (read(f.vm, plan.kind, recv, first, second) orelse V.empty).bits,
        }
    }
};

pub fn execIndex(f: *rt.Frame, ins: *bc.Inst) rt.Error!?V {
    // A new target or an observable resource limit needs the complete
    // call, including any allocations and conversions it may perform.
    if (!f.vm.canSkipBuiltin() or f.vm.options.parent_interrupt != null or f.vm.heap.budget != null or
        f.vm.needsSafepoint() or ins.builtinCall().intrinsic != .regexp_exec or ins.builtinCall().revision == 0) return null;
    return apply(.regexp_exec, f, ins, true);
}

fn apply(comptime kind: Kind, f: *rt.Frame, ins: *bc.Inst, comptime projected: bool) rt.Error!?V {
    const vm = f.vm;
    const regs = f.registers;
    const callee = regs[ins.b];
    if (!f.inline_allowed or !callee.isObject()) return null;
    const fn_obj = Object.from(callee);
    if (kind == .bound_next) {
        if (fn_obj.realm != vm.realm or fn_obj.data != .bound or !vm.canSkipBuiltin() or
            vm.options.parent_interrupt != null or vm.wasm_run != null or vm.needsSafepoint() or
            vm.options.max_call_depth -| vm.call_depth < 2 or !vm.nativeRoom(2) or vm.heap.budget != null) return null;
        const bound = fn_obj.data.bound;
        if (Object.from(bound.target).header.revision != ins.builtinCall().revision) return null;
        const step = iterator.denseStep(bound.receiver) orelse return null;
        f.needs_poll = true;
        return try iterator.result(vm, step);
    }
    if (fn_obj.header.revision != ins.builtinCall().revision or fn_obj.realm != vm.realm) return null;
    const recv = if (ins.c == bc.none) V.undef else regs[ins.c];
    const first = if (ins.e == 0) V.undef else regs[ins.d];
    switch (kind) {
        .fast_api, .fast_api_undefined => {
            if (try @import("fast_api.zig").direct(f, fn_obj.data.native, recv, regs[ins.d..][0..ins.e], kind == .fast_api_undefined)) |value|
                return value;
            // Once the signature becomes polymorphic, resume through
            // normal dispatch. Do not repeat a conversion or callback.
            ins.record(.builtin, .{ .intrinsic = .unsupported });
            f.code.tiering.invalidated = true;
            return null;
        },
        .math => {
            // Objects can run user code during conversion. BigInts and
            // symbols throw and need the built-in call's exception frame.
            const op = ins.builtinCall().math_op;
            std.debug.assert(op.arity() == ins.e);
            for (regs[ins.d..][0..ins.e]) |value| switch (value.tag()) {
                .number, .string, .primitive => {},
                else => return null,
            };
            const x = try vm.number(first);
            const y = if (ins.e == 2) try vm.number(regs[ins.d + 1]) else 0;
            return V.num(if (op == .pow) vm.power_cache.get(x, y) else op.compute(x, y));
        },
        .localeCompare => {
            if (!recv.isString() or !first.isString() or (ins.e >= 3 and !regs[ins.d + 2].is(V.undef))) return null;
            const locales = if (ins.e >= 2) regs[ins.d + 1] else V.undef;
            const state = @import("intl_options.zig").Default.collator.get(vm, locales) orelse return null;
            return try @import("intl_collator.zig").compare(vm, state, recv.bytes(), first.bytes());
        },
        .collator_compare => {
            const second = regs[ins.d + 1];
            if (!first.isString() or !second.isString()) return null;
            const state = Object.from(fn_obj.data.native.data).data.intl;
            return try @import("intl_collator.zig").compare(vm, state, first.bytes(), second.bytes());
        },
        .string_call => return stringCall(f, first, false),
        .number_call, .boolean_call => return convert(f.vm, first, kind),
        .to_bigint => {
            // The full native call supplies the frame for ToPrimitive
            // and for any observable RangeError, TypeError or SyntaxError.
            // Only conversions which cannot invoke JS or throw are safe.
            const value = if (first.tag() == .bigint)
                first
            else if (first.isBool())
                try @import("bigint.zig").fromInt(vm, @as(u8, @intFromBool(first.is(V.yes))))
            else if (first.isNumber() and @abs(first.asNum()) < 0x1p63 and @trunc(first.asNum()) == first.asNum())
                try @import("bigint.zig").fromInt(vm, @as(i64, @intFromFloat(first.asNum())))
            else
                return null;
            if (first.tag() != .bigint) f.needs_poll = true;
            vm.stats.bigint_conversions += 1;
            return value;
        },
        .sum_precise, .is_array, .own_method, .has_own, .own_call, .map_get, .map_has, .set_has => {
            const second = if (ins.e >= 2) regs[ins.d + 1] else V.undef;
            return @call(.always_inline, read, .{ vm, kind, recv, first, second });
        },
        .object_keys => return ownKeys(f, first),
        .object_freeze, .object_seal => return integrity(f, first, kind == .object_freeze),
        .object_assign => {
            if (vm.needsSafepoint() or !vm.canSkipBuiltin()) return null;
            const copied = try @import("objects.zig").copyRecord(vm, first, regs[ins.d + 1], true, null);
            return if (copied) first else null;
        },
        .promise_resolve => return @import("promises.zig").inlineResolve(f, recv, first),
        .function_bind => {
            if (!recv.isObject() or !vm.canSkipBuiltin() or vm.options.parent_interrupt != null or
                vm.wasm_run != null or vm.needsSafepoint() or vm.heap.budget != null) return null;
            // A compact callable stores both length and name as own data.
            // A proxy or a change to an accessor requires full dispatch.
            const target = Object.from(recv);
            if (target.realm != vm.realm or target.props.callable() == null) return null;
            switch (target.data) {
                .native, .bound, .function => {},
                else => return null,
            }
            f.needs_poll = true;
            return try @import("builtins.zig").bind(vm, recv, &.{first});
        },
        .queue_microtask => {
            if (!vm.canSkipBuiltin() or vm.options.parent_interrupt != null or !@import("operations.zig").callable(first)) return null;
            f.needs_poll = true;
            return try @import("builtins.zig").queueMicrotask(vm, first);
        },
        .promise_then => return @import("promises.zig").inlineThen(f, recv, first, if (ins.e > 1) regs[ins.d + 1] else V.undef),
        .regexp_test, .regexp_exec => {
            if (!first.isString()) return null;
            return @import("regexp.zig").inlineExec(f, recv, first, if (kind == .regexp_test) .test_match else if (projected) .index else .array, false);
        },
        .map_delete, .map_set, .set_delete, .set_add => return updateCollection(f, kind, recv, first, if (ins.e < 2) V.undef else regs[ins.d + 1]),
        .array_values => {
            // The revision guards Function.prototype.call in the forwarded
            // form. Check its actual target and both call frames as well.
            const forwarded = ins.builtinCall().via_call;
            if (forwarded and (!recv.is(vm.realm.array_values) or vm.options.max_call_depth -| vm.call_depth < 2 or !vm.nativeRoom(2))) return null;
            const array = if (forwarded) first else recv;
            if (!array.isObject() or !vm.canSkipBuiltin() or vm.options.parent_interrupt != null or
                vm.wasm_run != null or vm.needsSafepoint() or vm.heap.budget != null) return null;
            f.needs_poll = true;
            return try iterator.create(vm, array, .values);
        },
        .string_replace => return @import("regexp.zig").inlineReplace(f, recv, first, regs[ins.d + 1]),
        .json_parse => return @import("json.zig").inlineParse(f, callee, recv, first),
        .json_stringify => {
            f.needs_poll = true;
            return @import("json.zig").stringifyPlain(vm, first);
        },
        .array_shift, .array_unshift, .array_reverse, .array_fill, .array_copyWithin, .array_with, .array_toReversed, .array_splice, .array_toSpliced => {
            if (vm.needsSafepoint() or vm.options.max_call_depth -| vm.call_depth < 3 or !vm.nativeRoom(3)) return null;
            const args: []const V = if (ins.e == 0) &.{} else regs[ins.d..][0..ins.e];
            const value = (try @import("array_move.zig").apply(vm, kind, recv, args)) orelse return null;
            f.needs_poll = true;
            if (vm.options.inline_counters) vm.stats.array_moves += 1;
            return value;
        },
        .typed_slice => {
            const second = if (ins.e >= 2) regs[ins.d + 1] else V.undef;
            return @import("typed_arrays.zig").inlineSlice(f, recv, first, second);
        },
        .array_slice, .array_concat, .array_from => {
            const args: []const V = if (ins.e == 0) &.{} else regs[ins.d..][0..ins.e];
            return @import("array_copy.zig").apply(kind, f, recv, args);
        },
        .push => {
            if (!recv.isObject()) return null;
            const arr = Object.from(recv);
            if (!arrays.pushable(arr, ins.e) or !@import("jit_indexed.zig").clear(f, arr)) return null;
            const args = regs[ins.d..][0..ins.e];
            if (ins.feedback == .number and !arr.array_flags.store_barrier and !arr.array_flags.watched and arr.itemList().capacity - arr.itemSlice().len >= args.len) {
                for (args) |v| std.debug.assert(v.isNumber());
                arr.itemList().appendSliceAssumeCapacity(args);
                if (vm.options.dialect.native_syntax) for (args) |v| arr.observeElement(v);
                arr.data.array.length = @intCast(arr.itemSlice().len);
                return V.int(arr.indexedLength());
            }
            f.needs_poll = true;
            return try arrays.push(vm, arr, args);
        },
        .pop => return if (recv.isObject()) arrays.popPacked(Object.from(recv)) else null,
        .slice, .substring, .substr, .trim, .trimStart, .trimEnd => {
            const second = if (ins.e >= 2) regs[ins.d + 1] else V.undef;
            return stringPart(kind, f, recv, first, second);
        },
        .charAt, .at, .codePointAt, .charCodeAt => {
            if (!recv.isString() or !first.isNumber()) return null;
            if (kind == .codePointAt or kind == .charCodeAt)
                return strings.characterCode(vm, recv.ptr(String), first.asNum(), kind == .codePointAt);
            f.needs_poll = true;
            return try strings.char(vm, @tagName(kind), recv.bytes(), first, recv.ptr(String));
        },
        else => unreachable,
    }
}

// The first compiled read expects an in-range index. A bounds miss widens
// just this operation. Preserve the method check so a later replacement can
// still retire the specialization. Cache and window misses need no deopt.
fn widenCharacter(comptime kind: Kind, f: *rt.Frame, ins: *bc.Inst) bool {
    if (!f.inline_allowed or ins.feedback == .generic) return false;
    const recv = f.registers[ins.c];
    const method = f.registers[ins.b];
    if (!recv.isString() or !method.isObject() or Object.from(method).header.revision != ins.builtinCall().revision) {
        ins.feedback = .generic;
        return true;
    }
    if (ins.feedback != .cold) return false;
    const index = if (ins.e == 0) V.zero else f.registers[ins.d];
    if (!index.isNumber()) return false;
    var pos = @import("operations.zig").integer(index.asNum());
    const length: f64 = @floatFromInt(recv.ptr(String).length);
    if (kind == .at and pos < 0) pos += length;
    if (pos >= 0 and pos < length) return false;
    ins.feedback = .number;
    return true;
}

pub fn stub(kind: Kind) jit.Stub {
    return switch (kind) {
        .unobserved, .unsupported, .data_get, .data_set => unreachable,
        .function_call => @import("execution.zig").forwardCallStub,
        .math_call, .math_bound => @import("jit_math_call.zig").run,
        inline .includes, .indexOf, .lastIndexOf, .startsWith, .endsWith => |op| @import("jit_search.zig").stub(op),
        inline .math_forEach, .math_map, .math_filter, .math_find, .math_findIndex, .math_findLast, .math_findLastIndex, .math_some, .math_every, .math_reduce, .math_reduceRight => |op| @import("jit_array_math.zig").stub(op),
        inline .array_sort, .array_for_each => |op| @import("jit_array_callback.zig").stub(op),
        .array_includes => @import("array_search.zig").stub(.includes),
        .array_index_of => @import("array_search.zig").stub(.index_of),
        .array_last_index_of => @import("array_search.zig").stub(.last_index_of),
        inline else => |operation| struct {
            fn run(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
                const f: *rt.Frame = @ptrCast(@alignCast(ptr));
                const ins = &f.code.insts[pc];
                if (comptime operation.readsCharacter()) {
                    if (widenCharacter(operation, f, ins)) {
                        f.pc = pc;
                        f.code.tiering.invalidated = true;
                        return .deopt;
                    }
                }
                // A callback, parse error or matcher limit can capture the
                // stack before we return to the normal dispatch loop.
                switch (operation) {
                    .string_replace, .json_parse, .regexp_test, .regexp_exec, .fast_api, .fast_api_undefined => f.pc = pc,
                    else => {},
                }
                const result = apply(operation, f, ins, false) catch |err| {
                    f.pc = pc;
                    f.failure = err;
                    return .failed;
                };
                if (result) |value| {
                    f.registers[ins.a] = value;
                    f.vm.stats.inline_hits += 1;
                    if (operation == .string_replace and f.deopt_requested) return @import("execution.zig").deoptAfter(f);
                    return .done;
                }
                return @import("execution.zig").callFallback(ptr, pc);
            }
        }.run,
    };
}

test "forwarded call feedback retains local code identities and resets with the builtin" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{
        .jit = .baseline,
        .dialect = .{ .d8 = true, .native_syntax = true },
    });
    defer vm.deinit();
    const via = try vm.eval(
        \\function make(n){return function(a){return this.x+n+a}}
        \\function twice(a){return this.x+2*a}
        \\function own(a){return -a}
        \\own.call=function(r,a){return 100+a};
        \\const a=make(1), b=make(2), r={x:3};
        \\function via(fn,v){return fn.call(r,v)}
        \\via(a,1);via(b,2);via(twice,4);via(own,5);via(new Proxy(a,{}),6);via
    , "forward-train.js");
    const code = Object.from(via).functionCode().?;
    const site = for (code.insts) |*ins| {
        if (ins.op == .call) break ins;
    } else return error.MissingCall;
    try std.testing.expectEqual(Kind.function_call, site.builtinCall().intrinsic);
    try std.testing.expect(site.callTarget() == null and site.extra_targets != 0);
    const index = site.extra_targets - 1;
    const unit = code.owner.?;
    try std.testing.expectEqual(2, unit.extra.items[index].count);
    try vm.collect();
    const other = try vm.eval("function outside(v){return v-1} via(outside,7)", "foreign-unit.js");
    try std.testing.expectEqual(6, other.asNum());
    try std.testing.expectEqual(2, unit.extra.items[index].count);
    _ = try vm.eval("%ClearFunctionFeedback(via)", "clear.js");
    try std.testing.expectEqual(0, unit.extra.items[index].count);
    try std.testing.expectEqual(0, site.builtinCall().revision);
    const value = try vm.eval("via(b,7)", "relearn.js");
    try std.testing.expectEqual(12, value.asNum());
    try std.testing.expectEqual(1, unit.extra.items[index].count);
}

test "inline precise sums guard the live iterator path after earlier effects" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\function add(s,input){s.calls++;return Math.sumPrecise(input)}
        \\function work(s,input,n){let sum=0;for(let i=0;i<n;i++)sum+=add(s,input);return sum}
        \\const s={calls:0},a=[2**75,1,-(2**75)],v=new Uint32Array([4294967295,13]),set=new Set([2,3,4]),log=[];
        \\let last;
        \\for(let i=0;i<500;i++)last=work(s,v,2);
        \\log.push(last,work(s,a,1),work(s,set,1),s.calls);
        \\v[0]=17;
        \\set.delete(3);set.add(19);
        \\log.push(work(s,v,1),work(s,set,1),s.calls);
        \\const p=Object.getPrototypeOf(v),base=Object.getPrototypeOf(p);
        \\const foreign=Object.create(base);
        \\Object.defineProperty(foreign,Symbol.iterator,{get(){log.push("proto",s.calls);return function(){return [17,19].values()}}});
        \\Object.setPrototypeOf(p,foreign);
        \\try{log.push(work(s,v,1))}finally{Object.setPrototypeOf(p,base)}
        \\const d=Object.getOwnPropertyDescriptor(base,Symbol.iterator);
        \\Object.defineProperty(base,Symbol.iterator,{configurable:true,get(){log.push("typed",s.calls);return function(){return [5,9].values()}}});
        \\try{log.push(work(s,v,1))}finally{Object.defineProperty(base,Symbol.iterator,d)}
        \\let it=[13,11].values();
        \\set[Symbol.iterator]=function(){log.push("set",s.calls);return it};
        \\log.push(work(s,set,1),it.next().done);
        \\Object.defineProperty(a,1,{get(){log.push("one",s.calls);return 26}});
        \\log.push(work(s,a,1));
        \\const nextProto=Object.getPrototypeOf(it),next=nextProto.next;
        \\nextProto.next=function(){const r=next.call(this);if(!r.done)r.value++;return r};
        \\try{log.push(work(s,v,1))}finally{nextProto.next=next}
        \\const old=Math.sumPrecise;
        \\Math.sumPrecise=x=>{log.push(s.calls,x===v);throw 89};
        \\try{work(s,v,1)}catch(e){log.push(e,s.calls)}finally{Math.sumPrecise=old}
        \\log.join()
    , "precise-sums-guard.js");
    try std.testing.expectEqualStrings("8589934616,1,9,1002,30,25,1004,proto,1005,36,typed,1006,14,set,1007,24,true,one,1008,26,32,1010,true,89,1010", result.bytes());
    try std.testing.expect(vm.stats.ssa_hits > 400);
    try std.testing.expect(vm.stats.inlined_sums > 900);
    try std.testing.expect(vm.stats.inline_bailouts >= 2);
}

test "inline precise sums reload next and close on an invalid summand" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\const v=new Float64Array([-0,-0]), a=[3,5], log=[];
        \\function total(x){return Math.sumPrecise(x)}
        \\let last;
        \\for(let i=0;i<500;i++)last=total(v);
        \\log.push(Object.is(last,-0),Object.is(total(new Uint16Array(0)),-0));
        \\const proto=Object.getPrototypeOf(v.values());
        \\const next=proto.next;
        \\let calls=0;
        \\Object.defineProperty(proto,"next",{configurable:true,get(){++calls;return function(){let r=next.call(this);if(!r.done)r.value+=7;return r}}});
        \\try{log.push(total(v),total(a),calls)}finally{Object.defineProperty(proto,"next",{configurable:true,writable:true,value:next})}
        \\const numbers=new Set([1,"bad",13]);
        \\const owner=Object.getPrototypeOf(numbers.values());
        \\owner.return=function(){log.push("close",this.next().value);return {}};
        \\try{total(numbers)}catch(e){log.push(e.name)}finally{delete owner.return}
        \\log.join()
    , "precise-sums-reload.js");
    try std.testing.expectEqualStrings("true,true,14,22,2,close,13,TypeError", result.bytes());
    try std.testing.expect(vm.stats.inlined_sums > 400);
    try std.testing.expect(vm.stats.view_sums >= 500);
}

test "Number and Boolean guard the evaluated constructor and preserve conversion effects" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const fn_value = try vm.eval(
        \\function numeric(fn,x){return fn(x)}
        \\function flag(fn,x){return fn(x)}
        \\for(let i=0;i<120;i++){numeric(Number,i);flag(Boolean,i)}
        \\numeric
    , "conversion-feedback.js");
    const code = Object.from(fn_value).functionCode().?;
    const site = for (code.insts) |*ins| {
        if (ins.op == .call) break ins;
    } else return error.MissingCall;
    try std.testing.expectEqual(Kind.number_call, site.builtinCall().intrinsic);
    try std.testing.expect(vm.stats.inline_hits > 40);
    try vm.collect();
    const result = try vm.eval(
        \\let calls=0;
        \\const item={ [Symbol.toPrimitive](hint){calls++; if(hint!=="number")throw hint;return 5n} };
        \\const out=[numeric(Number,item),numeric(Number,9007199254740995n),numeric(Number," 0xff "),
        \\  1/numeric(Number,-0),flag(Boolean,item),flag(Boolean,0n),flag(Boolean,NaN)];
        \\try{numeric(Number,Symbol("x"))}catch(e){out.push(e.name)}
        \\try{numeric(Number,{valueOf(){calls++;throw "stop"}})}catch(e){out.push(e)}
        \\out.push(numeric(x=>x+1,19),flag(()=>7,0),calls);
        \\out.join()
    , "conversion-recovery.js");
    try std.testing.expectEqualStrings("5,9007199254740996,255,-Infinity,true,false,false,TypeError,stop,20,7,2", result.bytes());
}

test "String fast calls check the evaluated constructor and preserve conversion effects" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const fn_value = try vm.eval(
        \\function convert(fn, x) { return fn(x); }
        \\for (let i=0; i<120; i++) convert(String, i);
        \\convert
    , "string-feedback.js");
    const code = Object.from(fn_value).functionCode().?;
    const site = for (code.insts) |*ins| {
        if (ins.op == .call) break ins;
    } else return error.MissingCall;
    try std.testing.expectEqual(Kind.string_call, site.builtinCall().intrinsic);
    try std.testing.expect(vm.stats.inline_hits > 40);
    try vm.collect();
    const result = try vm.eval(
        \\let calls=0;
        \\const item = { [Symbol.toPrimitive](hint) { calls++; return hint; } };
        \\const out = [convert(String, item), convert(String, Symbol("abc")),
        \\  convert(String, -0), convert(String, 3n), convert(x => x + "!", "late")];
        \\try { convert(String, {toString() { calls++; throw "stop"; }}) }
        \\catch (e) { out.push(e); }
        \\out.push(calls); out.join()
    , "string-effects.js");
    try std.testing.expectEqualStrings("string,Symbol(abc),0,3,late!,stop,2", result.bytes());
}

test "String replacement validates the live nested methods at a hot call site" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const fn_value = try vm.eval(
        \\const rx = /a/g;
        \\function subst(s, r, v) { return s.replace(r, v); }
        \\for (let i=0; i<120; i++) subst("abaca", rx, "A");
        \\subst
    , "replace-feedback.js");
    const code = Object.from(fn_value).functionCode().?;
    const site = for (code.insts) |*ins| {
        if (ins.op == .call) break ins;
    } else return error.MissingCall;
    try std.testing.expectEqual(Kind.string_replace, site.builtinCall().intrinsic);
    try std.testing.expect(vm.stats.inline_hits > 40);
    try std.testing.expectEqual(120, vm.stats.regexp_fast_replace);
    try vm.collect();
    try std.testing.expectEqualStrings("01", (try vm.eval(
        \\subst("aa", rx, (s, i) => i)
    , "replace-callback.js")).bytes());
    try std.testing.expectEqual(121, vm.stats.regexp_fast_replace);
    const result = try vm.eval(
        \\const proto = RegExp.prototype, sym = Symbol.replace;
        \\const saved = proto[sym], exec = proto.exec;
        \\let calls = 0;
        \\proto[sym] = function (s, v) { calls++; return v + s; };
        \\const out = [subst("aa", rx, "!")];
        \\proto[sym] = saved;
        \\proto.exec = () => { calls++; return null; };
        \\out.push(subst("aa", rx, "!"));
        \\proto.exec = exec;
        \\try { subst("aa", rx, () => { calls++; throw "stop"; }); }
        \\catch (e) { out.push(e); }
        \\out.push(subst("aa", rx, "!"), calls);
        \\out.join()
    , "replace-effects.js");
    try std.testing.expectEqualStrings("!aa,aa,stop,!!,3", result.bytes());
}

test "forwarded values and bind specialize separately and recheck the live functions" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const value = try vm.eval(
        \\function open(method, array) {
        \\    let iterator = method.call(array);
        \\    return iterator.next.bind(iterator);
        \\}
        \\for (let i = 0; i < 190; ++i) {
        \\    const get = open(Array.prototype.values, [i]);
        \\    if (get().value !== i || !get().done) throw Error();
        \\}
        \\open
    , "open-iterator.js");
    const code = Object.from(value).functionCode().?;
    var forwarded = false;
    var bound = false;
    for (code.insts) |ins| {
        if (ins.op != .call) continue;
        const site = ins.builtinCall();
        if (site.intrinsic == .array_values and site.via_call) forwarded = true;
        if (site.intrinsic == .function_bind) bound = true;
    }
    try std.testing.expect(forwarded and bound);
    try std.testing.expect(vm.stats.inline_hits > 250);
    try vm.collect();
    const result = try vm.eval(
        \\const obj = {value: 81};
        \\function other() { return {item: this, next() { return this.item.value; }}; }
        \\const get = open(other, obj);
        \\[get.name, get.length, get(), open(Array.prototype.values, "xy")().value].join()
    , "change-iterator.js");
    try std.testing.expectEqualStrings("bound next,0,81,x", result.bytes());
}

test "bound array iteration guards fresh receivers, holes and exhausted iterators" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const fn_value = try vm.eval(
        \\function values(a) { return a.values(); }
        \\function take(next) { return next(); }
        \\for (let i=0; i<150; i++) {
        \\    const it = values([i, i+1]), read = it.next.bind(it);
        \\    if (take(read).value !== i || take(read).value !== i+1 || !take(read).done) throw Error();
        \\}
        \\take
    , "steps.js");
    const code = Object.from(fn_value).functionCode().?;
    const site = for (code.insts) |*ins| {
        if (ins.op == .call) break ins;
    } else return error.MissingCall;
    try std.testing.expectEqual(Kind.bound_next, site.builtinCall().intrinsic);
    try std.testing.expect(vm.stats.inline_hits > 240);
    try vm.collect();
    const result = try vm.eval(
        \\const a = [1, , 3], p = Object.create(Array.prototype);
        \\let n = 0;
        \\Object.defineProperty(p, 1, {get() { n++; throw "once"; }});
        \\Object.setPrototypeOf(a, p);
        \\const it = values(a), read = it.next.bind(it);
        \\const out = [take(read).value];
        \\try { take(read); } catch (e) { out.push(e); }
        \\out.push(take(read).value);
        \\const end = take(read);
        \\a.push(4); end.done = 42;
        \\out.push(take(read).done, n, take((x => x).bind(null, "other")));
        \\out.join()
    , "step-effects.js");
    try std.testing.expectEqualStrings("1,once,3,true,1,other", result.bytes());
}
