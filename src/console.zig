//! Shell console. Every realm owns its timer names. Converting a label can
//! call user code, so finish conversion before borrowing a map entry.
const std = @import("std");
const Io = std.Io;
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Name = mem.Name;
const text = @import("text.zig");
const eq = text.eq;
const b = @import("builtins.zig");
const ops = @import("operations.zig");
const V = @import("value.zig").Value;

pub const State = struct {
    string: V = V.undef,
    parse_int: V = V.undef,
    parse_float: V = V.undef,
    timers: std.StringHashMapUnmanaged(Io.Timestamp) = .empty,
    pub fn deinit(state: *State, a: std.mem.Allocator) void {
        var keys = state.timers.keyIterator();
        while (keys.next()) |key| a.free(key.*);
        state.timers.deinit(a);
    }
};

pub fn install(vm: *VM) Error!void {
    vm.realm.console.string = try vm.get(vm.realm.global, "String");
    try vm.builtin(vm.realm.global, "console", try make(vm, true));
    try installOutput(vm, "print");
    try installOutput(vm, "printErr");
}

pub fn installOutput(vm: *VM, name: Name) Error!void {
    const fun = try b.native(vm, .console, name, 0, V.undef);
    if (vm.options.dialect.d8) {
        const obj = mem.Object.from(fun);
        const prototype = try vm.object(.object, .ordinary);
        obj.data.native.constructible = true;
        try obj.put(vm.a, "prototype", .{ .value = prototype, .enumerable = false, .configurable = false });
        try vm.builtin(prototype, "constructor", fun);
        try vm.put(vm.realm.global, name, fun);
    } else try vm.builtin(vm.realm.global, name, fun);
}

fn make(vm: *VM, root: bool) Error!V {
    const console = if (vm.options.dialect.d8)
        try vm.heap.object(try vm.object(.object, .ordinary), .ordinary)
    else
        try vm.object(.object, .ordinary);
    if (root or !vm.options.dialect.d8) try b.tagObject(vm, console, "console");
    const obj = mem.Object.from(console);
    if (vm.options.dialect.d8) obj.array_flags.console = if (root) .root else .context;
    const names: []const Name = if (root) &.{ "debug", "error", "info", "log", "warn", "dir", "dirxml", "table", "trace", "group", "groupCollapsed", "groupEnd", "clear", "count", "countReset", "assert", "profile", "profileEnd", "time", "timeLog", "timeEnd", "timeStamp" } else &.{ "dir", "dirxml", "table", "groupEnd", "clear", "count", "countReset", "profile", "profileEnd", "debug", "error", "info", "log", "warn", "trace", "group", "groupCollapsed", "time", "timeLog", "timeEnd", "timeStamp", "assert" };
    for (names) |name| try obj.put(vm.a, name, .{ .value = try b.native(vm, .console, name, 0, V.undef) });
    if (root) try obj.put(vm.a, "context", .{ .value = try b.native(vm, .console, "context", 1, V.undef) });
    return console;
}

fn timing(vm: *VM, name: Name, args: []const V) Error!V {
    const label = if (args.len == 0) "default" else try vm.string(args[0]);
    const now = try vm.guestTimer();
    const timers = &vm.realm.console.timers;
    const out = vm.options.output;
    if (eq(name, "time")) {
        if (timers.contains(label)) {
            if (out) |w| try w.print("console.time: Timer '{s}' already exists\n", .{try text.utf8(vm.temp(), label)});
        } else {
            const a = vm.heap.payloadAllocator();
            const key = try a.dupe(u8, label);
            errdefer a.free(key);
            try timers.put(a, key, now);
        }
        return V.undef;
    }
    const start = if (eq(name, "timeStamp")) vm.started else timers.get(label) orelse {
        if (out) |w| try w.print("console.{s}: Timer '{s}' does not exist\n", .{ name, try text.utf8(vm.temp(), label) });
        return V.undef;
    };
    if (eq(name, "timeEnd")) {
        if (timers.fetchRemove(label)) |entry| vm.heap.payloadAllocator().free(entry.key);
    }
    if (out) |w| {
        const ms = @as(f64, @floatFromInt(now.nanoseconds - start.nanoseconds)) / 1e6;
        try w.print("console.{s}: {s}, {d:.6}\n", .{ name, try text.utf8(vm.temp(), label), ms });
    }
    return V.undef;
}

pub fn hostOutput(name: Name) bool {
    return eq(name, "write") or eq(name, "print") or eq(name, "printErr");
}

// The d8 console keeps its format string in the output. It converts the
// corresponding arguments before handing them to the shell. A %s result
// may itself contain specifiers, which consume arguments before the rest
// of the original format. Each nested conversion consumes an argument.
fn format(vm: *VM, inputs: []const V, start: usize) Error![]const V {
    if (inputs.len <= start + 1 or !inputs[start].isString()) return inputs;
    var rest = inputs[start].bytes();
    if (std.mem.findScalar(u8, rest, '%') == null) return inputs;
    const values = try vm.temp().dupe(V, inputs);
    var pending: std.ArrayList(Name) = .empty;
    var i = start + 1;
    const state = &vm.realm.console;
    while (i < values.len) {
        const pos = std.mem.findScalar(u8, rest, '%') orelse rest.len;
        if (pos + 1 >= rest.len) {
            rest = pending.pop() orelse break;
            continue;
        }
        const spec = rest[pos + 1];
        rest = rest[pos + 2 ..];
        const value = values[i];
        switch (spec) {
            's' => {
                const s = if (value.isString()) value else try vm.call(state.string, V.undef, &.{value});
                values[i] = s;
                if (std.mem.findScalar(u8, s.bytes(), '%') != null) {
                    if (rest.len != 0) try pending.append(vm.temp(), rest);
                    rest = s.bytes();
                }
            },
            'i', 'd', 'f' => {
                values[i] = if (value.tag() == .symbol)
                    V.num(text.nan)
                else if (spec == 'f')
                    try vm.call(state.parse_float, V.undef, &.{value})
                else
                    try vm.call(state.parse_int, V.undef, &.{ value, V.int(10) });
            },
            'o', 'O', 'c', '_' => {},
            else => continue,
        }
        i += 1;
    }
    return values;
}

pub fn invoke(vm: *VM, name: Name, inputs: []const V) Error!V {
    const assertion = eq(name, "assert");
    if (assertion and ops.truthy(b.arg(inputs, 0))) return V.undef;
    const log = eq(name, "log") or eq(name, "info") or eq(name, "error") or eq(name, "warn") or eq(name, "debug");
    const formatting = log or assertion or eq(name, "group") or eq(name, "groupCollapsed") or eq(name, "trace");
    const args = if (vm.options.dialect.d8 and formatting) try format(vm, inputs, @intFromBool(assertion)) else inputs;
    if (eq(name, "context")) return make(vm, false);
    if (eq(name, "profile") or eq(name, "profileEnd")) return @import("shell_profile.zig").control(vm, eq(name, "profile"));
    if (std.mem.startsWith(u8, name, "time")) return timing(vm, name, args);
    const err = vm.options.error_output orelse vm.options.output;
    if (eq(name, "trace")) {
        if (err) |w| try w.print("{s}\n", .{try text.utf8(vm.temp(), try @import("error_stack.zig").trace(vm))});
        return V.undef;
    }
    const plain = hostOutput(name) or eq(name, "log");
    // Inspector-only methods have no sink in the standalone shell.
    if (!plain and !assertion and !log) return V.undef;
    const out = if (eq(name, "printErr") or eq(name, "error")) err else vm.options.output;
    if (vm.options.dialect.d8) {
        // d8 writes each value as it is converted. A nested print can
        // therefore appear in the middle of the line. Its print helpers
        // terminate even an interrupted line, unlike console.log or write.
        if (out) |w| if (!plain) try w.print("console.{s}: ", .{name});
        for (args, 0..) |value, i| {
            if (out) |w| if (i != 0) try w.writeByte(' ');
            const s = if (value.tag() == .symbol) ops.symbolDescription(value) orelse "undefined" else vm.string(value) catch |failure| {
                if (out) |w| if (eq(name, "print") or eq(name, "printErr")) try w.writeByte('\n');
                return failure;
            };
            try vm.work(8 * s.len);
            if (out) |w| try w.writeAll(try text.utf8(vm.temp(), s));
        }
        if (out) |w| if (!eq(name, "write")) try w.writeByte('\n');
        if (assertion) return vm.fail(.err, "console.assert failed");
        return V.undef;
    }
    // Convert the complete line first. A getter or toString can print
    // recursively or throw, and must not leave half of this line behind.
    const strings = try vm.temp().alloc(Name, args.len);
    for (args, strings) |value, *s| {
        s.* = if (value.tag() == .symbol) ops.symbolDescription(value) orelse "undefined" else try vm.string(value);
    }
    if (out) |w| {
        if (!plain) try w.print("console.{s}: ", .{name});
        for (strings, 0..) |s, i| {
            if (i != 0) try w.writeByte(' ');
            try vm.work(8 * s.len);
            try w.writeAll(try text.utf8(vm.temp(), s));
        }
        if (!eq(name, "write")) try w.writeByte('\n');
    }
    if (assertion) return vm.fail(.err, "console.assert failed");
    return V.undef;
}
