//! Optimizing compilation from a private copy of its inputs. The main
//! thread copies the bytecode, feedback and layouts that one compilation
//! can read. The unmodified compiler then runs on those copies, and every
//! address it records is translated back to the live engine.
//!
//! An installed image behaves like one compiled at the time of the copy
//! whose function did not run again until the installation. Feedback may
//! change freely in between, exactly as it can after a direct compilation.
//! Only dependencies that retire an installed image need another check.
const std = @import("std");
const Arena = @import("arena.zig");
const builtin = @import("builtin");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const jit = @import("jit.zig");
const shapes = @import("shapes.zig");
const V = bc.Value;
const Store = @import("heap.zig").Properties.Store;
const Allocator = std.mem.Allocator;
const Layout = shapes.Layout;
const recovery = @import("jit_resume.zig");
const Retry = @import("jit_resume.zig").Retry;
const views = @import("jit_view.zig");
const indexed = @import("jit_indexed.zig");

// Address space for one copy. Only the pages in use take memory. No part
// of an address in it looks like a code offset or a register number. See
// mapRegion.
const region_bytes = 32 * 1024 * 1024;
const low_half = 0xc000_0000;
const slots = 8;
const helpers = 2;

// Call depth and size of the bodies that are copied for the inliner. On
// the application benchmarks, tighter limits lose inlined calls and looser
// ones produce the same code.
const max_depth = 8;
const max_insts = 400;

const Range = struct { start: u32, len: u32, live: usize };

/// Everything the compiler allocates for the image. The list is private
/// to the compiling thread until the job is complete.
const Output = struct {
    parent: Allocator,
    blocks: Blocks = .empty,
    /// Account for every word, including those of types without addresses.
    audit: bool = false,
    typed: std.ArrayList(Typed) = .empty,
    const Blocks = std.AutoArrayHashMapUnmanaged(usize, usize);
    const Typed = struct { address: usize, len: usize, size: usize, correct: *const fn (*const Job, usize, usize) void };
    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn deinit(self: *Output) void {
        self.blocks.clearAndFree(Job.a);
        self.typed.clearAndFree(Job.a);
    }
    fn allocator(self: *Output) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Output = @ptrCast(@alignCast(ctx));
        self.blocks.ensureUnusedCapacity(Job.a, 1) catch return null;
        const ptr = self.parent.rawAlloc(len, al, ra) orelse return null;
        if (self.audit) @memset(ptr[0..len], 0);
        self.blocks.putAssumeCapacity(@intFromPtr(ptr), len);
        return ptr;
    }
    fn resize(ctx: *anyopaque, bytes: []u8, al: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Output = @ptrCast(@alignCast(ctx));
        if (!self.parent.rawResize(bytes, al, len, ra)) return false;
        self.blocks.getPtr(@intFromPtr(bytes.ptr)).?.* = len;
        return true;
    }
    fn remap(ctx: *anyopaque, bytes: []u8, al: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, bytes, al, len, ra)) bytes.ptr else null;
    }
    fn free(ctx: *anyopaque, bytes: []u8, al: std.mem.Alignment, ra: usize) void {
        const self: *Output = @ptrCast(@alignCast(ctx));
        _ = self.blocks.swapRemove(@intFromPtr(bytes.ptr));
        self.parent.rawFree(bytes, al, ra);
    }
};

const Site = struct { live: *bc.PropertyCache, copy: *bc.PropertyCache, shapes: u8, paths: u8, migration: bool, key: u64, fixed: bool };
const Foreign = struct { site: *const bc.Inst, target: *bc.Code };
const Binding = struct { name: []const u8, value: V, constant: bool };
const View = struct { pc: bc.Index, guard: views.Guard, watch: u32 };
const Fixed = struct { pc: bc.Index, value: indexed.Fixed };

/// Working memory that the compiler thread keeps between jobs.
const Scratch = struct {
    emission: Arena.State = .init,
    inlining: Arena.State = .init,

    fn deinit(s: Scratch) void {
        s.emission.promote(Job.a).deinit();
        s.inlining.promote(Job.a).deinit();
    }
};

pub const Job = struct {
    region: []align(std.heap.page_size_min) u8,
    used: usize = 0,
    ranges: std.ArrayList(Range) = .empty,
    vm: *rt.Engine = undefined,
    realm: *rt.Realm = undefined,
    code: *bc.Code = undefined,
    root: *bc.Code = undefined,
    shadow: *rt.Engine = undefined,
    table: *shapes.Table = undefined,
    hooks: jit.Hooks = undefined,
    output: Output = undefined,
    result: jit.Error!bc.Image = undefined,
    codes: std.ArrayList(Entry) = .empty,
    bodies: std.ArrayList(u32) = .empty,
    id: u32 = 0,
    units: std.AutoArrayHashMapUnmanaged(*bc.Program, *bc.Program) = .empty,
    layouts: std.AutoHashMapUnmanaged(*const Layout, *Layout) = .empty,
    sites: std.ArrayList(Site) = .empty,
    foreign: std.ArrayList(Foreign) = .empty,
    bindings: std.AutoArrayHashMapUnmanaged(bc.Index, Binding) = .empty,
    views: std.ArrayList(View) = .empty,
    fixed: std.ArrayList(Fixed) = .empty,
    captures: std.ArrayList(bc.Index) = .empty,
    detached: u64 = 0,
    global_changes: u64 = 0,
    trained_at: u32 = 0,
    state: std.atomic.Value(u32) = .init(free),
    order: std.atomic.Value(u64) = .init(0),
    spent: u64 = 0,
    repeats: u8 = 0,
    leaks: usize = 0,

    const free = 0;
    const queued = 1;
    const running = 2;
    const done = 3;

    const Entry = struct { live: *bc.Code, copy: *bc.Code, depth: u8, full: bool, budget: u8 };
    const a = std.heap.smp_allocator;

    fn reset(job: *Job) void {
        job.used = 0;
        job.ranges.clearRetainingCapacity();
        job.codes.clearRetainingCapacity();
        job.bodies.clearRetainingCapacity();
        job.units.clearRetainingCapacity();
        job.layouts.clearRetainingCapacity();
        job.sites.clearRetainingCapacity();
        job.foreign.clearRetainingCapacity();
        job.bindings.clearRetainingCapacity();
        job.views.clearRetainingCapacity();
        job.fixed.clearRetainingCapacity();
        job.captures.clearRetainingCapacity();
    }

    fn deinit(job: *Job) void {
        job.ranges.deinit(a);
        job.codes.deinit(a);
        job.bodies.deinit(a);
        job.units.deinit(a);
        job.layouts.deinit(a);
        job.sites.deinit(a);
        job.foreign.deinit(a);
        job.bindings.deinit(a);
        job.views.deinit(a);
        job.fixed.deinit(a);
        job.captures.deinit(a);
    }

    // Leave a gap after each block. An address just past the end of one
    // copy then has a single translation.
    fn space(job: *Job, comptime T: type, n: usize) ![]T {
        const start = std.mem.alignForward(usize, job.used, @max(8, @alignOf(T)));
        const len = n * @sizeOf(T);
        if (len > job.region.len or start + len + 8 > job.region.len) return error.OutOfMemory;
        job.used = start + len + 8;
        // A field that is reserved without a copy must not be read.
        if (std.debug.runtime_safety) @memset(job.region[start..][0 .. len + 8], 0xaa);
        return @as([*]T, @ptrCast(@alignCast(job.region.ptr + start)))[0..n];
    }

    // Reserve an address for a live object without reading it.
    fn reserve(job: *Job, comptime T: type, live: [*]const T, n: usize) ![]T {
        const copy = try job.space(T, n);
        try job.ranges.append(a, .{
            .start = @intCast(@intFromPtr(copy.ptr) - @intFromPtr(job.region.ptr)),
            .len = @intCast(n * @sizeOf(T)),
            .live = @intFromPtr(live),
        });
        return copy;
    }

    fn many(job: *Job, comptime T: type, live: []const T) ![]T {
        if (live.len == 0) return &.{};
        const copy = try job.reserve(T, live.ptr, live.len);
        @memcpy(copy, live);
        return copy;
    }

    fn one(job: *Job, comptime T: type, live: *const T) !*T {
        const copy = &(try job.reserve(T, @ptrCast(live), 1))[0];
        copy.* = live.*;
        return copy;
    }

    pub inline fn contains(job: *const Job, address: u64) bool {
        return address -% @intFromPtr(job.region.ptr) < job.region.len;
    }

    /// The live address for a copied one. All other words are unchanged.
    pub fn translate(job: *const Job, word: u64) u64 {
        if (!job.contains(word)) return word;
        return job.find(word) orelse
            std.debug.panic("no live address for a copied input at {d}", .{word - @intFromPtr(job.region.ptr)});
    }

    fn find(job: *const Job, word: u64) ?u64 {
        const at: u32 = @intCast(word - @intFromPtr(job.region.ptr));
        var low: usize = 0;
        var high = job.ranges.items.len;
        while (low < high) {
            const mid = (low + high) / 2;
            if (job.ranges.items[mid].start <= at) low = mid + 1 else high = mid;
        }
        if (low != 0) {
            const r = job.ranges.items[low - 1];
            if (at - r.start <= r.len) return r.live + (at - r.start);
        }
        return null;
    }

    fn layout(job: *Job, live: *const Layout) error{OutOfMemory}!*Layout {
        const t = live.table;
        if (live == &t.root) return &job.table.root;
        if (live == &t.array_root) return &job.table.array_root;
        if (live == &t.external_root) return &job.table.external_root;
        const found = try job.layouts.getOrPut(a, live);
        if (found.found_existing) return found.value_ptr.*;
        const copy = try job.one(Layout, live);
        found.value_ptr.* = copy;
        try job.fix(copy);
        return copy;
    }

    // Names are immutable. Another layout can still extend a shared
    // index, so the copy finds its few names without one.
    fn fix(job: *Job, copy: *Layout) !void {
        copy.table = job.table;
        copy.index = null;
        copy.recent = null;
        if (copy.wider) |next| copy.wider = try job.layout(next);
    }

    fn shape(job: *Job, id: u32) !void {
        const live = job.vm.heap.shapes_table.?;
        if (shapes.Family.profiled(id)) {
            const at = (id - shapes.Family.start) >> 3;
            const family = live.families.items[at];
            const copy = &(try job.reserve(shapes.Family, @ptrCast(family), 1))[0];
            const kind = shapes.Family.kind(family.current.id);
            copy.current = &copy.variants[@backingInt(kind)];
            copy.current.id = family.current.id;
            copy.compiled = family.compiled;
            job.table.families.items[at] = copy;
        } else if (id >= shapes.variant_start) {
            const at = (id - shapes.variant_start) / 2;
            if (at < live.variants.items.len) job.table.variants.items[at] = try job.layout(live.variants.items[at]);
        }
    }

    fn property(job: *Job, live: *bc.PropertyCache, fixed_key: bool, root: bool) !*bc.PropertyCache {
        const copy = try job.one(bc.PropertyCache, live);
        if (live.entries != (bc.PropertyCache{}).entries) {
            copy.entries = try job.one(@TypeOf(live.entries.*), live.entries);
            for (copy.entries) |entry| if (entry.shape >= shapes.variant_start) try job.shape(entry.shape);
        }
        if (live.details) |details| {
            const d = try job.one(@TypeOf(details.*), details);
            copy.details = d;
            if (d.prototype.layout != 0) d.prototype.layout = @intFromPtr(try job.layout(@ptrFromInt(d.prototype.layout)));
        }
        // Native code reads the table itself through its address.
        if (fixed_key) if (live.key.fixed) |t| {
            copy.key.fixed = &(try job.reserve(bc.ShapeTable, @ptrCast(t), 1))[0];
        };
        if (live.paths) |paths| {
            const p = try job.one(@TypeOf(paths.*), paths);
            p.entries = try job.many(@TypeOf(paths.entries[0]), paths.entries);
            for (p.entries[0..p.count]) |*path| {
                if (path.layout) |x| path.layout = try job.layout(x);
                if (path.next) |x| path.next = try job.layout(x);
            }
            copy.paths = p;
        }
        if (root) try job.sites.append(a, .{
            .live = live,
            .copy = copy,
            .shapes = copy.compiled_shapes,
            .paths = copy.compiled_paths,
            .migration = copy.pending_migration,
            .key = copy.key.computed.bits,
            .fixed = fixed_key,
        });
        return copy;
    }

    fn unit(job: *Job, live: *bc.Program) !*bc.Program {
        const found = try job.units.getOrPut(a, live);
        if (found.found_existing) return found.value_ptr.*;
        const copy = try job.one(bc.Program, live);
        found.value_ptr.* = copy;
        copy.extra.items = try job.reserve(bc.TargetSet, live.extra.items.ptr, live.extra.items.len);
        return copy;
    }

    /// A body too deep or too large for the inliner keeps its header.
    /// The header looks like a function that has never run.
    fn reach(job: *Job, live: *bc.Code, depth: u8, from: *const bc.Code) !*bc.Code {
        const full = depth <= 1 or (depth <= max_depth and live.activated and live.owner == from.owner and
            live.tiering.request == .normal and live.insts.len <= max_insts and inlinable(live));
        const copy = try job.header(live);
        const entry = &job.codes.items[live.copied_at];
        if (!full or entry.full) return copy;
        entry.full = true;
        entry.depth = depth;
        copy.activated = live.activated;
        copy.forward_pc = live.forward_pc;
        try job.bodies.append(a, live.copied_at);
        // Bodies are copied in the order of discovery.
        for (0..@min(8, live.insts.len * @sizeOf(bc.Inst) / 64)) |i| @prefetch(@as([*]const u8, @ptrCast(live.insts.ptr)) + i * 64, .{});
        return copy;
    }

    fn header(job: *Job, live: *bc.Code) !*bc.Code {
        if (live.copied_by == job.id) return job.codes.items[live.copied_at].copy;
        const copy = try job.one(bc.Code, live);
        live.copied_by = job.id;
        live.copied_at = @intCast(job.codes.items.len);
        try job.codes.append(a, .{ .live = live, .copy = copy, .depth = 0, .full = false, .budget = live.inline_budget });
        if (live.owner) |u| copy.owner = try job.unit(u);
        copy.callbacks = null;
        if (live.optimized) |image| {
            // The inliner looks for these three properties. It never
            // follows their pointers, which a helper must not do.
            const special = image.register_loops != 0 or image.series.len != 0 or image.memo != null;
            copy.optimized = if (special) try job.one(bc.Image, image) else null;
        }
        copy.activated = false;
        copy.insts = &.{};
        copy.forward_pc = bc.none;
        copy.globals = &.{};
        copy.inline_retry = null;
        return copy;
    }

    // Constructors and ordinary calls share only some restrictions.
    fn inlinable(code: *const bc.Code) bool {
        if (code.eval_mode or code.generator or code.async_fn) return false;
        return switch (code.kind) {
            .function, .method, .arrow => code.regs <= recovery.max_frame,
            else => true,
        };
    }

    fn body(job: *Job, live: *bc.Code, entry: Entry) !void {
        const copy = entry.copy;
        const root = entry.depth == 0;
        const next = entry.depth + 1;
        const vm = job.vm;
        copy.insts = try job.many(bc.Inst, live.insts);
        if (live.extra_tables) |t| {
            copy.extra_tables = try job.one(bc.Code.Tables, t);
            copy.extra_tables.?.literals = try job.many(bc.Literal, t.literals);
            for (copy.extra_tables.?.literals) |*literal| if (literal.layout) |x| {
                literal.layout = try job.layout(x);
            };
        }
        if (live.globals.len != 0) {
            copy.globals = try job.many(bc.GlobalCache, live.globals);
            const values = try job.space(V, live.globals.len);
            for (copy.globals, values) |*slot, *value| {
                if (slot.realm != @intFromPtr(job.realm)) continue;
                slot.realm = @intFromPtr(job.shadow.realm);
                if (slot.epoch != job.realm.global_epoch or slot.address == 0) continue;
                value.* = @as(*const V, @ptrFromInt(slot.address)).*;
                slot.address = @intFromPtr(value);
            }
        }
        if (live.children.len != 0) copy.children = try job.many(*bc.Code, live.children);
        for (copy.insts, 0..) |*ins, i| {
            const pc: bc.Index = @intCast(i);
            if (ins.cache()) |site| ins.payload.property = try job.property(site, ins.e != 0, root);
            if (ins.slot == .literal_store) {
                const store = try job.one(Store, ins.payload.literal_store);
                if (store.array_field.code != null) store.array_field.layout = try job.layout(store.array_field.layout);
                ins.payload.literal_store = store;
            }
            if (ins.callTarget()) |target| {
                ins.payload.target = try job.reach(target, next, live);
                if (root and target.owner != live.owner) try job.foreign.append(a, .{ .site = &live.insts[i], .target = target });
            }
            if (ins.extra_targets != 0) {
                const at = ins.extra_targets - 1;
                const set = &copy.owner.?.extra.items[at];
                set.* = live.owner.?.extra.items[at];
                for (set.targets[0..set.count]) |*target| target.* = try job.reach(target.*, next, live);
            }
            if (ins.op == .closure) {
                // The compiler reads the body of a callback for the next call.
                const child = live.children[ins.b];
                const callback = i + 1 < live.insts.len and live.insts[i + 1].op == .call;
                @constCast(copy.children)[ins.b] = if (callback) try job.reach(child, next, live) else try job.header(child);
            }
            if (!root) continue;
            switch (ins.op) {
                .read_global => {
                    if (ins.feedback == .generic or live.globals[ins.b].realm != @intFromPtr(job.realm)) continue;
                    const found = try job.bindings.getOrPut(a, ins.b);
                    if (found.found_existing) continue;
                    const key = live.keys[ins.b];
                    const cell = job.realm.lexical.get(key);
                    found.value_ptr.* = if (cell) |c|
                        .{ .name = key, .value = c.value, .constant = c.value.isNumber() and !c.repl and !c.changed }
                    else
                        .{ .name = key, .value = V.empty, .constant = false };
                },
                .eq, .ne => if (pc != 0) {
                    if (@import("jit_equality.zig").nullCapture(vm, live, pc, ins.*, live.insts[i - 1]) != null) try job.captures.append(a, pc);
                },
                .get, .set => if (ins.e == 0 and ins.cache() != null) {
                    if (ins.indexed != .dense) try job.view(live, pc, false);
                    if (ins.op == .get) if (indexed.fixed(vm, live, pc)) |value| try job.fixed.append(a, .{ .pc = pc, .value = value });
                },
                .call => if (@import("jit_data_view.zig").matches(ins.*)) try job.view(live, pc, true),
                else => {},
            }
        }
    }

    fn view(job: *Job, live: *const bc.Code, pc: bc.Index, data: bool) !void {
        var buffer: [1]u32 = undefined;
        var watch = std.ArrayList(u32).initBuffer(&buffer);
        var none = std.heap.FixedBufferAllocator.init(&.{});
        const guard = (if (data) try views.dataView(job.vm, live, pc, none.allocator(), &watch) else try views.observe(job.vm, live, pc, none.allocator(), &watch)) orelse return;
        try job.views.append(a, .{ .pc = pc, .guard = guard, .watch = watch.items[0] });
    }

    // Retry records name a call target and bytecode in inlined bodies.
    fn retries(job: *Job, live: *const bc.Code, copy: *bc.Code) !void {
        var link = &copy.inline_retry;
        var node = live.inline_retry;
        while (node) |r| : (node = r.next) {
            const c = try job.one(Retry, r);
            link.* = c;
            link = &c.next;
            if (r.target) |target| c.target = if (target.copied_by == job.id) job.codes.items[target.copied_at].copy else target;
            if (r.previous) |p| c.previous = job.inst(p) orelse try job.one(bc.Inst, p);
            if (c.absence) |*absence| {
                absence.at = job.inst(absence.at) orelse absence.at;
                if (absence.path.layout) |x| absence.path.layout = try job.layout(x);
            }
        }
        link.* = null;
    }

    fn inst(job: *const Job, live: *const bc.Inst) ?*const bc.Inst {
        for (job.codes.items) |entry| {
            if (!entry.full) continue;
            const code = entry.live;
            const at = @intFromPtr(live) -% @intFromPtr(code.insts.ptr);
            if (at < code.insts.len * @sizeOf(bc.Inst)) return &entry.copy.insts[at / @sizeOf(bc.Inst)];
        }
        return null;
    }

    pub fn capture(job: *Job, vm: *rt.Engine, code: *bc.Code, hooks: *const jit.Hooks) error{OutOfMemory}!void {
        job.reset();
        job.vm = vm;
        vm.copies += 1;
        job.id = vm.copies;
        job.realm = vm.realm;
        job.code = code;
        job.detached = vm.detached_buffers;
        job.global_changes = vm.global_changes;
        job.trained_at = code.heat;
        const live_table = vm.heap.shapes_table.?;
        job.shadow = &(try job.reserve(rt.Engine, @ptrCast(vm), 1))[0];
        const realm = &(try job.reserve(rt.Realm, @ptrCast(vm.realm), 1))[0];
        job.table = &(try job.reserve(shapes.Table, @ptrCast(live_table), 1))[0];
        const s = job.shadow;
        s.a = undefined;
        s.options = vm.options;
        s.tier_threshold = vm.tier_threshold;
        s.switched_realm = vm.switched_realm;
        s.realm = realm;
        s.realms = if (vm.realm == vm.realms) realm else vm.realms;
        s.heap.budget = null;
        s.heap.a = a;
        s.heap.shapes_table = job.table;
        s.call_depth = vm.call_depth;
        s.managed_depth = vm.managed_depth;
        s.protectors = try job.one(rt.Protectors, vm.protectors);
        s.emission_scratch = .init;
        s.inline_scratch = .init;
        s.worker_thread = vm.worker_thread;
        s.frame = null;
        s.copied = job;
        realm.next = vm.realm.next;
        realm.global_epoch = vm.realm.global_epoch;
        realm.profiler.recording = vm.realm.profiler.recording;
        realm.lexical = .empty;
        realm.lexical.size = vm.realm.lexical.size;
        const t = job.table;
        t.inspect_fields = live_table.inspect_fields;
        t.variants.items = try job.space(*Layout, live_table.variants.items.len);
        t.families.items = try job.space(*shapes.Family, live_table.families.items.len);
        inline for (.{ "root", "array_root", "external_root" }) |name| {
            @field(t, name) = @field(live_table, name);
            try job.fix(&@field(t, name));
        }
        job.root = try job.reach(code, 0, code);
        var i: usize = 0;
        while (i < job.bodies.items.len) : (i += 1) {
            const entry = job.codes.items[job.bodies.items[i]];
            try job.body(entry.live, entry);
        }
        for (job.codes.items) |entry| {
            if (entry.full and entry.live.inline_retry != null) try job.retries(entry.live, entry.copy);
        }
        job.hooks = hooks.*;
        job.hooks.engine = s;
        job.hooks.copied = job;
        job.output = .{ .parent = vm.a };
    }

    /// May run on any thread. Only the copies and immutable program data
    /// are visible to the compiler.
    pub fn compile(job: *Job, scratch: ?*Scratch) void {
        if (scratch) |s| {
            job.shadow.emission_scratch = s.emission;
            job.shadow.inline_scratch = s.inlining;
        }
        job.output.audit = std.debug.runtime_safety and scratch == null;
        const out = job.output.allocator();
        job.shadow.a = out;
        job.result = jit.compile(out, job.root, .optimized, &job.hooks);
        const used = Scratch{ .emission = job.shadow.emission_scratch, .inlining = job.shadow.inline_scratch };
        if (scratch) |s| s.* = used else used.deinit();
        const image = job.result catch return;
        // The image keeps this arena and can extend it at run time.
        if (image.inline_data) |storage| storage.arena.child_allocator = job.output.parent;
        inline for (@typeInfo(bc.Image).@"struct".field_names) |name| {
            const field = @field(image, name);
            const info = @typeInfo(@TypeOf(field));
            if (info == .pointer and info.pointer.size == .slice and comptime refers(info.pointer.child)) {
                for (field) |*item| job.correct(info.pointer.child, item);
            }
        }
        if (image.inline_data) |storage| for (storage.writers.items) |*writer| job.correct(@TypeOf(writer.*), writer);
        if (image.memo) |memo| job.correct(@TypeOf(memo.*), memo);
        for (job.output.typed.items) |block| block.correct(job, block.address, block.len);
        if (job.output.audit) job.leaks = job.untracked(&image);
        job.output.typed.clearAndFree(a);
    }

    /// Copied addresses in output data of unknown type. Padding can also
    /// keep an old address, so only a count that repeats shows a mistake.
    fn untracked(job: *const Job, image: *const bc.Image) usize {
        var n: usize = 0;
        for (job.output.blocks.keys(), job.output.blocks.values()) |start, len| {
            if (!std.mem.isAligned(start, 8)) continue;
            word: for (@as([*]const u64, @ptrFromInt(start))[0 .. len / 8]) |*word| {
                if (!job.contains(word.*) or job.find(word.*) == null) continue;
                const at = @intFromPtr(word);
                for (job.output.typed.items) |t| if (at -% t.address < t.len * t.size) continue :word;
                inline for (@typeInfo(bc.Image).@"struct".field_names) |name| {
                    const field = @field(image, name);
                    const info = @typeInfo(@TypeOf(field));
                    if (info == .pointer and info.pointer.size == .slice and comptime refers(info.pointer.child)) {
                        if (at -% @intFromPtr(field.ptr) < field.len * @sizeOf(info.pointer.child)) continue :word;
                    }
                }
                n += 1;
            }
        }
        return n;
    }

    /// Replace each pointer to a copied input inside one output value.
    fn correct(job: *const Job, comptime T: type, value: *T) void {
        if (comptime !refers(T)) return;
        switch (@typeInfo(T)) {
            .pointer => |p| {
                const address = if (p.size == .slice) @intFromPtr(value.ptr) else @intFromPtr(value.*);
                if (job.contains(address)) {
                    // The unused part of an array can hold an old address.
                    const live = job.find(address) orelse return;
                    if (p.size == .slice) value.ptr = @ptrFromInt(live) else value.* = @ptrFromInt(live);
                }
            },
            .optional => |o| if (value.* != null) job.correct(o.child, &value.*.?),
            .array => |x| {
                // The tag of an unused element has no meaning.
                if (@typeInfo(x.child) == .@"struct") inline for (@typeInfo(x.child).@"struct".field_names) |name| {
                    if (comptime @typeInfo(@FieldType(x.child, name)) == .@"union" and refers(@FieldType(x.child, name))) @compileError("uncounted " ++ @typeName(T));
                };
                if (@typeInfo(x.child) == .@"union") @compileError("uncounted " ++ @typeName(T));
                for (value) |*item| job.correct(x.child, item);
            },
            .@"struct" => |info| inline for (info.field_names) |name| {
                const field = &@field(value, name);
                if (comptime @hasDecl(T, "counted") and std.mem.eql(u8, T.counted[0], name)) {
                    for (field[0..@field(value, T.counted[1])]) |*item| job.correct(@TypeOf(item.*), item);
                } else job.correct(@TypeOf(field.*), field);
            },
            .@"union" => switch (value.*) {
                inline else => |*item| job.correct(@TypeOf(item.*), item),
            },
            else => comptime unreachable,
        }
    }

    /// Whether the function has learned something that retires an active
    /// image only when it is first observed. It ran in its lower tier
    /// since the copy, so the installed image would never see that event.
    fn outgrown(job: *const Job) bool {
        for (job.code.insts, job.root.insts) |now, old| {
            if (now.indexed != old.indexed) return true;
            if (now.op != .call and now.op != .construct) continue;
            if (now.callTarget() == null) continue;
            const more = old.callTarget() == null or now.extra_targets != old.extra_targets or (now.extra_targets != 0 and
                job.code.owner.?.extra.items[now.extra_targets - 1].count != job.root.owner.?.extra.items[now.extra_targets - 1].count);
            if (more and (jit.CallSite.accepts(now) or @import("execution.zig").inlineCandidate(now))) return true;
        }
        return false;
    }

    /// Dependencies that would have retired this image since the copy.
    fn current(job: *const Job, image: *const bc.Image) bool {
        const vm = job.vm;
        if (vm.realm != job.realm) return false;
        if (image.watched_buffers.len != 0 and vm.detached_buffers != job.detached) return false;
        for (image.field_shapes) |id| if (vm.heap.shapes_table.?.family(id).current.id != id) return false;
        for (job.foreign.items) |f| if (f.site.callTarget() != f.target) return false;
        if (vm.global_changes != job.global_changes and (image.global_writes.len != 0 or
            (image.inline_data != null and image.inline_data.?.writers.items.len != 0))) return false;
        var guard = image.binding_guard;
        while (guard) |w| : (guard = w.owned) {
            const cell = job.realm.lexical.get(w.name) orelse return false;
            if (cell.repl or cell.changed) return false;
            for (job.bindings.values()) |b| {
                if (b.constant and std.mem.eql(u8, b.name, w.name)) {
                    if (!b.value.is(cell.value)) return false;
                    break;
                }
            } else return false;
        }
        for (job.sites.items) |site| {
            if (site.fixed and site.copy.key.computed.bits != site.key and site.live.key.fixed != null) return false;
        }
        return true;
    }

    /// Apply what the compiler recorded in the feedback it read.
    fn commit(job: *Job, image: *const bc.Image) void {
        const table = job.vm.heap.shapes_table.?;
        for (job.codes.items) |entry| {
            if (entry.copy.inline_budget != entry.budget) entry.live.inline_budget = entry.copy.inline_budget;
        }
        for (job.sites.items) |site| {
            const copy = site.copy;
            const live = site.live;
            if (copy.compiled_shapes != site.shapes) live.compiled_shapes = copy.compiled_shapes;
            if (copy.compiled_paths != site.paths) live.compiled_paths = copy.compiled_paths;
            if (copy.pending_migration != site.migration) live.pending_migration = copy.pending_migration;
            if (copy.key.computed.bits != site.key) live.key = copy.key;
            if (copy.entries == live.entries) continue;
            for (copy.entries, 0..) |entry, i| {
                const old = live.entries[i];
                if (entry.shape == old.shape or entry.key != old.key or entry.offset != old.offset) continue;
                if (!shapes.Family.profiled(entry.shape) or !shapes.Family.profiled(old.shape)) continue;
                const family = table.family(entry.shape);
                if (family == table.family(old.shape) and family.current.id == entry.shape) @constCast(live.entries)[i].shape = entry.shape;
            }
        }
        for (image.field_shapes) |id| table.family(id).compiled = true;
    }

    /// Free an image that will not be installed.
    pub fn discard(job: *Job) void {
        const vm = job.vm;
        if (job.result) |image| image.deinit(job.output.allocator()) else |_| {}
        for (job.sites.items) |site| {
            if (!site.fixed or site.copy.key.computed.bits == site.key) continue;
            site.copy.key.fixed.?.destroy(vm.a);
        }
        job.output.deinit();
    }

    /// Hand the image to the engine, or nothing when it is out of date.
    pub fn take(job: *Job) jit.Error!?bc.Image {
        const image = job.result catch |err| {
            job.discard();
            return err;
        };
        if (!job.current(&image)) {
            job.discard();
            return null;
        }
        job.commit(&image);
        job.output.deinit();
        return image;
    }

    // Inputs resolved by the main thread before the copy was complete.
    pub fn binding(job: *const Job, slot: bc.Index) ?V {
        const b = job.bindings.get(slot) orelse return null;
        return if (b.constant) b.value else null;
    }
    pub fn viewGuard(job: *const Job, pc: bc.Index, gpa: Allocator, dependencies: *std.ArrayList(u32)) !?views.Guard {
        for (job.views.items) |v| if (v.pc == pc) {
            if (std.mem.findScalar(u32, dependencies.items, v.watch) == null) try dependencies.append(gpa, v.watch);
            return v.guard;
        };
        return null;
    }
    pub fn element(job: *const Job, pc: bc.Index) ?indexed.Fixed {
        for (job.fixed.items) |f| if (f.pc == pc) return f.value;
        return null;
    }
    pub fn capturedNull(job: *const Job, pc: bc.Index) bool {
        return std.mem.findScalar(bc.Index, job.captures.items, pc) != null;
    }
};

// The types of everything that a job copies.
fn input(comptime T: type) bool {
    for (.{
        bc.Code,           bc.Program,    bc.Inst,        bc.PropertyCache,                bc.PropertyEntry,                        bc.PrototypeCache,
        bc.PrimitiveCache, bc.ShapeTable, bc.GlobalCache, bc.Literal,                      bc.TargetSet,                            bc.Code.Tables,
        bc.Image,          Layout,        shapes.Family,  shapes.Table,                    rt.Engine,                               rt.Realm,
        rt.Protectors,     Retry,         Retry.Absence,  @import("access_path.zig").Path, [bc.PropertyCache.ways]bc.PropertyEntry,
    }) |X| if (T == X) return true;
    return false;
}

fn refers(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| if (@typeInfo(p.child) == .@"fn" or p.child == anyopaque) false else input(p.child),
        .optional => |o| refers(o.child),
        .array => |x| refers(x.child),
        .@"struct" => |info| {
            if (T == Arena or T == Allocator or info.layout == .@"packed") return false;
            if (T == bc.PrototypeCache or T == bc.GlobalCache or T == bc.PropertyCache or T == bc.Inst)
                @compileError("an image cannot hold a copy of " ++ @typeName(T));
            inline for (info.field_names) |name| if (refers(@FieldType(T, name))) return true;
            return false;
        },
        .@"union" => |info| {
            inline for (info.field_names) |name| if (refers(@FieldType(T, name))) {
                if (info.tag_type == null) @compileError("unchecked union " ++ @typeName(T));
                return true;
            };
            return false;
        },
        else => false,
    };
}

/// Called for each block that an image owns. Direct compilation has
/// nothing to correct.
pub inline fn track(a: Allocator, comptime T: type, data: []T) error{OutOfMemory}!void {
    if (a.vtable != &Output.vtable) return;
    const out: *Output = @ptrCast(@alignCast(a.ptr));
    if (!out.audit and comptime !refers(T)) return;
    try out.typed.append(Job.a, .{ .address = @intFromPtr(data.ptr), .len = data.len, .size = @sizeOf(T), .correct = struct {
        fn run(job: *const Job, address: usize, len: usize) void {
            for (@as([*]T, @ptrFromInt(address))[0..len]) |*item| job.correct(T, item);
        }
    }.run });
}

pub fn mapRegion(n: usize) ?[]align(std.heap.page_size_min) u8 {
    const whole: usize = 1 << 33;
    const total = region_bytes * n;
    const memory = std.posix.mmap(null, whole, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0) catch return null;
    const base = @intFromPtr(memory.ptr);
    // The low half of every address is out of range for the 32-bit
    // fields that could sit beside a matching high half.
    const start = std.mem.alignForward(usize, base, 1 << 32) + low_half;
    const first = start - base;
    std.posix.munmap(memory[0..first]);
    std.posix.munmap(@alignCast(memory[first + total ..]));
    const region: []align(std.heap.page_size_min) u8 = @alignCast(memory[first..][0..total]);
    if (std.os.linux.mprotect(region.ptr, region.len, .{ .READ = true, .WRITE = true }) != 0) {
        std.posix.munmap(region);
        return null;
    }
    return region;
}

const linux = std.os.linux;
fn wait(word: *const std.atomic.Value(u32), seen: u32) void {
    _ = linux.futex_4arg(&word.raw, .{ .cmd = .WAIT, .private = true }, seen, null);
}
fn wake(word: *const std.atomic.Value(u32), n: u32) void {
    _ = linux.futex_3arg(&word.raw, .{ .cmd = .WAKE, .private = true }, n);
}
fn clock() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub const supported = builtin.os.tag == .linux and bc.supported and !builtin.single_threaded;

pub const Stats = struct {
    jobs: u64 = 0,
    installed: u64 = 0,
    /// A dependency changed while the function was being compiled.
    stale: u64 = 0,
    /// New call feedback arrived first. The function was copied again.
    repeated: u64 = 0,
    failed: u64 = 0,
    /// The program was freed or the engine is exiting.
    canceled: u64 = 0,
    /// Hot entries that found every slot in use.
    busy: u64 = 0,
    copied_bytes: u64 = 0,
    copy_ns: u64 = 0,
    compile_ns: u64 = 0,
    install_ns: u64 = 0,
    wait_ns: u64 = 0,
};

/// The compiler threads of one engine. The engine's thread owns each free
/// or finished job, and a compiler thread owns a running one.
pub const Background = struct {
    region: []align(std.heap.page_size_min) u8,
    jobs: [slots]Job,
    next: u64 = 0,
    // A change tells an idle thread to look at the jobs again.
    posted: std.atomic.Value(u32) = .init(0),
    sleeping: std.atomic.Value(u32) = .init(0),
    waiting: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    /// Tests hold queued jobs to change the engine before they run.
    hold: std.atomic.Value(bool) = .init(false),
    threads: [helpers]std.Thread = undefined,
    started: usize = 0,
    stats: Stats = .{},

    pub fn start(vm: *rt.Engine) ?*Background {
        const o = &vm.options;
        // The copy does not describe these modes. A heap budget and the
        // execution limits are not shared with other threads.
        if (o.jit != .auto or vm.metered() or o.parent_interrupt != null or o.profile or o.group != null or
            vm.heap.budget != null or o.dialect.native_syntax or o.dialect.coverage != .off or vm.worker_thread) return null;
        const b = vm.a.create(Background) catch return null;
        const region = mapRegion(slots) orelse {
            vm.a.destroy(b);
            return null;
        };
        b.* = .{ .region = region, .jobs = undefined };
        for (&b.jobs, 0..) |*job, i| job.* = .{ .region = @alignCast(region[i * region_bytes ..][0..region_bytes]) };
        for (&b.threads) |*t| {
            t.* = std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, run, .{b}) catch break;
            b.started += 1;
        }
        if (b.started != 0) return b;
        std.posix.munmap(region);
        vm.a.destroy(b);
        return null;
    }

    fn run(b: *Background) void {
        var scratch: Scratch = .{};
        defer scratch.deinit();
        while (true) {
            const seen = b.posted.load(.seq_cst);
            if (b.stop.load(.acquire)) return;
            if (if (b.hold.load(.acquire)) null else b.oldest()) |job| {
                if (job.state.cmpxchgStrong(Job.queued, Job.running, .acquire, .monotonic) != null) continue;
                const t = clock();
                job.compile(&scratch);
                job.spent = clock() - t;
                job.state.store(Job.done, .seq_cst);
                if (b.waiting.load(.seq_cst)) wake(&job.state, 1);
                continue;
            }
            _ = b.sleeping.fetchAdd(1, .seq_cst);
            if (b.posted.load(.seq_cst) == seen) wait(&b.posted, seen);
            _ = b.sleeping.fetchSub(1, .seq_cst);
        }
    }

    fn oldest(b: *Background) ?*Job {
        var best: ?*Job = null;
        var order: u64 = std.math.maxInt(u64);
        for (&b.jobs) |*job| {
            if (job.state.load(.acquire) != Job.queued) continue;
            // Another thread can take the job and the engine can reuse
            // it. A stale order only affects which job runs first.
            const n = job.order.load(.monotonic);
            if (n < order) {
                order = n;
                best = job;
            }
        }
        return best;
    }

    fn post(b: *Background, n: u32) void {
        _ = b.posted.fetchAdd(1, .seq_cst);
        if (b.sleeping.load(.seq_cst) != 0) wake(&b.posted, n);
    }

    /// Wait for a job that a compiler thread has or will take.
    fn join(b: *Background, job: *Job) void {
        const t = clock();
        defer b.stats.wait_ns += clock() - t;
        b.waiting.store(true, .seq_cst);
        while (true) {
            const state = job.state.load(.seq_cst);
            if (state == Job.done) break;
            wait(&job.state, state);
        }
        b.waiting.store(false, .monotonic);
    }

    /// Release a finished job, or queue it again with new feedback.
    fn finish(b: *Background, vm: *rt.Engine, job: *Job) bool {
        b.stats.compile_ns += job.spent;
        const code = job.code;
        if (job.repeats < 2 and code.optimized == null and code.optimized_depth == 0 and !code.tiering.retire_image and
            code.tiering.request == .normal and vm.realm == job.realm and job.outgrown())
        {
            job.discard();
            if (b.copy(vm, job, code)) {
                job.repeats += 1;
                b.stats.repeated += 1;
                return false;
            } else |_| {
                code.compiling = false;
                job.state.store(Job.free, .release);
                return true;
            }
        }
        b.install(vm, job);
        return true;
    }

    fn copy(b: *Background, vm: *rt.Engine, job: *Job, code: *bc.Code) error{OutOfMemory}!void {
        const t = clock();
        defer b.stats.copy_ns += clock() - t;
        const hooks = @import("execution.zig").compilerHooks(vm, .optimized);
        try job.capture(vm, code, &hooks);
        b.next += 1;
        job.order.store(b.next, .monotonic);
        b.stats.jobs += 1;
        b.stats.copied_bytes += job.used;
        job.state.store(Job.queued, .release);
        b.post(1);
    }

    fn install(b: *Background, vm: *rt.Engine, job: *Job) void {
        const t = clock();
        defer b.stats.install_ns += clock() - t;
        const code = job.code;
        code.compiling = false;
        defer job.state.store(Job.free, .release);
        // The function may have been retired or compiled in the meantime.
        if (code.optimized != null or code.tiering.retire_image or code.tiering.request != .normal) {
            job.discard();
            b.stats.stale += 1;
            return;
        }
        const image = job.take() catch |err| {
            if (err != error.OutOfMemory) code.jit_failed = true;
            b.stats.failed += 1;
            return;
        } orelse {
            b.stats.stale += 1;
            return;
        };
        // Another thread wrote and published the instructions.
        if (comptime builtin.cpu.arch == .aarch64) asm volatile ("isb");
        const entry = @import("execution.zig").install(vm, code, .optimized, image) catch return;
        entry.trained_at = job.trained_at;
        b.stats.installed += 1;
    }

    /// Before the engine frees a program, no job may refer to it.
    pub fn cancel(b: *Background, unit: ?*const bc.Program) void {
        for (&b.jobs) |*job| {
            const state = job.state.load(.acquire);
            if (state == Job.free) continue;
            // The compiler only reads this table.
            if (unit) |u| if (!job.units.contains(@constCast(u))) continue;
            if (state != Job.queued or job.state.cmpxchgStrong(Job.queued, Job.free, .acquire, .acquire) != null) {
                b.join(job);
                job.discard();
                job.state.store(Job.free, .release);
            }
            job.code.compiling = false;
            b.stats.canceled += 1;
        }
    }

    pub fn deinit(b: *Background, vm: *rt.Engine) void {
        b.cancel(null);
        b.stop.store(true, .release);
        b.post(helpers);
        for (b.threads[0..b.started]) |t| t.join();
        for (&b.jobs) |*job| job.deinit();
        std.posix.munmap(b.region);
        vm.a.destroy(b);
        vm.background = null;
    }

    /// Let held jobs run and wait for all of them. The next hot entry or
    /// backedge of each function installs its image.
    pub fn settle(b: *Background) void {
        b.hold.store(false, .release);
        b.post(helpers);
        for (&b.jobs) |*job| if (job.state.load(.acquire) != Job.free) b.join(job);
    }
};

/// Whether the optimized tier can be entered now. A false result leaves
/// the function in its current tier until a copy of it is compiled.
pub noinline fn ready(vm: *rt.Engine, code: *bc.Code) bool {
    if (comptime !supported) return true;
    // A host can add a limit while the engine is running.
    if (vm.metered()) return true;
    const b = vm.background orelse blk: {
        vm.background = Background.start(vm) orelse {
            vm.options.jit_background = .off;
            return true;
        };
        break :blk vm.background.?;
    };
    if (code.compiling) {
        for (&b.jobs) |*job| {
            const state = job.state.load(.acquire);
            if (state == Job.free or job.code != code) continue;
            if (state != Job.done) return false;
            // A stale or failed image falls back to the direct path.
            return b.finish(vm, job);
        }
        unreachable;
    }
    // An active image, an explicit request or a failure keeps the
    // ordinary transition.
    if (code.optimized_depth != 0 or code.tiering.request != .normal or code.jit_failed) return true;
    // Prefer the first slot. Its memory is the most likely to be cached.
    var slot: ?*Job = null;
    for (&b.jobs) |*job| {
        const state = job.state.load(.acquire);
        if (state != Job.free and (state != Job.done or !b.finish(vm, job))) continue;
        if (slot == null) slot = job;
    }
    const job = slot orelse {
        b.stats.busy += 1;
        return false;
    };
    // The copy reads the old image, and nothing runs the function before
    // this returns.
    b.copy(vm, job, code) catch return true;
    job.repeats = 0;
    if (code.optimized) |old| old.destroy(vm.a);
    code.optimized = null;
    code.tiering.invalidated = false;
    code.compiling = true;
    return false;
}

/// Compile twice and compare. This checks the copied inputs and the
/// translation of every address in the machine code. The image from the
/// copy is installed.
pub const Check = struct {
    pub const Counts = struct { same: usize = 0, different: usize = 0, stale: usize = 0, leaks: usize = 0 };
    job: Job,
    counts: Counts = .{},

    pub fn run(vm: *rt.Engine, code: *bc.Code, hooks: *const jit.Hooks) ?(jit.Error!bc.Image) {
        if (comptime !supported) return null;
        if (vm.worker_thread or vm.heap.budget != null) return null;
        const check = vm.background_check orelse blk: {
            const check = vm.a.create(Check) catch return null;
            check.* = .{ .job = .{ .region = mapRegion(1) orelse {
                vm.a.destroy(check);
                return null;
            } } };
            vm.background_check = check;
            break :blk check;
        };
        const job = &check.job;
        job.capture(vm, code, hooks) catch return null;
        job.compile(null);
        const copied = job.result;
        var blocks = job.output.blocks.clone(Job.a) catch return null;
        defer blocks.deinit(Job.a);
        check.counts.leaks += job.leaks;
        // Take the image first. Its field tables are then also the ones
        // that a direct compilation finds.
        const taken = job.take();
        var direct = Output{ .parent = vm.a };
        defer direct.deinit();
        if (jit.compile(direct.allocator(), code, .optimized, hooks)) |image| {
            defer image.deinit(direct.allocator());
            if (copied) |other| {
                if (taken catch null == null) check.counts.stale += 1 else check.count(code, matches(&direct.blocks, image.memory, &blocks, other.memory));
            } else |_| check.count(code, false);
        } else |err| check.count(code, if (copied) |_| false else |other| err == other);
        return (taken catch |err| return err) orelse null;
    }

    fn count(check: *Check, code: *const bc.Code, same: bool) void {
        if (same) check.counts.same += 1 else {
            check.counts.different += 1;
            if (!builtin.is_test) std.debug.print("[background] {s} differs from direct compilation\n", .{code.name});
        }
    }

    /// Two images match if their code is identical apart from pointers
    /// to the data that each of them owns.
    fn matches(left: *const Output.Blocks, p: []const u8, right: *const Output.Blocks, q: []const u8) bool {
        if (p.len != q.len) return false;
        var i: usize = 0;
        next: while (i < p.len) {
            if (p[i] == q[i]) {
                i += 1;
                continue;
            }
            if (builtin.cpu.arch == .aarch64) {
                // An address is split over up to four instructions.
                i = std.mem.alignBackward(usize, i, 4);
                const x = wide(p, i) orelse return false;
                const y = wide(q, i) orelse return false;
                if (!inside(left, x.value) or !inside(right, y.value)) return false;
                i = @min(x.end, y.end);
                continue;
            }
            var at = i -| 7;
            while (at <= i and at + 8 <= p.len) : (at += 1) {
                const x = std.mem.readInt(u64, p[at..][0..8], .little);
                const y = std.mem.readInt(u64, q[at..][0..8], .little);
                if (inside(left, x) and inside(right, y)) {
                    i = at + 8;
                    continue :next;
                }
            }
            return false;
        }
        return true;
    }

    // The movz and movk sequence that contains one instruction.
    fn wide(code: []const u8, at: usize) ?struct { value: u64, end: usize } {
        const word = struct {
            fn read(bytes: []const u8, i: usize) u32 {
                return std.mem.readInt(u32, bytes[i..][0..4], .little);
            }
        }.read;
        var i = at;
        while (word(code, i) & 0xff800000 == 0xf2800000) {
            if (i < 4) return null;
            i -= 4;
        }
        const first = word(code, i);
        if (first & 0xff800000 != 0xd2800000) return null;
        const reg = first & 31;
        var value = @as(u64, first >> 5 & 0xffff) << @intCast((first >> 21 & 3) * 16);
        i += 4;
        while (i + 4 <= code.len) : (i += 4) {
            const ins = word(code, i);
            if (ins & 0xff800000 != 0xf2800000 or ins & 31 != reg) break;
            value |= @as(u64, ins >> 5 & 0xffff) << @intCast((ins >> 21 & 3) * 16);
        }
        return .{ .value = value, .end = i };
    }

    fn inside(blocks: *const Output.Blocks, address: u64) bool {
        for (blocks.keys(), blocks.values()) |start, len| if (address -% start <= len) return true;
        return false;
    }

    pub fn deinit(check: *Check, vm: *rt.Engine) void {
        std.posix.munmap(check.job.region);
        check.job.deinit();
        vm.a.destroy(check);
        vm.background_check = null;
    }
};
