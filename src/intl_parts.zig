//! Shared output for the Intl formatting APIs. Each partition retains the
//! unit and range source so that format() and formatToParts() always agree.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Object = @import("heap.zig").Object;
const Name = []const u8;
const eq = @import("text.zig").eq;
pub const Part = struct {
    kind: Name,
    value: Name,
    unit: Name = "",
    source: Name = "",
};
pub const Parts = struct {
    list: std.ArrayList(Part) = .empty,
    pub fn add(p: *Parts, vm: *VM, kind: Name, value: Name) Error!void {
        if (value.len != 0 or eq(kind, "element")) try p.list.append(vm.temp(), .{ .kind = kind, .value = value });
    }
    pub fn literal(p: *Parts, vm: *VM, value: Name) Error!void {
        try p.add(vm, "literal", value);
    }
    pub fn append(p: *Parts, vm: *VM, items: []const Part) Error!void {
        try p.list.appendSlice(vm.temp(), items);
    }
    pub fn join(p: Parts, vm: *VM) Error!Name {
        var out: std.ArrayList(u8) = .empty;
        for (p.list.items) |part| try out.appendSlice(vm.temp(), part.value);
        return out.items;
    }
    pub fn result(p: Parts, vm: *VM, as_parts: bool) Error!V {
        if (!as_parts) return vm.str(try p.join(vm));
        const out = try vm.array(&.{});
        for (p.list.items) |part| {
            const field = try vm.object(.object, .ordinary);
            try vm.put(field, "type", try vm.str(part.kind));
            try vm.put(field, "value", try vm.str(part.value));
            if (part.unit.len != 0) try vm.put(field, "unit", try vm.str(part.unit));
            if (part.source.len != 0) try vm.put(field, "source", try vm.str(part.source));
            try Object.from(out).append(&vm.heap, field);
        }
        return out;
    }
};
pub fn interpolate(vm: *VM, pattern: Name, values: []const Name) Error!Name {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < pattern.len) {
        if (pattern.len - i >= 3 and pattern[i] == '{' and pattern[i + 2] == '}' and std.ascii.isDigit(pattern[i + 1]) and pattern[i + 1] - '0' < values.len) {
            try out.appendSlice(vm.temp(), values[pattern[i + 1] - '0']);
            i += 3;
        } else {
            try out.append(vm.temp(), pattern[i]);
            i += 1;
        }
    }
    return out.items;
}
