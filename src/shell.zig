//! Optional host services for the command-line shell. A program embedding
//! the VM can provide its own event loop and leave these globals uninstalled.
const std = @import("std");
const Io = std.Io;
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Object = @import("heap.zig").Object;
const Realm = rt.Realm;
const ops = @import("operations.zig");
const builtins = @import("builtins.zig");
const arg = builtins.arg;
const workers_api = @import("worker.zig");
const toUint32 = @import("text.zig").toUint32;

const Timer = struct {
    deadline: i96,
    interval: ?i96,
    animation: bool = false,
    collect: bool = false,
    minor: bool = false,
    id: u32,
    realm: *Realm,
    callback: V,
    args: []V,

    fn order(_: void, a: Timer, b: Timer) std.math.Order {
        return if (a.deadline == b.deadline) std.math.order(a.id, b.id) else std.math.order(a.deadline, b.deadline);
    }

    fn deinit(t: Timer, vm: *VM) void {
        vm.release(t.callback);
        for (t.args) |value| vm.release(value);
        vm.a.free(t.args);
    }
};

const Context = struct { realm: *Realm, cross_access: bool, active: bool = true };

pub const Shell = struct {
    started: Io.Timestamp,
    exit_code: ?u8 = null,
    expose_gc: bool = false,
    file_dir: ?Io.Dir = null,
    allow_write: bool = false,
    /// Install only the services covered by Options.permissions: timers with
    /// a system clock, and workers. No files, standard input, realms or quit.
    restricted: bool = false,
    debug_previous: ?@import("bytecode.zig").Mode = null,
    os: @import("shell_os.zig").State = .{},
    input: ?*Io.Reader = null,
    workers: std.ArrayList(workers_api.Handle) = .empty,
    endpoint: ?*workers_api.Endpoint = null,
    realms: std.ArrayList(Context) = .empty,
    timers: std.PriorityQueue(Timer, void, Timer.order) = .empty,
    marks: std.StringHashMapUnmanaged(f64) = .empty,
    shared: V = V.undef,
    next_realm: ?*Realm = null,
    active_interval: ?u32 = null,
    next_id: u32 = 1,

    pub const readLine = @import("shell_io.zig").readLine;

    pub fn install(self: *Shell, vm: *VM) Error!void {
        vm.options.host_data = self;
        vm.defer_finalizers = true;
        vm.defer_wakeups = vm.options.dialect.d8;
        if (vm.finalizers.items.len != 0) vm.finalizer_deadline = Io.Clock.awake.now(vm.clockIo()).nanoseconds;
        if (vm.options.dialect.d8) vm.report_microtask_error = reportMicrotaskError;
        const start = vm.heap.live;
        self.installRealm(vm, true) catch |err| return vm.allocationError(err);
        vm.heap.identifyBuiltins(start);
    }

    /// Shell callbacks are rebound by installing a matching shell on load.
    pub fn saveSnapshot(self: *Shell, vm: *VM, a: std.mem.Allocator) @import("snapshot.zig").Error![]u8 {
        return @import("snapshot.zig").save(vm, a, self);
    }

    /// Install this fresh shell on the restored engine. Call shell.deinit
    /// before engine.deinit after a successful load, as with install.
    pub fn loadSnapshot(self: *Shell, a: std.mem.Allocator, options: rt.Options, image: []const u8) @import("snapshot.zig").Error!VM {
        if (self.realms.capacity != 0 or self.workers.capacity != 0 or self.timers.capacity() != 0 or
            self.endpoint != null or self.active_interval != null or self.next_realm != null or
            self.marks.capacity() != 0 or self.os.previous.capacity != 0 or self.os.environment != null or
            !self.shared.is(V.undef)) return error.SnapshotBusy;
        var fresh = Shell{
            .started = self.started,
            .expose_gc = self.expose_gc,
            .file_dir = self.file_dir,
            .allow_write = self.allow_write,
            .restricted = self.restricted,
            .input = self.input,
        };
        var vm = try @import("snapshot.zig").load(a, options, image, &fresh);
        self.* = fresh;
        vm.options.host_data = self;
        return vm;
    }

    pub fn deinit(self: *Shell, vm: *VM) void {
        for (self.workers.items) |handle| handle.channel.terminate();
        for (self.workers.items) |*handle| handle.deinit(vm);
        self.workers.deinit(vm.a);
        self.os.deinit(vm);
        if (self.debug_previous) |old| vm.options.jit = old;
        for (self.timers.items) |t| t.deinit(vm);
        self.timers.deinit(vm.a);
        self.realms.deinit(vm.a);
        if (!self.shared.is(V.undef)) vm.release(self.shared);
        var names = self.marks.keyIterator();
        while (names.next()) |name| vm.a.free(name.*);
        self.marks.deinit(vm.a);
        vm.options.host_data = null;
        vm.report_microtask_error = null;
        vm.defer_finalizers = false;
        vm.defer_wakeups = false;
        vm.finalizer_deadline = null;
    }

    pub fn host(vm: *VM) *Shell {
        return @ptrCast(@alignCast(vm.options.host_data.?));
    }

    pub fn publicFunction(vm: *VM, name: []const u8, n: u32, callback: rt.HostFunction) Error!V {
        const value = try vm.hostFunction(name, n, callback);
        if (vm.options.dialect.d8 and !std.mem.eql(u8, name, "gc")) _ = try @import("shell_test.zig").constructible(vm, value);
        return value;
    }

    pub fn method(vm: *VM, obj: V, name: []const u8, n: u32, callback: rt.HostFunction) Error!void {
        const d8 = vm.options.dialect.d8;
        const arity = if (d8 and (std.mem.eql(u8, name, "quit") or Object.from(obj).data == .realm_api)) 0 else n;
        const fun = try publicFunction(vm, name, arity, callback);
        if (!d8) return vm.builtin(obj, name, fun);
        try Object.from(obj).put(vm.a, name, .{ .value = fun, .configurable = !std.mem.eql(u8, name, "gc") });
    }

    fn installRealm(self: *Shell, vm: *VM, cross_access: bool) Error!void {
        vm.realm.allow_global_access = cross_access;
        try self.realms.append(vm.a, .{ .realm = vm.realm, .cross_access = cross_access });
        const global = vm.globalObject();
        if (self.restricted) {
            const allowed = vm.options.permissions;
            if (allowed.workers) try workers_api.install(self, vm, global);
            if (allowed.clock != .system) return;
            const performance = try vm.object(.object, .ordinary);
            try method(vm, performance, "now", 0, elapsedMillis);
            try vm.builtin(global, "performance", performance);
            try method(vm, global, "setTimeout", 2, setTimeout);
            try method(vm, global, "setInterval", 2, setInterval);
            try method(vm, global, "clearTimeout", 1, clearTimer);
            return method(vm, global, "clearInterval", 1, clearTimer);
        }
        if (vm.options.dialect.d8) {
            const proto = try vm.object(.object, .ordinary);
            const constructor = try builtins.native(vm, .global_constructor, "", 0, V.undef);
            Object.from(constructor).data.native.constructible = true;
            try Object.from(constructor).put(vm.a, "prototype", .{ .value = proto, .enumerable = false, .configurable = false });
            try vm.builtin(proto, "constructor", constructor);
            Object.from(global).replacePrototype(proto);
            const tag = vm.sym(.toStringTag);
            try Object.from(global).put(vm.a, tag.bytes(), .{ .symbol = tag, .value = try vm.str("global") });
        } else try builtins.tagObject(vm, global, "global");
        try vm.builtin(global, "onerror", V.nil);
        try method(vm, global, "version", 0, version);
        try @import("shell_io.zig").install(self, vm, global);
        try workers_api.install(self, vm, global);
        const performance = try vm.object(.object, .ordinary);
        try method(vm, performance, "now", 0, elapsedMillis);
        try method(vm, performance, "mark", 0, mark);
        try method(vm, performance, "measure", 0, measure);
        if (vm.options.dialect.d8) try method(vm, performance, "measureMemory", 0, @import("shell_extra.zig").measureMemory);
        try vm.builtin(global, "performance", performance);
        try method(vm, global, "setTimeout", if (vm.options.dialect.d8) 0 else 2, setTimeout);
        try method(vm, global, "setInterval", if (vm.options.dialect.d8) 0 else 2, setInterval);
        try method(vm, global, "clearTimeout", if (vm.options.dialect.d8) 0 else 1, clearTimer);
        try method(vm, global, "clearInterval", if (vm.options.dialect.d8) 0 else 1, clearTimer);
        try method(vm, global, "requestAnimationFrame", 0, requestFrame);
        try method(vm, global, "cancelAnimationFrame", 0, clearTimer);
        try method(vm, global, "quit", 1, quit);
        if (self.expose_gc) try method(vm, global, "gc", 0, requestGC);
        const realm = try vm.object(.object, if (vm.options.dialect.d8) .realm_api else .ordinary);
        if (vm.options.dialect.d8) {
            if (self.shared.is(V.undef)) {
                self.shared = try vm.heap.cell(V.undef);
                try vm.retain(self.shared);
            }
            // Share one binding, not the public property descriptor, across
            // realms. Deletion and replacement affect just that realm.
            try Object.from(realm).itemList().append(vm.heap.payloadAllocator(), self.shared);
            try vm.put(realm, "shared", V.undef);
        } else try Object.from(realm).put(vm.a, "shared", .{
            .accessor = true,
            .writable = false,
            .enumerable = true,
            .get = try vm.hostFunction("get shared", 0, getShared),
            .set = try vm.hostFunction("set shared", 1, setShared),
        });
        try method(vm, realm, "current", 0, current);
        try method(vm, realm, "owner", 1, owner);
        try method(vm, realm, "create", 0, create);
        try method(vm, realm, "createAllowCrossRealmAccess", 0, createOpen);
        try method(vm, realm, "global", 1, globalOf);
        try method(vm, realm, "eval", 2, evaluate);
        try method(vm, realm, "switch", 1, switchRealm);
        try method(vm, realm, "dispose", 1, disposeRealm);
        try method(vm, realm, "detachGlobal", 1, detachGlobal);
        try method(vm, realm, "navigate", 1, navigate);
        try method(vm, realm, "navigateSameOrigin", 1, navigateSameOrigin);
        try vm.builtin(global, "Realm", realm);
        if (vm.options.dialect.d8) {
            for ([_][]const u8{ "onerror", "version", "print", "printErr", "write", "writeFile", "read", "readbuffer", "readline", "load", "setTimeout", "setInterval", "clearTimeout", "clearInterval", "requestAnimationFrame", "cancelAnimationFrame", "queueMicrotask", "quit", "Realm", "performance", "Worker", "os", "d8", "gc", "arguments" }) |key| {
                if (Object.from(global).props.descriptorPtr(key)) |desc| desc.enumerable = true;
            }
            if (self.file_dir != null) try @import("shell_os.zig").install(vm, global);
            try @import("d8_order.zig").install(vm);
            for (Object.from(realm).props.keys()) |key| {
                if (Object.from(realm).props.descriptorPtr(key)) |desc| desc.enumerable = true;
            }
        }
    }

    fn version(vm: *VM, _: V, _: []const V) Error!V {
        return vm.str("Bubali 0.0.1");
    }

    fn elapsedMillis(vm: *VM, _: V, _: []const V) Error!V {
        return V.num(try now(vm));
    }

    fn timingEntry(vm: *VM, name: V, kind: []const u8, start: f64, end: f64) Error!V {
        const entry = try vm.object(.object, .ordinary);
        try vm.put(entry, "entryType", try vm.str(kind));
        try vm.put(entry, "name", name);
        try vm.put(entry, "startTime", V.num(start));
        try vm.put(entry, "duration", V.num(end - start));
        return entry;
    }

    fn now(vm: *VM) Error!f64 {
        if (vm.options.permissions.clock == .fixed) return 0;
        const elapsed = (try vm.guestTimer()).nanoseconds - host(vm).started.nanoseconds;
        return @as(f64, @floatFromInt(elapsed)) / std.time.ns_per_ms;
    }

    fn mark(vm: *VM, _: V, args: []const V) Error!V {
        const name = arg(args, 0);
        if (!name.isString()) return vm.fail(.err, "Invalid 'name' argument");
        const time = try now(vm);
        const marks = &host(vm).marks;
        if (marks.getPtr(name.bytes())) |prev| prev.* = time else {
            const key = try vm.a.dupe(u8, name.bytes());
            errdefer vm.a.free(key);
            try marks.put(vm.a, key, time);
        }
        return timingEntry(vm, name, "mark", time, time);
    }

    fn markTime(vm: *VM, id: V) Error!f64 {
        return host(vm).marks.get(id.bytes()) orelse vm.fail(.err, try std.mem.concat(vm.temp(), u8, &.{ "Invalid performance.mark \"", id.bytes(), "\" does not exist" }));
    }

    fn measure(vm: *VM, _: V, args: []const V) Error!V {
        const name = arg(args, 0);
        if (!name.isString()) return vm.fail(.err, "Invalid 'name' argument");
        const start = arg(args, 1);
        var from: f64 = 0;
        var end = try now(vm);
        if (start.isString()) {
            from = try markTime(vm, start);
            if (args.len > 2) {
                if (!args[2].isString()) return vm.fail(.err, "Expect string as end mark.");
                end = try markTime(vm, args[2]);
            }
        } else if (!start.is(V.undef)) {
            if (!start.isObject()) return vm.fail(.err, "Invalid 'startMark' argument: Not an Object");
            if (args.len > 2) return vm.fail(.err, "Too many arguments");
            const time = try vm.get(start, "startTime");
            if (!time.isNumber()) return vm.fail(.err, "Invalid 'startMark' argument: No numeric 'startTime' field");
            from = time.asNum();
        }
        return timingEntry(vm, name, "measure", from, end);
    }

    fn requestGC(vm: *VM, _: V, args: []const V) Error!V {
        const options = arg(args, 0);
        var minor = false;
        if (options.isObject()) {
            const kind = try vm.get(options, "type");
            minor = kind.isString() and @import("text.zig").eq(kind.bytes(), "minor");
            const execution = try vm.get(options, "execution");
            _ = try vm.get(options, "flavor");
            if (execution.isString() and @import("text.zig").eq(execution.bytes(), "async")) {
                // Resolve only after the active JavaScript job has completed
                // and no native callback is blocking a collection.
                const promise = try @import("promises.zig").pending(vm);
                try vm.retain(promise);
                errdefer vm.release(promise);
                try host(vm).timers.push(vm.a, .{
                    .deadline = Io.Clock.awake.now(vm.clockIo()).nanoseconds,
                    .interval = null,
                    .collect = true,
                    .minor = minor,
                    .id = 0,
                    .realm = vm.realm,
                    .callback = promise,
                    .args = &.{},
                });
                return promise;
            }
        }
        try vm.requestCollection(minor);
        return V.undef;
    }

    pub fn terminate(vm: *VM, _: V, _: []const V) Error!V {
        host(vm).exit_code = 0;
        vm.clearKeptObjects();
        return error.Terminated;
    }

    pub fn quit(vm: *VM, _: V, args: []const V) Error!V {
        host(vm).exit_code = @truncate(toUint32(try vm.number(arg(args, 0))));
        vm.clearKeptObjects();
        return error.Terminated;
    }

    fn index(self: *Shell, realm: *Realm) ?usize {
        for (self.realms.items, 0..) |context, i| if (context.active and context.realm == realm) return i;
        return null;
    }

    fn getShared(vm: *VM, _: V, _: []const V) Error!V {
        return host(vm).shared;
    }

    fn setShared(vm: *VM, _: V, args: []const V) Error!V {
        const value = arg(args, 0);
        const shell = host(vm);
        if (!value.is(V.undef)) try vm.retain(value);
        if (!shell.shared.is(V.undef)) vm.release(shell.shared);
        shell.shared = value;
        return V.undef;
    }

    fn current(vm: *VM, _: V, _: []const V) Error!V {
        return if (host(vm).index(vm.realm)) |i| V.int(i) else V.undef;
    }

    fn owner(vm: *VM, _: V, args: []const V) Error!V {
        const obj = arg(args, 0);
        if (!obj.isObject()) return vm.typeError("Expected an object");
        const realm = Object.from(obj).realm orelse return V.undef;
        if (obj.is(realm.global) and !realm.detached_bindings.is(V.undef)) return V.undef;
        return if (host(vm).index(realm)) |i| V.int(i) else V.undef;
    }

    fn addRealm(vm: *VM, cross_access: bool) Error!V {
        const shell = host(vm);
        const id = shell.realms.items.len;
        const prev = vm.enterRealm(try vm.createRealm());
        defer _ = vm.enterRealm(prev);
        try shell.installRealm(vm, cross_access);
        return V.int(id);
    }

    fn create(vm: *VM, _: V, _: []const V) Error!V {
        return addRealm(vm, false);
    }

    fn createOpen(vm: *VM, _: V, _: []const V) Error!V {
        return addRealm(vm, true);
    }

    fn contextAt(vm: *VM, value: V) Error!Context {
        if (value.isNumber()) {
            const n = value.asNum();
            const contexts = host(vm).realms.items;
            if (n >= 0 and n < @as(f64, @floatFromInt(contexts.len)) and n == @floor(n)) {
                const ctx = contexts[@intFromFloat(n)];
                if (ctx.active) return ctx;
            }
        }
        return vm.fail(.err, "Invalid realm index");
    }

    fn switchRealm(vm: *VM, _: V, args: []const V) Error!V {
        host(vm).next_realm = (try contextAt(vm, arg(args, 0))).realm;
        return V.undef;
    }

    fn replaceable(vm: *VM, args: []const V) Error!usize {
        const value = arg(args, 0);
        const ctx = try contextAt(vm, value);
        if (ctx.realm == vm.realm or ctx.realm == host(vm).next_realm or value.asNum() == 0) return vm.fail(.err, "Invalid realm index");
        return @intFromFloat(value.asNum());
    }

    // Only move the dictionary and its observable attributes. Keep both
    // heap headers and remembered-set links at their original addresses.
    fn transferGlobal(from: *Object, to: *Object) void {
        std.debug.assert(from.props.layout == null and to.props.count() == 0);
        from.remember();
        to.remember();
        to.header.revision = 0;
        from.header.revision = 0;
        to.realm = from.realm;
        to.props = from.props;
        to.shape = from.shape;
        to.proto = from.proto;
        to.flags.extensible = from.flags.extensible;
        to.array_flags.sparse_indices = from.array_flags.sparse_indices;
        from.props = .{};
        from.proto = V.nil;
    }

    fn detach(vm: *VM, realm: *Realm) Error!void {
        if (!realm.detached_bindings.is(V.undef)) return;
        const hidden = try vm.heap.object(V.nil, .ordinary);
        transferGlobal(Object.from(realm.global), Object.from(hidden));
        realm.detached_bindings = hidden;
        realm.advanceGlobals();
    }

    fn detachGlobal(vm: *VM, _: V, args: []const V) Error!V {
        const id = try replaceable(vm, args);
        try detach(vm, host(vm).realms.items[id].realm);
        return V.undef;
    }

    fn disposeRealm(vm: *VM, _: V, args: []const V) Error!V {
        const id = try replaceable(vm, args);
        try detach(vm, host(vm).realms.items[id].realm);
        vm.cancelFinalizers(host(vm).realms.items[id].realm);
        host(vm).realms.items[id].active = false;
        return V.undef;
    }

    fn replaceRealm(vm: *VM, args: []const V, same_origin: bool) Error!V {
        const id = try replaceable(vm, args);
        const shell = host(vm);
        const old = shell.realms.items[id];
        const cross_access = same_origin and old.cross_access;
        _ = try addRealm(vm, cross_access);
        const next = shell.realms.pop().?;
        try detach(vm, old.realm);
        vm.cancelFinalizers(old.realm);
        const fresh = Object.from(next.realm.global);
        fresh.props.valuePtr("globalThis", true).?.* = old.realm.global;
        transferGlobal(fresh, Object.from(old.realm.global));
        next.realm.global = old.realm.global;
        next.realm.advanceGlobals();
        shell.realms.items[id] = next;
        return V.int(id);
    }

    fn navigate(vm: *VM, _: V, args: []const V) Error!V {
        return replaceRealm(vm, args, false);
    }

    fn navigateSameOrigin(vm: *VM, _: V, args: []const V) Error!V {
        return replaceRealm(vm, args, true);
    }

    fn globalOf(vm: *VM, _: V, args: []const V) Error!V {
        const target = try contextAt(vm, arg(args, 0));
        // A realm's global identity can be compared even when property
        // access from the calling realm is restricted.
        return target.realm.global;
    }

    fn evaluate(vm: *VM, _: V, args: []const V) Error!V {
        try vm.requireEval();
        const context = try contextAt(vm, arg(args, 0));
        const source = arg(args, 1);
        if (!source.isString()) return vm.typeError("Expected source string");
        const prev = vm.enterRealm(context.realm);
        defer _ = vm.enterRealm(prev);
        return vm.evalScript(source, "<realm>");
    }

    fn setTimeout(vm: *VM, _: V, args: []const V) Error!V {
        return schedule(vm, args, false, false);
    }

    fn setInterval(vm: *VM, _: V, args: []const V) Error!V {
        return schedule(vm, args, true, false);
    }

    fn requestFrame(vm: *VM, _: V, args: []const V) Error!V {
        return schedule(vm, args[0..@min(1, args.len)], false, true);
    }

    fn schedule(vm: *VM, args: []const V, repeat: bool, animation: bool) Error!V {
        const callback = arg(args, 0);
        // d8 posts foreground tasks. It ignores the delay and extra
        // arguments, including any conversion hooks on the delay.
        const d8 = vm.options.dialect.d8;
        if (!ops.callable(callback)) return if (d8) V.int(0) else vm.typeError("Timer callback must be a function");
        const ms = if (d8) 0.0 else if (animation) 16.0 else try vm.number(arg(args, 1));
        const duration: i96 = if (ms > 0 and ms <= std.math.maxInt(i32)) @as(i96, @intFromFloat(ms)) * std.time.ns_per_ms else 0;
        const shell = host(vm);
        const id = shell.next_id;
        shell.next_id +%= 1;
        if (shell.next_id == 0) shell.next_id = 1;
        const extra = try vm.a.dupe(V, if (d8) &.{} else args[@min(args.len, 2)..]);
        errdefer vm.a.free(extra);
        try vm.retained.ensureUnusedCapacity(vm.a, 1 + extra.len);
        try shell.timers.push(vm.a, .{
            .deadline = Io.Clock.awake.now(vm.clockIo()).nanoseconds + duration,
            .interval = if (!repeat) null else if (d8) 0 else @max(duration, std.time.ns_per_ms),
            .id = id,
            .realm = vm.realm,
            .callback = callback,
            .args = extra,
            .animation = animation,
        });
        vm.retained.appendAssumeCapacity(callback);
        vm.retained.appendSliceAssumeCapacity(extra);
        return V.int(id);
    }

    fn clearTimer(vm: *VM, _: V, args: []const V) Error!V {
        if (vm.options.dialect.d8 and !arg(args, 0).isNumber()) return V.undef;
        const id = toUint32(try vm.number(arg(args, 0)));
        const shell = host(vm);
        if (id == 0) return V.undef;
        if (id == shell.active_interval) shell.active_interval = null;
        for (shell.timers.items, 0..) |timer, i| if (timer.id == id) {
            shell.timers.popIndex(i).deinit(vm);
            break;
        };
        return V.undef;
    }

    pub fn reportException(vm: *VM) Error!void {
        if (host(vm).endpoint == null) return tryOnError(vm);
        // A failed task is reported to the parent without tearing down
        // listeners already installed by the worker.
        const original = vm.exception;
        vm.gc_block += 1;
        defer vm.gc_block -= 1;
        tryOnError(vm) catch |err| {
            if (err != error.Exception) return err;
            if (vm.options.error_output) |out| {
                const message = vm.valueText(vm.temp(), original) catch "Uncaught exception";
                try out.print("Worker {s}: {s}\n", .{ host(vm).endpoint.?.filename, message });
            }
            vm.exception = V.undef;
            vm.diagnostic = .{};
        };
    }

    // An exception in a queued microtask is reported to the host. It
    // does not abort later jobs or escape into a checkpoint's caller.
    fn reportMicrotaskError(vm: *VM) Error!void {
        reportException(vm) catch |err| {
            if (err != error.Exception) return err;
            if (vm.options.error_output) |out| {
                const stack = vm.errorStack();
                const message = vm.valueText(vm.temp(), if (stack.isString()) stack else vm.exception) catch "Uncaught microtask exception";
                try out.print("{s}\n", .{message});
            }
            vm.exception = V.undef;
            vm.diagnostic = .{};
        };
    }

    fn tryOnError(vm: *VM) Error!void {
        vm.gc_block += 1;
        defer vm.gc_block -= 1;
        const exception = vm.exception;
        const loc = vm.diagnostic.loc;
        const filename = vm.filename;
        const callback = try vm.get(vm.globalObject(), "onerror");
        if (!ops.callable(callback)) return error.Exception;
        vm.exception = V.undef;
        const stack = @import("error_stack.zig");
        const origin: stack.Origin = if (vm.options.dialect.d8 and vm.active_job)
            stack.exceptionOrigin(exception)
        else
            .{ .file = try vm.utf8String(filename), .line = V.int(loc.line), .column = V.int(loc.column) };
        const detail = if (exception.tag() == .symbol) try ops.symbolString(vm, exception) else try vm.string(exception);
        const message = try vm.str(try std.mem.concat(vm.temp(), u8, &.{ "Uncaught ", detail }));
        const handled = try vm.call(callback, vm.globalObject(), &.{ message, origin.file, origin.line, origin.column, exception });
        if (!handled.is(V.yes)) {
            vm.exception = exception;
            vm.diagnostic.loc = loc;
            vm.filename = filename;
            return error.Exception;
        }
        vm.diagnostic = .{};
    }

    fn fire(self: *Shell, vm: *VM) Error!void {
        var t = self.timers.pop().?;
        var rescheduled = false;
        defer if (!rescheduled) t.deinit(vm);
        const prev = vm.enterRealm(t.realm);
        defer _ = vm.enterRealm(prev);
        if (t.collect) {
            try vm.requestCollection(t.minor);
            try @import("promises.zig").resolve(vm, t.callback, V.undef, false);
            return vm.drainJobs();
        }
        self.active_interval = if (t.interval != null) t.id else null;
        defer self.active_interval = null;
        const args = if (t.animation) &[_]V{V.num(try now(vm))} else t.args;
        _ = vm.call(t.callback, if (vm.options.dialect.d8) V.undef else vm.globalObject(), args) catch |err| blk: {
            if (err != error.Exception) return err;
            try reportException(vm);
            break :blk V.undef;
        };
        if (self.active_interval != null) {
            t.deadline = Io.Clock.awake.now(vm.clockIo()).nanoseconds + t.interval.?;
            try self.timers.push(vm.a, t);
            rescheduled = true;
        }
        try vm.drainJobs();
    }

    /// A microtask checkpoint follows every callback. Finite Atomics waits
    /// and shell timers share a monotonic clock and never block each other.
    pub fn runEvents(self: *Shell, vm: *VM) Error!void {
        const io = vm.clockIo();
        defer if (self.next_realm) |next| {
            _ = vm.enterRealm(next);
            self.next_realm = null;
        };
        while (true) {
            if (vm.interrupted()) return error.Terminated;
            const result = try workers_api.pump(self, vm);
            if (vm.defer_wakeups and vm.waiters.items.len != 0) {
                var next = vm.finalizer_deadline;
                if (self.timers.peek()) |timer| {
                    if (next == null or timer.deadline < next.?) next = timer.deadline;
                }
                if (try @import("shared.zig").poll(vm, next)) {
                    try vm.drainJobs();
                    continue;
                }
            }
            // A collection posts cleanup behind already queued tasks.
            // Promises created by the collecting task run first.
            if (vm.finalizer_deadline) |due| {
                if (self.timers.peek() == null or due <= self.timers.peek().?.deadline) {
                    vm.runFinalizer() catch |err| {
                        if (err != error.Exception) return err;
                        try reportException(vm);
                    };
                    try vm.drainJobs();
                    continue;
                }
            }
            if (self.timers.items.len == 0 and !vm.hasPendingTimers() and !result.pending and !result.progress) break;
            if (vm.options.output) |out| try out.flush();
            try vm.safepoint();
            const wait = if (self.timers.peek()) |t| t.deadline - Io.Clock.awake.now(io).nanoseconds else std.time.ns_per_s;
            // The safepoint itself may have posted new cleanup work.
            if (wait > 0 and vm.finalizer_deadline != null) continue;
            // Nothing will run for a while, so empty pages are of no use here.
            if (wait >= 50 * std.time.ns_per_ms and !result.progress) vm.releaseIdleMemory();
            if (wait <= 0) {
                try self.fire(vm);
            } else if (result.progress) {
                continue;
            } else if (vm.waiters.items.len != 0) {
                const ms = @divFloor(wait + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                try vm.waitForEvents(@intCast(@min(ms, if (result.pending) @as(i96, 1) else 1000)));
            } else if (result.listening) {
                self.endpoint.?.awaitInput(if (self.workers.items.len != 0) @min(wait, std.time.ns_per_ms) else wait);
            } else Io.sleep(io, .fromNanoseconds(if (result.pending) @min(wait, std.time.ns_per_ms) else wait), .awake) catch return error.Terminated;
        }
    }
};
