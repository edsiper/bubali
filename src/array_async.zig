//! Array.fromAsync is a sequence of promise reactions. Each next(), item,
//! mapping call and close finishes before the next observable operation.
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Object = mem.Object;
const V = @import("value.zig").Value;
const b = @import("builtins.zig");
const promises = @import("promises.zig");
const iterator = @import("iterator.zig");
const arrays = @import("arrays.zig");
const objects = @import("objects.zig");
const ops = @import("operations.zig");
const eq = @import("text.zig").eq;

const Stage = enum { step, element, mapped, closing };
pub const State = struct {
    output: V,
    mapper: V,
    receiver: V,
    iterator: V = V.undef,
    source: V = V.undef,
    array: V = V.undef,
    reason: V = V.undef,
    resume_ok: V = V.undef,
    resume_err: V = V.undef,
    length: usize = 0,
    index: usize = 0,
    stage: Stage = .step,
    active: bool = false,

    pub fn mark(s: *const State, heap: *mem.Heap) !void {
        try heap.markAll(&.{ s.output, s.mapper, s.receiver, s.iterator, s.source, s.array, s.reason, s.resume_ok, s.resume_err });
    }

    fn wait(s: *State, vm: *VM, value: V, stage: Stage) Error!void {
        const wrapped = try promises.wrap(vm, value, false);
        s.stage = stage;
        try promises.then(vm, wrapped, s.resume_ok, s.resume_err, V.undef);
    }

    fn start(s: *State, vm: *VM, ctor: V, input: V) Error!void {
        if (!s.mapper.is(V.undef) and !ops.callable(s.mapper)) return vm.typeError("Invalid mapping function");
        const async_method = try vm.get(input, vm.sym(.asyncIterator).bytes());
        const method = if (async_method.nullish()) try vm.get(input, vm.sym(.iterator).bytes()) else async_method;
        if (!method.nullish()) {
            s.iterator = try iterator.fromMethod(vm, input, method);
            Object.from(s.iterator).data.iterator.async_iter = !async_method.nullish();
            s.array = if (ops.constructor(ctor)) try vm.construct(ctor, &.{}, ctor) else try vm.array(&.{});
        } else {
            s.source = try objects.box(vm, input);
            s.length = try ops.length(vm, try vm.get(s.source, "length"));
            s.array = if (ops.constructor(ctor)) try vm.construct(ctor, &.{V.int(s.length)}, ctor) else try arrays.newArray(vm, s.length);
        }
        try s.advance(vm);
    }

    fn finish(s: *State, vm: *VM) Error!void {
        try vm.set(s.array, "length", V.int(s.index));
        try promises.resolve(vm, s.output, s.array, false);
    }

    fn advance(s: *State, vm: *VM) Error!void {
        s.active = false;
        if (!s.iterator.is(V.undef)) {
            if (s.index >= arrays.max_length) {
                s.active = true;
                return vm.typeError("Array too large");
            }
            try s.wait(vm, try iterator.nextAsync(vm, s.iterator), .step);
        } else if (s.index == s.length) {
            try s.finish(vm);
        } else try s.wait(vm, try vm.getIndex(s.source, s.index), .element);
    }

    fn resumeValue(s: *State, vm: *VM, value: V, reject: bool) Error!void {
        if (s.stage == .closing) return promises.resolve(vm, s.output, s.reason, true);
        if (reject) return s.fail(vm, value);
        var item = value;
        if (s.stage == .step) {
            const r = try iterator.unpack(vm, Object.from(s.iterator).data.iterator, value, false);
            if (r.done) return s.finish(vm);
            // Async iterators deliver their values as-is. The adapter for
            // synchronous iterators has already unwrapped each element.
            item = r.value;
            s.active = true;
        }
        if (s.stage != .mapped and !s.mapper.is(V.undef)) {
            const mapped = try vm.call(s.mapper, s.receiver, &.{ item, V.int(s.index) });
            return s.wait(vm, mapped, .mapped);
        }
        try arrays.put(vm, s.array, s.index, item);
        s.index += 1;
        try s.advance(vm);
    }

    fn fail(s: *State, vm: *VM, reason: V) Error!void {
        if (s.active) {
            s.active = false;
            s.reason = reason;
            const closing = iterator.closeAsync(vm, s.iterator) catch |err| {
                if (err != error.Exception) return err;
                _ = promises.takeException(vm);
                return promises.resolve(vm, s.output, reason, true);
            };
            if (!closing.is(V.undef)) {
                s.wait(vm, closing, .closing) catch |err| {
                    if (err != error.Exception) return err;
                    _ = promises.takeException(vm);
                    return promises.resolve(vm, s.output, reason, true);
                };
                return;
            }
        }
        try promises.resolve(vm, s.output, reason, true);
    }
};

pub fn from(vm: *VM, ctor: V, args: []const V) Error!V {
    const output = try promises.pending(vm);
    const record = try vm.heap.object(V.nil, .{ .async_array = .{
        .output = output,
        .mapper = b.arg(args, 1),
        .receiver = b.arg(args, 2),
    } });
    const s = Object.from(record).data.async_array;
    s.resume_ok = try b.native(vm, .async_array, "resume", 1, record);
    s.resume_err = try b.native(vm, .async_array, "reject", 1, record);
    s.start(vm, ctor, b.arg(args, 0)) catch |err| {
        if (err != error.Exception) return err;
        try s.fail(vm, promises.takeException(vm));
    };
    return output;
}

pub fn resumeNext(vm: *VM, n: mem.Native, value: V) Error!V {
    const s = Object.from(n.data).data.async_array;
    s.resumeValue(vm, value, eq(n.name, "reject")) catch |err| {
        if (err != error.Exception) return err;
        try s.fail(vm, promises.takeException(vm));
    };
    return V.undef;
}
