//! A native Math callback on packed numbers cannot change the source
//! array or run user code. Preserve short circuiting and consult the
//! original implementation before any effectful case, including holes.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
const execution = @import("execution.zig");
const Math = @import("math_ops.zig").Operation;
const V = bc.Value;
const Object = mem.Object;
const Kind = bc.Intrinsic;
const eq = @import("text.zig").eq;

const math = @import("jit_math_call.zig").native;

pub fn classify(f: *rt.Frame, site: *const bc.Inst, method: *const mem.Native, info: *bc.Inst.Builtin) ?Kind {
    if (site.e == 0 or site.e > 2 or site.c == bc.none or !f.registers[site.c].isObject() or
        Object.from(f.registers[site.c]).data != .array) return null;
    const callback = math(f.vm, f.registers[site.d]) orelse return null;
    const operation = Math.lookup(callback.name) orelse return null;
    // Variadic functions would also observe the array argument.
    if (operation == .min or operation == .max or operation == .hypot) return null;
    inline for ([_]Kind{ .math_forEach, .math_map, .math_filter, .math_find, .math_findIndex, .math_findLast, .math_findLastIndex, .math_some, .math_every, .math_reduce, .math_reduceRight }) |kind| {
        if (eq(method.name, @tagName(kind)["math_".len..])) {
            info.math_op = operation;
            return kind;
        }
    }
    return null;
}

// A map or filter creates its destination before executing the callback.
// Prove that the two lookups select the intrinsic Array in this realm.
fn ordinarySpecies(vm: *rt.Engine, a: *const Object) bool {
    const proto = vm.proto(.array);
    if (a.realm != vm.realm or !a.proto.is(proto)) return false;
    if (vm.protectors.array_species) return true;
    if (a.props.get("constructor") != null) return false;
    const constructor = Object.from(proto).props.get("constructor") orelse return false;
    if (constructor.accessor or !constructor.value.is(vm.realm.array_ctor)) return false;
    const species = Object.from(vm.realm.array_ctor).props.get(vm.sym(.species).bytes()) orelse return false;
    if (!species.accessor or !species.get.isObject()) return false;
    const getter = Object.from(species.get);
    return getter.realm == vm.realm and getter.data == .native and getter.data.native.family == .array_static and
        eq(getter.data.native.name, "get [Symbol.species]");
}

const Result = struct {
    value: V,
    calls: usize,
};

fn iterate(comptime kind: Kind, f: *rt.Frame, site: bc.Inst) rt.Error!?Result {
    const vm = f.vm;
    const target = f.registers[site.b];
    const source = f.registers[site.c];
    if (!target.isObject() or Object.from(target).realm != vm.realm or
        Object.from(target).header.revision != site.builtinCall().revision or !source.isObject()) return null;
    const callback = math(vm, f.registers[site.d]) orelse return null;
    const operation = site.builtinCall().math_op;
    if (!eq(callback.name, @tagName(operation))) return null;
    const a = Object.from(source);
    if (a.data != .array or a.array_flags.sparse_indices or a.itemSlice().len != a.indexedLength()) return null;
    const items = a.itemSlice();
    const len = items.len;
    const reverse = kind == .math_reduceRight or kind == .math_findLast or kind == .math_findLastIndex;
    if (kind == .math_reduce or kind == .math_reduceRight) {
        const from: usize = @intFromBool(site.e == 1);
        if (from > len) return null;
        const initial = if (from == 0) f.registers[site.d + 1] else items[if (reverse) len - 1 else 0];
        if (!initial.isNumber()) return null;
        if (operation == .imul and from < len) {
            // Math.imul converts both inputs to words and returns a
            // signed word. Keep the accumulator in that representation
            // between calls, including across overflow. With zero calls
            // the original Number must survive, including signed zero.
            const toInt32 = @import("text.zig").toInt32;
            var word = toInt32(initial.asNum());
            for (from..len) |k| {
                const value = items[if (reverse) len - 1 - k else k];
                if (!value.isNumber()) return null;
                word *%= toInt32(value.asNum());
            }
            return .{ .value = V.int(word), .calls = len - from };
        }
        var acc = initial.asNum();
        for (from..len) |k| {
            const value = items[if (reverse) len - 1 - k else k];
            if (!value.isNumber()) return null;
            acc = operation.compute(acc, value.asNum());
        }
        return .{ .value = V.num(acc), .calls = len - from };
    }
    const produces = kind == .math_map or kind == .math_filter;
    var dest = V.undef;
    var output: []V = &.{};
    var written: usize = 0;
    if (produces) {
        if (!ordinarySpecies(vm, a)) return null;
        for (items) |v| if (!v.isNumber()) return null;
        dest = try vm.arrayWithCapacity(&.{}, len);
        output = Object.from(dest).itemList().unusedCapacitySlice()[0..len];
    }
    // The callback is a monomorphic numeric native. Select its machine
    // operation once per map and let the inner loop use unboxed doubles.
    // All items and the species constructor have already been checked.
    if (kind == .math_map) switch (operation) {
        inline .abs, .sqrt, .floor, .ceil, .trunc, .fround, .clz32, .imul => |op| {
            for (items, output, 0..) |item, *out, i| {
                out.* = V.num(@call(.always_inline, Math.compute, .{ op, item.asNum(), @as(f64, @floatFromInt(i)) }));
            }
            Object.from(dest).itemList().items.len = len;
            Object.from(dest).data.array.length = @intCast(len);
            return .{ .value = dest, .calls = len };
        },
        else => {},
    };
    for (0..len) |k| {
        const i = if (reverse) len - 1 - k else k;
        const item = items[i];
        if (!produces and !item.isNumber()) return null;
        // forEach ignores a pure numeric result. Check the input, since
        // a conversion, inherited property or getter would be observable.
        if (kind == .math_forEach) continue;
        const number = operation.compute(item.asNum(), @floatFromInt(i));
        const truthy = number != 0 and !std.math.isNan(number);
        if (produces) {
            if (kind == .math_map or truthy) {
                output[written] = if (kind == .math_map) V.num(number) else item;
                written += 1;
            }
        } else if (kind == .math_every) {
            if (!truthy) return .{ .value = V.no, .calls = k + 1 };
        } else if (truthy) {
            return .{ .value = switch (kind) {
                .math_some => V.yes,
                .math_find, .math_findLast => item,
                .math_findIndex, .math_findLastIndex => V.int(i),
                else => unreachable,
            }, .calls = k + 1 };
        }
    }
    if (produces) {
        const result = Object.from(dest);
        result.itemList().items.len = written;
        result.data.array.length = @intCast(written);
    }
    return .{ .value = switch (kind) {
        .math_some => V.no,
        .math_every => V.yes,
        .math_findIndex, .math_findLastIndex => V.int(-1),
        else => dest,
    }, .calls = len };
}

pub fn stub(comptime kind: Kind) @import("jit.zig").Stub {
    return struct {
        fn run(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
            const f: *rt.Frame = @ptrCast(@alignCast(ptr));
            const vm = f.vm;
            const site = &f.code.insts[pc];
            if (!f.inline_allowed or vm.options.fuel != 0 or vm.options.interrupt != null or
                vm.options.max_call_depth -| vm.call_depth < 3 or !vm.nativeRoom(3) or
                vm.realm.profiler.recording != null or site.feedback == .generic) return execution.callFallback(ptr, pc);
            f.pc = pc;
            f.needs_poll = true;
            // As on an ordinary call, reclaim any temporary data from a
            // preceding operation before borrowing the source backing.
            if (vm.needsSafepoint()) vm.safepoint() catch |err| {
                f.failure = err;
                return .failed;
            };
            const result = blk: {
                vm.gc_block += 1;
                defer vm.gc_block -= 1;
                break :blk iterate(kind, f, site.*) catch |err| {
                    f.failure = err;
                    return .failed;
                };
            } orelse return execution.deoptStub(ptr, pc);
            if (vm.options.inline_counters) {
                vm.stats.math_callbacks += 1;
                vm.stats.math_items += result.calls;
                vm.stats.inline_hits += 1;
            }
            return execution.finishFastCall(f, site.a, result.value);
        }
    }.run;
}

test "Math callbacks use native map kernels and preserve empty reductions and conversion order" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .threshold = 4 });
    defer vm.deinit();
    const result = try vm.eval(
        \\function mapOps(a){
        \\  return [a.map(Math.abs),a.map(Math.fround),a.map(Math.sqrt),a.map(Math.clz32),
        \\          a.map(Math.trunc),a.map(Math.floor),a.map(Math.ceil),a.map(Math.imul),
        \\          a.reduce(Math.imul,-3),a.reduceRight(Math.imul,5)].join("/")
        \\}
        \\function one(a){return 1/a.reduce(Math.imul)}
        \\function none(a,x){return 1/a.reduceRight(Math.imul,x)}
        \\for(let i=0;i<100;i++){mapOps([1,2,3,4]);one([1,2]);none([1,2],3)}
        \\const log=[one([-0]),none([],-0),none([],0.5),one([2**63+65536,3]),mapOps([-2.5,0.25,4,NaN])];
        \\const b=[2,3,{valueOf(){log.push("late");throw "stop"}}];
        \\try{one(b)}catch(e){log.push(e)}
        \\log.join("|")
    , "use-native-map.js");
    try std.testing.expectEqualStrings("-Infinity|-Infinity|2|0.000005086263020833333|2.5,0.25,4,NaN/-2.5,0.25,4,NaN/NaN,0.5,2,NaN/0,32,29,32/-2,0,4,NaN/-3,0,4,NaN/-2,1,4,NaN/0,0,8,0/0/0|late|stop", result.bytes());
    try std.testing.expect(vm.stats.math_callbacks > 900);
    try std.testing.expect(vm.stats.deoptimizations > 0);
}
