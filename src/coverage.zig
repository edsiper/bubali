//! Diagnostic coverage counters. Instrumented functions enter through
//! bytecode shared by the interpreter and native tiers. Counters belong
//! to the compiled script and survive the last closure until collection.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = bc.Value;
const Object = @import("heap.zig").Object;

pub const Span = struct {
    start: u32,
    end: u32,
    count: u32 = 0,
    fn before(_: void, a: Span, b: Span) bool {
        return if (a.start != b.start) a.start < b.start else a.end > b.end;
    }
};

pub const Function = struct {
    span: Span,
    blocks: []Span,
    instrumented: bool,
    block_counters: bool,
    resumed: bool = false,
    fn calls(info: *const Function) u32 {
        return @max(info.span.count, @as(u32, @intFromBool(info.resumed)));
    }
};

// A debugger can enable counters after a script was compiled. Keep its
// existing code live and count actual entries, independently of loop heat.
pub fn previousEntry(vm: *VM, code: *bc.Code) void {
    const info = code.coverage orelse return;
    if (!info.instrumented) hit(vm, code, 0);
}

pub fn compatible(vm: *VM, code: *bc.Code) bool {
    return switch (vm.options.dialect.coverage) {
        .off => code.coverage == null or !code.coverage.?.instrumented,
        .precise => code.coverage != null and code.coverage.?.instrumented,
        .block => code.coverage != null and code.coverage.?.block_counters,
    };
}

pub fn hit(vm: *VM, code: *bc.Code, slot: bc.Index) void {
    const mode = vm.options.dialect.coverage;
    if (mode == .off) return;
    const info = code.coverage orelse return;
    if (slot == 0) {
        info.span.count +|= 1;
        code.owner.?.coverage_pending = true;
    } else if (mode == .block) info.blocks[slot - 1].count +|= 1;
}

// A resumed generator is active but .next() does not invoke the function
// a second time. If it spans a reporting interval, show it once.
pub fn resumeTask(vm: *VM, code: *bc.Code) void {
    if (vm.options.dialect.coverage == .off) return;
    code.coverage.?.resumed = true;
    code.owner.?.coverage_pending = true;
}

fn reset(code: *bc.Code) void {
    if (code.coverage) |info| {
        info.span.count = 0;
        info.resumed = false;
        for (info.blocks) |*span| span.count = 0;
    }
    for (code.children) |child| reset(child);
}

fn clear(vm: *VM) void {
    for (vm.programs.items) |root| {
        root.owner.?.coverage_pending = false;
        reset(root);
    }
}

pub fn toggle(vm: *VM, op: bc.ShellIntrinsic, input: V) Error!V {
    clear(vm);
    vm.options.dialect.coverage = if (!@import("operations.zig").truthy(input)) .off else if (op == .DebugTogglePreciseCoverage) .precise else .block;
    return V.undef;
}

const Spans = std.ArrayList(Span);

// Collapse adjacent regions with the same count. A nested range inherits
// its parent's count unless an edge into it was taken a different number
// of times. Equal starts are sorted with the enclosing region first.
fn regions(vm: *VM, info: *Function, parent: Span, out: *Spans) Error!void {
    const a = vm.temp();
    const sorted = try a.dupe(Span, info.blocks);
    std.mem.sort(Span, sorted, {}, Span.before);
    var stack: Spans = .empty;
    try stack.append(a, parent);
    const first = out.items.len;
    var i: usize = 0;
    while (i < sorted.len) {
        var span = sorted[i];
        i += 1;
        while (i < sorted.len and span.start == sorted[i].start and span.end == sorted[i].end) : (i += 1)
            span.count +|= sorted[i].count;
        while (stack.items.len > 1 and span.start >= stack.items[stack.items.len - 1].end) _ = stack.pop();
        const enclosing = stack.items[stack.items.len - 1];
        if (span.start < parent.start or span.end > parent.end or span.end <= span.start) continue;
        try stack.append(a, span);
        if (enclosing.count == span.count) continue;
        if (out.items.len > first) {
            const prev = &out.items[out.items.len - 1];
            if (prev.end == span.start and prev.count == span.count) {
                prev.end = span.end;
                continue;
            }
        }
        try out.append(a, span);
    }
}

fn gather(vm: *VM, code: *bc.Code, parent_active: bool, out: *Spans) Error!void {
    const info = code.coverage orelse return;
    const active = vm.options.dialect.coverage != .off;
    var span = info.span;
    span.count = if (active) info.calls() else @intFromBool(code.activated);
    if (span.end > span.start and (span.count != 0 or parent_active)) {
        try out.append(vm.temp(), span);
        if (span.count != 0 and info.blocks.len != 0 and vm.options.dialect.coverage == .block)
            try regions(vm, info, span, out);
    }
    for (code.children) |child| try gather(vm, child, span.count != 0, out);
}

pub fn collect(vm: *VM) Error!V {
    const result = try vm.array(&.{});
    for (vm.programs.items) |root| {
        const unit = root.owner.?;
        var spans: Spans = .empty;
        try gather(vm, root, false, &spans);
        if (spans.items.len == 0) continue;
        std.mem.sort(Span, spans.items, {}, Span.before);
        const records = try vm.array(&.{});
        const a = unit.arena.allocator();
        for (spans.items) |span| {
            const record = try vm.object(.object, .ordinary);
            const start = try unit.script.location(a, span.start);
            const end = try unit.script.location(a, span.end);
            try vm.put(record, "start", V.int(start.offset));
            try vm.put(record, "end", V.int(end.offset));
            try vm.put(record, "count", V.int(span.count));
            try Object.from(records).append(&vm.heap, record);
        }
        try vm.put(records, "script", try vm.utf8String(unit.script.source));
        try Object.from(result).append(&vm.heap, records);
        unit.account(vm);
    }
    clear(vm);
    return result;
}
