//! Explicitly enabled developer-shell intrinsics. Only the operations
//! named in bytecode.ShellIntrinsic are recognized by the parser.
const std = @import("std");
const rt = @import("vm.zig");
const bc = @import("bytecode.zig");
const mem = @import("heap.zig");
const objects = @import("objects.zig");
const ops = @import("operations.zig");
const text = @import("text.zig");
const V = bc.Value;
const VM = rt.Engine;
const Error = rt.Error;

// Bubali uses binary64 values in both tiers, never tagged small integers.
// Model V8's 31-bit small-integer diagnostic for local arithmetic. A
// floating operation can produce an exact integer without taking the
// integer path. Keep that provenance in a shadow bank when the embedding
// opts in. Ordinary frames have no extra instructions or registers.
pub fn tracks(op: bc.Op) bool {
    return switch (op) {
        .add, .sub, .mul, .div, .mod, .pow, .move, .init_local, .read_local, .write_local, .read_up, .band, .bor, .bxor, .shl, .shr, .ushr, .bnot, .constant, .argument, .read_global, .get, .call, .intrinsic => true,
        else => false,
    };
}
fn small(value: V, hint: V) bool {
    return !hint.is(V.no) and value.isSmallInteger();
}

pub fn record(f: *rt.Frame, ins: bc.Inst) void {
    const values = f.registers;
    const hints = values + f.code.regs / 2;
    const op: bc.Op = @fromBackingInt(@intCast(ins.d));
    if (op == .init_global or op == .write_global) {
        if (f.vm.realm.lexical.getPtr(f.code.keys[ins.a])) |binding| {
            binding.double_hint = hints[ins.b].is(V.no);
        }
        return;
    }
    hints[ins.a] = switch (op) {
        .read_global => if (f.vm.realm.lexical.get(f.code.keys[ins.b])) |binding| V.boolean(!binding.double_hint) else V.undef,
        .move, .init_local, .read_local, .write_local => hints[ins.b],
        .add, .sub, .mul, .div, .mod => V.boolean(small(values[ins.b], hints[ins.b]) and small(values[ins.c], hints[ins.c])),
        .pow => V.no,
        .intrinsic => switch (@as(bc.ShellIntrinsic, @fromBackingInt(@intCast(ins.b)))) {
            .AllocateHeapNumber => V.no,
            .VerifyType => hints[ins.c],
            else => V.undef,
        },
        else => V.undef,
    };
}

fn privateMember(vm: *VM, receiver: V, key: V) Error!V {
    if (!receiver.isObject() or !key.isString()) return vm.typeError("Invalid private member lookup");
    const name = key.bytes();
    const props = &mem.Object.from(receiver).props;
    var selected: ?mem.Name = null;
    for (props.keys()) |property| {
        if (!objects.private(property)) continue;
        const split = std.mem.findScalar(u8, property, ':') orelse continue;
        if (!text.eq(name, property[split + 1 ..])) continue;
        if (selected != null) return vm.fail(.err, try std.fmt.allocPrint(vm.temp(), "The object's class declares more than one private member named {s}", .{name}));
        selected = property;
    }
    if (selected) |prop| return vm.get(receiver, prop);
    return vm.fail(.err, try std.fmt.allocPrint(vm.temp(), "Cannot read private member {s} from an object whose class did not declare it", .{name}));
}

fn repl(vm: *VM, input: V) Error!V {
    if (!input.isString()) return vm.typeError("Expected REPL source");
    if (vm.callLimitReached()) return vm.rangeError("Maximum eval depth exceeded");
    vm.call_depth += 1;
    defer vm.call_depth -= 1;
    var arena = std.heap.ArenaAllocator.init(vm.heap.payloadAllocator());
    defer arena.deinit();
    const a = arena.allocator();
    vm.freshDiagnostic();
    const source = try a.dupe(u8, try text.wtf8(vm.temp(), input.bytes()));
    const code = @import("compiler.zig").compileScript(vm.syntax.allocator(), a, source, "<repl>", &vm.diagnostic, false, vm.options.dialect, true, .v3) catch |err| {
        try vm.keepDiagnostic();
        if (err == error.SyntaxError) return vm.fail(.syntax_error, vm.diagnostic.message);
        return err;
    };
    try vm.adopt(&arena, code, null);
    defer vm.releaseCode(code);
    return @import("execution.zig").startRepl(vm, code);
}

/// Discard diagnostic feedback only once no native code can return into
/// this image. Preserve the cache allocations referenced by other callers.
pub fn retire(vm: *VM, code: *bc.Code) void {
    if (code.optimized_depth != 0 or !code.tiering.retire_image) return;
    if (code.optimized) |img| img.destroy(vm.a);
    code.optimized = null;
    code.tiering.invalidated = false;
    code.tiering.retire_image = false;
    if (!code.tiering.clear_feedback) return;
    code.tiering.clear_feedback = false;
    @import("jit_resume.zig").Retry.clear(code);
    code.peak_backedges = 0;
    @memset(code.globals, .{});
    for (code.insts) |*ins| {
        ins.feedback = .cold;
        ins.indexed = .dense;
        if (ins.slot == .mask_exponent) ins.record(.empty, 0);
        if (ins.cache()) |cache| {
            if (cache.paths) |paths| paths.destroy(vm.a);
            cache.clearFeedback();
        }
        if (ins.op == .call or ins.op == .construct or ins.op == .iterator) {
            ins.flags.samples = 0;
            if (ins.evalScope() == null) ins.record(.empty, 0);
            if (ins.extra_targets != 0) code.owner.?.extra.items[ins.extra_targets - 1] = .{};
        }
    }
}

fn dropOptimized(vm: *VM, code: *bc.Code, clear: bool) void {
    code.heat = 0;
    if (code.tiering.request == .next) code.tiering.request = .normal;
    code.tiering.retire_image = true;
    code.tiering.clear_feedback = code.tiering.clear_feedback or clear;
    var active = vm.frame;
    while (active) |frame| : (active = frame.parent) {
        if (frame.code != code) continue;
        // A getter or conversion can request deoptimization while an
        // inline exit is reconstructing the caller's baseline activation.
        frame.recovering_inline = false;
        if (frame.optimized) frame.deopt_requested = true;
    }
    retire(vm, code);
}

fn canTier(vm: *VM, code: *bc.Code) bool {
    return bc.supported and (vm.options.jit == .auto or vm.options.jit == .optimized) and code.tiering.request != .never;
}

/// Report the common bits in the pinned mjsunit harness. The native
/// backends do not identify themselves as either Maglev or TurboFan.
fn status(vm: *VM, code: *bc.Code) V {
    var flags: u32 = 1; // is a JS function
    if (!canTier(vm, code)) flags |= 1 << 1;
    if (code.tiering.request == .next) flags |= 1 << 7;
    if (code.tiering.retire_image) flags |= 1 << 13;
    if (code.optimized != null and !code.tiering.retire_image and !code.tiering.invalidated and canTier(vm, code)) {
        flags |= 1 << 3;
    } else if (code.baseline != null and vm.options.jit != .off) {
        flags |= 1 << 14;
    } else if (code.activated) {
        flags |= 1 << 6;
    } else flags |= 1 << 17;
    var active = vm.frame;
    while (active) |frame| : (active = frame.parent) {
        if (frame.code != code) continue;
        flags |= 1 << 10;
        if (!frame.optimized) flags |= if (code.baseline != null and vm.options.jit != .off) @as(u32, 1 << 16) else @as(u32, 1 << 15);
        break;
    }
    return V.int(flags);
}

fn control(f: *rt.Frame, op: bc.ShellIntrinsic, input: V) Error!V {
    const vm = f.vm;
    switch (op) {
        .OptimizeOsr => {
            if (!f.optimized and canTier(vm, f.code)) {
                f.code.heat = @max(f.code.heat, vm.tier_threshold);
                f.deoptimized = false;
                f.needs_poll = true;
            }
            return V.undef;
        },
        .DeoptimizeNow, ._DeoptimizeNow => {
            if (f.optimized) dropOptimized(vm, f.code, false);
            return V.undef;
        },
        else => {},
    }
    const code = if (input.isObject()) mem.Object.from(input).functionCode() else null;
    if (code == null and op == .GetOptimizationStatus) return V.zero;
    // Exported Wasm functions have no JS feedback or JS optimized code to retire.
    if (code == null and op == .DeoptimizeFunction and @import("wasm/store.zig").isFunction(input)) return V.undef;
    const target = code orelse return vm.typeError("Expected a JavaScript function");
    switch (op) {
        .GetOptimizationStatus => return status(vm, target),
        .PrepareFunctionForOptimization, .EnsureFeedbackVectorForFunction => try target.activate(vm),
        .OptimizeFunctionOnNextCall => if (canTier(vm, target)) {
            try target.activate(vm);
            target.tiering.request = .next;
            target.heat = @max(target.heat, vm.tier_threshold);
        },
        .NeverOptimizeFunction => {
            target.tiering.request = .never;
            dropOptimized(vm, target, false);
        },
        .DeoptimizeFunction, .ClearFunctionFeedback => dropOptimized(vm, target, op == .ClearFunctionFeedback),
        else => unreachable,
    }
    return V.undef;
}

// Move existing indexed values into the actual property dictionary.
// Allocate the keys and reserve the table before removing the prefix.
// No user getters run, and an allocation failure leaves every value live.
fn normalizeElements(vm: *VM, value: V) Error!V {
    if (!value.isObject()) return value;
    const obj = mem.Object.from(value);
    if (obj.data != .array and obj.data != .ordinary and obj.data != .error_object) return value;
    if (obj.array_flags.profile == .dictionary) return value;
    const dict = try obj.dictionaryStorage(vm.a);
    if (obj.data == .array and obj.itemSlice().len != 0) {
        var count: usize = 0;
        for (obj.itemSlice()) |v| count += @intFromBool(!v.is(V.empty));
        try dict.ensureUnusedCapacity(vm.heap.payloadAllocator(), count);
        const keys = try vm.temp().alloc([]const u8, count);
        var initialized: usize = 0;
        errdefer for (keys[0..initialized]) |s| vm.heap.payloadAllocator().free(s);
        for (obj.itemSlice(), 0..) |v, i| {
            if (v.is(V.empty)) continue;
            keys[initialized] = try std.fmt.allocPrint(vm.heap.payloadAllocator(), "{d}", .{i});
            initialized += 1;
        }
        var key: usize = 0;
        for (obj.itemSlice()) |v| {
            if (v.is(V.empty)) continue;
            dict.putAssumeCapacityNoClobber(keys[key], .{
                .value = v,
                .writable = !obj.array_flags.frozen,
                .configurable = !obj.array_flags.sealed,
            });
            key += 1;
        }
        if (obj.elementStorage() == .dynamic) obj.itemList().deinit(vm.heap.payloadAllocator());
        obj.itemList().* = .empty;
        obj.data.array.elements = .dynamic;
        obj.array_flags.store_barrier = obj.array_flags.frozen;
    }
    obj.array_flags.sparse_indices = true;
    obj.array_flags.profile = .dictionary;
    obj.array_flags.initial_dense = false;
    return value;
}

// Developer queries classify current contents. The physical element
// buffer stores tagged Values even for all-integer JavaScript arrays.
const Elements = struct {
    kind: mem.Object.ElementProfile = .smi,
    holes: bool = false,

    fn add(self: *Elements, v: V) void {
        if (v.is(V.empty)) self.holes = true else self.kind = self.kind.include(v);
    }

    fn query(value: V, which: bc.ShellIntrinsic) V {
        if (!value.isObject()) return V.no;
        const o = mem.Object.from(value);
        if (which == .HasSloppyArgumentsElements) return V.boolean(o.data == .arguments and o.itemSlice().len != 0);
        var elem = Elements{ .kind = o.array_flags.profile };
        if (o.data == .array) {
            // An unmaterialized tail larger than a contiguous backing
            // store is sparse even if no values were assigned in it.
            if (o.indexedLength() > (1 << 25) and o.itemSlice().len < o.indexedLength()) elem.kind = .dictionary;
            elem.holes = o.array_flags.had_holes or o.itemSlice().len != o.indexedLength();
            var has_undefined = false;
            for (o.itemSlice()) |v| {
                elem.add(v);
                has_undefined = has_undefined or v.is(V.undef);
            }
            if (elem.kind == .double and has_undefined) elem.holes = true;
        } else if (o.data != .ordinary and o.data != .error_object) {
            return V.no;
        } else if (elem.kind != .dictionary) elem.kind = .object;
        var limit: usize = 0;
        var count: usize = 0;
        for (o.props.keys(), 0..) |key, i| {
            if (objects.arrayIndex(key)) |index| {
                const d = o.props.at(i);
                // An array index in property storage is sparse, even
                // when the property itself has the default attributes.
                if (o.data == .array or d.accessor or !d.writable or !d.enumerable or !d.configurable) {
                    elem.kind = .dictionary;
                    break;
                }
                limit = @max(limit, @as(usize, index) + 1);
                count += 1;
                elem.add(d.value);
            }
        }
        if (o.data == .ordinary or o.data == .error_object) {
            elem.holes = true;
            if (limit >= 1024 + count) elem.kind = .dictionary;
        }
        return V.boolean(switch (which) {
            .HasFastElements => elem.kind != .dictionary,
            .HasPackedElements => !elem.holes and elem.kind == .object,
            .HasObjectElements => elem.kind == .object,
            .HasDoubleElements => elem.kind == .double,
            .HasSmiElements => elem.kind == .smi,
            .HasDictionaryElements => elem.kind == .dictionary,
            .HasHoleyElements => elem.holes and elem.kind != .dictionary,
            else => unreachable,
        });
    }
};

// A callable host object has its own object prototype and no Function
// properties. The target name stays live and is resolved on each call.
fn shellCallable(vm: *VM, target: V) Error!V {
    const proto = try vm.object(.object, .ordinary);
    const value = try vm.heap.object(proto, .{ .native = .{ .name = "", .family = .shell_callable, .data = target } });
    if (target.is(V.undef)) {
        vm.protectors.no_html_dda = false;
        mem.Object.from(value).flags.html_dda = true;
    }
    return value;
}

fn apply(vm: *VM, inputs: *const [5]V) Error!V {
    const start = inputs[3];
    const count = inputs[4];
    if (!start.isSmallInteger() or !count.isSmallInteger() or start.asNum() < 0 or count.asNum() < 0)
        return vm.typeError("Expected a nonnegative argument range");
    const offset: usize = @intFromFloat(start.asNum());
    const n: usize = @intFromFloat(count.asNum());
    if (n > 16 * 1024 * 1024) return vm.rangeError("Too many arguments");
    const args = try vm.temp().alloc(V, n);
    for (args, 0..) |*item, i| item.* = try vm.getIndex(inputs[2], i + offset);
    return vm.call(inputs[0], inputs[1], args);
}

pub fn invoke(f: *rt.Frame, ins: bc.Inst) Error!V {
    const op: bc.ShellIntrinsic = @fromBackingInt(@intCast(ins.b));
    const input = if (ins.c == bc.none) V.undef else f.registers[ins.c];
    return switch (op) {
        .FunctionGetScriptSource, .FunctionGetSourceCode, .FunctionGetScriptSourcePosition => @import("script_source.zig").read(f.vm, input, op),
        .GetInitializerFunction => @import("script_source.zig").initializer(f.vm, input),
        .DebugCollectCoverage => @import("coverage.zig").collect(f.vm),
        .DebugToggleBlockCoverage, .DebugTogglePreciseCoverage => @import("coverage.zig").toggle(f.vm, op, input),
        .GetUndetectable => shellCallable(f.vm, V.undef),
        .GetCallable => if (input.isString()) shellCallable(f.vm, input) else f.vm.typeError("Expected a global function name"),
        .Apply => apply(f.vm, f.registers[ins.c..][0..5]),
        .Call => unreachable, // lowered to a normal call
        .GetProperty => f.vm.get(input, (try ops.toKey(f.vm, f.registers[ins.d])).bytes()),
        .IsEfficiencyModeEnabled => V.boolean(f.vm.efficiencyMode()),
        .SetBatterySaverMode => blk: {
            if (f.vm.options.battery_saver_mode != null) break :blk V.no;
            f.vm.battery_saver = input.is(V.yes);
            f.vm.refreshTierThreshold();
            break :blk V.yes;
        },
        .SetPriorityBestEffort, .SetPriorityUserVisible, .SetPriorityUserBlocking => blk: {
            f.vm.priority = switch (op) {
                .SetPriorityBestEffort => .best_effort,
                .SetPriorityUserVisible => .user_visible,
                .SetPriorityUserBlocking => .user_blocking,
                else => unreachable,
            };
            f.vm.refreshTierThreshold();
            break :blk V.undef;
        },
        // All Bubali numbers are IEEE doubles. The number_hint instruction
        // records the requested non-Smi representation for the debugger.
        .AllocateHeapNumber => V.zero,
        .VerifyType => if (f.vm.heap.verifyObject(input)) input else f.vm.typeError("Inconsistent heap value"),
        .MajorGCForCompilerTesting => blk: {
            try f.vm.collect();
            break :blk V.undef;
        },
        .CompleteInobjectSlackTracking => blk: {
            // Inline capacity is fixed at object creation in this engine.
            // There is no delayed shrinking phase. Verify that this object
            // already has storage covering its complete current layout.
            if (!input.isObject() or !f.vm.heap.verifyObject(input)) return f.vm.typeError("Expected a valid object");
            const obj = mem.Object.from(input);
            if (obj.props.layout) |layout| {
                if (layout.capacity() < obj.props.count()) return f.vm.typeError("Insufficient property storage");
            }
            break :blk V.undef;
        },
        .Is64Bit => V.boolean(@bitSizeOf(usize) == 64),
        .MaxSmi => V.int((1 << 30) - 1),
        .IsJSReceiver => V.boolean(input.isObject()),
        .IsArray => V.boolean(input.isObject() and mem.Object.from(input).data == .array),
        .SymbolIsPrivate => V.boolean(input.tag() == .symbol and objects.privateSymbol(input.bytes())),
        .ToLength => V.int(try ops.length(f.vm, input)),
        .ToName => ops.toKey(f.vm, input),
        .ToString => if (input.isString()) input else f.vm.str(try f.vm.string(input)),
        .ToNumber => V.num(try f.vm.number(input)),
        .FlattenString => if (input.isString()) input else f.vm.typeError("Expected a string"),
        .ConstructDouble => blk: {
            const high: u64 = text.toUint32(try f.vm.number(input));
            const low = text.toUint32(try f.vm.number(f.registers[ins.d]));
            break :blk V.num(@bitCast((high << 32) | low));
        },
        .NormalizeElements => normalizeElements(f.vm, input),
        .IsUndefinedDoubleEnabled => V.yes,
        .HasFastElements, .HasPackedElements, .HasObjectElements, .HasDoubleElements, .HasSmiElements, .HasDictionaryElements, .HasHoleyElements, .HasSloppyArgumentsElements => Elements.query(input, op),
        .CreatePrivateSymbol => blk: {
            if (!input.isString()) return f.vm.typeError("Expected a private symbol description");
            f.vm.symbol_counter += 1;
            const key = try std.fmt.allocPrint(f.vm.temp(), "\xfe@{d}:{s}", .{ f.vm.symbol_counter, input.bytes() });
            break :blk f.vm.heap.string(key, true);
        },
        .HasOwnConstDataProperty => blk: {
            if (!input.isObject()) break :blk V.no;
            const obj = mem.Object.from(input);
            const key = try ops.toKey(f.vm, f.registers[ins.d]);
            if (objects.arrayIndex(key.bytes()) != null) break :blk V.no;
            const index = obj.props.getIndex(key.bytes()) orelse break :blk V.no;
            const desc = obj.props.at(index);
            if (desc.accessor) break :blk V.undef;
            if (obj.props.sharedKeys()) |layout| break :blk V.boolean(!layout.wasStored(index));
            break :blk V.boolean(!desc.metadata.changed);
        },
        .HasFastProperties => V.boolean(input.isObject() and mem.Object.from(input).props.fast()),
        .HaveSameMap => blk: {
            const other = f.registers[ins.d];
            break :blk V.boolean(input.isObject() and other.isObject() and mem.Object.from(input).sameLayout(mem.Object.from(other)));
        },
        .HeapObjectVerify => blk: {
            if (!f.vm.heap.verifyObject(input)) return f.vm.typeError("Inconsistent heap object");
            break :blk V.yes;
        },
        .SetAllocationTimeout => blk: {
            const timeout = f.registers[ins.d];
            if (!input.isSmallInteger() or !timeout.isSmallInteger())
                return f.vm.typeError("Expected two integer allocation counts");
            const heap = &f.vm.heap;
            heap.target_interval = if (input.asNum() > 0) @intFromFloat(input.asNum()) else f.vm.options.gc_interval;
            heap.scheduleCollection(if (timeout.asNum() > 0) @intFromFloat(timeout.asNum()) else 0);
            break :blk V.undef;
        },
        .RegexpTypeTag, .RegexpQuickCheckRejects => blk: {
            if (!input.isObject() or mem.Object.from(input).data != .regexp)
                return f.vm.typeError("Expected a RegExp");
            const program = mem.Object.from(input).data.regexp.program;
            if (op == .RegexpTypeTag) {
                const native = program.cache.image != null or program.cache.wide != null;
                break :blk f.vm.str(if (program.ordered != null) "LINEAR" else if (native) "NATIVE" else "BYTECODE");
            }
            const subject = f.registers[ins.d];
            if (!subject.isString()) return f.vm.typeError("Expected a string");
            break :blk V.boolean(@import("jit_pattern.zig").quickRejects(program, subject.bytes(), 0));
        },
        .InYoungGeneration => blk: {
            if (input.isNumber() or input.tag() == .primitive) break :blk V.no;
            const header = input.ptr(@import("value.zig").Header);
            break :blk V.boolean(header.kind != .literal and !header.old);
        },
        .IsSmi, ._IsSmi => V.boolean(small(input, f.registers[ins.c + f.code.regs / 2])),
        .CreateIterResultObject => @import("iterator.zig").result(f.vm, .{
            .value = input,
            .done = @import("operations.zig").truthy(f.registers[ins.d]),
        }),
        .GetPrivateMember => privateMember(f.vm, input, f.registers[ins.d]),
        .RuntimeEvaluateREPL => repl(f.vm, input),
        .GetAbstractModuleSource => @import("modules.zig").sourceConstructor(f.vm),
        .ArraySpeciesProtector => V.boolean(f.vm.protectors.array_species),
        .PromiseSpeciesProtector => V.boolean(f.vm.protectors.promise_species),
        .RegExpSpeciesProtector => V.boolean(f.vm.protectors.regexp_species),
        .TypedArraySpeciesProtector => V.boolean(f.vm.protectors.typed_species),
        .ArrayIteratorProtector => V.boolean(f.vm.protectors.array_iterator),
        .MapIteratorProtector => V.boolean(f.vm.protectors.map_iterator),
        .SetIteratorProtector => V.boolean(f.vm.protectors.set_iterator),
        .StringIteratorProtector => V.boolean(f.vm.protectors.string_iterator),
        .StringWrapperToPrimitiveProtector => V.boolean(f.vm.protectors.string_wrapper),
        .IsConcatSpreadableProtector => V.boolean(f.vm.protectors.concat_spreadable),
        .NoElementsProtector => V.boolean(f.vm.protectors.no_elements),
        .OptimizeObjectForAddingMultipleProperties => blk: {
            const count = f.registers[ins.d];
            if (!input.isObject() or !count.isSmallInteger() or count.asNum() < 0) return f.vm.typeError("Expected object and nonnegative property count");
            const obj = mem.Object.from(input);
            if (obj.data == .ordinary) {
                const storage = try obj.dictionaryStorage(f.vm.a);
                try storage.ensureUnusedCapacity(f.vm.heap.payloadAllocator(), @intFromFloat(count.asNum()));
            }
            break :blk input;
        },
        .AbortJS => {
            // Developer tests need a fatal assertion that cannot become a
            // caught exception or a handled promise rejection. Unwind to
            // the embedding instead of aborting the host process.
            if (f.vm.options.error_output) |out| {
                const message = if (input.isString()) try text.utf8(f.vm.temp(), input.bytes()) else "JavaScript assertion failed";
                out.print("AbortJS: {s}\n", .{message}) catch return error.WriteFailed;
            }
            return error.Terminated;
        },
        .AtomicsNumWaitersForTesting, .AtomicsNumUnresolvedAsyncPromisesForTesting => @import("shared.zig").countWaiters(
            f.vm,
            input,
            f.registers[ins.d],
            op == .AtomicsNumUnresolvedAsyncPromisesForTesting,
        ),
        .SetAllowAtomicsWait => blk: {
            f.vm.allow_atomics_wait = ops.truthy(input);
            break :blk V.undef;
        },
        .ArrayBufferMaxByteLength => V.int(@import("byte_storage.zig").limit),
        .ArrayBufferSetDetachKey => blk: {
            try @import("buffers.zig").setDetachKey(f.vm, input, f.registers[ins.d]);
            break :blk V.undef;
        },
        .ArrayBufferDetach => blk: {
            try @import("buffers.zig").detachWithKey(f.vm, input, if (ins.d != bc.none) f.registers[ins.d] else V.undef);
            break :blk V.undef;
        },
        .CreateAsyncFromSyncIterator => @import("iterator.zig").asyncFromSync(f.vm, input),
        .EnqueueMicrotask => @import("builtins.zig").queueMicrotask(f.vm, input),
        .GetGeneratorScopeCount => @import("generator_scopes.zig").count(f.vm, input),
        .GetGeneratorScopeDetails => @import("generator_scopes.zig").details(f.vm, input, f.registers[ins.d]),
        .SetGeneratorScopeVariableValue => @import("generator_scopes.zig").set(f.vm, f.registers[ins.c..][0..4]),
        .GeneratorGetFunction => if (input.isObject() and mem.Object.from(input).data == .generator)
            mem.Object.from(input).data.generator.callee
        else
            f.vm.typeError("Expected a generator"),
        .PerformMicrotaskCheckpoint => blk: {
            try @import("promises.zig").checkpoint(f.vm);
            break :blk V.undef;
        },
        else => control(f, op, input),
    };
}
