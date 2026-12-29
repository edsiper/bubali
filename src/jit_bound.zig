//! A freshly bound native can be called directly if the bound function
//! is never exposed. The outer call can also be a one-argument function
//! whose entire body just invokes that argument. Every guard precedes the
//! original bind, including validation of observable length/name lookups.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const mem = @import("heap.zig");
const watch = @import("jit_watch.zig");
const Object = mem.Object;
const V = bc.Value;
const Index = bc.Index;

fn native(v: V, realm: *rt.Realm) ?*const mem.Native {
    if (!v.isObject()) return null;
    const obj = Object.from(v);
    if (obj.realm != realm or obj.data != .native) return null;
    return obj.data.native;
}

fn prototypeOf(v: V, realm: *rt.Realm) bool {
    const target = native(v, realm) orelse return false;
    return (target.family == .object_static or target.family == .reflect) and
        std.mem.eql(u8, target.name, "getPrototypeOf");
}

pub fn observe(f: *rt.Frame, site: *bc.Inst, method: *const mem.Native) void {
    if (site.feedback != .cold or site.c == bc.none or site.e != 2 or method.family != .function or
        !std.mem.eql(u8, method.name, "bind") or !prototypeOf(f.registers[site.c], f.vm.realm)) return;
    site.feedback = .bound_argument;
}

// The parameter analyzer rejects defaults, rest, boxed parameters and
// arguments aliases. No branch is allowed anywhere in the matched body.
fn simpleInvoker(code: *const bc.Code) bool {
    if (!code.activated or code.length != 1 or code.insts.len > 32 or code.tiering.request != .normal) return false;
    const prefix = @import("jit_parameters.zig").analyze(code, &@as([32]bool, @splat(false))) orelse return false;
    const body = code.insts[prefix.end..];
    if (body.len < 3) return false;
    const read = body[0];
    const apply = body[1];
    const ret = body[2];
    return read.op == .read_local and read.b == 3 and read.handler == bc.none and
        apply.op == .call and apply.b == read.a and apply.c == bc.none and apply.e == 0 and
        apply.evalScope() == null and apply.handler == bc.none and ret.op == .ret and ret.a == apply.a;
}

pub fn match(code: *const bc.Code, pc: Index) bool {
    const bind = code.insts[pc];
    if (bind.op != .call or bind.e != 2 or bind.c == bc.none or bind.feedback != .bound_argument or
        bind.handler != bc.none or bind.evalScope() != null) return false;
    const rest = code.insts[pc + 1 ..];
    if (rest.len < 2) return false;
    const moved = rest[0].op == .move;
    if (moved and (rest.len < 3 or rest[0].b != bind.a)) return false;
    const i = @intFromBool(moved);
    const invoke = rest[i];
    const ret = rest[@as(usize, i) + 1];
    if (invoke.op != .call or invoke.c != bc.none or invoke.handler != bc.none or invoke.evalScope() != null or
        ret.op != .ret or ret.a != invoke.a) return false;
    const argument = if (moved) rest[0].a else bind.a;
    if (invoke.e == 0) return invoke.b == argument;
    if (invoke.e != 1 or invoke.d != argument or invoke.b == argument or invoke.b == bind.a or invoke.extra_targets != 0) return false;
    return simpleInvoker(invoke.callTarget() orelse return false);
}

fn leave(f: *rt.Frame, pc: Index) bc.Status {
    f.pc = pc;
    f.code.insts[pc].feedback = .generic;
    f.code.tiering.invalidated = true;
    f.vm.stats.bound_exits += 1;
    return .deopt;
}

fn attach(f: *rt.Frame, method: V, target: V, input: V) ?*watch.Watch {
    const vm = f.vm;
    const n = native(method, vm.realm) orelse return null;
    if (n.family != .function or !std.mem.eql(u8, n.name, "bind") or !prototypeOf(target, vm.realm)) return null;
    const fn_obj = Object.from(target);
    // A bound name would read inherited properties after a deletion.
    // Restrict both reads to original own data properties with no code.
    if (fn_obj.props.layout != null) return null;
    const len = fn_obj.props.get("length") orelse return null;
    const name = fn_obj.props.get("name") orelse return null;
    if (len.accessor or name.accessor or !len.value.isNumber() or !name.value.isString() or name.value.bytes().len > 128) return null;
    const obj = Object.from(input);
    if (obj.data != .ordinary or input.is(vm.realm.global) or input.is(vm.realm.bindings())) return null;
    return watch.install(vm, f.code, &.{ Object.from(method), fn_obj, obj });
}

pub fn run(ptr: *anyopaque, pc: Index) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const vm = f.vm;
    if (!f.inline_allowed or f.code.tiering.invalidated or vm.options.max_call_depth -| vm.call_depth < 4)
        return leave(f, pc);
    const image = f.code.optimized orelse return leave(f, pc);
    const bind = f.code.insts[pc];
    const next = f.code.insts[pc + 1];
    const invoke = if (next.op == .move) f.code.insts[pc + 2] else next;
    if (invoke.e == 1) {
        const consumer = f.registers[invoke.b];
        const target = invoke.callTarget() orelse return leave(f, pc);
        if (!consumer.isObject() or Object.from(consumer).functionCode() != target or
            Object.from(consumer).realm != vm.realm or target.tiering.request != .normal) return leave(f, pc);
    }
    const method = f.registers[bind.b];
    const target = f.registers[bind.c];
    const input = f.registers[bind.d + 1];
    if (!method.isObject() or !target.isObject() or !input.isObject()) return leave(f, pc);
    if (image.bound_guard == null) image.bound_guard = attach(f, method, target, input) orelse return leave(f, pc);
    const guard = image.bound_guard.?;
    if (guard.link == null or guard.realm != vm.realm or
        Object.from(method).header.revision != guard.ids[0] or
        Object.from(target).header.revision != guard.ids[1] or
        Object.from(input).header.revision != guard.ids[2]) return leave(f, pc);
    f.registers[0] = Object.from(input).proto;
    if (vm.options.inline_counters) vm.stats.bound_calls += 1;
    return .done;
}
