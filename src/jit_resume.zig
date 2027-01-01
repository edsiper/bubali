//! Reconstruction of eliminated JS frames. A recipe describes the state
//! just before a guarded instruction. Every parent is paused at its call.
//! Only the cold exit materializes the register files. No JS, allocation or
//! collection is allowed between spilling values and linking the last frame.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const V = bc.Value;
const Object = @import("heap.zig").Object;
const execution = @import("execution.zig");

// An inlined JS call can install at most one recovery recipe per
// logical level. Builtins and projected constructors consume depth
// without adding another resumable body.
pub const max_depth = 9;
// Keep the existing budgets for call operands and straight-line
// constructor projections. Ordinary inlined functions can have more
// local registers, up to the width of a liveness mask.
pub const max_regs = 64;
pub const max_frame = @bitSizeOf(@import("jit_inline_live.zig").Mask);
pub const Id = u16;

/// Register zero in the value table is always undefined. Constants belong
/// to a traced source unit. Dynamic references come from live values.
pub const Source = union(enum) {
    input: bc.Index,
    literal: V,
    spill: u16,
    global,

    /// Numeric property keys include -0, which addresses element zero.
    /// Keep the original source bits for a possible frame reconstruction.
    pub fn fixedIndex(s: Source) ?u32 {
        if (s != .literal or !s.literal.isNumber()) return null;
        const n = s.literal.asNum();
        if (!(n >= 0 and n < std.math.maxInt(u32)) or n != @trunc(n)) return null;
        return @intFromFloat(n);
    }

    pub fn read(self: Source, root: *rt.Frame, spills: [*]const V) V {
        return switch (self) {
            .input => |i| root.registers[i],
            .literal => |v| v,
            .spill => |i| spills[i],
            .global => root.vm.realm.global,
        };
    }
};

/// Sources in evaluation order for a non-reentrant allocation helper.
/// Both backends save the live register prefix immediately before the
/// stack spills. A range can therefore straddle the register boundary.
/// The helper must copy the values into the result before it returns.
pub const Inputs = union(enum) {
    registers: bc.Index,
    spills: u16,
    constants: []const V,
    mapped: []const Source,

    pub fn init(a: anytype, ids: []const Id, sources: []const Source) !Inputs {
        if (ids.len == 0) return .{ .mapped = &.{} };
        switch (sources[ids[0]]) {
            .input => |start| {
                for (ids, 0..) |id, i| {
                    const src = sources[id];
                    if (src != .input or src.input != start + i) break;
                } else return .{ .registers = start };
            },
            .spill => |start| {
                for (ids, 0..) |id, i| {
                    const src = sources[id];
                    if (src != .spill or src.spill != start + i) break;
                } else return .{ .spills = start };
            },
            .literal => {
                // Store exact primitive bits in field order. No heap
                // reference from a previous execution is retained.
                for (ids) |id| {
                    const src = sources[id];
                    if (src != .literal or src.literal.bits > V.empty.bits) break;
                } else {
                    const data = try a.alloc(V, ids.len);
                    for (data, ids) |*dest, id| dest.* = sources[id].literal;
                    return .{ .constants = data };
                }
            },
            else => {},
        }
        const map = try a.alloc(Source, ids.len);
        for (map, ids) |*dest, id| dest.* = sources[id];
        return .{ .mapped = map };
    }

    pub fn at(self: Inputs, i: usize) Source {
        return switch (self) {
            .registers => |start| .{ .input = start + @as(bc.Index, @intCast(i)) },
            .spills => |start| .{ .spill = start + @as(u16, @intCast(i)) },
            .constants => |values| .{ .literal = values[i] },
            .mapped => |map| map[i],
        };
    }

    pub inline fn read(self: Inputs, root: *rt.Frame, spills: [*]const V, scratch: []V) []const V {
        return switch (self) {
            .registers => |start| root.registers[start..][0..scratch.len],
            .spills => |start| spills[start..][0..scratch.len],
            .constants => |values| values,
            .mapped => |map| blk: {
                for (scratch, map) |*dest, src| dest.* = src.read(root, spills);
                break :blk scratch;
            },
        };
    }
};

/// A recovery recipe only names live values. Missing registers are
/// undefined, including a skipped source ID zero. Register indices are
/// strictly increasing, independent of the physical spill allocation.
pub const Binding = struct {
    reg: u8,
    id: Id,

    pub fn collect(a: std.mem.Allocator, regs: []const Id, live: anytype) ![]const Binding {
        var entries: [@bitSizeOf(@TypeOf(live))]Binding = undefined;
        var bits = live;
        var count: usize = 0;
        while (bits != 0) : (bits &= bits - 1) {
            const reg = @ctz(bits);
            if (reg >= regs.len) break;
            if (regs[reg] == 0) continue;
            entries[count] = .{ .reg = @intCast(reg), .id = regs[reg] };
            count += 1;
        }
        return a.dupe(Binding, entries[0..count]);
    }
};

pub const State = struct {
    parent: ?*const State,
    code: *bc.Code,
    pc: bc.Index,
    slots: []const Binding,
    // A tail transfer removes the source frame. Its evaluated callee
    // and arguments then have no register range in the surviving parent.
    invocation: []const Id = &.{},
    first_tail: bc.Index = bc.none,
    // The parent called Function.prototype.call. Its receiver is the
    // invoked function and the first explicit argument is thisArg.
    via_call: bool = false,
    cold: bool = false,
    // Snapshot this image's feedback. Compiling a separate optimized
    // version of the callee updates its own counters independently.
    alternatives: u8 = 0,

    pub fn value(s: *const State, reg: bc.Index) Id {
        for (s.slots) |slot| {
            if (slot.reg == reg) return slot.id;
            if (slot.reg > reg) break;
        }
        return 0;
    }

    pub fn observed(ins: bc.Inst) u8 {
        if ((ins.op != .get and ins.op != .set) or ins.e == 0) return 0;
        const cache = ins.cache() orelse return 0;
        var n: u8 = @intFromBool(cache.readPrototype().revision != 0);
        if (cache.paths) |p| n += p.count;
        for (cache.entries) |entry| {
            if (entry.shape == 0) break;
            n += 1;
        }
        return n;
    }
};

pub const ComparisonCheck = struct {
    input: bc.Index,
    target: ?*bc.Code = null,
    cell: bc.Index = 0,
};

// The key index of a nested writer belongs to the callee. Keep its
// actual cache and binding name alongside the caller's recovery data.
pub const GlobalWrite = struct { cache: *bc.GlobalCache, name: []const u8 };

/// All snapshot recipes have the same lifetime as their caller's native
/// image. Retiring a callee's optimized image cannot invalidate a recipe.
pub const Storage = struct {
    arena: @import("arena.zig"),
    stats: Statistics = .{},
    comparator_call: bc.Index = bc.none,
    comparison_checks: []const ComparisonCheck = &.{},
    writers: std.ArrayList(GlobalWrite) = .empty,
    series: std.ArrayList(*@import("jit_series.zig").Program) = .empty,

    pub fn ensure(a: std.mem.Allocator, slot: *?*Storage) !*Storage {
        if (slot.*) |storage| return storage;
        const storage = try a.create(Storage);
        storage.* = .{ .arena = .init(a) };
        slot.* = storage;
        return storage;
    }

    /// Allocate data that the machine code refers to. A compilation from
    /// copied inputs needs the type of each block to correct its pointers.
    pub const Owned = struct {
        storage: *Storage,

        pub fn create(o: Owned, comptime T: type) !*T {
            return &(try o.alloc(T, 1))[0];
        }
        pub fn alloc(o: Owned, comptime T: type, n: usize) ![]T {
            const data = try o.storage.arena.allocator().alloc(T, n);
            try @import("jit_background.zig").track(o.storage.arena.child_allocator, T, data);
            return data;
        }
        pub fn dupe(o: Owned, comptime T: type, values: []const T) ![]T {
            const data = try o.alloc(T, values.len);
            @memcpy(data, values);
            return data;
        }
    };

    pub fn owned(storage: *Storage) Owned {
        return .{ .storage = storage };
    }

    pub fn destroy(storage: *Storage, a: std.mem.Allocator) void {
        storage.arena.deinit();
        a.destroy(storage);
    }
};

pub const Statistics = struct {
    sites: u64 = 0,
    calls: u64 = 0,
    depth: u64 = 0,
    loads_removed: u64 = 0,
    guards_removed: u64 = 0,
    bounds_removed: u64 = 0,
    branches_fused: u64 = 0,
    branches_threaded: u64 = 0,
    word_tests: u64 = 0,
    expressions_removed: u64 = 0,
    hoisted: u64 = 0,
    carried: u64 = 0,
    path_tables: u64 = 0,

    pub fn merge(s: *Statistics, other: Statistics) void {
        s.sites += other.sites;
        s.calls += other.calls;
        s.depth = @max(s.depth, other.depth);
        s.loads_removed += other.loads_removed;
        s.guards_removed += other.guards_removed;
        s.bounds_removed += other.bounds_removed;
        s.branches_fused += other.branches_fused;
        s.branches_threaded += other.branches_threaded;
        s.word_tests += other.word_tests;
        s.expressions_removed += other.expressions_removed;
        s.hoisted += other.hoisted;
        s.carried += other.carried;
        s.path_tables += other.path_tables;
    }
};

/// Cold feedback is sparse and local to one (caller, pc, target). A new
/// shape gets a chance to retrain the region. Repeated misses in a short
/// run eventually leave that candidate to normal dispatch. Rare outliers
/// do not add counters to the generated success path.
pub const Retry = struct {
    next: ?*Retry,
    target: ?*bc.Code,
    pc: bc.Index,
    start: u32 = 0,
    misses: u8 = 0,
    attempts: u8 = 0,
    learned: u8 = 0,
    widened: u8 = 0,
    previous: ?*const bc.Inst = null,
    repeated: bool = false,
    transfer_pc: bc.Index = bc.none,
    absence: ?Absence = null,

    // Several callers can use the same computed read with different
    // literal keys. A repeated exit can select a caller-specific proof
    // of absence. Never retain a receiver or a borrowed slot address.
    pub const Absence = struct {
        at: *const bc.Inst,
        key: u64,
        path: @import("access_path.zig").Path,

        fn candidate(leaf: *const State) ?Absence {
            const seq = leaf.code.insts;
            const pc = leaf.pc;
            if (seq[pc].op != .index_key or pc + 1 >= seq.len or seq[pc + 1].op != .get) return null;
            const cache = seq[pc + 1].cache() orelse return null;
            const paths = cache.paths orelse return null;
            return .{ .at = &seq[pc], .key = paths.key, .path = paths.lastAbsent() orelse return null };
        }

        // A dictionary needs an exact structural revision. Its next
        // receiver may still have the same absent key and prototype
        // chain. Only change this one number after another complete
        // lookup. A hot burst of misses still retires the speculation.
        fn refresh(cell: *Absence, leaf: *const State) void {
            if (cell.path.layout != null or cell.at != &leaf.code.insts[leaf.pc]) return;
            const observed = candidate(leaf) orelse return;
            const path = observed.path;
            if (observed.key != cell.key or path.layout != null or path.own == 0 or path.depth != cell.path.depth) return;
            if (std.mem.eql(u32, &path.links, &cell.path.links)) cell.path.own = path.own;
        }

        fn observe(caller: *const bc.Code, leaf: *const State) ?Absence {
            const hint = candidate(leaf) orelse return null;
            // The callee can replace its feedback or lose it to an
            // explicit reset. Embed only a key rooted by the caller.
            for (caller.constants) |v| {
                if (v.bits == hint.key and v.isString()) return hint;
            }
            return null;
        }
    };

    pub fn absenceAt(code: *const bc.Code, pc: bc.Index, target: *bc.Code) ?*const Absence {
        const r = find(code, pc, target) orelse return null;
        return if (r.absence) |*a| a else null;
    }

    pub fn transferPC(code: *const bc.Code, pc: bc.Index, target: *bc.Code) bc.Index {
        const r = find(code, pc, target) orelse return bc.none;
        return r.transfer_pc;
    }

    const limit = 2;
    fn find(code: *const bc.Code, pc: bc.Index, target: *bc.Code) ?*Retry {
        var current = code.inline_retry;
        while (current) |r| : (current = r.next) {
            if (r.pc == pc and r.target == target) return r;
        }
        return null;
    }

    pub fn recorded(code: *const bc.Code, pc: bc.Index, target: *bc.Code) bool {
        return find(code, pc, target) != null;
    }

    pub const Policy = enum { specialize, widen, disabled };

    pub fn policy(code: *const bc.Code, pc: bc.Index, target: *bc.Code) Policy {
        const r = find(code, pc, target) orelse return .specialize;
        if (r.attempts >= limit) return .disabled;
        return if (r.attempts == 0) .specialize else .widen;
    }

    /// Another caller may prove a different shape, index range or value
    /// even when both images missed the same guard. Only a repeated throw
    /// always transfers to baseline on reaching that instruction.
    pub fn blocksNested(code: *const bc.Code, pc: bc.Index, target: *bc.Code) bool {
        const r = find(code, pc, target) orelse return false;
        return r.attempts >= limit and r.repeated and r.previous.?.op == .throw;
    }

    pub fn clear(code: *bc.Code) void {
        code.inline_budget = 0;
        var current = code.inline_retry;
        while (current) |r| : (current = r.next) {
            // Clearing the site also releases its roots in other programs.
            // Keep only reusable storage in the caller's arena.
            r.target = null;
            r.previous = null;
            // The owning image has retired before this slot can be
            // cleared or reused. No native revision load can outlive it.
            r.absence = null;
        }
    }

    fn record(root: *rt.Frame, pc: bc.Index, target: *bc.Code, leaf: *const State) void {
        const code = root.code;
        const unit = code.owner orelse return;
        if (code.tiering.clear_feedback) return;
        const r = find(code, pc, target) orelse blk: {
            var current = code.inline_retry;
            while (current) |slot| : (current = slot.next) {
                if (slot.target != null) continue;
                slot.* = .{ .next = slot.next, .pc = pc, .target = target };
                break :blk slot;
            }
            const slot = unit.arena.allocator().create(Retry) catch return;
            unit.account(root.vm);
            slot.* = .{ .next = code.inline_retry, .pc = pc, .target = target };
            code.inline_retry = slot;
            break :blk slot;
        };
        if (r.attempts >= limit or code.tiering.invalidated) return;
        // Periodic paths may never reach the burst threshold. A cold
        // operation that acquired useful feedback gets a bounded refresh.
        // A new receiver shape or prototype path can also make the
        // next image more useful. Cache rotation at capacity earns no
        // additional retries. Preserve the budget for cold branches.
        const learned = leaf.cold and r.learned < 2 and !@import("jit_inline.zig").Graph.untrained(leaf.code, leaf.pc);
        const widened = r.widened < 2 and leaf.alternatives != 0 and State.observed(leaf.code.insts[leaf.pc]) > leaf.alternatives;
        if (learned or widened) {
            if (learned) r.learned += 1 else r.widened += 1;
            r.misses = 0;
            code.tiering.invalidated = true;
            root.vm.stats.ssa_retrains += 1;
            return;
        }
        if (r.absence) |*cell| cell.refresh(leaf);
        if (r.misses == 0 or code.heat -| r.start >= 64) {
            r.start = code.heat;
            r.misses = 0;
        }
        r.misses += 1;
        if (r.misses < 4) return;
        r.misses = 0;
        // Nested bodies belong to the target's traced program, even
        // across scripts. Reset both references when feedback is cleared.
        std.debug.assert(leaf.code.owner == target.owner);
        const at = &leaf.code.insts[leaf.pc];
        r.repeated = r.previous == at;
        r.previous = at;
        if (r.attempts == 0) r.absence = Absence.observe(code, leaf);
        // The strict source was already removed. Keep its successful
        // prefix and let an independent callee handle this failing arm.
        var outer = leaf;
        while (outer.parent) |parent| outer = parent;
        r.transfer_pc = outer.first_tail;
        r.attempts += 1;
        // Four consecutive misses starting at installation are
        // unlikely to benefit from changing only numeric guards.
        if (r.attempts == 1 and r.absence == null and r.transfer_pc == bc.none and
            code.optimized != null and code.interpreted_feedback and r.start +| 3 == code.heat and
            code.heat < std.math.maxInt(u32) and switch (at.op) {
            .index_key, .call, .get => true,
            else => false,
        }) {
            const vm = root.vm;
            const image = code.optimized.?;
            if (r.start == image.trained_at and vm.options.jit == .auto and vm.options.adaptive_osr and
                vm.options.threshold == rt.default_threshold and !vm.options.profile and
                !vm.options.dialect.native_syntax and !vm.options.baseline_first and
                !vm.metered() and vm.options.parent_interrupt == null)
            {
                r.attempts = limit;
            }
        }
        code.tiering.invalidated = true;
        root.vm.stats.ssa_retrains += 1;
        if (r.attempts >= limit) root.vm.stats.ssa_disabled += 1;
    }
};

pub const Point = struct {
    root_pc: bc.Index,
    target: ?*bc.Code = null,
    leaf: *const State,
    sources: []const Source,
};

const Recovery = struct {
    root: *rt.Frame,
    sources: []const Source,
    spills: [*]const V,

    /// One native activation per missing frame bounds stack use by the
    /// compiler's depth and register limits. These arrays are ordinary GC
    /// roots via vm.frame, independent of the regular register stack.
    fn enter(r: Recovery, parent: *rt.Frame, chain: []const *const State) rt.Error!V {
        return r.restore(parent, chain, false);
    }

    fn restore(r: Recovery, parent: *rt.Frame, chain: []const *const State, comptime terminal_native: bool) rt.Error!V {
        const state = chain[chain.len - 1];
        const code = state.code;
        const vm = parent.vm;
        const call = parent.code.insts[parent.pc];
        const constructing = call.op == .construct;
        std.debug.assert((call.op == .call or constructing) and call.e != bc.none);
        std.debug.assert(!constructing or (parent == r.root and !state.via_call and !code.has_tail_calls));
        std.debug.assert(!call.tail or state.via_call or parent == r.root);
        // Nested tail callers have already been removed from the
        // recipe. An outer tail transfer also replaces the physical
        // caller in the observable JS chain. Its image and registers
        // must remain traced until the native return, even across GC.
        const replace = call.tail and !state.via_call and parent.tail != null;
        const held = rt.Engine.TailRoot{ .frame = parent, .next = vm.tail_roots };
        if (replace) {
            std.debug.assert(vm.frame == parent and vm.call_depth != 0);
            vm.tail_roots = &held;
            vm.call_depth -= 1;
        }
        defer if (replace) {
            vm.call_depth += 1;
            vm.tail_roots = held.next;
        };
        // Do not consult feedback here. It may have been cleared or
        // retrained since compilation. Match the builtin's stack charge
        // until the forwarded call (including any tail transfer) returns.
        const native_depth: usize = @intFromBool(state.via_call);
        vm.call_depth += native_depth;
        defer vm.call_depth -= native_depth;
        const target = if (state.via_call) call.c else call.b;
        const skip: bc.Index = @intFromBool(state.via_call and call.e != 0);
        const operands = state.invocation;
        const callee = if (operands.len == 0) parent.registers[target] else r.sources[operands[0]].read(r.root, r.spills);
        var transferred: [max_regs]V = undefined;
        const args = if (operands.len == 0) parent.registers[call.d..][skip..call.e] else blk: {
            const values = transferred[0 .. operands.len - 1];
            for (values, operands[1..]) |*out, id| out.* = r.sources[id].read(r.root, r.spills);
            break :blk values;
        };
        const obj = Object.from(callee);
        std.debug.assert(obj.functionCode() == code and obj.realm == vm.realm);
        std.debug.assert(code.regs <= max_frame and code.activated);
        std.debug.assert(vm.call_depth < vm.options.max_call_depth);

        var slots: [max_frame]V = undefined;
        @memset(slots[0..code.regs], V.undef);
        for (state.slots) |binding| slots[binding.reg] = r.sources[binding.id].read(r.root, r.spills);
        // Constructor recovery must retain both the original receiver
        // and new.target. The liveness pass keeps registers 1 and 2.
        const receiver = slots[1];
        std.debug.assert(!constructing or (receiver.isObject() and slots[2].is(callee)));
        var transfer: rt.TailCall = .{};
        defer transfer.args.deinit(vm.a);
        var child: rt.Frame = undefined;
        child.initCall(.{
            .tail = if (!code.has_tail_calls) null else if (replace) parent.tail else &transfer,
            .vm = vm,
            .parent = if (replace) parent.parent else parent,
            .code = code,
            .callee = callee,
            .registers = &slots,
            .args = args,
            .captures = obj.data.function.context.captures.ptr,
            .pc = state.pc,
            .deoptimized = true,
            .recovering_inline = true,
            .inline_allowed = vm.call_depth + 1 < vm.options.max_call_depth,
        });
        const status = blk: {
            vm.frame = &child;
            vm.call_depth += 1;
            vm.stats.reconstructed_frames += 1;
            defer {
                vm.call_depth -= 1;
                vm.frame = parent;
            }
            if (terminal_native) {
                // The sole operation left is a call in return position.
                // The wrapper stays on the traced JS stack throughout
                // the call, including conversions, callbacks and throws.
                const ins = code.insts[state.pc];
                std.debug.assert(ins.tail and ins.handler == bc.none and ins.evalScope() == null and chain.len == 1 and ins.e != bc.none);
                const this = if (ins.c == bc.none) V.undef else execution.resolveReceiver(slots[ins.c]);
                return vm.call(slots[ins.b], this, slots[ins.d..][0..ins.e]);
            }
            break :blk if (chain.len == 1)
                try execution.resumeFrame(&child, null)
            else
                try execution.resumeCaller(&child, r.enter(&child, chain[0 .. chain.len - 1]));
        };
        if (status == .tail) {
            // Propagate a second tail transfer to the original trampoline.
            // Recursing here would grow the native stack on every exit.
            if (replace) {
                std.debug.assert(parent.tail.?.active);
                return V.undef;
            }
            // Baseline reached a tail call after an earlier guard miss.
            // Match directCall by removing the child before transfer.
            vm.stats.tail_calls += 1;
            return vm.call(transfer.callee, transfer.receiver, transfer.args.items());
        }
        std.debug.assert(status == .done);
        if (constructing and (!slots[0].isObject() or slots[0].is(receiver))) {
            @import("jit_field.zig").constructed(vm, code, receiver);
            return receiver;
        }
        return slots[0];
    }
};

/// Bind register locations once while lowering the wrapper. The normal
/// transfer reads fresh values on every invocation. Only recovery and
/// native calls need the complete virtual frame in point.
pub const Transfer = struct {
    point: *const Point,
    receiver: Source,
    callee: Source,
    args: []const Source,

    fn source(point: *const Point, reg: bc.Index) Source {
        const id = point.leaf.value(reg);
        return if (id == 0) .{ .literal = V.undef } else point.sources[id];
    }

    pub fn init(a: anytype, point: *const Point) !*const Transfer {
        const state = point.leaf;
        const ins = state.code.insts[state.pc];
        std.debug.assert(ins.tail and state.parent == null and !state.via_call and ins.e <= max_regs);
        const call = try a.create(Transfer);
        const args = try a.alloc(Source, ins.e);
        for (args, ins.d..) |*src, reg| src.* = source(point, @intCast(reg));
        call.* = .{
            .point = point,
            .receiver = source(point, ins.c),
            .callee = source(point, ins.b),
            .args = args,
        };
        return call;
    }
};

/// A JavaScript tail call discards the last virtual frame. A native
/// call keeps the wrapper visible to callbacks and stack inspection.
/// Its operands are already evaluated, so restore that frame at the
/// call itself, then return directly to the physical caller.
/// With no intervening safepoint, the VM links the callee and its
/// actual arguments before collection can run.
pub fn tailInvoke(ptr: *anyopaque, call: *const Transfer, spills: [*]const V) callconv(.c) bc.Status {
    const root: *rt.Frame = @ptrCast(@alignCast(ptr));
    const vm = root.vm;
    const point = call.point;
    std.debug.assert(!root.code.insts[point.root_pc].tail);
    const callee = call.callee.read(root, spills);
    if (!callee.isObject() or vm.needsSafepoint() or root.failure != null)
        return bailout(ptr, point, spills);
    const obj = Object.from(callee);
    if (obj.data != .function) {
        @branchHint(.unlikely);
        const state = point.leaf;
        if (obj.data != .native or state.code.insts[state.pc].builtinCall().intrinsic != .unsupported)
            return bailout(ptr, point, spills);
        const recovery = Recovery{ .root = root, .sources = point.sources, .spills = spills };
        root.pc = point.root_pc;
        root.needs_poll = true;
        const value = recovery.restore(root, &.{state}, true) catch |err| {
            root.failure = err;
            return .failed;
        };
        vm.stats.ssa_hits += 1;
        return execution.finishFastCall(root, root.code.insts[point.root_pc].a, value);
    }
    const receiver = execution.resolveReceiver(call.receiver.read(root, spills));
    var values: [max_regs]V = undefined;
    const live = values[0..call.args.len];
    for (live, call.args) |*arg, src| arg.* = src.read(root, spills);
    root.pc = point.root_pc;
    root.needs_poll = true;
    vm.stats.tail_calls += 1;
    const result = execution.transferTail(root, callee, receiver, live) catch |err| {
        root.failure = err;
        return .failed;
    };
    vm.stats.ssa_hits += 1;
    return execution.finishFastCall(root, root.code.insts[point.root_pc].a, result);
}

/// An unsuccessful allocation at the end of a pure call chain never
/// publishes a result. Resume before the first call with its original inputs.
pub fn restart(ptr: *anyopaque, pc: bc.Index) callconv(.c) bc.Status {
    const root: *rt.Frame = @ptrCast(@alignCast(ptr));
    root.pc = pc;
    root.needs_poll = true;
    if (root.failure != null) return .failed;
    root.vm.stats.inline_bailouts += 1;
    return .deopt;
}

/// A value return completes the outer call. A throw instead belongs to the
/// original call instruction, so its handler and source location still apply.
pub fn bailout(ptr: *anyopaque, point: *const Point, spills: [*]const V) callconv(.c) bc.Status {
    const root: *rt.Frame = @ptrCast(@alignCast(ptr));
    const vm = root.vm;
    std.debug.assert(root == vm.frame);
    var chain: [max_depth]*const State = undefined;
    var depth: usize = 0;
    var current: ?*const State = point.leaf;
    while (current) |state| : (current = state.parent) {
        chain[depth] = state;
        depth += 1;
    }
    root.pc = point.root_pc;
    root.needs_poll = true;
    if (root.failure != null) return .failed;
    root.recovering_inline = !root.deopt_requested;
    vm.stats.inline_bailouts += 1;
    const recovery = Recovery{ .root = root, .sources = point.sources, .spills = spills };
    // The feedback record can grow the source arena. Wait until recovery
    // has finished using any unrooted native register values.
    defer Retry.record(root, point.root_pc, point.target orelse chain[depth - 1].code, point.leaf);
    const result = recovery.enter(root, chain[0..depth]) catch |err| {
        root.failure = err;
        root.deopt_requested = true;
        return .failed;
    };
    if (root.tail) |t| if (t.active) return .tail;
    root.registers[root.code.insts[point.root_pc].a] = result;
    if (vm.gc_requested and vm.gc_block == 0) vm.completeCollection() catch |err| {
        root.failure = err;
        return .failed;
    };
    root.pc = point.root_pc + 1;
    root.deopt_requested = false;
    return .deopt;
}

fn findPC(code: *const bc.Code, op: bc.Op) bc.Index {
    for (code.insts, 0..) |ins, i| if (ins.op == op) return @intCast(i);
    unreachable;
}

test "nested reconstruction resumes once with linked frames through collection and throws" {
    if (!bc.supported) return error.SkipZigTest;
    const io = std.testing.io;
    const Shell = @import("shell.zig").Shell;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .io = io, .jit = .optimized });
    defer vm.deinit();
    var shell = Shell{ .started = std.Io.Clock.awake.now(io), .expose_gc = true };
    defer shell.deinit(&vm);
    try shell.install(&vm);
    const holder = try vm.eval(
        \\let effects=0,reads=0,seen=0;
        \\function leaf(){effects++;return this.value}
        \\function outer(){try{return this.leaf()+1}catch(e){if(e.rethrow)throw e;return e.value+2}}
        \\function root(){try{return holder.outer()+5}catch(e){return e.value+8}}
        \\const holder={outer,leaf,get value(){
        \\  reads++;gc();const stack=new Error().stack;
        \\  if(stack.includes("leaf")&&stack.includes("outer")&&stack.includes("root"))seen++;
        \\  if(reads>1)throw {value:40,rethrow:reads===3};
        \\  return 40;
        \\}};
        \\holder
    , "recover.js");
    const root = try vm.get(vm.globalObject(), "root");
    const outer = try vm.get(holder, "outer");
    const leaf = try vm.get(holder, "leaf");
    const caller_code = Object.from(root).functionCode().?;
    const outer_code = Object.from(outer).functionCode().?;
    const leaf_code = Object.from(leaf).functionCode().?;
    for ([_]*bc.Code{ caller_code, outer_code, leaf_code }) |code| try code.activate(&vm);
    const pc = findPC(caller_code, .call);
    const call = caller_code.insts[pc];
    const nested_pc = findPC(outer_code, .call);
    const nested_call = outer_code.insts[nested_pc];
    const get_pc = findPC(leaf_code, .get);
    const recipes = [_]Source{
        .{ .literal = V.undef }, .{ .input = call.c }, .{ .spill = 0 },
    };
    var outer_regs: [max_regs]Id = @splat(0);
    outer_regs[1] = 1;
    outer_regs[nested_call.c] = 1;
    outer_regs[nested_call.b] = 2;
    var leaf_regs: [max_regs]Id = @splat(0);
    leaf_regs[1] = 1;
    leaf_regs[leaf_code.insts[get_pc].b] = 1;
    const caller_regs = try Binding.collect(std.testing.allocator, outer_regs[0..outer_code.regs], ~@as(u64, 0));
    defer std.testing.allocator.free(caller_regs);
    const child_regs = try Binding.collect(std.testing.allocator, leaf_regs[0..leaf_code.regs], ~@as(u64, 0));
    defer std.testing.allocator.free(child_regs);
    const caller_state = State{ .parent = null, .code = outer_code, .slots = caller_regs, .pc = nested_pc };
    const leaf_state = State{ .parent = &caller_state, .code = leaf_code, .slots = child_regs, .pc = get_pc };
    const point = Point{ .root_pc = pc, .leaf = &leaf_state, .sources = &recipes };
    for ([_]u32{ 46, 47, 48 }, 0..) |expected, i| {
        var regs: [max_regs]V = @splat(V.undef);
        regs[call.b] = outer;
        regs[call.c] = holder;
        var f = rt.Frame{ .vm = &vm, .parent = null, .code = caller_code, .callee = root, .args = &.{}, .registers = &regs, .optimized = true };
        vm.frame = &f;
        vm.call_depth = 1;
        defer {
            vm.frame = null;
            vm.call_depth = 0;
        }
        const status = bailout(&f, &point, &.{leaf});
        try std.testing.expect(vm.frame == &f and vm.call_depth == 1);
        try std.testing.expectEqual(if (i == 2) bc.Status.failed else bc.Status.deopt, status);
        try std.testing.expectEqual(if (i == 2) pc else pc + 1, f.pc);
        try std.testing.expectEqual(bc.Status.done, try execution.resumeFrame(&f, status));
        try std.testing.expect(f.deoptimized);
        try std.testing.expectEqual(@as(f64, @floatFromInt(expected)), regs[0].asNum());
    }
    try std.testing.expectEqual(6, vm.stats.reconstructed_frames);
    const counts = try vm.eval("[effects,reads,seen].join()", "check.js");
    try std.testing.expectEqualStrings("0,3,3", counts.bytes());
}

test "explicit deoptimization during an inline exit prevents automatic re-entry" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try rt.Engine.init(std.testing.allocator, .{ .dialect = .{ .native_syntax = true } });
    defer vm.deinit();
    const warm = try vm.eval(
        \\function term(o,n){const x=o.a[0];return n+x+o.b}
        \\function run(o){
        \\  let n=0;
        \\  for(let i=0;i<160;++i)n=term(o,n);
        \\  return n;
        \\}
        \\let o={a:[1],b:2}, calls=0;
        \\run(o);
    , "warm.js");
    try std.testing.expectEqual(@as(f64, 480), warm.asNum());
    try std.testing.expect(vm.stats.ssa_hits > 20);
    const before = vm.stats.inline_bailouts;
    const changed = try vm.eval(
        \\Object.defineProperty(o,"b",{get(){
        \\  if(calls++===0) %DeoptimizeFunction(run);
        \\  return 3;
        \\}});
        \\[run(o),calls,(%GetOptimizationStatus(run)&8)!==0].join()
    , "explicit.js");
    try std.testing.expectEqualStrings("640,160,false", changed.bytes());
    try std.testing.expectEqual(before + 1, vm.stats.inline_bailouts);
    try std.testing.expectEqual(0, vm.stats.ssa_osr);
}

test "SSA allocation inputs borrow consecutive ranges and gather mixed or repeated values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root: rt.Frame = undefined;
    var registers = [_]V{ V.undef, V.int(25), V.int(17) };
    root.registers = &registers;
    const boundary = @import("jit_inline.zig").registers;
    var spills: [boundary + 2]V = @splat(V.undef);
    spills[boundary - 1] = V.int(4);
    spills[boundary] = V.int(56);
    spills[boundary + 1] = V.num(-0.0);
    const sources = [_]Source{
        .{ .literal = V.int(98) },
        .{ .input = 1 },
        .{ .input = 2 },
        .{ .spill = boundary },
        .{ .spill = boundary - 1 },
        .{ .spill = boundary + 1 },
    };
    var scratch: [5]V = undefined;
    const empty = try Inputs.init(a, &.{}, &sources);
    try std.testing.expectEqual(0, empty.read(&root, &spills, scratch[0..0]).len);
    const args = try Inputs.init(a, &.{ 1, 2 }, &sources);
    try std.testing.expect(args.read(&root, &spills, scratch[0..2]).ptr == registers[1..].ptr);
    const contiguous = try Inputs.init(a, &.{ 4, 3, 5 }, &sources);
    const window = contiguous.read(&root, &spills, scratch[0..3]);
    try std.testing.expect(window.ptr == spills[boundary - 1 ..].ptr);
    try std.testing.expectEqual(V.num(-0.0).bits, window[2].bits);
    const mixed = try Inputs.init(a, &.{ 5, 3, 3, 1, 0 }, &sources);
    const items = mixed.read(&root, &spills, &scratch);
    try std.testing.expect(items.ptr == scratch[0..].ptr);
    try std.testing.expectEqualSlices(V, &.{ V.num(-0.0), V.int(56), V.int(56), V.int(25), V.int(98) }, items);
}

test "SSA constant inputs keep their original bits without borrowing transient slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sources = [_]Source{
        .{ .literal = V.num(-0.0) }, .{ .literal = V.int(0) },
        .{ .literal = V.yes },       .{ .literal = V.undef },
        .{ .input = 0 },
    };
    const data = try Inputs.init(arena.allocator(), &.{ 3, 2, 0, 1 }, &sources);
    try std.testing.expect(data == .constants);
    try std.testing.expectEqualSlices(V, &.{ V.undef, V.yes, V.num(-0.0), V.int(0) }, data.constants);
    const mixed = try Inputs.init(arena.allocator(), &.{ 2, 4 }, &sources);
    try std.testing.expect(mixed == .mapped);
}

test "SSA sparse recipes retain live identities through the last wide register" {
    const live = @import("jit_inline_live.zig");
    const a = std.testing.allocator;
    var regs: [max_frame]Id = @splat(0);
    regs[1] = 7;
    regs[2] = 8;
    regs[63] = 9;
    regs[64] = 9;
    regs[129] = 10;
    regs[255] = 11;
    const mask = ~live.bit(2);
    const bindings = try Binding.collect(a, &regs, mask);
    defer a.free(bindings);
    try std.testing.expectEqualSlices(Binding, &.{
        .{ .reg = 1, .id = 7 },
        .{ .reg = 63, .id = 9 },
        .{ .reg = 64, .id = 9 },
        .{ .reg = 129, .id = 10 },
        .{ .reg = 255, .id = 11 },
    }, bindings);
    const recipe = State{ .parent = null, .pc = 0, .code = undefined, .slots = bindings };
    for (regs, 0..) |id, i| {
        try std.testing.expectEqual(if (i == 2) 0 else id, recipe.value(@intCast(i)));
    }
    try std.testing.expectEqual(0, recipe.value(bc.none));

    // An unsupported operation or handler uses a full mask, even if
    // the actual register file is shorter than a machine word.
    const short = try Binding.collect(a, regs[0..3], ~@as(u64, 0));
    defer a.free(short);
    try std.testing.expectEqual(2, short.len);
    try std.testing.expectEqual(8, short[1].id);
}
