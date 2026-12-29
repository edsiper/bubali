//! Bounded stack snapshots. Capturing a stack never invokes JavaScript.
//! The optional formatter receives CallSite objects the first time a stack
//! is read. All retained values live in slots traced by the object heap.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const V = @import("value.zig").Value;
const b = @import("builtins.zig");
const objects = @import("objects.zig");
const ops = @import("operations.zig");
const text = @import("text.zig");
const eq = text.eq;
const promises = @import("promises.zig");
const Wasm = @import("wasm/run.zig");
const Loc = @import("lexer.zig").Loc;

/// Keep the origin text in the new script's arena. The creating function
/// and its script can become unreachable before the generated code runs.
pub fn evalOrigin(vm: *VM, a: std.mem.Allocator) Error!Name {
    const f = vm.frame orelse return "eval at <anonymous>";
    const script = f.code.kind == .script or f.code.kind == .module;
    const name = if (script or f.code.name.len == 0) "<anonymous>" else f.code.name;
    const loc = try position(f);
    const source = if (f.code.owner) |u| u.script.url else "";
    if (source.len == 0) {
        if (f.code.owner) |u| if (u.script.origin) |parent| {
            return std.fmt.allocPrint(a, "eval at {s} ({s})", .{ name, parent });
        };
    }
    const file = if (source.len != 0) source else try text.fromUtf8(vm.temp(), f.code.filename);
    return std.fmt.allocPrint(a, "eval at {s} ({s}:{d}:{d})", .{ name, file, loc.line, loc.column });
}

fn position(f: *rt.Frame) Error!Loc {
    const loc = f.code.positions.at(f.pc);
    const unit = f.code.owner orelse return loc;
    return unit.script.location(unit.arena.allocator(), loc.offset);
}

fn isFunction(d: mem.Descriptor, fn_value: V) bool {
    return if (d.accessor) d.get.is(fn_value) or d.set.is(fn_value) else d.value.is(fn_value);
}

fn identifier(name: Name) bool {
    const Lexer = @import("lexer.zig").Lexer;
    if (name.len == 0) return false;
    var i: usize = 0;
    if (!Lexer.idStart(text.codePoint(name, &i))) return false;
    while (i < name.len) if (!Lexer.idContinue(text.codePoint(name, &i))) return false;
    return true;
}

fn methodName(receiver: V, fn_value: V, name: Name) ?Name {
    if (!fn_value.isObject()) return null;
    var object = receiver;
    var match: ?Name = null;
    var depth: usize = 0;
    while (object.isObject() and depth < 64) : (depth += 1) {
        const obj = Object.from(object);
        if (obj.data == .proxy) break;
        if (name.len != 0) if (obj.props.get(name)) |d| {
            if (isFunction(d, fn_value)) return name;
        };
        // Do not search a large dictionary just to infer an alias.
        if (obj.props.count() <= 4096) for (obj.props.keys(), 0..) |key, i| {
            const d = obj.props.at(i);
            if (objects.private(key) or !d.symbol.is(V.undef) or !isFunction(d, fn_value)) continue;
            if (match != null) return null;
            match = key;
        };
        object = obj.proto;
    }
    return match;
}

fn descriptor(vm: *VM, holder: V) Error!mem.Descriptor {
    return .{
        .accessor = true,
        .enumerable = false,
        .writable = false,
        .get = try b.native(vm, .error_object, "get stack", 0, holder),
        .set = try b.native(vm, .error_object, "set stack", 1, holder),
    };
}
fn ownStack(realm: *rt.Realm) mem.Descriptor {
    return .{ .accessor = true, .enumerable = false, .writable = false, .get = realm.stack_accessors[0], .set = realm.stack_accessors[1] };
}

pub fn create(vm: *VM, prototype: V) Error!V {
    const err = try vm.heap.object(prototype, .error_object);
    if (vm.options.dialect.d8) try Object.from(err).put(vm.a, "stack", ownStack(vm.realm));
    return err;
}

pub fn install(vm: *VM) Error!void {
    const d = try descriptor(vm, V.undef);
    if (vm.options.dialect.d8) {
        vm.realm.stack_accessors = .{ d.get, d.set };
        for (vm.realm.stack_accessors) |accessor| {
            try Object.from(accessor).put(vm.a, "name", .{ .value = try vm.str(""), .writable = false, .enumerable = false });
        }
    } else try Object.from(vm.proto(.err)).put(vm.a, "stack", d);
    const ctor = try vm.get(vm.realm.global, "Error");
    vm.realm.error_ctor = ctor;
    try vm.put(ctor, "stackTraceLimit", V.int(10));
    try vm.builtin(ctor, "captureStackTrace", try b.native(vm, .error_object, "captureStackTrace", 2, V.undef));
}

fn proto(vm: *VM) Error!V {
    if (vm.proto(.callsite).isObject()) return vm.proto(.callsite);
    const p = try vm.object(.object, .ordinary);
    for ([_]Name{
        "getThis",                "getTypeName",              "getFunction",   "getFunctionName",          "getMethodName", "getFileName",
        "getLineNumber",          "getColumnNumber",          "getPosition",   "getScriptNameOrSourceURL", "getEvalOrigin", "getPromiseIndex",
        "isToplevel",             "isEval",                   "isNative",      "isConstructor",            "isAsync",       "isPromiseAll",
        "getEnclosingLineNumber", "getEnclosingColumnNumber", "getScriptHash", "toString",
    }) |method_name| try vm.builtin(p, method_name, try b.native(vm, .callsite, method_name, 0, V.undef));
    if (vm.options.dialect.d8) {
        const ctor = try b.native(vm, .callsite, "CallSite", 0, V.undef);
        try vm.builtin(p, "constructor", ctor);
        try vm.builtin(ctor, "prototype", p);
    }
    vm.setProto(.callsite, p);
    return p;
}

pub const Site = struct {
    name: V = V.nil,
    file: V = V.nil,
    url: V = V.undef,
    origin: V = V.undef,
    hash: V = V.undef,
    enclosing_line: V = V.nil,
    enclosing_column: V = V.nil,
    method_name: V = V.nil,
    receiver_type: V = V.nil,
    promise_index: V = V.nil,
    line: V = V.nil,
    column: V = V.nil,
    position: V = V.nil,
    display: V = V.undef,
    receiver: V = V.undef,
    callee: V = V.undef,
    flags: V = V.zero,
    const fields = @typeInfo(Site).@"struct".field_names;
    pub const width = fields.len;
    const FrameFlags = packed struct(u8) {
        top: bool = false,
        constructor: bool = false,
        asynchronous: bool = false,
        eval: bool = false,
        promise_all: bool = false,
        blocked_receiver: bool = false,
        blocked_function: bool = false,
        padding: u1 = 0,
    };
    fn store(site: Site, vm: *VM, obj: *Object) Error!void {
        try obj.itemList().ensureUnusedCapacity(vm.heap.payloadAllocator(), width);
        inline for (fields) |key| obj.itemList().appendAssumeCapacity(@field(site, key));
    }
    fn load(values: []const V) Site {
        var site: Site = undefined;
        inline for (fields, 0..) |key, i| @field(site, key) = values[i];
        return site;
    }

    pub fn validSlots(values: []const V) bool {
        if (values.len != width) return false;
        const flags = load(values).flags;
        return flags.isSmallInteger() and flags.asNum() >= 0 and flags.asNum() <= 127;
    }
};

pub fn method(vm: *VM, key: Name, this: V) Error!V {
    if (eq(key, "CallSite")) return vm.typeError("CallSite cannot be constructed");
    if (!this.isObject() or Object.from(this).data != .callsite) return vm.typeError("Expected CallSite receiver");
    const site = Site.load(Object.from(this).itemSlice());
    const flags: Site.FrameFlags = @bitCast(@as(u8, @intFromFloat(site.flags.asNum())));
    if (eq(key, "toString")) return site.display;
    if (eq(key, "getFunctionName")) return site.name;
    if ((flags.blocked_function and eq(key, "getFunction")) or (flags.blocked_receiver and eq(key, "getThis")))
        return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "CallSite method ", key, " cannot access objects across ShadowRealm boundary" }));
    if (eq(key, "getFunction")) return site.callee;
    if (eq(key, "getThis")) return site.receiver;
    if (eq(key, "getFileName")) return site.file;
    if (eq(key, "getScriptNameOrSourceURL")) return if (site.url.is(V.undef)) site.file else site.url;
    if (eq(key, "getEnclosingLineNumber")) return site.enclosing_line;
    if (eq(key, "getEnclosingColumnNumber")) return site.enclosing_column;
    if (eq(key, "getScriptHash")) return if (site.hash.is(V.undef)) vm.str("") else site.hash;
    if (eq(key, "getLineNumber")) return site.line;
    if (eq(key, "getColumnNumber")) return site.column;
    if (eq(key, "getPosition")) return site.position;
    if (eq(key, "getMethodName")) return site.method_name;
    if (eq(key, "getTypeName")) return site.receiver_type;
    if (eq(key, "getEvalOrigin")) return site.origin;
    if (eq(key, "isConstructor")) return V.boolean(flags.constructor);
    if (eq(key, "isToplevel")) return V.boolean(flags.top);
    if (eq(key, "isEval")) return V.boolean(flags.eval);
    if (eq(key, "isAsync")) return V.boolean(flags.asynchronous);
    if (eq(key, "isPromiseAll")) return V.boolean(flags.promise_all);
    if (eq(key, "getPromiseIndex")) return site.promise_index;
    if (eq(key, "isNative")) return V.no;
    return V.nil;
}

fn shared(a: *rt.Realm, b_realm: *rt.Realm) bool {
    return a == b_realm or (a.allow_global_access and b_realm.allow_global_access);
}

const Capture = struct {
    vm: *VM,
    obj: ?*Object,
    bytes: std.ArrayList(u8) = .empty,
    sample: ?*std.ArrayList(Site) = null,
    left: usize,
    skip: V = V.undef,
    strict: bool = false,

    fn add(c: *Capture, site: Site) Error!void {
        if (c.left == 0 or !c.skip.is(V.undef)) return;
        c.left -= 1;
        const a = c.vm.temp();
        if (c.sample) |sites| return sites.append(a, site);
        try c.bytes.appendSlice(a, "\n    at ");
        try c.bytes.appendSlice(a, site.display.bytes());
        if (c.obj) |obj| try site.store(c.vm, obj);
    }
    fn wasm(c: *Capture, run: *Wasm) Error!void {
        if (!c.skip.is(V.undef)) return;
        const vm = c.vm;
        var i = run.stack.frames.items.len;
        while (i > 0 and c.left > 0) {
            i -= 1;
            const f = run.stack.frames.items[i];
            const index = f.f.index;
            const pc = f.pc -| 1;
            const offset = if (pc < f.f.offsets.len) f.f.offsets[pc] else 0;
            const name = if (f.f.name) |n| try vm.utf8String(n) else V.nil;
            const id = @import("wasm/names.zig").scriptId(f.inst.m);
            const url = try std.fmt.allocPrint(vm.temp(), "wasm://wasm/{x:0>8}", .{id});
            const location = try std.fmt.allocPrint(vm.temp(), "{s}:wasm-function[{d}]:0x{x}", .{ url, index, offset });
            const display = if (name.isString()) try std.mem.concat(vm.temp(), u8, &.{ name.bytes(), " (", location, ")" }) else location;
            try c.add(.{ .name = name, .file = try vm.str(url), .line = V.int(index + 1), .column = V.int(offset + 1), .position = V.int(offset), .display = try vm.str(display) });
        }
    }
    fn builtin(c: *Capture, native: *const rt.NativeFrame) Error!void {
        if (c.left == 0 or !c.skip.is(V.undef)) return;
        const n = native.native;
        // Error construction captures after converting the message. If a
        // conversion itself threw, its JS activation precedes the constructor.
        if (n.family == .constructor and c.obj != null and c.obj.?.itemSlice().len == 2 and std.mem.endsWith(u8, n.name, "Error")) return;
        const vm = c.vm;
        if (n.family == .host or n.family == .console or n.family == .number_static) {
            // Host callbacks receive the global object on a bare call.
            // Alias lookup must never invoke a getter or proxy.
            const host = n.family == .host or (n.family == .console and @import("console.zig").hostOutput(n.name));
            const receiver = if (host and native.receiver.nullish()) vm.realm.global else native.receiver;
            const top = !native.construct and (receiver.nullish() or receiver.is(vm.realm.global));
            const class = if (top or native.construct) "" else if (ops.callable(receiver)) blk: {
                const desc = Object.from(receiver).props.get("name") orelse break :blk "Function";
                break :blk if (!desc.accessor and desc.value.isString() and desc.value.bytes().len != 0) desc.value.bytes() else "Function";
            } else objects.diagnosticClass(receiver);
            const key = if (native.construct) null else methodName(receiver, native.callee, n.name);
            var prefix = if (native.construct) try std.mem.concat(vm.temp(), u8, &.{ "new ", n.name }) else n.name;
            if (class.len != 0) prefix = try std.mem.concat(vm.temp(), u8, &.{ class, ".", n.name });
            if (key) |alias| if (!eq(alias, n.name)) {
                prefix = try std.mem.concat(vm.temp(), u8, &.{ prefix, " [as ", alias, "]" });
            };
            const flags = Site.FrameFlags{ .top = top, .constructor = native.construct };
            try c.add(.{
                .name = try vm.str(n.name),
                .position = V.zero,
                .display = try vm.str(try std.mem.concat(vm.temp(), u8, &.{ prefix, " (<anonymous>)" })),
                .method_name = if (key) |alias| try vm.str(alias) else V.nil,
                .receiver_type = if (class.len > 0) try vm.str(class) else V.nil,
                .flags = V.int(@as(u8, @bitCast(flags))),
            });
            c.strict = true;
            if (native.console) |console| try c.builtin(console);
            return;
        }
        const class: Name = switch (n.family) {
            .json => "JSON",
            .reflect => "Reflect",
            .math => "Math",
            .number => "Number",
            .object_static => "Object",
            .string_static => "String",
            .iterator, .iterator_helper => "Iterator",
            .resource => objects.diagnosticClass(native.receiver),
            .date_static => "Date",
            .bigint_static => "BigInt",
            .symbol_static => "Symbol",
            .shadow => "ShadowRealm",
            .promise => "Promise",
            .array, .array_static => "Array",
            .typed_array => "TypedArray",
            .data_view => if (eq(n.name, "get byteLength")) "get DataView.prototype" else if (eq(n.name, "get byteOffset")) "" else "DataView.prototype",
            .collection => if (text.eq(n.name, "add")) "Set" else "Map",
            .global, .constructor, .typed_ctor, .buffer_ctor => "",
            else => return,
        };
        const key = if (n.family == .data_view and eq(n.name, "get byteLength")) n.name[4..] else n.name;
        const display = try std.mem.concat(vm.temp(), u8, &.{ if (native.construct) "new " else "", class, if (class.len != 0) "." else "", key, " (<anonymous>)" });
        const name = try vm.str(n.name);
        const flags = Site.FrameFlags{ .top = class.len == 0, .constructor = native.construct };
        try c.add(.{
            .name = name,
            .position = V.zero,
            .display = try vm.str(display),
            .method_name = if (class.len > 0) name else V.nil,
            .receiver_type = if (class.len > 0) try vm.str(class) else V.nil,
            .flags = V.int(@as(u8, @bitCast(flags))),
        });
        c.strict = true;
        if (native.console) |console| try c.builtin(console);
    }

    fn js(c: *Capture, f: *rt.Frame, asynchronous: bool) Error!void {
        const vm = c.vm;
        const a = vm.temp();
        const code = f.code;
        if (!c.skip.is(V.undef)) {
            if (f.callee.is(c.skip)) c.skip = V.undef;
            return;
        }
        // d8 skips empty default constructors reached by super(). The
        // outermost new expression and constructors installing fields
        // or private brands still have observable frames.
        if (vm.options.dialect.d8 and c.sample == null and code.kind == .derived and code.default_ctor and
            f.callee.isObject() and Object.from(f.callee).itemSlice().len == 0)
        {
            if (f.parent) |parent| {
                if ((parent.code.kind == .derived and parent.code.default_ctor and parent.registers[1].is(V.empty)) or
                    (parent.pc < parent.code.insts.len and parent.code.insts[parent.pc].op == .call_super)) return;
            }
        }
        // A restricted realm cannot disclose its functions or receivers
        // to the object receiving a captured trace.
        // A script frame has no callee. Its receiver is the global that
        // started it, even if a later call entered another realm.
        const home = if (f.callee.isObject()) f.callee else if (code.kind == .script) f.registers[1] else V.undef;
        const owner = if (home.isObject()) Object.from(home).realm orelse vm.realm else vm.realm;
        const destination = if (c.obj) |obj| obj.realm orelse vm.realm else vm.realm;
        // Keep locations and names for diagnostics, while removing all
        // live references to a caller on the other side of a shadow realm.
        const shadow_boundary = owner != destination and (owner.shadow or destination.shadow);
        if (vm.options.dialect.d8 and !shared(owner, vm.realm)) return;
        if (vm.options.dialect.d8 and !shared(owner, destination)) {
            try c.add(.{ .display = try vm.str("") });
            return;
        }
        if (f.callback) |native| try c.builtin(native);
        if (c.left == 0) return;
        const script = code.kind == .script or code.kind == .module;
        const loc = try position(f);
        var enclosing = Loc{};
        var hash: V = V.undef;
        var origin: ?Name = null;
        var dynamic = false;
        var url: Name = "";
        if (code.owner) |unit| {
            const info = &unit.script;
            origin = info.origin;
            url = info.url;
            const start = info.offsetOf(if (vm.options.dialect.d8 and code.tables().constructor_source.len != 0) code.tables().constructor_source else code.source);
            enclosing = try info.location(unit.arena.allocator(), start);
            dynamic = info.dynamic and start == 0;
            if (c.obj != null) {
                if (unit.script_hash.is(V.undef)) unit.script_hash = try vm.str(try info.checksum(unit.arena.allocator()));
                hash = unit.script_hash;
            }
        }
        const filename = try text.fromUtf8(a, code.filename);
        const label = if (url.len != 0) url else if (origin) |creator|
            try std.mem.concat(a, u8, &.{ creator, ", <anonymous>" })
        else
            filename;
        const location = try std.fmt.allocPrint(a, "{s}:{d}:{d}", .{ label, loc.line, loc.column });
        var name = if (script or code.name.len == 0) V.nil else try vm.str(code.name);
        if (!script and f.callee.isObject()) {
            // A renamed function uses its current own data property.
            // Accessors must not execute while capturing the stack.
            if (Object.from(f.callee).props.get("name")) |d| {
                if (!d.accessor and d.value.isString()) name = if (d.value.bytes().len > 0) d.value else V.nil;
            }
        }
        const inferred = name.is(V.nil) and code.tables().debug_name.len != 0;
        if (inferred) name = try vm.str(code.tables().debug_name);
        if (origin != null and (script or dynamic)) name = try vm.str("eval");
        const receiver = f.registers[1];
        const init = code.field_init and vm.options.dialect.d8;
        if (init) name = try vm.str(if (ops.callable(receiver)) "<static_initializer>" else "<instance_members_initializer>");
        c.strict = c.strict or code.strict;
        const flags = Site.FrameFlags{
            .top = script or receiver.nullish() or receiver.is(owner.global) or (vm.options.dialect.d8 and receiver.is(V.empty)),
            .constructor = code.kind == .constructor or code.kind == .derived or (code.regs > 2 and !f.registers[2].is(V.undef) and code.kind != .arrow),
            .eval = origin != null,
            .asynchronous = asynchronous,
            .blocked_function = shadow_boundary and !c.strict and !script,
            .blocked_receiver = shadow_boundary and !c.strict and receiver.isObject(),
        };
        const id = if (name.isString()) name.bytes() else "";
        const alias = if (script or init or flags.constructor) null else methodName(receiver, f.callee, id);
        const class = if (flags.top or flags.constructor or init or receiver.is(V.empty)) "" else if (vm.options.dialect.d8 and ops.callable(receiver) and Object.from(receiver).functionCode() != null) blk: {
            const fn_name = Object.from(receiver).functionCode().?.name;
            break :blk if (fn_name.len != 0) fn_name else "Function";
        } else objects.diagnosticClass(receiver);
        var prefix: Name = id;
        if (flags.constructor) {
            prefix = try std.mem.concat(a, u8, &.{ "new ", if (id.len != 0) id else "<anonymous>" });
        } else if (class.len != 0 and !inferred and (!vm.options.dialect.d8 or id.len == 0 or (identifier(id) and !eq(id, class)))) {
            const fn_label = if (id.len != 0) id else alias orelse "<anonymous>";
            prefix = if (std.mem.startsWith(u8, fn_label, class) and fn_label.len > class.len and fn_label[class.len] == '.') fn_label else try std.mem.concat(a, u8, &.{ class, ".", fn_label });
            if (alias) |key| {
                if (!eq(key, fn_label)) prefix = try std.mem.concat(a, u8, &.{ prefix, " [as ", key, "]" });
            }
        }
        const desc = if (prefix.len != 0) try std.mem.concat(a, u8, &.{ prefix, " (", location, ")" }) else location;
        const display = if (asynchronous) try std.mem.concat(a, u8, &.{ "async ", desc }) else desc;
        try c.add(.{
            .name = name,
            .method_name = if (alias) |key| try vm.str(key) else V.nil,
            .receiver_type = if (class.len != 0) try vm.str(class) else V.nil,
            .file = if (origin != null) V.undef else try vm.str(filename),
            .url = if (url.len != 0) try vm.str(url) else V.undef,
            .origin = if (origin) |creator| try vm.str(if (url.len != 0) url else creator) else V.undef,
            .hash = hash,
            .enclosing_line = V.int(enclosing.line),
            .enclosing_column = V.int(enclosing.column),
            .display = try vm.str(display),
            .line = V.int(loc.line),
            .column = V.int(loc.column),
            .position = V.int(loc.offset),
            .flags = V.int(@as(u8, @bitCast(flags))),
            .callee = if (shadow_boundary or c.strict or script) V.undef else f.callee,
            .receiver = if (shadow_boundary or c.strict or receiver.is(V.empty)) V.undef else receiver,
        });
    }
    fn frames(c: *Capture) Error!void {
        var f = c.vm.frame;
        var run = c.vm.wasm_run;
        while (c.left > 0) {
            // At each JS boundary, include Wasm activations in call order.
            if (run) |r| if (r.caller == f) {
                if (r.callback) |native| try c.builtin(native);
                try c.wasm(r);
                run = r.parent;
                continue;
            };
            const current = f orelse break;
            try c.js(current, false);
            f = current.parent;
        }
        if (c.vm.options.async_stack_traces and c.sample == null and c.left != 0 and c.skip.is(V.undef)) try c.asyncFrames();
    }

    fn asyncFrames(c: *Capture) Error!void {
        var promise = promises.traceStart(c.vm);
        // A chain can contain arbitrary then calls between await points.
        // Bound the walk even if resolutions form a cycle.
        var remaining: usize = 4096;
        while (c.left > 0 and remaining > 0) : (remaining -= 1) {
            const parent = promises.traceParent(promise) orelse break;
            if (parent.suspension) |g| {
                var frame = rt.Frame{
                    .vm = c.vm,
                    .parent = null,
                    .callee = g.callee,
                    .code = Object.from(g.callee).data.function.code,
                    .registers = g.registers.ptr,
                    .args = g.args,
                    .pc = g.pc - 1,
                };
                try c.js(&frame, true);
            } else if (parent.combinator.isObject()) {
                const vm = c.vm;
                const name = Object.from(parent.combinator).data.native.name;
                const label = try vm.str(name);
                const display = try std.fmt.allocPrint(vm.temp(), "async Promise.{s} (index {d})", .{ name, @as(u32, @intFromFloat(parent.index.asNum())) });
                const flags = Site.FrameFlags{ .asynchronous = true, .promise_all = eq(name, "all") };
                try c.add(.{
                    .display = try vm.str(display),
                    .name = label,
                    .method_name = label,
                    .receiver_type = try vm.str("Promise"),
                    .promise_index = parent.index,
                    .position = parent.index,
                    .flags = V.int(@as(u8, @bitCast(flags))),
                    .receiver = if (c.strict) V.undef else parent.receiver,
                    .callee = if (c.strict) V.undef else parent.combinator,
                });
            }
            if (parent.promise.is(promise)) break;
            promise = parent.promise;
        }
    }
};

fn stackLimit(vm: *VM) ?usize {
    const ctor = vm.realm.error_ctor;
    if (!ctor.isObject()) return 10;
    const desc = Object.from(ctor).props.get("stackTraceLimit") orelse return null;
    if (desc.accessor or !desc.value.isNumber()) return null;
    const n = desc.value.asNum();
    if (!(n > 0)) return 0;
    return @intFromFloat(@min(4096, n));
}
fn snapshot(vm: *VM, holder: V, name: Name, skip: V) Error!void {
    const obj = Object.from(holder);
    const a = vm.temp();
    const depth = stackLimit(vm);
    if (depth == null and vm.options.dialect.d8) return;
    var c = Capture{ .vm = vm, .obj = obj, .left = depth orelse 0, .skip = skip };
    // A pending formatting marker distinguishes an empty trace from
    // a trace previously reduced to a single cached value.
    try obj.itemList().appendSlice(vm.heap.payloadAllocator(), &.{ V.undef, V.int(name.len) });
    try c.bytes.appendSlice(a, name);
    if (obj.props.get("message")) |desc| {
        if (desc.value.isString() and desc.value.bytes().len > 0) {
            try c.bytes.appendSlice(a, ": ");
            try c.bytes.appendSlice(a, desc.value.bytes());
        }
    }
    try c.frames();
    obj.itemSlice()[0] = try vm.str(c.bytes.items);
}
/// A distinct, ordinary new.target acts as the constructor to skip in
/// the shell. Reflect.construct can supply a function absent from the
/// stack, in which case the trace is empty. Bound and proxy targets
/// remain transparent to frame selection.
pub fn constructed(vm: *VM, value: V, name: Name, callee: V, target: V) Error!void {
    if (vm.options.dialect.d8 and target.isObject() and !target.is(callee)) {
        switch (Object.from(target).data) {
            .function, .native => return snapshot(vm, value, name, target),
            else => {},
        }
    }
    return snapshot(vm, value, name, V.undef);
}

pub fn capture(vm: *VM, value: V, name: Name) Error!void {
    try snapshot(vm, value, name, V.undef);
}
/// CPU samples include live activations only. The caller must copy any
/// text it retains before the next VM safepoint.
pub fn profile(vm: *VM) Error![]const Site {
    var sites: std.ArrayList(Site) = .empty;
    var c = Capture{ .vm = vm, .obj = null, .sample = &sites, .left = 1024 };
    try c.frames();
    return sites.items;
}

pub fn trace(vm: *VM) Error!Name {
    var c = Capture{ .vm = vm, .obj = null, .left = stackLimit(vm) orelse 0 };
    try c.bytes.appendSlice(vm.temp(), "Trace");
    try c.frames();
    return c.bytes.items;
}
pub fn captureOn(vm: *VM, target: V, skip: V) Error!V {
    if (!target.isObject()) return vm.typeError("Invalid stack trace target");
    const obj = Object.from(target);
    const realm = if (vm.options.dialect.d8) obj.realm orelse vm.realm else vm.realm;
    const holder = try vm.heap.object(realm.proto(.err), .error_object);
    Object.from(holder).realm = realm;
    if (obj.props.get("message")) |d| if (!d.accessor and d.value.isString()) try vm.builtin(holder, "message", d.value);
    const name = if (obj.props.get("name")) |d| if (!d.accessor and d.value.isString()) d.value.bytes() else "Error" else "Error";
    try snapshot(vm, holder, name, if (ops.callable(skip)) skip else V.undef);
    if (vm.options.dialect.d8) {
        // Shared accessors use the receiver as the key. Ephemeron marking
        // keeps captured frames alive exactly as long as their target.
        if (vm.stack_targets.is(V.undef)) vm.stack_targets = try vm.heap.object(V.nil, .{ .weak_map = .empty });
        _ = try objects.define(vm, target, "stack", ownStack(realm), true);
        try @import("collections.zig").insert(vm, Object.from(vm.stack_targets), target, holder);
    } else _ = try objects.define(vm, target, "stack", try descriptor(vm, holder), true);
    return V.undef;
}

pub const Origin = struct { file: V = V.undef, line: V = V.zero, column: V = V.zero };

/// Look at the original capture, without evaluating prepareStackTrace or
/// invoking getters on a user-provided exception.
pub fn exceptionOrigin(value: V) Origin {
    if (!value.isObject()) return .{};
    const obj = Object.from(value);
    if (obj.data != .error_object or obj.itemSlice().len < 2 + Site.width) return .{};
    const first = Site.load(obj.itemSlice()[2..][0..Site.width]);
    if (!first.file.isString() or !first.line.isNumber() or !first.column.isNumber()) return .{};
    return .{ .file = first.file, .line = first.line, .column = first.column };
}

pub fn stack(value: V) V {
    if (!value.isObject()) return V.undef;
    const obj = Object.from(value);
    if (obj.data != .error_object or obj.itemSlice().len == 0) return V.undef;
    return obj.itemSlice()[0];
}
fn formatName(vm: *VM, receiver: V, raw: V, length: usize) Error!V {
    const n = try vm.get(receiver, "name");
    const name = if (n.is(V.undef)) "Error" else try vm.string(n);
    const bytes = raw.bytes();
    if (eq(name, bytes[0..length])) return raw;
    const suffix = bytes[length..];
    if (name.len == 0) return vm.str(if (std.mem.startsWith(u8, suffix, ": ")) suffix[2..] else suffix);
    return vm.str(try std.mem.concat(vm.temp(), u8, &.{ name, suffix }));
}

/// A realm boundary may copy formatted text, never the captured CallSite
/// array. Invoke the original realm's formatter with its own intrinsics.
pub fn forShadowRealm(vm: *VM, value: V) Error!V {
    const owner = Object.from(value).realm orelse vm.realm;
    const previous = vm.enterRealm(owner);
    defer _ = vm.enterRealm(previous);
    return formatted(vm, value, value);
}

fn formatted(vm: *VM, holder: V, receiver: V) Error!V {
    const raw = stack(holder);
    const obj = Object.from(holder);
    if (vm.formatting_stack or obj.data != .error_object or obj.itemSlice().len <= 1) return raw;
    vm.formatting_stack = true;
    defer vm.formatting_stack = false;
    const ctor = (obj.realm orelse vm.realm).error_ctor;
    const hook = try vm.get(ctor, "prepareStackTrace");
    if (obj.itemSlice().len <= 1) return stack(holder);
    var result = raw;
    if (ops.callable(hook)) {
        const values = try vm.temp().alloc(V, (obj.itemSlice().len - 2) / Site.width);
        for (values, 0..) |*item, i| {
            item.* = try vm.heap.object(try proto(vm), .callsite);
            try Object.from(item.*).itemList().appendSlice(vm.heap.payloadAllocator(), obj.itemSlice()[2 + i * Site.width ..][0..Site.width]);
        }
        result = try vm.call(hook, ctor, &.{ receiver, try vm.array(values) });
    } else if (vm.options.dialect.d8 and obj.itemSlice().len > 1 and raw.isString()) {
        // Only name is looked up lazily. Preserve the message from the
        // original capture even if the getter modifies or deletes stack.
        const length: usize = @intFromFloat(obj.itemSlice()[1].asNum());
        result = formatName(vm, receiver, raw, length) catch |err| blk: {
            if (err != error.Exception) return err;
            vm.exception = V.undef;
            const bytes = raw.bytes();
            const end = std.mem.findScalar(u8, bytes, '\n') orelse bytes.len;
            break :blk try vm.str(try std.mem.concat(vm.temp(), u8, &.{ "<error>", bytes[end..] }));
        };
    }
    obj.itemList().items.len = 1;
    obj.itemSlice()[0] = result;
    return result;
}
pub fn invoke(vm: *VM, n: mem.Native, this: V, input: V) Error!V {
    if (vm.options.dialect.d8) {
        if (!this.isObject()) return V.undef;
        var holder = this;
        if (vm.stack_targets.isObject()) {
            const map = Object.from(vm.stack_targets);
            if (map.collection().get(map.itemSlice(), this)) |i| holder = map.itemSlice()[i + 1];
        }
        const obj = Object.from(holder);
        if (obj.data != .error_object) return V.undef;
        if (eq(n.name, "get stack")) return formatted(vm, holder, this);
        obj.itemList().clearRetainingCapacity();
        try obj.itemList().append(vm.heap.payloadAllocator(), input);
        return V.undef;
    }
    if (!this.isObject()) return vm.typeError("Error stack requires an object");
    if (eq(n.name, "get stack")) return formatted(vm, if (n.data.isObject()) n.data else this, this);
    if (n.data.isObject()) {
        _ = try objects.define(vm, this, "stack", .{ .value = input, .enumerable = false }, true);
        return V.undef;
    }
    if (!input.isString() or this.is(vm.proto(.err))) return vm.typeError("Invalid stack assignment");
    if (try objects.own(vm, this, "stack") != null) try vm.set(this, "stack", input) else _ = try objects.define(vm, this, "stack", .{ .value = input }, true);
    return V.undef;
}
