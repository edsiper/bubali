//! Array methods that can run arbitrary JavaScript. Reject a changed
//! callee before consuming inputs. Once a callback has run, only the
//! remainder of the operation is eligible for an ordinary property walk.
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const arrays = @import("arrays.zig");
const execution = @import("execution.zig");
const Object = @import("heap.zig").Object;
const V = bc.Value;

pub fn canIterate(recv: V, callback: V) bool {
    if (!recv.isObject() or !callback.isObject() or Object.from(callback).functionCode() == null) return false;
    const a = Object.from(recv);
    return a.data == .array and !a.array_flags.sparse_indices and a.indexedLength() == a.itemSlice().len;
}

fn forEach(f: *rt.Frame, recv: V, callback: V, id: u32) rt.Error!void {
    const vm = f.vm;
    const a = Object.from(recv);
    const len = a.indexedLength();
    const rooted = vm.canRootCallback(callback);
    var i: usize = 0;
    {
        var inputs = [_]V{ V.undef, V.undef, recv };
        var scope = rt.CallbackScope{ .roots = .{ .values = &.{callback}, .args = &inputs } };
        if (rooted) scope.enter(vm);
        defer if (rooted) scope.leave(vm);
        while (i < len) : (i += 1) {
            // A callback can replace the backing allocation, create a hole,
            // change the prototype or convert an element into an accessor.
            if (a.header.revision != id or a.array_flags.sparse_indices or i >= a.indexedLength() or
                i >= a.itemSlice().len or a.itemSlice()[i].is(V.empty)) break;
            inputs[0] = a.itemSlice()[i];
            inputs[1] = V.int(i);
            _ = try execution.nativeCallback(vm, callback, &inputs);
        }
    }
    if (i != len) {
        vm.stats.iteration_resumes += 1;
        f.code.insts[f.pc].feedback = .generic;
        f.code.tiering.invalidated = true;
        // The ordinary property walk may itself call arbitrary getters.
        try arrays.finishForEach(vm, recv, callback, i, len, rooted);
        f.deopt_requested = true;
        return;
    }
    vm.stats.packed_iterations += 1;
}

pub fn stub(comptime op: bc.Intrinsic) @import("jit.zig").Stub {
    const sorting = op == .array_sort;
    return struct {
        fn run(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
            const f: *rt.Frame = @ptrCast(@alignCast(ptr));
            const vm = f.vm;
            const ins = &f.code.insts[pc];
            const target = f.registers[ins.b];
            const recv = f.registers[ins.c];
            const callback = f.registers[ins.d];
            if (!f.inline_allowed or vm.callLimitReached() or vm.options.fuel != 0 or vm.options.interrupt != null or
                vm.needsSafepoint() or ins.feedback == .generic or vm.realm.profiler.recording != null)
                return execution.callFallback(ptr, pc);
            f.pc = pc;
            f.needs_poll = true;
            const eligible = if (sorting) arrays.canSortPacked(recv, callback) else canIterate(recv, callback);
            if (!eligible or !target.isObject() or Object.from(target).header.revision != ins.builtinCall().revision or
                Object.from(target).realm != vm.realm)
            {
                ins.feedback = .generic;
                f.code.tiering.invalidated = true;
                return .deopt;
            }
            const id = if (sorting) 0 else vm.heap.revision(Object.from(recv)) orelse return execution.callFallback(ptr, pc);
            // Retain the native frame for stack capture. Only a scope
            // holding all live inputs can release this collection block.
            {
                const saved = f.callback;
                vm.call_depth += 1;
                vm.gc_block += 1;
                const record = rt.NativeFrame{ .native = Object.from(target).data.native, .construct = false };
                f.callback = &record;
                defer {
                    f.callback = saved;
                    vm.gc_block -= 1;
                    vm.call_depth -= 1;
                }
                const outcome = if (sorting) arrays.sortPacked(vm, recv, callback) else forEach(f, recv, callback, id);
                outcome catch |err| {
                    f.failure = err;
                    return .failed;
                };
            }
            if (sorting) vm.stats.packed_sorts += 1;
            vm.stats.inline_hits += 1;
            return execution.finishFastCall(f, ins.a, if (sorting) recv else V.undef);
        }
    }.run;
}
