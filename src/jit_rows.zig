//! Group independent parts of adjacent iterations of a rectangular loop.
//! Accept dense numeric arrays and fixed Float64Array views. The guards prove
//! every read and write before any changes to the frame or arrays.
const std = @import("std");
const bc = @import("bytecode.zig");
const V = bc.Value;
const Index = bc.Index;
const rt = @import("vm.zig");
const loop = @import("jit_loop.zig");
const Object = @import("heap.zig").Object;
const invalid = 255;
const max_regs = 64;
const max_vars = 8;
const max_terms = 12;
pub const max_arrays = 6;
const max_ops = 10;
const limit = std.math.maxInt(i31);
const max_cells = 1 << 20;
const lanes = 4;
const stagger = 2;
const delta = stagger * (lanes - 1);
// The loop headers, row initialization and numeric body must agree on
// which bindings can change. Never retain a pointer into the frame or a
// captured heap value in generated code.
const Input = union(enum) {
    constant: V,
    local: Index,
    capture: Index,

    fn from(code: *const bc.Code, ins: bc.Inst) ?Input {
        return switch (ins.op) {
            .constant => if (code.constants[ins.b].isNumber()) .{ .constant = code.constants[ins.b] } else null,
            .read_local => if (ins.b >= max_regs or code.isBoxed(ins.b)) null else .{ .local = ins.b },
            .read_up => .{ .capture = ins.b },
            else => null,
        };
    }
    fn decode(code: *const bc.Code, reg: Index) ?Input {
        if (reg & loop.binding_flag == 0) {
            if (reg >= max_regs or code.isBoxed(reg)) return null;
            return .{ .local = reg };
        }
        return from(code, code.insts[reg & ~loop.binding_flag]);
    }
    fn read(input: Input, f: *const rt.Frame) V {
        return switch (input) {
            .constant => |v| v,
            .local => |r| f.registers[r],
            .capture => |i| f.captures[i].ptr(@import("value.zig").Cell).value,
        };
    }
    fn number(input: Input, f: *const rt.Frame) ?f64 {
        const v = input.read(f);
        return if (v.isNumber()) v.asNum() else null;
    }
    fn integer(input: Input, f: *const rt.Frame) ?i64 {
        const n = input.number(f) orelse return null;
        return if (@abs(n) <= limit and n == @trunc(n)) @intFromFloat(n) else null;
    }
    const Data = struct { values: []V, view: bool = false };
    fn data(input: Input, f: *const rt.Frame, write: bool) ?Data {
        const v = input.read(f);
        if (!v.isObject()) return null;
        const obj = Object.from(v);
        if (obj.directKind() == .float64) {
            // Only fixed views of non-shared, non-resizable buffers
            // have a direct kind. Always check the current backing.
            const v64 = obj.data.view;
            const buf = v64.direct_buffer;
            if (buf.detached or (write and buf.immutable)) return null;
            const bytes = buf.bytes[v64.offset..][0 .. @as(usize, v64.direct_len) * 8];
            if (@intFromPtr(bytes.ptr) % @alignOf(V) != 0) return null;
            return .{ .values = @ptrCast(@alignCast(bytes)), .view = true };
        }
        if (obj.data != .array or (write and obj.array_flags.store_barrier)) return null;
        const items = obj.itemSlice();
        return .{ .values = items[0..@min(obj.indexedLength(), items.len)] };
    }
};
// A row position is (row + shift) * pitch + offset. Before the
// multiplication, constant additions change shift instead of offset.
const Position = struct {
    pitch: ?Input = null,
    shift: i32 = 0,
    offset: i32 = 0,

    fn sameBase(a: Position, b: Position) bool {
        if (a.pitch == null or b.pitch == null) return a.pitch == null and b.pitch == null;
        return a.shift == b.shift and std.meta.eql(a.pitch.?, b.pitch.?);
    }
    fn advance(pos: Position, v: i64) ?Position {
        if (@abs(v) > limit) return null;
        var next = pos;
        const field = if (pos.pitch == null) &next.shift else &next.offset;
        const value = @as(i64, field.*) + v;
        if (@abs(value) > limit) return null;
        field.* = @intCast(value);
        return next;
    }
    fn stride(pos: Position, f: *const rt.Frame) ?i64 {
        return if (pos.pitch) |s| s.integer(f) else 1;
    }
    fn first(pos: Position, r: i64, pitch: i64) i64 {
        return (r + pos.shift) * pitch + pos.offset;
    }
};
const Access = struct { base: Input, start: Position, add_column: bool = false };
const Expr = union(enum) {
    source: Input,
    position: Position,
    access: Access,

    fn offset(x: Expr) ?i64 {
        if (x != .source or x.source != .constant or !x.source.constant.isNumber()) return null;
        const n = x.source.constant.asNum();
        return if (@abs(n) <= limit and @trunc(n) == n) @intFromFloat(n) else null;
    }
};
const Cursor = struct {
    name: Index,
    bound: Input,
    inclusive: bool,
    fn analyze(code: *const bc.Code, start: Index, exit: Index) ?Cursor {
        if (start + 4 >= exit) return null;
        const current, const b, const cmp, const done = code.insts[start..][0..4].*;
        if (current.op != .read_local or current.b < 3 or current.b >= max_regs or code.isBoxed(current.b)) return null;
        if (done.op != .if_false or done.b != exit or done.a != cmp.a or current.a == b.a or cmp.b != current.a or cmp.c != b.a) return null;
        if (cmp.op != .lt and cmp.op != .le) return null;
        return .{ .name = current.b, .bound = Input.from(code, b) orelse return null, .inclusive = cmp.op == .le };
    }
    fn span(c: Cursor, f: *const rt.Frame, first: i64) ?usize {
        const last = c.bound.integer(f) orelse return null;
        const n = last + @as(i64, @intFromBool(c.inclusive)) - first;
        if (first < 0 or n <= 0 or n > max_cells) return null;
        return @intCast(n);
    }
};
const Variable = struct { name: Index, expr: Expr, changed: bool = false, fresh: bool = false };
const Stage = struct {
    op: bc.Op,
    rhs: u8,
    reverse: bool = false,
};
fn flag(reg: Index) u64 {
    return @as(u64, 1) << @intCast(reg);
}

/// Match one nested counted loop with a single recurrence of the form
///     sum = output[index] = expr(sum, inputs[index], ...).
/// The regular loop planner supplies the address proofs and data flow
/// for the inner loop. Make sure each live operation is accounted for.
pub const Plan = struct {
    outer: Cursor,
    inner: Cursor,
    accumulator: Index = bc.none,
    vars: [max_vars]Variable = undefined,
    count: u8 = 0,
    arrays: [max_arrays]Access = undefined,
    regions: u8 = 0,
    params: [max_terms]Input = undefined,
    terms: u8 = 0,
    stages: [max_ops]Stage = undefined,
    steps: u8 = 0,

    fn lookup(p: *const Plan, reg: Index) ?u8 {
        for (p.vars[0..p.count], 0..) |v, i| if (v.name == reg) return @intCast(i);
        return null;
    }
    fn has(p: *const Plan, s: Input) bool {
        return s == .local and (s.local == p.outer.name or p.lookup(s.local) != null);
    }

    fn addInput(p: *Plan, s: Input) ?u8 {
        if (p.has(s) or p.terms == max_terms) return null;
        p.terms += 1;
        p.params[p.terms - 1] = s;
        return max_arrays + p.terms - 1;
    }
    fn addArray(p: *Plan, a: Access) ?u8 {
        if (p.has(a.base) or p.regions == max_arrays) return null;
        p.regions += 1;
        p.arrays[p.regions - 1] = a;
        return p.regions - 1;
    }
    // Symbolically execute the straight-line code at the start of
    // each row. Only the accumulator seed can read an array here.
    fn setup(p: *Plan, code: *const bc.Code, seq: []const bc.Inst) bool {
        var temps: [max_regs]?Expr = @splat(null);
        var inputs: u64 = 0;
        var declared: u64 = 0;
        var pending: ?Index = null;
        for (seq) |ins| {
            if (ins.a >= max_regs or ins.a < 3) return false;
            if (pending != null and ins.op != .get) return false;
            const result: Expr = switch (ins.op) {
                .declare_local => {
                    if (ins.a == p.outer.name or code.isBoxed(ins.a) or p.lookup(ins.a) != null or inputs & flag(ins.a) != 0) return false;
                    declared |= flag(ins.a);
                    continue;
                },
                .clone_local => {
                    if (code.isBoxed(ins.a) or p.lookup(ins.a) == null) return false;
                    continue;
                },
                .read_local, .read_up, .constant => blk: {
                    const s = Input.from(code, ins) orelse return false;
                    if (s == .local) {
                        if (s.local == p.outer.name) break :blk .{ .position = .{} };
                        if (p.lookup(s.local)) |i| {
                            const expr = p.vars[i].expr;
                            if (expr != .position) return false;
                            break :blk expr;
                        }
                        if (declared & flag(s.local) != 0) return false;
                        inputs |= flag(s.local);
                    }
                    break :blk .{ .source = s };
                },
                .write_local, .init_local => {
                    if (ins.b >= max_regs or code.isBoxed(ins.a) or ins.a == p.outer.name or inputs & flag(ins.a) != 0) return false;
                    const x = temps[ins.b] orelse return false;
                    temps[ins.b] = null;
                    if (p.lookup(ins.a)) |idx| {
                        if (p.vars[idx].expr != .position or x != .position) return false;
                        // A discarded multiplication might coerce a different
                        // input. Only advance a position we will still guard.
                        if (!p.vars[idx].expr.position.sameBase(x.position)) return false;
                        p.vars[idx].expr = x;
                    } else {
                        if (p.count == max_vars) return false;
                        if (declared & flag(ins.a) != 0 and ins.op != .init_local) return false;
                        p.vars[p.count] = .{ .expr = x, .name = ins.a, .fresh = ins.op == .init_local };
                        p.count += 1;
                    }
                    continue;
                },
                .to_numeric, .inc => blk: {
                    if (ins.b >= max_regs) return false;
                    const x = temps[ins.b] orelse return false;
                    temps[ins.b] = null;
                    if (x != .position) return false;
                    break :blk .{ .position = x.position.advance(@intFromBool(ins.op == .inc)) orelse return false };
                },
                .add, .sub, .mul => blk: {
                    if (ins.b >= max_regs or ins.c >= max_regs) return false;
                    const x = temps[ins.b] orelse return false;
                    const y = temps[ins.c] orelse return false;
                    temps[ins.b] = null;
                    temps[ins.c] = null;
                    const reverse = y == .position and ins.op != .sub;
                    const a = if (reverse) y else x;
                    const b = if (reverse) x else y;
                    if (a != .position or b != .source) return false;
                    if (ins.op == .mul) {
                        if (a.position.pitch != null) return false;
                        break :blk .{ .position = .{ .pitch = b.source, .shift = a.position.shift } };
                    }
                    const k = b.offset() orelse return false;
                    break :blk .{ .position = a.position.advance(if (ins.op == .sub) -k else k) orelse return false };
                },
                .index_key => blk: {
                    if (ins.b >= max_regs or ins.c >= max_regs or ins.a == ins.c) return false;
                    const x = temps[ins.b] orelse return false;
                    if (x != .position) return false;
                    temps[ins.b] = null;
                    pending = ins.c;
                    break :blk x;
                },
                .get => blk: {
                    if (ins.b != pending or ins.c >= max_regs or ins.e != 0 or ins.d != bc.none) return false;
                    const base = temps[ins.b] orelse return false;
                    const key = temps[ins.c] orelse return false;
                    if (base != .source or key != .position) return false;
                    temps[ins.b] = null;
                    temps[ins.c] = null;
                    pending = null;
                    break :blk .{ .access = .{ .base = base.source, .start = key.position } };
                },
                else => return false,
            };
            if (temps[ins.a] != null) return false;
            temps[ins.a] = result;
        }
        for (temps) |tmp| if (tmp != null) return false;
        for (p.vars[0..p.count]) |v| declared &= ~flag(v.name);
        if (declared != 0) return false;
        return !p.has(p.outer.bound) and !p.has(p.inner.bound);
    }
    fn body(p: *Plan, code: *const bc.Code, b: *const loop.Plan) bool {
        if (!b.counted or b.num_regions < 2 or b.num_regions > max_arrays or b.has_members or b.output != null or
            b.num_calls != 0 or b.exit_test != invalid or b.iterator_index != 0 or b.comparison == invalid or
            b.countdown != bc.none or b.bigint_only) return false;
        const cmp = b.nodes[b.comparison];
        if (cmp.left == invalid or cmp.right == invalid or b.nodes[cmp.left].reg != p.inner.name) return false;
        const counter = p.lookup(p.inner.name) orelse return false;
        if (p.vars[counter].expr != .source) return false;
        for (b.fields[0..b.num_fields]) |field| if (field.key != bc.none or field.write) return false;
        var covered = std.StaticBitSet(loop.max_nodes).empty;
        covered.set(b.comparison);
        covered.set(cmp.right);
        var state: u8 = invalid;
        var store: u8 = invalid;
        for (b.nodes[0..b.len], 0..) |n, i| {
            if (n.op == .set) {
                if (store != invalid) return false;
                store = @intCast(i);
                covered.set(i);
            }
            if (n.next == invalid) continue;
            if (n.op != .read_local or n.reg >= max_regs) return false;
            const idx = p.lookup(n.reg) orelse return false;
            const v = &p.vars[idx];
            if (v.changed) return false;
            v.changed = true;
            covered.set(i);
            const next = b.nodes[n.next];
            if (next.op == .add and next.left == i and next.right != invalid and b.nodes[next.right].op == .constant and
                b.nodes[next.right].value.is(V.int(1)))
            {
                if (idx != counter and v.expr != .position) return false;
                covered.set(n.next);
                covered.set(next.right);
            } else {
                if (idx == counter or state != invalid or v.expr == .position) return false;
                p.accumulator = n.reg;
                state = @intCast(i);
            }
        }
        if (state == invalid or store == invalid or !p.vars[counter].changed) return false;
        const last = b.nodes[store];
        if (last.right != b.nodes[state].next or last.right == invalid) return false;
        for (p.vars[0..p.count]) |v| if (!v.changed and v.expr != .position) return false;
        if (!p.scanArrays(code, b, &covered)) return false;
        var id = last.right;
        while (id != state) {
            if (p.steps == max_ops or covered.isSet(id)) return false;
            const n = b.nodes[id];
            if (n.left == invalid or n.right == invalid) return false;
            switch (n.op) {
                .add, .sub, .mul, .div => {},
                else => return false,
            }
            const rev = eligible(b.nodes[n.left]);
            const arg = if (rev) n.left else n.right;
            const rhs = b.nodes[arg];
            const index = switch (rhs.op) {
                .get => blk: {
                    if (rhs.reg >= b.num_regions or rhs.member != null or b.regions[rhs.reg].index != rhs.left) return false;
                    break :blk @as(u8, @intCast(rhs.reg));
                },
                .constant => p.addInput(.{ .constant = rhs.value }) orelse return false,
                .read_local => p.addInput(Input.decode(code, rhs.reg) orelse return false) orelse return false,
                .field => p.addInput(Input.decode(code, b.fields[rhs.reg].reg) orelse return false) orelse return false,
                else => return false,
            };
            p.stages[p.steps] = .{ .op = n.op, .rhs = index, .reverse = rev };
            p.steps += 1;
            covered.set(id);
            covered.set(arg);
            id = if (rev) n.right else n.left;
        }
        for (b.nodes[0..b.len], 0..) |n, i| {
            if (covered.isSet(i)) continue;
            if (n.op != .array and n.op != .constant) return false;
        }
        if (p.steps == 0 or last.reg >= p.regions) return false;
        const out: u8 = @intCast(last.reg);
        if (!b.regions[out].write or last.left != b.regions[out].index) return false;
        if (out + 1 != p.regions) return false;
        std.mem.reverse(Stage, p.stages[0..p.steps]);
        return true;
    }
    fn eligible(n: loop.Node) bool {
        return n.op == .get or n.op == .constant or n.op == .field or (n.op == .read_local and n.next == invalid);
    }
    fn scanArrays(p: *Plan, code: *const bc.Code, b: *const loop.Plan, covered: *std.StaticBitSet(loop.max_nodes)) bool {
        var used: u64 = 0;
        for (b.regions[0..b.num_regions]) |r| {
            if ((r.kind != .dense and r.kind != .float64) or r.dynamic or r.arguments or r.flags.counter != p.inner.name or (r.flags.shift != .none and r.flags.shift != .add_local)) return false;
            const idx = p.lookup(r.flags.secondary) orelse return false;
            const v = p.vars[idx];
            if (v.expr != .position) return false;
            used |= flag(v.name);
            if ((r.flags.shift == .none) != v.changed) return false;
            // prepareRegion already proved this address is a unit counter
            // plus a fixed displacement and, optionally, an invariant base.
            var at = r.index;
            while (b.nodes[at].op == .add or b.nodes[at].op == .sub) {
                const n = b.nodes[at];
                covered.set(at);
                const swap = n.op == .add and (b.nodes[n.left].op == .constant or n.right == b.nodes[b.comparison].left);
                const extra = if (swap) n.left else n.right;
                covered.set(extra);
                at = if (swap) n.right else n.left;
            }
            const start = v.expr.position.advance(r.flags.offset) orelse return false;
            _ = p.addArray(.{ .base = Input.decode(code, r.reg) orelse return false, .start = start, .add_column = r.flags.shift == .add_local }) orelse return false;
        }
        // A successful bounds check also proves the integer position
        // and each intermediate product are exact in binary64.
        for (p.vars[0..p.count]) |v| {
            if (v.expr == .position and used & flag(v.name) == 0) return false;
        }
        return true;
    }
    pub fn analyze(code: *const bc.Code, head: Index, tail: Index) ?Plan {
        if (code.regs > max_regs or tail <= head or tail - head <= 14 or tail - head > 224) return null;
        var back = tail - 5;
        if (code.insts[back].op == .clone_local and !code.isBoxed(code.insts[back].a)) back -= 1;
        if (code.insts[back].op != .loop) return null;
        const start = code.insts[back].a;
        if (start <= head + 4 or start + 4 >= back) return null;
        const outer = Cursor.analyze(code, head, tail + 1) orelse return null;
        const inner = Cursor.analyze(code, start, back + 1) orelse return null;
        const get, const convert, const inc, const put = code.insts[tail - 4 ..][0..4].*;
        if (back != tail - 5 and code.insts[back + 1].a != outer.name) return null;
        if (get.op != .read_local or get.b != outer.name or convert.op != .to_numeric or convert.b != get.a or
            inc.op != .inc or inc.b != convert.a or put.op != .write_local or put.a != outer.name or put.b != inc.a) return null;
        var p = Plan{ .outer = outer, .inner = inner };
        if (!p.setup(code, code.insts[head + 4 .. start])) return null;
        // The scalar planner supports more operations than we can
        // reorder. In particular, do not discard observable writes or
        // allow a call, even when its return value has been folded.
        var wrote = false;
        for (code.insts[start + 4 .. back]) |ins| {
            switch (ins.op) {
                .read_local, .read_up, .constant, .clone_local, .move, .to_numeric, .inc, .add, .sub, .mul, .div, .index_key => {},
                .write_local => if (p.lookup(ins.a) == null) return null,
                .get => if (wrote or ins.d != bc.none or ins.e != 0) return null,
                .set => {
                    if (wrote or ins.d != bc.none or ins.e != 0) return null;
                    wrote = true;
                },
                else => return null,
            }
        }
        if (!wrote) return null;
        const body_plan = loop.Plan.analyze(code, back) orelse return null;
        if (!p.body(code, &body_plan)) return null;
        return p;
    }
};

pub const State = extern struct {
    ptrs: [max_arrays][*]V,
    factors: [max_terms]f64,
    sums: [lanes]f64,
    stride: usize,
    width: usize,
};
const Entry = *const fn (*State) callconv(.c) void;
const Preview = struct {
    values: []V,
    view: bool = false,
    start: usize,
    end: usize,
    fn source(s: Preview) [*]V {
        return s.values.ptr + s.start;
    }
    // For a gap of d rows the earlier lane has already written
    // d * stagger more columns. The same constraint protects reads
    // from a future row against premature writes. Equal-time operations
    // execute in ascending lane order. Rows in different groups are
    // always evaluated in source order.
    fn ordered(src: Preview, out: Preview, pitch: usize, width: usize) bool {
        const a = @intFromPtr(src.source());
        const b = @intFromPtr(out.source());
        const delta_cells = (@max(a, b) - @min(a, b)) / @sizeOf(V);
        for (1..lanes) |d| {
            const gap = d * pitch;
            if (delta_cells >= gap) continue;
            const ahead = gap - delta_cells;
            if (ahead < width and ahead > d * stagger) return false;
        }
        return true;
    }
    // A seed is loaded before the first store in the group. An earlier
    // row must not write into a later row's seed.
    fn independent(seed: Preview, out: Preview, pitch: usize, width: usize) bool {
        const a = @intFromPtr(seed.source());
        const b = @intFromPtr(out.source());
        if (a >= b) return true;
        const diff = (b - a) / @sizeOf(V);
        for (1..lanes) |d| {
            const gap = d * pitch;
            if (gap >= diff and gap - diff < width) return false;
        }
        return true;
    }
    fn valid(s: Preview) bool {
        return if (s.view) s.numeric(true) else s.numeric(false);
    }
    fn numeric(s: Preview, comptime view: bool) bool {
        // Never let an arbitrary NaN payload from exposed bytes enter
        // a tagged slot through arithmetic or the seed of a row.
        const mask = if (view) @as(u64, 0x7fffffffffffffff) else std.math.maxInt(u64);
        const hi = if (view) @as(u64, 0x7ff0000000000001) else V.boundary;
        const words = s.values[s.start..s.end];
        var i: usize = 0;
        while (i + 8 <= words.len) : (i += 8) {
            const u: @Vector(8, u64) = @as(*align(8) const @Vector(8, u64), @ptrCast(words.ptr + i)).*;
            if (@reduce(.Or, (u & @as(@Vector(8, u64), @splat(mask))) >= @as(@Vector(8, u64), @splat(hi)))) return false;
        }
        for (words[i..]) |v| if (v.bits & mask >= hi) return false;
        return true;
    }
    fn interval(a: Access, f: *const rt.Frame, r: i64, height: usize, pitch: i64, cols: usize, write: bool, column: i64) ?Preview {
        const data = a.base.data(f, write) orelse return null;
        if (a.start.stride(f) != pitch) return null;
        const first = a.start.first(r, pitch) + (if (a.add_column) column else 0);
        const end = first + @as(i64, @intCast(height - 1)) * pitch + @as(i64, @intCast(cols));
        if (first < 0 or end > data.values.len) return null;
        return .{ .values = data.values, .view = data.view, .start = @intCast(first), .end = @intCast(end) };
    }
};

pub const Program = struct {
    plan: Plan,
    header: u32 = 0,
    start: u32 = 0,
    entry: Entry = undefined,
    unit: ?u8 = null,
    origin: u32 = 0,
    special: Entry = undefined,

    pub fn link(p: *Program, code: [*]const u8) void {
        p.entry = @ptrCast(@alignCast(code + p.start));
        if (p.unit != null) p.special = @ptrCast(@alignCast(code + p.origin));
    }
    pub fn emit(p: *Program, as: anytype) !void {
        p.start = as.position();
        try p.kernel(as);
        // A unit coefficient removes a dependent multiply from every
        // iteration. Select a second entry point only for exactly +1.
        for (p.plan.stages[0..p.plan.steps]) |s| {
            if (s.op != .mul or s.rhs < max_arrays or p.plan.params[s.rhs - max_arrays] == .constant) continue;
            p.unit = s.rhs - max_arrays;
            p.origin = as.position();
            try p.kernel(as);
            break;
        }
    }
    fn kernel(p: *Program, as: anytype) !void {
        try as.leafStart();
        const b = &p.plan;
        // Start each successive row a few iterations later. This hides
        // the latency of the recurrence while keeping the same order
        // within a row and between rows that access the same column.
        try as.rowsStart(b.regions, lanes);
        for (1..lanes) |n| {
            for (0..stagger) |_| try p.chunk(as, 0, n);
        }
        const main = as.position();
        try p.chunk(as, 0, lanes);
        try as.rowsRepeat(main);
        for (1..lanes) |n| {
            for (0..stagger) |_| try p.chunk(as, n, lanes);
        }
        try as.rowsReturn(lanes);
    }
    fn chunk(p: *Program, as: anytype, first: usize, end: usize) !void {
        const b = &p.plan;
        for (first..end) |i| {
            const lane: u8 = @intCast(i);
            for (b.stages[0..b.steps]) |s| {
                if (p.unit) |one| if (s.op == .mul and s.rhs == max_arrays + one) continue;
                try as.rowStage(lane, s.op, s.rhs, s.reverse);
            }
            try as.rowWrite(lane, b.regions - 1);
        }
    }
    pub fn run(program: *const Program, f: *rt.Frame) bc.Status {
        const p = &program.plan;
        const vm = f.vm;
        if (f.deopt_requested or f.code.tiering.invalidated or vm.options.dialect.coverage != .off or vm.metered() or vm.options.parent_interrupt != null or vm.options.dialect.native_syntax or vm.realm.profiler.recording != null) return .deopt;
        const r = (Input{ .local = p.outer.name }).integer(f) orelse return .deopt;
        const rows = p.outer.span(f, r) orelse return .deopt;
        const height = rows - rows % lanes;
        const first = p.vars[p.lookup(p.inner.name).?].expr.source.integer(f) orelse return .deopt;
        const cols = p.inner.span(f, first) orelse return .deopt;
        if (height == 0 or cols < @max(delta + 1, 16) or height > max_cells / cols) return .deopt;
        const dst = p.regions - 1;
        const pitch = p.arrays[dst].start.stride(f) orelse return .deopt;
        if (pitch < cols or pitch > cols * 3) return .deopt;
        var state = State{ .ptrs = undefined, .factors = undefined, .sums = undefined, .stride = @intCast(pitch), .width = cols };
        var scans: [max_arrays + 1]Preview = undefined;
        var count: usize = 0;
        for (p.arrays[0..p.regions], 0..) |access, i| {
            const scan = Preview.interval(access, f, r, height, pitch, cols, i == dst, first) orelse return .deopt;
            state.ptrs[i] = scan.source();
            scans[count] = scan;
            count += 1;
        }
        const output = scans[dst];
        for (scans[0..dst]) |src| if (!src.ordered(output, state.stride, cols)) return .deopt;
        const init = p.vars[p.lookup(p.accumulator).?].expr;
        const seeds: ?[*]V = if (init == .access) blk: {
            const src = Preview.interval(init.access, f, r, height, pitch, 1, false, 0) orelse return .deopt;
            if (!src.independent(output, state.stride, cols)) return .deopt;
            scans[count] = src;
            count += 1;
            break :blk src.source();
        } else null;
        const seed = if (seeds == null) init.source.number(f) orelse return .deopt else 0;
        for (p.params[0..p.terms], 0..) |input, i| state.factors[i] = input.number(f) orelse return .deopt;
        for (p.vars[0..p.count]) |v| {
            if (!v.fresh and f.registers[v.name].is(V.empty)) return .deopt;
            if (v.expr == .position and v.expr.position.stride(f) != pitch) return .deopt;
        }
        // Overlap in one backing store only needs one numeric scan.
        var k: usize = 0;
        while (k < count) : (k += 1) {
            const range = &scans[k];
            var j = k + 1;
            while (j < count) {
                const other = scans[j];
                if (other.values.ptr != range.values.ptr or other.start > range.end or other.end < range.start) {
                    j += 1;
                    continue;
                }
                // Two views can share a base and have different lengths.
                if (other.values.len > range.values.len) range.values = other.values;
                range.start = @min(range.start, other.start);
                range.end = @max(range.end, other.end);
                count -= 1;
                scans[j] = scans[count];
            }
            if (!range.valid()) return .deopt;
        }
        const entry = if (program.unit != null and state.factors[program.unit.?] == 1) program.special else program.entry;
        const step = lanes * state.stride;
        var g: usize = 0;
        while (g < height) : (g += lanes) {
            if (g != 0) for (state.ptrs[0..p.regions]) |*data| {
                data.* += step;
            };
            for (&state.sums, 0..) |*acc, i| acc.* = if (seeds) |value| value[(g + i) * state.stride].asNum() else seed;
            entry(&state);
        }
        // Restore every observable local. A partial last group resumes
        // at the original loop header with the first unprocessed row.
        const next = r + @as(i64, @intCast(height));
        f.registers[p.outer.name] = V.int(next);
        for (p.vars[0..p.count]) |v| {
            f.registers[v.name] = if (v.name == p.accumulator) V.num(state.sums[lanes - 1]) else if (v.name == p.inner.name) V.int(first + @as(i64, @intCast(cols))) else V.int(v.expr.position.first(next - 1, pitch) + (if (v.changed) @as(i64, @intCast(cols)) else 0));
        }
        vm.stats.register_loop_entries += 1;
        vm.stats.row_cells += height * cols;
        return if (rows == height) .done else .deopt;
    }
};

// Compare the bounds check with the actual order of each pair of
// overlapping operations, in both directions and across several rows.
test "row dependencies match a scalar simulation of the staggered schedule" {
    var values: [512]V = undefined;
    for ([_]usize{ 8, 16, 19, 32 }) |width| {
        for ([_]usize{ 0, 1, 3, 9 }) |gap| {
            const pitch = width + gap;
            const span = lanes * pitch;
            const dst = Preview{ .values = &values, .start = span, .end = span * 2 };
            for (0..span * 2 + 1) |base| {
                const src = Preview{ .values = &values, .start = base, .end = base + span };
                var safe = true;
                var seed = true;
                for (0..lanes) |row| {
                    for (0..width) |col| {
                        const at = base + row * pitch + col;
                        if (at < dst.start or at >= dst.end) continue;
                        const writer = (at - dst.start) / pitch;
                        const slot = (at - dst.start) % pitch;
                        if (slot >= width) continue;
                        if (col == 0 and writer < row) seed = false;
                        const before = writer < row or (writer == row and slot < col);
                        const read_time = stagger * row + col;
                        const store_time = stagger * writer + slot;
                        const after = store_time < read_time or (store_time == read_time and writer < row);
                        if (before != after) safe = false;
                    }
                }
                try std.testing.expectEqual(safe, src.ordered(dst, pitch, width));
                try std.testing.expectEqual(seed, src.independent(dst, pitch, width));
            }
        }
    }
}
