//! A string formed by adding a small integer need not be allocated if
//! only its length or one numeric character value escapes. The original
//! bytecode remains executable on a guard miss, including the addition.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const String = @import("value.zig").String;
const text = @import("text.zig");
const V = bc.Value;
const Mask = u128;

fn bit(reg: bc.Index) Mask {
    return @as(Mask, 1) << @intCast(reg);
}

/// Follow both paths until the last omitted register is overwritten or
/// the frame returns. Give up on cycles, ambiguous reads or a long search.
/// Unboxed locals cannot be observed by nested functions. Direct eval and
/// exception edges are excluded separately.
fn dead(code: *const bc.Code, start: bc.Index, omitted: Mask, steps: *u8) bool {
    var pc = start;
    var pending = omitted;
    while (pending != 0) {
        if (pc >= code.insts.len or steps.* == 0) return false;
        steps.* -= 1;
        const ins = code.insts[pc];
        pc += 1;
        const reads = switch (ins.op) {
            .ret, .throw => return bit(ins.a) & pending == 0,
            .jump, .loop => {
                pc = ins.a;
                continue;
            },
            .if_defined, .if_nullish, .if_not_nullish, .if_true, .if_false => {
                if (bit(ins.a) & pending != 0 or !dead(code, ins.b, pending, steps)) return false;
                continue;
            },
            .clone_local => {
                if (bit(ins.a) & pending != 0) return false;
                continue;
            },
            .constant => if (ins.c == 1) continue else @as(Mask, 0),
            .get => if (ins.d == bc.none) bit(ins.b) | bit(ins.c) else return false,
            .argument, .declare_local, .read_up, .callee => @as(Mask, 0),
            .init_local, .move, .read_local, .neg, .pos, .to_numeric, .inc, .dec, .bnot, .not, .typeof => bit(ins.b),
            .write_local => bit(ins.a) | bit(ins.b),
            .add, .sub, .mul, .div, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .ushr, .lt, .le, .gt, .ge, .eq, .ne, .strict_eq, .strict_ne => bit(ins.b) | bit(ins.c),
            else => return false,
        };
        if (pending & reads != 0) return false;
        pending &= ~bit(ins.a);
    }
    return true;
}

const Operand = union(enum) {
    original,
    joined,
    key: bc.Index,
    literal: i16,
    length: i16,
    method: u5,
    copy,
};

pub const Program = packed struct(u64) {
    pc: u32,
    span: u5 = 0,
    copy: u5 = 0,
    method: u5 = 0,
    relative: bool = false,
    offset: i16 = 0,

    pub fn next(self: Program) bc.Index {
        return self.pc + self.span + 1;
    }

    fn finish(self: Program, code: *const bc.Code, changed: Mask) ?Program {
        if (self.next() >= code.insts.len) return null;
        var omitted = changed & ~bit(code.insts[self.pc + self.span].a);
        if (self.copy != 0) omitted &= ~bit(code.insts[self.pc + self.copy].a);
        var steps: u8 = 100;
        if (!dead(code, self.next(), omitted, &steps)) return null;
        return self;
    }

    pub fn analyze(code: *const bc.Code, joins: []const bool, pc: bc.Index) ?Program {
        const p = match(code, pc) orelse return null;
        for (joins[pc + 1 .. p.next()]) |target| if (target) return null;
        return p;
    }

    /// The caller checks that no branch enters the projected range.
    pub fn match(code: *const bc.Code, pc: bc.Index) ?Program {
        if (code.regs > @bitSizeOf(Mask) or code.insts.len > 512 or code.generator or code.async_fn or code.eval_mode) return null;
        for (code.insts) |*inst| if (inst.evalScope() != null or inst.handler != bc.none) return null;
        var regs: [@bitSizeOf(Mask)]Operand = @splat(.original);
        const dest = code.insts[pc].a;
        if (code.isBoxed(dest)) return null;
        var changed = bit(dest);
        regs[dest] = .joined;
        var p: Program = .{ .pc = pc };
        var method = false;
        for (code.insts[pc + 1 ..], 1..) |ins, n| {
            if (n > 31) return null;
            p.span = @intCast(n);
            switch (ins.op) {
                .move, .init_local, .read_local, .constant, .get, .sub, .add, .call => {},
                else => return null,
            }
            if (code.isBoxed(ins.a) or (p.copy != 0 and ins.a == code.insts[pc + p.copy].a)) return null;
            // A static name is embedded in the following get and does
            // not occupy a physical register in the native frame.
            if (ins.op != .constant or ins.c != 1) changed |= bit(ins.a);
            regs[ins.a] = switch (ins.op) {
                .read_local => blk: {
                    if (code.isBoxed(ins.b)) return null;
                    if (regs[ins.b] == .joined) break :blk .joined;
                    // Keep at most one unrelated operand, for example the
                    // left side of an addition enclosing a character read.
                    if (p.copy != 0 or regs[ins.b] != .original) return null;
                    p.copy = p.span;
                    break :blk .copy;
                },
                .move, .init_local => switch (regs[ins.b]) {
                    .joined, .length, .literal => regs[ins.b],
                    else => return null,
                },
                .constant => blk: {
                    if (ins.c == 1) break :blk .{ .key = ins.b };
                    const x = code.constants[ins.b];
                    if (!x.isSmallInteger() or @abs(x.asNum()) > 32767) return null;
                    break :blk .{ .literal = @intFromFloat(x.asNum()) };
                },
                .get => blk: {
                    if (ins.d != bc.none or ins.e == 0 or regs[ins.b] != .joined or
                        regs[ins.c] != .key or regs[ins.c].key != ins.e - 1) return null;
                    const k = code.constants[ins.e - 1];
                    if (!k.isString()) return null;
                    if (text.eq(k.bytes(), "length")) {
                        if (!method) return p.finish(code, changed);
                        break :blk .{ .length = 0 };
                    }
                    if (method or !(text.eq(k.bytes(), "charCodeAt") or text.eq(k.bytes(), "codePointAt"))) return null;
                    method = true;
                    break :blk .{ .method = p.span };
                },
                .add, .sub => blk: {
                    if (regs[ins.b] != .length or regs[ins.b].length != 0 or regs[ins.c] != .literal) return null;
                    const i = regs[ins.c].literal;
                    break :blk .{ .length = if (ins.op == .sub) -i else i };
                },
                .call => {
                    const target = ins.builtinCall();
                    if (!method or ins.e > 1 or ins.c == bc.none or regs[ins.c] != .joined or
                        regs[ins.b] != .method or target.revision == 0 or
                        (target.intrinsic != .charCodeAt and target.intrinsic != .codePointAt)) return null;
                    p.method = regs[ins.b].method;
                    if (ins.e == 1) switch (regs[ins.d]) {
                        .literal => |i| p.offset = i,
                        .length => |i| {
                            p.offset = i;
                            p.relative = true;
                        },
                        else => return null,
                    };
                    return p.finish(code, changed);
                },
                else => unreachable,
            };
        }
        return null;
    }
};

/// Check the prototype before loading a cached slot, and the actual
/// function as well. An assignment can preserve the slot address.
fn valid(f: *rt.Frame, site: *const bc.Inst, call: *const bc.Inst) bool {
    const cache = (site.cache() orelse return false).readPrimitive();
    if (cache.kind != .string or cache.revision == 0 or cache.address == 0 or cache.parent_revision != 0 or
        Object.from(f.vm.proto(.string)).header.revision != cache.revision) return false;
    const fn_value = @as(*const V, @ptrFromInt(cache.address)).*;
    const info = call.builtinCall();
    if (!fn_value.isObject() or info.revision == 0 or
        (info.intrinsic != .charCodeAt and info.intrinsic != .codePointAt)) return false;
    const obj = Object.from(fn_value);
    return obj.header.revision == info.revision and obj.realm == f.vm.realm;
}

fn character(s: *const String, digits: []const u8, suffix: bool, index: i64, point: bool) V {
    if (index < 0 or index >= s.length + digits.len) return if (point) V.undef else V.nan;
    var at: usize = @intCast(index);
    if (suffix) {
        if (at >= s.length) return V.int(digits[at - s.length]);
    } else {
        if (at < digits.len) return V.int(digits[at]);
        at -= digits.len;
    }
    if (s.data.len == s.length) return V.int(s.data[at]);
    // The decimal portion is ASCII, so a surrogate pair can never
    // straddle the boundary between the two input spans.
    var i = s.offset(at);
    return V.int(if (point) text.codePoint(s.data, &i) else text.read(s.data, &i));
}

pub fn run(ptr: *anyopaque, bits: u64) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    if (!f.inline_allowed or f.fuel_limited or f.vm.options.profile or f.vm.needsSafepoint()) return .deopt;
    const p: Program = @bitCast(bits);
    const ops = f.code.insts[p.pc..];
    const add = &ops[0];
    const last = &ops[p.span];
    const regs = f.registers;
    if (p.copy != 0 and regs[ops[p.copy].b].is(V.empty)) return .deopt;
    const result = project(f, p, ops, regs[add.b], regs[add.c]) orelse return .deopt;
    if (p.copy != 0) regs[ops[p.copy].a] = regs[ops[p.copy].b];
    regs[last.a] = result;
    if (f.vm.options.inline_counters) f.vm.stats.integer_projections += 1;
    return .done;
}

fn project(f: *rt.Frame, p: Program, ops: []const bc.Inst, x: V, y: V) ?V {
    const last = &ops[p.span];
    const suffix = x.isString();
    const number = if (suffix) y else x;
    const string = if (suffix) x else y;
    if (!number.isSmallInteger() or !string.isString()) return null;
    if (p.method != 0 and !valid(f, &ops[p.method], last)) return null;
    const s = string.ptr(String);
    var buf: [11]u8 = undefined;
    const digits = text.shortInteger(&buf, @intFromFloat(number.asNum()));
    if (digits.len + s.data.len > @import("operations.zig").max_string_bytes) return null;
    const len: i64 = @intCast(s.length + digits.len);
    return if (p.method == 0) V.int(len) else character(s, digits, suffix, (if (p.relative) len else 0) + p.offset, last.builtinCall().intrinsic == .codePointAt);
}

/// Use the inlined body's live method and prototype caches. The original
/// addition is the sole recovery point, before any observable conversion.
pub const Inline = struct {
    const Source = @import("jit_resume.zig").Source;
    program: Program,
    code: *const bc.Code,
    left: Source,
    right: Source,

    pub fn read(f: *rt.Frame, plan: *const Inline, spills: [*]const V) callconv(.c) u64 {
        const p = plan.program;
        const ops = plan.code.insts[p.pc..];
        const result = project(f, p, ops, plan.left.read(f, spills), plan.right.read(f, spills)) orelse return V.empty.bits;
        if (f.vm.options.inline_counters) f.vm.stats.integer_projections += 1;
        return result.bits;
    }
};
