//! Shadow realms share an engine and symbol registry, with distinct globals
//! and intrinsics. Objects cross the boundary only as fresh callable wrappers.
const std = @import("std");
const rt = @import("vm.zig");
const text = @import("text.zig");
const lexer = @import("lexer.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const V = @import("value.zig").Value;
const ops = @import("operations.zig");
const b = @import("builtins.zig");
const objects = @import("objects.zig");
const promises = @import("promises.zig");
const eq = @import("text.zig").eq;

pub fn install(vm: *VM) Error!void {
    const proto = vm.proto(.shadow_realm);
    try b.tagObject(vm, proto, "ShadowRealm");
    try b.methods(vm, proto, .shadow, &.{ .{ "evaluate", 1 }, .{ "importValue", 2 } });
}

pub fn construct(vm: *VM, target: V) Error!V {
    if (target.is(V.undef)) return vm.typeError("Constructor ShadowRealm requires 'new'");
    const proto = try vm.prototypeFrom(target, .shadow_realm);
    const realm = try vm.createRealm();
    realm.shadow = true;
    return vm.heap.object(proto, .{ .shadow_realm = realm });
}

fn dataString(object: V, key: Name, default: Name) Name {
    var current = object;
    var hops: u32 = 0;
    while (current.isObject() and hops < 64) : (hops += 1) {
        const obj = Object.from(current);
        if (obj.data == .proxy) break;
        if (obj.props.get(key)) |desc| {
            if (!desc.accessor and desc.value.isString()) return desc.value.bytes();
            break;
        }
        current = obj.proto;
    }
    return default;
}

// Diagnostics cannot invoke an arbitrary toString, a message accessor or
// any proxy traps. Formatting a real Error's captured stack is separate.
fn describe(vm: *VM, value: V) Error!Name {
    if (!value.isObject()) return vm.describe(value);
    const obj = Object.from(value);
    if (obj.data == .error_object) {
        const name = dataString(value, "name", "Error");
        const msg = dataString(value, "message", "");
        if (msg.len == 0) return name;
        if (name.len == 0) return msg;
        return std.mem.concat(vm.temp(), u8, &.{ name, ": ", msg });
    }
    if (obj.data == .array) return "[object Array]";
    return try objects.diagnosticKey(vm, value) orelse "[object Object]";
}

fn boundaryError(vm: *VM, label: Name, reason: V) Error!V {
    var copied = V.undef;
    const message = try std.mem.concat(vm.temp(), u8, &.{ label, " (", try describe(vm, reason), ")" });
    if (vm.options.dialect.d8 and reason.isObject() and Object.from(reason).data == .error_object) {
        copied = @import("error_stack.zig").forShadowRealm(vm, reason) catch |err| {
            if (err != error.Exception) return err;
            const thrown = promises.takeException(vm);
            return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Error stack getter threw in ShadowRealm (", try describe(vm, thrown), ")" }));
        };
        if (!copied.isString()) return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Error stack is not a string in ShadowRealm (", try describe(vm, copied), ")" }));
    }
    const err = vm.typeError(message);
    if (err == error.Exception and copied.isString()) {
        const obj = Object.from(vm.exception);
        obj.itemList().clearRetainingCapacity();
        try obj.itemList().append(vm.heap.payloadAllocator(), copied);
    }
    return err;
}

fn convertError(vm: *VM, label: Name, err: Error) Error!V {
    if (err != error.Exception) return err;
    return boundaryError(vm, label, promises.takeException(vm));
}

fn wrap(vm: *VM, realm: *rt.Realm, target: V) Error!V {
    if (!target.isObject()) return target;
    if (!ops.callable(target))
        return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ try describe(vm, target), " is not a function" }));
    return copyCallable(vm, realm, target) catch |err| return convertError(vm, "Cannot wrap target callable", err);
}

fn copyCallable(vm: *VM, realm: *rt.Realm, target: V) Error!V {
    const previous = vm.enterRealm(realm);
    defer _ = vm.enterRealm(previous);
    const result = try b.native(vm, .wrapped, "", 0, target);
    var length: f64 = 0;
    if (try objects.own(vm, target, "length") != null) {
        const len = try vm.get(target, "length");
        if (len.isNumber()) length = @max(0, ops.integer(len.asNum()));
    }
    const name = try objects.callableName(vm, target, false);
    Object.from(result).remember();
    var desc = Object.from(result).props.get("length").?;
    desc.value = V.num(length);
    _ = Object.from(result).props.replace("length", desc);
    try Object.from(result).put(vm.a, "name", name);
    return result;
}

pub fn call(vm: *VM, target: V, this: V, args: []const V) Error!V {
    const realm = vm.callbackRealm(target) orelse return @import("proxy.zig").revoked(vm, "apply");
    const argv = try vm.temp().alloc(V, args.len);
    for (args, argv) |arg, *slot| slot.* = try wrap(vm, realm, arg);
    const receiver = try wrap(vm, realm, this);
    const result = vm.call(target, receiver, argv) catch |err| return convertError(vm, "WrappedFunction threw", err);
    return wrap(vm, vm.realm, result);
}

fn syntaxMessage(vm: *VM, input: V) Error!Name {
    const message = vm.diagnostic.message;
    if (!vm.options.dialect.d8 or !eq(message, "Expected expression")) return message;
    const source = try text.wtf8(vm.temp(), input.bytes());
    var diagnostic = lexer.Diagnostic{};
    var scan = lexer.Lexer{ .a = vm.temp(), .src = source, .diag = &diagnostic, .i = @min(source.len, vm.diagnostic.loc.offset) };
    const token = scan.next() catch |err| switch (err) {
        error.SyntaxError => return message,
        else => return err,
    };
    if (token.tag == .eof) return "Unexpected end of input";
    return std.mem.concat(vm.temp(), u8, &.{ "Unexpected token '", try text.fromUtf8(vm.temp(), token.value), "'" });
}

fn evaluate(vm: *VM, realm: *rt.Realm, input: V) Error!V {
    const prev = vm.enterRealm(realm);
    defer _ = vm.enterRealm(prev);
    return @import("execution.zig").shadowEval(vm, input);
}

pub fn invoke(vm: *VM, n: mem.Native, this: V, args: []const V) Error!V {
    const first = b.arg(args, 0);
    if (eq(n.name, "fail")) return boundaryError(vm, "Cannot import in ShadowRealm", first);
    if (eq(n.name, "imported")) {
        const request = Object.from(n.data).itemSlice();
        const key = request[1].bytes();
        if (!first.isObject() or !try objects.has(vm, first, key))
            return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "The requested module '", request[0].bytes(), "' does not provide an export named '", key, "'" }));
        const value = vm.get(first, key) catch |err| return convertError(vm, "Cannot import in ShadowRealm", err);
        return wrap(vm, vm.realm, value);
    }
    if (!this.isObject() or Object.from(this).data != .shadow_realm)
        return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Method ShadowRealm.prototype.", n.name, " called on incompatible receiver ", try describe(vm, this) }));
    const realm = Object.from(this).data.shadow_realm;
    if (eq(n.name, "evaluate")) {
        if (!first.isString()) return vm.typeError("Invalid value used as source text");
        const result = evaluate(vm, realm, first) catch |err| {
            if (err == error.SyntaxError) return vm.fail(.syntax_error, try syntaxMessage(vm, first));
            return convertError(vm, "ShadowRealm evaluate threw", err);
        };
        return wrap(vm, vm.realm, result);
    }
    const spec = try vm.str(try vm.string(first));
    const name = b.arg(args, 1);
    if (!name.isString()) return vm.typeError("Export name must be a string");
    const filename = if (vm.frame) |f| f.code.filename else vm.filename;
    const input = blk: {
        const previous = vm.enterRealm(realm);
        defer _ = vm.enterRealm(previous);
        break :blk try @import("modules.zig").dynamic(vm, filename, spec, V.undef, .evaluation);
    };
    const output = try promises.pending(vm);
    const ok = try b.native(vm, .shadow, "imported", 1, try vm.array(&.{ spec, name }));
    const fail = try b.native(vm, .shadow, "fail", 1, V.undef);
    try promises.then(vm, input, ok, fail, output);
    return output;
}
