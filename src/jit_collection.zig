//! Native collection scans. A counted loop can compare ordinary array
//! elements directly or consume them with a single Map or Set operation.
//! A scan commits complete iterations. A missing element, changed method
//! or coercing value resumes the bytecode at the first untouched index.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const collections = @import("collections.zig");
const V = bc.Value;
const Index = bc.Index;
const none = bc.none;
const Match = @import("jit_array_match.zig");
const Method = enum { get, has, delete };
const Bound = union(enum) { local: Index, length: Index, literal: u32 };
const Default = enum { never, falsy, nullish };

pub const Hook = *const fn (*anyopaque, *const Program) callconv(.c) bc.Status;

pub const Program = struct {
    tail: Index,
    match: ?Match = null,
    index: Index = none,
    bound: Bound = undefined,
    inclusive: bool = false,
    step: u32 = 0,
    source: Index = none,
    receiver: Index = none,
    method: Method = undefined,
    accumulator: Index = none,
    subtract: bool = false,
    replacement: Default = .never,
    fallback: f64 = 0,
    // Array index = scale * i + offset, optionally reduced by a fixed
    // mask or by the loop bound. All intermediate integers must be exact.
    scale: u32 = 1,
    offset: u32 = 0,
    mask: ?u32 = null,
    modulo_bound: bool = false,

    pub fn analyzeMatch(code: *const bc.Code, tail: Index) ?Program {
        const head = code.insts[tail].a;
        if (head >= tail or tail + 1 >= code.insts.len) return null;
        const plan = Match.analyze(code, head, tail) orelse return null;
        return .{ .tail = tail, .match = plan };
    }

    pub fn analyze(code: *const bc.Code, tail: Index) ?Program {
        const head = code.insts[tail].a;
        if (head >= tail or tail - head > 64 or tail + 1 >= code.insts.len or code.regs > 256) return null;
        const body = code.insts[head..tail];
        for (body) |ins| {
            if (ins.op == .call) break;
        } else return null;
        var b = Builder{ .p = .{ .tail = tail } };
        // Name all locals before tracing scratch registers. A user-visible
        // write to a captured binding cannot be deferred across iterations.
        for (body) |ins| {
            const r = switch (ins.op) {
                .read_local => ins.b,
                .clone_local, .write_local => ins.a,
                else => continue,
            };
            if (r < 3 or code.isBoxed(r)) return null;
            b.locals.set(r);
        }
        var pc = head;
        while (pc < tail) : (pc += 1) {
            if (!b.lower(code, &pc)) return null;
        }
        const p = b.p;
        if (!b.advanced or !b.called or (p.method != .delete and p.accumulator == none)) return null;
        if (p.accumulator != none and !b.reduced) return null;
        if (p.source == p.index or p.receiver == p.index or p.accumulator == p.index or
            p.accumulator == p.source or p.accumulator == p.receiver) return null;
        b.locals.unset(p.index);
        b.locals.unset(p.source);
        b.locals.unset(p.receiver);
        if (p.accumulator != none) b.locals.unset(p.accumulator);
        switch (p.bound) {
            .length => |r| if (r != p.source) return null,
            .local => |r| {
                if (r == p.accumulator or r == p.index) return null;
                b.locals.unset(r);
            },
            .literal => {},
        }
        // Every local read, including a potentially uninitialized binding,
        // must have a corresponding type check at entry.
        if (b.locals.count() != 0) return null;
        return p;
    }
};

fn natural(v: V) ?u32 {
    if (!v.isNumber()) return null;
    const n = v.asNum();
    if (!(n >= 0 and n <= std.math.maxInt(u32) and n == @trunc(n))) return null;
    return @intFromFloat(n);
}

const Ref = union(enum) {
    empty,
    local: Index,
    literal: V,
    length: Index,
    condition,
    method,
    transformed: u8,
    normalized,
    element,
    value,
    total,
    counter,
    advanced,

    fn isLocal(r: Ref, i: Index) bool {
        return r == .local and r.local == i;
    }

    fn integer(r: Ref) ?u32 {
        return if (r == .literal) natural(r.literal) else null;
    }
};

const Builder = struct {
    p: Program,
    locals: std.StaticBitSet(256) = .empty,
    refs: [256]Ref = @splat(.empty),
    transforms: u8 = 0,
    tested: bool = false,
    normalized: bool = false,
    loaded: bool = false,
    called: bool = false,
    reduced: bool = false,
    advanced: bool = false,

    fn index(b: *const Builder, r: Ref) bool {
        return if (b.transforms == 0) r.isLocal(b.p.index) else r == .transformed and r.transformed == b.transforms;
    }

    fn transform(b: *Builder, ins: bc.Inst) bool {
        const p = &b.p;
        if (!b.tested or b.normalized or p.mask != null or p.modulo_bound) return false;
        const y = if (b.index(b.refs[ins.b])) b.refs[ins.c] else if ((ins.op == .mul or ins.op == .add) and b.index(b.refs[ins.c])) b.refs[ins.b] else return false;
        const last = std.math.maxInt(u16);
        switch (ins.op) {
            .mul => {
                if (b.transforms != 0) return false;
                p.scale = y.integer() orelse return false;
                if (p.scale > last) return false;
            },
            .add => {
                if (p.offset != 0) return false;
                p.offset = y.integer() orelse return false;
            },
            .band => {
                p.mask = y.integer() orelse return false;
                if (p.mask.? > std.math.maxInt(i32)) return false;
            },
            .mod => {
                if (p.bound == .local and y.isLocal(p.bound.local)) {
                    p.modulo_bound = true;
                } else {
                    const modulus = y.integer() orelse return false;
                    if (modulus == 0 or !std.math.isPowerOfTwo(modulus)) return false;
                    p.mask = modulus - 1;
                }
            },
            else => return false,
        }
        b.transforms += 1;
        return true;
    }

    fn lower(b: *Builder, code: *const bc.Code, position: *Index) bool {
        const p = &b.p;
        const pc = position.*;
        const ins = code.insts[pc];
        const refs = &b.refs;
        if (b.advanced) return false;
        switch (ins.op) {
            .clone_local => return true,
            .if_false => {
                if (b.tested or ins.b != p.tail + 1 or ins.c != 1 or refs[ins.a] != .condition) return false;
                b.tested = true;
                return true;
            },
            .if_true, .if_not_nullish => {
                // A short-circuit expression must preserve its call result
                // on one edge, assigning a numeric literal on the other.
                if (!b.called or p.replacement != .never or p.accumulator != none or refs[ins.a] != .value or
                    pc + 3 >= p.tail or ins.b != pc + 3) return false;
                const c = code.insts[pc + 1];
                const m = code.insts[pc + 2];
                if (c.op != .constant or c.a < 3 or b.locals.isSet(c.a) or m.op != .move or m.a != ins.a or m.b != c.a) return false;
                const literal = code.constants[c.b];
                if (!literal.isNumber()) return false;
                p.fallback = literal.asNum();
                p.replacement = if (ins.op == .if_true) .falsy else .nullish;
                refs[c.a] = .empty;
                position.* += 2;
                return true;
            },
            .write_local => {
                if (!b.called) return false;
                if (refs[ins.b] == .total and ins.a == p.accumulator and !b.reduced) {
                    b.reduced = true;
                    return true;
                }
                if (refs[ins.b] != .advanced or ins.a != p.index or p.step == 0) return false;
                b.advanced = true;
                return true;
            },
            .read_local => if (ins.a == ins.b) {
                refs[ins.a] = .{ .local = ins.a };
                return true;
            },
            else => {},
        }
        // Only the loop counter and accumulator may change. All other
        // results must be compiler temporaries, never the completion value.
        if (ins.a < 3 or ins.a >= code.regs or b.locals.isSet(ins.a)) return false;
        const result: Ref = switch (ins.op) {
            .read_local => .{ .local = ins.b },
            .constant => .{ .literal = code.constants[ins.b] },
            .move => if (refs[ins.b] == .empty) return false else refs[ins.b],
            .lt, .le => blk: {
                if (p.index != none or refs[ins.b] != .local) return false;
                p.index = refs[ins.b].local;
                p.inclusive = ins.op == .le;
                p.bound = switch (refs[ins.c]) {
                    .local => |r| .{ .local = r },
                    .length => |r| .{ .length = r },
                    else => .{ .literal = refs[ins.c].integer() orelse return false },
                };
                break :blk .condition;
            },
            .get => blk: {
                if (ins.d != none or refs[ins.b] != .local) return false;
                const r = refs[ins.b].local;
                if (ins.e == 0) {
                    if (!b.normalized or b.loaded or r != p.source or refs[ins.c] != .normalized) return false;
                    b.loaded = true;
                    break :blk .element;
                }
                const key = code.constants[ins.e - 1];
                if (!key.isString()) return false;
                if (!b.tested) {
                    if (!std.mem.eql(u8, key.bytes(), "length") or p.source != none) return false;
                    p.source = r;
                    break :blk .{ .length = r };
                }
                if (p.receiver != none or b.normalized) return false;
                p.method = std.meta.stringToEnum(Method, key.bytes()) orelse return false;
                p.receiver = r;
                break :blk .method;
            },
            .index_key => blk: {
                if (p.receiver == none or ins.c >= code.regs or b.normalized or !b.index(refs[ins.b]) or refs[ins.c] != .local) return false;
                if (p.source != none and p.source != refs[ins.c].local) return false;
                p.source = refs[ins.c].local;
                b.normalized = true;
                break :blk .normalized;
            },
            .call => blk: {
                if (b.called or !b.loaded or ins.e != 1 or ins.tail or ins.evalScope() != null or ins.c == none or
                    refs[ins.b] != .method or !refs[ins.c].isLocal(p.receiver) or refs[ins.d] != .element) return false;
                b.called = true;
                break :blk .value;
            },
            .add, .sub, .mul, .mod, .band => blk: {
                if (!b.called) {
                    if (!b.transform(ins)) return false;
                    break :blk .{ .transformed = b.transforms };
                }
                if (ins.op == .add and refs[ins.b].isLocal(p.index)) {
                    if (p.step != 0) return false;
                    p.step = refs[ins.c].integer() orelse return false;
                    break :blk .advanced;
                }
                if ((ins.op != .add and ins.op != .sub) or refs[ins.b] != .local or refs[ins.c] != .value or p.accumulator != none) return false;
                p.accumulator = refs[ins.b].local;
                p.subtract = ins.op == .sub;
                break :blk .total;
            },
            .to_numeric => if (b.called and refs[ins.b].isLocal(p.index)) .counter else return false,
            .inc => blk: {
                if (!b.called or p.step != 0 or (refs[ins.b] != .counter and !refs[ins.b].isLocal(p.index))) return false;
                p.step = 1;
                break :blk .advanced;
            },
            else => return false,
        };
        refs[ins.a] = result;
        return true;
    }
};

fn number(v: V, p: *const Program) ?f64 {
    if (v.isNumber()) {
        const n = v.asNum();
        if (p.replacement == .falsy and (n == 0 or std.math.isNan(n))) return p.fallback;
        return n;
    }
    if (v.nullish()) {
        if (p.replacement != .never) return p.fallback;
        return if (v.is(V.nil)) 0 else std.math.nan(f64);
    }
    if (v.isBool()) {
        if (v.is(V.yes)) return 1;
        return if (p.replacement == .falsy) p.fallback else 0;
    }
    return null;
}

pub fn run(ptr: *anyopaque, p: *const Program) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    if (!f.inline_allowed or f.fuel_limited or vm.options.profile or vm.needsSafepoint()) return .deopt;
    if (p.match) |plan| return plan.run(f);
    const regs = f.registers;
    const source = regs[p.source];
    const receiver = regs[p.receiver];
    if (!source.isObject() or !receiver.isObject()) return .deopt;
    const array = Object.from(source);
    if (array.data != .array) return .deopt;
    const obj = Object.from(receiver);
    const kind: rt.Proto = switch (obj.data) {
        .map => .map,
        .set => if (p.method == .get) return .deopt else .set,
        else => return .deopt,
    };
    if (!collections.nativeMethod(vm, obj, @tagName(p.method), kind)) return .deopt;
    const start: u64 = natural(regs[p.index]) orelse return .deopt;
    const bound: u32 = switch (p.bound) {
        .literal => |n| n,
        .length => array.indexedLength(),
        .local => |reg| natural(regs[reg]) orelse return .deopt,
    };
    const end = @as(u64, bound) + @intFromBool(p.inclusive);
    if (start >= end or end - start > 1 << 22) return .deopt;
    var mask: u64 = if (p.mask) |m| m else std.math.maxInt(u64);
    if (p.modulo_bound) {
        if (bound == 0 or !std.math.isPowerOfTwo(bound)) return .deopt;
        mask = bound - 1;
    }
    const keys = array.itemSlice()[0..@min(array.itemSlice().len, array.indexedLength())];
    const initial = if (p.accumulator != none) regs[p.accumulator] else V.zero;
    if (!initial.isNumber()) return .deopt;
    var total = initial.asNum();
    var i = start;
    var count: u64 = 0;
    // Resolve the method once, outside the hot loop. The only mutation
    // possible here is removal, which neither allocates nor invokes JS.
    switch (p.method) {
        inline else => |method| {
            const table = obj.collection();
            const items = obj.itemSlice();
            while (i < end) : (i += p.step) {
                const index = (i * p.scale + p.offset) & mask;
                if (index >= keys.len or keys[index].is(V.empty)) break;
                const key = collections.normalized(keys[index]);
                const v = switch (method) {
                    .get => if (table.get(items, key)) |slot| items[slot + 1] else V.undef,
                    .has => V.boolean(table.get(items, key) != null),
                    .delete => V.boolean(table.remove(items, key)),
                };
                if (p.accumulator != none) {
                    const x = number(v, p) orelse break;
                    total = if (p.subtract) total - x else total + x;
                }
                count += 1;
            }
        },
    }
    if (count == 0) return .deopt;
    regs[p.index] = V.int(i);
    if (p.accumulator != none) regs[p.accumulator] = V.num(total);
    vm.stats.register_loop_entries += 1;
    vm.stats.collection_scans += 1;
    vm.stats.collection_probes += count;
    return if (i >= end) .done else .deopt;
}
