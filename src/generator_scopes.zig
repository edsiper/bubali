//! Debug mirrors for suspended generators. Bytecode registers can be
//! reused after a block ends, so a name is only visible within its live
//! interval. Mirrors own copies. Edits walk the live slots a second time.
const std = @import("std");
const rt = @import("vm.zig");
const bc = @import("bytecode.zig");
const mem = @import("heap.zig");
const builtins = @import("builtins.zig");
const V = bc.Value;
const Cell = @import("value.zig").Cell;
const VM = rt.Engine;
const Object = mem.Object;
const Error = rt.Error;
const Name = mem.Name;
const eq = @import("text.zig").eq;
const Kind = enum(u8) { global = 0, local = 1, closure = 3, caught = 4, block = 5, script = 6, module = 8 };

pub const Layout = struct {
    pub const Local = struct {
        name: Name,
        slot: bc.Index,
        depth: u32,
        declaration: u32,
        first: bc.Index,
        limit: bc.Index = bc.none,
        range: [2]u32,
        caught: bool = false,
        context: bool = false,

        pub fn earlier(_: void, a: Local, b: Local) bool {
            return if (a.depth == b.depth) a.declaration < b.declaration else a.depth < b.depth;
        }

        fn active(item: Local, pc: bc.Index) bool {
            return item.slot != bc.none and item.first <= pc and pc < item.limit;
        }
    };
    pub const Field = struct { name: Name, slot: bc.Index };
    pub const Outer = struct {
        kind: Kind,
        fields: []const Field,
        name: Name,
        range: [2]u32,
    };
    locals: []const Local,
    outer: []const Outer,
};

const Scope = struct {
    kind: Kind,
    depth: u32 = 0,
    parent: ?*const Layout.Outer = null,
};

const View = struct {
    owner: *Object,
    task: *mem.Suspension,
    realm: *rt.Realm,
    code: *bc.Code,
    layout: *const Layout,
    pc: bc.Index,

    fn open(vm: *VM, input: V) ?View {
        if (!input.isObject()) return null;
        const owner = Object.from(input);
        if (owner.data != .generator) return null;
        const g = owner.data.generator;
        if ((g.state != .start and g.state != .suspended) or !g.callee.isObject() or g.pc == 0) return null;
        const callee = Object.from(g.callee);
        if (callee.data != .function) return null;
        const code = callee.data.function.code;
        return .{
            .owner = owner,
            .task = g,
            .realm = callee.realm orelse vm.realm,
            .code = code,
            .layout = code.tables().generator_layout orelse return null,
            .pc = g.pc - 1,
        };
    }

    // Nested live intervals form a stack, even when sibling blocks
    // happen to use the same register numbers.
    fn find(self: View, index: usize, length: *usize) ?Scope {
        var current: usize = 0;
        var depth: u32 = bc.none;
        var i = self.layout.locals.len;
        while (i > 0) {
            i -= 1;
            const item = self.layout.locals[i];
            if (!item.active(self.pc) or item.depth == 0 or depth == item.depth) continue;
            depth = item.depth;
            if (index == current) return .{ .kind = if (item.caught) .caught else .block, .depth = depth };
            current += 1;
        }
        if (index == current) return .{ .kind = .local };
        current += 1;
        for (self.layout.outer) |*outer| {
            if (index == current) return .{ .kind = outer.kind, .parent = outer };
            current += 1;
        }
        length.* = current + 2;
        if (index == current) return .{ .kind = .script };
        if (index == current + 1) return .{ .kind = .global };
        return null;
    }

    fn select(self: View, index: V) ?Scope {
        if (!index.isSmallInteger() or index.asNum() < 0) return null;
        var length: usize = 0;
        return self.find(@intFromFloat(index.asNum()), &length);
    }

    fn localSlot(self: View, slot: bc.Index, write: ?*VM) ?*V {
        if (slot >= self.task.registers.len) return null;
        const value = &self.task.registers[slot];
        if (!self.code.isBoxed(slot)) return value;
        if (value.tag() != .cell) return null;
        if (write) |vm| vm.heap.rememberCell(value.ptr(Cell));
        return &value.ptr(Cell).value;
    }

    fn outerSlot(self: View, slot: bc.Index, write: ?*VM) ?*V {
        const captures = Object.from(self.task.callee).data.function.context.captures;
        if (slot >= captures.len or captures[slot].tag() != .cell) return null;
        if (write) |vm| vm.heap.rememberCell(captures[slot].ptr(Cell));
        return &captures[slot].ptr(Cell).value;
    }
};

pub fn count(vm: *VM, input: V) V {
    const view = View.open(vm, input) orelse return V.zero;
    var n: usize = 0;
    _ = view.find(std.math.maxInt(usize), &n);
    return V.int(n);
}

fn snapshot(vm: *VM, mirror: V, name: Name, slot: ?*V) Error!void {
    if (slot) |value| if (!value.is(V.empty)) return vm.put(mirror, name, value.*);
    const getter = try builtins.native(vm, .debugger_unavailable, "", 0, try vm.str(name));
    try Object.from(mirror).put(vm.a, name, .{ .accessor = true, .writable = false, .get = getter });
}

pub fn details(vm: *VM, input: V, index: V) Error!V {
    const view = View.open(vm, input) orelse return V.undef;
    const scope = view.select(index) orelse return V.undef;
    const mirror = if (scope.kind == .global) view.realm.global else try vm.heap.object(V.nil, .ordinary);
    var parts = [_]V{ V.int(@backingInt(scope.kind)), mirror, V.undef, V.undef, V.undef, V.undef };
    var name = view.code.name;
    var range = [2]usize{ 0, 0 };
    if (scope.parent) |parent| {
        for (parent.fields) |field| try snapshot(vm, mirror, field.name, view.outerSlot(field.slot, null));
        name = parent.name;
        range = .{ parent.range[0], parent.range[1] };
    } else if (scope.kind == .script) {
        for (view.realm.lexical_order.items) |key| if (view.realm.lexical.getPtr(key)) |binding| {
            try snapshot(vm, mirror, key, &binding.value);
        };
    } else if (scope.kind != .global) {
        var context = scope.kind == .caught;
        for (view.layout.locals) |item| {
            if (item.depth != scope.depth or !item.active(view.pc)) continue;
            try snapshot(vm, mirror, item.name, view.localSlot(item.slot, null));
            context = context or item.context;
            if (item.range[1] != 0) range = .{ item.range[0], item.range[1] };
        }
        if (!context) {
            range = .{ 0, 0 };
        } else if (view.code.owner) |program| {
            parts[5] = view.task.callee;
            if (scope.kind == .local) {
                const start = program.script.offsetOf(view.code.source);
                range = .{ start + view.code.params_offset, start + view.code.source.len };
            }
        }
    }
    if (range[1] > range[0]) if (view.code.owner) |program| {
        parts[2] = try vm.str(name);
        for (range, 3..) |byte, i| parts[i] = V.int((try program.script.location(program.arena.allocator(), byte)).offset);
    };
    return vm.array(&parts);
}

pub fn set(vm: *VM, args: *const [4]V) V {
    const view = View.open(vm, args[0]) orelse return V.no;
    const scope = view.select(args[1]) orelse return V.no;
    if (!args[2].isString() or scope.kind == .global) return V.no;
    const key = args[2].bytes();
    const value = args[3];
    if (scope.kind == .script) {
        const binding = view.realm.lexical.getPtr(key) orelse return V.no;
        if (view.realm.binding_watches != null) @import("jit_global.zig").replaced(view.realm, key, true);
        binding.value = value;
        binding.changed = true;
        binding.double_hint = false;
        view.realm.advanceGlobals();
        return V.yes;
    }
    var dest: ?*V = null;
    if (scope.parent) |parent| {
        for (parent.fields) |field| if (eq(field.name, key)) {
            dest = view.outerSlot(field.slot, vm);
            break;
        };
    } else {
        for (view.layout.locals) |item| if (item.depth == scope.depth and item.active(view.pc) and eq(item.name, key)) {
            dest = view.localSlot(item.slot, vm);
            break;
        };
    }
    const slot = dest orelse return V.no;
    view.owner.remember();
    slot.* = value;
    return V.yes;
}
