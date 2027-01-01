//! Integer loops with indexed loads and stores, including do/while loops
//! controlled by an object's fields. The generated leaf sees only numbers
//! and pinned, fixed-length views. It stages all changes until the current
//! iteration has passed every guard. A side exit resumes at the header.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
const shapes = @import("shapes.zig");
const V = bc.Value;
const Index = bc.Index;
const Op = bc.Op;
const Id = u8;
const invalid = 255;
const max_regs = 256;
const max_roots = 40;
const max_slots = 192;
/// Temporary slots above the in-memory state encode caller-saved CPU registers.
pub const register_base = max_slots;
/// Results passed straight to the next instruction use the leaf's scratch
/// register or a comparison emitted together with its consuming branch.
pub const accumulator = 253;
const comparison_slot = 254;
const max_ops = 192;
pub const Hook = *const fn (*anyopaque, *const Program) callconv(.c) bc.Status;

const State = extern struct {
    slots: [max_slots]i64,
    lengths: [max_roots]usize,
};
pub fn offset(id: Id) u32 {
    return @offsetOf(State, "slots") + @as(u32, id) * 8;
}
pub fn lengthOffset(id: Id) u32 {
    return @offsetOf(State, "lengths") + @as(u32, id) * 8;
}

const Source = union(enum) {
    local: Index,
    binding: Index,
    // A compact layout fixes the position of each ordinary data field.
    // Only cache the index. Each entry must use the live object's slots.
    field: struct { object: Id, name: []const u8, shape: u32 = shapes.dictionary, index: u8 = 0 },
    constant: i32,
};
const Use = union(enum) {
    unused,
    number,
    object,
    function: *bc.Code,
    view: bc.Indexed,
};
const Root = struct {
    source: Source,
    use: Use = .unused,
    write: bool = false,
    // A single-path loop can overwrite a local before the first read.
    // In that case its previous value only needs a TDZ check.
    overwritten: bool = false,
};

// A local-only leaf decodes its inputs from the frame. Generic leaves
// receive prepared slots and a null register base.
const Entry = *const fn (*State, ?[*]const V) callconv(.c) i32;
pub const Program = struct {
    // Only the first `count` roots are initialized.
    pub const counted = .{ "roots", "count" };
    roots: [max_roots]Root = undefined,
    count: Id = 0,
    tail: Index,
    entry: Entry = undefined,
    start: u32 = 0,
    calls: bool = false,
    shortcut: bool = false,
    direct: ?Direct = null,

    pub fn link(p: *Program, code: [*]const u8) void {
        p.entry = @ptrCast(@alignCast(code + p.start));
    }

    fn intern(p: *Program, source: Source) ?Id {
        for (p.roots[0..p.count], 0..) |r, i| {
            const matched = switch (source) {
                .local => |reg| r.source == .local and r.source.local == reg,
                .constant => |n| r.source == .constant and r.source.constant == n,
                .binding => |pc| r.source == .binding and r.source.binding == pc,
                .field => |f| r.source == .field and r.source.field.object == f.object and
                    std.mem.eql(u8, r.source.field.name, f.name),
            };
            if (matched) return @intCast(i);
        }
        if (p.count >= max_roots) return null;
        const id = p.count;
        p.roots[id] = .{ .source = source };
        p.count += 1;
        return id;
    }

    fn require(p: *Program, id: Id, kind: Use) bool {
        if (id == invalid) return false;
        if (id >= max_roots) return kind == .number;
        const root = &p.roots[id];
        if (root.source == .constant and kind != .number) return false;
        if (root.use != .unused and !std.meta.eql(root.use, kind)) return false;
        root.use = kind;
        return true;
    }
};

// Local-only loops have a fixed mapping from frame registers to roots.
// Emit their guards and loads with the loop, keeping only the list of
// committed outputs. Fields and bindings still need prepare's alias checks.
const Direct = struct {
    const Output = struct { slot: Id, reg: u8 };
    outputs: [8]Output = undefined,
    count: u8 = 0,

    fn compile(p: *const Program) ?Direct {
        var layout = Direct{};
        var inputs: usize = 0;
        var views: usize = 0;
        var constants: usize = 0;
        for (p.roots[0..p.count], 0..) |r, i| switch (r.source) {
            .local => |reg| switch (r.use) {
                .number => {
                    if (!r.overwritten) inputs += 1;
                    if (r.write) {
                        if (layout.count == layout.outputs.len) return null;
                        layout.outputs[layout.count] = .{ .reg = @intCast(reg), .slot = @intCast(i) };
                        layout.count += 1;
                    }
                },
                .view => views += 1,
                else => return null,
            },
            .constant => constants += 1,
            else => return null,
        };
        // Bound the extra code at entry for large or infrequent loops.
        if (inputs > 20 or views > 6 or constants > 8) return null;
        return layout;
    }

    fn emit(p: *const Program, as: anytype, reject: u32) !void {
        for (p.roots[0..p.count], 0..) |r, i| {
            const slot: Id = @intCast(i);
            switch (r.source) {
                .constant => |n| try as.stateConstant(slot, n),
                .local => |reg| switch (r.use) {
                    // A write-only local can hold any initialized value.
                    .number => if (r.overwritten)
                        try as.stateInitialized(reg, reject)
                    else
                        try as.stateInput(slot, reg, reject),
                    .view => |kind| try as.stateView(slot, reg, kind, reject),
                    else => unreachable,
                },
                else => unreachable,
            }
        }
    }

    inline fn invoke(d: *const Direct, regs: [*]V, entry: Entry, state: *State) i32 {
        const result = entry(state, regs);
        if (result != -1 and result != 0) {
            for (d.outputs[0..d.count]) |output| regs[output.reg] = V.int(state.slots[output.slot]);
        }
        return result;
    }
};

const Write = struct { view: Id, index: Id, value: Id };
const Flow = struct {
    // Registers capture immutable values. Rebinding a local or a field
    // changes the source of future reads, never an earlier expression.
    regs: [max_regs]Id = @splat(invalid),
    current: [max_roots]Id = @splat(invalid),
    stores: [6]Write = undefined,
    count: Id = 0,

    fn read(s: *const Flow, id: Id) Id {
        return if (s.current[id] == invalid) id else s.current[id];
    }
};

const Inst = union(enum) {
    binary: struct { op: Op, dest: Id, x: Id, y: Id },
    read: struct { view: Id, index: Id, dest: Id },
    bound: struct { view: Id, index: Id },
    fits: Id,
    move: struct { dest: Id, src: Id },
    write: Write,
    guard: struct { value: Id, on_true: bool },
    branch: struct { value: Id, on_true: bool, target: Id = invalid },
    finish: struct { value: Id, on_true: bool },
    done,

    fn compares(ins: Inst) bool {
        return ins == .binary and switch (ins.binary.op) {
            .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne => true,
            else => false,
        };
    }

    // Only the first input can be left in the accumulator. The emitters
    // load a second operand independently, even if it has the same ID.
    fn consumes(ins: Inst, id: Id, comparison: bool) ?Id {
        switch (ins) {
            .binary => |b| if (b.x == id and b.y != id) return accumulator,
            inline .read, .bound => |r| if (r.index == id) return accumulator,
            .fits => |v| if (v == id) return accumulator,
            .move => |m| if (m.src == id) return accumulator,
            .write => |w| if (w.index == id and w.value != id) return accumulator,
            inline .guard, .branch, .finish => |b| if (comparison and b.value == id) return comparison_slot,
            .done => {},
        }
        return null;
    }
};

pub const Plan = struct {
    program: Program,
    locals: std.StaticBitSet(max_regs) = .empty,
    operations: [max_ops]Inst = undefined,
    len: Id = 0,
    next: Id = max_roots,
    // All inputs are signed 32-bit values. Unsigned loads need one
    // more bit. Prove exact, overflow-free arithmetic before lowering.
    width: [max_slots]u8 = @splat(32),
    memory: bool = false,
    changed: bool = false,
    bypassed: bool = false,
    second_test: bool = false,

    fn emitOp(p: *Plan, ins: Inst) bool {
        if (p.len == max_ops) return false;
        p.operations[p.len] = ins;
        p.len += 1;
        return true;
    }

    fn temp(p: *Plan, bits: u8) ?Id {
        if (p.next == max_slots or bits > 53) return null;
        const id = p.next;
        p.width[id] = bits;
        p.next += 1;
        return id;
    }

    fn number(p: *Plan, id: Id) bool {
        return p.program.require(id, .number);
    }

    fn constant(p: *Plan, n: i32) ?Id {
        return p.program.intern(.{ .constant = n });
    }

    fn assign(p: *Plan, s: *Flow, id: Id, value: Id) bool {
        if (!p.number(id) or !p.number(value) or id >= max_roots) return false;
        const root = &p.program.roots[id];
        if (root.source != .local and root.source != .field) return false;
        root.write = true;
        s.current[id] = value;
        p.changed = true;
        return true;
    }

    fn binary(p: *Plan, op: Op, x: Id, y: Id) ?Id {
        if (!p.number(x) or !p.number(y)) return null;
        // A signed word has already undergone the conversion in x | 0.
        // Keep it for wider intermediates and unsigned loads, including
        // the zero shift in x >>> 0.
        if (p.width[x] <= 32 and p.immediate(y) == 0) switch (op) {
            .bor, .bxor, .shl, .shr => return x,
            else => {},
        };
        const bits: u8 = switch (op) {
            .add, .sub => @max(p.width[x], p.width[y]) + 1,
            .ushr => 33,
            .band, .bor, .bxor, .shl, .shr => 32,
            else => 2,
        };
        const dest = p.temp(bits) orelse return null;
        if (!p.emitOp(.{ .binary = .{ .op = op, .dest = dest, .x = x, .y = y } })) return null;
        return dest;
    }

    fn field(p: *Plan, code: *const bc.Code, ins: bc.Inst, base: Id) ?Id {
        if (ins.d != bc.none or !p.program.require(base, .object)) return null;
        const key = code.constants[ins.e - 1];
        if (!key.isString() or key.bytes().len == 0 or key.bytes()[0] == 0) return null;
        const id = p.program.intern(.{ .field = .{ .object = base, .name = key.bytes() } }) orelse return null;
        if (ins.cache()) |cache| {
            const entry = cache.entries[0];
            if (entry.shape > shapes.array and entry.key == key.bits) {
                const hint = &p.program.roots[id].source.field;
                hint.shape = entry.shape;
                hint.index = @intCast(entry.offset / @sizeOf(V));
            }
        }
        return id;
    }

    fn view(p: *Plan, id: Id, kind: bc.Indexed) bool {
        switch (kind) {
            .int8, .uint8, .int16, .uint16, .int32, .uint32 => {},
            else => return false,
        }
        if (!p.program.require(id, .{ .view = kind })) return false;
        p.memory = true;
        return true;
    }

    // Views are fixed during the leaf and registers hold immutable values
    // until commit. Stop at every control edge so that a conditional read
    // cannot supply the value or bounds proof on a path that skipped it.
    fn priorRead(p: *const Plan, base: Id, index: Id) ?Id {
        var i = p.len;
        while (i > 0) {
            i -= 1;
            switch (p.operations[i]) {
                .read => |r| if (r.view == base and r.index == index) return r.dest,
                .binary, .bound => {},
                else => break,
            }
        }
        return null;
    }

    fn load(p: *Plan, code: *const bc.Code, s: *Flow, ins: bc.Inst, base: Id, key: Id) ?Id {
        if (ins.e != 0) return s.read(p.field(code, ins, base) orelse return null);
        // Views may overlap. No read can move past a pending store.
        if (s.count != 0 or ins.d != bc.none or !p.view(base, ins.indexed) or !p.number(key)) return null;
        if (p.priorRead(base, key)) |id| return id;
        const dest = p.temp(if (ins.indexed == .uint32) 33 else 32) orelse return null;
        if (!p.emitOp(.{ .read = .{ .view = base, .index = key, .dest = dest } })) return null;
        return dest;
    }

    fn store(p: *Plan, code: *const bc.Code, s: *Flow, ins: bc.Inst) bool {
        const obj = s.regs[ins.a];
        const value = s.regs[ins.c];
        if (ins.e != 0) return p.assign(s, p.field(code, ins, obj) orelse return false, value);
        const index = s.regs[ins.b];
        if (s.count == s.stores.len or ins.d != bc.none or !p.view(obj, ins.indexed) or !p.number(index) or !p.number(value)) return false;
        if (p.priorRead(obj, index) == null and !p.emitOp(.{ .bound = .{ .view = obj, .index = index } })) return false;
        s.stores[s.count] = .{ .view = obj, .index = index, .value = value };
        s.count += 1;
        p.changed = true;
        return true;
    }

    fn expression(p: *Plan, code: *const bc.Code, s: *Flow, regs: *const [max_regs]Id, ins: bc.Inst) ?Id {
        return switch (ins.op) {
            .constant => if (ins.c == 1) invalid else p.constant(integer(code.constants[ins.b]) orelse return null),
            .move => if (regs[ins.b] == invalid) null else regs[ins.b],
            .to_numeric, .pos => if (p.number(regs[ins.b])) regs[ins.b] else null,
            .inc, .dec => p.binary(if (ins.op == .inc) .add else .sub, regs[ins.b], p.constant(1) orelse return null),
            .bnot => p.binary(.bxor, regs[ins.b], p.constant(-1) orelse return null),
            .add, .sub, .band, .bor, .bxor, .shr, .ushr, .shl => p.binary(ins.op, regs[ins.b], regs[ins.c]),
            .index_key => if (p.number(regs[ins.b])) regs[ins.b] else null,
            .get => p.load(code, s, ins, regs[ins.b], if (ins.e == 0 and ins.c < code.regs) regs[ins.c] else invalid),
            else => null,
        };
    }

    // Only inline straight-line functions with no writes to the caller,
    // free variables, nested calls, or value-dependent initialization.
    fn expand(p: *Plan, parent: *const bc.Code, s: *Flow, site: bc.Inst) ?Id {
        if (site.c != bc.none or site.d == bc.none or site.e > 12 or site.evalScope() != null or site.tail) return null;
        const code = site.callTarget() orelse return null;
        if (code.owner == null or code.owner != parent.owner or code.regs > max_regs or code.insts.len > 64 or
            code.tiering.request != .normal or code.async_fn or code.generator or code.eval_mode or
            (code.kind != .function and code.kind != .arrow)) return null;
        if (!p.program.require(s.regs[site.b], .{ .function = code })) return null;
        p.program.calls = true;
        var regs: [max_regs]Id = @splat(invalid);
        for (code.insts) |ins| {
            if (ins.op == .ret) return if (p.number(regs[ins.a])) regs[ins.a] else null;
            if (ins.op == .move and ins.a == ins.b) continue;
            if (ins.a < 3 or ins.a >= code.regs) return null;
            regs[ins.a] = switch (ins.op) {
                .declare_local => if (code.isBoxed(ins.a)) return null else invalid,
                .argument => if (ins.b < site.e) s.regs[site.d + ins.b] else return null,
                .init_local, .read_local => if (regs[ins.b] != invalid) regs[ins.b] else return null,
                else => p.expression(code, s, &regs, ins) orelse return null,
            };
        }
        return null;
    }

    // A final comparison can use the CPU flags directly if neither
    // operand is a root that this iteration is about to overwrite.
    fn takeComparison(p: *Plan, s: *const Flow, id: Id) ?Inst {
        if (p.len == 0) return null;
        const last = p.operations[p.len - 1];
        if (!last.compares() or last.binary.dest != id) return null;
        const b = last.binary;
        if (b.x < max_roots and s.current[b.x] != invalid) return null;
        if (b.y < max_roots and s.current[b.y] != invalid) return null;
        p.len -= 1;
        return last;
    }

    fn commit(p: *Plan, s: *Flow, test_id: Id, on_true: bool) bool {
        // Snapshot the result of the comparison and every input involved
        // in a parallel assignment. No guard can fail after the first store.
        const test_slot = if (test_id == invalid) invalid else p.copyInput(test_id) orelse return false;
        const deferred = p.takeComparison(s, test_slot);
        for (s.current[0..p.program.count]) |*current| {
            if (current.* == invalid) continue;
            if (p.width[current.*] > 32 and !p.emitOp(.{ .fits = current.* })) return false;
            current.* = p.copyInput(current.*) orelse return false;
        }
        for (s.stores[0..s.count]) |w| if (!p.emitOp(.{ .write = w })) return false;
        for (s.current[0..p.program.count], 0..) |id, i| {
            if (id != invalid and !p.emitOp(.{ .move = .{ .dest = @intCast(i), .src = id } })) return false;
        }
        if (test_slot == invalid) return p.emitOp(.done);
        if (deferred) |op| if (!p.emitOp(op)) return false;
        return p.emitOp(.{ .finish = .{ .value = test_slot, .on_true = on_true } });
    }

    fn copyInput(p: *Plan, id: Id) ?Id {
        if (id >= max_roots) return id;
        const dest = p.temp(p.width[id]) orelse return null;
        if (!p.emitOp(.{ .move = .{ .dest = dest, .src = id } })) return null;
        return dest;
    }

    fn comparison(p: *Plan, code: *const bc.Code, regs: *const [max_regs]Id, pc: Index) ?Id {
        // Represent a Boolean as an integer only when it is consumed
        // by the next branch and the temporary dies there.
        const ins = code.insts[pc];
        const next = code.insts[pc + 1];
        if ((next.op != .if_true and next.op != .if_false) or next.a != ins.a or next.c != 1) return null;
        return p.binary(ins.op, regs[ins.b], regs[ins.c]);
    }

    /// A short-circuit expression can have two ways to reach the same
    /// continue. Only the second path executes its loads and bounds checks.
    /// It may read locals and views but cannot write or supply a temporary
    /// to the common suffix. A miss still resumes at the iteration header.
    fn continuePair(p: *Plan, code: *const bc.Code, s: *Flow, start: Index, test_id: Id) bool {
        const first = code.insts[start];
        const at = p.len;
        if (!p.emitOp(.{ .branch = .{ .value = test_id, .on_true = first.op == .if_true } })) return false;
        var regs: [max_regs]Id = @splat(invalid);
        const limit = @min(start + 24, first.b);
        var pc = start + 1;
        while (pc < limit) : (pc += 1) {
            const ins = code.insts[pc];
            if (ins.a < 3 or ins.a >= code.regs or p.locals.isSet(ins.a)) return false;
            s.regs[ins.a] = invalid;
            if (ins.op == .if_true or ins.op == .if_false) {
                if (ins.c != 1 or !p.number(regs[ins.a])) return false;
                // The final comparison usually falls through to the jump.
                const on_true = if (ins.b == first.b)
                    ins.op == .if_false
                else if (pc + 1 == first.b)
                    ins.op == .if_true
                else
                    return false;
                if (!p.emitOp(.{ .guard = .{ .value = regs[ins.a], .on_true = on_true } })) return false;
                p.operations[at].branch.target = p.len;
                return true;
            }
            regs[ins.a] = switch (ins.op) {
                .read_local => s.read(p.program.intern(.{ .local = ins.b }) orelse return false),
                .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne => p.comparison(code, &regs, pc) orelse return false,
                else => p.expression(code, s, &regs, ins) orelse return false,
            };
        }
        return false;
    }

    fn walk(p: *Plan, code: *const bc.Code, s: *Flow, start: Index, split: bool) bool {
        var pc = start;
        const tail = p.program.tail;
        while (pc < tail) : (pc += 1) {
            const ins = code.insts[pc];
            // The first arm of an if/else jumps over the second. Follow
            // its forward edge to the shared suffix, which each arm emits
            // with its own pending writes. The target is a PC.
            if (split and ins.op == .jump) {
                if (ins.a <= pc or ins.a >= tail) return false;
                pc = ins.a - 1;
                continue;
            }
            if (ins.a >= code.regs) return false;
            switch (ins.op) {
                .if_true, .if_false => {
                    if (ins.c != 1 or !p.number(s.regs[ins.a])) return false;
                    const test_id = s.regs[ins.a];
                    if (pc + 1 == tail) return ins.b == tail + 1 and p.commit(s, test_id, ins.op == .if_true);
                    if (p.program.shortcut) {
                        // Compile the short path through a conditional
                        // continue. A guard miss replays this iteration
                        // from its start, including any skipped JS calls.
                        s.regs[ins.a] = invalid;
                        if (!p.bypassed) {
                            if (!p.memory or ins.b <= pc + 1 or ins.b >= tail) return false;
                            var next = ins.b;
                            if (code.insts[next].op == .jump) next = code.insts[next].a;
                            if (next < ins.b or next >= tail or next - pc < 12) return false;
                            if (p.second_test) {
                                if (!p.continuePair(code, s, pc, test_id)) return false;
                            } else if (!p.emitOp(.{ .guard = .{ .value = test_id, .on_true = ins.op == .if_false } })) return false;
                            p.bypassed = true;
                            pc = next - 1;
                            continue;
                        }
                        // Preserve short-circuit order in compound tests.
                        // A taken exit commits the updates before this
                        // test and leaves the remaining operands alone.
                        if (ins.b != tail + 1) return false;
                        const at = p.len;
                        if (!p.emitOp(.{ .branch = .{ .value = test_id, .on_true = ins.op == .if_false } })) return false;
                        var early = s.*;
                        // Falling through this branch already proved the exit.
                        if (!p.commit(&early, invalid, false)) return false;
                        p.operations[at].branch.target = p.len;
                        continue;
                    }
                    if (split or ins.b <= pc + 1 or ins.b >= tail) return false;
                    // Duplicate the suffix once. Each outgoing path has
                    // its own SSA state and commits only its own stores.
                    s.regs[ins.a] = invalid;
                    var taken = s.*;
                    const at = p.len;
                    if (!p.emitOp(.{ .branch = .{ .value = test_id, .on_true = ins.op == .if_true } })) return false;
                    if (!p.walk(code, s, pc + 1, true)) return false;
                    p.operations[at].branch.target = p.len;
                    return p.walk(code, &taken, ins.b, true);
                },
                .write_local => {
                    const before = p.program.count;
                    const root = p.program.intern(.{ .local = ins.a }) orelse return false;
                    if (p.program.shortcut and !p.bypassed and root == before) p.program.roots[root].overwritten = true;
                    if (!p.assign(s, root, s.regs[ins.b])) return false;
                    continue;
                },
                .set => {
                    if (!p.store(code, s, ins)) return false;
                    continue;
                },
                .clone_local => continue,
                .move => if (ins.a == ins.b) continue,
                else => {},
            }
            if (ins.a < 3 or p.locals.isSet(ins.a)) return false;
            s.regs[ins.a] = switch (ins.op) {
                .read_local => s.read(p.program.intern(.{ .local = ins.b }) orelse return false),
                .read_up, .read_global => p.program.intern(.{ .binding = pc }) orelse return false,
                .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne => p.comparison(code, &s.regs, pc) orelse return false,
                .call => p.expand(code, s, ins) orelse return false,
                else => p.expression(code, s, &s.regs, ins) orelse return false,
            };
        }
        return false;
    }

    pub fn analyze(code: *const bc.Code, tail: Index) ?Plan {
        const head = code.insts[tail].a;
        if (head >= tail or tail - head > 768 or tail + 1 >= code.insts.len or code.regs > max_regs) return null;
        const control = code.insts[tail - 1];
        if ((control.op != .if_false and control.op != .if_true) or control.b != tail + 1) return null;
        var p = Plan{ .program = .{ .tail = tail } };
        for (code.insts[head..tail]) |ins| {
            const r = switch (ins.op) {
                .read_local => ins.b,
                .write_local, .clone_local => ins.a,
                else => continue,
            };
            if (r >= code.regs or code.isBoxed(r) or (r < 3 and !(r == 1 and ins.op == .read_local))) return null;
            p.locals.set(r);
        }
        if (tail - head <= 200) {
            var s = Flow{};
            if (p.walk(code, &s, head, false) and p.memory and p.changed) return p;
        }
        if (tail - head < 20) return null;
        const locals = p.locals;
        for ([_]bool{ true, false }) |second_test| {
            p = .{ .program = .{ .tail = tail, .shortcut = true }, .locals = locals, .second_test = second_test };
            var s = Flow{};
            if (p.walk(code, &s, head, false) and p.bypassed and p.changed) return p;
        }
        return null;
    }

    // A dependent indexed load benefits most from keeping its cursor
    // in a register. Count view bases too when assigning spare registers.
    fn useCounts(p: *const Plan) [max_slots]u8 {
        var uses: [max_slots]u8 = @splat(0);
        for (p.operations[0..p.len]) |op| switch (op) {
            .binary => |b| {
                uses[b.x] +|= 1;
                uses[b.y] +|= 1;
            },
            .read => |r| {
                uses[r.index] +|= 2;
                uses[r.view] +|= 1;
            },
            .move => |m| uses[m.src] +|= 1,
            .write => |w| {
                uses[w.index] +|= 1;
                uses[w.value] +|= 1;
                uses[w.view] +|= 1;
            },
            else => {},
        };
        return uses;
    }

    fn carriedRoot(p: *const Plan, uses: *const [max_slots]u8) Id {
        var best: Id = invalid;
        var score: u8 = 1;
        for (p.program.roots[0..p.program.count], 0..) |r, i| {
            if (!r.write or r.overwritten or r.use != .number or uses[i] <= score) continue;
            best = @intCast(i);
            score = uses[i];
        }
        return best;
    }

    // Intermediates have a single definition. All branches go forward
    // until a finish, where only the published roots survive the backedge.
    // Linear intervals therefore cover both arms of a split conservatively.
    fn allocate(p: *const Plan, comptime count: usize) [max_slots]Id {
        comptime std.debug.assert(register_base + count <= accumulator);
        var last: [max_slots]Id = @splat(0);
        var map: [max_slots]Id = undefined;
        for (&map, 0..) |*id, i| id.* = @intCast(i);
        for (p.operations[0..p.len], 0..) |op, index| {
            const at: Id = @intCast(index);
            switch (op) {
                .binary => |b| {
                    last[b.x] = at;
                    last[b.y] = at;
                },
                .read => |r| last[r.index] = at,
                .bound => |r| last[r.index] = at,
                .fits => |id| last[id] = at,
                .move => |m| last[m.src] = at,
                .write => |w| {
                    last[w.index] = at;
                    last[w.value] = at;
                },
                inline .guard, .branch, .finish => |b| last[b.value] = at,
                .done => {},
            }
        }
        const uses = p.useCounts();
        const carried = p.carriedRoot(&uses);
        var busy: [count]Id = @splat(0);
        var claimed: [count]bool = @splat(false);
        if (carried != invalid) {
            claimed[count - 1] = true;
            busy[count - 1] = invalid;
            map[carried] = register_base + count - 1;
        }
        for (p.operations[0..p.len], 0..) |op, i| {
            const id = switch (op) {
                .binary => |b| b.dest,
                .read => |r| r.dest,
                .move => |m| m.dest,
                else => continue,
            };
            // A root must have a fixed location across the entire loop.
            if (id < max_roots) continue;
            if (last[id] == i + 1 and i + 1 < p.len) {
                if (p.operations[i + 1].consumes(id, op.compares())) |slot| {
                    map[id] = slot;
                    continue;
                }
            }
            for (&busy, 0..) |*end, reg| {
                // Every operation reads all its inputs before its result.
                if (end.* > i) continue;
                end.* = last[id];
                claimed[reg] = true;
                map[id] = @intCast(register_base + reg);
                break;
            }
        }
        // Claim only registers unused by all temporaries on both arms.
        // An overwritten local may have no input value on a direct entry.
        for (claimed, 0..) |used, reg| {
            if (used) continue;
            var best: Id = invalid;
            var score: u8 = 0;
            for (p.program.roots[0..p.program.count], 0..) |r, i| {
                if (map[i] >= register_base or r.overwritten or (r.use != .number and r.use != .view)) continue;
                const weight = uses[i] +| @as(u8, @intFromBool(r.write));
                if (weight <= score) continue;
                best = @intCast(i);
                score = weight;
            }
            if (best == invalid) break;
            map[best] = @intCast(register_base + reg);
        }
        return map;
    }

    // No side exit can occur in the middle of a parallel commit. A failed
    // guard sees the previous iteration, and a completed trip sees the new
    // values. Only writable roots in CPU registers need to be copied out.
    const Outputs = struct {
        roots: []const Root,
        slots: *const [max_slots]Id,

        pub fn publish(out: Outputs, as: anytype) !void {
            for (out.roots, 0..) |r, i| {
                if (r.write and out.slots[i] >= register_base)
                    try as.stateMove(@intCast(i), out.slots[i]);
            }
        }
    };

    fn immediate(p: *const Plan, id: Id) ?i32 {
        if (id >= p.program.count) return null;
        const source = p.program.roots[id].source;
        return if (source == .constant) source.constant else null;
    }

    fn branchAt(p: *const Plan, as: anytype, slots: *const [max_slots]Id, at: usize, id: Id, on_true: bool) !u32 {
        if (slots[id] != comparison_slot) return as.stateBranch(slots[id], on_true);
        const b = p.operations[at - 1].binary;
        std.debug.assert(b.dest == id);
        return as.stateCompare(b.op, slots[b.x], slots[b.y], p.immediate(b.y), on_true);
    }

    pub fn emit(p: *const Plan, program: *Program, as: anytype, hook: Hook) !void {
        program.* = p.program;
        program.direct = Direct.compile(program);
        const skip = try as.loopStub(program, hook, program.tail + 1);
        const reject = as.position();
        if (program.direct != null) try as.stateReject();
        program.start = as.position();
        try as.leafStart();
        if (program.direct != null) try Direct.emit(program, as, reject);
        // Entry checks may jump straight to the rejection return. Open
        // the register save area only after the last such check.
        try as.stateReady();
        const slots = p.allocate(@TypeOf(as.*).state_registers);
        const outputs = Outputs{ .roots = program.roots[0..program.count], .slots = &slots };
        for (slots[0..program.count], 0..) |slot, i| {
            if (slot >= register_base) try as.stateMove(slot, @intCast(i));
        }
        const head = as.position();
        var exits: std.ArrayList(u32) = .empty;
        var otherwise: Id = invalid;
        var jump: u32 = undefined;
        for (p.operations[0..p.len], 0..) |op, i| {
            if (otherwise == i) as.recursivePatch(jump, as.position());
            switch (op) {
                .binary => |b| if (slots[b.dest] != comparison_slot)
                    try as.stateBinary(b.op, slots[b.dest], slots[b.x], slots[b.y], p.immediate(b.y)),
                .read => |a| {
                    const kind = program.roots[a.view].use.view;
                    try exits.append(as.allocator, try as.stateBound(a.view, slots[a.index]));
                    try as.stateLoad(slots[a.view], slots[a.dest], kind);
                },
                .bound => |a| try exits.append(as.allocator, try as.stateBound(a.view, slots[a.index])),
                .fits => |id| try exits.append(as.allocator, try as.stateFits(slots[id])),
                .move => |m| try as.stateMove(slots[m.dest], slots[m.src]),
                .write => |w| try as.stateStore(slots[w.view], slots[w.index], slots[w.value], program.roots[w.view].use.view),
                .guard => |b| try exits.append(as.allocator, try p.branchAt(as, &slots, i, b.value, b.on_true)),
                .branch => |b| {
                    jump = try p.branchAt(as, &slots, i, b.value, b.on_true);
                    otherwise = b.target;
                },
                .finish => |b| {
                    try as.stateTrip();
                    const done = try p.branchAt(as, &slots, i, b.value, b.on_true);
                    try as.stateContinue(done, head, outputs);
                },
                .done => {
                    try outputs.publish(as);
                    try as.stateDone();
                },
            }
        }
        for (exits.items) |at| as.recursivePatch(at, as.position());
        try outputs.publish(as);
        try as.stateExit();
        as.recursivePatch(skip, as.position());
    }
};

fn integer(v: V) ?i32 {
    if (!v.isNumber()) return null;
    const n = v.asNum();
    if (!(n >= std.math.minInt(i32) and n <= std.math.maxInt(i32) and @trunc(n) == n)) return null;
    if (n == 0 and std.math.signbit(n)) return null;
    return @intFromFloat(n);
}

inline fn setupView(state: *State, slot: usize, v: V, kind: bc.Indexed) bool {
    if (!v.isObject()) return false;
    const obj = mem.Object.from(v);
    if (obj.directKind() != kind) return false;
    const view = obj.data.view;
    const buffer = view.direct_buffer;
    if (buffer.detached or buffer.immutable) return false;
    state.slots[slot] = @bitCast(@intFromPtr(buffer.bytes.ptr + view.offset));
    state.lengths[slot] = view.direct_len;
    return true;
}

fn prepare(f: *rt.Frame, p: *const Program, state: *State, targets: *[max_roots]?*V) bool {
    var bases: [max_roots]*mem.Object = undefined;
    for (p.roots[0..p.count], 0..) |root, i| {
        const v = switch (root.source) {
            .local => |reg| blk: {
                if (root.write) targets[i] = &f.registers[reg];
                break :blk f.registers[reg];
            },
            .constant => |n| {
                state.slots[i] = n;
                continue;
            },
            .binding => |pc| @import("execution.zig").invariantBinding(f, f.code.insts[pc]) orelse return false,
            .field => |field| blk: {
                const obj = bases[field.object];
                const slot = if (field.shape != shapes.dictionary and obj.shape == field.shape)
                    &obj.props.storage.slots[field.index]
                else
                    obj.props.valuePtr(field.name, root.write) orelse return false;
                if (root.write) targets[i] = slot;
                break :blk slot.*;
            },
        };
        if (v.is(V.empty)) return false;
        switch (root.use) {
            .unused => {},
            .number => if (root.overwritten) {
                // Each committed path assigns before reading this slot.
                // Zero completed iterations publish nothing.
                state.slots[i] = 0;
            } else {
                state.slots[i] = integer(v) orelse return false;
            },
            .object => {
                if (!v.isObject() or mem.Object.from(v).data != .ordinary) return false;
                const obj = mem.Object.from(v);
                // Keep field forwarding unambiguous even for different
                // locals that currently hold the same object.
                for (p.roots[0..i], 0..) |r, j| if (r.use == .object and bases[j] == obj) return false;
                if (v.is(f.vm.realm.bindings())) return false;
                bases[i] = obj;
            },
            .function => |expected| {
                if (!v.isObject()) return false;
                const callee = mem.Object.from(v);
                if (callee.functionCode() != expected or callee.realm != f.vm.realm or expected.tiering.request != .normal) return false;
            },
            .view => |kind| if (!setupView(state, i, v, kind)) return false,
        }
    }
    return true;
}

// Each leaf returns a positive iteration count on success. On a failed
// guard or exhausted native budget it returns the complemented count.
pub const budget = 1 << 20;
pub fn run(ptr: *anyopaque, p: *const Program) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    if (f.fuel_limited or f.vm.options.profile or f.vm.needsSafepoint()) return .deopt;
    if (p.calls and (!f.inline_allowed or f.vm.callLimitReached())) return .deopt;
    var state: State = undefined;
    const n = if (p.direct) |*direct| direct.invoke(f.registers, p.entry, &state) else blk: {
        var targets: [max_roots]?*V = @splat(null);
        if (!prepare(f, p, &state, &targets)) return .deopt;
        const result = p.entry(&state, null);
        if (result != -1 and result != 0) {
            for (targets[0..p.count], 0..) |dest, i| {
                if (dest) |slot| slot.* = V.int(state.slots[i]);
            }
        }
        break :blk result;
    };
    const completed: u32 = @intCast(if (n < 0) ~n else n);
    if (completed == 0) return .deopt;
    f.vm.stats.register_loop_entries += 1;
    f.vm.stats.state_loops += 1;
    f.vm.stats.state_iterations += completed;
    if (p.shortcut) f.vm.stats.state_shortcuts += completed;
    if (n < 0) f.vm.stats.state_exits += 1;
    return if (n < 0) .deopt else .done;
}
