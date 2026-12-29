//! Diagnostic shell objects. An interceptor is a traced callback in the
//! object's private vector, separate from ordinary enumerable properties.
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const b = @import("builtins.zig");
const mem = @import("heap.zig");
const Object = mem.Object;
const Policy = @FieldType(mem.Data, "access_policy");
const callable = @import("operations.zig").callable;
const eq = @import("text.zig").eq;

pub fn install(vm: *VM, d8: V) Error!void {
    const api = try vm.object(.object, .ordinary);
    if (vm.options.expose_fast_api) try @import("fast_api.zig").install(vm, api);
    for ([_]mem.Name{
        "verifySourcePositions",     "installConditionalFeatures",           "createInterceptorObject",
        "createAccessCheckedObject", "createAccessCheckedInterceptorObject", "setAccessPolicy",
    }) |name| {
        const fn_value = try b.native(vm, .shell_test, name, 0, V.undef);
        _ = try constructible(vm, fn_value);
        try vm.put(api, name, fn_value);
    }
    try vm.put(d8, "test", api);
}

pub fn constructible(vm: *VM, fn_value: V) Error!V {
    const proto = try vm.object(.object, .ordinary);
    const obj = Object.from(fn_value);
    obj.data.native.constructible = true;
    try obj.put(vm.a, "prototype", .{ .value = proto, .enumerable = false, .configurable = false });
    try vm.builtin(proto, "constructor", fn_value);
    return proto;
}

fn policy(vm: *VM, v: V) Error!Policy {
    if (v.is(V.yes)) return .allow;
    if (v.is(V.no)) return .deny;
    if (v.isString()) {
        if (eq(v.bytes(), "same-context")) return .same_context;
        if (eq(v.bytes(), "security-token")) return .security_token;
    }
    return vm.fail(.err, "Invalid access policy: expected true, false, \"same-context\", or \"security-token\"");
}

pub fn denied(vm: *VM, obj: *const Object) bool {
    const owner = obj.realm orelse return true;
    return switch (obj.data.access_policy) {
        .allow, .unchecked => false,
        .deny => true,
        .same_context => owner != vm.realm,
        .security_token => owner != vm.realm and (!owner.allow_global_access or !vm.realm.allow_global_access),
    };
}

pub fn intercepted(vm: *VM, obj: *Object, key: mem.Name) Error!?mem.Descriptor {
    if (obj.itemSlice().len == 0 or @import("objects.zig").arrayIndex(key) != null or @import("objects.zig").private(key)) return null;
    const value = try vm.call(obj.itemSlice()[0], obj.valueOf(), &.{try vm.keyValue(key)});
    return .{ .value = value, .enumerable = false };
}

fn verify(vm: *VM, args: []const V) Error!V {
    if (args.len != 1 or !callable(args[0])) return vm.fail(.err, "Expected function as single argument.");
    const code = Object.from(args[0]).functionCode() orelse return vm.fail(.err, "Function has no BytecodeArray attached.");
    if (!code.activated and code.heat == 0) return vm.fail(.err, "Function has no BytecodeArray attached.");
    const source = if (code.owner) |p| p.script.source else code.source;
    for (0..code.insts.len) |pc| {
        const loc = code.positions.at(pc);
        if (loc.offset > source.len or loc.line == 0 or loc.column == 0 or
            (loc.offset < source.len and source[loc.offset] & 0xc0 == 0x80))
            return vm.fail(.err, "Invalid bytecode source position.");
    }
    return V.undef;
}

pub fn invoke(vm: *VM, name: mem.Name, args: []const V) Error!V {
    if (eq(name, "verifySourcePositions")) return verify(vm, args);
    // Conditional intrinsics are installed eagerly when a realm is created.
    if (eq(name, "installConditionalFeatures")) return V.undef;
    const first = b.arg(args, 0);
    const second = b.arg(args, 1);
    if (eq(name, "setAccessPolicy")) {
        if (!first.isObject() or args.len < 2) return vm.fail(.err, "Usage: d8.test.setAccessPolicy(object, policy)");
        const obj = Object.from(first);
        if (obj.data != .access_policy or obj.data.access_policy == .unchecked) return vm.fail(.err, "Object does not support access checks");
        obj.data.access_policy = try policy(vm, second);
        return V.undef;
    }
    const plain = eq(name, "createInterceptorObject");
    const checked = eq(name, "createAccessCheckedObject");
    if (plain and !callable(first)) return vm.fail(.err, "Usage: d8.test.createInterceptorObject(function)");
    if (checked and args.len == 0) return vm.fail(.err, "Usage: d8.test.createAccessCheckedObject(policy)");
    if (!plain and !checked and !callable(second)) return vm.fail(.err, "Usage: d8.test.createAccessCheckedInterceptorObject(policy, function)");
    const access: Policy = if (plain) .unchecked else try policy(vm, first);
    const proto = try constructible(vm, try b.native(vm, .shell_test, "", 0, V.undef));
    const v = try vm.heap.object(proto, .{ .access_policy = access });
    if (!checked) try Object.from(v).itemList().append(vm.heap.payloadAllocator(), if (plain) first else second);
    return v;
}
