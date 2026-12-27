//! Cooperative CPU profiling for the standalone shell. A profile samples
//! at VM safepoints and at explicit d8.profiler.triggerSample() calls.
//! Store a call tree of immutable UTF-8 names, never a pointer into JS
//! registers, executable code, or a worker's source buffer.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const text = @import("text.zig");
const stack = @import("error_stack.zig");
const Allocator = std.mem.Allocator;
const Name = []const u8;

pub const State = struct {
    enabled: bool = false,
    listener: V = V.undef,
    recording: ?*Recording = null,

    pub fn deinit(state: *State, a: Allocator) void {
        if (state.recording) |rec| rec.destroy(a);
        state.recording = null;
    }
};

const Frame = struct {
    functionName: Name,
    lineNumber: i64 = -1,
    columnNumber: i64 = -1,
    scriptId: u32 = 0,
    url: Name = "",

    fn same(a: Frame, b: Frame) bool {
        return a.scriptId == b.scriptId and a.lineNumber == b.lineNumber and
            a.columnNumber == b.columnNumber and text.eq(a.functionName, b.functionName);
    }
};

const Node = struct {
    id: u32,
    callFrame: Frame,
    children: std.ArrayList(u32) = .empty,
    hits: usize = 0,
};
const WireNode = struct {
    id: u32,
    hitCount: usize,
    callFrame: Frame,
    children: ?[]const u32,
};

fn now(vm: *VM) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(vm.clockIo()).nanoseconds, std.time.ns_per_us));
}

const Recording = struct {
    arena: std.heap.ArenaAllocator,
    start: i64,
    last: i64,
    scripts: std.StringHashMapUnmanaged(u32) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    samples: std.ArrayList(u32) = .empty,
    deltas: std.ArrayList(i64) = .empty,

    fn destroy(rec: *Recording, a: Allocator) void {
        rec.arena.deinit();
        a.destroy(rec);
    }

    fn child(rec: *Recording, parent: u32, frame: Frame) Error!u32 {
        const a = rec.arena.allocator();
        for (rec.nodes.items[parent - 1].children.items) |id| {
            if (frame.same(rec.nodes.items[id - 1].callFrame)) return id;
        }
        const id = std.math.cast(u32, rec.nodes.items.len + 1) orelse return error.OutOfMemory;
        var owned = frame;
        owned.functionName = try a.dupe(u8, frame.functionName);
        try rec.nodes.ensureUnusedCapacity(a, 1);
        try rec.nodes.items[parent - 1].children.append(a, id);
        rec.nodes.appendAssumeCapacity(.{ .id = id, .callFrame = owned });
        return id;
    }

    fn frameFor(rec: *Recording, vm: *VM, site: stack.Site) Error!Frame {
        const a = rec.arena.allocator();
        var frame = Frame{ .functionName = if (site.name.isString()) try text.utf8(vm.temp(), site.name.bytes()) else "" };
        const file = if (site.url.isString()) site.url else site.file;
        if (!file.isString()) return frame;
        const url = try text.utf8(vm.temp(), file.bytes());
        if (rec.scripts.getEntry(url)) |entry| {
            frame.url = entry.key_ptr.*;
            frame.scriptId = entry.value_ptr.*;
        } else {
            frame.url = try a.dupe(u8, url);
            frame.scriptId = rec.scripts.count() + 1;
            try rec.scripts.put(a, frame.url, frame.scriptId);
        }
        if (site.enclosing_line.isNumber() and site.enclosing_line.asNum() > 0) {
            frame.lineNumber = @as(i64, @intFromFloat(site.enclosing_line.asNum())) - 1;
            frame.columnNumber = @as(i64, @intFromFloat(site.enclosing_column.asNum())) - 1;
        } else if (std.mem.startsWith(u8, url, "wasm://") and site.position.isNumber()) {
            frame.lineNumber = 0;
            frame.columnNumber = @intFromFloat(site.position.asNum());
        }
        return frame;
    }

    fn sample(rec: *Recording, vm: *VM, time: i64, explicit: bool) Error!void {
        const sites = try stack.profile(vm);
        var i = sites.len;
        var id: u32 = 1;
        while (i > 0) {
            i -= 1;
            id = try rec.child(id, try rec.frameFor(vm, sites[i]));
        }
        if (explicit) id = try rec.child(id, .{ .functionName = "triggerSample" });
        const a = rec.arena.allocator();
        try rec.samples.ensureUnusedCapacity(a, 1);
        try rec.deltas.append(a, time - rec.last);
        rec.samples.appendAssumeCapacity(id);
        rec.nodes.items[id - 1].hits += 1;
        rec.last = time;
    }

    pub fn poll(rec: *Recording, vm: *VM) Error!void {
        const t = now(vm);
        if (t - rec.last >= std.time.us_per_ms) try rec.sample(vm, t, false);
    }

    fn json(rec: *Recording, vm: *VM) Error!V {
        const nodes = try vm.temp().alloc(WireNode, rec.nodes.items.len);
        for (rec.nodes.items, nodes) |node, *wire| {
            wire.* = .{
                .id = node.id,
                .hitCount = node.hits,
                .callFrame = node.callFrame,
                .children = if (node.children.items.len != 0) node.children.items else null,
            };
        }
        return vm.utf8String(try std.json.Stringify.valueAlloc(vm.temp(), .{
            .nodes = nodes,
            .startTime = rec.start,
            .endTime = now(vm),
            .samples = rec.samples.items,
            .timeDeltas = rec.deltas.items,
        }, .{ .emit_null_optional_fields = false }));
    }
};

pub fn control(vm: *VM, start: bool) Error!V {
    const state = &vm.realm.profiler;
    if (!state.enabled) return V.undef;
    if (start) {
        if (state.recording) |rec| {
            try rec.sample(vm, now(vm), false);
        } else {
            const rec = try vm.a.create(Recording);
            const t = now(vm);
            rec.* = .{ .arena = .init(vm.a), .start = t, .last = t };
            errdefer rec.destroy(vm.a);
            try rec.nodes.append(rec.arena.allocator(), .{ .id = 1, .callFrame = .{ .functionName = "(root)" } });
            try rec.sample(vm, now(vm), false);
            state.recording = rec;
        }
    } else if (state.recording) |rec| {
        // The listener may synchronously start another profile.
        state.recording = null;
        defer rec.destroy(vm.a);
        if (!state.listener.is(V.undef)) _ = try vm.call(state.listener, V.undef, &.{try rec.json(vm)});
    }
    return V.undef;
}

fn setListener(vm: *VM, _: V, args: []const V) Error!V {
    const cb = @import("builtins.zig").arg(args, 0);
    if (!@import("operations.zig").callable(cb)) return vm.fail(.err, "The OnProfileEnd listener has to be a function");
    vm.realm.profiler.listener = cb;
    return V.undef;
}

fn trigger(vm: *VM, _: V, _: []const V) Error!V {
    if (vm.realm.profiler.recording) |rec| try rec.sample(vm, now(vm), true);
    return V.undef;
}

pub fn install(vm: *VM, d8: V) Error!void {
    const profiler = try vm.object(.object, .ordinary);
    try vm.put(profiler, "setOnProfileEndListener", try @import("shell.zig").Shell.publicFunction(vm, "setOnProfileEndListener", 0, setListener));
    try vm.put(profiler, "triggerSample", try @import("shell.zig").Shell.publicFunction(vm, "triggerSample", 0, trigger));
    try vm.put(d8, "profiler", profiler);
    vm.realm.profiler.enabled = true;
}
