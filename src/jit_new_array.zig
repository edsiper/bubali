//! Direct allocation at Array(...) and new Array(...) sites. The live
//! callee must be this realm's actual Array constructor. Only a single
//! Number denotes a length. All other arguments are ordinary elements.
const std = @import("std");
const rt = @import("vm.zig");
const bc = @import("bytecode.zig");
const V = bc.Value;
const Object = @import("heap.zig").Object;
pub const capacity = @import("shapes.zig").inline_count;
const execution = @import("execution.zig");

pub fn matches(ins: bc.Inst) bool {
    return ins.feedback == .short_array or ins.feedback == .sized_array;
}

fn length(v: V) ?u32 {
    const n = v.asNum();
    if (n >= 0 and n <= std.math.maxInt(u32) and @trunc(n) == n) return @intFromFloat(n);
    return null;
}

pub fn observe(f: *rt.Frame, site: *bc.Inst) bool {
    if (site.feedback == .generic or site.e > capacity or site.evalScope() != null or
        site.callTarget() != null or site.builtinCall().revision != 0) return false;
    if (!f.registers[site.b].is(f.vm.realm.array_ctor)) {
        if (matches(site.*)) {
            site.feedback = .generic;
            if (f.optimized) f.code.tiering.invalidated = true;
        }
        return false;
    }
    const before = site.feedback;
    if (before == .cold) site.feedback = .short_array;
    if (site.e == 1 and f.registers[site.d].isNumber()) {
        if (length(f.registers[site.d])) |n| {
            if (n > capacity) site.feedback = .sized_array;
        }
    }
    if (f.optimized and before != site.feedback) f.code.tiering.invalidated = true;
    return true;
}

/// Resolve the one-number overload before creating any objects. This
/// description borrows its operands only for the allocation itself.
pub const Input = struct {
    values: []const V,
    size: u32,
    holes: bool,

    pub fn init(args: []const V) ?Input {
        if (args.len > capacity) return null;
        if (args.len == 1 and args[0].isNumber()) {
            return .{ .values = &.{}, .size = length(args[0]) orelse return null, .holes = true };
        }
        return .{ .values = args, .size = @intCast(args.len), .holes = false };
    }

    pub fn allocate(input: Input, f: *rt.Frame, small: bool) rt.Error!V {
        const vm = f.vm;
        const result = try vm.heap.plain(vm.proto(.array), .array);
        const obj = Object.from(result);
        obj.data.array = .{ .local = undefined };
        obj.items = .initBuffer(&obj.data.array.local);
        obj.elements = .embedded;
        obj.length = input.size;
        obj.array_flags.had_holes = input.holes;
        if (vm.options.dialect.native_syntax) {
            obj.observeLiteral(input.values);
            if (input.holes) obj.observeCapacity();
        }
        if (small and input.values.len == 0) {
            // Each hole still needs the prototype check on access.
            std.debug.assert(input.size <= capacity);
            obj.items.items.len = input.size;
            @memset(obj.items.items, V.empty);
        } else obj.items.appendSliceAssumeCapacity(input.values);
        f.needs_poll = true;
        vm.stats.array_allocations += 1;
        return result;
    }
};

pub fn stub(comptime small: bool) @import("jit.zig").Stub {
    return struct {
        fn run(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
            const f: *rt.Frame = @ptrCast(@alignCast(ptr));
            const vm = f.vm;
            const site = &f.code.insts[pc];
            if (!f.inline_allowed or !f.registers[site.b].is(vm.realm.array_ctor) or
                vm.needsSafepoint() or vm.options.interrupt != null or vm.options.fuel != 0 or
                vm.callLimitReached() or vm.realm.profiler.recording != null)
                return execution.arrayFallback(ptr, pc);

            const input = Input.init(f.registers[site.d..][0..site.e]) orelse return execution.arrayFallback(ptr, pc);
            if (small and input.size > capacity) {
                site.feedback = .sized_array;
                f.pc = pc;
                f.code.tiering.invalidated = true;
                vm.stats.array_size_exits += 1;
                return .deopt;
            }
            f.registers[site.a] = input.allocate(f, small) catch |err| {
                f.pc = pc;
                f.failure = err;
                return .failed;
            };
            vm.stats.inline_hits += 1;
            return .done;
        }
    }.run;
}
