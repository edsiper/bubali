//! Integer loops with indexed loads and stores, including do/while loops
//! controlled by an object's fields. The generated leaf sees only numbers
//! and pinned, fixed-length views. It stages all changes until the current
//! iteration has passed every guard. A side exit resumes at the header.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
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
    field: struct { object: Id, name: []const u8 },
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

const Entry = *const fn (*State, u32) callconv(.c) i32;
pub const Program = struct {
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

// Short scans often return to their caller after just a few iterations.
// When every source is a local or constant, group the entry checks by kind
// and publish directly to known registers. Fields and captured variables
// still need the general alias and binding checks below.
const Direct = struct {
    const Local = struct { slot: Id, reg: u8 };
    const View = struct { at: Local, kind: bc.Indexed };
    const Constant = struct { slot: Id, value: i32 };
    inputs: [20]Local = undefined,
    outputs: [8]Local = undefined,
    views: [6]View = undefined,
    constants: [8]Constant = undefined,
    input_count: u8 = 0,
    output_count: u8 = 0,
    view_count: u8 = 0,
    constant_count: u8 = 0,

    fn compile(p: *const Program) ?Direct {
        var layout = Direct{};
        for (p.roots[0..p.count], 0..) |r, i| {
            const slot: Id = @intCast(i);
            switch (r.source) {
                .local => |reg| {
                    const loc = Local{ .reg = @intCast(reg), .slot = slot };
                    switch (r.use) {
                        .number => {
                            if (!r.overwritten) {
                                if (layout.input_count == layout.inputs.len) return null;
                                layout.inputs[layout.input_count] = loc;
                                layout.input_count += 1;
                            }
                            if (r.write) {
                                if (layout.output_count == layout.outputs.len) return null;
                                layout.outputs[layout.output_count] = loc;
                                layout.output_count += 1;
                            }
                        },
                        .view => |kind| {
                            if (layout.view_count == layout.views.len) return null;
                            layout.views[layout.view_count] = .{ .at = loc, .kind = kind };
                            layout.view_count += 1;
                        },
                        else => return null,
                    }
                },
                .constant => |value| {
                    if (layout.constant_count == layout.constants.len) return null;
                    layout.constants[layout.constant_count] = .{ .slot = slot, .value = value };
                    layout.constant_count += 1;
                },
                else => return null,
            }
        }
        return layout;
    }

    inline fn invoke(d: *const Direct, regs: [*]V, entry: Entry, state: *State) i32 {
        for (d.inputs[0..d.input_count]) |input|
            state.slots[input.slot] = integer(regs[input.reg]) orelse return -1;
        // A write-only register can carry an arbitrary value on entry,
        // but it cannot be an uninitialized lexical binding.
        for (d.outputs[0..d.output_count]) |output| if (regs[output.reg].is(V.empty)) return -1;
        for (d.views[0..d.view_count]) |view| {
            if (!setupView(state, view.at.slot, regs[view.at.reg], view.kind)) return -1;
        }
        for (d.constants[0..d.constant_count]) |c| state.slots[c.slot] = c.value;
        const result = entry(state, 0);
        if (result != -1 and result != 0) {
            for (d.outputs[0..d.output_count]) |output| regs[output.reg] = V.int(state.slots[output.slot]);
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
        return p.program.intern(.{ .field = .{ .object = base, .name = key.bytes() } });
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

    fn load(p: *Plan, code: *const bc.Code, s: *Flow, ins: bc.Inst, base: Id, key: Id) ?Id {
        if (ins.e != 0) return s.read(p.field(code, ins, base) orelse return null);
        // Views may overlap. No read can move past a pending store.
        if (s.count != 0 or ins.d != bc.none or !p.view(base, ins.indexed) or !p.number(key)) return null;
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
        if (!p.emitOp(.{ .bound = .{ .view = obj, .index = index } })) return false;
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

    fn commit(p: *Plan, s: *Flow, test_id: Id, on_true: bool) bool {
        // Snapshot the result of the comparison and every input involved
        // in a parallel assignment. No guard can fail after the first store.
        const test_slot = p.copyInput(test_id) orelse return false;
        for (s.current[0..p.program.count]) |*current| {
            if (current.* == invalid) continue;
            if (p.width[current.*] > 32 and !p.emitOp(.{ .fits = current.* })) return false;
            current.* = p.copyInput(current.*) orelse return false;
        }
        for (s.stores[0..s.count]) |w| if (!p.emitOp(.{ .write = w })) return false;
        for (s.current[0..p.program.count], 0..) |id, i| {
            if (id != invalid and !p.emitOp(.{ .move = .{ .dest = @intCast(i), .src = id } })) return false;
        }
        return p.emitOp(.{ .finish = .{ .value = test_slot, .on_true = on_true } });
    }

    fn copyInput(p: *Plan, id: Id) ?Id {
        if (id >= max_roots) return id;
        const dest = p.temp(p.width[id]) orelse return null;
        if (!p.emitOp(.{ .move = .{ .dest = dest, .src = id } })) return null;
        return dest;
    }

    fn walk(p: *Plan, code: *const bc.Code, s: *Flow, start: Index, split: bool) bool {
        var pc = start;
        const tail = p.program.tail;
        while (pc < tail) : (pc += 1) {
            const ins = code.insts[pc];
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
                            if (!p.emitOp(.{ .guard = .{ .value = test_id, .on_true = ins.op == .if_false } })) return false;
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
                        if (!p.commit(&early, test_id, ins.op == .if_true)) return false;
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
                .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne => blk: {
                    // Boolean results are represented by integers only for
                    // dead test temporaries consumed by the next branch.
                    const next_ins = code.insts[pc + 1];
                    if ((next_ins.op != .if_true and next_ins.op != .if_false) or next_ins.a != ins.a or next_ins.c != 1) return false;
                    break :blk p.binary(ins.op, s.regs[ins.b], s.regs[ins.c]) orelse return false;
                },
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
        p = .{ .program = .{ .tail = tail, .shortcut = true }, .locals = locals };
        var s = Flow{};
        if (!p.walk(code, &s, head, false) or !p.bypassed or !p.changed) return null;
        return p;
    }

    // Intermediates have a single definition. All branches go forward
    // until a finish, where only the published roots survive the backedge.
    // Linear intervals therefore cover both arms of a split conservatively.
    fn allocate(p: *const Plan, comptime count: usize) [max_slots]Id {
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
                .guard => |b| last[b.value] = at,
                .branch => |b| last[b.value] = at,
                .finish => |b| last[b.value] = at,
            }
        }
        var busy: [count]Id = @splat(0);
        for (p.operations[0..p.len], 0..) |op, i| {
            const id = switch (op) {
                .binary => |b| b.dest,
                .read => |r| r.dest,
                .move => |m| m.dest,
                else => continue,
            };
            // Keep root slots in memory for publication on any side exit.
            if (id < max_roots) continue;
            for (&busy, 0..) |*end, reg| {
                // Every operation reads all its inputs before its result.
                if (end.* > i) continue;
                end.* = last[id];
                map[id] = @intCast(register_base + reg);
                break;
            }
        }
        return map;
    }

    pub fn emit(p: *const Plan, program: *Program, as: anytype, hook: Hook) !void {
        program.* = p.program;
        program.direct = Direct.compile(program);
        const skip = try as.loopStub(program, hook, program.tail + 1);
        program.start = as.position();
        try as.leafStart();
        const head = as.position();
        const slots = p.allocate(@TypeOf(as.*).state_registers);
        var exits: std.ArrayList(u32) = .empty;
        var otherwise: Id = invalid;
        var jump: u32 = undefined;
        for (p.operations[0..p.len], 0..) |op, i| {
            if (otherwise == i) as.recursivePatch(jump, as.position());
            switch (op) {
                .binary => |b| try as.stateBinary(b.op, slots[b.dest], slots[b.x], slots[b.y]),
                .read => |a| {
                    const kind = program.roots[a.view].use.view;
                    try exits.append(as.allocator, try as.stateBound(a.view, slots[a.index]));
                    try as.stateLoad(a.view, slots[a.dest], kind);
                },
                .bound => |a| try exits.append(as.allocator, try as.stateBound(a.view, slots[a.index])),
                .fits => |id| try exits.append(as.allocator, try as.stateFits(slots[id])),
                .move => |m| try as.stateMove(slots[m.dest], slots[m.src]),
                .write => |w| try as.stateStore(w.view, slots[w.index], slots[w.value], program.roots[w.view].use.view),
                .guard => |b| try exits.append(as.allocator, try as.stateBranch(slots[b.value], b.on_true)),
                .branch => |b| {
                    jump = try as.stateBranch(slots[b.value], b.on_true);
                    otherwise = b.target;
                },
                .finish => |b| try as.stateFinish(slots[b.value], b.on_true, head),
            }
        }
        for (exits.items) |at| as.recursivePatch(at, as.position());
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
                const slot = obj.props.valuePtr(field.name, root.write) orelse return false;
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
        const result = p.entry(&state, 0);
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
