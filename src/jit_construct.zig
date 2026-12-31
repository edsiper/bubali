//! Specialize straightforward constructors as private field calculations
//! followed by one allocation. The generated code passes a contiguous
//! array of tagged values on the machine stack. No JS runs before commit.
//! A guard failure enters ordinary [[Construct]] at the original call site.
const std = @import("std");
const rt = @import("vm.zig");
const bc = @import("bytecode.zig");
const mem = @import("heap.zig");
const loop = @import("jit_loop.zig");
const arrays = @import("jit_new_array.zig");
const V = bc.Value;
const Object = mem.Object;
const shapes = @import("shapes.zig");

pub const Hook = *const fn (*anyopaque, *Program, [*]const V) callconv(.c) bc.Status;

/// Recognize constructors whose entire body forwards the receiver and
/// the unmodified arguments list to a method. Track register provenance:
/// even an extra property read or a different receiver is observable.
pub fn member(code: *const bc.Code) ?mem.Name {
    if (code.forward_pc == bc.none or code.regs > 64 or code.insts.len > 40 or
        code.kind != .function or code.async_fn or code.generator or code.eval_mode) return null;
    const list_slot = code.forward_slot;
    const Kind = enum { unknown, receiver, list, method, apply, constant, result };
    const Source = struct { kind: Kind = .unknown, key: bc.Index = 0 };
    var slots: [64]Source = @splat(.{});
    var name: ?mem.Name = null;
    var applied = false;
    var called = false;
    for (code.insts, 0..) |ins, pc| {
        if (ins.handler != bc.none or ins.evalScope() != null) return null;
        switch (ins.op) {
            .declare_local => {},
            .constant => slots[ins.a] = .{ .kind = .constant, .key = ins.b },
            .move => slots[ins.a] = slots[ins.b],
            .read_local => {
                if (ins.b == 1) slots[ins.a] = .{ .kind = .receiver } else if (ins.b == list_slot) slots[ins.a] = .{ .kind = .list } else return null;
            },
            .get => {
                if (ins.d != bc.none or slots[ins.c].kind != .constant) return null;
                const key = code.constants[slots[ins.c].key];
                if (!key.isString()) return null;
                if (slots[ins.b].kind == .receiver and name == null) {
                    name = key.bytes();
                    slots[ins.a] = .{ .kind = .method };
                } else if (slots[ins.b].kind == .method and !applied and std.mem.eql(u8, key.bytes(), "apply")) {
                    applied = true;
                    slots[ins.a] = .{ .kind = .apply };
                } else return null;
            },
            .call => {
                if (pc != code.forward_pc or ins.e != 2 or ins.c == bc.none or slots[ins.b].kind != .apply or
                    slots[ins.c].kind != .method or slots[ins.d].kind != .receiver or slots[ins.d + 1].kind != .list) return null;
                called = true;
                slots[ins.a] = .{ .kind = .result };
            },
            .ret => {
                if (!called) return null;
                return switch (slots[ins.a].kind) {
                    .constant, .receiver, .result => name,
                    else => null,
                };
            },
            else => return null,
        }
    }
    return null;
}

/// A revision belongs to exactly one live object and is retired before
/// descriptor storage moves. Updating the value in place need not change
/// it, so every invocation must still load the slot. The weak address is
/// never followed on a revision mismatch, including after address reuse.
pub const Slot = struct {
    revision: u32 = 0,
    address: usize = 0,

    inline fn current(slot: *const Slot, object: *const Object) ?V {
        if (slot.revision == 0 or slot.revision != object.header.revision) return null;
        return slot.load();
    }

    inline fn load(slot: *const Slot) V {
        std.debug.assert(slot.revision != 0);
        const value: *const V = @ptrFromInt(slot.address);
        return value.*;
    }

    inline fn read(slot: *Slot, vm: *rt.Engine, object: *Object, name: mem.Name) ?V {
        if (slot.current(object)) |value| return value;
        const value = object.props.valuePtr(name, false) orelse return null;
        slot.revision = vm.heap.revision(object) orelse 0;
        slot.address = @intFromPtr(value);
        return value.*;
    }
};

pub const Forward = struct {
    key: mem.Name,
    code: *bc.Code,
    method: Slot = .{},
    apply: Slot = .{},
    method_revision: u32 = 0,
    builtin_revision: u32 = 0,

    /// A hit proves the same function object, its lack of an own
    /// 'apply', and the same Function.prototype link. Always reload
    /// the initializer. A live apply protector covers the final slot
    /// after a successful check of the original builtin. A retired
    /// protector requires a live slot read, even after restoration.
    inline fn matches(f: *const Forward, vm: *const rt.Engine, parent: *const Object) bool {
        // The checked first link also proves the initializer slot.
        std.debug.assert(f.method.revision == parent.header.revision);
        const value = f.method.load();
        if (!value.isObject()) return false;
        const method = Object.from(value);
        if (method.header.revision != f.method_revision or f.code.tiering.request != .normal) return false;
        std.debug.assert(method.functionCode() == f.code);
        if (f.builtin_revision != 0 and vm.protectors.function_apply) return true;
        const apply = f.apply.current(Object.from(method.proto)) orelse return false;
        return apply.isObject() and f.builtin_revision != 0 and Object.from(apply).header.revision == f.builtin_revision;
    }
};

fn initializer(vm: *rt.Engine, proto: V, name: mem.Name, cache: ?*Forward) ?*bc.Code {
    if (!proto.isObject()) return null;
    const parent = Object.from(proto);
    if (parent.realm != vm.realm or parent.data != .ordinary or proto.is(vm.realm.global)) return null;
    const value = if (cache) |f| f.method.read(vm, parent, name) orelse return null else (parent.props.valuePtr(name, false) orelse return null).*;
    if (!value.isObject()) return null;
    const method = Object.from(value);
    const code = method.functionCode() orelse return null;
    code.prepare(vm) catch return null;
    if (code.tiering.request != .normal) return null;
    if (cache == null or cache.?.method_revision == 0 or cache.?.method_revision != method.header.revision) {
        if (method.realm != vm.realm or !method.proto.is(vm.proto(.function)) or method.props.contains("apply")) return null;
        if (cache) |c| c.method_revision = vm.heap.revision(method) orelse 0;
    }
    const owner = Object.from(method.proto);
    const apply = if (cache) |f| f.apply.read(vm, owner, "apply") orelse return null else (owner.props.valuePtr("apply", false) orelse return null).*;
    if (!apply.isObject()) return null;
    const fn_obj = Object.from(apply);
    if (cache == null or cache.?.builtin_revision == 0 or cache.?.builtin_revision != fn_obj.header.revision) {
        if (fn_obj.realm != vm.realm or fn_obj.data != .native or fn_obj.data.native.family != .function or
            !std.mem.eql(u8, fn_obj.data.native.name, "apply")) return null;
        if (cache) |c| c.builtin_revision = vm.heap.revision(fn_obj) orelse 0;
    }
    return code;
}

/// Retain feedback for a single nested construction among ordinary
/// field assignments. SSA validates register provenance and both live
/// constructors after the two sites have executed.
pub fn nestedInitializer(code: *const bc.Code) ?bc.Index {
    const body = code.insts;
    if ((code.kind != .function and code.kind != .method) or code.async_fn or code.generator or code.eval_mode or
        code.regs > @import("jit_resume.zig").max_regs or std.mem.findScalar(bool, code.boxed, true) != null or
        body.len < 4 or body.len > 64) return null;
    const end = body.len - 2;
    const literal = body[end];
    const ret = body[end + 1];
    if (literal.op != .constant or !code.constants[literal.b].is(V.undef) or
        ret.op != .ret or ret.a != literal.a) return null;
    for (body) |ins| if (ins.handler != bc.none or ins.evalScope() != null) return null;
    var pc: ?bc.Index = null;
    var fields: u8 = 0;
    for (body[0..end], 0..) |ins, i| switch (ins.op) {
        .move => if (ins.a < 3 and ins.a != ins.b) return null,
        .read_local => if (ins.a < 3 and (ins.a != 1 or ins.b != 1)) return null,
        .declare_local, .init_local, .constant, .argument, .read_global, .get => if (ins.a < 3) return null,
        .set => {
            if (ins.d != bc.none or ins.e == 0 or ins.a != 1 or fields == loop.max_fields) return null;
            fields += 1;
        },
        .if_true, .if_false => {
            // A short circuit with a literal RHS can select between
            // two pure values. Exclude branch-specific register clears.
            if (ins.a < 3 or ins.c != 0 or ins.b != i + 3 or ins.b > end) return null;
            const rhs = body[i + 1];
            const take = body[i + 2];
            if (rhs.op != .constant or rhs.a == ins.a or take.op != .move or take.a != ins.a or take.b != rhs.a) return null;
        },
        .construct => {
            if (pc != null or ins.a < 3 or ins.e == bc.none or ins.d == bc.none or i + 1 >= end) return null;
            const put = body[i + 1];
            if (put.op != .set or put.c != ins.a or put.b == ins.a) return null;
            pc = @intCast(i);
        },
        else => return null,
    };
    return pc;
}

/// Inline an ordinary constructor after allocating its actual receiver.
/// Tail transfers in the constructor itself would require a separate
/// return continuation, so leave those to direct entry.
pub fn resumable(call: bc.Inst) bool {
    if (!@import("jit_global.zig").direct(call) or call.tail or call.evalScope() != null) return false;
    const body = call.callTarget().?;
    if (!body.activated or body.has_tail_calls or body.heat < 16) return false;
    // Even without a nested call, a short initializer can add optional
    // fields after earlier stores. Resume the cold arm with the same
    // receiver and continue from the first untrained operation.
    if (body.insts.len <= 128 and body.peak_backedges == 0) for (body.insts) |op| {
        if (op.op == .if_true or op.op == .if_false) return true;
    };
    if (body.call_sites == 0) return false;
    for (body.insts) |op| {
        if (op.op == .call and (op.callTarget() != null or op.builtinCall().intrinsic == .function_call)) return true;
    }
    return false;
}

/// A standalone 'new' needs the SSA constructor path when a child
/// literal supplies a field. Preflight before recording a delegated
/// target or invalidating code for the first observation at a site.
pub fn composed(call: bc.Inst, method: ?*bc.Code) bool {
    const body = method orelse call.callTarget() orelse return false;
    if (nestedInitializer(body) != null) return true;
    if (body.insts.len > loop.max_constructor_body) return false;
    for (body.insts) |ins| {
        if (ins.op != .object and ins.op != .array) continue;
        var child = loop.ChildLiteral{};
        const plan = loop.Plan.instance(call, method, &child) orelse return false;
        return child.pc != bc.none and plan.num_calls == 0 and plan.num_regions == 0 and plan.num_distinct == 0;
    }
    return false;
}

/// Store the method's bytecode in the caller's traced target set. The
/// method, its current apply property and receiver are checked again at
/// commit. A new closure may share code but have a different prototype.
pub fn observe(vm: *rt.Engine, owner: ?*bc.Program, site: *bc.Inst, ctor: *Object) bool {
    if (ctor.realm != vm.realm or ctor.itemSlice().len != 0) return false;
    const wrapper = site.callTarget() orelse return false;
    const name = member(wrapper) orelse return false;
    const proto = ctor.props.valuePtr("prototype", false) orelse return false;
    const target = initializer(vm, proto.*, name, null) orelse return false;
    const unit = owner orelse return false;
    if (unit.extra.items.len >= std.math.maxInt(u16)) return false;
    if (!target.activated) target.activate(vm) catch return false;
    if (loop.Plan.initializer(site.*, target) == null and !composed(site.*, target)) return false;
    var set = bc.TargetSet{ .count = 1 };
    set.targets[0] = target;
    unit.extra.append(unit.arena.allocator(), set) catch return false;
    site.extra_targets = @intCast(unit.extra.items.len);
    return true;
}

pub const Program = struct {
    pc: bc.Index,
    prototype: Slot = .{},
    forwarded: ?Forward = null,
    names: [loop.max_fields]mem.Name = undefined,
    count: u8 = 0,
    // Slots proved numeric by the caller's guards or SSA operations.
    numbers: u8 = 0,
    sparse: bool = false,
    pair: bool = false,
    // Eligibility for publishing an inline record with the cached layout.
    // The allocator still checks for later widening before using a slot.
    inline_record: bool = false,
    layout: ?*@import("shapes.zig").Layout = null,
    revisions: [6]u32 = @splat(0),

    pub fn init(pc: bc.Index, p: *const loop.Plan) Program {
        var out = Program{ .pc = pc };
        for (p.fields[0..p.num_fields]) |field| if (field.write) {
            out.names[out.count] = field.name;
            out.count += 1;
            if (field.name.len != 0 and std.ascii.isDigit(field.name[0])) out.sparse = true;
        };
        return out;
    }

    /// The assignment of every field must create an own data property.
    /// A setter, a non-writable inherited property, a proxy or an exotic
    /// prototype requires full construction. Check every link even on a
    /// revision hit, since setPrototypeOf can replace the next link.
    fn permits(p: *Program, vm: *rt.Engine, start: V) bool {
        if (p.count == 0) return true;
        var proto = start;
        for (&p.revisions, 0..) |*stamp, i| {
            if (proto.is(V.nil)) {
                // Publish only after every check succeeded. A partial
                // refresh may leave usable slots but cannot prove the
                // length of the chain or the initializer's identity.
                // Native checks may only follow a cached slot after a
                // nonzero identity match. An unstamped constructor can
                // share a pair of previously stamped prototype objects.
                p.pair = i == 2 and p.prototype.revision != 0 and p.revisions[0] != 0 and p.revisions[1] != 0 and
                    (p.forwarded == null or (p.forwarded.?.method_revision != 0 and p.forwarded.?.builtin_revision != 0));
                return true;
            }
            if (!proto.isObject()) return false;
            const obj = Object.from(proto);
            if (stamp.* == 0 or obj.header.revision != stamp.*) {
                if (obj.data != .ordinary or obj.realm != vm.realm or proto.is(vm.realm.global)) return false;
                for (p.names[0..p.count]) |name| {
                    if (obj.props.get(name)) |d| if (d.accessor or !d.writable) return false;
                }
                stamp.* = vm.heap.revision(obj) orelse 0;
            }
            proto = obj.proto;
        }
        return proto.is(V.nil);
    }

    pub fn enclosing(pc: bc.Index, fields: []const mem.Name, key: ?mem.Name, method: *bc.Code) Program {
        var p = Program{ .pc = pc, .count = @intCast(fields.len) };
        if (key) |k| p.forwarded = .{ .key = k, .code = method };
        @memcpy(p.names[0..fields.len], fields);
        for (fields) |field| {
            if (field.len != 0 and std.ascii.isDigit(field[0])) p.sparse = true;
        }
        return p;
    }

    /// Both constructions must create the same own data properties,
    /// and a forwarding constructor must invoke the same initializer.
    pub fn sameChecks(p: *const Program, other: *const Program) bool {
        if (p.count != other.count or (p.forwarded == null) != (other.forwarded == null)) return false;
        if (p.forwarded) |*init_fn| {
            const prior = &other.forwarded.?;
            if (init_fn.code != prior.code or !std.mem.eql(u8, init_fn.key, prior.key)) return false;
        }
        for (p.names[0..p.count], other.names[0..other.count]) |a, b|
            if (!std.mem.eql(u8, a, b)) return false;
        return true;
    }

    /// The common two-link chain can share the first object's checks
    /// with a forwarded initializer. Both revisions have to be live.
    /// Longer chains, primitive prototypes and partial cache fills use
    /// the complete descriptor walk.
    inline fn cached(p: *const Program, vm: *const rt.Engine, ctor: *const Object) ?V {
        if (!p.pair) return null;
        const proto = p.prototype.current(ctor) orelse return null;
        if (!proto.isObject()) return null;
        const parent = Object.from(proto);
        if (parent.header.revision != p.revisions[0]) return null;
        if (p.forwarded) |*f| if (!f.matches(vm, parent)) return null;
        // replacePrototype retires the revision before changing a link.
        // The exact revisions prove both the tags and the null tail.
        std.debug.assert(parent.proto.isObject());
        const last = Object.from(parent.proto);
        if (last.header.revision != p.revisions[1]) return null;
        std.debug.assert(last.proto.is(V.nil));
        return proto;
    }

    /// The same proof for a forwarding constructor inside an SSA region.
    /// The region's entry established the realm and the available depth.
    inline fn quick(p: *const Program, vm: *const rt.Engine, ctor: *const Object) ?V {
        if (!p.pair or !vm.protectors.function_apply) return null;
        std.debug.assert(p.prototype.revision != 0 and p.forwarded.?.builtin_revision != 0);
        if (ctor.header.revision != p.prototype.revision) return null;
        const proto = p.prototype.load();
        if (!proto.isObject()) return null;
        const parent = Object.from(proto);
        if (parent.header.revision != p.revisions[0]) return null;
        const last = Object.from(parent.proto);
        if (last.header.revision != p.revisions[1]) return null;
        const m = &p.forwarded.?;
        const method = m.method.load();
        if (!method.isObject() or Object.from(method).header.revision != m.method_revision or m.code.tiering.request != .normal) return null;
        return proto;
    }

    fn validate(p: *Program, vm: *rt.Engine, ctor: *Object) ?V {
        if (ctor.realm != vm.realm) return null;
        if (p.forwarded != null and vm.options.max_call_depth -| vm.call_depth < 3) return null;
        return p.validateInline(vm, ctor);
    }

    // The SSA target guard proved the live closure's realm. The region
    // entry also reserved every projected call, including the forwarding
    // builtin. Keep the actual prototype and descriptor checks local.
    inline fn validateInline(p: *Program, vm: *rt.Engine, ctor: *Object) ?V {
        std.debug.assert(ctor.realm == vm.realm);
        std.debug.assert(p.forwarded == null or vm.options.max_call_depth -| vm.call_depth >= 3);
        if (ctor.hasPrivateSlots()) return null;
        return p.cached(vm, ctor) orelse blk: {
            @branchHint(.unlikely);
            break :blk p.refresh(vm, ctor);
        };
    }

    noinline fn refresh(p: *Program, vm: *rt.Engine, ctor: *Object) ?V {
        p.pair = false;
        const prop = p.prototype.read(vm, ctor, "prototype") orelse return null;
        const proto = if (prop.isObject()) prop else vm.proto(.object);
        if (p.forwarded) |*expected| {
            if (initializer(vm, proto, expected.key, expected) != expected.code) return null;
        }
        if (!p.permits(vm, proto)) return null;
        return proto;
    }

    fn allocate(p: *Program, f: *rt.Frame, ctor: *Object, values: [*]const V) rt.Error!?V {
        const proto = p.validate(f.vm, ctor) orelse return null;
        return try p.create(f, ctor, proto, values);
    }

    fn create(p: *Program, f: *rt.Frame, ctor: *Object, proto: V, values: [*]const V) rt.Error!V {
        return p.createFields(f, ctor, proto, values[0..p.count]);
    }

    // Bypass layout observation only if neither widening nor a
    // constructor family change can be required. A custom prototype
    // keeps multi-field instances on the shared layout.
    inline fn fixedRecord(p: *const Program, vm: *rt.Engine, ctor: *Object, proto: V, values: []const V) ?*shapes.Layout {
        const layout = p.layout orelse return null;
        if (values.len == 0 or values.len > shapes.record_capacity or !shapes.inlineSlots(layout.id) or layout.inline_capacity != shapes.record_capacity) return null;
        if (!layout.acceptsValues(values, p.numbers)) return null;
        if (values.len > 1) return if (proto.is(vm.proto(.object))) null else layout;
        const family = ctor.functionCode().?.field_family orelse return null;
        if (!family.base.sameNames(layout)) return layout;
        if (p.sparse) return null;
        // Only a stable nonnumeric or mixed slot is handled here.
        // Let constructed() profile numeric fields and retire old guards.
        const active = family.current;
        switch (shapes.Family.kind(active.id)) {
            .other => if (!values[0].isNumber()) return active,
            .mixed => return active,
            else => {},
        }
        return null;
    }

    inline fn createFields(p: *Program, f: *rt.Frame, ctor: *Object, proto: V, values: []const V) rt.Error!V {
        const vm = f.vm;
        std.debug.assert(values.len == p.count);
        if (p.fixedRecord(vm, ctor, proto, values)) |layout| {
            const value = try vm.heap.fixedWideRecord(proto, layout, values, p.sparse);
            f.needs_poll = true;
            p.recordHit(vm);
            return value;
        }
        return p.createSlow(f, ctor, proto, values);
    }

    noinline fn createSlow(p: *Program, f: *rt.Frame, ctor: *Object, proto: V, values: []const V) rt.Error!V {
        const count = values.len;
        std.debug.assert(count == p.count);
        const vm = f.vm;
        var site = bc.Literal{ .names = p.names[0..count], .sparse_indices = p.sparse, .layout = p.layout };
        // The verifier has already excluded exotic construction. Use
        // the ordinary receiver path, with its usual GC publication.
        const instance = try vm.heap.createRecord(proto, &site, values, .constructor, p.numbers);
        p.layout = site.layout;
        p.inline_record = if (site.layout) |layout|
            count >= 2 and count <= shapes.record_capacity and shapes.inlineSlots(layout.id) and
                layout.inline_capacity == shapes.record_capacity and !shapes.Family.profiled(layout.id) and
                layout.acceptsInline(count, p.numbers)
        else
            false;
        // A multi-field ordinary instance with a custom prototype already
        // shares offsets with sibling classes. It never joins a family.
        if (count <= 1 or proto.is(vm.proto(.object))) {
            const code = ctor.functionCode().?;
            const obj = Object.from(instance);
            // Mixed families accept every value, so their field type
            // cannot widen and no compiled sites need invalidation.
            const Family = shapes.Family;
            if (count == 1 and !p.sparse and shapes.inlineSlots(obj.shape) and code.field_family != null and
                code.field_family.?.base.sameNames(obj.props.layout.?) and Family.kind(code.field_family.?.current.id) == .mixed)
            {
                obj.adoptLayout(code.field_family.?.current);
            } else @import("jit_field.zig").constructed(vm, code, instance);
        }
        f.needs_poll = true;
        p.recordHit(vm);
        return instance;
    }

    // Count successful constructor specializations independently of
    // whether the receiver's fields were forwarded or stored on the heap.
    inline fn recordHit(p: *const Program, vm: *rt.Engine) void {
        vm.stats.constructor_hits += 1;
        if (p.forwarded != null) vm.stats.forwarded_constructors += 1;
    }
};

pub const Destination = union(enum) {
    instance: Program,
    array: struct { count: u8, small: bool },
};

/// Materialize a real object in an SSA region. Source descriptors are
/// copied into the caller's image. They never refer to a transient plan
/// or hold a live closure from compilation. The allocator only requests
/// collection. If a safepoint is due, link baseline frames before it.
pub const Inline = struct {
    const Source = @import("jit_resume.zig").Source;
    program: Destination,
    callee: Source,
    fields: @import("jit_resume.zig").Inputs,
    // A dominating constructor supplies an instance or, for a virtual
    // receiver, the live prototype itself. Both belong to this invocation.
    prior_result: ?Source = null,
    prior_is_prototype: bool = false,
    expected_revision: u32 = 0,
    literal: ?*const Literal = null,
    // Inner first. Projection never contributes a suspended JS frame:
    // every failure resumes at the outermost evaluated constructor.
    parents: []Parent = &.{},

    pub const max_parents = 3;
    pub const Parent = struct {
        program: Program,
        callee: Source,
        // Absent for a single-field enclosing initializer. A wider
        // record holds only input descriptors and the child's index.
        extra: ?*const Extra = null,

        pub const Extra = struct { fields: []const Source, child_index: u8 };

        inline fn wrap(p: *Parent, f: *rt.Frame, ctor: *Object, proto: V, child: V, spills: [*]const V) rt.Error!V {
            if (p.extra) |extra| {
                var values: [loop.max_fields]V = undefined;
                for (extra.fields, 0..) |input, i| values[i] = if (i == extra.child_index) child else input.read(f, spills);
                return p.program.create(f, ctor, proto, &values);
            }
            return p.program.createFields(f, ctor, proto, &.{child});
        }
    };
    pub const Literal = struct { plan: @import("jit_literal.zig").Plan, fields: loop.FieldMask };

    inline fn prototype(site: *Inline, f: *rt.Frame, ctor: *Object, spills: [*]const V) ?V {
        if (site.prior_result) |prior| {
            const value = prior.read(f, spills);
            return if (site.prior_is_prototype) value else Object.from(value).proto;
        }
        return site.program.instance.validateInline(f.vm, ctor);
    }

    /// A site owns no JS references. A completed pair is weak until
    /// checked out and expires at the next collection, even a minor one.
    /// The caller keeps the current pair on the native stack. Only the
    /// successful epilogue writes it back to spare, so a side exit can
    /// hand either identity to JavaScript without affecting a later call.
    pub const PrivateArray = struct {
        site: *Inline,
        spare: V = V.empty,
        collection: u64 = 0,

        pub fn acquire(f: *rt.Frame, pair: *PrivateArray, spills: [*]const V) callconv(.c) u64 {
            const vm = f.vm;
            const site = pair.site;
            if (vm.needsSafepoint() or vm.realm.profiler.recording != null) return V.empty.bits;
            if (!site.callee.read(f, spills).is(vm.realm.array_ctor)) return V.empty.bits;
            const outer = &site.parents[0];
            const ctor = Object.from(outer.callee.read(f, spills));
            const proto = outer.program.validateInline(vm, ctor) orelse return V.empty.bits;
            const spare = pair.spare;
            pair.spare = V.empty;
            if (pair.collection == vm.heap.collections and spare.isObject()) {
                const obj = Object.from(spare);
                if (obj.proto.is(proto) and obj.realm == vm.realm and obj.props.layout != null and shapes.inlineSlots(obj.shape)) {
                    std.debug.assert(obj.props.count() == 1);
                    const array = Object.from(obj.props.storage.slots[0]);
                    std.debug.assert(array.data == .array and !array.header.old);
                    if (array.elementStorage() == .embedded and array.proto.is(vm.proto(.array))) {
                        // Tracing and indexed access stop at the logical
                        // end. Future pushes overwrite each slot before use.
                        array.data.array.length = 0;
                        array.itemList().items.len = 0;
                        outer.program.recordHit(vm);
                        vm.stats.ssa_reused_arrays += 1;
                        return spare.bits;
                    }
                }
            }
            pair.collection = vm.heap.collections;
            const empty = comptime arrays.Input.init(&.{}).?;
            const item = @call(.always_inline, arrays.Input.allocate, .{ empty, f, true }) catch |err| {
                f.failure = err;
                return V.empty.bits;
            };
            const result = outer.program.createFields(f, ctor, proto, &.{item}) catch |err| {
                f.failure = err;
                return V.empty.bits;
            };
            return result.bits;
        }
    };

    /// Recheck the complete initialization and every prototype that
    /// authorized the omitted additions. A new setter must see a real
    /// receiver, so a miss resumes before the original construction.
    pub const CheckDiscard = struct {
        site: *Inline,
        links: [2]u32,

        pub fn validate(f: *rt.Frame, guard: *CheckDiscard, spills: [*]const V) callconv(.c) u64 {
            if (f.vm.needsSafepoint()) return V.empty.bits;
            const site = guard.site;
            const ctor = Object.from(site.callee.read(f, spills));
            var proto = site.program.instance.validateInline(f.vm, ctor) orelse return V.empty.bits;
            if (site.parents.len != 0) {
                const parent = &site.parents[0];
                const outer = Object.from(parent.callee.read(f, spills));
                proto = parent.program.validateInline(f.vm, outer) orelse return V.empty.bits;
            }
            const verified = if (site.parents.len != 0) &site.parents[0].program else &site.program.instance;
            if (verified.pair) {
                // validateInline just established both links and the null tail.
                if (@as(u64, @bitCast(verified.revisions[0..2].*)) != @as(u64, @bitCast(guard.links))) return V.empty.bits;
            } else {
                inline for (guard.links) |rev| {
                    if (!proto.isObject()) return V.empty.bits;
                    const obj = Object.from(proto);
                    if (obj.header.revision != rev) return V.empty.bits;
                    proto = obj.proto;
                }
                if (!proto.is(V.nil)) return V.empty.bits;
            }
            site.program.instance.recordHit(f.vm);
            if (site.parents.len != 0) site.parents[0].program.recordHit(f.vm);
            return V.undef.bits;
        }
    };

    /// The verified fields have already been forwarded to their consumers.
    /// Check every permission that could fail before creating the receiver.
    /// A live prototype revision can also authorize an inherited data read.
    pub fn validate(f: *rt.Frame, site: *Inline, spills: [*]const V) callconv(.c) u64 {
        const bits = proof(f, site, spills);
        if (bits != V.empty.bits) site.program.instance.recordHit(f.vm);
        return bits;
    }

    pub fn check(f: *rt.Frame, site: *Inline, spills: [*]const V) callconv(.c) u64 {
        return proof(f, site, spills);
    }

    inline fn proof(f: *rt.Frame, site: *Inline, spills: [*]const V) u64 {
        if (f.vm.needsSafepoint()) return V.empty.bits;
        const ctor = Object.from(site.callee.read(f, spills));
        const proto = site.prototype(f, ctor, spills) orelse return V.empty.bits;
        if (site.expected_revision != 0 and Object.from(proto).header.revision != site.expected_revision)
            return V.empty.bits;
        return proto.bits;
    }

    /// The outer guard already proved the actual function's code and
    /// realm. Only pre-allocation exits can retry the original new.
    pub fn begin(f: *rt.Frame, site: *Inline, spills: [*]const V) callconv(.c) u64 {
        if (f.vm.needsSafepoint()) return V.empty.bits;
        const ctor = Object.from(site.callee.read(f, spills));
        if (ctor.itemSlice().len != 0) return V.empty.bits;
        const property = site.program.instance.prototype.read(f.vm, ctor, "prototype") orelse return V.empty.bits;
        const proto = if (property.isObject()) property else f.vm.proto(.object);
        const receiver = f.vm.heap.plainRecord(proto) catch |err| {
            f.failure = err;
            return V.empty.bits;
        };
        f.needs_poll = true;
        return receiver.bits;
    }

    // Check the Array identity and all enclosing constructors before
    // allocating. Only an allocation error can exit after that point.
    const Wrap = enum { single, pair, dynamic, wide };
    fn emptyEntry(comptime kind: Wrap) usize {
        return @intFromPtr(&struct {
            fn run(f: *rt.Frame, site: *Inline, spills: [*]const V) callconv(.c) u64 {
                const vm = f.vm;
                if (vm.needsSafepoint() or vm.realm.profiler.recording != null or !spills[site.callee.spill].is(vm.realm.array_ctor)) return V.empty.bits;
                const inner = &site.parents[0];
                const ctor = Object.from(spills[inner.callee.spill]);
                const proto = inner.program.validateInline(vm, ctor) orelse return V.empty.bits;
                const outer = if (kind != .single) &site.parents[1] else {};
                const parent = if (kind != .single) Object.from(outer.callee.read(f, spills)) else {};
                const base = if (kind != .single) outer.program.validateInline(vm, parent) orelse return V.empty.bits else {};
                return (allocate(f, spills, inner, ctor, proto, outer, parent, base) catch |err| {
                    f.failure = err;
                    return V.empty.bits;
                }).bits;
            }
            inline fn allocate(f: *rt.Frame, spills: [*]const V, inner: *Parent, ctor: *Object, proto: V, outer: anytype, parent: anytype, base: anytype) rt.Error!V {
                if (comptime kind == .wide) fast: {
                    const engine = f.vm;
                    if (engine.options.dialect.native_syntax or inner.program.numbers != 0) break :fast;
                    // A newly allocated child has the same classification
                    // as a live prototype. No identities enter the proofs.
                    std.debug.assert(proto.isObject() and inner.program.count == 1);
                    const inside = inner.program.fixedRecord(engine, ctor, proto, &.{proto}) orelse break :fast;
                    const extra = outer.extra.?;
                    const index = extra.child_index;
                    if (outer.program.numbers & (@as(u8, 1) << @intCast(index)) != 0) break :fast;
                    var values: [shapes.record_capacity]V = undefined;
                    for (extra.fields, 0..) |src, i| values[i] = if (i == index) proto else src.read(f, spills);
                    const layout = outer.program.fixedRecord(engine, parent, base, &values) orelse break :fast;
                    const ready = engine.heap.nestedArray(engine.proto(.array), proto, inside, inner.program.sparse, base, layout, outer.program.sparse, &values, index) orelse break :fast;
                    engine.stats.array_allocations += 1;
                    inner.program.recordHit(engine);
                    outer.program.recordHit(engine);
                    f.needs_poll = true;
                    return ready;
                }
                const result = blk: {
                    const vm = f.vm;
                    if (kind == .single and !vm.options.dialect.native_syntax and inner.program.numbers == 0) fast: {
                        // The only field contains a freshly created array.
                        // An object prototype has the same classification.
                        std.debug.assert(proto.isObject() and inner.program.count == 1);
                        const layout = inner.program.fixedRecord(vm, ctor, proto, &.{proto}) orelse break :fast;
                        const wrapped = vm.heap.wrappedEmpty(vm.proto(.array), proto, layout, inner.program.sparse) orelse break :fast;
                        f.needs_poll = true;
                        vm.stats.array_allocations += 1;
                        inner.program.recordHit(vm);
                        break :blk wrapped;
                    }
                    const empty = comptime arrays.Input.init(&.{}).?;
                    const child = try @call(.always_inline, arrays.Input.allocate, .{ empty, f, true });
                    break :blk try inner.program.createFields(f, ctor, proto, &.{child});
                };
                switch (kind) {
                    .single => return result,
                    .pair => return outer.program.createFields(f, parent, base, &.{result}),
                    .wide => {
                        const extra = outer.extra.?;
                        var values: [shapes.record_capacity]V = undefined;
                        for (extra.fields, 0..) |src, i| values[i] = if (i == extra.child_index) result else src.read(f, spills);
                        return outer.program.createFields(f, parent, base, &values);
                    },
                    .dynamic => return outer.wrap(f, parent, base, result, spills),
                }
            }
        }.run);
    }

    // A pair of noncontiguous inputs needs only two source reads.
    fn mappedPair(f: *rt.Frame, site: *Inline, spills: [*]const V) callconv(.c) u64 {
        if (f.vm.needsSafepoint()) return V.empty.bits;
        const ctor = Object.from(spills[site.callee.spill]);
        const proto = site.prototype(f, ctor, spills) orelse return V.empty.bits;
        const fields = site.fields.mapped;
        const values = [_]V{ fields[0].read(f, spills), fields[1].read(f, spills) };
        const result = site.program.instance.createFields(f, ctor, proto, &values) catch |err| {
            f.failure = err;
            return V.empty.bits;
        };
        return result.bits;
    }

    /// Resolve the source kinds once when lowering, including the
    /// location of the live callee and the shape of enclosing calls.
    pub fn entry(site: *const Inline) usize {
        if (site.program == .instance and site.callee == .spill and site.literal == null and
            site.prior_result == null and site.parents.len == 1 and site.parents[0].extra == null and
            !site.program.instance.sparse and !site.parents[0].program.sparse and
            site.parents[0].program.count == 1 and site.parents[0].program.numbers == 0 and
            (site.fields == .constants or site.fields == .spills) and site.program.instance.forwarded != null and site.parents[0].program.forwarded != null)
        {
            inline for (2..shapes.inline_count + 1) |n| if (site.program.instance.count == n) return nestedEntry(n);
        }
        if (site.program == .instance and site.literal == null and site.callee == .spill and
            site.parents.len == 0 and site.fields == .mapped and site.program.instance.count == 2)
            return @intFromPtr(&mappedPair);
        if (site.program == .array and site.program.array.count == 0 and site.callee == .spill and
            site.parents.len > 0 and site.parents.len <= 2 and site.parents[0].callee == .spill and site.parents[0].extra == null)
        {
            if (site.parents.len == 1) return emptyEntry(.single);
            if (site.parents[1].extra == null) return emptyEntry(.pair);
            if (site.parents[1].program.count == shapes.record_capacity) return emptyEntry(.wide);
            return emptyEntry(.dynamic);
        }
        if (site.program == .instance and site.literal == null and
            site.callee == .spill and (site.fields == .spills or site.fields == .constants))
        {
            if (site.parents.len == 0) return direct(site.program.instance.count, false);
            if (site.parents.len == 1 and site.parents[0].extra == null)
                return direct(site.program.instance.count, true);
        }
        return @intFromPtr(&Inline.commit);
    }

    // Resolve the field width at lowering. On a hot proof neither
    // constructor can run JS and neither layout needs observation.
    // Reserve two interior slots or perform the ordinary operation
    // from its beginning, with no partial allocation or side effect.
    fn nestedEntry(comptime width: u8) usize {
        return @intFromPtr(&struct {
            fn run(f: *rt.Frame, site: *Inline, slots: [*]const V) callconv(.c) u64 {
                const vm = f.vm;
                if (vm.needsSafepoint()) return V.empty.bits;
                const outer = &site.parents[0];
                const p = &site.program.instance;
                const parent = Object.from(outer.callee.read(f, slots));
                const ctor = Object.from(slots[site.callee.spill]);
                const values = if (site.fields == .constants) site.fields.constants.ptr else slots + site.fields.spills;
                fast: {
                    if (!p.inline_record or ctor.hasPrivateSlots() or parent.hasPrivateSlots()) break :fast;
                    const layout = p.layout.?;
                    if (layout.wider != null) break :fast;
                    const base = outer.program.quick(vm, parent) orelse break :fast;
                    const proto = p.quick(vm, ctor) orelse break :fast;
                    if (proto.is(vm.proto(.object))) break :fast;
                    // A fresh child and its live prototype are both objects.
                    // Only this classification matters for a one-field wrapper.
                    const target = outer.program.fixedRecord(vm, parent, base, &.{proto}) orelse break :fast;
                    const result = vm.heap.wrappedRecords(proto, layout, values[0..width], false, base, target, false) orelse break :fast;
                    f.needs_poll = true;
                    p.recordHit(vm);
                    outer.program.recordHit(vm);
                    return result.bits;
                }
                return fallback(f, site, slots);
            }
            noinline fn fallback(f: *rt.Frame, site: *Inline, slots: [*]const V) u64 {
                return contiguous(f, site, slots, true, width);
            }
        }.run);
    }

    // Resolve both the inner width and a one-field outer allocation
    // once at lowering. The generic helper handles wider parents.
    fn direct(count: u8, comptime nested: bool) usize {
        inline for (1..shapes.inline_count + 1) |n| {
            if (count == n) return fixed(n, nested);
        }
        return fixed(null, nested);
    }

    fn fixed(comptime width: ?u8, comptime nested: bool) usize {
        return @intFromPtr(&struct {
            fn run(f: *rt.Frame, site: *Inline, spills: [*]const V) callconv(.c) u64 {
                return contiguous(f, site, spills, nested, width);
            }
        }.run);
    }

    inline fn contiguous(f: *rt.Frame, site: *Inline, spills: [*]const V, comptime nested: bool, comptime width: ?u8) u64 {
        if (f.vm.needsSafepoint()) return V.empty.bits;
        // Keep both constructor checks before either allocation. The
        // original new expression may only be retried before publication.
        const outer = if (nested) &site.parents[0] else {};
        const parent = if (nested) Object.from(outer.callee.read(f, spills)) else {};
        const base = if (nested) outer.program.validateInline(f.vm, parent) orelse return V.empty.bits else {};
        const ctor = Object.from(spills[site.callee.spill]);
        const proto = site.prototype(f, ctor, spills) orelse return V.empty.bits;
        const values = if (site.fields == .constants) site.fields.constants.ptr else spills + site.fields.spills;
        const program = &site.program.instance;
        const child = blk: {
            if (width) |n| {
                // An untrained or out-of-line site still needs the ordinary
                // field initializer. Recheck the live layout on every call.
                if (program.layout) |layout| if (shapes.inlineSlots(layout.id))
                    break :blk program.createFields(f, ctor, proto, values[0..n]);
            }
            break :blk program.create(f, ctor, proto, values);
        } catch |err| {
            f.failure = err;
            return V.empty.bits;
        };
        if (!nested) return child.bits;
        std.debug.assert(outer.extra == null and outer.program.count == 1);
        const result = outer.program.createFields(f, parent, base, &.{child}) catch |err| {
            f.failure = err;
            return V.empty.bits;
        };
        return result.bits;
    }

    fn materialize(site: *Inline, f: *rt.Frame, spills: [*]const V) rt.Error!?V {
        // Finish all checks, including any containing constructor's
        // writable field, before the first allocation. Neither allocation
        // can run JS or trigger a collection between child and parent.
        var ctors: [max_parents]*Object = undefined;
        var protos: [max_parents]V = undefined;
        for (site.parents, 0..) |*p, i| {
            ctors[i] = Object.from(p.callee.read(f, spills));
            protos[i] = p.program.validateInline(f.vm, ctors[i]) orelse return null;
        }
        const target = site.callee.read(f, spills);
        const count = switch (site.program) {
            .instance => |*p| p.count,
            .array => |a| a.count,
        };
        var scratch: [loop.max_fields]V = undefined;
        const values = site.fields.read(f, spills, scratch[0..count]);
        var child = switch (site.program) {
            .instance => |*p| blk: {
                const ctor = Object.from(target);
                const proto = site.prototype(f, ctor, spills) orelse return null;
                if (site.literal) |literal| {
                    // All possible exits precede both allocations. A
                    // shared child is created once, even when it supplies
                    // more than one field. Never patch caller registers.
                    const nested = try literal.plan.create(f, spills);
                    for (values, 0..) |v, i| {
                        scratch[i] = if (literal.fields & (@as(loop.FieldMask, 1) << @intCast(i)) != 0) nested else v;
                    }
                    break :blk try p.create(f, ctor, proto, &scratch);
                }
                break :blk try p.create(f, ctor, proto, values.ptr);
            },
            .array => |a| blk: {
                if (!target.is(f.vm.realm.array_ctor) or f.vm.realm.profiler.recording != null) return null;
                if (a.count == 0) {
                    const empty = comptime arrays.Input.init(&.{}).?;
                    break :blk try @call(.always_inline, arrays.Input.allocate, .{ empty, f, true });
                }
                const input = arrays.Input.init(values) orelse return null;
                if (a.small and input.size > arrays.capacity) return null;
                break :blk try input.allocate(f, a.small);
            },
        };
        for (site.parents, 0..) |*p, i|
            child = try p.wrap(f, ctors[i], protos[i], child, spills);
        return child;
    }

    pub fn commit(f: *rt.Frame, site: *Inline, spills: [*]const V) callconv(.c) u64 {
        if (f.vm.needsSafepoint()) return V.empty.bits;
        const result = site.materialize(f, spills) catch |err| {
            // An allocation failure is terminal. Do not retry the operation.
            f.failure = err;
            return V.empty.bits;
        };
        return (result orelse return V.empty.bits).bits;
    }
};

pub fn commit(ptr: *anyopaque, p: *Program, values: [*]const V) callconv(.c) bc.Status {
    const f: *rt.Frame = @ptrCast(@alignCast(ptr));
    const ins = f.code.insts[p.pc];
    const ctor = Object.from(f.registers[ins.b]);
    const instance = p.allocate(f, ctor, values) catch |err| {
        f.pc = p.pc;
        f.failure = err;
        return .failed;
    };
    f.registers[ins.a] = instance orelse return .deopt;
    return .done;
}

test "SSA constructor link proof is discarded after a partial refresh and renewed only at a null tail" {
    var vm = try rt.Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const ctor = Object.from(try vm.eval(
        \\function Box(x){this.x=x}
        \\let base=Object.create(null), proto=Object.create(base);
        \\Box.prototype=proto;
        \\Box
    , "ctor-links.js"));
    var site = Program{ .pc = 0, .count = 1 };
    site.names[0] = "x";
    try std.testing.expect(site.validateInline(&vm, ctor) != null);
    try std.testing.expect(site.pair);
    try vm.collect();
    try std.testing.expect(site.validateInline(&vm, ctor) != null);

    _ = try vm.eval("Object.setPrototypeOf(base,{set x(v){throw v}})", "ctor-tail.js");
    // The first two revisions now match, but this chain never passed
    // the third descriptor check. A second attempt must reject it too.
    for (0..2) |_| {
        try std.testing.expect(site.validateInline(&vm, ctor) == null);
        try std.testing.expect(!site.pair);
    }
    _ = try vm.eval("Object.setPrototypeOf(base,null)", "ctor-restore.js");
    try std.testing.expect(site.validateInline(&vm, ctor) != null);
    try std.testing.expect(site.pair);
    _ = try vm.eval("Object.setPrototypeOf(proto,null)", "ctor-short.js");
    try std.testing.expect(site.validateInline(&vm, ctor) != null);
    try std.testing.expect(!site.pair);
    // A fresh constructor may inherit a fully stamped prototype chain
    // even after the heap can no longer issue a stamp for its own slot.
    _ = try vm.eval("Object.setPrototypeOf(proto,base)", "ctor-restore.js");
    try std.testing.expect(site.validateInline(&vm, ctor) != null);
    try std.testing.expect(site.pair);
    vm.heap.last_revision = std.math.maxInt(u32);
    const fresh = Object.from(try vm.eval("function Fresh(x){this.x=x} Fresh.prototype=proto; Fresh", "ctor-fresh.js"));
    try std.testing.expectEqual(0, fresh.header.revision);
    try std.testing.expect(site.validateInline(&vm, fresh) != null);
    try std.testing.expectEqual(0, site.prototype.revision);
    try std.testing.expect(!site.pair);
    _ = try vm.eval("Fresh.prototype={set x(v){throw v}}", "ctor-replace.js");
    try std.testing.expect(site.validateInline(&vm, fresh) == null);
}
