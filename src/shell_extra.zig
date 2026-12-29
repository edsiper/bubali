//! Additional diagnostics for the optional d8-compatible host.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const val = @import("value.zig");
const V = val.Value;
const mem = @import("heap.zig");
const Object = mem.Object;
const Shell = @import("shell.zig").Shell;
const builtins = @import("builtins.zig");
const arg = builtins.arg;
const buffers = @import("buffers.zig");

fn namespace(vm: *VM, d8: V, key: mem.Name) Error!V {
    const obj = try vm.object(.object, .ordinary);
    try vm.put(d8, key, obj);
    return obj;
}

pub fn install(vm: *VM, d8: V) Error!void {
    const log = try namespace(vm, d8, "log");
    try Shell.method(vm, log, "getAndStop", 0, stopLog);
    const dom = try namespace(vm, d8, "dom");
    var parent = vm.proto(.object);
    for ([_]mem.Name{ "EventTarget", "", "", "", "Div" }, 0..) |name, i| {
        const ctor = try builtins.native(vm, .dom, name, 0, V.int(i));
        const proto = try vm.heap.object(parent, .ordinary);
        Object.from(ctor).data.native.constructible = true;
        try Object.from(ctor).put(vm.a, "prototype", .{ .value = proto, .enumerable = false, .configurable = false });
        if (i == 1) try Object.from(proto).put(vm.a, "nodeType", .{
            .accessor = true,
            .writable = false,
            .get = try builtins.native(vm, .dom, "", 0, V.undef),
        });
        try vm.builtin(proto, "constructor", ctor);
        if (name.len > 0) try vm.put(dom, name, ctor);
        parent = proto;
    }
    const debug = try namespace(vm, d8, "debugger");
    try Shell.method(vm, debug, "enable", 0, enable);
    try Shell.method(vm, debug, "disable", 0, disable);
    const wasm = try namespace(vm, d8, "wasm");
    try Shell.method(vm, wasm, "serializeModule", 0, serialize);
    try Shell.method(vm, wasm, "deserializeModule", 0, deserialize);
    const constants = try namespace(vm, d8, "constants");
    try vm.put(constants, "maxFixedArrayCapacity", V.int(1 << 27));
    try vm.put(constants, "maxFastArrayLength", V.int(1 << 25));
    try Shell.method(vm, d8, "terminateNow", 0, Shell.terminate);
    try Shell.method(vm, d8, "quit", 0, Shell.quit);
}

pub fn domCallback(vm: *VM, n: mem.Native, this: V, target: V) Error!V {
    if (n.data.is(V.undef)) {
        if (!this.isObject() or Object.from(this).data != .dom_node) return vm.typeError("Illegal invocation");
        return V.int(1);
    }
    if (target.is(V.undef)) return if (this.nullish()) vm.realm.global else @import("objects.zig").box(vm, this);
    return vm.heap.object(try vm.prototypeFrom(target, .object), if (n.data.asNum() == 0) .ordinary else .dom_node);
}

fn stopLog(vm: *VM, _: V, _: []const V) Error!V {
    return vm.fail(.err, "Only capturing from temporary files is supported.");
}

// In debugger mode use the frame-preserving baseline tier. Never turn on
// native code for an interpreter-only embedder or lose its previous setting.
fn enable(vm: *VM, _: V, _: []const V) Error!V {
    const shell = Shell.host(vm);
    if (shell.debug_previous == null) {
        shell.debug_previous = vm.options.jit;
        if (vm.options.jit != .off) vm.options.jit = .baseline;
    }
    return V.undef;
}

fn disable(vm: *VM, _: V, _: []const V) Error!V {
    const shell = Shell.host(vm);
    if (shell.debug_previous) |old| vm.options.jit = old;
    shell.debug_previous = null;
    return V.undef;
}

// Only portable Wasm bytes cross the shell. A deserializer always validates
// the wire format and compiles its own code for the local architecture.
fn serialize(vm: *VM, _: V, args: []const V) Error!V {
    const mod = arg(args, 0);
    if (!mod.isObject() or Object.from(mod).data != .wasm_module) return vm.typeError("Expected a WebAssembly.Module");
    const bytes = Object.from(mod).data.wasm_module.source;
    const buf = try buffers.alloc(vm, bytes.len, null, false);
    @memcpy(Object.from(buf).data.buffer.bytes, bytes);
    return buf;
}

fn deserialize(vm: *VM, _: V, args: []const V) Error!V {
    const wasm = @import("wasm.zig");
    const bytes = try wasm.sourceBytes(vm, arg(args, 0));
    if (args.len > 1) {
        const wire = try wasm.sourceBytes(vm, args[1]);
        if (!std.mem.eql(u8, bytes, wire)) return vm.fail(.err, "Module bytes do not match");
    }
    return @import("wasm/link.zig").compile(vm, bytes);
}

fn memoryRecord(vm: *VM, bytes: usize, additional: usize) Error!V {
    const record = try vm.object(.object, .ordinary);
    try vm.put(record, "jsMemoryEstimate", V.int(bytes));
    try vm.put(record, "jsMemoryRange", try vm.array(&.{ V.int(bytes), V.int(bytes +| additional) }));
    return record;
}

/// Estimate live managed storage by walking allocation headers. Strings and
/// lexical cells can be shared by multiple realms. Report their bytes as
/// uncertainty in the per-realm range instead of charging every realm.
pub fn measureMemory(vm: *VM, _: V, args: []const V) Error!V {
    const options = arg(args, 0);
    const detailed = options.isObject() and @import("operations.zig").truthy(try vm.get(options, "detailed"));
    var by_realm: std.AutoHashMapUnmanaged(*rt.Realm, usize) = .empty;
    var shared: usize = vm.stats.program_bytes;
    var total: usize = 0;
    var wasm_code: usize = 0;
    var wasm_metadata: usize = 0;
    for (vm.heap.members[0..vm.heap.live]) |h| {
        switch (h.kind) {
            .object => {
                const obj: *Object = @alignCast(@fieldParentPtr("header", h));
                var size = obj.allocationSize() +| obj.props.count() *| (@sizeOf(mem.Descriptor) + @sizeOf(mem.Name));
                if (obj.elementStorage() == .dynamic and !obj.isRecord()) size +|= obj.itemList().capacity *| @sizeOf(V);
                switch (obj.data) {
                    .buffer => |buf| size +|= buf.length(),
                    .wasm_module => |m| {
                        wasm_metadata +|= m.arena.queryCapacity();
                        for (m.functions) |func| if (func.native) |code| {
                            wasm_code +|= code.len;
                        };
                    },
                    else => {},
                }
                if (obj.realm) |owner| {
                    total +|= size;
                    if (detailed) {
                        const item = try by_realm.getOrPut(vm.temp(), owner);
                        if (!item.found_existing) item.value_ptr.* = 0;
                        item.value_ptr.* +|= size;
                    }
                } else shared +|= size;
            },
            .cell => shared +|= @sizeOf(val.Cell),
            .bigint => shared +|= @sizeOf(mem.BigInt),
            .string, .symbol, .substring => {
                const s: *val.String = @alignCast(@fieldParentPtr("header", h));
                shared +|= @sizeOf(val.String);
                if (h.kind != .substring and !s.isInline()) shared +|= s.data.len;
            },
            .literal => {},
        }
    }
    const result = try vm.object(.object, .ordinary);
    const unused = (vm.heap.members.len - vm.heap.live) * @sizeOf(*val.Header);
    try vm.put(result, "total", try memoryRecord(vm, total +| shared, unused));
    const wasm = try vm.object(.object, .ordinary);
    try vm.put(wasm, "code", V.int(wasm_code));
    try vm.put(wasm, "metadata", V.int(wasm_metadata));
    try vm.put(result, "WebAssembly", wasm);
    if (detailed) {
        try vm.put(result, "current", try memoryRecord(vm, by_realm.get(vm.realm) orelse 0, shared +| unused));
        const other = try vm.array(&.{});
        for (Shell.host(vm).realms.items) |ctx| {
            if (!ctx.active or ctx.realm == vm.realm or !ctx.realm.allow_global_access or !vm.realm.allow_global_access) continue;
            try Object.from(other).append(&vm.heap, try memoryRecord(vm, by_realm.get(ctx.realm) orelse 0, shared +| unused));
        }
        try vm.put(result, "other", other);
    }
    return @import("promises.zig").wrap(vm, result, false);
}
