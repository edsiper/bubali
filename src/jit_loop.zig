//! Numeric SSA shared by small function inlining and loop optimization.
//! A plan never calls user code. If any guard fails, the original bytecode
//! lowering executes with the exact frame state from before the first guard.
const std = @import("std");
const bc = @import("bytecode.zig");
const Index = bc.Index;
const V = bc.Value;

const max_regs = 256;
pub const max_nodes = 160;
pub const max_inline_body = 72;
pub const max_constructor_body: usize = 80;
const invalid = 255;
pub const max_slots = 15; // reserve xmm15 for parallel moves
const Id = u8;

pub const Node = struct {
    op: bc.Op,
    left: Id = invalid,
    right: Id = invalid,
    reg: Index = 0,
    value: V = V.undef,
    slot: Id = invalid,
    must_be_number: bool = false,
    increment: bool = false,
    checked: bool = false,
    projected: bool = false,
    member: ?*bc.PropertyCache = null,
    member_next: Id = invalid,
    member_slot: Id = invalid,
    // The parent is itself a checked load, elided when used only to
    // project a deeper property. A numeric index requires a dense array.
    member_parent: Id = invalid,
    member_index: Id = invalid,
    member_depth: u8 = 0,
    truth_test: bool = false,
    last: Id = 0,
    next: Id = invalid, // SSA value carried to the next iteration
    pub fn pinned(n: Node) bool {
        return n.op == .read_local or n.op == .constant or n.op == .bigint or n.op == .argument or n.op == .index_key or n.op == .field;
    }
};
const Math = @import("math_ops.zig").Operation;
pub const max_calls = 4;
const Call = struct { load: Index, site: Index, math: ?Math = null, method: bc.Indexed = .char_unit };
pub const max_fields = 12;
pub const FieldMask = u16;

comptime {
    // Both backends reserve the constructor arguments in one stack
    // adjustment. x86-64 uses a signed byte for the displacement.
    const bytes = max_fields * @sizeOf(V);
    std.debug.assert(bytes % 16 == 0 and bytes <= std.math.maxInt(i8));
    std.debug.assert(max_fields <= @bitSizeOf(FieldMask));
}

/// A straight-line constructor may assign one fresh literal to several
/// fields. Only the inliner requests this projection. The usual numeric
/// call and loop plans never contain a deferred allocation.
pub const ChildLiteral = struct {
    pc: Index = bc.none,
    result: Id = invalid,
    count: u8 = 0,
    inputs: [max_fields]Id = undefined,
};
/// Local inputs name frame registers. A set high bit instead names the
/// read_up or read_global instruction that resolves an invariant binding.
pub const binding_flag: Index = 1 << 31;
/// Consecutive binding guards can use one live closure and realm check.
/// Reset before emitting any unrelated operation that can reuse scratch
/// registers. Each global still checks its own realm and epoch.
pub const BindingState = struct {
    source: Index = bc.none,
    captures: bool = false,
    epoch: bool = false,
};

// Consecutive numeric fields of a single dense element can share the
// tag and shape check. No effect or spill may separate the two reads.
// A different layout still gets the ordinary polymorphic probes.
fn firstMember(n: Node) ?bc.PropertyEntry {
    if (n.member_parent != invalid or n.member_index != invalid or n.member_next != invalid or n.last == 0 or n.truth_test or n.projected) return null;
    const site = n.member orelse return null;
    const entry = site.entries[0];
    if (entry.key != n.value.bits or entry.shape <= @import("shapes.zig").array) return null;
    return entry;
}

pub fn memberPair(p: *const Plan, i: usize, as: anytype, misses: *std.ArrayList(u32)) !?usize {
    if (p.spilled) return null;
    const left = p.nodes[i];
    const a = firstMember(left) orelse return null;
    var j = i + 1;
    while (j < p.len and (p.nodes[j].left == invalid or p.nodes[j].projected)) j += 1;
    if (j == p.len) return null;
    const right = p.nodes[j];
    const b = firstMember(right) orelse return null;
    if (a.shape != b.shape or left.reg != right.reg or left.left != right.left or left.right != right.right or left.slot == right.slot) return null;
    try as.memberReceiver(p, left, misses);
    const other = try as.fieldLayout(a.shape);
    try as.directMember(a, left.slot, misses);
    try as.directMember(b, right.slot, misses);
    const done = try as.decisionJump();
    as.resolveCall(other);
    try as.elementMember(p, left, misses);
    try as.elementMember(p, right, misses);
    as.resolveCall(done);
    return j;
}

pub const Field = struct {
    reg: Index,
    key: Index,
    name: []const u8,
    initial: Id,
    current: Id,
    write: bool = false,
    // Call bodies share the callee's feedback for the literal property.
    // Loop plans use the caller's key index and a single runtime guard.
    feedback: ?*bc.PropertyCache = null,
    literal: V = V.undef,
    binding: bool = false,
    parent: Id = invalid,

    pub fn firstShape(field: Field) ?bc.PropertyEntry {
        const entry = field.feedback.?.entries[0];
        if (entry.key != field.literal.bits or entry.shape <= @import("shapes.zig").array) return null;
        return entry;
    }

    fn layoutEntry(field: Field, shape: u32) ?bc.PropertyEntry {
        for (field.feedback.?.entries) |entry| {
            if (entry.shape == 0) break;
            if (entry.shape == shape and entry.key == field.literal.bits) return entry;
        }
        return null;
    }

    pub fn flags(field: Field, p: *const Plan, slot: usize) u32 {
        if (field.binding) {
            const number = p.nodes[field.initial].must_be_number;
            return @as(u32, @intCast(slot)) | 512 | (@as(u32, @intFromBool(number)) << 10) | (@as(u32, field.parent) << 16);
        }
        return @as(u32, @intCast(slot)) | (@as(u32, @intFromBool(field.write)) << 8);
    }
};
/// A plan checks fields before running any JavaScript or committing stores.
/// Gather fields with exactly the same receiver, including its parent in a
/// nested access. Moving a check to the first occurrence is safe because its
/// parent has already been guarded. No properties or methods are invoked.
pub const FieldGuards = struct {
    fields: []const Field,
    numbers: [max_slots]bool = @splat(false),
    handled: [max_slots]bool = @splat(false),

    pub fn numeric(p: *const Plan) FieldGuards {
        var result = FieldGuards{ .fields = p.fields[0..p.num_fields] };
        for (result.fields, 0..) |field, i| {
            if (p.constructor != null and field.write) result.handled[i] = true;
            result.numbers[i] = field.initial != invalid and p.nodes[field.initial].must_be_number;
        }
        return result;
    }

    pub fn emit(self: *FieldGuards, as: anytype, slot: usize, misses: *std.ArrayList(u32)) !void {
        if (self.handled[slot]) return;
        const first = self.fields[slot];
        var members: [max_slots]usize = undefined;
        members[0] = slot;
        var count: usize = 1;
        var write = first.write;
        if (first.firstShape() != null) {
            for (self.fields[slot + 1 ..], slot + 1..) |field, i| {
                if (self.handled[i] or field.feedback == null or field.parent != first.parent or
                    field.reg != first.reg or field.firstShape() == null) continue;
                self.handled[i] = true;
                members[count] = i;
                count += 1;
                write = write or field.write;
            }
        }
        try as.fieldReceiver(first, write, misses);
        // Each variant must match every key. The same offset can mean
        // different things on two layouts, including in-object vs external.
        var joins: [bc.PropertyCache.ways]u32 = undefined;
        var variants: usize = 0;
        choices: for (first.feedback.?.entries) |base| {
            if (base.shape == 0) break;
            if (base.shape <= @import("shapes.zig").array or base.key != first.literal.bits) continue;
            var entries: [max_slots]bc.PropertyEntry = undefined;
            for (members[0..count], 0..) |member, i| {
                entries[i] = self.fields[member].layoutEntry(base.shape) orelse continue :choices;
            }
            const alt = try as.fieldLayout(base.shape);
            for (members[0..count], 0..) |member, i| {
                try as.fixedSlot(entries[i], i == 0, @intCast(member), self.numbers[member], misses);
            }
            joins[variants] = try as.decisionJump();
            variants += 1;
            as.resolveCall(alt);
        }
        // Caches may learn another layout after compilation. Probe the
        // live entries for every member before relying on any address.
        try as.checkFieldLayout(misses);
        for (members[0..count]) |member| {
            try as.dynamicSlot(self.fields[member], @intCast(member), self.numbers[member], misses);
        }
        for (joins[0..variants]) |at| as.resolveCall(at);
        if (count > 1) try as.sharedFields(@intCast(count - 1));
    }
};

pub const max_regions = 8;
pub const Shift = enum(u3) { none, add_local, sub_local, add_field, sub_field };
pub const RegionFlags = packed struct(u64) {
    kind: bc.Indexed,
    write: bool,
    bound: bool = false,
    counter: u8 = 0,
    secondary: u8 = 0,
    offset: i16 = 0,
    iterator_index: u8 = 0,
    output: u7 = 0,
    check_undefined: bool = false,
    shift: Shift = .none,
    profile_slot: u3 = 0,
};
/// Stable metadata owned by an executable image. The output descriptor
/// allows a guarded array builder to reserve backing storage before any
/// other region's address is captured and publish the consumed prefix.
pub const Sink = enum { array, map, set };
const Affix = struct { literal: V, prefix: bool };
const Stride = struct {
    scale: u16 = 1,
    local: Index = bc.none,
    offset: u16 = 0,
};
pub const Output = struct {
    stride: ?Stride = null,
    sink: Sink = .array,
    key: RegionFlags = .{ .kind = .dense, .write = true },
    key_source: Index = bc.none,
    reg: Index,
    counter: Index,
    iterator: Index = bc.none,
    inclusive: bool,
    push: bool,
    literal: Index = bc.none,
    affix: ?Affix = null,
    width: u8 = 1,
    limit: union(enum) { constant: V, local: Index, field: Index, region: Index },
    extra: [max_regions - 1]Index = undefined,
    extra_count: u8 = 0,
    other: [max_regions]Index = undefined,
    other_count: u8 = 0,
};
pub const Region = struct {
    reg: Index,
    index: Id,
    kind: bc.Indexed,
    write: bool,
    flags: RegionFlags = undefined,
    // An unmaterialized arguments list uses the same one-word elements
    // as a dense array. Its backing store is the caller's read-only slice.
    arguments: bool = false,
    dynamic: bool = false,
    feedback: ?*bc.PropertyCache = null,
    kinds: u16 = 0,
    precheck: enum { none, present, number } = .none,
    output: u8 = 0,
};
const State = struct {
    values: [max_regs]Id = @splat(invalid),
    // Bytecode can reuse the same register for unrelated temporaries.
    // Never let a temporary become a live-in local inside a loop.
    roles: [max_regs]enum { unknown, local, block, temp } = @splat(.unknown),

    fn define(s: *State, reg: Index, id: Id) bool {
        if (reg < 3 or id == invalid or s.roles[reg] == .local) return false;
        s.roles[reg] = .temp;
        s.values[reg] = id;
        return true;
    }
};

pub const Plan = struct {
    delegated: bool = false,
    head: Index = 0,
    tail: Index = 0,
    nodes: [max_nodes]Node = undefined,
    len: Id = 0,
    result: Id = invalid,
    comparison: Id = invalid,
    exit_test: Id = invalid,
    exit_on_true: bool = false,
    calls: [max_calls]Call = undefined,
    num_calls: u8 = 0,
    condition_calls: u8 = 0,
    regions: [max_regions]Region = undefined,
    num_regions: u8 = 0,
    fields: [max_fields]Field = undefined,
    num_fields: u8 = 0,
    distinct: [max_fields]struct { left: Index, right: Index } = undefined,
    num_distinct: u8 = 0,
    field_accesses: u8 = 0,
    condition_fields: u8 = 0,
    accesses: u8 = 0,
    counter_mod: bool = false,
    boolean_result: bool = false,
    has_members: bool = false,
    member_writes: u8 = 0,
    iterator_index: u8 = 0,
    iterator_exit: Index = bc.none,
    defined_value: Id = invalid,
    countdown: Index = bc.none,
    counted: bool = false,
    deferred_indices: std.StaticBitSet(max_slots) = .empty,
    spilled: bool = false,
    bigint_only: bool = false,
    bigint_path: bool = false,
    series_path: bool = false,
    output: ?Output = null,
    stride: ?Stride = null,
    descriptor: ?*const Output = null,
    constructor: ?*@import("jit_construct.zig").Program = null,
    push_site: Index = bc.none,
    sink: Sink = .array,
    pushed_literal: Index = bc.none,
    pushed_key: Id = invalid,
    affix: ?Affix = null,
    length: Id = invalid, // .index_key marks a region length in the SSA plan

    pub fn add(p: *Plan, node: Node) ?Id {
        if (p.len == max_nodes) return null;
        const id = p.len;
        if (node.left != invalid) p.nodes[node.left].last = id;
        if (node.right != invalid) p.nodes[node.right].last = id;
        p.nodes[id] = node;
        p.len += 1;
        return id;
    }

    pub fn constant(p: *Plan, value: V) ?Id {
        if (!value.isNumber()) return null;
        for (p.nodes[0..p.len], 0..) |node, i| {
            if (node.op == .constant and node.value.is(value)) return @intCast(i);
        }
        return p.add(.{ .op = .constant, .value = value });
    }

    fn expression(p: *Plan, ins: bc.Inst, s: *State) ?Id {
        const left = s.values[ins.b];
        if (left == invalid) return null;
        if (ins.op == .pos or ins.op == .to_numeric) p.nodes[left].must_be_number = true;
        const right = switch (ins.op) {
            .move, .to_numeric, .pos => return left,
            .neg => p.constant(V.num(-0.0)) orelse return null,
            .inc, .dec => p.constant(V.int(1)) orelse return null,
            .bnot => p.constant(V.zero) orelse return null,
            .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .ushr => s.values[ins.c],
            else => return null,
        };
        if (right == invalid) return null;
        const op = switch (ins.op) {
            .inc => .add,
            .dec => .sub,
            else => ins.op,
        };
        // Distinguish ++ from +1. The former accepts a BigInt input and
        // the latter must throw on a mixture of numeric types.
        const increment = ins.op == .inc or ins.op == .dec;
        // Reuse identical arithmetic without reordering FP operations.
        for (p.nodes[0..p.len], 0..) |node, i| {
            if (node.op == op and node.left == left and node.right == right and node.increment == increment) return @intCast(i);
        }
        return p.add(.{ .op = op, .left = left, .right = right, .increment = increment });
    }

    fn literal(p: *Plan, v: V) ?Id {
        for (p.nodes[0..p.len], 0..) |node, i| if (node.op == .constant and node.value.is(v)) return @intCast(i);
        return p.add(.{ .op = .constant, .value = v });
    }

    /// Check accesses by receiver and key. A store can be forwarded to a
    /// subsequent load on the same receiver. A different argument may alias
    /// that receiver, so do not reorder potentially conflicting accesses.
    fn separate(p: *Plan, a: Index, b: Index) bool {
        const left = @min(a, b);
        const right = @max(a, b);
        for (p.distinct[0..p.num_distinct]) |pair| if (pair.left == left and pair.right == right) return true;
        if (p.num_distinct == p.distinct.len) return false;
        p.distinct[p.num_distinct] = .{ .left = left, .right = right };
        p.num_distinct += 1;
        return true;
    }
    /// At a direct call, read a live lexical binding or an own data
    /// property reached through a previously guarded load. These slots
    /// are read-only. Reject any potentially aliasing store.
    fn bindingField(p: *Plan, call: bc.Inst, pc: Index, parent: Id) ?Id {
        // A forwarding constructor and its initializer have distinct
        // closure registers and instruction tables.
        if (p.delegated) return null;
        const code = call.callTarget().?;
        const ins = code.insts[pc];
        const name = if (parent != invalid) blk: {
            if (pc == 0 or ins.cache() == null) return null;
            const key = code.insts[pc - 1];
            if (key.op != .constant or key.a != ins.c or !code.constants[key.b].isString()) return null;
            const bytes = code.constants[key.b].bytes();
            if (bytes.len != 0 and bytes[0] >= 0xfe) return null;
            p.field_accesses += 1;
            break :blk bytes;
        } else "";
        for (p.fields[0..p.num_fields]) |field| {
            if (!field.binding) {
                if (parent != invalid and field.write and std.mem.eql(u8, field.name, name)) return null;
                continue;
            }
            if (field.parent != parent) continue;
            if (parent == invalid) {
                const old = code.insts[field.key];
                if (old.op == ins.op and old.b == ins.b) return field.current;
            } else if (std.mem.eql(u8, field.name, name)) return field.current;
        }
        if (p.num_fields == max_fields) return null;
        const id = p.add(.{ .op = .field, .reg = p.num_fields }) orelse return null;
        const field = &p.fields[p.num_fields];
        field.* = .{ .reg = call.b, .key = pc, .binding = true, .parent = parent, .name = name, .current = id, .initial = id };
        // Nested data reads can follow a previously guarded slot. Keep
        // the length and dictionary cases with the general binding helper.
        if (parent != invalid and !std.mem.eql(u8, name, "length")) {
            field.literal = code.constants[code.insts[pc - 1].b];
            field.feedback = ins.cache();
            if (field.firstShape() == null) field.feedback = null;
        }
        p.num_fields += 1;
        return id;
    }

    fn callField(p: *Plan, ins: bc.Inst, s: *const State, needs_initial: bool) ?*Field {
        // An intrinsic accessor has no data slot. Leave its receiver
        // and detach checks to the SSA read or the original operation.
        if (ins.feedback.viewAccessor()) return null;
        const write = ins.op == .set;
        const obj = s.values[if (write) ins.a else ins.b];
        const key = s.values[if (write) ins.b else ins.c];
        if (obj == invalid or key == invalid or p.nodes[obj].op != .argument or p.nodes[key].op != .constant) return null;
        const reg = p.nodes[obj].reg;
        const v = p.nodes[key].value;
        if (!v.isString() or ins.cache() == null or v.ptr(@import("value.zig").String).header.kind != .literal) return null;
        const name = v.bytes();
        p.field_accesses += 1;
        var found: ?*Field = null;
        for (p.fields[0..p.num_fields]) |*field| {
            if (!std.mem.eql(u8, field.name, name)) continue;
            if (field.binding) {
                if (write and field.parent != invalid) return null;
                continue;
            }
            if (field.reg == reg) found = field else if ((write or field.write) and field.reg != bc.none and reg != bc.none) {
                if (!p.separate(field.reg, reg)) return null;
            }
        }
        if (found) |field| return field;
        if (p.num_fields == max_fields) return null;
        const field = &p.fields[p.num_fields];
        field.* = .{ .reg = reg, .name = name, .key = bc.none, .literal = v, .feedback = ins.cache(), .current = invalid, .initial = invalid };
        // For a conditional store preserve the old tagged value on
        // the edge that skips the write.
        if (!write or needs_initial) {
            field.initial = p.add(.{ .op = .field, .reg = p.num_fields }) orelse return null;
            field.current = field.initial;
        }
        p.num_fields += 1;
        return field;
    }

    /// In loops, admit only effect-free numeric functions. At standalone
    /// call sites we can also transport tagged values and keep own-field
    /// updates private until every check has succeeded.
    fn expand(p: *Plan, call: bc.Inst, caller: ?*const State, child: ?*ChildLiteral) ?Id {
        const code = call.callTarget() orelse return null;
        const construct = call.op == .construct;
        const limit = if (construct) max_constructor_body else max_inline_body;
        if (code.tiering.request != .normal or call.e == bc.none or call.evalScope() != null or code.generator or code.async_fn or
            code.regs > max_regs or code.insts.len > limit) return null;
        if (construct) {
            if (code.kind != .function and code.kind != if (p.delegated) bc.Kind.method else bc.Kind.constructor) return null;
        } else switch (code.kind) {
            .function, .method, .arrow => {},
            else => return null,
        }
        return p.expandPath(call, caller, State{}, 0, 0, child);
    }

    /// A conditional value frequently shares a long continuation with
    /// the other arm. Join register assignments at the common target to
    /// avoid cloning the continuation or performing speculative stores.
    const Split = struct { fall: []const bc.Inst, taken: []const bc.Inst, join: Index };
    fn split(code: *bc.Code, first: Index, target: Index) ?Split {
        var join = target;
        var end = target;
        if (first < end and code.insts[end - 1].op == .jump) {
            end -= 1;
            join = code.insts[end].a;
            if (join < target or join >= code.insts.len) return null;
        }
        const fall = code.insts[first..end];
        const taken = code.insts[target..join];
        for ([_][]const bc.Inst{ fall, taken }) |part| for (part) |ins| switch (ins.op) {
            .move, .constant, .write_local, .init_local, .pos, .neg, .to_numeric, .inc, .dec, .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .bnot, .shl, .shr, .ushr => {},
            .read_local => if (ins.b < 3) return null,
            else => return null,
        };
        return .{ .fall = fall, .taken = taken, .join = join };
    }
    fn valuesAtJoin(p: *Plan, code: *bc.Code, initial: State, part: []const bc.Inst) ?State {
        var s = initial;
        for (part) |ins| {
            if (ins.a < 3 or code.isBoxed(ins.a)) return null;
            const id = switch (ins.op) {
                .read_local, .init_local, .write_local => blk: {
                    if (ins.op == .write_local and s.values[ins.a] == invalid) return null;
                    break :blk s.values[ins.b];
                },
                .constant => p.literal(code.constants[ins.b]) orelse return null,
                else => blk: {
                    const expr = p.expression(ins, &s) orelse return null;
                    if (ins.op != .move) {
                        p.nodes[s.values[ins.b]].must_be_number = true;
                        const node = p.nodes[expr];
                        if (node.right != invalid) p.nodes[node.right].must_be_number = true;
                    }
                    break :blk expr;
                },
            };
            if (id == invalid) return null;
            s.values[ins.a] = id;
        }
        return s;
    }
    fn joinBranches(p: *Plan, s: *State, code: *bc.Code, ins: bc.Inst, branch: bc.Inst, pred: Id, arms: Split) ?void {
        const choose_fall = (branch.op == .if_false) != (ins.op == .not);
        const truth = ins.op == .if_true or ins.op == .if_false;
        if (!truth) s.values[ins.a] = p.literal(V.boolean(branch.op == .if_false)) orelse return null;
        const left = p.valuesAtJoin(code, s.*, arms.fall) orelse return null;
        if (!truth) s.values[ins.a] = p.literal(V.boolean(branch.op == .if_true)) orelse return null;
        const right = p.valuesAtJoin(code, s.*, arms.taken) orelse return null;
        for (s.values[0..code.regs], 0..) |*id, i| {
            const x = left.values[i];
            const y = right.values[i];
            if (x == invalid or y == invalid) id.* = invalid else if (x == y) id.* = x else id.* = (if (choose_fall) p.selectValue(pred, x, y) else p.selectValue(pred, y, x)) orelse return null;
        }
    }

    /// A forward branch inside an inlined function can end in separate
    /// returns or merge before the return. Speculate through only pure
    /// operations. Field guards across both arms must succeed before
    /// evaluating either expression or committing any preceding write.
    fn expandPath(p: *Plan, call: bc.Inst, caller: ?*const State, initial: State, start: Index, depth: u8, child: ?*ChildLiteral) ?Id {
        const code = call.callTarget().?;
        const construct = call.op == .construct;
        var s = initial;
        var pc = start;
        while (pc < code.insts.len) : (pc += 1) {
            const ins = code.insts[pc];
            const id: Id = switch (ins.op) {
                .declare_local => {
                    if (ins.a < 3 or code.isBoxed(ins.a)) return null;
                    s.values[ins.a] = invalid;
                    continue;
                },
                .argument => blk: {
                    if (ins.b >= call.e) {
                        if (caller != null) return null;
                        break :blk p.literal(V.undef) orelse return null;
                    }
                    const reg = call.d + ins.b;
                    if (caller) |c| break :blk c.values[reg];
                    break :blk p.add(.{ .op = .argument, .reg = reg }) orelse return null;
                },
                .array, .object => blk: {
                    const lit = child orelse return null;
                    if (!construct or lit.pc != bc.none) return null;
                    const count = @import("jit_literal.zig").inputCount(ins);
                    if (count > lit.inputs.len) return null;
                    for (0..count) |i| {
                        const input = s.values[ins.b + i];
                        if (input == invalid) return null;
                        lit.inputs[i] = input;
                    }
                    lit.pc = pc;
                    lit.count = @intCast(count);
                    lit.result = p.add(.{ .op = ins.op }) orelse return null;
                    break :blk lit.result;
                },
                .read_up, .read_global => if (caller != null or p.delegated) return null else p.bindingField(call, pc, invalid) orelse return null,
                .constant => (if (caller == null) p.literal(code.constants[ins.b]) else p.constant(code.constants[ins.b])) orelse return null,
                .init_local, .read_local, .write_local => blk: {
                    if (ins.op == .write_local and s.values[ins.a] == invalid) return null;
                    if (ins.op == .read_local and ins.b == 1 and s.values[1] == invalid) {
                        if (caller != null or code.kind == .arrow or (call.c == bc.none and !construct)) return null;
                        s.values[1] = p.add(.{ .op = .argument, .reg = if (construct) bc.none else call.c }) orelse return null;
                    }
                    break :blk s.values[ins.b];
                },
                .index_key => s.values[ins.b],
                .get => blk: {
                    if (ins.d != bc.none) return null;
                    const key = s.values[ins.c];
                    if (key == invalid) return null;
                    if (caller != null) break :blk p.arrayAccess(ins, &s) orelse return null;
                    if (p.nodes[key].op == .constant and p.nodes[key].value.isString()) {
                        const receiver = s.values[ins.b];
                        if (receiver != invalid and p.nodes[receiver].op == .field)
                            break :blk p.bindingField(call, pc, @intCast(p.nodes[receiver].reg)) orelse return null;
                        const field = p.callField(ins, &s, false) orelse return null;
                        break :blk field.current;
                    }
                    const base = s.values[ins.b];
                    if (construct or base == invalid or p.nodes[base].op != .argument) return null;
                    const reg = p.nodes[base].reg;
                    p.nodes[key].must_be_number = true;
                    var slot: u8 = 0;
                    while (slot < p.num_regions) : (slot += 1) {
                        const r = p.regions[slot];
                        if (r.reg == reg and r.kind == ins.indexed) break;
                    } else {
                        if (slot == max_regions) return null;
                        p.regions[slot] = .{ .reg = reg, .index = key, .kind = ins.indexed, .write = false, .dynamic = true, .flags = .{ .kind = ins.indexed, .write = false }, .feedback = ins.cache() };
                        p.num_regions += 1;
                    }
                    p.accesses += 1;
                    break :blk p.add(.{ .op = .get, .left = key, .right = key, .reg = slot }) orelse return null;
                },
                .set => {
                    if (caller != null or s.values[ins.c] == invalid) return null;
                    // The deferred commit can only update existing slots.
                    // SSA also handles adding an own field on this path.
                    if (!construct and ins.hasTransition()) return null;
                    const field = p.callField(ins, &s, depth != 0) orelse return null;
                    field.write = true;
                    field.current = s.values[ins.c];
                    continue;
                },
                .jump => {
                    if (ins.a <= pc or ins.a >= code.insts.len) return null;
                    pc = ins.a - 1;
                    continue;
                },
                .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne, .not, .if_true, .if_false => blk: {
                    const truth = ins.op == .if_true or ins.op == .if_false;
                    const unary = truth or ins.op == .not;
                    const lhs = s.values[if (truth) ins.a else ins.b];
                    const rhs = if (unary) p.constant(V.zero) orelse return null else s.values[ins.c];
                    if (lhs == invalid or rhs == invalid) return null;
                    if (caller == null and (ins.op == .eq or ins.op == .ne or ins.op == .strict_eq or ins.op == .strict_ne)) {
                        // Let decision lowering keep identity and nullish
                        // tests in their tagged representation.
                        if (@import("jit_equality.zig").identity(ins) != null or
                            (p.nodes[lhs].op == .constant and !p.nodes[lhs].value.isNumber()) or
                            (p.nodes[rhs].op == .constant and !p.nodes[rhs].value.isNumber())) return null;
                    }
                    if (unary and caller == null and p.nodes[lhs].op == .constant) {
                        const test_value = @import("operations.zig").truthy(p.nodes[lhs].value);
                        if (ins.op == .not) break :blk p.literal(V.boolean(!test_value)) orelse return null;
                        if (ins.b <= pc or ins.b >= code.insts.len) return null;
                        if (test_value == (ins.op == .if_true)) pc = ins.b - 1;
                        continue;
                    }
                    p.nodes[lhs].must_be_number = true;
                    p.nodes[rhs].must_be_number = true;
                    const pred = p.add(.{ .op = if (unary) .not else ins.op, .left = lhs, .right = rhs }) orelse return null;
                    const next = if (truth) pc else pc + 1;
                    if (next >= code.insts.len) return null;
                    const branch = code.insts[next];
                    if ((branch.op != .if_true and branch.op != .if_false) or branch.a != ins.a) {
                        if (caller != null) return null;
                        const yes = p.literal(V.yes) orelse return null;
                        const no = p.literal(V.no) orelse return null;
                        break :blk if (ins.op == .not) p.selectValue(pred, no, yes) orelse return null else p.selectValue(pred, yes, no) orelse return null;
                    }
                    if (branch.b <= next or branch.b >= code.insts.len) return null;
                    if (caller == null) if (split(code, next + 1, branch.b)) |arms| {
                        p.joinBranches(&s, code, ins, branch, pred, arms) orelse return null;
                        pc = arms.join - 1;
                        continue;
                    };
                    if (depth >= 4 or construct) return null;
                    // When a short-circuit expression returns the comparison
                    // itself, its truth value is known on each edge.
                    if (!truth) s.values[ins.a] = if (caller != null) invalid else p.literal(V.boolean(branch.op == .if_false)) orelse return null;
                    const common = p.num_fields;
                    var before: [max_fields]Id = undefined;
                    for (p.fields[0..common], 0..) |field, i| before[i] = field.current;
                    const fall = p.expandPath(call, caller, s, next + 1, depth + 1, null) orelse return null;
                    const fall_fields = p.num_fields;
                    var left: [max_fields]Id = undefined;
                    for (p.fields[0..fall_fields], 0..) |*field, i| {
                        left[i] = field.current;
                        field.current = if (i < common) before[i] else field.initial;
                    }
                    if (!truth and caller == null) s.values[ins.a] = p.literal(V.boolean(branch.op == .if_true)) orelse return null;
                    const taken = p.expandPath(call, caller, s, branch.b, depth + 1, null) orelse return null;
                    const choose_fall = (branch.op == .if_false) != (ins.op == .not);
                    // Both paths have only produced SSA values. Merge every
                    // pending store before publishing any of them.
                    for (p.fields[0..p.num_fields], 0..) |*field, i| {
                        if (!field.write) continue;
                        const x = if (i < fall_fields) left[i] else field.initial;
                        const y = field.current;
                        if (x == invalid or y == invalid) return null;
                        field.current = (if (choose_fall) p.selectValue(pred, x, y) else p.selectValue(pred, y, x)) orelse return null;
                    }
                    return if (choose_fall) p.selectValue(pred, fall, taken) else p.selectValue(pred, taken, fall);
                },
                .move, .pos, .neg, .to_numeric, .inc, .dec, .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .bnot, .shl, .shr, .ushr => blk: {
                    if (ins.op == .move and ins.a == 0 and ins.b == 0) continue;
                    const id = p.expression(ins, &s) orelse return null;
                    if (caller == null and ins.op != .move) {
                        p.nodes[s.values[ins.b]].must_be_number = true;
                        const node = p.nodes[id];
                        if (node.right != invalid) p.nodes[node.right].must_be_number = true;
                    }
                    break :blk id;
                },
                .ret => {
                    if (construct) {
                        // The fresh receiver may only be used as the base of
                        // its own initializers. A previously initialized slot
                        // can be forwarded, but inherited reads may run code.
                        for (p.fields[0..p.num_fields]) |field| {
                            if (field.reg == bc.none) {
                                if (!field.write or field.initial != invalid) return null;
                            } else if (field.write) return null;
                        }
                        const result = s.values[ins.a];
                        if (result == invalid) return null;
                        if (result != s.values[1] and p.nodes[result].op != .constant) return null;
                        return p.literal(V.undef);
                    }
                    if (s.values[1] != invalid) {
                        // This check also rules out bare non-strict calls,
                        // primitive boxing, and eval environments.
                        for (p.fields[0..p.num_fields]) |field| {
                            if (field.reg == call.c) break;
                        } else {
                            for (p.regions[0..p.num_regions]) |region| {
                                if (region.reg == call.c) break;
                            } else return null;
                        }
                    }
                    return if (s.values[ins.a] == invalid) null else s.values[ins.a];
                },
                else => return null,
            };
            if (id == invalid or (ins.a < 3 and !(ins.op == .read_local and ins.a == 1 and ins.b == 1))) return null;
            s.values[ins.a] = id;
        }
        return null;
    }

    pub fn mathCall(call: bc.Inst) ?Plan {
        if (call.builtinCall().intrinsic != .math or call.builtinCall().revision == 0 or call.e != call.builtinCall().math_op.arity()) return null;
        var p = Plan{};
        const x = p.add(.{ .op = .argument, .reg = call.d, .must_be_number = true }) orelse return null;
        const y = if (call.e == 2) p.add(.{ .op = .argument, .reg = call.d + 1, .must_be_number = true }) orelse return null else x;
        p.result = p.add(.{ .op = .call, .left = x, .right = y, .reg = @backingInt(call.builtinCall().math_op) }) orelse return null;
        p.nodes[p.result].last = p.len;
        if (!p.allocate()) return null;
        return p;
    }

    pub fn function(call: bc.Inst) ?Plan {
        return body(call, false, null);
    }
    pub fn initializer(call: bc.Inst, method: *bc.Code) ?Plan {
        var delegated_call = call;
        delegated_call.record(.target, method);
        return body(delegated_call, true, null);
    }
    pub fn instance(call: bc.Inst, method: ?*bc.Code, child: *ChildLiteral) ?Plan {
        var site = call;
        if (method) |code| site.record(.target, code);
        return body(site, method != null, child);
    }
    fn body(call: bc.Inst, delegated: bool, child: ?*ChildLiteral) ?Plan {
        var p = Plan{ .delegated = delegated };
        p.result = p.expand(call, null, child) orelse return null;
        if (child) |lit| if (lit.pc != bc.none) {
            // The allocation is private until the final commit. It can
            // supply output fields but no predicate, arithmetic or other
            // expression can consume it earlier. Inputs stay live even
            // if their original field is overwritten before the return.
            if (p.nodes[lit.result].last != 0 or p.nodes[lit.result].must_be_number) return null;
            for (lit.inputs[0..lit.count]) |input| p.nodes[input].last = p.len;
        };
        p.nodes[p.result].last = p.len;
        for (p.fields[0..p.num_fields]) |field| if (field.write) {
            p.nodes[field.current].last = p.len;
        };
        p.pruneMerges();
        var i = p.len;
        while (i > 0) {
            i -= 1;
            const n = p.nodes[i];
            if (n.op == .if_true and n.must_be_number) {
                p.nodes[n.left].must_be_number = true;
                p.nodes[n.right].must_be_number = true;
            }
        }
        for (p.nodes[0..p.len]) |*node| {
            if (node.op == .get and node.last == 0) return null;
            if (node.op == .argument and node.reg == bc.none and (node.must_be_number or node.last != 0)) return null;
            if (node.op == .constant and !node.value.isNumber() and node.must_be_number) return null;
            // Key literals and receiver-only arguments are consumed by
            // the guards, so do not reserve a floating point register.
            if ((node.op == .constant or node.op == .argument) and node.last == 0 and !node.must_be_number) node.op = .move;
        }

        if (child) |lit| if (lit.pc != bc.none) return p;
        p.profileReads();
        if (!p.assign(call.op == .construct) and !@import("jit_spill.zig").allocate(&p)) return null;
        return p;
    }

    /// Inline an effect-free callback into a traversal of a dense numeric
    /// array. The two array regions are supplied by the caller. A map or
    /// predicate writes to private output, a reduction carries register 7.
    /// Registers 3 and 4 hold the current index and the bound. A guard
    /// failure can discard the entire traversal without observable writes.
    pub fn callback(code: *const bc.Code, reduce: bool) ?Plan {
        if (code.async_fn or code.generator or code.eval_mode or code.regs > max_regs or code.insts.len > max_inline_body) return null;
        switch (code.kind) {
            .function, .arrow, .method => {},
            else => return null,
        }
        var p = Plan{ .counted = true };
        var s = State{};
        const index = p.add(.{ .op = .read_local, .reg = 3 }) orelse return null;
        const bound = p.add(.{ .op = .read_local, .reg = 4 }) orelse return null;
        p.comparison = p.add(.{ .op = .lt, .left = index, .right = bound }) orelse return null;
        p.regions[0] = .{ .reg = 0, .index = index, .kind = .dense, .write = false };
        p.num_regions = 1;
        p.accesses = 1;
        const element = p.add(.{ .op = .get, .left = index, .right = index, .reg = 0 }) orelse return null;
        const acc = if (reduce) p.add(.{ .op = .read_local, .reg = 7 }) orelse return null else invalid;
        for (code.insts, 0..) |ins, pc| {
            const id: Id = switch (ins.op) {
                .declare_local => {
                    if (ins.a < 3 or code.isBoxed(ins.a)) return null;
                    s.values[ins.a] = invalid;
                    continue;
                },
                .argument => if (reduce) switch (ins.b) {
                    0 => acc,
                    1 => element,
                    2 => index,
                    else => return null,
                } else switch (ins.b) {
                    0 => element,
                    1 => index,
                    else => return null,
                },
                .read_global, .read_up => p.binding(code, @intCast(pc)) orelse return null,
                .init_local, .read_local, .write_local, .move => blk: {
                    if (ins.op == .move and ins.a == 0 and ins.b == 0) continue;
                    if (ins.op == .write_local and s.values[ins.a] == invalid) return null;
                    break :blk s.values[ins.b];
                },
                .constant => blk: {
                    const value = code.constants[ins.b];
                    if (value.isString()) break :blk p.add(.{ .op = .to_key, .value = value, .reg = ins.b }) orelse return null;
                    break :blk p.constant(value) orelse return null;
                },
                .get => blk: {
                    if (s.values[ins.b] != element) return null;
                    break :blk p.fieldAccess(ins, &s) orelse return null;
                },
                .pos, .neg, .to_numeric, .inc, .dec, .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .bnot, .shl, .shr, .ushr => p.expression(ins, &s) orelse return null,
                .lt, .le, .gt, .ge, .strict_eq, .strict_ne, .eq, .ne, .not => blk: {
                    if (reduce or pc + 1 >= code.insts.len or code.insts[pc + 1].op != .ret or code.insts[pc + 1].a != ins.a) return null;
                    const zero = p.constant(V.zero) orelse return null;
                    const one = p.constant(V.int(1)) orelse return null;
                    const left = s.values[ins.b];
                    const right = if (ins.op == .not) zero else s.values[ins.c];
                    if (left == invalid or right == invalid) return null;
                    const pred = p.add(.{ .op = ins.op, .left = left, .right = right }) orelse return null;
                    // The backend's unary comparison is a truth test.
                    const select = p.add(.{ .op = .if_true, .reg = pred, .left = if (ins.op == .not) zero else one, .right = if (ins.op == .not) one else zero }) orelse return null;
                    p.nodes[left].last = select;
                    p.nodes[right].last = select;
                    p.boolean_result = true;
                    break :blk select;
                },
                .ret => {
                    p.result = s.values[ins.a];
                    break;
                },
                else => return null,
            };
            if (id == invalid or (ins.a < 3 and !(ins.op == .read_local and ins.a == 1 and ins.b == 1))) return null;
            s.values[ins.a] = id;
        }
        if (p.result == invalid or p.nodes[p.result].op == .to_key) return null;
        if (reduce) {
            p.nodes[acc].next = p.result;
        } else {
            p.regions[1] = .{ .reg = 1, .index = index, .kind = .float64, .write = true };
            p.num_regions += 1;
            p.accesses += 1;
            _ = p.add(.{ .op = .set, .left = index, .right = p.result, .reg = 1 }) orelse return null;
        }
        const one = p.constant(V.int(1)) orelse return null;
        const step = p.add(.{ .op = .add, .left = index, .right = one }) orelse return null;
        p.nodes[index].next = step;
        p.nodes[step].last = p.len;
        if (reduce) p.nodes[p.result].last = p.len;
        if (!p.finishFields(&s) or !p.validateRegions(&s) or !p.allocate()) return null;
        return p;
    }

    fn local(p: *Plan, s: *State, code: *const bc.Code, reg: Index) ?Id {
        if (reg < 3 or code.isBoxed(reg) or s.roles[reg] == .temp) return null;
        if (s.roles[reg] == .block and s.values[reg] == invalid) return null;
        if (s.roles[reg] == .unknown) {
            s.roles[reg] = .local;
            s.values[reg] = p.add(.{ .op = .read_local, .reg = reg }) orelse return null;
        }
        return s.values[reg];
    }

    fn binding(p: *Plan, code: *const bc.Code, pc: Index) ?Id {
        const read = code.insts[pc];
        for (p.nodes[0..p.len], 0..) |n, i| {
            if (n.reg & binding_flag == 0) continue;
            const old = code.insts[n.reg & ~binding_flag];
            if (old.op == read.op and old.b == read.b) return @intCast(i);
        }
        return p.add(.{ .op = .read_up, .reg = pc | binding_flag });
    }

    fn isSource(n: Node) bool {
        return n.op == .read_local or n.op == .read_up;
    }

    /// Resolve a single-use callee register to an invariant binding. The
    /// runtime checks global data descriptors without invoking accessors.
    fn callee(p: *Plan, code: *const bc.Code, pc: Index) bool {
        if (p.num_calls == p.calls.len) return false;
        const load = code.insts[pc];
        if (load.op == .read_local) {
            if (load.b < 3 or code.isBoxed(load.b)) return false;
            for (code.insts[p.head..p.tail]) |ins| {
                if ((ins.op == .write_local or ins.op == .declare_local) and ins.a == load.b) return false;
            }
        }
        for (code.insts[pc + 1 .. p.tail], pc + 1..) |ins, i| {
            if (ins.op == .call and ins.b == load.a and ins.callTarget() != null) {
                p.calls[p.num_calls] = .{ .load = pc, .site = @intCast(i) };
                p.num_calls += 1;
                return true;
            }
            if (ins.a == load.a) return false;
        }
        return false;
    }

    /// Match an invariant binding, a literal property, and a direct call.
    /// The descriptor and built-in identity are checked on every entry.
    fn mathMethod(p: *Plan, code: *const bc.Code, pc: Index, s: *State) bool {
        if (p.num_calls == p.calls.len or pc + 3 >= p.tail) return false;
        const receiver = code.insts[pc];
        const key = code.insts[pc + 1];
        const get = code.insts[pc + 2];
        if (key.op != .constant or get.op != .get or get.d != bc.none or get.b != receiver.a or get.c != key.a) return false;
        if (receiver.a == key.a or get.a == receiver.a or get.a == key.a) return false;
        const name = code.constants[key.b];
        if (!name.isString()) return false;
        const math = Math.lookup(name.bytes()) orelse return false;
        if (receiver.op == .read_local) {
            if (receiver.b < 3 or code.isBoxed(receiver.b)) return false;
            for (code.insts[p.head..p.tail]) |ins| if ((ins.op == .write_local or ins.op == .declare_local) and ins.a == receiver.b) return false;
        }
        const temps = [_]Index{ receiver.a, key.a, get.a };
        for (temps) |reg| if (reg < 3 or s.roles[reg] == .local) return false;
        for (code.insts[pc + 3 .. p.tail], pc + 3..) |ins, i| {
            if (ins.op == .call and ins.b == get.a) {
                if (ins.c != receiver.a or ins.e != math.arity() or ins.evalScope() != null) return false;
                p.calls[p.num_calls] = .{ .load = pc + 2, .site = @intCast(i), .math = math };
                p.num_calls += 1;
                for (temps) |reg| {
                    s.roles[reg] = .temp;
                    s.values[reg] = invalid;
                }
                return true;
            }
            if (ins.a == get.a or ins.a == receiver.a) return false;
        }
        return false;
    }

    fn intrinsic(p: *Plan, op: Math, call: bc.Inst, s: *const State) ?Id {
        const x = s.values[call.d];
        const y = if (call.e == 2) s.values[call.d + 1] else x;
        if (x == invalid or y == invalid) return null;
        p.nodes[x].must_be_number = true;
        p.nodes[y].must_be_number = true;
        const tag = @backingInt(op);
        for (p.nodes[0..p.len], 0..) |node, i| {
            if (node.op == .call and node.reg == tag and node.left == x and node.right == y) return @intCast(i);
        }
        return p.add(.{ .op = .call, .left = x, .right = y, .reg = tag });
    }

    /// A method read can be elided when its sole user calls the method
    /// with the original receiver. Guard the prototype descriptor at entry
    /// and prove the argument stays inside the validated range.
    fn indexedMethod(p: *Plan, code: *const bc.Code, pc: Index, s: *const State) bool {
        if (p.comparison == invalid or p.num_calls == p.calls.len or pc <= p.head) return false;
        const load = code.insts[pc];
        const key = code.insts[pc - 1];
        if (load.d != bc.none or key.op != .constant or key.a != load.c or load.a == load.b) return false;
        const name = code.constants[key.b].bytes();
        const method: bc.Indexed = if (std.mem.eql(u8, name, "get")) .map_value else if (std.mem.eql(u8, name, "charCodeAt")) .char_unit else if (std.mem.eql(u8, name, "codePointAt")) .char_point else return false;
        const base = s.values[load.b];
        if (base == invalid or (!isSource(p.nodes[base]) and p.nodes[base].op != .array)) return false;
        for (code.insts[pc + 1 .. p.tail], pc + 1..) |ins, i| {
            if (ins.op == .call and ins.b == load.a) {
                if (ins.c != load.b or ins.e != 1 or ins.evalScope() != null) return false;
                p.calls[p.num_calls] = .{ .load = pc, .site = @intCast(i), .method = method };
                p.num_calls += 1;
                return true;
            }
            if (ins.a == load.a or ins.a == load.b) return false;
        }
        return false;
    }

    fn pushMethod(p: *Plan, code: *const bc.Code, pc: Index, s: *const State) bool {
        if (p.push_site != bc.none or p.comparison == invalid or pc <= p.head) return false;
        const load = code.insts[pc];
        const key = code.insts[pc - 1];
        if (load.d != bc.none or key.op != .constant or key.a != load.c or load.a == load.b) return false;
        const name = code.constants[key.b].bytes();
        const sink: Sink = if (std.mem.eql(u8, name, "push")) .array else if (std.mem.eql(u8, name, "set")) .map else if (std.mem.eql(u8, name, "add")) .set else return false;
        const base = s.values[load.b];
        if (base == invalid or !isSource(p.nodes[base])) return false;
        for (code.insts[pc + 1 .. p.tail], pc + 1..) |ins, i| {
            if (ins.op == .call and ins.b == load.a) {
                const arity: u32 = if (sink == .map) 2 else 1;
                if (ins.c != load.b or ins.e != arity or ins.evalScope() != null or ins.tail) return false;
                p.sink = sink;
                p.push_site = @intCast(i);
                p.nodes[base].op = .array;
                return true;
            }
            if (ins.a == load.a or ins.a == load.b) return false;
        }
        return false;
    }

    fn pushValues(p: *Plan, s: *State, call: bc.Inst, start: Index, width: Index, object: bool) bool {
        if (width == 0 or width > max_regions - p.num_regions) return false;
        const base = s.values[call.c];
        if (base == invalid or p.nodes[base].op != .array or s.roles[call.a] == .local) return false;
        const index = p.nodes[p.comparison].left;
        if (p.sink != .array) {
            p.pushed_key = s.values[call.d];
            if (p.pushed_key == invalid) return false;
            const key = &p.nodes[p.pushed_key];
            // A key used only as the argument of Map.set or Set.add
            // need not be numeric. Keep its original tagged value.
            if (key.op == .get and key.member == null) {
                const keys = p.regions[key.reg];
                if (keys.kind != .dense or keys.index != index) return false;
                key.projected = true;
            }
        }
        for (0..width) |i| {
            var val = if (p.sink == .set) index else s.values[start + i];
            if (val == invalid) return false;
            // An unobserved literal + number can be materialized at
            // commit, just like a numeric field of a fresh object.
            const n = &p.nodes[val];
            if (!object and n.op == .add) {
                const prefix = p.nodes[n.left].op == .to_key;
                const suffix = p.nodes[n.right].op == .to_key;
                if (prefix != suffix) {
                    p.affix = .{ .literal = p.nodes[if (prefix) n.left else n.right].value, .prefix = prefix };
                    n.projected = true;
                    val = if (prefix) n.right else n.left;
                }
            }
            const slot = p.num_regions;
            p.regions[slot] = .{ .reg = p.nodes[base].reg, .index = index, .kind = .dense, .write = true, .output = @intCast(i + 1) };
            p.num_regions += 1;
            p.accesses += 1;
            _ = p.add(.{ .op = .set, .left = index, .right = val, .reg = slot }) orelse return false;
        }
        // Do not optimize uses of the return value (the new length).
        s.roles[call.a] = .temp;
        s.values[call.a] = invalid;
        return true;
    }

    fn planOutput(p: *Plan, code: *const bc.Code) bool {
        const push = p.push_site != bc.none;
        const cmp = p.nodes[p.comparison];
        var dest: ?Index = null;
        var extra: [max_regions - 1]Index = undefined;
        var extra_count: u8 = 0;
        for (p.regions[0..p.num_regions]) |r| if (r.output != 0) {
            dest = r.reg;
            break;
        };
        if (push and dest == null) return false;
        if (!push and p.num_regions != 0) {
            // Also cover a[i] = number, including arrays created by new
            // Array(n) whose named length exceeds the initialized prefix.
            // Leave in-place read/modify/write loops on the dense path.
            for (p.regions[0..p.num_regions], 0..) |*r, slot| {
                if (!r.write or r.kind != .dense or r.index != cmp.left or r.flags.bound) continue;
                var uses: usize = 0;
                for (p.nodes[0..p.len]) |node| if ((node.op == .get or node.op == .set) and node.reg == slot) {
                    uses += 1;
                };
                if (uses != 1) continue;
                for (p.regions[0..p.num_regions], 0..) |other, j| {
                    if (j != slot and other.reg == r.reg) break;
                } else {
                    if (dest == null) dest = r.reg else {
                        extra[extra_count] = r.reg;
                        extra_count += 1;
                    }
                    r.output = 1 + extra_count;
                    r.flags.output = @intCast(r.output);
                    for (p.nodes[0..p.len]) |*node| if (node.op == .set and node.reg == slot) {
                        node.checked = true;
                    };
                    r.precheck = .none;
                }
            }
        }
        const reg = dest orelse return true;
        const limit = p.nodes[cmp.right];
        var plan = Output{
            .reg = reg,
            .counter = p.nodes[cmp.left].reg,
            .push = push,
            .stride = p.stride,
            .sink = p.sink,
            .extra = extra,
            .extra_count = extra_count,
            .iterator = if (p.iterator_index != 0) code.insts[p.head].b else bc.none,
            .inclusive = cmp.op == .le,
            .literal = p.pushed_literal,
            .affix = p.affix,
            .width = if (p.pushed_literal != bc.none) @intCast(code.tables().literals[p.pushed_literal].names.len) else 1,
            .limit = switch (limit.op) {
                .constant => .{ .constant = limit.value },
                .read_local => .{ .local = limit.reg },
                .field => .{ .field = limit.reg },
                .index_key => .{ .region = limit.reg },
                else => return false,
            },
        };
        for (p.regions[0..p.num_regions]) |r| {
            if (r.output != 0) continue;
            if (r.reg == reg) return false;
            plan.other[plan.other_count] = r.reg;
            plan.other_count += 1;
        }
        if (p.sink != .array) {
            const key = p.nodes[p.pushed_key];
            if (key.op == .get and key.projected and key.member == null) {
                // Reads stay valid until commit. The hole check runs at
                // the head of each iteration, before any stores.
                const keys = &p.regions[key.reg];
                if (keys.kind != .dense or keys.index != cmp.left or keys.output != 0 or keys.dynamic or p.member_writes != 0) return false;
                for (p.regions[0..p.num_regions]) |r| if (r.write and r.output == 0) return false;
                for (p.fields[0..p.num_fields]) |field| if (field.write) return false;
                if (keys.precheck == .none) keys.precheck = .present;
                plan.key_source = keys.reg;
            } else {
                var keys = Region{ .reg = reg, .index = p.pushed_key, .kind = .map_value, .write = true };
                if (!p.prepareRegion(&keys, cmp.left)) return false;
                plan.key = keys.flags;
            }
        }
        p.output = plan;
        return true;
    }

    /// Follow short chains of plain fields and constant subscripts.
    /// Each link is guarded at the original iteration. Do not speculate
    /// through a pending write, even for a different syntactic receiver.
    fn project(p: *Plan, ins: bc.Inst, base: Id, key: Id, index: Id) ?Id {
        const obj = &p.nodes[base];
        if (obj.op != .get or obj.member_next != invalid or obj.member_depth >= 4 or p.regions[obj.reg].kind != .dense) return null;
        const cache = ins.cache() orelse return null;
        const name = if (index == invalid) p.nodes[key].value else V.undef;
        for (p.nodes[0..p.len]) |n| {
            if (n.op == .set) return null;
            if (index == invalid and n.member_next != invalid and std.mem.eql(u8, n.value.bytes(), name.bytes())) return null;
        }
        p.has_members = true;
        p.field_accesses += 1;
        obj.projected = true;
        return p.add(.{ .op = .get, .left = obj.left, .right = obj.right, .reg = obj.reg, .member = cache, .value = name, .member_parent = if (obj.member != null) base else invalid, .member_index = index, .member_depth = obj.member_depth + 1 });
    }

    /// Model each ordinary numeric data property as a loop input. A guard
    /// obtains its current descriptor and rejects aliases between slots.
    /// Later reads in this iteration see the latest preceding assignment.
    fn fieldAccess(p: *Plan, ins: bc.Inst, s: *State) ?Id {
        const write = ins.op == .set;
        if (ins.d != bc.none or (write and p.comparison == invalid)) return null;
        const base = s.values[if (write) ins.a else ins.b];
        const key = s.values[if (write) ins.b else ins.c];
        if (base == invalid or key == invalid or p.nodes[key].op != .to_key) return null;
        const obj = &p.nodes[base];
        // Project a numeric field from an array element. Check the actual
        // element and layout every iteration. An accessor, missing member,
        // hole or non-number exits before this iteration commits anything.
        if (!write and obj.op == .get and obj.member != null) return p.project(ins, base, key, invalid);
        if (obj.op == .get and obj.member == null and p.regions[obj.reg].kind == .dense) {
            const cache = ins.cache() orelse return null;
            if (write and s.values[ins.c] == invalid) return null;
            for (p.nodes[0..p.len]) |n| if (n.op == .set) return null;
            obj.projected = true;
            p.has_members = true;
            p.field_accesses += 1;
            const name = p.nodes[key].value;
            var found: ?Id = null;
            for (p.nodes[0..p.len], 0..) |n, i| {
                if (n.member == null or n.member_index != invalid or !std.mem.eql(u8, n.value.bytes(), name.bytes())) continue;
                // Distinct indices or arrays can still contain the same
                // object. Only forward through the identical element.
                if (n.reg == obj.reg and n.member_parent == invalid) found = @intCast(i) else if (write or n.member_next != invalid) return null;
            }
            const id = found orelse p.add(.{ .op = .get, .left = obj.left, .right = obj.right, .reg = obj.reg, .member = cache, .value = name, .member_depth = 1 }) orelse return null;
            const member = &p.nodes[id];
            if (write) {
                if (member.projected) return null;
                member.member_next = s.values[ins.c];
            }
            return if (member.member_next == invalid) id else member.member_next;
        }
        if (write and s.values[ins.c] == invalid) return null;
        p.field_accesses += 1;
        if (p.comparison == invalid) p.condition_fields += 1;
        // A conditional receiver can be scalar-replaced when both
        // alternatives are invariant objects. Guard both sets of fields.
        // Conditional stores update the chosen field and carry the old
        // value of the other field into the next iteration.
        if (obj.op == .if_true) {
            const a = p.fieldSlot(obj.left, key) orelse return null;
            const b = p.fieldSlot(obj.right, key) orelse return null;
            obj.projected = true;
            const predicate: Id = @intCast(obj.reg);
            if (!write) return p.selectValue(predicate, a.current, b.current);
            const value = s.values[ins.c];
            a.write = true;
            b.write = true;
            if (a == b) a.current = value else {
                a.current = p.selectValue(predicate, value, a.current) orelse return null;
                b.current = p.selectValue(predicate, b.current, value) orelse return null;
            }
            return value;
        }
        const field = p.fieldSlot(base, key) orelse return null;
        if (write) {
            field.write = true;
            field.current = s.values[ins.c];
        }
        return field.current;
    }

    fn selectValue(p: *Plan, predicate: Id, yes: Id, no: Id) ?Id {
        const lhs = p.nodes[yes];
        const rhs = p.nodes[no];
        // Forward a previous conditional assignment through a read of
        // the same receiver, preserving the other arm for future reads.
        const a = if (lhs.op == .if_true and lhs.reg == predicate) lhs.left else yes;
        const b = if (rhs.op == .if_true and rhs.reg == predicate) rhs.right else no;
        if (a == b) return a;
        for (p.nodes[0..p.len], 0..) |node, i| {
            if (node.op == .if_true and node.reg == predicate and node.left == a and node.right == b) return @intCast(i);
        }
        const id = p.add(.{ .op = .if_true, .left = a, .right = b, .reg = predicate }) orelse return null;
        const pred = p.nodes[predicate];
        p.nodes[pred.left].last = id;
        p.nodes[pred.right].last = id;
        return id;
    }

    fn fieldSlot(p: *Plan, base: Id, key: Id) ?*Field {
        const obj = &p.nodes[base];
        if (!isSource(obj.*) and obj.op != .object) return null;
        obj.op = .object;
        const name = p.nodes[key].value.bytes();
        var slot: u8 = 0;
        while (slot < p.num_fields) : (slot += 1) {
            const field = p.fields[slot];
            if (field.reg == obj.reg and std.mem.eql(u8, name, field.name)) break;
        } else {
            if (slot == p.fields.len) return null;
            const id = p.add(.{ .op = .field, .reg = slot }) orelse return null;
            p.fields[slot] = .{ .reg = obj.reg, .key = p.nodes[key].reg, .name = name, .initial = id, .current = id };
            p.num_fields += 1;
        }
        return &p.fields[slot];
    }

    // Branches also merge compiler temporaries. Their registers may
    // already hold an unrelated array or object from a previous expression.
    // A merge overwritten before any use must not keep those operands live.
    // Only the synthetic merges may be dropped: real operations can still
    // require a guard even when JavaScript discards their results.
    fn pruneMerges(p: *Plan) void {
        for (p.nodes[0..p.len]) |n| {
            if (n.op == .if_true and n.last == 0) break;
        } else return;
        for (p.nodes[0..p.len]) |*n| {
            if (n.last != p.len) n.last = 0;
            if (n.member_next != invalid) p.nodes[n.member_next].last = p.len;
        }
        for (p.fields[0..p.num_fields]) |f| if (f.write) {
            p.nodes[f.current].last = p.len;
        };
        var i = p.len;
        while (i != 0) {
            i -= 1;
            const n = p.nodes[i];
            if (n.left == invalid) continue;
            if (n.op == .if_true) {
                if (n.last == 0 and !n.must_be_number) continue;
                const pred = p.nodes[n.reg];
                p.nodes[pred.left].last = @max(i, p.nodes[pred.left].last);
                p.nodes[pred.right].last = @max(i, p.nodes[pred.right].last);
            }
            p.nodes[n.left].last = @max(i, p.nodes[n.left].last);
            if (n.right != invalid) p.nodes[n.right].last = @max(i, p.nodes[n.right].last);
        }
    }

    fn finishFields(p: *Plan, s: *const State) bool {
        // Any binding not used as an object or indexed region is a numeric
        // invariant. Use the field guard to share its liveness and alias
        // checks with ordinary data properties.
        for (p.nodes[0..p.len], 0..) |*n, i| {
            if (n.op != .read_up) continue;
            if (p.num_fields == p.fields.len) return false;
            p.fields[p.num_fields] = .{ .reg = n.reg, .key = bc.none, .name = "", .initial = @intCast(i), .current = @intCast(i) };
            n.op = .field;
            n.reg = p.num_fields;
            p.num_fields += 1;
        }
        // Store addresses are private to this iteration. All guards must
        // run before publishing any changes, including when the source and
        // destination are the same object in successive iterations.
        for (p.nodes[0..p.len]) |*node| if (node.member_next != invalid) {
            if (p.num_fields + p.member_writes >= max_fields) return false;
            for (p.fields[0..p.num_fields]) |field| {
                if (field.key != bc.none and std.mem.eql(u8, node.value.bytes(), field.name)) return false;
            }
            const next = &p.nodes[node.member_next];
            switch (next.op) {
                .object, .array, .to_key, .bigint => return false,
                else => {},
            }
            next.last = p.len;
            node.member_slot = p.num_fields + p.member_writes;
            p.member_writes += 1;
        };
        for (p.fields[0..p.num_fields]) |field| {
            if (field.write and p.has_members) return false;
            if (field.write and field.current != field.initial) {
                p.nodes[field.initial].next = field.current;
                p.nodes[field.current].last = p.len;
            }
        }
        for (p.nodes[0..p.len], 0..) |node, i| {
            if (node.must_be_number and (node.op == .array or node.op == .object or node.op == .to_key)) return false;
            if (node.projected and (node.last != 0 or node.must_be_number)) return false;
            if (node.op == .object) {
                if (node.reg & binding_flag == 0 and s.values[node.reg] != i) return false;
                if (node.last != 0) for (p.nodes[0..p.len]) |consumer| {
                    if (consumer.left != i and consumer.right != i) continue;
                    if (consumer.op != .if_true or !consumer.projected) return false;
                };
            }
            if (node.op == .to_key and node.last != 0) for (p.nodes[0..p.len]) |consumer| {
                if (consumer.left != i and consumer.right != i) continue;
                if (consumer.op != .add or !consumer.projected) return false;
            };
            if (node.next != invalid) switch (p.nodes[node.next].op) {
                .object, .array, .to_key => return false,
                else => {},
            };
        }
        return true;
    }

    // An in-place dense update already guarded the old number and
    // stored a number without coercion. A following read of the same
    // element can use that SSA value, including from an inlined callee.
    // Any intervening store may alias, even through another region.
    fn updatedValue(p: *const Plan, slot: u8) ?Id {
        const region = p.regions[slot];
        if (!region.write or region.kind != .dense or region.output != 0) return null;
        var i = p.len;
        while (i > 0) {
            i -= 1;
            const node = p.nodes[i];
            if (node.op != .set) continue;
            if (node.reg != slot) return null;
            switch (p.nodes[node.right].op) {
                .add, .sub, .mul, .div, .neg => {},
                else => return null,
            }
            // Retain a checked read so the output planner cannot
            // reinterpret the loop as construction of a new array.
            for (p.nodes[0..i]) |earlier| {
                if (earlier.op == .get and earlier.reg == slot and earlier.member == null and !earlier.projected)
                    return node.right;
            }
            return null;
        }
        return null;
    }

    fn regionLength(p: *Plan, base: Id) ?Id {
        if (p.comparison != invalid or p.length != invalid or base == invalid or !isSource(p.nodes[base])) return null;
        p.nodes[base].op = .array;
        p.length = p.add(.{ .op = .index_key, .reg = p.nodes[base].reg }) orelse return null;
        return p.length;
    }

    fn arrayAccess(p: *Plan, ins: bc.Inst, s: *State) ?Id {
        const write = ins.op == .set;
        if (p.comparison == invalid or ins.d != bc.none) return null;
        const base = s.values[if (write) ins.a else ins.b];
        const index = s.values[if (write) ins.b else ins.c];
        const value = if (write) s.values[ins.c] else index;
        if (base == invalid or index == invalid or value == invalid) return null;
        const source = &p.nodes[base];
        if (!write and source.op == .get and p.nodes[index].op == .constant) {
            const sub = p.nodes[index].value.asNum();
            if (!(sub >= 0 and sub <= 127 and sub == @trunc(sub))) return null;
            return p.project(ins, base, invalid, @intFromFloat(sub));
        }
        if (!isSource(source.*) and source.op != .array) return null;
        source.op = .array;
        var slot: u8 = 0;
        while (slot < p.num_regions) : (slot += 1) {
            const reg = &p.regions[slot];
            if (reg.reg != source.reg) continue;
            if (reg.kind != ins.indexed) {
                // charCodeAt and codePointAt may address the same string,
                // but a lead surrogate has different values in each view.
                if (reg.kind.isCharacter() and ins.indexed.isCharacter()) continue;
                return null;
            }
            if (reg.index != index) continue;
            reg.write = reg.write or write;
            break;
        } else {
            if (slot == p.regions.len) return null;
            p.regions[slot] = .{ .reg = source.reg, .index = index, .kind = ins.indexed, .write = write, .feedback = ins.cache() };
            p.num_regions += 1;
        }
        p.accesses += 1;
        if (!write) if (p.updatedValue(slot)) |id| return id;
        return p.add(.{ .op = ins.op, .left = index, .right = value, .reg = slot });
    }

    /// Bounds checks can move out of the loop only when the index starts
    /// at a nonnegative integer and advances by exactly one toward a fixed
    /// integer limit. The runtime proves the range fits every region.
    fn unitStride(p: *const Plan, id: Id) bool {
        const index = p.nodes[id];
        if (index.op != .read_local or index.next == invalid) return false;
        const step = p.nodes[index.next];
        return step.op == .add and step.left == id and p.nodes[step.right].op == .constant and p.nodes[step.right].value.is(V.int(1));
    }

    /// Rebase the address once for a parallel induction variable or for
    /// i + invariant. Only integral invariants with exact sums throughout
    /// the entire 32-bit counter range are accepted at runtime.
    fn prepareRegion(p: *const Plan, r: *Region, induction: Id) bool {
        r.flags = .{ .kind = r.kind, .write = r.write, .output = @intCast(r.output) };
        if (p.iterator_index != 0 and r.reg == p.nodes[p.length].reg) r.flags.iterator_index = p.iterator_index;
        if (r.index == induction and r.kind != .map_value) {
            r.flags.bound = p.length != invalid and p.nodes[p.length].reg == r.reg;
            return true;
        }
        if (r.flags.iterator_index != 0) return false;
        var id = r.index;
        var displacement: i32 = 0;
        r.flags.counter = @intCast(p.nodes[induction].reg);
        while (true) {
            const n = p.nodes[id];
            if (n.op != .add and n.op != .sub) break;
            const swap = n.op == .add and (p.nodes[n.left].op == .constant or n.right == induction);
            const delta = p.nodes[if (swap) n.left else n.right];
            id = if (swap) n.right else n.left;
            if (delta.op != .constant) {
                if (id != induction or delta.next != invalid) return false;
                r.flags.shift = switch (delta.op) {
                    .read_local => if (n.op == .add) .add_local else .sub_local,
                    .field => if (n.op == .add) .add_field else .sub_field,
                    else => return false,
                };
                r.flags.secondary = @intCast(delta.reg);
                break;
            }
            const amount = if (n.op == .add) delta.value.asNum() else -delta.value.asNum();
            if (!(@abs(amount) <= 32767 and @trunc(amount) == amount)) return false;
            displacement += @as(i32, @intFromFloat(amount));
            if (@abs(displacement) > 32767) return false;
        }
        r.flags.offset = @intCast(displacement);
        if (!p.unitStride(id)) return false;
        if (r.flags.shift == .none) r.flags.secondary = @intCast(p.nodes[id].reg);
        return true;
    }

    /// A checked read of the next slot proves that on the next
    /// iteration the write will replace an existing dense element.
    /// A numeric store through an alias cannot punch a hole. Check
    /// just the first destination before the scalar body starts.
    pub fn coveredWrite(p: *const Plan) ?Index {
        if (!p.counted or !p.counter() or p.num_regions < 2 or p.output != null or p.iterator_index != 0 or p.has_members or p.exit_test != invalid) return null;
        const index = p.nodes[p.nodes[p.comparison].left].reg;
        for (p.nodes[0..p.len]) |n| {
            if (n.op != .set or n.checked or n.projected or n.member != null) continue;
            const dst = p.regions[n.reg];
            if (dst.kind != .dense or dst.dynamic or dst.flags.shift != .none or dst.output != 0) continue;
            const base = if (dst.flags.counter == 0) index else dst.flags.secondary;
            for (p.nodes[0..p.len]) |read| {
                if (read.op != .get or read.checked or read.projected or read.member != null or read.last == 0) continue;
                const r = p.regions[read.reg];
                if (r.reg == dst.reg and r.kind == .dense and !r.dynamic and r.flags.shift == .none and
                    r.flags.counter != 0 and r.flags.secondary == base and
                    @as(i32, r.flags.offset) == @as(i32, dst.flags.offset) + 1 and @popCount(r.kinds) <= 1)
                    return n.reg;
            }
        }
        return null;
    }

    // A single dense destination at k*i + b can use one contiguous
    // scratch column. The output guard checks aliases with all inputs
    // before any writes. The bias must remain fixed across iterations.
    fn stridedWrite(p: *const Plan, r: *const Region, index: Id) ?Stride {
        if (r.kind != .dense or p.push_site != bc.none or p.iterator_index != 0 or
            p.countdown != bc.none or p.sink != .array or p.stride != null) return null;
        for (p.regions[0..p.num_regions]) |*other| {
            if (r != other and (other.write or other.reg == r.reg)) return null;
        }
        var uses: usize = 0;
        for (p.nodes[0..p.len]) |node| if ((node.op == .get or node.op == .set) and &p.regions[node.reg] == r) {
            uses += 1;
        };
        if (uses != 1) return null;
        var out: Stride = .{};
        var mul = p.nodes[r.index];
        if (mul.op == .add) {
            const swapped = p.nodes[mul.right].op == .mul;
            const delta = p.nodes[if (swapped) mul.left else mul.right];
            if (delta.next != invalid) return null;
            if (delta.op == .constant) {
                if (!delta.value.isSmallInteger() or delta.value.asNum() < 0 or delta.value.asNum() > 65535) return null;
                out.offset = @intFromFloat(delta.value.asNum());
            } else if (delta.op == .read_local and delta.reg & binding_flag == 0) {
                out.local = delta.reg;
            } else return null;
            mul = p.nodes[if (swapped) mul.right else mul.left];
        }
        if (mul.op != .mul or (mul.left != index and mul.right != index)) return null;
        const scale = p.nodes[if (mul.left == index) mul.right else mul.left];
        // The next index stays within the dense insertion threshold.
        if (scale.op != .constant or !scale.value.isSmallInteger() or
            scale.value.asNum() < 2 or scale.value.asNum() > 1024) return null;
        out.scale = @intFromFloat(scale.value.asNum());
        return out;
    }

    fn validateRegions(p: *Plan, s: *const State) bool {
        const test_node = p.nodes[p.comparison];
        if (test_node.op != .lt and test_node.op != .le) return false;
        const index = p.nodes[test_node.left];
        const limit = p.nodes[test_node.right];
        if (index.op != .read_local or index.next == invalid or limit.next != invalid) return false;
        if (p.length != invalid) {
            if (test_node.right != p.length or test_node.op != .lt) return false;
            for (p.regions[0..p.num_regions]) |r| {
                if (r.reg == limit.reg and r.index == test_node.left) break;
            } else return false;
        } else if (limit.op != .read_local and limit.op != .constant and limit.op != .field) return false;
        if (!p.unitStride(test_node.left)) return false;
        for (p.regions[0..p.num_regions]) |*r| if (!p.prepareRegion(r, test_node.left)) {
            if (r.write) {
                p.stride = p.stridedWrite(r, test_node.left) orelse return false;
                r.output = 1;
                r.flags = .{ .kind = .dense, .write = true, .output = 1 };
                continue;
            }
            // Index expressions such as (i+1)&mask are not affine.
            // Check each computed index before touching its array.
            if (r.write or r.kind == .map_value or r.flags.iterator_index != 0 or r.output != 0) return false;
            r.dynamic = true;
            r.flags = .{ .kind = r.kind, .write = false };
        };
        var store = false;
        var checked: [max_regions]bool = @splat(false);
        for (p.nodes[0..p.len], 0..) |*node, i| {
            if (node.op == .array and ((node.reg & binding_flag == 0 and s.values[node.reg] != i) or node.last != 0)) return false;
            if (node.next != invalid and p.nodes[node.next].op == .array) return false;
            if (node.op != .get and node.op != .set) continue;
            if (node.projected) {
                if (node.last != 0 or node.must_be_number) return false;
                continue;
            }
            if (node.member != null) {
                if (store or p.regions[node.reg].dynamic) return false;
                if (node.last == 0 and node.member_index != invalid) return false;
                // Only convert Booleans, null and undefined for a test.
                // If this value escapes or is also used for arithmetic,
                // its exact JS type is significant.
                if (!node.must_be_number and node.last != 0 and node.last < p.len) {
                    for (p.nodes[0..p.len]) |user| {
                        if (user.next == i or user.member_next == i or user.right == i or (user.left == i and user.op != .not)) break;
                    } else node.truth_test = true;
                }
                if (node.must_be_number and node.last == 0) node.last = p.len;
                continue;
            }
            if (node.op == .get and node.last == 0) return false;
            // A dense guard can fail on a hole or a non-number. Move any
            // guard after a store to this iteration's entry instead. Reads
            // and writes still execute in source order, even for aliases.
            // A successful load or numeric store proves later accesses to
            // this same slot cannot fail until the counter advances.
            const region = &p.regions[node.reg];
            if (region.dynamic) {
                if (store or node.op == .set or node.member != null) return false;
                continue;
            }
            if (region.kind == .map_value and (store or node.op == .set or region.flags.bound)) return false;
            if (region.output != 0) {
                node.checked = true;
                store = true;
                continue;
            }
            if (region.kind == .dense) {
                if (store and !checked[node.reg]) region.precheck = if (node.op == .get) .number else .present;
                node.checked = store or checked[node.reg];
                checked[node.reg] = true;
            }
            if (node.op == .set) store = true;
        }
        return true;
    }

    /// Speculate on unboxed arithmetic and guarded element reads.
    /// Any failed read guard exits before this iteration takes effect.
    /// Reject calls, writes to memory, declarations and side exits.
    fn conditional(p: *Plan, code: *const bc.Code, s: *State, pc: Index, end: Index, depth: u8) ?Index {
        if (depth == 4) return null;
        const first = code.insts[pc];
        const truth = first.op == .if_true or first.op == .if_false;
        const unary = first.op == .not or truth;
        const branch_pc = if (truth) pc else pc + 1;
        if (branch_pc >= end) return null;
        const branch = code.insts[branch_pc];
        if ((branch.op != .if_false and branch.op != .if_true) or branch.a != first.a or branch.b <= branch_pc or branch.b > end) return null;
        const left = s.values[if (truth) first.a else first.b];
        const right = if (unary) p.constant(V.zero) orelse return null else s.values[first.c];
        if (left == invalid or right == invalid) return null;
        const predicate = p.add(.{ .op = if (unary) .not else first.op, .left = left, .right = right }) orelse return null;
        const fall_first = (branch.op == .if_false) != (first.op == .not);
        if (!truth) {
            if (s.roles[first.a] == .local) return null;
            s.roles[first.a] = .temp;
            s.values[first.a] = invalid;
        }
        // Scratch values released by the test must not become inputs to
        // a select when a branch reuses the same registers for another path.
        // In particular, a stale object cannot be treated as a numeric arm.
        if (branch.d != 0 and branch.e <= code.regs) {
            for (branch.e..code.regs) |r| {
                if (s.roles[r] == .temp) s.values[r] = invalid;
            }
        }
        const last = code.insts[branch.b - 1];
        // Skip an arm which always exits the loop. If the predicate later
        // selects that arm, publish the last completed iteration and run
        // this iteration again at its ordinary bytecode header. The final
        // plan validation excludes all memory writes and observable calls.
        if (depth == 0 and !unary and p.exit_test == invalid and
            (last.op == .ret or last.op == .throw or (last.op == .jump and last.a > end)))
        {
            p.exit_test = predicate;
            p.exit_on_true = fall_first;
            return branch.b;
        }
        const has_else = last.op == .jump;
        const after = if (has_else) last.a else branch.b;
        if (after < branch.b or after > end) return null;
        // Introduce common live-ins before the split, including values that
        // only one arm needs to read or overwrite.
        for (code.insts[branch_pc + 1 .. after]) |item| switch (item.op) {
            .read_local => _ = p.local(s, code, item.b) orelse return null,
            .write_local => _ = p.local(s, code, item.a) orelse return null,
            else => {},
        };
        var fall = s.*;
        var taken = s.*;
        if (!p.arm(code, &fall, branch_pc + 1, branch.b - @as(Index, @intFromBool(has_else)), depth + 1) or
            !p.arm(code, &taken, branch.b, after, depth + 1)) return null;
        for (0..code.regs) |r| {
            const a = fall.values[r];
            const b = taken.values[r];
            if (fall.roles[r] == .temp or taken.roles[r] == .temp) s.roles[r] = .temp;
            if (a == b or a == invalid or b == invalid) {
                s.values[r] = if (a == b) a else invalid;
                if (s.roles[r] == .local and s.values[r] == invalid) return null;
                continue;
            }
            const id = p.add(.{ .op = .if_true, .left = if (fall_first) a else b, .right = if (fall_first) b else a, .reg = predicate }) orelse return null;
            p.nodes[left].last = id;
            p.nodes[right].last = id;
            s.values[r] = id;
        }
        return after;
    }
    fn arm(p: *Plan, code: *const bc.Code, s: *State, start: Index, end: Index, depth: u8) bool {
        var i = start;
        while (i < end) {
            const ins = code.insts[i];
            const id = switch (ins.op) {
                .read_local => p.local(s, code, ins.b) orelse return false,
                .read_up, .read_global => p.binding(code, i) orelse return false,
                .write_local => {
                    if (s.values[ins.b] == invalid or (s.roles[ins.a] != .local and s.roles[ins.a] != .block)) return false;
                    s.values[ins.a] = s.values[ins.b];
                    i += 1;
                    continue;
                },
                .constant => blk: {
                    const v = code.constants[ins.b];
                    if (v.isString()) break :blk p.add(.{ .op = .to_key, .value = v, .reg = ins.b }) orelse return false;
                    break :blk p.constant(v) orelse return false;
                },
                .index_key => s.values[ins.b],
                .get => blk: {
                    const base = s.values[ins.b];
                    const key = s.values[ins.c];
                    if (base == invalid or p.nodes[base].op != .get or key == invalid) return false;
                    if (p.nodes[key].op == .to_key) break :blk p.fieldAccess(ins, s) orelse return false;
                    break :blk p.arrayAccess(ins, s) orelse return false;
                },
                .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne, .not, .if_true, .if_false => {
                    i = p.conditional(code, s, i, end, depth) orelse return false;
                    continue;
                },
                .move, .pos, .neg, .to_numeric, .inc, .dec, .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .bnot, .shl, .shr, .ushr => p.expression(ins, s) orelse return false,
                else => return false,
            };
            if (!s.define(ins.a, id)) return false;
            i += 1;
        }
        return true;
    }
    /// Internal math calls preserve loop inputs even after their final use
    /// in this iteration, plus temporaries still needed in this iteration.
    pub fn liveAcross(p: *const Plan, pc: usize) u16 {
        var mask: u16 = 0;
        for (p.nodes[0..p.len], 0..) |node, i| {
            // The return value replaces its destination. A straight-line
            // call may have assigned it a now-dead constant's register.
            if (node.slot == p.nodes[pc].slot) continue;
            if (node.slot != invalid and (node.pinned() or (i < pc and node.last > pc))) mask |= @as(u16, 1) << @as(u4, @intCast(node.slot));
        }
        return mask;
    }
    /// Exact unsigned remainder can use the proven induction register.
    pub fn divisor(p: *const Plan, i: usize) ?u32 {
        const node = p.nodes[i];
        if (!p.counter_mod or node.op != .mod or node.left != p.nodes[p.comparison].left) return null;
        const rhs = p.nodes[node.right];
        if (rhs.op != .constant) return null;
        const d = @abs(rhs.value.asNum());
        if (!(d >= 1 and d <= 4294967295 and d == @trunc(d))) return null;
        return @intFromFloat(d);
    }
    /// A running sum depends on the previous iteration's result. Removing
    /// a unit multiplier from this chain can shorten every iteration.
    pub fn runningSum(p: *const Plan, id: Id) bool {
        var n = p.nodes[id];
        if (n.op != .add and n.op != .sub) return false;
        while (n.op == .add or n.op == .sub) n = p.nodes[n.left];
        return n.op == .read_local and n.next != invalid;
    }

    pub fn counter(p: *const Plan) bool {
        return p.countdown != bc.none or p.counter_mod or (p.num_regions != 0 and p.comparison != invalid);
    }

    /// Treat the hidden next/done pair as a counted loop over a guarded
    /// array values iterator. The done register is dead on entry to next,
    /// so it can hold the cursor until we transfer back to normal bytecode.
    fn iteratorHead(p: *Plan, code: *const bc.Code, s: *State) bool {
        const step = code.insts[p.head];
        // A for-in iterator yields names. Its array-values guard cannot pass,
        // so leave these loops available to the inline planner.
        if (p.head != 0) {
            const open = code.insts[p.head - 1];
            if (open.op == .iterator and open.c == 1 and open.a == step.b) return false;
        }
        if (step.d != 0 or step.c < 3 or step.c >= max_regs or p.head + 2 >= p.tail) return false;
        const branch = code.insts[p.head + 1];
        if (branch.op != .if_true or branch.a != step.c or branch.b <= p.tail) return false;
        p.iterator_index = @intCast(step.c);
        p.iterator_exit = branch.b;
        p.length = p.add(.{ .op = .index_key, .reg = step.b }) orelse return false;
        const index = p.add(.{ .op = .read_local, .reg = step.c }) orelse return false;
        p.comparison = p.add(.{ .op = .lt, .left = index, .right = p.length }) orelse return false;
        p.regions[0] = .{ .reg = step.b, .index = index, .kind = step.indexed, .write = false };
        p.num_regions = 1;
        p.accesses = 1;
        const value = p.add(.{ .op = .get, .reg = 0, .left = index, .right = index }) orelse return false;
        const one = p.constant(V.int(1)) orelse return false;
        const next = p.add(.{ .op = .add, .left = index, .right = one }) orelse return false;
        s.roles[step.b] = .temp;
        return s.define(step.a, value) and s.define(step.c, next);
    }

    // Numeric iteration has already proved the current value is defined
    // when the body consumes the element. Only take the fall-through arm,
    // and recheck the global binding at entry. A hole, getter or non-number
    // must resume before the comparison, with the iterator in sync.
    fn definedIterator(p: *Plan, code: *const bc.Code, s: *State, pc: Index) bool {
        if (p.iterator_index == 0 or pc + 2 >= p.tail or p.defined_value != invalid) return false;
        const ins = code.insts[pc];
        if (ins.op != .read_global or !std.mem.eql(u8, code.keys[ins.b], "undefined")) return false;
        const compare = code.insts[pc + 1];
        const branch = code.insts[pc + 2];
        if (branch.a != compare.a or branch.b <= pc + 2 or branch.b > p.tail) return false;
        switch (compare.op) {
            .ne, .strict_ne => if (branch.op != .if_false) return false,
            .eq, .strict_eq => if (branch.op != .if_true) return false,
            else => return false,
        }
        if (compare.c != ins.a or compare.b == ins.a or s.roles[ins.a] == .local or s.roles[compare.a] == .local) return false;
        const input = s.values[compare.b];
        if (input == invalid or p.nodes[input].op != .get or p.nodes[input].reg != 0 or p.nodes[input].member != null) return false;
        p.defined_value = input;
        for ([_]Index{ ins.a, compare.a }) |reg| {
            s.values[reg] = invalid;
            s.roles[reg] = .temp;
        }
        if (branch.d != 0 and branch.e <= code.regs) for (branch.e..code.regs) |r| {
            if (s.roles[r] == .temp) s.values[r] = invalid;
        };
        return true;
    }

    // A post-test loop ending in a prefix decrement has no comparison at
    // the header. For a positive integral trip count, model it as i < n.
    // The two temporaries assigned by the decrement are dead on entry to
    // the body. The real remaining count still participates in the SSA
    // graph so every partial exit publishes exactly the decrements done.
    fn countdownHead(p: *Plan, code: *const bc.Code) bool {
        if (p.tail - p.head < 5) return false;
        const end = code.insts[p.tail - 5 .. p.tail];
        if (end[0].op != .read_local or end[1].op != .to_numeric or end[2].op != .dec or
            end[3].op != .write_local or end[4].op != .if_false) return false;
        const cursor = end[0].a;
        const bound = end[2].a;
        const count = end[0].b;
        if (cursor == bound or count == cursor or count == bound or
            end[1].a != cursor or end[1].b != cursor or end[2].b != cursor or
            end[3].a != count or end[3].b != bound or end[4].a != bound or
            end[4].b != p.tail + 1 or end[4].c != 1) return false;
        if (count < 3 or code.isBoxed(count)) return false;
        // There must be exactly one decrement of this local per iteration.
        for (code.insts[p.head .. p.tail - 5]) |ins| if (ins.a == count) return false;
        const index = p.add(.{ .op = .read_local, .reg = cursor }) orelse unreachable;
        const limit = p.add(.{ .op = .read_local, .reg = bound }) orelse unreachable;
        p.comparison = p.add(.{ .op = .lt, .left = index, .right = limit }) orelse unreachable;
        p.countdown = count;
        return true;
    }

    pub fn analyze(code: *const bc.Code, tail: Index) ?Plan {
        const head = code.insts[tail].a;
        if (code.regs > max_regs or head >= tail or tail - head > 224 or tail + 1 >= code.insts.len) return null;
        var p = Plan{ .head = head, .tail = tail };
        var arguments: Index = bc.none;
        var s = State{};
        {
            var i = head;
            if (code.insts[head].op == .next) {
                if (!p.iteratorHead(code, &s)) return null;
                i += 2;
            }
            const last = if (p.comparison == invalid and p.countdownHead(code)) tail - 1 else tail;
            while (i < last) : (i += 1) {
                const ins = code.insts[i];
                // The compiler leaves these placeholders at the removed
                // local loads and index conversions for argument_get.
                if (ins.op == .move and ins.a == 0 and ins.b == 0) continue;
                if (p.comparison != invalid) switch (ins.op) {
                    .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne, .not, .if_true, .if_false => {
                        const end = p.conditional(code, &s, i, last, 0) orelse return null;
                        i = end - 1;
                        continue;
                    },
                    else => {},
                };
                const id: Id = switch (ins.op) {
                    .read_global, .read_up, .read_local => blk: {
                        if (p.definedIterator(code, &s, i)) {
                            i += 2;
                            continue;
                        }
                        if (p.mathMethod(code, i, &s)) {
                            i += 2;
                            continue;
                        }
                        if (p.callee(code, @intCast(i))) {
                            if (s.roles[ins.a] == .local) return null;
                            s.roles[ins.a] = .temp;
                            s.values[ins.a] = invalid;
                            continue;
                        }
                        if (ins.op != .read_local) break :blk p.binding(code, i) orelse return null;
                        break :blk p.local(&s, code, ins.b) orelse return null;
                    },
                    .object => {
                        if (p.push_site != i + 1 or ins.c == 0 or ins.c > @import("shapes.zig").inline_count) return null;
                        const call = code.insts[i + 1];
                        if (p.sink == .set or ins.a != call.d + @as(u32, @intFromBool(p.sink == .map))) return null;
                        if (!p.pushValues(&s, call, ins.b, ins.c, true)) return null;
                        p.pushed_literal = ins.d;
                        i += 1;
                        continue;
                    },
                    .call => blk: {
                        if (p.push_site == i) {
                            if (!p.pushValues(&s, ins, ins.d + @as(u32, @intFromBool(p.sink == .map)), 1, false)) return null;
                            continue;
                        }
                        for (p.calls[0..p.num_calls]) |c| {
                            if (c.site == i) {
                                if (p.comparison == invalid) p.condition_calls += 1;
                                if (c.math) |op| break :blk p.intrinsic(op, ins, &s) orelse return null;
                                if (code.insts[c.load].op == .get) {
                                    break :blk p.arrayAccess(.{ .op = .get, .b = ins.c, .c = ins.d, .d = bc.none, .indexed = c.method }, &s) orelse return null;
                                }
                                break :blk p.expand(ins, &s, null) orelse return null;
                            }
                        }
                        return null;
                    },
                    .index_key => s.values[ins.b],
                    .argument_get => blk: {
                        if (ins.e != 0) {
                            if (!ins.argumentsLength(code)) return null;
                            arguments = ins.b;
                            const base = p.local(&s, code, arguments) orelse return null;
                            if (p.nodes[base].op != .read_local or p.nodes[base].reg != arguments) return null;
                            break :blk p.regionLength(base) orelse return null;
                        }
                        if (arguments != ins.b) return null;
                        break :blk p.arrayAccess(.{ .op = .get, .b = ins.b, .c = ins.c, .d = bc.none }, &s) orelse return null;
                    },
                    .get => blk: {
                        const key = s.values[ins.c];
                        if (key != invalid and p.nodes[key].op == .to_key) {
                            if (p.comparison == invalid and std.mem.eql(u8, p.nodes[key].value.bytes(), "length")) {
                                if (ins.d != bc.none) return null;
                                break :blk p.regionLength(s.values[ins.b]) orelse return null;
                            }
                            if (p.indexedMethod(code, i, &s) or p.pushMethod(code, i, &s)) {
                                if (s.roles[ins.a] == .local) return null;
                                s.roles[ins.a] = .temp;
                                s.values[ins.a] = invalid;
                                continue;
                            }
                            break :blk p.fieldAccess(ins, &s) orelse return null;
                        }
                        break :blk p.arrayAccess(ins, &s) orelse return null;
                    },
                    .set => {
                        const key = s.values[ins.b];
                        if (key != invalid and p.nodes[key].op == .to_key) {
                            _ = p.fieldAccess(ins, &s) orelse return null;
                        } else _ = p.arrayAccess(ins, &s) orelse return null;
                        continue;
                    },
                    // Lexical variables created inside the loop have no
                    // live-in value and need no spill at the loop exit.
                    // Never substitute an uninitialized or captured binding.
                    .declare_local => {
                        if (p.comparison == invalid or ins.a < 3 or code.isBoxed(ins.a) or s.roles[ins.a] == .local) return null;
                        s.roles[ins.a] = .block;
                        s.values[ins.a] = invalid;
                        continue;
                    },
                    .init_local => {
                        if (s.roles[ins.a] != .block or s.values[ins.a] != invalid or s.values[ins.b] == invalid) return null;
                        s.values[ins.a] = s.values[ins.b];
                        continue;
                    },
                    .write_local => {
                        if (p.comparison == invalid or s.values[ins.b] == invalid) return null;
                        _ = p.local(&s, code, ins.a) orelse return null;
                        s.values[ins.a] = s.values[ins.b];
                        continue;
                    },
                    .clone_local => {
                        if (code.isBoxed(ins.a)) return null;
                        continue;
                    },
                    .bigint => {
                        p.bigint_only = true;
                        if (!s.define(ins.a, p.add(.{ .op = .bigint, .reg = ins.b }) orelse return null)) return null;
                        continue;
                    },
                    .constant => blk: {
                        const v = code.constants[ins.b];
                        if (v.isString()) break :blk p.add(.{ .op = .to_key, .value = v, .reg = ins.b }) orelse return null;
                        break :blk p.constant(v) orelse return null;
                    },
                    .move, .pos, .neg, .to_numeric, .inc, .dec, .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .bnot, .shl, .shr, .ushr => p.expression(ins, &s) orelse return null,
                    .lt, .le, .gt, .ge => {
                        if (p.comparison != invalid or s.values[ins.b] == invalid or s.values[ins.c] == invalid) return null;
                        const branch = code.insts[i + 1];
                        if (branch.op != .if_false or branch.a != ins.a or branch.b != tail + 1) return null;
                        if (s.roles[ins.a] == .local) return null;
                        i += 1;
                        p.comparison = p.add(.{ .op = ins.op, .left = s.values[ins.b], .right = s.values[ins.c] }) orelse return null;
                        s.roles[ins.a] = .temp;
                        s.values[ins.a] = invalid;
                        continue;
                    },
                    else => return null,
                };
                if (!s.define(ins.a, id)) return null;
            }
        }
        if (p.comparison == invalid) return null;
        if (p.countdown != bc.none) {
            const test_node = p.nodes[p.comparison];
            const index = p.nodes[test_node.left].reg;
            const bound = p.nodes[test_node.right].reg;
            if (s.roles[index] != .temp or s.roles[bound] != .temp or s.roles[p.countdown] != .local) return null;
            const remaining = s.values[p.countdown];
            if (remaining == invalid or remaining != s.values[bound]) return null;
            const step = p.nodes[remaining];
            if (step.op != .sub or !step.increment or step.left != s.values[index] or
                p.nodes[step.left].op != .read_local or p.nodes[step.left].reg != p.countdown) return null;
            if (p.bigint_only or p.exit_test != invalid or p.push_site != bc.none) return null;
            const one = p.constant(V.int(1)) orelse return null;
            s.values[index] = p.add(.{ .op = .add, .left = test_node.left, .right = one }) orelse return null;
            s.values[bound] = test_node.right;
        }
        for (p.nodes[0..p.len], 0..) |*node, i| {
            if (node.op == .read_local and s.values[node.reg] != i) {
                node.next = s.values[node.reg];
                p.nodes[node.next].last = p.len;
            }
        }
        p.pruneMerges();
        if (!p.finishFields(&s)) return null;
        const counted = p.validateRegions(&s);
        p.counted = counted;
        if ((p.countdown != bc.none or p.num_regions != 0 or p.length != invalid) and !counted) return null;
        if (counted) {
            if (!p.planOutput(code)) return null;
            p.counter_mod = true;
            for (0..p.len) |i| {
                if (p.divisor(i) != null) break;
            } else p.counter_mod = false;
        }
        if (p.defined_value != invalid) {
            const value = p.nodes[p.defined_value];
            if (!counted or p.num_regions != 1 or p.has_members or p.output != null or p.bigint_only or
                p.regions[0].flags.iterator_index == 0 or value.last == 0 or value.projected or value.op != .get or p.num_calls != 0) return null;
            p.regions[0].flags.check_undefined = true;
        }
        if (arguments != bc.none) {
            // Only arguments[i] with i < arguments.length. No callbacks,
            // object writes or indirect indices can expose the slice.
            if (!counted or p.num_regions != 1 or p.output != null or p.num_calls != 0 or
                p.num_fields != 0 or p.has_members or p.iterator_index != 0 or p.bigint_only) return null;
            const r = &p.regions[0];
            if (r.reg != arguments or r.kind != .dense or r.write or r.dynamic or !r.flags.bound or
                r.flags.counter != 0 or r.flags.shift != .none or r.flags.offset != 0 or r.flags.output != 0) return null;
            r.arguments = true;
        }
        if (p.exit_test != invalid) {
            if (!counted or p.num_regions == 0 or p.num_calls != 0 or p.num_fields != 0 or p.has_members or
                p.iterator_index != 0 or p.output != null or p.bigint_only) return null;
            for (p.regions[0..p.num_regions]) |region| if (region.write) return null;
        }
        p.profileReads();
        if (!p.allocate() and !@import("jit_spill.zig").allocate(&p)) return null;
        p.deferCounters();
        return p;
    }

    // The numeric loop has one machine counter. A second unit-stride
    // index need not travel around the backedge when all its uses are
    // addresses already expressed through that counter. This includes
    // accesses from expanded JavaScript helpers.
    fn deferCounters(p: *Plan) void {
        if (!p.counted or p.spilled or p.output != null or p.exit_test != invalid or p.countdown != bc.none or p.counter_mod) return;
        if (p.has_members) {
            // For object projections, the integer cursor also names the
            // next element on a layout miss. Rebuild the frame index from
            // it once, before resuming the iterator or the bytecode.
            for (p.regions[0..p.num_regions]) |r| if (r.dynamic or r.kind != .dense or r.output != 0) return;
            for (p.nodes[0..p.len]) |n| if (n.op == .if_true or (n.projected and n.op != .get)) return;
            const cursor = p.nodes[p.comparison].left;
            if (!p.addressOnly(cursor)) return;
            p.deferred_indices.set(p.nodes[cursor].slot);
            p.nodes[p.nodes[cursor].next].projected = true;
            return;
        }
        if (p.num_regions < 2 or p.iterator_index != 0) return;
        for (p.regions[0..p.num_regions]) |r| if (r.dynamic or r.kind != .dense or r.output != 0) return;
        for (p.nodes[0..p.len]) |n| if (n.op == .if_true or n.projected) return;
        const first = p.nodes[p.comparison].left;
        if (!p.addressOnly(first)) return;
        for (p.nodes[0..p.len], 0..) |n, i| {
            if (n.op != .read_local or i == first or !p.addressOnly(@intCast(i))) continue;
            // The rebasing guard must have checked this exact start.
            // Both starts and the trip count fit unsigned 32-bit words.
            // Even their sum is exactly representable in binary64.
            for (p.regions[0..p.num_regions]) |r| {
                if (r.flags.counter != 0 and r.flags.shift == .none and r.flags.secondary == n.reg) {
                    p.deferred_indices.set(n.slot);
                    break;
                }
            }
        }
        if (p.deferred_indices.count() == 0) return;
        p.deferred_indices.set(p.nodes[first].slot);
        for (p.nodes[0..p.len]) |n| if (n.op == .read_local and p.deferred_indices.isSet(n.slot)) {
            p.nodes[n.next].projected = true;
        };
    }

    fn addressOnly(p: *const Plan, id: Id) bool {
        if (!p.unitStride(id)) return false;
        const step = p.nodes[id].next;
        for (p.nodes[0..p.len], 0..) |user, i| {
            if (i == id or i == step or i == p.comparison) continue;
            // Other loop-carried values can observe either version.
            if (user.next == id or user.next == step or user.member_next == id or user.member_next == step) return false;
            // A static load uses only its region. The right operand
            // of a store is still an observable JavaScript value.
            if (user.op == .get) continue;
            if (user.op != .set and (user.left == id or user.left == step)) return false;
            if (user.right == id or user.right == step) return false;
        }
        return true;
    }

    /// A changed representation can introduce a hole check. Only
    /// specialize reads if all such checks precede the first visible
    /// store, so a failed guard cannot replay a mutation.
    fn profileReads(p: *Plan) void {
        for (p.regions[0..p.num_regions], 0..) |*r, slot| {
            if (!r.kind.isCharacter()) continue;
            r.flags.profile_slot = @intCast(slot);
            r.kinds = bc.Indexed.ascii.mask() | bc.Indexed.uint32.mask();
        }
        if (p.has_members or p.iterator_index != 0) return;
        for (p.regions[0..p.num_regions], 0..) |*r, slot| {
            const feedback = r.feedback orelse continue;
            if (r.write or r.output != 0 or r.precheck != .none or r.kind.isCharacter() or r.kind == .map_value) continue;
            var store = false;
            for (p.nodes[0..p.len]) |node| {
                if (node.op == .set) store = true;
                if (node.op == .get and node.reg == slot and (node.projected or node.member != null or store)) break;
            } else {
                r.flags.profile_slot = @intCast(slot);
                r.kinds = feedback.element_kinds | r.kind.mask();
            }
        }
    }

    /// Keep invariants and loop inputs live. Assign the remaining registers
    /// by last use, allowing a dying left operand to become the result.
    /// Update all loop-carried inputs in parallel, including permutations.
    pub fn carry(p: *const Plan, backend: anytype) !void {
        const empty = 255;
        var src: [max_slots]u8 = @splat(empty);
        for (p.nodes[0..p.len]) |n| {
            if (n.next != empty and n.slot != empty and !p.deferred_indices.isSet(n.slot)) src[n.slot] = p.nodes[n.next].slot;
        }
        while (true) {
            var cycle: ?u8 = null;
            for (&src, 0..) |from, i| {
                if (from == empty) continue;
                const dst: u8 = @intCast(i);
                if (std.mem.findScalar(u8, &src, dst) != null) {
                    cycle = dst;
                    continue;
                }
                try backend.moveFloat(dst, from);
                src[i] = empty;
                break;
            } else {
                const save = cycle orelse break;
                try backend.moveFloat(15, save);
                for (&src) |*v| if (v.* == save) {
                    v.* = 15;
                };
            }
        }
    }

    pub fn allocate(p: *Plan) bool {
        return p.assign(false);
    }

    fn assign(p: *Plan, recycle_constants: bool) bool {
        var available: [max_slots]Id = @splat(0);
        for (p.nodes[0..p.len]) |*node| {
            if (node.pinned()) {
                const slot = std.mem.findScalar(Id, &available, 0) orelse return false;
                node.slot = @intCast(slot);
                // Every input is loaded before the first calculation.
                // Loop constants survive every trip. In a constructor a
                // constant can be reused one instruction after its last
                // read. Output fields stay live through the final store.
                available[slot] = if (recycle_constants and node.op == .constant and node.last != 0) node.last + 1 else invalid;
            }
        }
        for (p.nodes[0..p.len], 0..) |*node, i| {
            if (node.left == invalid or i == p.comparison or node.last == 0) continue;
            const lhs = p.nodes[node.left].slot;
            if (available[lhs] == i) {
                node.slot = lhs;
            } else {
                for (&available, 0..) |end, j| {
                    if (end <= i and j != p.nodes[node.right].slot) {
                        node.slot = @intCast(j);
                        break;
                    }
                } else return false;
            }
            available[node.slot] = node.last;
        }
        return true;
    }
};

test "only optimize loops whose inputs cannot be changed by a call or closure" {
    var program = [_]bc.Inst{
        .{ .op = .read_local, .a = 5, .b = 3 },  .{ .op = .read_local, .a = 6, .b = 4 },
        .{ .op = .lt, .a = 5, .b = 5, .c = 6 },  .{ .op = .if_false, .a = 5, .b = 8 },
        .{ .op = .read_local, .a = 5, .b = 3 },  .{ .op = .inc, .a = 5, .b = 5 },
        .{ .op = .write_local, .a = 3, .b = 5 }, .{ .op = .loop, .a = 0 },
        .{ .op = .ret, .a = 3 },
    };
    var code = bc.Code{ .name = "test", .regs = 7, .insts = &program };
    try std.testing.expect(Plan.analyze(&code, 7) != null);
    program[5].op = .call;
    try std.testing.expect(Plan.analyze(&code, 7) == null);
    program[5].op = .inc;
    code.boxed = &.{ false, false, false, true };
    try std.testing.expect(Plan.analyze(&code, 7) == null);
}

test "counted loops defer only parallel indices proved by region entry" {
    // A loop equivalent to a[j] = a[j+1] + b[i], i++, j++.
    var p = Plan{ .counted = true, .comparison = 4, .num_regions = 3, .len = 11 };
    @memcpy(p.nodes[0..11], &[_]Node{
        .{ .op = .read_local, .reg = 3, .slot = 0, .next = 9 },
        .{ .op = .read_local, .reg = 4, .slot = 1, .next = 5 },
        .{ .op = .constant, .value = V.int(1), .slot = 2 },
        .{ .op = .read_local, .reg = 5, .slot = 3 },
        .{ .op = .lt, .left = 0, .right = 3 },
        .{ .op = .add, .left = 1, .right = 2 },
        .{ .op = .get, .reg = 0, .left = 5, .right = 5, .last = 8 },
        .{ .op = .get, .reg = 1, .left = 0, .right = 0, .last = 8 },
        .{ .op = .add, .left = 6, .right = 7 },
        .{ .op = .add, .left = 0, .right = 2 },
        .{ .op = .set, .reg = 2, .left = 1, .right = 8 },
    });
    p.regions[0] = .{ .reg = 6, .index = 5, .kind = .dense, .write = false };
    p.regions[1] = .{ .reg = 7, .index = 0, .kind = .dense, .write = false };
    p.regions[2] = .{ .reg = 6, .index = 1, .kind = .dense, .write = true };
    for (p.regions[0..3]) |*r| try std.testing.expect(p.prepareRegion(r, 0));
    try std.testing.expectEqual(@as(?Index, 2), p.coveredWrite());
    p.regions[0].flags.offset = 2;
    try std.testing.expect(p.coveredWrite() == null);
    p.regions[0].flags.offset = 1;
    p.regions[0].reg = 7;
    try std.testing.expect(p.coveredWrite() == null);
    p.regions[0].reg = 6;

    // A stored index or a use by another loop-carried value is live.
    p.nodes[10].right = 5;
    p.deferCounters();
    try std.testing.expectEqual(0, p.deferred_indices.count());
    p.nodes[10].right = 8;
    p.nodes[3].next = 1;
    try std.testing.expect(!p.addressOnly(1));
    p.nodes[3].next = invalid;
    p.deferCounters();
    try std.testing.expectEqual(2, p.deferred_indices.count());
    try std.testing.expect(p.nodes[5].projected and p.nodes[9].projected);
}
