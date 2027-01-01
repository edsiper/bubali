//! Equality feedback distinguishes identity comparisons from operations
//! that can invoke ToPrimitive. Failed assumptions resume at the original
//! comparison before either operand has been coerced.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const ops = @import("operations.zig");
const V = bc.Value;
const Feedback = bc.Feedback;
const Tag = @import("value.zig").Tag;
const Stub = @import("jit.zig").Stub;

pub fn strict(op: bc.Op) bool {
    return op == .strict_eq or op == .strict_ne;
}

const LiteralOperand = struct { value: V, other: bc.Index };

/// Find the last write to each operand in this basic block. A literal
/// on the left can precede several loads, as in null == x.child.value.
/// Leave those loads (including any getter calls) in their original order.
pub fn literalOperand(code: *const bc.Code, joins: []const bool, at: usize, ins: bc.Inst) ?LiteralOperand {
    var i = at;
    var left = true;
    var right = true;
    while (i > 0 and at - i < 8 and !joins[i]) : (i -= 1) {
        const prev = &code.insts[i - 1];
        // Only cross instructions with a single, known destination.
        switch (prev.op) {
            .constant, .read_local, .read_up, .argument, .move, .read_global, .get, .callee => {},
            else => break,
        }
        if (left and prev.a == ins.b) {
            if (prev.op == .constant) return .{ .value = code.constants[prev.b], .other = ins.c };
            left = false;
        }
        if (right and prev.a == ins.c) {
            if (prev.op == .constant) return .{ .value = code.constants[prev.b], .other = ins.b };
            right = false;
        }
        if (!left and !right) break;
    }
    return null;
}

/// A short string constant can be compared with one or two machine
/// loads. The first and last words may overlap. Both lie entirely inside
/// the string, including when the other operand is a view into a buffer.
pub const ShortString = struct {
    len: u8,
    width: u8,
    first: u64,
    last: u64,

    pub fn init(value: V) ?ShortString {
        if (!value.isString()) return null;
        return fromBytes(value.bytes());
    }
    pub fn fromBytes(bytes: []const u8) ?ShortString {
        if (bytes.len > 16) return null;
        inline for (.{ u64, u32, u16, u8 }) |T| {
            const n = @sizeOf(T);
            if (bytes.len >= n) return .{
                .len = @intCast(bytes.len),
                .width = n,
                .first = std.mem.readInt(T, bytes[0..n], .little),
                .last = std.mem.readInt(T, bytes[bytes.len - n ..][0..n], .little),
            };
        }
        return .{ .len = 0, .width = 0, .first = 0, .last = 0 };
    }

    const Source = @import("jit_resume.zig").Source;
    const Pair = struct { other: Source, text: ShortString };

    pub fn pair(x: Source, y: Source) ?Pair {
        if (x == .literal) if (init(x.literal)) |s| return .{ .other = y, .text = s };
        if (y == .literal) if (init(y.literal)) |s| return .{ .other = x, .text = s };
        return null;
    }
};

const String = @import("value.zig").String;
pub const interned_offset: u32 = @offsetOf(String, "header") + @offsetOf(@import("value.zig").Header, "storage");
pub const ownerOffset = String.ownerOffset;

fn commonPool(l: V, r: V) bool {
    const a = l.ptr(String);
    const b = r.ptr(String);
    if (a.header.storage != .interned or b.header.storage != .interned) return false;
    const owner = a.storage.large.source.owner orelse return false;
    return owner == b.storage.large.source.owner;
}

// A runtime string and a literal from another program can have equal
// bytes. Widen to the string comparison before executing this operation.
pub fn stringMiss(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const ins = &f.code.insts[pc];
    ins.feedback = if (f.registers[ins.b].isString() and f.registers[ins.c].isString()) .strings else .generic;
    f.code.tiering.invalidated = true;
    f.pc = pc;
    return .deopt;
}

pub fn classify(op: bc.Op, left: V, right: V) ?Feedback {
    if (op != .eq and op != .ne and !strict(op)) return null;
    if (left.isObject() and right.isObject()) return .objects;
    if (left.tag() == .symbol and right.tag() == .symbol) return .symbols;
    if ((left.isObject() or left.nullish()) and (right.isObject() or right.nullish())) return .nullable_objects;
    if (!strict(op)) {
        if (left.isBool() and right.isNumber()) return .boolean_number;
        if (left.isNumber() and right.isBool()) return .number_boolean;
        if (left.isString() and right.isString()) return if (commonPool(left, right)) .interned_strings else .strings;
    }
    return null;
}

pub fn merge(old: Feedback, input: Feedback) Feedback {
    if (old == .cold or old == input) return input;
    if ((old == .word or old == .wide_offset or old == .number) and
        (input == .word or input == .wide_offset or input == .number)) return .number;
    if ((old == .interned_strings and input == .strings) or
        (old == .strings and input == .interned_strings)) return .strings;
    if ((old == .objects and input == .nullable_objects) or
        (old == .nullable_objects and input == .objects)) return .nullable_objects;
    return .generic;
}

pub fn identity(ins: bc.Inst) ?Tag {
    return switch (ins.feedback) {
        .objects => .object,
        .symbols => .symbol,
        else => null,
    };
}

fn store(f: *rt.Frame, ins: *const bc.Inst, equal: bool) bc.Status {
    f.registers[ins.a] = V.boolean(equal == (ins.op == .eq or ins.op == .strict_eq));
    return .done;
}

// The baseline strict comparison has no implicit conversions or GC
// safepoint. Collect operand tags here without a general VM dispatch.
pub fn observe(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const ins = &f.code.insts[pc];
    const l = f.registers[ins.b];
    const r = f.registers[ins.c];
    if (ins.feedback != .generic) {
        const input = classify(ins.op, l, r) orelse if (l.isNumber() and r.isNumber()) Feedback.number else Feedback.generic;
        ins.feedback = merge(ins.feedback, input);
    }
    return store(f, ins, ops.strictEqual(l, r));
}

fn compare(comptime kind: Feedback, op: bc.Op, l: V, r: V) ?bool {
    switch (kind) {
        .nullable_objects => {
            if (!l.isObject() and !l.nullish()) return null;
            if (strict(op)) return l.is(r);
            if (!r.isObject() and !r.nullish()) return null;
            if (l.nullish()) return r.nullish() or ops.isHTMLDDA(r);
            if (r.nullish()) return ops.isHTMLDDA(l);
            return l.is(r);
        },
        .strings => {
            if (!l.isString() or !r.isString()) return null;
            return ops.strictEqual(l, r);
        },
        .number_boolean, .boolean_number => {
            const number = if (kind == .number_boolean) l else r;
            const boolean = if (kind == .number_boolean) r else l;
            if (!number.isNumber() or !boolean.isBool()) return null;
            return number.asNum() == (if (boolean.is(V.yes)) @as(f64, 1) else 0);
        },
        else => unreachable,
    }
}

/// SSA calls the same speculative equality operation on two evaluated
/// operands. A third result means exit before either conversion. No
/// object or nullish guard here can invoke user code.
pub const miss = 2;

pub fn checkedTarget(kind: Feedback) ?usize {
    return switch (kind) {
        inline .nullable_objects, .number_boolean, .boolean_number => |spec| @intFromPtr(&struct {
            fn run(left: u64, right: u64) callconv(.c) u32 {
                const result = compare(spec, .eq, .{ .bits = left }, .{ .bits = right }) orelse return miss;
                return @intFromBool(result);
            }
        }.run),
        else => null,
    };
}

pub fn stub(kind: Feedback) ?Stub {
    return switch (kind) {
        inline .nullable_objects, .number_boolean, .boolean_number, .strings => |spec| struct {
            fn run(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
                const f: *rt.Frame = @ptrCast(@alignCast(ptr));
                const ins = &f.code.insts[pc];
                const result = compare(spec, ins.op, f.registers[ins.b], f.registers[ins.c]) orelse {
                    ins.feedback = .generic;
                    f.pc = pc;
                    f.code.tiering.invalidated = true;
                    return .deopt;
                };
                return store(f, ins, result);
            }
        }.run,
        else => null,
    };
}

/// Prefer a freshly constructed operand for the single strict identity
/// guard. The emitted code still checks its actual tag before comparing.
pub fn guardRight(code: *const bc.Code, pc: usize, rhs: bc.Index) bool {
    var reg = rhs;
    var i = pc;
    while (i > pc -| 12) {
        i -= 1;
        const ins = code.insts[i];
        if (ins.a != reg) continue;
        switch (ins.op) {
            .init_local, .read_local, .move => reg = ins.b,
            .object, .array, .construct, .closure => return true,
            else => return false,
        }
    }
    return false;
}

/// A null-valued closure variable makes abstract equality a nullish
/// test for any possible other operand. The generated code still tests
/// the live capture, since a closure can be shared or rebound.
pub fn nullCapture(vm: *rt.Engine, code: *const bc.Code, pc: bc.Index, ins: bc.Inst, prev: bc.Inst) ?bc.Index {
    if (ins.feedback != .nullable_objects or (ins.op != .eq and ins.op != .ne) or
        prev.op != .read_up or (prev.a != ins.b and prev.a != ins.c)) return null;
    if (vm.copied) |job| return if (job.capturedNull(pc)) prev.a else null;
    const frame = vm.frame orelse return null;
    if (frame.code != code or !frame.callee.isObject()) return null;
    const closure = @import("heap.zig").Object.from(frame.callee);
    if (closure.data != .function or prev.b >= closure.data.function.context.captures.len) return null;
    const cell = closure.data.function.context.captures[prev.b];
    if (cell.tag() != .cell or !cell.ptr(@import("value.zig").Cell).value.is(V.nil)) return null;
    return prev.a;
}
