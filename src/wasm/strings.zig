//! WebAssembly JS string builtins and imported string constants. UTF-16
//! code units are preserved, including unpaired surrogates in JS values.
const std = @import("std");
const w = @import("types.zig");
const st = @import("store.zig");
const rt = @import("../vm.zig");
const mem = @import("../heap.zig");
const text = @import("../text.zig");
const eq = text.eq;
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("../value.zig").Value;
const Name = w.Name;
const Type = w.Type;
const Raw = w.Raw;
pub const Options = struct { js: bool = false, js_path: bool = false, constants: ?Name = null };
pub fn options(vm: *VM, v: V) Error!Options {
    var opt = Options{};
    if (!v.isObject()) return opt;
    const sets = try vm.get(v, "builtins");
    if (sets.isObject()) {
        const len = try @import("../operations.zig").length(vm, try vm.get(sets, "length"));
        for (0..len) |i| {
            try vm.tick();
            const key = try vm.getIndex(sets, i);
            if (!key.isString()) continue;
            if (eq(key.bytes(), "js-string")) opt.js = true;
            if (eq(key.bytes(), "js/string")) opt.js_path = true;
        }
    }
    const ns = try vm.get(v, "importedStringConstants");
    if (ns.isString()) opt.constants = try text.utf8(vm.temp(), ns.bytes());
    return opt;
}
const extern_nn = Type.externref.required();
const Spec = struct { name: Name, params: []const Type, result: Type };
const known = [_]Spec{
    .{ .name = "test", .params = &.{.externref}, .result = .i32 },
    .{ .name = "cast", .params = &.{.externref}, .result = extern_nn },
    .{ .name = "fromCharCodeArray", .params = &.{ .arrayref, .i32, .i32 }, .result = extern_nn },
    .{ .name = "intoCharCodeArray", .params = &.{ .externref, .arrayref, .i32 }, .result = .i32 },
    .{ .name = "fromCharCode", .params = &.{.i32}, .result = extern_nn },
    .{ .name = "fromCodePoint", .params = &.{.i32}, .result = extern_nn },
    .{ .name = "charCodeAt", .params = &.{ .externref, .i32 }, .result = .i32 },
    .{ .name = "codePointAt", .params = &.{ .externref, .i32 }, .result = .i32 },
    .{ .name = "length", .params = &.{.externref}, .result = .i32 },
    .{ .name = "concat", .params = &.{ .externref, .externref }, .result = extern_nn },
    .{ .name = "substring", .params = &.{ .externref, .i32, .i32 }, .result = extern_nn },
    .{ .name = "equals", .params = &.{ .externref, .externref }, .result = .i32 },
    .{ .name = "compare", .params = &.{ .externref, .externref }, .result = .i32 },
};
fn compatible(m: *w.Module, sig: w.Signature, spec: Spec) bool {
    if (sig.params.len != spec.params.len or sig.results.len != 1 or sig.results[0] != spec.result) return false;
    for (sig.params, spec.params) |t, want| {
        if (want == .arrayref) {
            if (!t.nullable()) return false;
            const def = m.types[t.typeIndex() orelse return false];
            if (def.kind != .array or def.fields[0].packed_bits != 16 or !def.fields[0].mutable) return false;
        } else if (t != want) return false;
    }
    return true;
}
pub fn constant(m: *w.Module, it: w.Import) bool {
    return m.string_constants != null and eq(m.string_constants.?, it.module);
}
pub fn hidden(m: *w.Module, it: w.Import) bool {
    return constant(m, it) or (it.kind == .function and it.index < m.string_builtins.len and m.string_builtins[it.index].len != 0);
}
pub fn configure(m: *w.Module, opt: Options) Error!bool {
    for (m.memories) |l| if (l.wide and (l.min >= (1 << 37) or (l.max orelse 0) >= (1 << 37))) return false;
    if (opt.constants) |ns| m.string_constants = try m.a().dupe(u8, ns);
    m.js_strings = opt.js;
    m.js_path = opt.js_path;
    if (!opt.js and !opt.js_path and opt.constants == null) return true;
    const names = try m.a().alloc(Name, if (opt.js or opt.js_path) m.importsOf(.function) else 0);
    @memset(names, "");
    m.string_builtins = names;
    for (m.imports) |it| {
        if (constant(m, it)) {
            if (it.kind != .global) return false;
            const ty = m.globals[it.index].kind;
            if (ty.mutable or ty.ty.optional() != .externref) return false;
        } else if ((opt.js and eq(it.module, "wasm:js-string")) or (opt.js_path and eq(it.module, "wasm:js/string"))) {
            for (known) |spec| {
                if (!eq(it.name, spec.name)) continue;
                if (it.kind != .function or !compatible(m, m.signature(it.index), spec)) return false;
                names[it.index] = spec.name;
                break;
            }
        }
    }
    return true;
}
fn trap(vm: *VM) Error {
    return vm.fail(.wasm_runtime_error, "invalid JavaScript string builtin argument");
}
fn array(vm: *VM, x: Raw) Error![]Raw {
    const obj = st.value(x);
    if (!obj.isObject() or mem.Object.from(obj).data != .wasm_aggregate) return trap(vm);
    return mem.Object.from(obj).data.wasm_aggregate.fields;
}
pub fn execute(vm: *VM, name: Name, slots: []Raw) Error!void {
    slots[0] = try result(vm, name, slots);
}
fn result(vm: *VM, name: Name, p: []const Raw) Error!Raw {
    const x = st.value(p[0]);
    if (eq(name, "test")) return @intFromBool(x.isString());
    if (eq(name, "fromCharCode") or eq(name, "fromCodePoint")) {
        var chars: std.ArrayList(u8) = .empty;
        const cp = if (eq(name, "fromCharCode")) p[0] & 0xffff else p[0];
        if (cp > 0x10ffff) return trap(vm);
        try text.append(&chars, vm.temp(), @intCast(cp));
        return (try vm.str(chars.items)).bits;
    }
    if (eq(name, "fromCharCodeArray")) {
        const data = try array(vm, p[0]);
        const start = p[1];
        const end = p[2];
        if (start > end or end > data.len) return trap(vm);
        var chars: std.ArrayList(u8) = .empty;
        for (data[@intCast(start)..@intCast(end)]) |u| try text.appendUnit(&chars, vm.temp(), @truncate(u));
        return (try vm.str(chars.items)).bits;
    }
    if (eq(name, "equals")) {
        const y = st.value(p[1]);
        if ((!x.isString() and !x.is(V.nil)) or (!y.isString() and !y.is(V.nil))) return trap(vm);
        return @intFromBool(x.is(y) or (x.isString() and y.isString() and eq(x.bytes(), y.bytes())));
    }
    if (!x.isString()) return trap(vm);
    if (eq(name, "cast")) return x.bits;
    const bytes = x.bytes();
    const len = x.ptr(@import("../value.zig").String).length;
    if (eq(name, "length")) return len;
    if (eq(name, "intoCharCodeArray")) {
        const data = try array(vm, p[1]);
        if (p[2] + len > data.len) return trap(vm);
        var at: usize = 0;
        for (data[@intCast(p[2])..][0..len]) |*slot| slot.* = text.read(bytes, &at);
        return len;
    }
    if (eq(name, "charCodeAt") or eq(name, "codePointAt")) {
        if (p[1] >= len) return trap(vm);
        var i = text.offset(bytes, @intCast(p[1]));
        return if (eq(name, "charCodeAt")) text.read(bytes, &i) else text.codePoint(bytes, &i);
    }
    if (eq(name, "substring")) return (try vm.str(text.slice(bytes, @intCast(p[1]), @intCast(p[2])))).bits;
    const y = st.value(p[1]);
    if (!y.isString()) return trap(vm);
    if (eq(name, "concat")) return (try @import("../operations.zig").binary(vm, .add, x, y)).bits;
    if (eq(name, "compare")) return switch (std.mem.order(u8, bytes, y.bytes())) {
        .lt => 0xffffffff,
        .eq => 0,
        .gt => 1,
    };
    unreachable;
}
