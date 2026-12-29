//! Straight-line return expressions at call sites with many targets.
//! Plans contain only argument and constant indices. A dynamic failure
//! can retry from the actual function entry, including normal feedback.
const bc = @import("bytecode.zig");
const V = bc.Value;
const Object = @import("heap.zig").Object;
const VM = @import("vm.zig").Engine;
const ops = @import("operations.zig");
const String = @import("value.zig").String;
const text = @import("text.zig");
const Plan = @This();

const Term = struct {
    op: bc.Op = .ret,
    rhs: u8 = missing,

    inline fn apply(t: Term, code: *const bc.Code, args: []const V, lhs: V) ?V {
        if (t.op == .ret) return lhs;
        const y = operand(code, args, t.rhs);
        if (!lhs.isNumber() or !y.isNumber()) return null;
        return @import("arithmetic.zig").binary(t.op, lhs.asNum(), y.asNum());
    }
};

state: enum(u8) { unknown, skip, scan, direct, choice } = .unknown,
lhs: u8 = missing,
first: Term = .{},
second: Term = .{},
last: union { term: Term, arms: [2]u8 } = .{ .term = .{} },

// One byte selects an argument, a constant in the callee's own pool,
// undefined or a previous result. A missing selector includes the TDZ.
// Different results have different selectors, even after a register copy.
const constant = 64;
const undef = 128;
const result_base = undef;
const missing = 255;

pub fn analyze(code: *const bc.Code) Plan {
    if (!code.simple_parameters or code.field_init or code.call_sites > 1 or
        code.insts.len > 32 or code.regs > 32 or code.boxed.len != 0) return .{ .state = .skip };
    return expression(code) orelse .{ .state = .scan };
}

const Registers = [32]u8;

// Do not discard a read of an uninitialized binding, even if unused.
fn resolve(regs: *Registers, ins: *const bc.Inst) bool {
    const a = ins.a;
    const b = ins.b;
    switch (ins.op) {
        .declare_local => regs[a] = if (b == 1) undef else missing,
        .constant => {
            if (b >= constant) return false;
            regs[a] = @intCast(constant + b);
        },
        .argument => {
            if (b >= constant) return false;
            regs[a] = @intCast(b);
        },
        .move => regs[a] = regs[b],
        .init_local, .read_local => {
            if (regs[b] == missing) return false;
            regs[a] = regs[b];
        },
        else => return false,
    }
    return true;
}

// Each arm must return an argument or literal after local copies.
// Follow only forward jumps so the analysis is bounded by the body size.
fn arm(code: *const bc.Code, initial: Registers, first: usize) ?u8 {
    var regs = initial;
    var pc = first;
    while (pc < code.insts.len) : (pc += 1) {
        const ins = &code.insts[pc];
        switch (ins.op) {
            .ret => return if (regs[ins.a] <= undef) regs[ins.a] else null,
            .jump => {
                if (ins.a <= pc) return null;
                pc = ins.a - 1;
            },
            else => if (!resolve(&regs, ins)) return null,
        }
    }
    return null;
}

// Record at most three binary operations on one accumulator. The
// final term can instead select one of two return values. Requiring
// every intermediate result to feed the next operation keeps all
// potentially observable conversions in their original order.
fn expression(code: *const bc.Code) ?Plan {
    var regs: Registers = @splat(missing);
    var plan = Plan{ .state = .direct };
    var count: u8 = 0;
    for (code.insts, 0..) |*ins, pc| {
        switch (ins.op) {
            .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .ushr, .eq, .ne, .strict_eq, .strict_ne, .lt, .le, .gt, .ge => {
                const lhs = regs[ins.b];
                const rhs = regs[ins.c];
                if (lhs == missing or rhs > undef) return null;
                if (count == 0) plan.lhs = lhs else if (lhs != result_base + count) return null;
                const t = Term{ .op = ins.op, .rhs = rhs };
                switch (count) {
                    0 => plan.first = t,
                    1 => plan.second = t,
                    2 => plan.last = .{ .term = t },
                    else => return null,
                }
                count += 1;
                regs[ins.a] = result_base + count;
            },
            .ret, .if_false, .if_true => {
                const input = regs[ins.a];
                if (input == missing) return null;
                if (count == 0) plan.lhs = input else if (input != result_base + count) return null;
                if (ins.op != .ret) {
                    if (count >= 3 or ins.b <= pc) return null;
                    const fallthrough = arm(code, regs, pc + 1) orelse return null;
                    const taken = arm(code, regs, ins.b) orelse return null;
                    plan.state = .choice;
                    plan.last = .{ .arms = if (ins.op == .if_false) .{ taken, fallthrough } else .{ fallthrough, taken } };
                }
                return plan;
            },
            else => if (!resolve(&regs, ins)) return null,
        }
    }
    return null;
}

inline fn operand(code: *const bc.Code, args: []const V, id: u8) V {
    if (id == undef) return V.undef;
    if (id >= constant) return code.constants[id - constant];
    return if (id < args.len) args[id] else V.undef;
}

pub inline fn run(plan: Plan, code: *const bc.Code, args: []const V) ?V {
    var v = operand(code, args, plan.lhs);
    if (v.is(V.empty)) return null;
    if (plan.first.op != .ret) {
        v = plan.first.apply(code, args, v) orelse return null;
        if (plan.second.op != .ret) v = plan.second.apply(code, args, v) orelse return null;
    }
    if (plan.state == .choice) {
        const choose = ops.truthy(v);
        const out = operand(code, args, plan.last.arms[@intFromBool(choose)]);
        return if (out.is(V.empty)) null else out;
    }
    return plan.last.term.apply(code, args, v);
}

/// A global cache holds a weak slot address. Both parts of its validity
/// check must precede the dereference, even when the name is an intrinsic.
pub fn globalSlot(vm: *const VM, code: *const bc.Code, index: bc.Index) ?*V {
    if (index >= code.globals.len) return null;
    const slot = code.globals[index];
    if (slot.realm != @intFromPtr(vm.realm) or slot.epoch != vm.realm.global_epoch or slot.address == 0) return null;
    const value: *V = @ptrFromInt(slot.address);
    return if (value.is(V.empty)) null else value;
}

pub fn global(vm: *const VM, code: *const bc.Code, index: bc.Index) ?V {
    const value = globalSlot(vm, code, index) orelse return null;
    return value.*;
}

// Built-in constructors can supply an own numeric constant such as
// Number.MIN_VALUE. The caller must still check the realm and use
// valuePtr to reject accessors. Stores require an ordinary receiver.
pub inline fn directField(o: *const Object, write: bool) bool {
    return o.data == .ordinary or (!write and o.data == .native and o.data.native.family == .constructor);
}

pub fn get(vm: *const VM, code: *const bc.Code, ins: *const bc.Inst, base: V) ?V {
    if (ins.d != bc.none or ins.e == 0) return null;
    const key = code.constants[ins.e - 1];
    if (!key.isString()) return null;
    const name = key.bytes();
    if (base.isString() and text.eq(name, "length")) return V.int(base.ptr(String).length);

    if (!base.isObject() or base.is(vm.realm.global) or base.is(vm.realm.bindings())) return null;
    const obj = Object.from(base);
    if (obj.realm != vm.realm) return null;
    if (obj.data == .array and text.eq(name, "length")) return V.int(obj.indexedLength());
    if (!directField(obj, false)) return null;
    const slot = obj.props.valuePtr(name, false) orelse return null;
    return if (slot.is(V.empty)) null else slot.*;
}

/// One forward path can contain at most one call. The only supported
/// writes go to unlinked registers. A temporary decimal string can be
/// inspected there, but returning it requires normal entry and allocation.
pub const Temporary = struct {
    string: String = undefined,
    bytes: [64]u8 = undefined,
    value: V = V.empty,

    pub fn returned(temp: *const Temporary, v: V) ?V {
        if (v.is(V.empty) or v.is(temp.value)) return null;
        return v;
    }

    pub fn call(temp: *Temporary, vm: *VM, regs: [*]const V, ins: *const bc.Inst) ?V {
        if (ins.tail or ins.e == bc.none or ins.d == bc.none or ins.evalScope() != null or
            vm.options.max_call_depth -| vm.call_depth < 2 or !vm.nativeRoom(2)) return null;
        const method = regs[ins.b];
        const inputs = regs[ins.d..][0..ins.e];
        const math = @import("jit_math_call.zig");
        if (math.classify(vm, method, ins.e)) |op| return math.compute(op, &.{}, inputs);
        if (inputs.len != 1 or !method.isObject()) return null;
        const obj = Object.from(method);
        if (obj.realm != vm.realm or obj.data != .native) return null;
        const native = obj.data.native;
        if (native.family != .constructor) return null;
        const v = inputs[0];
        if (text.eq(native.name, "Boolean")) return V.boolean(ops.truthy(v));
        if (text.eq(native.name, "Number") and v.isNumber()) return v;
        if (!text.eq(native.name, "String")) return null;
        if (v.isString()) return v;
        if (!v.isNumber()) return null;
        if (ops.numberLiteral(v.asNum())) |hit| return hit;
        const digits = text.number(&temp.bytes, v.asNum());
        temp.string = .{ .header = .{ .kind = .literal }, .data = digits, .length = digits.len };
        temp.value = V.ref(.string, &temp.string);
        return temp.value;
    }
};

/// A sort can project a numeric argument or the same data property on
/// both arguments. Each property read must reach the subtraction. A discarded
/// property read might otherwise hide a getter or an exception.
pub const Difference = struct { descending: bool, key: ?V };

pub fn difference(code: *const bc.Code) ?Difference {
    if (!code.simple_parameters or code.field_init or code.call_sites != 0 or
        code.insts.len > 32 or code.regs > 32 or code.boxed.len != 0) return null;
    var regs: Registers = @splat(missing);
    const projected = result_base + 1;
    const diff = projected + 2;
    var key: ?V = null;
    var fields: u2 = 0;
    var descending: ?bool = null;
    for (code.insts) |*ins| {
        switch (ins.op) {
            .get => {
                if (descending != null or fields >= 2 or ins.d != bc.none or ins.e == 0 or ins.e > constant) return null;
                if (regs[ins.c] != constant + (ins.e - 1)) return null;
                const property = code.constants[ins.e - 1];
                if (!property.isString()) return null;
                if (key) |previous| if (!text.eq(previous.bytes(), property.bytes())) return null;
                key = property;
                const arg = regs[ins.b];
                if (arg > 1) return null;
                fields += 1;
                regs[ins.a] = projected + arg;
            },
            .sub => {
                if (descending != null or fields == 1) return null;
                const base: u8 = if (fields == 2) projected else 0;
                const left = regs[ins.b];
                const right = regs[ins.c];
                if (left == base and right == base + 1) {
                    descending = false;
                } else if (left == base + 1 and right == base) {
                    descending = true;
                } else return null;
                regs[ins.a] = diff;
            },
            .ret => {
                if (regs[ins.a] != diff) return null;
                return .{ .descending = descending orelse return null, .key = key };
            },
            else => if (!resolve(&regs, ins)) return null,
        }
    }
    return null;
}
