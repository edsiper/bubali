//! Collect guard failures while emitting the hot instruction stream. The
//! runtime calls follow the epilogue, so a hit can fall through. Store exact
//! native continuations since a bytecode PC can have several entry points.
const std = @import("std");
const bc = @import("bytecode.zig");
const Stub = @import("jit.zig").Stub;
const Paths = @This();
const Group = @import("jit_field_reads.zig");
const Repeated = @import("jit_repeat_read.zig").Plan;
const Reload = struct {
    offsets: []u32,
    reg: bc.Index,
};
const Options = struct {
    builtin: ?Stub = null,
    normalized: ?*u32 = null,
    // An entry directly at a field store cannot inherit the previous
    // load's FP register. Use the slow store with its regular frame slot.
    store_entry: ?*u32 = null,
    combined: ?Stub = null,
    reload: ?*const Reload = null,
    repeated: ?*const Repeated = null,
    group: ?*const Group = null,
};
const Site = struct {
    op: bc.Op,
    pc: bc.Index,
    resume_at: u32,
    end: u32,
    options: Options,
};

branches: std.ArrayList(u32) = .empty,
sites: std.ArrayList(Site) = .empty,
result: bc.Index = bc.none,
forwarded: u32 = 0,
reused: u32 = 0,
grouped: u32 = 0,

/// Both backends retain an ordinary property's tagged value in the
/// result register. An array length instead leaves a floating-point value.
pub fn keep(paths: *Paths, reg: bc.Index, entries: []const bc.PropertyEntry) void {
    for (entries) |e| if (e.shape == @import("shapes.zig").array) return;
    paths.result = reg;
}

/// Only an adjacent consumer can depend on the register. Any intervening
/// machine instruction breaks the chain. A resumed frame and a miss both
/// reload the already evaluated value from its ordinary GC-visible slot.
pub fn forward(paths: *Paths, as: anytype, code: *const bc.Code, pc: bc.Index, reg: bc.Index, offsets: []u32) !bool {
    if (reg == bc.none or paths.result != reg) return false;
    const source = &paths.sites.items[paths.sites.items.len - 1];
    if (source.resume_at != as.position() or source.pc >= pc) return false;
    if (pc != source.pc + 1) {
        if (pc != source.pc + 2) return false;
        const marker = code.insts[pc - 1];
        if (marker.op != .constant or marker.c != 1) return false;
    }
    std.debug.assert(source.op == .get and source.options.reload == null);
    const entry = try as.allocator.create(Reload);
    entry.* = .{ .offsets = offsets[source.pc + 1 .. pc + 1], .reg = reg };
    source.options.reload = entry;
    paths.forwarded += 1;
    paths.result = bc.none;
    return true;
}

pub fn groupReads(paths: *Paths, as: anytype, plan: Group, known: []bool) !void {
    const site = &paths.sites.items[paths.sites.items.len - 1];
    std.debug.assert(site.pc == plan.first and site.op == .get and site.resume_at == as.position());
    const entry = try as.allocator.create(Group);
    entry.* = plan;
    site.options.group = entry;
    try plan.hot(as, known);
    site.resume_at = as.position();
    paths.result = bc.none;
    paths.grouped += plan.count - 1 - plan.copies;
}

pub fn repeat(paths: *Paths, as: anytype, plan: Repeated, known: []bool) !void {
    const site = &paths.sites.items[paths.sites.items.len - 1];
    std.debug.assert(site.pc == plan.first and site.op == .get and site.resume_at == as.position());
    const entry = try as.allocator.create(Repeated);
    entry.* = plan;
    site.options.repeated = entry;
    try plan.hot(as, known);
    site.resume_at = as.position();
    paths.result = bc.none;
    if (plan.sibling == null) paths.reused += 1 else paths.grouped += 1;
}

pub fn add(paths: *Paths, as: anytype, misses: []const u32, op: bc.Op, pc: bc.Index, options: Options) !void {
    paths.result = bc.none;
    try paths.branches.appendSlice(as.allocator, misses);
    try paths.sites.append(as.allocator, .{
        .op = op,
        .pc = pc,
        .resume_at = as.position(),
        .end = @intCast(paths.branches.items.len),
        .options = options,
    });
}

pub fn emit(paths: *const Paths, as: anytype) !void {
    var start: usize = 0;
    for (paths.sites.items) |site| {
        for (paths.branches.items[start..site.end]) |at| as.resolveCall(at);
        start = site.end;
        if (site.options.normalized) |offset| {
            // A direct miss needs both instructions. A resumed frame has
            // already converted its property key and must skip that call.
            if (site.options.combined) |pair| {
                try as.guardedBuiltin(pair, site.pc);
                try as.jumpBack(site.resume_at);
            } else try as.slow(.index_key, site.pc - 1);
            offset.* = as.position();
        }
        if (site.options.store_entry) |offset| offset.* = as.position();
        if (site.options.builtin) |stub| {
            try as.guardedBuiltin(stub, site.pc);
        } else try as.slow(site.op, site.pc);
        if (site.options.repeated) |plan| try plan.cold(as);
        if (site.options.group) |plan| try plan.cold(as);
        if (site.options.reload) |entry| {
            @memset(entry.offsets, as.position());
            try as.reloadProperty(entry.reg);
        }
        try as.jumpBack(site.resume_at);
    }
}
