//! One VM and JS heap per native thread. A Handle is only accessed by its
//! parent. Both sides access Endpoint queues under the same mutex. Packets
//! own their serialized bytes and any shared-buffer references.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const Shell = @import("shell.zig").Shell;
const mem = @import("heap.zig");
const V = @import("value.zig").Value;
const Object = mem.Object;
const b = @import("builtins.zig");
const arg = b.arg;
const ops = @import("operations.zig");
const clone = @import("clone.zig");
const Message = clone.Message;
const text = @import("text.zig");
const eq = text.eq;
const a = std.heap.smp_allocator;

fn Queue(comptime T: type) type {
    return struct {
        const Self = @This();
        items: std.ArrayList(T) = .empty,
        head: usize = 0,
        fn empty(self: *const Self) bool {
            return self.head == self.items.items.len;
        }
        fn push(self: *Self, value: T) !void {
            if (self.head >= 128 and self.head >= self.items.items.len / 2) {
                const rest = self.items.items[self.head..];
                std.mem.copyForwards(T, self.items.items[0..rest.len], rest);
                self.items.items.len = rest.len;
                self.head = 0;
            }
            try self.items.append(a, value);
        }
        fn pop(self: *Self) ?T {
            if (self.empty()) return null;
            const item = self.items.items[self.head];
            self.head += 1;
            if (self.empty()) {
                self.items.clearRetainingCapacity();
                self.head = 0;
            }
            return item;
        }
        fn deinit(self: *Self) void {
            while (self.pop()) |msg| msg.deinit();
            self.items.deinit(a);
        }
    };
}

const Packet = union(enum) {
    message: Message,
    out: []u8,
    err: []u8,
    fn size(p: Packet) usize {
        return switch (p) {
            .message => |m| m.bytes.len,
            .out, .err => |s| s.len,
        };
    }
    fn deinit(p: Packet) void {
        switch (p) {
            .message => |m| m.deinit(),
            .out, .err => |s| a.free(s),
        }
    }
    fn forward(p: Packet, vm: *VM) Error!void {
        switch (p) {
            .out => |s| if (vm.options.output) |w| try w.writeAll(s),
            .err => |s| if (vm.options.error_output) |w| try w.writeAll(s),
            else => {},
        }
    }
};

pub const Handle = struct {
    object: V,
    channel: *Endpoint,
    thread: ?std.Thread = null,

    fn join(self: *Handle) void {
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    pub fn deinit(self: *Handle, vm: *VM) void {
        self.join();
        const ch = self.channel;
        while (ch.outgoing.pop()) |packet| {
            ch.unload(packet.size());
            packet.forward(vm) catch {};
            packet.deinit();
        }
        while (ch.incoming.pop()) |message| {
            ch.unload(message.bytes.len);
            message.deinit();
        }
        ch.incoming.deinit();
        ch.outgoing.deinit();
        if (ch.arguments) |m| m.deinit();
        ch.out.deinit();
        ch.err.deinit();
        a.free(ch.source);
        a.free(ch.filename);
        a.destroy(ch);
        vm.release(self.object);
    }
};

pub const Endpoint = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    stop: std.atomic.Value(bool) = .init(false),
    done: bool = false,
    incoming: Queue(Message) = .{},
    outgoing: Queue(Packet) = .{},
    source: []u8,
    filename: []u8,
    arguments: ?Message = null,
    options: rt.Options,
    dir: ?Io.Dir,
    allow_write: bool,
    expose_gc: bool,
    restricted: bool,
    out: Io.Writer.Allocating = .init(a),
    err: Io.Writer.Allocating = .init(a),

    /// Queued messages belong to neither heap. Charge them to the group, so
    /// that a sender cannot outrun its receiver without limit.
    fn load(self: *Endpoint, n: usize) Error!void {
        const g = self.options.group orelse return;
        if (n != 0 and g.takeMemory(n, n) == 0) return error.MemoryLimit;
    }

    fn unload(self: *Endpoint, n: usize) void {
        if (self.options.group) |g| g.giveMemory(n);
    }

    pub fn terminate(self: *Endpoint) void {
        self.stop.store(true, .release);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.cond.broadcast(self.io);
    }

    fn send(self: *Endpoint, item: Packet) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.load(item.size());
        errdefer self.unload(item.size());
        try self.outgoing.push(item);
        self.cond.broadcast(self.io);
    }

    fn flush(self: *Endpoint) Error!void {
        if (self.out.written().len != 0) {
            const contents = try self.out.toOwnedSlice();
            errdefer a.free(contents);
            try self.send(.{ .out = contents });
        }
        if (self.err.written().len != 0) {
            const contents = try self.err.toOwnedSlice();
            errdefer a.free(contents);
            try self.send(.{ .err = contents });
        }
    }

    pub fn awaitInput(self: *Endpoint, ns: i96) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.incoming.empty() or self.stop.load(.acquire)) return;
        self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .clock = .awake, .raw = .fromNanoseconds(ns) } }) catch {};
    }

    fn receive(self: *Endpoint, vm: *VM, blocking: bool) Error!?Packet {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.outgoing.empty()) {
            if (self.done or !blocking or self.stop.load(.acquire)) return null;
            if (vm.interrupted()) return error.ExecutionLimit;
            if (vm.options.interrupt == null) self.cond.waitUncancelable(self.io, &self.mutex) else self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(25) } }) catch {};
        }
        const packet = self.outgoing.pop();
        if (packet) |p| self.unload(p.size());
        return packet;
    }

    fn pending(self: *Endpoint) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return !self.done or !self.outgoing.empty();
    }

    fn start(self: *Endpoint, vm: *VM) Error!void {
        const result = try vm.eval(self.source, self.filename);
        if (self.arguments) |msg| {
            const arguments = try msg.decode(vm);
            try vm.retain(arguments);
            defer vm.release(arguments);
            const array = Object.from(arguments);
            _ = try vm.call(result, V.undef, array.itemSlice());
            try vm.drainJobs();
        }
    }

    fn run(self: *Endpoint) Error!void {
        var opts = self.options;
        opts.output = &self.out.writer;
        opts.error_output = &self.err.writer;
        opts.interrupt = &self.stop;
        var vm = try VM.init(a, opts);
        defer vm.deinit();
        var shell = Shell{
            .started = Io.Clock.awake.now(self.io),
            .endpoint = self,
            .file_dir = self.dir,
            .allow_write = self.allow_write,
            .expose_gc = self.expose_gc,
            .restricted = self.restricted,
        };
        defer shell.deinit(&vm);
        try shell.install(&vm);
        self.start(&vm) catch |err| {
            if (err != error.Exception) return err;
            try Shell.reportException(&vm);
        };
        try self.flush();
        try shell.runEvents(&vm);
    }

    fn entry(self: *Endpoint) void {
        defer {
            self.flush() catch {};
            self.mutex.lockUncancelable(self.io);
            self.done = true;
            self.cond.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
        self.run() catch |err| {
            if (err != error.Terminated and !self.stop.load(.acquire)) {
                self.err.writer.print("Worker stopped: {t}\n", .{err}) catch {};
            }
        };
    }
};

fn captureArgs(vm: *VM, opts: V) Error!Message {
    const values = try vm.get(opts, "arguments");
    if (values.is(V.undef)) return clone.encode(vm, a, &.{try vm.array(&.{})}, V.undef, true);
    if (!try @import("arrays.zig").isArray(vm, values)) return vm.typeError("Expected a worker arguments array");
    const len = try ops.length(vm, try vm.get(values, "length"));
    if (len > 1_000_000) return vm.rangeError("Too many worker arguments");
    const snapshot = try vm.array(&.{});
    for (0..len) |i| try Object.from(snapshot).append(&vm.heap, try vm.getIndex(values, i));
    return clone.encode(vm, a, &.{snapshot}, V.undef, true);
}

/// Every worker gets its own Math.random sequence from the host's seed.
fn workerPermissions(vm: *VM) @import("limits.zig").Permissions {
    var p = vm.options.permissions;
    if (p.entropy == .seed) {
        var mix = std.Random.SplitMix64.init(vm.random_state);
        p.entropy = .{ .seed = mix.next() };
        vm.random_state = @max(1, mix.next());
    }
    return p;
}

fn create(vm: *VM, callee: V, args: []const V, target: V) Error!V {
    if (comptime builtin.single_threaded) return vm.fail(.err, "Workers require threads");
    if (vm.options.io == null) return vm.fail(.err, "Workers require a concurrent I/O implementation");
    if (target.is(V.undef)) return vm.typeError("Worker constructor requires new");
    if (!vm.options.permissions.workers) return vm.typeError("Workers denied by the host");
    const shell = Shell.host(vm);
    const script = arg(args, 0);
    const opts = arg(args, 1);
    if (!opts.is(V.undef) and !opts.isObject()) return vm.typeError("Invalid worker options");
    const ty = if (opts.isObject()) try vm.get(opts, "type") else V.undef;
    const kind = if (ty.is(V.undef)) "classic" else try vm.string(ty);
    const function = eq(kind, "function");
    const file = eq(kind, "classic") or eq(kind, "file");
    if (!function and !file and !eq(kind, "string")) return vm.typeError("Invalid worker type");
    if (if (function) !ops.callable(script) else !script.isString()) return vm.typeError("Invalid worker source");
    const proto = try vm.get(target, "prototype");
    const fallback = try vm.get(callee, "prototype");
    const filename = if (file) try vm.valueText(a, script) else try a.dupe(u8, "<worker>");
    errdefer a.free(filename);
    const source = if (file) blk: {
        const dir = shell.file_dir orelse return vm.fail(.err, "File access disabled");
        if (std.mem.findScalar(u8, filename, 0) != null) return vm.typeError("Invalid worker file name");
        break :blk dir.readFileAlloc(vm.clockIo(), filename, a, .limited(64 * 1024 * 1024)) catch return vm.fail(.err, "Cannot load worker script");
    } else if (function) blk: {
        // An own toString could return text that was never compiled.
        if (!vm.options.permissions.eval and Object.from(script).data != .function) return vm.typeError("Expected a script function");
        const body = if (vm.options.permissions.eval) try vm.valueText(vm.temp(), script) else Object.from(script).data.function.code.source;
        break :blk try std.mem.concat(a, u8, &.{ "(", body, "\n)" });
    } else blk: {
        try vm.requireEval();
        break :blk try vm.valueText(a, script);
    };
    errdefer a.free(source);
    const initial = if (function) try captureArgs(vm, opts) else null;
    errdefer if (initial) |m| m.deinit();
    const group = try vm.shareLimits();
    if (group) |g| if (!g.takeWorker()) return vm.rangeError("Worker limit reached");
    const ch = try a.create(Endpoint);
    errdefer a.destroy(ch);
    ch.* = .{
        .io = vm.clockIo(),
        .source = source,
        .filename = filename,
        .arguments = initial,
        .options = .{ .dialect = vm.options.dialect, .async_stack_traces = vm.options.async_stack_traces, .expose_async_hooks = vm.options.expose_async_hooks, .expose_fast_api = vm.options.expose_fast_api, .turbo_fast_api_calls = vm.options.turbo_fast_api_calls, .wasm_test_streaming = vm.options.wasm_test_streaming, .experimental_stack_trace_frames = vm.options.experimental_stack_trace_frames, .builtins_in_stack_traces = vm.options.builtins_in_stack_traces, .efficiency_mode = vm.options.efficiency_mode, .battery_saver_mode = vm.options.battery_saver_mode, .io = vm.clockIo(), .time_zone = vm.options.time_zone, .locale = vm.options.locale, .date_compat = vm.options.date_compat, .normalize_wellformed = vm.options.normalize_wellformed, .module_dir = vm.options.module_dir, .jit = vm.options.jit, .inline_counters = vm.options.inline_counters, .threshold = vm.options.threshold, .adaptive_osr = vm.options.adaptive_osr, .fuel = vm.options.fuel, .max_heap_bytes = vm.options.max_heap_bytes, .max_call_depth = vm.options.max_call_depth, .max_managed_stack_bytes = vm.options.max_managed_stack_bytes, .permissions = workerPermissions(vm), .max_workers = vm.options.max_workers, .group = group, .parent_interrupt = vm.options.parent_interrupt orelse vm.options.interrupt },
        .dir = shell.file_dir,
        .allow_write = shell.allow_write,
        .expose_gc = shell.expose_gc,
        .restricted = shell.restricted,
    };
    const obj = try vm.heap.object(if (proto.isObject()) proto else fallback, .{ .worker = shell.workers.items.len });
    try Object.from(obj).itemList().append(vm.heap.payloadAllocator(), V.undef);
    try vm.retain(obj);
    errdefer vm.release(obj);
    try shell.workers.ensureUnusedCapacity(vm.a, 1);
    const thread = std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, Endpoint.entry, .{ch}) catch return vm.fail(.err, "Cannot start worker");
    shell.workers.appendAssumeCapacity(.{ .object = obj, .channel = ch, .thread = thread });
    return obj;
}

pub fn install(shell: *Shell, vm: *VM, global: V) Error!void {
    const proto = try vm.object(.object, .ordinary);
    const ctor = try @import("buffers.zig").ctor(vm, proto, .worker, "Worker", 0, V.undef);
    try vm.builtin(global, "Worker", ctor);
    try b.methods(vm, proto, .worker, &.{
        .{ "terminate", 0 }, .{ "terminateAndWait", 0 }, .{ "postMessage", 0 }, .{ "getMessage", 0 },
    });
    const d8 = vm.options.dialect.d8;
    if (d8) for ([_]mem.Name{ "terminate", "terminateAndWait", "postMessage", "getMessage" }) |method| {
        Object.from(proto).props.descriptorPtr(method).?.enumerable = true;
    };
    try Object.from(proto).put(vm.a, "onmessage", .{
        .accessor = true,
        .writable = false,
        .get = try b.native(vm, .worker, if (d8) "" else "get onmessage", 0, V.no),
        .set = try b.native(vm, .worker, if (d8) "" else "set onmessage", if (d8) 0 else 1, V.nil),
    });
    if (shell.endpoint != null) {
        try vm.builtin(global, "postMessage", try b.native(vm, .worker, "postMessage", 0, V.yes));
        try vm.builtin(global, "close", try b.native(vm, .worker, "close", 0, V.yes));
        if (shell.file_dir != null) try vm.builtin(global, "importScripts", try vm.get(global, "load"));
    }
}

pub fn invoke(vm: *VM, n: mem.Native, callee: V, this: V, args: []const V, target: V) Error!V {
    const shell = Shell.host(vm);
    if (eq(n.name, "Worker")) return create(vm, callee, args, target);
    if (n.data.is(V.yes)) {
        const ch = shell.endpoint.?;
        if (eq(n.name, "close")) {
            ch.terminate();
            return error.Terminated;
        }
        const msg = try clone.encode(vm, a, &.{arg(args, 0)}, arg(args, 1), true);
        errdefer msg.deinit();
        try ch.flush();
        try ch.send(.{ .message = msg });
        return V.undef;
    }
    if (!this.isObject() or Object.from(this).data != .worker) return vm.typeError("Invalid worker receiver");
    const obj = Object.from(this);
    const id = obj.data.worker;
    const ch = shell.workers.items[id].channel;
    if (n.data.is(V.no)) return obj.itemSlice()[0];
    if (n.data.is(V.nil)) {
        if (ops.callable(arg(args, 0))) obj.itemSlice()[0] = args[0];
    } else if (eq(n.name, "getMessage")) {
        while (try ch.receive(vm, true)) |packet| {
            defer packet.deinit();
            if (packet == .message) return packet.message.decode(vm);
            try packet.forward(vm);
        }
    } else if (eq(n.name, "postMessage")) {
        // Both transfer lists and object graphs may contain getters which
        // send messages, start more workers, or terminate this worker.
        const msg = try clone.encode(vm, a, &.{arg(args, 0)}, arg(args, 1), true);
        errdefer msg.deinit();
        ch.mutex.lockUncancelable(ch.io);
        defer ch.mutex.unlock(ch.io);
        if (ch.done or ch.stop.load(.acquire)) {
            msg.deinit();
        } else {
            try ch.load(msg.bytes.len);
            errdefer ch.unload(msg.bytes.len);
            try ch.incoming.push(msg);
            ch.cond.broadcast(ch.io);
        }
    } else {
        ch.terminate();
        if (eq(n.name, "terminateAndWait")) shell.workers.items[id].join();
    }
    return V.undef;
}

fn deliver(vm: *VM, receiver: V, handler: V, msg: Message) Error!void {
    const event = try vm.object(.object, .ordinary);
    try vm.put(event, "data", try msg.decode(vm));
    _ = vm.call(handler, receiver, &.{event}) catch |err| blk: {
        if (err != error.Exception) return err;
        try Shell.reportException(vm);
        break :blk V.undef;
    };
    try vm.drainJobs();
}

const Pump = struct { pending: bool = false, progress: bool = false, listening: bool = false };

/// Deliver one packet from each queue on this turn, allowing other
/// workers, timers and async waiters to make progress under load.
pub fn pump(shell: *Shell, vm: *VM) Error!Pump {
    var result = Pump{};
    const n = shell.workers.items.len;
    for (0..n) |i| {
        const handle = shell.workers.items[i];
        const cb = Object.from(handle.object).itemSlice()[0];
        if (!ops.callable(cb)) continue;
        if (try handle.channel.receive(vm, false)) |packet| {
            defer packet.deinit();
            result.progress = true;
            if (packet == .message) try deliver(vm, handle.object, cb, packet.message) else try packet.forward(vm);
        }
        if (handle.channel.pending()) result.pending = true;
    }
    if (shell.endpoint) |ch| {
        const global = vm.globalObject();
        const cb = try vm.get(global, "onmessage");
        if (ops.callable(cb)) {
            result.pending = true;
            result.listening = true;
            ch.mutex.lockUncancelable(ch.io);
            const msg = ch.incoming.pop();
            if (msg) |m| ch.unload(m.bytes.len);
            ch.mutex.unlock(ch.io);
            if (msg) |message| {
                defer message.deinit();
                result.progress = true;
                try deliver(vm, global, cb, message);
            }
        }
        try ch.flush();
    }
    return result;
}
