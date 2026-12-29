//! Source reflection for the optional d8 development intrinsics. Track
//! token boundaries at parse time so names, comments, computed keys and
//! non-BMP characters do not require finding delimiters in source text.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = bc.Value;
const Object = @import("heap.zig").Object;

pub fn initializer(vm: *VM, value: V) Error!V {
    if (!value.isObject()) return V.undef;
    const obj = Object.from(value);
    if (obj.data != .function) return V.undef;
    const closure = obj.data.function;
    const code = closure.code;
    if ((code.kind != .constructor and code.kind != .derived) or code.tables().field_range[1] == 0) return V.undef;
    if (!closure.context.lexical_target.is(V.undef)) return closure.context.lexical_target;
    const previous = vm.enterRealm(obj.realm orelse vm.realm);
    defer _ = vm.enterRealm(previous);
    const result = try @import("builtins.zig").native(vm, .instance_initializer, code.name, 0, value);
    obj.remember();
    closure.context.lexical_target = result;
    return result;
}

pub fn read(vm: *VM, fn_value: V, op: bc.ShellIntrinsic) Error!V {
    const empty = if (op == .FunctionGetScriptSourcePosition) V.zero else V.undef;
    if (!fn_value.isObject()) return empty;
    const obj = Object.from(fn_value);
    const init = obj.data == .native and obj.data.native.family == .instance_initializer;
    const owner = if (init) Object.from(obj.data.native.data) else obj;
    if (owner.data != .function) return empty;
    const code = owner.data.function.code;
    const program = code.owner orelse return empty;
    const info = &program.script;
    if (op == .FunctionGetScriptSource) {
        const src = if (info.dynamic)
            try std.mem.concat(vm.temp(), u8, &.{ "(", info.source, ")" })
        else
            info.source;
        return vm.utf8String(src);
    }
    const text = if (code.tables().constructor_source.len > 0) code.tables().constructor_source else code.source;
    const begin = if (init) code.tables().field_range[0] else info.offsetOf(text) + code.params_offset;
    if (op == .FunctionGetScriptSourcePosition) {
        return V.int((try info.location(program.arena.allocator(), begin)).offset);
    }
    if (code.default_ctor and !init) return vm.str("");
    if (init) return vm.utf8String(info.source[begin..code.tables().field_range[1]]);
    return vm.utf8String(text[code.params_offset..]);
}
